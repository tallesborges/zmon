package zmon

import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

import nc "../curses"
import "../inspect"
import "../ptree"

// The inspector's screen, layout A (panels): a title bar (the name, PID, and read state;
// on Files and Network also the live cpu and mem) on the selection band's gray, so the
// system band above ends there; a tab row (Details, Files, Network); then the view as
// titled panels. Details: Process and Usage (side by side from 80 columns), Command (or
// Shell command and Arguments), Binary. Files: Kinds and Disk I/O (side by side from 80
// columns), Descriptors. Network: Sockets, then Listening, Connections, UDP, Other IP.
// cpu, mem, and up are live, from the process list each second; everything else comes
// from the snapshot whose age the title shows. Without 256 colors there is no gray: the
// title is a dim rule and the footer plain.

// "2d 04h", "1h 12m", "3m 05s", "42s".
fmt_up :: proc(us: i64) -> string {
	s := max(us, 0) / 1_000_000
	m, h, d := s / 60, s / 3600, s / 86400
	switch {
	case d > 0:
		return fmt.tprintf("%dd %02dh", d, h % 24)
	case h > 0:
		return fmt.tprintf("%dh %02dm", h, m % 60)
	case m > 0:
		return fmt.tprintf("%dm %02ds", m, s % 60)
	}
	return fmt.tprintf("%ds", s)
}

@(private = "file")
kind_attr :: proc(app: ^App, k: inspect.File_Kind) -> c.int {
	switch k {
	case .File:
		return attr_of(app, .Mem)
	case .Socket:
		return attr_of(app, .Busy)
	case .Pipe:
		return attr_of(app, .Swap)
	case .Other:
	}
	return nc.A_DIM
}

@(private = "file")
state_attr :: proc(app: ^App, s: ^inspect.Socket) -> c.int {
	switch {
	case s.proto != .Tcp:
		return nc.A_DIM
	case s.state == 4:
		return attr_of(app, .Ok)
	case s.state == inspect.TSI_LISTEN:
		return attr_of(app, .Busy)
	}
	return attr_of(app, .Warn)
}

// A path's runes colored by part: folders dim, the outermost ".app" cyan, the file name
// bold. Cut in the middle to w runes (w <= 0: whole), keeping the file name whole when
// it fits.
@(private = "file")
Cell :: struct {
	lo, hi: int, // bytes; lo < 0: the "…" of a cut
	attr:   c.int,
}

@(private = "file")
path_cells :: proc(app: ^App, s: string, w: int) -> [dynamic]Cell {
	cells := make([dynamic]Cell, context.temp_allocator)
	name_at := strings.last_index_byte(s, '/') + 1
	app_lo, app_hi := -1, -1
	if i := strings.index(s, ".app/"); i >= 0 || strings.has_suffix(s, ".app") {
		end := i >= 0 ? i + 4 : len(s)
		app_lo, app_hi = strings.last_index_byte(s[:end], '/') + 1, end
	}
	for _, b in s {
		attr := nc.A_DIM
		switch {
		case b >= app_lo && b < app_hi:
			attr = attr_of(app, .Busy)
			if !app.colors {
				attr = 0
			}
		case b >= name_at:
			attr = nc.A_BOLD
		}
		append(&cells, Cell{b, 0, attr})
	}
	for &cl, k in cells {
		cl.hi = k + 1 < len(cells) ? cells[k + 1].lo : len(s)
	}
	if w > 0 && len(cells) > w {
		tail := w - 1 - w / 2
		if name := inspect.runes(s[name_at:]); name + 1 < w {
			tail = max(tail, name) // the file name stays whole
		}
		cut := make([dynamic]Cell, context.temp_allocator)
		append(&cut, ..cells[:w - 1 - tail])
		append(&cut, Cell{-1, -1, nc.A_DIM})
		append(&cut, ..cells[len(cells) - tail:])
		return cut
	}
	return cells
}

@(private = "file")
cells_segs :: proc(s: string, cells: []Cell) -> []Seg {
	out := make([dynamic]Seg, context.temp_allocator)
	k := 0
	for k < len(cells) {
		if cells[k].lo < 0 {
			append(&out, Seg{"…", nc.A_DIM})
			k += 1
			continue
		}
		j := k
		for j + 1 < len(cells) && cells[j + 1].lo == cells[j].hi && cells[j + 1].attr == cells[k].attr {
			j += 1
		}
		append(&out, Seg{s[cells[k].lo:cells[j].hi], cells[k].attr})
		k = j + 1
	}
	return out[:]
}

@(private = "file")
path_segs :: proc(app: ^App, s: string, w: int) -> []Seg {
	return cells_segs(s, path_cells(app, s, w)[:])
}

