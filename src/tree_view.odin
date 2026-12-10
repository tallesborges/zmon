package zmon

import "core:c"
import "core:fmt"
import "core:strings"
import "core:time"

import nc "../curses"
import "../fallback"
import "../ptree"

TREE_WIDE_MIN :: 40 // narrower panes drop the UP column; the detail line still has it
GUTTER_W :: 1 // the selected row's cursor mark
BAR_W :: 9 // a memory bar: 1 gap + 8 cells
BAR_W_WIDE :: 13 // from BAR_WIDE_MIN columns: 1 gap + 12 cells
BAR_WIDE_MIN :: 90
BAR_NAME_MIN :: 14 // bars only while the name keeps this many columns
PID_W :: 6 // " 99999"
USER_W :: 9 // " " + 8 characters of the user name
WAIT_W :: 7 // " 999ms", " 12.3s", and the header "WAIT ↓"
DISK_W :: 7 // " 1141M", and the header "DISK ↓"
IO_W :: WAIT_W + DISK_W

// Monotonic time for the process model: CPU %, rerank cadence, and navigation holds.
mono_ns :: proc(app: ^App) -> i64 {
	return i64(time.tick_diff(app.t0, time.tick_now())) + 1 // > 0: 0 means "never"
}

// Native read every second; ps fallback values (RSS, CPU over the last ps interval) are
// filled into the denied processes before the model sees them. A new ps query starts
// every fallback.INTERVAL_NS when one is not running and some process is denied.
sample_procs :: proc(app: ^App) {
	app.procs_ok = collect(&app.col, &app.snap)
	if !app.procs_ok {
		return
	}
	now := mono_ns(app)
	fallback.fill(&app.psc, app.snap[:], now)
	ptree.update(&app.tree, app.snap[:], now, time.to_unix_nanoseconds(time.now()) / 1000)
	if app.searching {
		ptree.search_refresh(&app.tree, &app.search)
	}
	end_after_sample(app)
	if ps_active(&app.psq) || now < app.ps_next_ns {
		return
	}
	app.ps_next_ns = now + fallback.INTERVAL_NS
	fallback.wanted(app.snap[:], &app.ps_keys)
	if len(app.ps_keys) > 0 && !ps_start(&app.psq, app.ps_keys[:], now) {
		fallback.failed(&app.psc)
	}
}

// Reads a running ps query; on its end, applies or records the failure. Called after
// every poll(); never blocks.
service_ps :: proc(app: ^App) {
	q := &app.psq
	if !ps_active(q) {
		return
	}
	switch ps_step(q) {
	case .Running:
		if mono_ns(app) - q.start_ns > fallback.TIMEOUT_NS {
			ps_kill(q)
			fallback.failed(&app.psc)
		}
	case .Ok:
		rows := make([dynamic]fallback.Row, context.temp_allocator)
		if fallback.parse(string(q.out[:]), &rows) {
			fallback.apply(&app.psc, q.keys[:], rows[:], q.start_ns)
		} else {
			fallback.failed(&app.psc)
		}
	case .Empty:
		fallback.apply(&app.psc, q.keys[:], {}, q.start_ns)
	case .Failed:
		fallback.failed(&app.psc)
	}
}

// Memory cell: "R 232M" when it is RSS from ps, so it is not read as footprint.
fmt_proc_mem :: proc(p: ^ptree.Proc) -> string {
	if p.ps && p.mem >= 0 {
		return strings.concatenate({"R ", fmt_mem(p.mem)}, context.temp_allocator)
	}
	return fmt_mem(p.mem)
}

// Tree memory (a process and its descendants), labeled like a group total: the footprint
// sum when any member has one (">=" when not all do; RSS is never added in), else the
// RSS sum as "R" (">=" when not all have it), else "-".
fmt_tree_mem :: proc(app: ^App, tot: ptree.Total) -> string {
	switch {
	case tot.mem_n > 0:
		return fmt_total(app, tot.mem_n, tot.n, fmt_mem(tot.mem))
	case tot.rss_n > 0:
		return strings.concatenate({"R ", fmt_total(app, tot.rss_n, tot.n, fmt_mem(tot.rss))}, context.temp_allocator)
	}
	return "-"
}

