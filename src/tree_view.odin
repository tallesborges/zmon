package zmon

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