// A path in rows of vw runes for a label/value panel: wrapped at "/", spaces, and commas;
// cut, at most 4 rows with the middle cut out; wrapped (w), all of it.
@(private = "file")
path_kv :: proc(app: ^App, p: ^Panel, label: string, lw, vw: int, v: string, wrap: bool) {
	pieces := make([dynamic]string, context.temp_allocator)
	inspect.wrap_soft(v, max(1, vw), &pieces)
	rows := make([dynamic][]Seg, context.temp_allocator)
	if !wrap && len(pieces) > 4 {
		cells := path_cells(app, v, 4 * vw - 1)
		for k := 0; k < len(cells); k += vw {
			append(&rows, cells_segs(v, cells[k:min(k + vw, len(cells))]))
		}
	} else {
		cells := path_cells(app, v, 0)
		at := 0
		for piece in pieces {
			n := inspect.runes(piece)
			append(&rows, cells_segs(v, cells[at:at + n]))
			at += n
		}
	}
	for r, k in rows {
		kv(p, k == 0 ? label : "", lw, ..r)
	}
}

// --- title, tabs, footer -------------------------------------------------------

// "snapshot 3s ago" (from 72 columns, else "3s ago"), "reading 1s...", "waiting...".
@(private = "file")
read_state :: proc(app: ^App, wide: bool) -> (text: string, busy: bool) {
	ins := &app.insp
	v := ins.view
	j := ins.running
	now := mono_ns(app)
	secs :: proc(ns: i64) -> f64 {return time.duration_seconds(time.Duration(ns))}
	switch {
	case j != nil && j.view == v && j.gen == ins.gen[v]:
		return fmt.tprintf("reading %.0fs...", secs(now - j.started_ns)), true
	case v in ins.pending:
		start := j != nil ? j.started_ns : now
		return fmt.tprintf("waiting for an earlier read (%.0fs)", secs(now - start)), true
	case ins.taken[v] == 0:
		return "reading...", true
	}
	if wide {
		return fmt.tprintf("snapshot %.0fs ago", secs(now - ins.taken[v])), false
	}
	return fmt.tprintf("%.0fs ago", secs(now - ins.taken[v])), false
}

// p on the title and footer bar: on the band's gray with 256 colors.
@(private = "file")
on_bar :: proc(app: ^App, p: Pair) -> c.int {
	if !app.track {
		return attr_of(app, p)
	}
	return attr_of(app, p == .Busy ? .Busy_S : on_sel(p))
}

// The live cpu, mem, and up of the inspected process, "-" when it has left the list.
@(private = "file")
Live :: struct {
	cpu, mem, up:       string,
	cpu_pair, mem_pair: Pair,
	alive:              bool,
}

@(private = "file")
live_of :: proc(app: ^App) -> (l: Live) {
	l.cpu, l.mem, l.up = "-", "-", "-"
	t := &app.tree
	i, alive := ptree.find(t, app.insp.key)
	if !alive {
		return
	}
	l.alive = true
	p := &t.procs[i]
	if pct := t.cpu_pct[i]; pct >= 0 {
		l.cpu, l.cpu_pair = strings.concatenate({fmt_cpu(pct), "%"}, context.temp_allocator), cpu_pair(pct)
	}
	if p.mem >= 0 {
		l.mem, l.mem_pair = fmt_proc_mem(p), .Mem
	}
	l.up = fmt_up(t.now_us - p.key.start_us)
	return
}

// " ● zqx-insp  pid 123   cpu 0.4%  mem 12M           snapshot 3s ago ": on the band's
// gray, so the system band above ends here. Without 256 colors, a dim rule instead:
// "─ ● zqx-insp  pid 123 ───── snapshot 3s ago ─".
@(private = "file")
draw_title :: proc(app: ^App, y, cols: int) {
	ins := &app.insp
	bar := app.track
	lv := live_of(app)
	right, _ := read_state(app, cols >= 72)
	rpair, dot := Pair.None, Pair.Ok
	if !lv.alive {
		right, rpair, dot = strings.concatenate({"exited ", app.g.dot, " ", right}, context.temp_allocator), .Warn, .Warn
	}
	x := 1 // the bullet; the rule form starts "─ "
	if bar {
		put(app, y, 0, strings.repeat(" ", cols, context.temp_allocator), cols, on_bar(app, .None))
	} else {
		put(app, y, 0, strings.repeat(app.g.hline, cols, context.temp_allocator), cols, nc.A_DIM)
		put(app, y, 1, " ", cols - 1, 0)
		x = 2
	}
	put(app, y, x, app.g.bullet, cols - x, on_bar(app, dot) | nc.A_BOLD)
	rw := inspect.runes(right)
	rx := cols - 1 - rw - (bar ? 0 : 1)
	base := []Seg{{ptree.name_str(&ins.name), on_bar(app, .None) | nc.A_BOLD}, {fmt.tprintf("  pid %d", ins.key.pid), on_bar(app, .None) | nc.A_DIM}}
	segs := make([dynamic]Seg, context.temp_allocator)
	append(&segs, Seg{" ", on_bar(app, .None)})
	append(&segs, ..base)
	if ins.view != .Details {
		live := []Seg {
			{"   cpu ", on_bar(app, .None) | nc.A_DIM},
			{lv.cpu, lv.cpu == "-" ? on_bar(app, .None) | nc.A_DIM : on_bar(app, lv.cpu_pair) | nc.A_BOLD},
			{"  mem ", on_bar(app, .None) | nc.A_DIM},
			{lv.mem, lv.mem == "-" ? on_bar(app, .None) | nc.A_DIM : on_bar(app, lv.mem_pair) | nc.A_BOLD},
		}
		if seg_len(base) + seg_len(live) <= cols - rw - 6 - x {
			append(&segs, ..live)
		}
	}
	append(&segs, Seg{" ", on_bar(app, .None)})
	end := draw_segs(app, y, x + 1, max(x + 1, rx - 1), segs[:])
	if rx > end {
		put(app, y, rx - 1, " ", 1, on_bar(app, .None))
		put(app, y, rx, right, rw, on_bar(app, rpair) | (rpair == .None ? nc.A_DIM : 0))
		put(app, y, rx + rw, " ", 1, on_bar(app, .None))
	}
}