// Group memory: the footprint total when any member has one; RSS only when no member
// does (labeled R); RSS is never added to footprint.
fmt_group_mem :: proc(app: ^App, g: ^ptree.Group) -> string {
	switch {
	case g.mem_known > 0:
		return fmt_total(app, g.mem_known, g.count, fmt_mem(g.mem))
	case g.rss_known > 0:
		return strings.concatenate({"R ", fmt_total(app, g.rss_known, g.count, fmt_mem(g.rss))}, context.temp_allocator)
	}
	return "-"
}

fmt_cpu :: proc(pct: f64) -> string {
	switch {
	case pct < 0:
		return "-"
	case pct < 9.95:
		return fmt.tprintf("%.1f", pct)
	}
	return fmt.tprintf("%.0f", pct)
}

// Wait per second: "0", "4ms", "709ms", "1.2s" (several threads can wait at once).
fmt_wait :: proc(ms: f64) -> string {
	switch {
	case ms < 0:
		return "-"
	case ms < 0.5:
		return "0"
	case ms < 999.5:
		return fmt.tprintf("%.0fms", ms)
	}
	return fmt.tprintf("%.1fs", ms / 1000)
}

// Disk bytes per second, read and written together; < 0 when either is unknown.
disk_bps :: proc(t: ^ptree.Tree, i: int) -> f64 {
	rd, wr := t.rd_bps[i], t.wr_bps[i]
	return rd < 0 || wr < 0 ? -1 : rd + wr
}

// MB/s (10^6 bytes) in a list cell: "0" (below 0.05), "0.4M", "36M", "1141M", "12.3G".
fmt_rate :: proc(mbs: f64) -> string {
	switch {
	case mbs < 0:
		return "-"
	case mbs < 0.05:
		return "0"
	case mbs < 9.95:
		return fmt.tprintf("%.1fM", mbs)
	case mbs < 9999.5:
		return fmt.tprintf("%.0fM", mbs)
	}
	return fmt.tprintf("%.1fG", mbs / 1000)
}

// MB/s without the unit: "0", "0.4", "666", "12345".
fmt_rate_plain :: proc(mbs: f64) -> string {
	if mbs >= 9.95 {
		return fmt.tprintf("%.0f", mbs)
	}
	return strings.trim_suffix(fmt_rate(mbs), "M")
}

// Wait per second: yellow from 100 ms (a tenth of each second ready but not on a core),
// red from 500 ms.
wait_pair :: proc(ms: f64) -> Pair {
	switch {
	case ms >= 500:
		return .Hot
	case ms >= 100:
		return .Warn
	}
	return .None
}

fmt_mem :: proc(b: i64) -> string {
	mib := f64(b) / (1 << 20)
	switch {
	case b < 0:
		return "-"
	case b < 1 << 20:
		return fmt.tprintf("%dK", b >> 10)
	case mib < 999.5:
		return fmt.tprintf("%.0fM", mib)
	}
	return fmt.tprintf("%.1fG", mib / 1024)
}

fmt_age :: proc(us: i64, long := false) -> string {
	s := max(us, 0) / 1_000_000
	m, h, d := s / 60, s / 3600, s / 86400
	if long {
		switch {
		case d > 0:
			return fmt.tprintf("%dd%02dh", d, h % 24)
		case h > 0:
			return fmt.tprintf("%dh%02dm", h, m % 60)
		case m > 0:
			return fmt.tprintf("%dm%02ds", m, s % 60)
		}
		return fmt.tprintf("%ds", s)
	}
	switch {
	case d > 0:
		return fmt.tprintf("%dd", d)
	case h > 0:
		return fmt.tprintf("%dh", h)
	case m > 0:
		return fmt.tprintf("%dm", m)
	}
	return fmt.tprintf("%ds", s)
}

