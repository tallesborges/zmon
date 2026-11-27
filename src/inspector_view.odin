package zmon

import "core:c"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

import nc "../curses"
import "../inspect"
import "../ptree"

// The inspector's screen, layout B1: a title row; three header rows in fixed columns
// (dim right-aligned labels, bright values; CPU and memory in the band's colors); a tab
// row (Details, Files, Network) that stays on every view; then the view's body. The
// header's cpu, mem, and up are live, from the process list each second; everything
// else comes from the snapshot whose age the title shows.

Seg :: struct {
	t:    string,
	attr: c.int,
}

// One body line. In wrap mode (w) a line longer than the pane continues on more rows,
// `indent` columns in; otherwise it is cut with "…".
Insp_Line :: struct {
	segs:   []Seg,
	indent: int,
}

@(private = "file")
L :: proc(segs: ..Seg, indent := 0) -> Insp_Line {
	return {slice.clone(segs, context.temp_allocator), indent}
}

@(private = "file")
seg_len :: proc(segs: []Seg) -> int {
	n := 0
	for s in segs {
		n += inspect.runes(s.t)
	}
	return n
}

// Draws segs from x, up to max_x; when they do not fit, cut with a dim "…".
@(private = "file")
draw_segs :: proc(app: ^App, y, x, max_x: int, segs: []Seg) -> int {
	cx := x
	fits := cx + seg_len(segs) <= max_x
	limit := fits ? max_x : max_x - 1
	for s in segs {
		if cx >= limit {
			break
		}
		t := inspect.cut(s.t, limit - cx)
		if !fits && inspect.runes(t) < inspect.runes(s.t) {
			t = strings.trim_suffix(t, "…")
		}
		put(app, y, cx, t, limit - cx, s.attr)
		cx += inspect.runes(t)
	}
	if !fits && cx < max_x {
		put(app, y, cx, "…", 1, nc.A_DIM)
		cx += 1
	}
	return cx
}

// Lines to screen rows of width w: whole, cut, or (wrap) continued at each line's indent.
@(private = "file")
to_rows :: proc(lines: []Insp_Line, w: int, wrap: bool) -> [dynamic][]Seg {
	rows := make([dynamic][]Seg, context.temp_allocator)
	for l in lines {
		if !wrap || seg_len(l.segs) <= w {
			append(&rows, l.segs)
			continue
		}
		cur := make([dynamic]Seg, context.temp_allocator)
		used := 0
		for s in l.segs {
			rest := s.t
			for len(rest) > 0 {
				room := w - used
				if room <= 0 {
					append(&rows, cur[:])
					cur = make([dynamic]Seg, context.temp_allocator)
					ind := min(l.indent, w - 1)
					append(&cur, Seg{strings.repeat(" ", ind, context.temp_allocator), 0})
					used = ind
					room = w - used
				}
				n := min(room, inspect.runes(rest))
				pieces := make([dynamic]string, context.temp_allocator)
				inspect.wrap_hard(rest, n, &pieces)
				append(&cur, Seg{pieces[0], s.attr})
				used += inspect.runes(pieces[0])
				rest = rest[len(pieces[0]):]
			}
		}
		append(&rows, cur[:])
	}
	return rows
}

// Parts flowed onto lines of width w with sep between them; a part never breaks.
@(private = "file")
flow :: proc(out: ^[dynamic]Insp_Line, parts: [][]Seg, w: int, sep: string) {
	cur := make([dynamic]Seg, context.temp_allocator)
	used := 0
	for p in parts {
		need := seg_len(p) + (used > 0 ? len(sep) : 0)
		if used > 0 && used + need > w {
			append(out, Insp_Line{cur[:], 0})
			cur = make([dynamic]Seg, context.temp_allocator)
			used = 0
		}
		if used > 0 {
			append(&cur, Seg{sep, nc.A_DIM})
			used += len(sep)
		}
		append(&cur, ..p)
		used += seg_len(p)
	}
	if len(cur) > 0 {
		append(out, Insp_Line{cur[:], 0})
	}
}

@(private = "file")
lpad :: proc(s: string, w: int) -> string {
	return fit(s, max(w, inspect.runes(s)), right = true)
}