@(private = "file")
listed_sockets :: proc(s: ^inspect.Snap) -> int {
	return len(s.socks)
}

// "  Details   f Files 29  n Network 8": the current view in reverse, the others with
// their key in cyan and their count when read.
@(private = "file")
draw_tabs :: proc(app: ^App, y, cols: int) {
	ins := &app.insp
	Tab :: struct {
		view:       Insp_View,
		key, label: string,
	}
	tabs := [3]Tab{{.Details, "esc", "Details"}, {.Files, "f", "Files"}, {.Network, "n", "Network"}}
	x := 1
	for tb, k in tabs {
		if k > 0 {
			x += 2
		}
		if x >= cols {
			return
		}
		count := ""
		sn := &ins.snaps[tb.view]
		if ins.taken[tb.view] > 0 && sn.id == .Same {
			#partial switch tb.view {
			case .Files:
				if sn.nfds >= 0 {
					count = fmt.tprintf(" %d", sn.nfds)
				}
			case .Network:
				if sn.net_ok {
					count = fmt.tprintf(" %d", listed_sockets(sn))
				}
			}
		}
		txt := strings.concatenate({tb.label, count}, context.temp_allocator)
		if tb.view == ins.view {
			box_t := fmt.tprintf(" %s ", txt)
			put(app, y, x, box_t, cols - x, nc.A_REVERSE | nc.A_BOLD)
			x += inspect.runes(box_t)
			continue
		}
		if !(tb.view == .Details && cols < 44) {
			put(app, y, x, tb.key, cols - x, cyan(app))
			x += len(tb.key) + 1
		}
		put(app, y, x, txt, cols - x, nc.A_DIM)
		x += inspect.runes(txt)
	}
}

// The inspector's keys on the band's gray (keys bold cyan, actions dim). f and n are on
// the tab row.
draw_inspector_footer :: proc(app: ^App, y, cols: int) {
	ins := &app.insp
	long := cols >= 72
	w := ins.wrap ? (long ? "cut long values" : "cut") : (long ? "wrap long values" : "wrap")
	keys := [4][2]string{{"esc", ins.view == .Details ? "back" : "details"}, {"w", w}, {"r", "refresh"}, {app.g.keys, "scroll"}}
	if app.track {
		put(app, y, 0, strings.repeat(" ", cols, context.temp_allocator), cols, on_bar(app, .None))
	}
	segs := make([dynamic]Seg, context.temp_allocator)
	for k in keys {
		if len(segs) > 0 {
			append(&segs, Seg{"  ", on_bar(app, .None)})
		}
		append(&segs, Seg{k[0], on_bar(app, .Busy) | nc.A_BOLD}, Seg{fmt.tprintf(" %s", k[1]), on_bar(app, .None) | nc.A_DIM})
	}
	draw_segs(app, y, 1, cols - 1, segs[:])
}

// --- bodies --------------------------------------------------------------------

@(private = "file")
plain :: proc(out: ^[dynamic]Row, segs: ..Seg) {
	row := make([dynamic]Seg, context.temp_allocator)
	append(&row, Seg{" ", 0})
	append(&row, ..segs)
	append(out, row[:])
}

@(private = "file")
gone_rows :: proc(app: ^App, out: ^[dynamic]Row, s: ^inspect.Snap) {
	text := s.id == .Reused ? "its PID is now another process; nothing read" : "it has exited; nothing read"
	plain(out, {text, attr_of(app, .Warn)})
}