// Live process tree: optional header, rows, and (with detail) a detail line for the
// selection, in w columns from x0. pad: blank columns kept at the right (inside a frame);
// the selected row's band still spans w.
draw_tree :: proc(app: ^App, y, h, w: int, x0 := 0, pad := 0, detail := true) {
	t := &app.tree
	if h <= 0 {
		return
	}
	cols := w - pad
	if !app.procs_ok && len(t.rows) == 0 {
		put(app, y, x0, "process list unavailable", cols, nc.A_DIM)
		return
	}
	has_detail, has_header := detail && h >= 2, h >= 4
	visible := h - int(has_detail) - int(has_header)
	app.tree_h = visible

	// MEM fits "R 232M" plus a space. In the tree it is the tree memory: "R ≥232M", and a
	// wider "TREE MEM" header.
	wide := cols >= TREE_WIDE_MIN
	cpu_w, mem_w, up_w := 5, 7, 0
	if wide {
		cpu_w, mem_w, up_w = 6, 7, 6
	}
	mem_name := "MEM"
	if !t.flat {
		mem_w, mem_name = wide ? 11 : 8, wide ? "TREE MEM" : "TREE"
	}
	// A 1-column gutter holds the cursor mark of the selected row.
	name_w := cols - GUTTER_W - cpu_w - mem_w - up_w
	// PID and USER after the name, and WAIT and DISK after CPU, while the name keeps room:
	// USER goes first when the pane narrows, then WAIT and DISK, then PID. All are also in
	// the Selected panel.
	pid_w, io_w, user_w := 0, 0, 0
	if name_w - PID_W >= 12 {
		pid_w = PID_W
		if name_w - PID_W - IO_W >= BAR_NAME_MIN {
			io_w = IO_W
		}
		if io_w > 0 && name_w - PID_W - io_w - USER_W >= 14 {
			user_w = USER_W
		}
	}
	name_w -= pid_w + io_w + user_w
	// Memory bars after MEM, only when the name keeps room: the numbers go before bars.
	bar_w := 0
	if want := cols >= BAR_WIDE_MIN ? BAR_W_WIDE : BAR_W; name_w - want >= BAR_NAME_MIN {
		bar_w = want
	}
	name_w -= bar_w
	row_y := y
	if has_header {
		cpu_h := t.sort == .Cpu ? fmt.tprintf("CPU %s", app.g.down) : "CPU%"
		mem_h := t.sort == .Mem ? fmt.tprintf("%s %s", mem_name, app.g.down) : mem_name
		wait_h := t.sort == .Wait ? fmt.tprintf("WAIT %s", app.g.down) : "WAIT"
		disk_h := t.sort == .Disk ? fmt.tprintf("DISK %s", app.g.down) : "DISK"
		io_h := io_w > 0 ? strings.concatenate({fit(wait_h, WAIT_W, true), fit(disk_h, DISK_W, true)}, context.temp_allocator) : ""
		hdr := strings.concatenate({" ", fit("PROCESS", name_w), fit(pid_w > 0 ? "PID" : "", pid_w, true), fit(user_w > 0 ? " USER" : "", user_w), fit(cpu_h, cpu_w, true), io_h, fit(mem_h, mem_w, true), fit("", bar_w), fit(up_w > 0 ? "UP" : "", up_w, true)}, context.temp_allocator)
		put(app, row_y, x0, hdr, cols, nc.A_BOLD)
		row_y += 1
	}

	step := cols >= 60 ? 2 : 1 // indent per tree level
	ptree.scroll(t, visible)
	shown := min(visible, len(t.rows) - t.top)
	scale := 0.0
	if bar_w > 0 {
		for i in 0 ..< shown {
			if v, _, ok := bar_value(t, t.rows[t.top + i]); ok {
				scale = max(scale, v)
			}
		}
	}
	for i in 0 ..< shown {
		ri := t.top + i
		r := t.rows[ri]
		p := &t.procs[r.idx]
		sel := ri == t.sel_row
		yy := row_y + i
		cell :: proc(app: ^App, p: Pair, sel: bool, flags: c.int = 0) -> c.int {
			return attr_of(app, sel ? on_sel(p) : p) | flags | (sel ? nc.A_BOLD : 0)
		}
		if sel {
			// A quiet band (256 colors) and the cursor mark in the gutter, so the row
			// stays clear without color too.
			put(app, yy, x0, strings.repeat(" ", w, context.temp_allocator), w, attr_of(app, .Sel))
			put(app, yy, x0, app.g.cursor, 1, attr_of(app, .Mem_S) | nc.A_BOLD)
		}
		label: string
		if t.flat {
			label = fit(ptree.name(p), name_w)
		} else {
			marker := " "
			if ptree.kid_count(t, r.idx) > 0 {
				marker = ptree.is_expanded(t, r.idx) ? app.g.open : app.g.closed
			}
			indent := strings.repeat(" ", min(r.depth * step, name_w / 2), context.temp_allocator)
			label = fit(strings.concatenate({indent, marker, " ", ptree.name(p)}, context.temp_allocator), name_w)
		}
		x := x0 + GUTTER_W
		put(app, yy, x, label, name_w, cell(app, .None, sel))
		x += name_w
		if pid_w > 0 {
			put(app, yy, x, fit(fmt.tprintf("%d", p.key.pid), pid_w, true), pid_w, cell(app, .None, sel, nc.A_DIM))
			x += pid_w
		}
		if user_w > 0 {
			user := strings.concatenate({" ", user_name(&app.users, p.uid)}, context.temp_allocator)
			put(app, yy, x, fit(user, user_w), user_w, cell(app, .None, sel, p.uid == app.my_uid ? 0 : nc.A_DIM)) // other users dim
			x += user_w
		}
		// CPU: color only when a process works. A measured idle 0.0 is faint; unknown is
		// "-", dim.
		pct := t.cpu_pct[r.idx]
		cpu_pr, cpu_flags := cpu_pair(pct), c.int(0)
		switch {
		case pct < 0:
			cpu_pr, cpu_flags = .None, nc.A_DIM
		case pct < 0.05:
			cpu_pr = .Faint
			if !app.track {
				cpu_pr, cpu_flags = .None, nc.A_DIM
			}
		}
		put(app, yy, x, fit(fmt_cpu(pct), cpu_w, true), cpu_w, cell(app, cpu_pr, sel, cpu_flags))
		x += cpu_w
		if io_w > 0 {
			// WAIT and DISK (read + write): empty when calm (rounds to 0), "·" when macOS
			// does not let us read the process, "-" before its second reading.
			readable := p.run_ns >= 0
			cells := [2]struct {
				v: f64,
				w: int,
			}{{t.wait_ms[r.idx], WAIT_W}, {disk_bps(t, r.idx) / 1e6, DISK_W}}
			for ic, k in cells {
				text, pr, flags := "", Pair.None, c.int(0)
				switch {
				case ic.v < 0:
					text, flags = readable ? "-" : app.g.dot, nc.A_DIM
				case k == 0:
					text, pr = fmt_wait(ic.v), wait_pair(ic.v)
				case:
					text, pr = fmt_rate(ic.v), io_pair(ic.v)
				}
				if text == "0" {
					text = ""
				}
				put(app, yy, x, fit(text, ic.w, true), ic.w, cell(app, pr, sel, flags))
				x += ic.w
			}
		}
		draw_mem_cell(app, yy, x, mem_w, t, r, sel)
		x += mem_w
		if bar_w > 0 {
			if v, rss, ok := bar_value(t, r); ok && scale > 0 {
				draw_mem_bar(app, yy, x + 1, bar_w - 1, v / scale, rss, sel)
			}
			x += bar_w
		}
		if up_w > 0 {
			put(app, yy, x, fit(fmt_age(t.now_us - p.key.start_us), up_w, true), up_w, cell(app, .None, sel, nc.A_DIM))
		}
	}

	if !has_detail {
		return
	}
	text, ok := detail_text(app)
	put(app, y + h - 1, x0, text, cols, ok ? nc.A_BOLD : nc.A_DIM)
}