@(private = "file")
pad :: proc(s: string, w: int) -> string {
	return fit(s, w)
}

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
cyan :: proc(app: ^App) -> c.int {
	return attr_of(app, .Busy)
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

// --- header --------------------------------------------------------------------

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

@(private = "file")
draw_title :: proc(app: ^App, y, cols: int) {
	ins := &app.insp
	right, _ := read_state(app, cols >= 72)
	attr := nc.A_DIM
	if _, alive := ptree.find(&app.tree, ins.key); !alive {
		right, attr = strings.concatenate({"exited ", app.g.dot, " ", right}, context.temp_allocator), attr_of(app, .Warn)
	}
	rw := inspect.runes(right)
	draw_segs(app, y, 0, max(0, cols - rw - 2), {{ptree.name_str(&ins.name), nc.A_BOLD}, {fmt.tprintf("  pid %d", ins.key.pid), nc.A_DIM}})
	put(app, y, max(0, cols - rw), right, cols, attr)
}

@(private = "file")
header_col :: proc(app: ^App, y, x, w, lw: int, label: string, segs: []Seg) {
	put(app, y, x, lpad(label, lw), lw, nc.A_DIM)
	draw_segs(app, y, x + lw + 2, x + w, segs)
}

// Three rows in columns: identity (app or cwd, parent, user), live (cpu, mem, up), and,
// from 80 columns, the snapshot's threads and cputime.
@(private = "file")
draw_header :: proc(app: ^App, y, cols: int) {
	ins := &app.insp
	d := &ins.snaps[.Details]
	have := ins.taken[.Details] > 0 && d.id == .Same
	t := &app.tree
	i, alive := ptree.find(t, ins.key)

	// identity
	where_label, where_segs := "cwd", []Seg{{"…", nc.A_DIM}}
	if have {
		if app_name := inspect.app_of(inspect.get(d, d.path)); d.path_ok && app_name != "" {
			where_label, where_segs = "app", []Seg{{app_name, 0}}
		} else if d.cwd_ok {
			where_segs = {{inspect.tilde(inspect.get(d, d.cwd), app.home), 0}}
		} else {
			where_segs = {{"-", nc.A_DIM}}
		}
	}
	ppid, uid := d.ppid, d.euid
	parent_name := ""
	if alive {
		ppid, uid = t.procs[i].ppid, t.procs[i].uid
	}
	if j, ok := t.by_pid[ppid]; ok {
		parent_name = ptree.name(&t.procs[j])
	}
	parent_segs := []Seg{{parent_name != "" ? parent_name : "-", parent_name != "" ? 0 : nc.A_DIM}, {fmt.tprintf("  pid %d", ppid), nc.A_DIM}}
	user_segs := []Seg{{user_name(&app.users, uid), 0}}
	if uid == app.my_uid {
		user_segs = {{user_name(&app.users, uid), 0}, {" (you)", nc.A_DIM}}
	}
	if !alive && !have {
		parent_segs, user_segs = {{"-", nc.A_DIM}}, {{"-", nc.A_DIM}}
	}

	// live
	cpu_s, mem_s, up_s := "-", "-", "-"
	cpu_attr, mem_attr := nc.A_DIM, nc.A_DIM
	if alive {
		p := &t.procs[i]
		if pct := t.cpu_pct[i]; pct >= 0 {
			cpu_s, cpu_attr = strings.concatenate({fmt_cpu(pct), "%"}, context.temp_allocator), nc.A_BOLD | attr_of(app, cpu_pair(pct))
		}
		if p.mem >= 0 {
			mem_s, mem_attr = fmt_proc_mem(p), nc.A_BOLD | attr_of(app, .Mem)
		}
		up_s = fmt_up(t.now_us - p.key.start_us)
	}

	live_w, snap_w := 14, 24
	id_w := min(42, cols - live_w)
	header_col(app, y, 0, id_w - 1, 6, where_label, where_segs)
	header_col(app, y + 1, 0, id_w - 1, 6, "parent", parent_segs)
	header_col(app, y + 2, 0, id_w - 1, 6, "user", user_segs)
	header_col(app, y, id_w, live_w, 3, "cpu", {{cpu_s, cpu_attr}})
	header_col(app, y + 1, id_w, live_w, 3, "mem", {{mem_s, mem_attr}})
	header_col(app, y + 2, id_w, live_w, 3, "up", {{up_s, up_s == "-" ? nc.A_DIM : 0}})
	if id_w + live_w + snap_w > cols {
		return
	}
	x := id_w + live_w
	threads, cpu := []Seg{{"…", nc.A_DIM}}, []Seg{{"…", nc.A_DIM}}
	switch {
	case have && d.task_ok:
		threads = {{fmt.tprintf("%d", d.threads), 0}, {fmt.tprintf("  %d running", d.running), nc.A_DIM}}
		cpu = {{inspect.fmt_cputime(d.cpu_user + d.cpu_sys), 0}}
	case have && d.cpu_ps:
		threads = {{"-", nc.A_DIM}}
		cpu = {{inspect.fmt_cputime(d.cpu_ps_ns), 0}, {" via ps", nc.A_DIM}}
	case have:
		threads, cpu = {{"-", nc.A_DIM}}, {{"-", nc.A_DIM}}
	}
	header_col(app, y, x, snap_w, 7, "threads", threads)
	header_col(app, y + 1, x, snap_w, 7, "cputime", cpu)
}

@(private = "file")
listed_sockets :: proc(s: ^inspect.Snap) -> int {
	return len(s.socks)
}

// "── Details ─ f Files 29 ─ n Network 8 ──────": the current view in reverse, the
// others with their key in cyan and their count when read.
@(private = "file")
draw_tabs :: proc(app: ^App, y, cols: int) {
	ins := &app.insp
	hl := app.g.hline
	put(app, y, 0, strings.repeat(hl, min(2, cols), context.temp_allocator), cols, nc.A_DIM)
	x := 2
	Tab :: struct {
		view:       Insp_View,
		key, label: string,
	}
	tabs := [3]Tab{{.Details, "esc", "Details"}, {.Files, "f", "Files"}, {.Network, "n", "Network"}}
	for tb in tabs {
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
		txt := fmt.tprintf(" %s%s ", tb.label, count)
		if tb.view == ins.view {
			put(app, y, x, txt, cols - x, nc.A_REVERSE | nc.A_BOLD)
			x += inspect.runes(txt)
		} else {
			put(app, y, x, " ", cols - x, nc.A_DIM)
			put(app, y, x + 1, tb.key, cols - x - 1, cyan(app))
			x += 1 + len(tb.key)
			put(app, y, x, txt, cols - x, nc.A_DIM)
			x += inspect.runes(txt)
		}
		if x < cols {
			put(app, y, x, hl, 1, nc.A_DIM)
		}
		x += 1
	}
	if x < cols {
		put(app, y, x, strings.repeat(hl, cols - x, context.temp_allocator), cols - x, nc.A_DIM)
	}
}

// --- bodies --------------------------------------------------------------------

@(private = "file")
gone_lines :: proc(app: ^App, out: ^[dynamic]Insp_Line, s: ^inspect.Snap) {
	text := s.id == .Reused ? "its PID is now another process; nothing read" : "it has exited; nothing read"
	append(out, L({text, attr_of(app, .Warn)}))
}

@(private = "file")
details_lines :: proc(app: ^App, s: ^inspect.Snap, w: int, wrap: bool) -> [dynamic]Insp_Line {
	out := make([dynamic]Insp_Line, context.temp_allocator)
	warn := attr_of(app, .Warn)
	if s.id != .Same {
		gone_lines(app, &out, s)
		return out
	}
	path := inspect.get(s, s.path)
	if s.argc < 0 {
		append(&out, L({"COMMAND", nc.A_BOLD}, {"  ", 0}, {inspect.get(s, s.args_msg), warn}))
	} else if s.argc == 0 {
		append(&out, L({"COMMAND", nc.A_BOLD}, {"  no arguments", nc.A_DIM}))
	} else {
		append(&out, L({"COMMAND", nc.A_BOLD}, {fmt.tprintf("  %d %s, as typed", s.argc, s.argc == 1 ? "arg" : "args"), nc.A_DIM}))
	}
	for &a, k in s.args {
		v := inspect.get(s, a.v)
		idx := Seg{fmt.tprintf("%s ", lpad(fmt.tprintf("%d", k), 3)), nc.A_DIM}
		mark := a.cut ? fmt.tprintf("  [first %d bytes]", inspect.ARG_MAX_BYTES) : ""
		switch {
		case k == 0 && s.path_ok && v == path:
			append(&out, L(idx, {inspect.base_name(path), nc.A_BOLD}, {"  (the path below)", nc.A_DIM}))
		case wrap || inspect.runes(v) + inspect.runes(mark) <= w - 4:
			append(&out, L(idx, {v, k == 0 ? nc.A_BOLD : 0}, {mark, nc.A_DIM}, indent = 4))
		case:
			n := fmt.tprintf("  %d ch", a.runes)
			append(&out, L(idx, {inspect.cut(v, max(1, w - 4 - len(n))), k == 0 ? nc.A_BOLD : 0}, {n, nc.A_DIM}))
		}
	}
	if s.argc > len(s.args) {
		append(&out, L({fmt.tprintf("    showing %d of %d arguments", len(s.args), s.argc), warn}))
	}
	append(&out, L())
	append(&out, L({"PATH", nc.A_BOLD}))
	if s.path_ok {
		pieces := make([dynamic]string, context.temp_allocator)
		inspect.wrap_soft(path, w - 4, &pieces)
		for piece in pieces {
			append(&out, L({"    ", 0}, {piece, 0}))
		}
	} else {
		append(&out, L({"    ", 0}, {path, warn}))
	}
	if s.cwd_ok {
		append(&out, L({"CWD ", nc.A_BOLD}, {inspect.tilde(inspect.get(s, s.cwd), app.home), 0}, indent = 4))
	} else {
		append(&out, L({"CWD ", nc.A_BOLD}, {inspect.get(s, s.cwd), warn}))
	}
	if s.task_ok {
		append(&out, L({"THREADS ", nc.A_BOLD}, {fmt.tprintf("%d", s.threads), 0}, {fmt.tprintf("  %d running now", s.running), nc.A_DIM}))
		append(&out, L({"CPU TIME ", nc.A_BOLD}, {inspect.fmt_cputime(s.cpu_user + s.cpu_sys), 0}, {fmt.tprintf("  user %s %s system %s", inspect.fmt_cputime(s.cpu_user), app.g.dot, inspect.fmt_cputime(s.cpu_sys)), nc.A_DIM}, indent = 9))
	} else {
		why := inspect.get(s, s.task_msg)
		append(&out, L({"THREADS ", nc.A_BOLD}, {"unavailable: ", warn}, {why, warn}, indent = 8))
		if s.cpu_ps {
			append(&out, L({"CPU TIME ", nc.A_BOLD}, {inspect.fmt_cputime(s.cpu_ps_ns), 0}, {fmt.tprintf("  via ps, %.0fs old %s user + system", s.cpu_ps_age, app.g.dot), nc.A_DIM}, indent = 9))
		} else {
			append(&out, L({"CPU TIME ", nc.A_BOLD}, {"unavailable: ", warn}, {why, warn}, indent = 9))
		}
	}
	return out
}

@(private = "file")
files_lines :: proc(app: ^App, s: ^inspect.Snap, w: int, wrap: bool) -> [dynamic]Insp_Line {
	out := make([dynamic]Insp_Line, context.temp_allocator)
	if s.id != .Same {
		gone_lines(app, &out, s)
		return out
	}
	if len(s.fds) == 0 {
		append(&out, L({inspect.get(s, s.msg), s.msg_kind == .Dim ? nc.A_DIM : attr_of(app, .Warn)}))
		return out
	}
	k := inspect.kind_counts(s.fds[:])
	cells := inspect.kind_cells(k, w)
	block := app.g.braille ? "█" : "#"
	bar := make([dynamic]Seg, context.temp_allocator)
	legend := make([dynamic][]Seg, context.temp_allocator)
	names := [inspect.File_Kind]string{.File = "files", .Socket = "sockets", .Pipe = "pipes", .Other = "other"}
	for n, kind in cells {
		if n > 0 {
			append(&bar, Seg{strings.repeat(block, n, context.temp_allocator), kind_attr(app, kind)})
			append(&legend, slice.clone([]Seg{{block, kind_attr(app, kind)}, {fmt.tprintf(" %d %s", k[kind], names[kind]), 0}}, context.temp_allocator))
		}
	}
	append(&out, Insp_Line{bar[:], 0})
	flow(&out, legend[:], w, "   ")
	switch s.io {
	case .Measured:
		append(&out, L({"disk I/O ", nc.A_DIM}, {fmt.tprintf("read %s %s wrote %s", human_bytes(i64(s.io_read)), app.g.dot, human_bytes(i64(s.io_write))), 0}, {fmt.tprintf(" in %.0f s %s whole process %s open is not in use", s.io_secs, app.g.dot, app.g.dot), nc.A_DIM}, indent = 9))
	case .First:
		append(&out, L({"disk I/O ", nc.A_DIM}, {fmt.tprintf("r again to measure %s whole process %s open is not in use", app.g.dot, app.g.dot), nc.A_DIM}, indent = 9))
	case .Unread:
		append(&out, L({fmt.tprintf("disk I/O could not be read %s open is not in use", app.g.dot), nc.A_DIM}))
	}
	if s.capped {
		append(&out, L({fmt.tprintf("first %d shown; more are not listed", inspect.MAX_FDS), attr_of(app, .Warn)}))
	}
	append(&out, L({"  FD MODE TYPE   NAME", nc.A_DIM}))
	noted := false
	for &f in s.fds {
		kind := inspect.file_kind(f.kind)
		mode := f.has_mode ? inspect.mode_of(f.openflags) : ""
		lead := Seg{fmt.tprintf("%s %s ", lpad(fmt.tprintf("%d", f.fd), 4), pad(mode, 4)), nc.A_DIM}
		typ := Seg{pad(inspect.fd_type_name(f.kind), 7), kind_attr(app, kind)}
		name := Seg{"", 0}
		switch {
		case kind == .File && f.name_ok:
			v := inspect.from_app(inspect.tilde(inspect.get(s, f.name), app.home))
			name.t = wrap ? v : inspect.mid(v, max(1, w - 18))
		case kind == .File:
			name = {"(path not readable)", nc.A_DIM}
		case kind == .Socket && !noted:
			noted = true
			name = {"n shows TCP/UDP", nc.A_DIM}
		}
		append(&out, L(lead, typ, name, indent = 17))
	}
	return out
}

@(private = "file")
net_lines :: proc(app: ^App, s: ^inspect.Snap, w: int) -> [dynamic]Insp_Line {
	out := make([dynamic]Insp_Line, context.temp_allocator)
	warn := attr_of(app, .Warn)
	if s.id != .Same {
		gone_lines(app, &out, s)
		return out
	}
	if !s.net_ok {
		append(&out, L({inspect.get(s, s.msg), warn}))
		return out
	}
	n := &s.counts
	if len(s.socks) == 0 {
		switch {
		case n.sockets == 0:
			append(&out, L({"no sockets", 0}))
		case n.unread == n.sockets:
			append(&out, L({fmt.tprintf("%d sockets could not be read", n.unread), warn}))
		case:
			append(&out, L({"no TCP or UDP sockets", 0}))
		}
		if n.unix > 0 || n.other > 0 {
			append(&out, L({fmt.tprintf("%d local (unix) and %d other sockets: counted, not listed", n.unix, n.other), nc.A_DIM}))
		}
		if n.capped {
			append(&out, L({fmt.tprintf("only the first %d file descriptors were checked", inspect.MAX_FDS), warn}))
		}
		return out
	}
	l, cn, u := inspect.net_summary(s.socks[:])
	parts := make([dynamic][]Seg, context.temp_allocator)
	num :: proc(parts: ^[dynamic][]Seg, n: int, label: string, attr: c.int) {
		append(parts, slice.clone([]Seg{{fmt.tprintf("%d", n), nc.A_BOLD}, {label, attr}}, context.temp_allocator))
	}
	num(&parts, l, " listening", nc.A_DIM)
	num(&parts, cn, " connected", nc.A_DIM)
	num(&parts, u, " UDP", nc.A_DIM)
	if other := len(s.socks) - l - cn - u; other > 0 {
		num(&parts, other, " other IP", nc.A_DIM)
	}
	num(&parts, n.unix, " unix, not listed", nc.A_DIM)
	if n.unread > 0 {
		num(&parts, n.unread, " could not be read", warn)
	}
	flow(&out, parts[:], w, "   ")
	if n.capped {
		append(&out, L({fmt.tprintf("only the first %d file descriptors were checked", inspect.MAX_FDS), warn}))
	}
	append(&out, L())
	wide := w >= 72
	if wide {
		append(&out, L({"PROTO  FD    STATE        LOCAL              REMOTE / SCOPE", nc.A_DIM}))
	} else {
		append(&out, L({"PROTO STATE       LOCAL           REMOTE / SCOPE", nc.A_DIM}))
	}
	socks := slice.clone(s.socks[:], context.temp_allocator)
	slice.sort_by(socks, proc(a, b: inspect.Socket) -> bool {
		x, y := a, b
		ra, rb := inspect.socket_rank(&x), inspect.socket_rank(&y)
		return ra < rb || (ra == rb && a.fd < b.fd)
	})
	for &sk in socks {
		v6 := sk.v6
		local := inspect.fmt_endpoint(sk.laddr, sk.lport, v6)
		far := Seg{"no peer", nc.A_DIM}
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
			far = {inspect.fmt_endpoint(sk.faddr, sk.fport, v6), 0}
		}
		state := sk.proto == .Tcp ? inspect.tcp_state_name(sk.state) : "-"
		local_w := wide ? 19 : 16
		lc := inspect.runes(local) < local_w ? pad(local, local_w) : strings.concatenate({local, " "}, context.temp_allocator)
		if wide {
			append(&out, L({pad(inspect.proto_label(&sk), 7), nc.A_DIM}, {pad(fmt.tprintf("fd%d", sk.fd), 6), nc.A_DIM}, {pad(state, 13), state_attr(app, &sk)}, {lc, 0}, far, indent = 26))
		} else {
			append(&out, L({pad(inspect.proto_label(&sk), 6), nc.A_DIM}, {pad(state, 12), state_attr(app, &sk)}, {lc, 0}, far, indent = 18))
		}
	}
	return out
}