KV_W :: 9 // Process and Usage labels: "cpu time" and a space
BIN_W :: 11 // Binary labels: "invoked as" and a space

// Process: app (in a bundle), parent, user, up, cwd.
@(private = "file")
process_panel :: proc(app: ^App, s: ^inspect.Snap, iw: int, wrap: bool) -> Panel {
	p := panel({{"Process", nc.A_BOLD}})
	t := &app.tree
	i, alive := ptree.find(t, app.insp.key)
	if name := inspect.app_of(inspect.get(s, s.path)); s.path_ok && name != "" {
		kv(&p, "app", KV_W, {name, 0})
	}
	ppid, uid := s.ppid, s.euid
	if alive {
		ppid, uid = t.procs[i].ppid, t.procs[i].uid
	}
	parent := ""
	if j, ok := t.by_pid[ppid]; ok {
		parent = ptree.name(&t.procs[j])
	}
	kv(&p, "parent", KV_W, {parent != "" ? parent : "-", parent != "" ? 0 : nc.A_DIM}, {fmt.tprintf("  pid %d", ppid), nc.A_DIM})
	if uid == app.my_uid {
		kv(&p, "user", KV_W, {user_name(&app.users, uid), 0}, {" (you)", nc.A_DIM})
	} else {
		kv(&p, "user", KV_W, {user_name(&app.users, uid), 0})
	}
	lv := live_of(app)
	kv(&p, "up", KV_W, {lv.up, lv.alive ? 0 : nc.A_DIM})
	if s.cwd_ok {
		v := inspect.tilde(inspect.get(s, s.cwd), app.home)
		kv(&p, "cwd", KV_W, {wrap ? v : inspect.mid(v, max(1, iw - KV_W)), 0})
	} else {
		kv(&p, "cwd", KV_W, {inspect.get(s, s.cwd), attr_of(app, .Warn)})
	}
	return p
}

// Usage: live cpu and mem, then the snapshot's threads and CPU time.
@(private = "file")
usage_panel :: proc(app: ^App, s: ^inspect.Snap, iw: int) -> Panel {
	p := panel({{"Usage", nc.A_BOLD}})
	warn := attr_of(app, .Warn)
	lv := live_of(app)
	kv(&p, "cpu", KV_W, {lv.cpu, lv.cpu == "-" ? nc.A_DIM : nc.A_BOLD | attr_of(app, lv.cpu_pair)})
	kv(&p, "mem", KV_W, {lv.mem, lv.mem == "-" ? nc.A_DIM : nc.A_BOLD | attr_of(app, lv.mem_pair)})
	split :: proc(p: ^Panel, iw: int, a, b: string) {
		if iw - KV_W >= inspect.runes(a) + 3 + inspect.runes(b) {
			kv(p, "", KV_W, {strings.concatenate({a, " · ", b}, context.temp_allocator), nc.A_DIM})
		} else {
			kv(p, "", KV_W, {a, nc.A_DIM})
			kv(p, "", KV_W, {b, nc.A_DIM})
		}
	}
	if s.task_ok {
		kv(&p, "threads", KV_W, {fmt.tprintf("%d", s.threads), 0}, {fmt.tprintf(" %s %d running", app.g.dot, s.running), nc.A_DIM})
		kv(&p, "cpu time", KV_W, {inspect.fmt_cputime(s.cpu_user + s.cpu_sys), 0})
		split(&p, iw, fmt.tprintf("user %s", inspect.fmt_cputime(s.cpu_user)), fmt.tprintf("system %s", inspect.fmt_cputime(s.cpu_sys)))
		return p
	}
	why := inspect.get(s, s.task_msg)
	kv(&p, "threads", KV_W, {"unavailable: ", warn}, {why, warn})
	if s.cpu_ps {
		kv(&p, "cpu time", KV_W, {inspect.fmt_cputime(s.cpu_ps_ns), 0})
		split(&p, iw, fmt.tprintf("via ps, %.0fs old", s.cpu_ps_age), "user + system")
	} else {
		kv(&p, "cpu time", KV_W, {"unavailable: ", warn}, {why, warn})
	}
	return p
}