// The selected process in one line, most useful first so a narrow pane cuts the least
// useful part: "pid 123 · up 2d04h · 0 children · ppid 99 · user someone"; the tree adds
// self, desc, and tree memory. ok = false: nothing is selected.
detail_text :: proc(app: ^App) -> (text: string, ok: bool) {
	t := &app.tree
	i, sel := ptree.selected(t)
	if !sel {
		return "no process selected", false
	}
	p := &t.procs[i]
	k := ptree.kid_count(t, i)
	d := app.g.dot
	// Most useful first, so a narrow pane cuts the least useful part. The tree adds the
	// memory of the process, of its descendants, and of both.
	tree := ""
	if !t.flat {
		all, desc := t.sub[i], ptree.descendants(t, i)
		desc_s := desc.n == 0 ? "none" : fmt_tree_mem(app, desc)
		tree = fmt.tprintf(" %s self %s %s desc %s %s tree %s", d, fmt_proc_mem(p), d, desc_s, d, fmt_tree_mem(app, all))
		if all.mem_n > 0 && all.rss_n > 0 {
			tree = fmt.tprintf("%s %s RSS %s of %d via ps, not added", tree, d, fmt_mem(all.rss), all.rss_n)
		}
		if u := all.n - all.mem_n - all.rss_n; u > 0 && all.n > 1 {
			tree = fmt.tprintf("%s %s %d of %d unread", tree, d, u, all.n)
		}
	}
	text = fmt.tprintf("pid %d %s up %s%s %s %d %s %s ppid %d %s user %s", p.key.pid, d, fmt_age(t.now_us - p.key.start_us, long = true), tree, d, k, k == 1 ? "child" : "children", d, p.ppid, d, user_name(&app.users, p.uid))
	switch {
	case p.ps:
		text = fmt.tprintf("%s %s via ps: MEM is RSS, CPU over 5 s", text, d)
	case p.mem < 0 && p.denied && p.key.pid > 0 && app.psc.status == .Failed:
		text = fmt.tprintf("%s %s metrics: no access (ps failed)", text, d)
	case p.mem < 0:
		text = fmt.tprintf("%s %s metrics: no access", text, d)
	}
	if !app.procs_ok {
		text = fmt.tprintf("%s %s stale: read failed", text, d)
	}
	return text, true
}

