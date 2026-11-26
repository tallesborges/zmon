package zmon

import "core:c"
import "core:fmt"
import "core:strings"
import "core:time"

import nc "../curses"
import "../ptree"

TREE_WIDE_MIN :: 40 // narrower panes drop the UP column; the detail line still has it

sample_procs :: proc(app: ^App) {
	app.procs_ok = collect(&app.col, &app.snap)
	if app.procs_ok {
		now_ns := i64(time.tick_diff(app.t0, time.tick_now())) + 1 // > 0: 0 means "no sample"
		ptree.update(&app.tree, app.snap[:], now_ns, time.to_unix_nanoseconds(time.now()) / 1000)
		if app.searching {
			ptree.search_refresh(&app.tree, &app.search)
		}
	}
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

// Live process tree: optional header, rows, and a detail line for the selection.
draw_tree :: proc(app: ^App, y, h, cols: int) {
	t := &app.tree
	if h <= 0 {
		return
	}
	if !app.procs_ok && len(t.rows) == 0 {
		put(app, y, 0, "process list unavailable", cols, nc.A_DIM)
		return
	}
	has_detail, has_header := h >= 2, h >= 4
	visible := h - int(has_detail) - int(has_header)
	app.tree_h = visible

	cpu_w, mem_w, up_w := 5, 6, 0
	if cols >= TREE_WIDE_MIN {
		cpu_w, mem_w, up_w = 6, 7, 6
	}
	name_w := cols - cpu_w - mem_w - up_w
	row_y := y
	if has_header {
		hdr := strings.concatenate({fit("PROCESS", name_w), fit("CPU%", cpu_w, true), fit("MEM", mem_w, true), fit(up_w > 0 ? "UP" : "", up_w, true)}, context.temp_allocator)
		put(app, row_y, 0, hdr, cols, nc.A_BOLD)
		row_y += 1
	}

	step := cols >= 60 ? 2 : 1 // indent per tree level
	ptree.scroll(t, visible)
	for i in 0 ..< min(visible, len(t.rows) - t.top) {
		ri := t.top + i
		r := t.rows[ri]
		p := &t.procs[r.idx]
		marker := " "
		if ptree.kid_count(t, r.idx) > 0 {
			marker = ptree.is_expanded(t, r.idx) ? app.g.open : app.g.closed
		}
		indent := strings.repeat(" ", min(r.depth * step, name_w / 2), context.temp_allocator)
		label := fit(strings.concatenate({indent, marker, " ", ptree.name(p)}, context.temp_allocator), name_w)
		cpu := fmt_cpu(t.cpu_pct[r.idx])
		mem := fmt_mem(p.mem)
		up := up_w > 0 ? fmt_age(t.now_us - p.key.start_us) : ""
		yy := row_y + i
		if ri == t.sel_row {
			line := strings.concatenate({label, fit(cpu, cpu_w, true), fit(mem, mem_w, true), fit(up, up_w, true)}, context.temp_allocator)
			put(app, yy, 0, line, cols, nc.A_REVERSE | nc.A_BOLD)
			continue
		}
		put(app, yy, 0, label, name_w)
		cpu_attr := t.cpu_pct[r.idx] < 0 ? nc.A_DIM : attr_of(app, cpu_pair(t.cpu_pct[r.idx]))
		put(app, yy, name_w, fit(cpu, cpu_w, true), cpu_w, cpu_attr)
		put(app, yy, name_w + cpu_w, fit(mem, mem_w, true), mem_w, p.mem < 0 ? nc.A_DIM : 0)
		put(app, yy, name_w + cpu_w + mem_w, fit(up, up_w, true), up_w, nc.A_DIM)
	}

	if !has_detail {
		return
	}
	dy := y + h - 1
	i, ok := ptree.selected(t)
	if !ok {
		put(app, dy, 0, "no process selected", cols, nc.A_DIM)
		return
	}
	p := &t.procs[i]
	k := ptree.kid_count(t, i)
	d := app.g.dot
	// Most useful first, so a narrow pane cuts the least useful part.
	text := fmt.tprintf("pid %d %s up %s %s %d %s %s ppid %d", p.key.pid, d, fmt_age(t.now_us - p.key.start_us, long = true), d, k, k == 1 ? "child" : "children", d, p.ppid)
	if p.mem < 0 {
		text = fmt.tprintf("%s %s metrics: no access", text, d)
	}
	if !app.procs_ok {
		text = fmt.tprintf("%s %s stale: read failed", text, d)
	}
	put(app, dy, 0, text, cols, nc.A_BOLD)
}

// Search prompt on the footer row: "/query_  2/5  enter show  esc cancel".
draw_prompt :: proc(app: ^App, y, cols: int) {
	s := &app.search
	q := ptree.query(s)
	status: string
	switch {
	case q == "":
		status = "name or PID"
	case len(s.matches) == 0:
		status = "no matches"
	case:
		status = fmt.tprintf("%d/%d", s.row + 1, len(s.matches))
	}
	hint := "  enter show  esc cancel"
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
	put(app, y, x, status, cols - x, len(s.matches) == 0 && q != "" ? attr_of(app, .Warn) : nc.A_BOLD)
	x += len(status)
	if x + len(hint) <= cols {
		put(app, y, x, hint, cols - x, nc.A_DIM)
	}
}

// Match list shown in place of the tree while searching.
draw_matches :: proc(app: ^App, y, h, cols: int) {
	t, s := &app.tree, &app.search
	if h <= 0 {
		return
	}
	if len(s.matches) == 0 {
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
		cpu_w, mem_w, up_w = 6, 7, 6
	case cols >= 30:
		cpu_w, mem_w = 5, 6
	}
	name_w := cols - pid_w - cpu_w - mem_w - up_w
	row_y := y
	if has_header {
		hdr := strings.concatenate({fit("MATCH", name_w), fit("PID", pid_w, true), fit(cpu_w > 0 ? "CPU%" : "", cpu_w, true), fit(mem_w > 0 ? "MEM" : "", mem_w, true), fit(up_w > 0 ? "UP" : "", up_w, true)}, context.temp_allocator)
		put(app, row_y, 0, hdr, cols, nc.A_BOLD)
		row_y += 1
	}
	ptree.search_scroll(s, visible)
	for i in 0 ..< min(visible, len(s.matches) - s.top) {
		r := s.top + i
		idx := s.matches[r].idx
		p := &t.procs[idx]
		line := strings.concatenate({
			fit(strings.concatenate({"  ", ptree.name(p)}, context.temp_allocator), name_w),
			fit(fmt.tprintf("%d", p.key.pid), pid_w, true),
			fit(cpu_w > 0 ? fmt_cpu(t.cpu_pct[idx]) : "", cpu_w, true),
			fit(mem_w > 0 ? fmt_mem(p.mem) : "", mem_w, true),
			fit(up_w > 0 ? fmt_age(t.now_us - p.key.start_us) : "", up_w, true),
		}, context.temp_allocator)
		put(app, row_y + i, 0, line, cols, r == s.row ? nc.A_REVERSE | nc.A_BOLD : 0)
	}
	if !has_detail {
		return
	}
	// Ancestors, nearest first, so a narrow pane cuts the farthest ones.
	i, ok := ptree.search_current(t, s)
	if !ok {
		return
	}
	p := &t.procs[i]
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "pid %d %s up %s", p.key.pid, app.g.dot, fmt_age(t.now_us - p.key.start_us, long = true))
	sep := fmt.tprintf(" %s ", app.g.dot)
	for a, n := t.parent[i], 0; a >= 0 && n < 3; a, n = t.parent[a], n + 1 {
		strings.write_string(&b, sep)
		if n == 0 {
			strings.write_string(&b, "in ")
		}
		strings.write_string(&b, ptree.name(&t.procs[a]))
		sep = fmt.tprintf(" %s ", app.g.up)
	}
	put(app, y + h - 1, 0, strings.to_string(b), cols, nc.A_BOLD)
}

// Keys while the search prompt is open. Printable keys are query text, never commands.
handle_search_key :: proc(app: ^App, ch: c.int) {
	t, s := &app.tree, &app.search
	switch ch {
	case 27: // esc: back to the tree, unchanged
		app.searching = false
	case nc.KEY_ENTER, '\n', '\r':
		if ptree.search_accept(t, s) {
			app.searching = false
		}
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