// " 1  value": the argument's number (argv index) and its text exactly; a long one cut
// with its length at the right, or wrapped in full with w.
@(private = "file")
arg_lines :: proc(app: ^App, p: ^Panel, s: ^inspect.Snap, iw: int, wrap: bool, script: int) {
	for k in 1 ..< len(s.args) {
		a := &s.args[k]
		v := inspect.get(s, a.v)
		idx := Seg{fmt.tprintf("%s  ", lpad(fmt.tprintf("%d", k), 2)), nc.A_DIM}
		mark := a.cut ? fmt.tprintf("  [first %d bytes]", inspect.ARG_MAX_BYTES) : ""
		avail := iw - 4
		switch {
		case k == script:
			append(&p.lines, L(idx, {"(the shell command above)", nc.A_DIM}))
		case wrap || inspect.runes(v) + inspect.runes(mark) <= avail:
			append(&p.lines, L(idx, {v, 0}, {mark, nc.A_DIM}, indent = 4))
		case:
			badge := fmt.tprintf("%d ch", a.runes)
			t := inspect.cut(v, max(1, avail - len(badge) - 1))
			append(&p.lines, L(idx, {t, 0}, spaces(avail - inspect.runes(t) - len(badge)), {badge, nc.A_DIM}))
		}
	}
	if s.argc > len(s.args) {
		append(&p.lines, L({fmt.tprintf("showing %d of %d arguments", len(s.args), s.argc), attr_of(app, .Warn)}))
	}
}

// The -c script, wrapped at spaces. Cut, at most `most` rows, the last ending with "…",
// and how to see the rest.
@(private = "file")
script_lines :: proc(p: ^Panel, s: ^inspect.Snap, a: ^inspect.Arg, iw, most: int, wrap: bool) {
	v := inspect.get(s, a.v)
	if v == "" {
		append(&p.lines, L({"(empty)", nc.A_DIM}))
		return
	}
	pieces := make([dynamic]string, context.temp_allocator)
	inspect.wrap_soft(v, iw, &pieces, " ")
	n := len(pieces)
	if wrap || n <= most {
		for piece in pieces {
			append(&p.lines, L({piece, 0}))
		}
		if a.cut {
			append(&p.lines, L({fmt.tprintf("[first %d bytes]", inspect.ARG_MAX_BYTES), nc.A_DIM}))
		}
		return
	}
	for piece in pieces[:most - 1] {
		append(&p.lines, L({piece, 0}))
	}
	last := pieces[most - 1]
	last = inspect.runes(last) >= iw ? inspect.cut(last, iw) : strings.concatenate({strings.trim_right(last, " "), "…"}, context.temp_allocator)
	append(&p.lines, L({last, 0}))
	append(&p.lines, L({fmt.tprintf("w shows the whole command (%d rows)", n), nc.A_DIM}))
}

@(private = "file")
details_rows :: proc(app: ^App, s: ^inspect.Snap, cols, h: int, wrap: bool) -> [dynamic]Row {
	out := make([dynamic]Row, context.temp_allocator)
	warn := attr_of(app, .Warn)
	if s.id != .Same {
		gone_rows(app, &out, s)
		return out
	}
	iw := cols - 4
	if cols >= 80 {
		pw := (cols - 1) / 2
		qw := cols - 1 - pw
		pp, up := process_panel(app, s, pw - 4, wrap), usage_panel(app, s, qw - 4)
		hjoin(app, &out, box(app, &pp, pw, wrap), box(app, &up, qw, wrap), pw, qw)
	} else {
		pp, up := process_panel(app, s, iw, wrap), usage_panel(app, s, iw)
		add_box(app, &out, &pp, cols, wrap)
		add_box(app, &out, &up, cols, wrap)
	}

	path := inspect.get(s, s.path)
	argv := make([]string, len(s.args), context.temp_allocator)
	for &a, k in s.args {
		argv[k] = inspect.get(s, a.v)
	}
	flag, script, shell := inspect.shell_script(argv, s.path_ok ? path : "")
	switch {
	case s.argc < 0:
		p := panel({{"Command", nc.A_BOLD}})
		append(&p.lines, L({inspect.get(s, s.args_msg), warn}))
		add_box(app, &out, &p, cols, wrap)
	case shell:
		name := inspect.is_shell(argv[0]) ? strings.trim_left(inspect.base_name(argv[0]), "-") : inspect.base_name(path)
		p := panel({{"Shell command", nc.A_BOLD}, {fmt.tprintf("  %s %s", name, argv[flag]), nc.A_BOLD}}, {{fmt.tprintf("%d ch", s.args[script].runes), nc.A_DIM}})
		script_lines(&p, s, &s.args[script], iw, clamp(h - 8, 2, 8), wrap)
		add_box(app, &out, &p, cols, wrap)
		n := s.argc - 1
		q := panel({{"Arguments", nc.A_BOLD}}, {{fmt.tprintf("%d", n), nc.A_DIM}})
		arg_lines(app, &q, s, iw, wrap, script)
		add_box(app, &out, &q, cols, wrap)
	case:
		prog := s.path_ok ? inspect.base_name(path) : (len(argv) > 0 ? inspect.base_name(argv[0]) : "")
		n := max(0, s.argc - 1)
		p := panel({{"Command", nc.A_BOLD}, {fmt.tprintf("  %s", prog), nc.A_BOLD}}, {{n == 0 ? "no arguments" : fmt.tprintf("%d %s", n, n == 1 ? "argument" : "arguments"), nc.A_DIM}})
		if n == 0 {
			append(&p.lines, L({"no arguments", nc.A_DIM}))
		}
		arg_lines(app, &p, s, iw, wrap, -1)
		add_box(app, &out, &p, cols, wrap)
	}

	b := panel({{"Binary", nc.A_BOLD}})
	vw := iw - BIN_W
	if len(argv) == 0 {
		kv(&b, "invoked as", BIN_W, {"-", nc.A_DIM})
	} else {
		path_kv(app, &b, "invoked as", BIN_W, vw, wrap ? argv[0] : inspect.from_app(argv[0]), wrap)
	}
	switch {
	case !s.path_ok:
		kv(&b, "executable", BIN_W, {path, warn})
	case len(argv) > 0 && argv[0] == path:
		kv(&b, "executable", BIN_W, {"same path", nc.A_DIM})
	case:
		path_kv(app, &b, "executable", BIN_W, vw, wrap ? path : inspect.from_app(path), wrap)
	}
	add_box(app, &out, &b, cols, wrap)
	return out
}