// Search prompt on the footer row: "/query_  12 matches  enter show  esc cancel".
draw_prompt :: proc(app: ^App, y, cols: int) {
	s := &app.search
	q := ptree.query(s)
	n := len(s.matches)
	status: string
	switch {
	case q == "":
		status = "name or PID"
	case n == 0:
		status = "no matches"
	case:
		status = fmt.tprintf("%d %s", n, n == 1 ? "match" : "matches")
	}
	grouped := len(s.groups) < n
	hint := grouped ? fmt.tprintf("  enter show  %s group  esc cancel", app.g.fold) : "  enter show  esc cancel"
	// Keep the end of the query visible: it is what was just typed.
	qw := max(1, cols - 2 - 2 - len(status))
	runes := strings.rune_count(q)
	if runes > qw {
		skip := runes - qw
		for _, i in q {
			if skip == 0 {
				q = q[i:]
				break
			}
			skip -= 1
		}
	}
	put(app, y, 0, "/", cols, nc.A_BOLD)
	put(app, y, 1, q, cols - 1)
	x := 1 + strings.rune_count(q)
	put(app, y, x, " ", cols - x, nc.A_REVERSE) // cursor
	x += 3
	put(app, y, x, status, cols - x, n == 0 && q != "" ? attr_of(app, .Warn) : nc.A_BOLD)
	x += len(status)
	if x + strings.rune_count(hint) > cols {
		hint = "  enter show  esc cancel"
	}
	if x + strings.rune_count(hint) <= cols {
		put(app, y, x, hint, cols - x, nc.A_DIM)
	}
}

// A group total: "-" when no member has a reading, a leading ">=" mark when only some
// do (the sum is then a lower bound), else the plain sum.
fmt_total :: proc(app: ^App, known, count: int, sum: string) -> string {
	switch {
	case known == 0:
		return "-"
	case known < count:
		return strings.concatenate({app.g.atleast, sum}, context.temp_allocator)
	}
	return sum
}

