package zmon

import "core:fmt"

import nc "../curses"
import "../ptree"

// The process list in a titled frame (P3): the view tabs ("1 Processes   2 Disk") in its
// top border, the process count at the right, and a Selected panel under it (P2) that
// follows the highlighted row. When the pane is too short for the panel, the selection's
// detail line moves into the frame's bottom border; when it is too short for the frame,
// the list is drawn bare as before.

PROC_LIST_MIN :: 6 // a framed list keeps 2 borders, its header, and 3 rows
PROC_FRAME_MIN_COLS :: 30 // narrower, the list is bare (more room for names) under the rule
SEL_WIDE_MIN :: 80 // the Selected panel in 2 rows; narrower, 3 (4 in the tree)

// Rows the Selected panel takes, with its borders.
selected_h :: proc(app: ^App, cols: int) -> int {
	if cols >= SEL_WIDE_MIN {
		return 4
	}
	return app.tree.flat ? 5 : 6
}

// The Selected panel: what the detail line says, in labeled parts (all read every
// second; nothing new): cpu, mem (R before RSS from ps, "-" unknown), up, user, children,
// ppid, notes; its parents nearest first; in the tree, self, desc, and tree memory.
@(private = "file")
selected_panel :: proc(app: ^App, cols: int) -> Panel {
	t := &app.tree
	i, ok := ptree.selected(t)
	key := Seg{"i", nc.A_BOLD | attr_of(app, .Busy)}
	if !ok {
		p := panel({{"Selected", nc.A_BOLD}})
		append(&p.lines, L({"no process selected", nc.A_DIM}))
		return p
	}
	pr := &t.procs[i]
	p := panel({{ptree.name(pr), nc.A_BOLD}, {fmt.tprintf("  pid %d", pr.key.pid), nc.A_DIM}}, {key, {" inspect", nc.A_DIM}})
	d := app.g.dot
	dim, warn := nc.A_DIM, attr_of(app, .Warn)

	pct := t.cpu_pct[i]
	cpu := part({"cpu ", dim}, pct < 0 ? Seg{"-", dim} : Seg{fmt.tprintf("%s%%", fmt_cpu(pct)), nc.A_BOLD | attr_of(app, cpu_pair(pct))})
	mem_v := fmt_mem(pr.mem)
	mem: []Seg
	switch {
	case pr.mem < 0:
		mem = part({"mem ", dim}, {"-", dim})
	case pr.ps:
		mem = part({"mem ", dim}, {"R ", dim}, {mem_v, nc.A_BOLD})
	case:
		mem = part({"mem ", dim}, {mem_v, nc.A_BOLD | attr_of(app, .Mem)})
	}
	up := part({"up ", dim}, {fmt_up(t.now_us - pr.key.start_us), 0})
	user := part({"user ", dim}, {user_name(&app.users, pr.uid), 0}, {pr.uid == app.my_uid ? " (you)" : "", dim})
	k := ptree.kid_count(t, i)
	kids := part({fmt.tprintf("%d", k), 0}, {k == 1 ? " child" : " children", dim})
	ppid := part({"ppid ", dim}, {fmt.tprintf("%d", pr.ppid), 0})
	note: []Seg
	switch {
	case pr.ps:
		note = part({"via ps: MEM is RSS, CPU over 5 s", dim})
	case pr.mem < 0 && pr.denied && pr.key.pid > 0 && app.psc.status == .Failed:
		note = part({"metrics: no access (ps failed)", warn})
	case pr.mem < 0:
		note = part({"metrics: no access", warn})
	}
	if !app.procs_ok {
		note = part({"stale: read failed", warn})
	}

	anc := make([dynamic]Seg, context.temp_allocator)
	for a, n := t.parent[i], 0; a >= 0 && n < 4; a, n = t.parent[a], n + 1 {
		append(&anc, n == 0 ? Seg{"in ", dim} : Seg{fmt.tprintf(" %s ", app.g.up), dim})
		append(&anc, Seg{ptree.name(&t.procs[a]), 0})
	}

	tree := make([dynamic]Seg, context.temp_allocator)
	if !t.flat {
		all, desc := t.sub[i], ptree.descendants(t, i)
		append(&tree, Seg{"self ", dim}, Seg{fmt_proc_mem(pr), 0}, Seg{fmt.tprintf(" %s desc ", d), dim}, Seg{desc.n == 0 ? "none" : fmt_tree_mem(app, desc), 0}, Seg{fmt.tprintf(" %s tree ", d), dim}, Seg{fmt_tree_mem(app, all), 0})
		if all.mem_n > 0 && all.rss_n > 0 {
			append(&tree, Seg{fmt.tprintf(" %s RSS %s of %d via ps, not added", d, fmt_mem(all.rss), all.rss_n), dim})
		}
		if u := all.n - all.mem_n - all.rss_n; u > 0 && all.n > 1 {
			append(&tree, Seg{fmt.tprintf(" %s %d of %d unread", d, u, all.n), dim})
		}
	}

	line :: proc(p: ^Panel, sep: Seg, parts: ..[]Seg) {
		row := make([dynamic]Seg, context.temp_allocator)
		for x in parts {
			if len(x) == 0 {
				continue
			}
			if len(row) > 0 {
				append(&row, sep)
			}
			append(&row, ..x)
		}
		append(&p.lines, Insp_Line{row[:], 0})
	}
	// A note (via ps, no access, stale) leads the second row, so it is not cut.
	if cols >= SEL_WIDE_MIN {
		line(&p, spaces(3), cpu, mem, up, user, kids, ppid)
		line(&p, spaces(6), note, anc[:], tree[:])
		return p
	}
	line(&p, spaces(2), cpu, mem, up)
	line(&p, {fmt.tprintf(" %s ", d), dim}, user, kids, ppid)
	line(&p, {fmt.tprintf(" %s ", d), dim}, note, anc[:])
	if !t.flat {
		line(&p, {}, tree[:])
	}
	return p
}

// The live process list or tree with its frame and the Selected panel, in h rows.
draw_processes :: proc(app: ^App, y, h, cols: int) {
	if h < 5 {
		draw_tree(app, y, h, cols)
		return
	}
	t := &app.tree
	sh := selected_h(app, cols)
	with_sel := h - sh >= PROC_LIST_MIN
	lh := with_sel ? h - sh : h
	tabs := []Seg{{"1", nc.A_BOLD | attr_of(app, .Busy)}, {" Processes", nc.A_BOLD}, {"   ", 0}, {"2", attr_of(app, .Busy)}, {" Disk", nc.A_DIM}}
	n := len(t.procs)
	count := cols >= 60 ? fmt.tprintf("%d processes", n) : fmt.tprintf("%d", n)
	bottom: []Seg
	if !with_sel {
		text, ok := detail_text(app)
		bottom = part({text, ok ? nc.A_BOLD : nc.A_DIM})
	}
	draw_frame(app, y, 0, cols, lh, tabs, {{count, nc.A_DIM}}, bottom)
	draw_tree(app, y + 1, lh - 2, cols - 2, x0 = 1, pad = 1, detail = false)
	if !with_sel {
		return
	}
	p := selected_panel(app, cols)
	rows := box(app, &p, cols, false)
	for r, k in rows {
		draw_segs(app, y + lh + k, 0, cols, r)
	}
}