@(private = "file")
files_rows :: proc(app: ^App, s: ^inspect.Snap, cols: int, wrap: bool) -> [dynamic]Row {
	out := make([dynamic]Row, context.temp_allocator)
	warn := attr_of(app, .Warn)
	if s.id != .Same {
		gone_rows(app, &out, s)
		return out
	}
	iw := cols - 4
	if len(s.fds) == 0 {
		p := panel({{"Descriptors", nc.A_BOLD}})
		append(&p.lines, L({inspect.get(s, s.msg), s.msg_kind == .Dim ? nc.A_DIM : warn}))
		add_box(app, &out, &p, cols, wrap)
		return out
	}
	k := inspect.kind_counts(s.fds[:])
	names := [inspect.File_Kind]string{.File = "files", .Socket = "sockets", .Pipe = "pipes", .Other = "other"}
	open_s := []Seg{{fmt.tprintf("%d open", len(s.fds)), nc.A_DIM}}
	kind_bar :: proc(app: ^App, k: [inspect.File_Kind]int, w: int) -> Insp_Line {
		bar := make([dynamic]Seg, context.temp_allocator)
		for n, kind in inspect.kind_cells(k, w) {
			if n > 0 {
				append(&bar, Seg{strings.repeat(app.g.block, n, context.temp_allocator), kind_attr(app, kind)})
			}
		}
		return {bar[:], 0}
	}
	notes := [2]string{"whole process, not per file", "open is not in use"}
	wide := cols >= 80
	kinds := panel({{"Kinds", nc.A_BOLD}}, open_s)
	io := panel({{"Disk I/O", nc.A_BOLD}})
	if wide {
		pw := (cols - 1) / 2
		qw := cols - 1 - pw
		append(&kinds.lines, kind_bar(app, k, pw - 4))
		for n, kind in k {
			if n > 0 {
				append(&kinds.lines, L({strings.concatenate({app.g.square, " "}, context.temp_allocator), kind_attr(app, kind)}, {pad(names[kind], 9), 0}, {lpad(fmt.tprintf("%d", n), 4), nc.A_BOLD}))
			}
		}
		switch s.io {
		case .Measured:
			kv(&io, "read", 7, {human_bytes(i64(s.io_read)), nc.A_BOLD})
			kv(&io, "wrote", 7, {human_bytes(i64(s.io_write)), nc.A_BOLD})
			kv(&io, "window", 7, {fmt.tprintf("%.0f s", s.io_secs), 0})
		case .First:
			append(&io.lines, L({"r", cyan(app)}, {" again to measure", nc.A_DIM}))
		case .Unread:
			append(&io.lines, L({"could not be read", warn}))
		}
		for n in notes {
			append(&io.lines, L({n, nc.A_DIM}))
		}
		hjoin(app, &out, box(app, &kinds, pw, wrap), box(app, &io, qw, wrap), pw, qw)
	} else {
		append(&kinds.lines, kind_bar(app, k, iw))
		legend := make([dynamic][]Seg, context.temp_allocator)
		for n, kind in k {
			if n > 0 {
				append(&legend, part({app.g.block, kind_attr(app, kind)}, {fmt.tprintf(" %d %s", n, names[kind]), 0}))
			}
		}
		flow(&kinds.lines, legend[:], iw, "   ")
		switch s.io {
		case .Measured:
			flow(&io.lines, {part({"read ", nc.A_DIM}, {human_bytes(i64(s.io_read)), nc.A_BOLD}), part({"wrote ", nc.A_DIM}, {human_bytes(i64(s.io_write)), nc.A_BOLD}), part({fmt.tprintf("in %.0f s", s.io_secs), nc.A_DIM})}, iw, "   ")
		case .First:
			append(&io.lines, L({"r", cyan(app)}, {" again to measure", nc.A_DIM}))
		case .Unread:
			append(&io.lines, L({"could not be read", warn}))
		}
		flow(&io.lines, {part({notes[0], nc.A_DIM}), part({notes[1], nc.A_DIM})}, iw, fmt.tprintf(" %s ", app.g.dot))
		add_box(app, &out, &kinds, cols, wrap)
		add_box(app, &out, &io, cols, wrap)
	}

	d := panel({{"Descriptors", nc.A_BOLD}})
	if s.capped {
		append(&d.lines, L({fmt.tprintf("first %d shown; more are not listed", inspect.MAX_FDS), warn}))
	}
	append(&d.lines, L({fmt.tprintf("%s  %s %sNAME", lpad("FD", 3), pad("MODE", 4), pad("TYPE", 7)), nc.A_DIM}))
	noted := false
	for &f in s.fds {
		kind := inspect.file_kind(f.kind)
		mode := f.has_mode ? inspect.mode_of(f.openflags) : ""
		row := make([dynamic]Seg, context.temp_allocator)
		append(&row, Seg{fmt.tprintf("%s  %s ", lpad(fmt.tprintf("%d", f.fd), 3), pad(mode, 4)), nc.A_DIM}, Seg{pad(inspect.fd_type_name(f.kind), 7), kind_attr(app, kind)})
		switch {
		case kind == .File && f.name_ok:
			v := inspect.from_app(inspect.tilde(inspect.get(s, f.name), app.home))
			append(&row, ..path_segs(app, v, wrap ? 0 : max(1, iw - 17)))
		case kind == .File:
			append(&row, Seg{"(path not readable)", nc.A_DIM})
		case kind == .Socket && !noted:
			noted = true
			append(&row, Seg{"n shows TCP/UDP", nc.A_DIM})
		}
		append(&d.lines, Insp_Line{row[:], 17})
	}
	add_box(app, &out, &d, cols, wrap)
	return out
}