// Match list shown in place of the tree while searching. Hits are grouped by exact name:
// "▸ zsh ×7" is a group row with summed CPU and MEM; a name with one hit is a plain row.
draw_matches :: proc(app: ^App, y, h, cols: int) {
	t, s := &app.tree, &app.search
	if h <= 0 {
		return
	}
	if len(s.entries) == 0 {
		msg := ptree.query(s) == "" ? "type a name or PID; esc to go back" : "no matches"
		put(app, y, 0, msg, cols, nc.A_DIM)
		return
	}
	has_detail, has_header := h >= 2, h >= 4
	visible := h - int(has_detail) - int(has_header)
	app.tree_h = visible

	pid_w, cpu_w, mem_w, up_w := 7, 0, 0, 0
	switch {
	case cols >= TREE_WIDE_MIN:
		cpu_w, mem_w, up_w = 7, 8, 6
	case cols >= 30:
		cpu_w, mem_w = 6, 7
	}
	name_w := cols - pid_w - cpu_w - mem_w - up_w
	row_y := y
	if has_header {
		hdr := strings.concatenate({fit("MATCH", name_w), fit("PID", pid_w, true), fit(cpu_w > 0 ? "CPU%" : "", cpu_w, true), fit(mem_w > 0 ? "MEM" : "", mem_w, true), fit(up_w > 0 ? "UP" : "", up_w, true)}, context.temp_allocator)
		put(app, row_y, 0, hdr, cols, nc.A_BOLD)
		row_y += 1
	}
	ptree.search_scroll(s, visible)
	for i in 0 ..< min(visible, len(s.entries) - s.top) {
		r := s.top + i
		e := s.entries[r]
		g := &s.groups[e.group]
		label, pid, cpu, mem, up: string
		if e.member < 0 {
			// The count stays visible: the name is cut first.
			marker := g.name in s.expanded ? app.g.open : app.g.closed
			count := fmt.tprintf(" %s%d", app.g.times, g.count)
			gname := ptree.name_str(&g.name)
			nm := fit(gname, min(strings.rune_count(gname), max(0, name_w - 2 - strings.rune_count(count))))
			label = strings.concatenate({marker, " ", nm, count}, context.temp_allocator)
			cpu = fmt_total(app, g.cpu_known, g.count, fmt_cpu(g.cpu))
			mem = fmt_group_mem(app, g)
		} else {
			idx := s.matches[e.member].idx
			p := &t.procs[idx]
			indent := g.count > 1 ? "    " : "  "
			label = strings.concatenate({indent, ptree.name(p)}, context.temp_allocator)
			pid = fmt.tprintf("%d", p.key.pid)
			cpu, mem = fmt_cpu(t.cpu_pct[idx]), fmt_proc_mem(p)
			up = fmt_age(t.now_us - p.key.start_us)
		}
		line := strings.concatenate({
			fit(label, name_w),
			fit(pid, pid_w, true),
			fit(cpu_w > 0 ? cpu : "", cpu_w, true),
			fit(mem_w > 0 ? mem : "", mem_w, true),
			fit(up_w > 0 ? up : "", up_w, true),
		}, context.temp_allocator)
		put(app, row_y + i, 0, line, cols, r == s.row ? sel_line_attr(app) : 0)
	}
	if has_detail {
		draw_match_detail(app, y + h - 1, cols)
	}
}

// Detail line for the highlighted row. A process: PID, uptime, and its ancestors,
// nearest first, so a narrow pane cuts the farthest ones. A group: count and totals,
// and how many members could be read when not all.
draw_match_detail :: proc(app: ^App, y, cols: int) {
	t, s := &app.tree, &app.search
	e, ok := ptree.search_entry(s)
	if !ok {
		return
	}
	d := app.g.dot
	b := strings.builder_make(context.temp_allocator)
	if e.member < 0 {
		g := &s.groups[e.group]
		cpu := fmt_total(app, g.cpu_known, g.count, fmt_cpu(g.cpu))
		fmt.sbprintf(&b, "%d %s %s CPU %s %s MEM %s", g.count, ptree.name_str(&g.name), d, cpu, d, fmt_group_mem(app, g))
		switch {
		case g.rss_known > 0 && g.mem_known > 0:
			fmt.sbprintf(&b, " %s RSS %s of %d via ps", d, fmt_mem(g.rss), g.rss_known)
		case g.rss_known > 0:
			fmt.sbprintf(&b, " %s via ps: MEM is RSS", d)
		}
		mem_known := g.mem_known + g.rss_known
		switch {
		case g.cpu_known == 0 && mem_known == 0:
			fmt.sbprintf(&b, " %s no access", d)
		case g.cpu_known == mem_known && g.cpu_known < g.count:
			fmt.sbprintf(&b, " %s %d of %d read", d, g.cpu_known, g.count)
		case g.cpu_known < g.count || mem_known < g.count:
			fmt.sbprintf(&b, " %s read CPU %d/%d MEM %d/%d", d, g.cpu_known, g.count, mem_known, g.count)
		}
		put(app, y, 0, strings.to_string(b), cols, nc.A_BOLD)
		return
	}
	i := s.matches[e.member].idx
	p := &t.procs[i]
	fmt.sbprintf(&b, "pid %d %s up %s", p.key.pid, d, fmt_age(t.now_us - p.key.start_us, long = true))
	sep := fmt.tprintf(" %s ", d)
	for a, n := t.parent[i], 0; a >= 0 && n < 3; a, n = t.parent[a], n + 1 {
		strings.write_string(&b, sep)
		if n == 0 {
			strings.write_string(&b, "in ")
		}
		strings.write_string(&b, ptree.name(&t.procs[a]))
		sep = fmt.tprintf(" %s ", app.g.up)
	}
	put(app, y, 0, strings.to_string(b), cols, nc.A_BOLD)
}