// The inspector in place of the process list.
draw_inspector :: proc(app: ^App, y, h, cols: int) {
	ins := &app.insp
	if h <= 0 {
		return
	}
	draw_title(app, y, cols)
	body_y := y + 1
	if h >= 9 {
		draw_header(app, y + 1, cols)
		body_y = y + 4
	}
	if body_y >= y + h {
		return
	}
	draw_tabs(app, body_y, cols)
	body_y += 1
	body_h := y + h - body_y
	ins.page = max(1, body_h)
	if body_h <= 0 {
		return
	}
	if ins.taken[ins.view] == 0 {
		state, _ := read_state(app, true)
		put(app, body_y, 0, state, cols, nc.A_DIM)
		return
	}
	s := &ins.snaps[ins.view]
	lines: [dynamic]Insp_Line
	switch ins.view {
	case .Details:
		lines = details_lines(app, s, cols, ins.wrap)
	case .Files:
		lines = files_lines(app, s, cols, ins.wrap)
	case .Network:
		lines = net_lines(app, s, cols)
	}
	if s.truncated {
		append(&lines, L({"more not shown (size limit)", attr_of(app, .Warn)}))
	}
	rows := to_rows(lines[:], cols, ins.wrap)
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

inspector_footer :: proc(app: ^App) -> string {
	w := app.insp.wrap ? "w cut long values" : "w wrap long values"
	switch app.insp.view {
	case .Details:
		return fmt.tprintf("esc back  f files  n network  %s  r refresh  %s scroll", w, app.g.keys)
	case .Files:
		return fmt.tprintf("esc details  n network  %s  r refresh  %s scroll", w, app.g.keys)
	case .Network:
		return fmt.tprintf("esc details  f files  %s  r refresh  %s scroll", w, app.g.keys)
	}
	return ""
}