@(private = "file")
net_rows :: proc(app: ^App, s: ^inspect.Snap, cols: int, wrap: bool) -> [dynamic]Row {
	out := make([dynamic]Row, context.temp_allocator)
	warn := attr_of(app, .Warn)
	if s.id != .Same {
		gone_rows(app, &out, s)
		return out
	}
	iw := cols - 4
	sum := panel({{"Sockets", nc.A_BOLD}})
	if !s.net_ok {
		append(&sum.lines, L({inspect.get(s, s.msg), warn}))
		add_box(app, &out, &sum, cols, wrap)
		return out
	}
	n := &s.counts
	if len(s.socks) == 0 {
		switch {
		case n.sockets == 0:
			append(&sum.lines, L({"no sockets", 0}))
		case n.unread == n.sockets:
			append(&sum.lines, L({fmt.tprintf("%d sockets could not be read", n.unread), warn}))
		case:
			append(&sum.lines, L({"no TCP or UDP sockets", 0}))
		}
		if n.unix > 0 || n.other > 0 {
			append(&sum.lines, L({fmt.tprintf("%d local (unix) and %d other sockets: counted, not listed", n.unix, n.other), nc.A_DIM}))
		}
		if n.capped {
			append(&sum.lines, L({fmt.tprintf("only the first %d file descriptors were checked", inspect.MAX_FDS), warn}))
		}
		add_box(app, &out, &sum, cols, wrap)
		return out
	}
	l, cn, u := inspect.net_summary(s.socks[:])
	other := len(s.socks) - l - cn - u
	sum.right = part({fmt.tprintf("%d listed", len(s.socks)), nc.A_DIM})
	parts := make([dynamic][]Seg, context.temp_allocator)
	num :: proc(parts: ^[dynamic][]Seg, n: int, label: string, attr, label_attr: c.int) {
		append(parts, part({fmt.tprintf("%d", n), nc.A_BOLD | attr}, {label, label_attr}))
	}
	num(&parts, l, " listening", cyan(app), nc.A_DIM)
	num(&parts, cn, " connected", attr_of(app, .Ok), nc.A_DIM)
	num(&parts, u, " UDP", 0, nc.A_DIM)
	if other > 0 {
		num(&parts, other, " other IP", 0, nc.A_DIM)
	}
	append(&parts, part({fmt.tprintf("%d unix, not listed", n.unix), nc.A_DIM}))
	if n.unread > 0 {
		num(&parts, n.unread, " could not be read", warn, warn)
	}
	flow(&sum.lines, parts[:], iw, "   ")
	if n.capped {
		append(&sum.lines, L({fmt.tprintf("only the first %d file descriptors were checked", inspect.MAX_FDS), warn}))
	}
	add_box(app, &out, &sum, cols, wrap)

	socks := slice.clone(s.socks[:], context.temp_allocator)
	slice.sort_by(socks, proc(a, b: inspect.Socket) -> bool {
		x, y := a, b
		ra, rb := inspect.socket_rank(&x), inspect.socket_rank(&y)
		return ra < rb || (ra == rb && a.fd < b.fd)
	})
	// One row from 61 inner columns: PROTO FD STATE LOCAL, then the remote end after an
	// arrow (or the listener's scope); else two: protocol, fd, and state, then the ends.
	one_row := iw >= 61
	titles := [4]string{"Listening", "Connections", "UDP", "Other IP"}
	counts := [4]int{l, cn, u, other}
	for title, g in titles {
		if counts[g] == 0 {
			continue
		}
		p := panel({{title, nc.A_BOLD}}, {{fmt.tprintf("%d", counts[g]), nc.A_DIM}})
		if one_row {
			append(&p.lines, L({fmt.tprintf("%s%s%s%s  REMOTE / SCOPE", pad("PROTO", 6), pad("FD", 6), pad("STATE", 13), pad("LOCAL", 17)), nc.A_DIM}))
		}
		for &sk in socks {
			if inspect.socket_rank(&sk) != g {
				continue
			}
			v6 := sk.v6
			local := inspect.fmt_endpoint(sk.laddr, sk.lport, v6)
			far := Seg{"no peer", nc.A_DIM}
			peer := false
			switch {
			case sk.proto == .Tcp && sk.state == inspect.TSI_LISTEN:
				switch inspect.scope_of(sk.laddr, v6) {
				case .Loopback:
					far = {"loopback only", nc.A_DIM}
				case .Any:
					far = {"all interfaces", warn}
				case .Other:
					far = {"", 0}
				}
			case sk.fport != 0 || sk.proto == .Tcp:
				far, peer = {inspect.fmt_endpoint(sk.faddr, sk.fport, v6), 0}, true
			}
			state := sk.proto == .Tcp ? inspect.tcp_state_name(sk.state) : "-"
			proto := Seg{pad(inspect.proto_label(&sk), 6), nc.A_DIM}
			if one_row {
				lc := inspect.runes(local) < 17 ? pad(local, 17) : strings.concatenate({local, " "}, context.temp_allocator)
				arrow := peer ? strings.concatenate({app.g.arrow, " "}, context.temp_allocator) : "  "
				append(&p.lines, L(proto, {pad(fmt.tprintf("fd%d", sk.fd), 6), nc.A_DIM}, {pad(state, 13), state_attr(app, &sk)}, {lc, 0}, {arrow, faint(app)}, far, indent = 42))
			} else {
				append(&p.lines, L(proto, {fmt.tprintf("fd%d  ", sk.fd), nc.A_DIM}, {state, state_attr(app, &sk)}))
				arrow := peer ? fmt.tprintf(" %s ", app.g.arrow) : "  "
				append(&p.lines, L({local, 0}, {arrow, faint(app)}, far, indent = 2))
			}
		}
		add_box(app, &out, &p, cols, wrap)
	}
	return out
}