// Keys while the search prompt is open. Printable keys are query text, never commands.
handle_search_key :: proc(app: ^App, ch: c.int) {
	t, s := &app.tree, &app.search
	switch ch {
	case 27: // esc: back to the tree, unchanged
		app.searching = false
	case nc.KEY_ENTER, '\n', '\r':
		if ptree.search_enter(t, s) {
			app.searching = false
			ptree.navigated(t, mono_ns(app)) // the revealed row holds its place
		}
	case nc.KEY_RIGHT:
		ptree.search_right(t, s)
	case nc.KEY_LEFT:
		ptree.search_left(t, s)
	case nc.KEY_BACKSPACE, 127, 8:
		ptree.search_backspace(t, s)
	case 21: // ctrl-u
		ptree.search_set(t, s, "")
	case nc.KEY_UP, 16: // ctrl-p
		ptree.search_move(t, s, -1)
	case nc.KEY_DOWN, 14: // ctrl-n
		ptree.search_move(t, s, 1)
	case nc.KEY_PPAGE:
		ptree.search_move(t, s, -max(1, app.tree_h))
	case nc.KEY_NPAGE:
		ptree.search_move(t, s, max(1, app.tree_h))
	case 0x20 ..= 0xff:
		ptree.search_type(t, s, u8(ch))
	}
}

// The selected row of a list drawn as one string (demo table, search matches): the band
// and bold with 256 colors, else reverse video.
sel_line_attr :: proc(app: ^App) -> c.int {
	if app.track {
		return attr_of(app, .Sel) | nc.A_BOLD
	}
	return nc.A_REVERSE | nc.A_BOLD
}

// The value a row's memory bar shows: the list, the process's memory; the tree, its tree
// memory (footprint, or RSS when no member has a footprint). rss: the value is RSS. The
// tree's two top levels (kernel_task, launchd) get no bar, so the scale stays useful.
bar_value :: proc(t: ^ptree.Tree, r: ptree.Row) -> (v: f64, rss: bool, ok: bool) {
	if t.flat {
		p := &t.procs[r.idx]
		return f64(p.mem), p.ps, p.mem > 0
	}
	if r.depth < 2 {
		return 0, false, false
	}
	tot := t.sub[r.idx]
	v = ptree.tree_value(tot)
	return v, tot.mem_n == 0 && tot.rss_n > 0, v > 0
}

// The MEM cell, right-aligned: "312M", "≥2.4G", or "R 230M" with a dim R (RSS from the
// ps fallback, not footprint).
draw_mem_cell :: proc(app: ^App, y, x, w: int, t: ^ptree.Tree, r: ptree.Row, sel: bool) {
	p := &t.procs[r.idx]
	text := t.flat ? fmt_proc_mem(p) : fmt_tree_mem(app, t.sub[r.idx])
	base := attr_of(app, sel ? Pair.Sel : Pair.None) | (sel ? nc.A_BOLD : 0)
	if text == "-" {
		put(app, y, x, fit(text, w, true), w, base | nc.A_DIM)
		return
	}
	if strings.has_prefix(text, "R ") {
		v := text[2:]
		n := strings.rune_count(v)
		put(app, y, x, fit("R", w - n - 1, true), w - n - 1, attr_of(app, sel ? Pair.Sel : Pair.None) | nc.A_DIM)
		put(app, y, x + w - n - 1, fit(v, n + 1, true), n + 1, base)
		return
	}
	put(app, y, x, fit(text, w, true), w, base)
}

// A bar of frac of w cells in eighths. Footprint in blue (brighter on the selected row),
// RSS dim gray, so the two are not read as the same measure.
draw_mem_bar :: proc(app: ^App, y, x, w: int, frac: f64, rss, sel: bool) {
	if w <= 0 {
		return
	}
	left := [9]string{"", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"}
	pr := rss ? Pair.None : (sel ? Pair.Mem : Pair.Bar)
	attr := attr_of(app, sel ? on_sel(pr) : pr) | (rss ? nc.A_DIM : 0)
	e := int(clamp(frac, 0, 1) * f64(w * 8) + 0.5)
	if frac > 0 && e == 0 {
		e = 1
	}
	for k in 0 ..< w {
		q := clamp(e - k * 8, 0, 8)
		if q == 0 {
			break
		}
		g := left[q]
		if !app.g.braille {
			g = q >= 4 ? "#" : ""
		}
		if g != "" {
			put(app, y, x + k, g, 1, attr)
		}
	}
}