// The inspector in place of the process list: title bar, tabs, a spacer when the pane
// has room, then the view's panels, scrolled.
draw_inspector :: proc(app: ^App, y, h, cols: int) {
	ins := &app.insp
	if h <= 0 {
		return
	}
	draw_title(app, y, cols)
	if h < 2 {
		return
	}
	draw_tabs(app, y + 1, cols)
	body_y := y + 2
	if h >= 14 {
		body_y += 1
	}
	body_h := y + h - body_y
	ins.page = max(1, body_h)
	if body_h <= 0 {
		return
	}
	if ins.taken[ins.view] == 0 {
		state, _ := read_state(app, true)
		put(app, body_y, 1, state, cols - 1, nc.A_DIM)
		return
	}
	s := &ins.snaps[ins.view]
	rows: [dynamic]Row
	switch ins.view {
	case .Details:
		rows = details_rows(app, s, cols, body_h, ins.wrap)
	case .Files:
		rows = files_rows(app, s, cols, ins.wrap)
	case .Network:
		rows = net_rows(app, s, cols, ins.wrap)
	}
	if s.truncated {
		plain(&rows, {"more not shown (size limit)", attr_of(app, .Warn)})
	}
	top := clamp(ins.top[ins.view], 0, max(0, len(rows) - body_h))
	ins.top[ins.view] = top
	shown := min(len(rows) - top, body_h)
	for k in 0 ..< shown {
		draw_segs(app, body_y + k, 0, cols, rows[top + k])
	}
	if more := len(rows) - top - shown; more > 0 {
		m := fmt.tprintf(" %s %d more ", app.g.braille ? "↓" : "v", more)
		mx := max(0, cols - inspect.runes(m))
		put(app, body_y + body_h - 1, mx, m, cols - mx, nc.A_BOLD | cyan(app))
	}
}
