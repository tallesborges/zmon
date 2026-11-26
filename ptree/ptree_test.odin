package ptree

import "core:testing"

SEC :: i64(1_000_000_000)

mk :: proc(pid, ppid: i32, start: i64, nm: string, cpu_ns: i64 = UNKNOWN, mem: i64 = UNKNOWN) -> Proc {
	p := Proc {
		key    = {pid, start},
		ppid   = ppid,
		cpu_ns = cpu_ns,
		mem    = mem,
	}
	set_name(&p, nm)
	return p
}

// root(1) -> shell(10) -> {build(20) -> {cc(30), ld(31)}, editor(21)}; daemon(5) under root.
// Memory falls with the PID among siblings, so the default MEM order is also PID order.
base :: proc() -> [dynamic]Proc {
	s := make([dynamic]Proc, context.temp_allocator)
	append(&s, mk(1, 0, 100, "root"), mk(5, 1, 110, "daemon", UNKNOWN, 9 << 20), mk(10, 1, 200, "shell", 0, 8 << 20))
	append(&s, mk(20, 10, 300, "build", 0, 7 << 20), mk(21, 10, 310, "editor", 0, 6 << 20))
	append(&s, mk(30, 20, 400, "cc", 0, 5 << 20), mk(31, 20, 410, "ld", 0, 4 << 20))
	return s
}

visible :: proc(t: ^Tree) -> []string {
	out := make([]string, len(t.rows), context.temp_allocator)
	for r, i in t.rows {
		out[i] = name(&t.procs[r.idx])
	}
	return out
}

sel_name :: proc(t: ^Tree) -> string {
	i, ok := selected(t)
	return ok ? name(&t.procs[i]) : ""
}

expect_rows :: proc(tt: ^testing.T, t: ^Tree, want: []string, loc := #caller_location) {
	got := visible(t)
	testing.expectf(tt, len(got) == len(want), "rows %v, want %v", got, want, loc = loc)
	for i in 0 ..< min(len(got), len(want)) {
		testing.expectf(tt, got[i] == want[i], "rows %v, want %v", got, want, loc = loc)
	}
}

@(test)
test_tree_shape_and_select :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	expect_rows(tt, &t, {"root"}) // all collapsed
	testing.expect(tt, select_pid(&t, 30))
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	testing.expect_value(tt, sel_name(&t), "cc")
	testing.expect_value(tt, t.rows[4].depth, 3)
	i, _ := t.by_pid[20]
	testing.expect_value(tt, kid_count(&t, i), 2)
	testing.expect(tt, !select_pid(&t, 999))
}

@(test)
test_cpu_unknown_vs_zero :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	for v in t.cpu_pct {
		testing.expect(tt, v < 0) // first sample: no delta yet
	}
	s := base()
	s[3].cpu_ns = SEC / 2 // build: 0.5 s CPU in 1 s
	update(&t, s[:], 2 * SEC, 2000)
	pct :: proc(t: ^Tree, pid: i32) -> f64 {return t.cpu_pct[t.by_pid[pid]]}
	testing.expect_value(tt, pct(&t, 20), 50)
	testing.expect_value(tt, pct(&t, 21), 0) // measured zero
	testing.expect(tt, pct(&t, 1) < 0) // no access stays unknown, not zero
	testing.expect_value(tt, t.procs[t.by_pid[1]].mem, UNKNOWN)
}

@(test)
test_selection_survives_insert_above :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	select_pid(&t, 30) // expands build
	select_pid(&t, 21)
	testing.expect_value(tt, t.sel_row, 6)
	t.top = 2 // editor (row 6) shown 4 rows below the top
	s := base()
	append(&s, mk(25, 20, 500, "as", 0, 0)) // new child of build, above editor
	update(&t, s[:], 2 * SEC, 2000)
	testing.expect_value(tt, sel_name(&t), "editor")
	testing.expect_value(tt, t.sel_row, 7)
	testing.expect_value(tt, t.sel_row - t.top, 4)
}

@(test)
test_selected_exit_moves_to_ancestor :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	select_pid(&t, 30)
	// cc and build exit in the same refresh: nearest live ancestor is shell.
	s := make([dynamic]Proc, context.temp_allocator)
	for p in base() {
		if p.key.pid != 30 && p.key.pid != 20 {
			append(&s, p)
		}
	}
	update(&t, s[:], 2 * SEC, 2000)
	testing.expect_value(tt, sel_name(&t), "shell")
}

@(test)
test_pid_reuse_is_a_new_process :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	select_pid(&t, 30) // expands build
	s := base()
	s[3] = mk(20, 1, 900, "other", SEC, 0) // PID 20 reused by a new child of root
	s[5].ppid, s[6].ppid = 1, 1 // its old children were reparented to root
	update(&t, s[:], 2 * SEC, 2000)
	i := t.by_pid[20]
	testing.expect(tt, t.cpu_pct[i] < 0) // no delta against the old PID 20
	testing.expect(tt, !is_expanded(&t, i)) // old expansion does not carry over
	testing.expect_value(tt, sel_name(&t), "cc") // cc itself is still alive
	testing.expect_value(tt, t.parent[t.by_pid[30]], t.by_pid[1])
	testing.expect_value(tt, t.rows[t.sel_row].depth, 1)
}

@(test)
test_reused_pid_of_selection :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	select_pid(&t, 31)
	s := base()
	s[6] = mk(31, 21, 900, "new", 0, 0) // ld exited; PID 31 now under editor
	update(&t, s[:], 2 * SEC, 2000)
	testing.expect_value(tt, sel_name(&t), "build") // not the unrelated new PID 31
}

@(test)
test_navigation :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 1000)
	select_pid(&t, 10)
	expect_rows(tt, &t, {"root", "daemon", "shell"})
	right(&t) // expand shell
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "editor"})
	right(&t) // already expanded: go to first child
	testing.expect_value(tt, sel_name(&t), "build")
	left(&t) // collapsed node: go to parent
	testing.expect_value(tt, sel_name(&t), "shell")
	left(&t) // expanded: collapse
	expect_rows(tt, &t, {"root", "daemon", "shell"})
	testing.expect_value(tt, sel_name(&t), "shell")
	toggle(&t)
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "editor"})
	move(&t, 100)
	testing.expect_value(tt, sel_name(&t), "editor")
	right(&t) // leaf: nothing
	testing.expect_value(tt, sel_name(&t), "editor")
	move(&t, -100)
	testing.expect_value(tt, sel_name(&t), "root")
	left(&t) // collapse root
	expect_rows(tt, &t, {"root"})
	left(&t) // root has no parent
	testing.expect_value(tt, sel_name(&t), "root")
}

@(test)
test_state_is_bounded :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	// 1000 refreshes, each with a fresh set of short-lived children.
	for round in 0 ..< 1000 {
		s := make([dynamic]Proc, context.temp_allocator)
		append(&s, mk(1, 0, 1, "root", 0, 0))
		for k in 0 ..< 50 {
			pid := i32(2 + (round * 50 + k) % 30000)
			append(&s, mk(pid, 1, i64(round * 100 + k + 2), "job", i64(round), 0))
		}
		update(&t, s[:], i64(round + 1) * SEC, 0)
		if round == 0 {
			select_pid(&t, 2)
		}
		testing.expect(tt, len(t.prev_cpu) <= 51)
		testing.expect(tt, len(t.expanded) <= 51)
		testing.expect(tt, len(t.rows) <= 51)
		free_all(context.temp_allocator)
	}
	testing.expect(tt, t.has_sel)
}

@(test)
test_bad_parent_links :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	// 7 and 8 claim each other as parent; 9 claims itself; 4 claims a missing parent.
	s := [?]Proc{mk(7, 8, 100, "a"), mk(8, 7, 100, "b"), mk(9, 9, 100, "c"), mk(4, 77, 50, "d")}
	update(&t, s[:], SEC, 0)
	select_pid(&t, 8)
	expect_rows(tt, &t, {"d", "a", "b", "c"}) // 8 is a child of 7 (lower PID); no loop
	testing.expect_value(tt, t.rows[2].depth, 1)
}

@(test)
test_set_name :: proc(tt: ^testing.T) {
	p: Proc
	set_name(&p, "tab\there")
	testing.expect_value(tt, name(&p), "tab?here")
	set_name(&p, "0123456789012345678901234567890é") // é would cross byte 32
	testing.expect_value(tt, name(&p), "0123456789012345678901234567890")
}

list_names :: proc(t: ^Tree) -> []string {
	return visible(t)
}

@(test)
test_flat_list_sort :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	s := base()
	append(&s, mk(40, 21, 500, "big", 0, 20 << 20), mk(41, 21, 501, "tie", 0, 6 << 20)) // tie: same MEM as editor
	update(&t, s[:], SEC, 0)
	// MEM: highest first, ties by PID (editor 21 before tie 41), unknown (root) last.
	expect_rows(tt, &t, {"big", "daemon", "shell", "build", "editor", "tie", "cc", "ld", "root"})
	testing.expect_value(tt, sel_name(&t), "big") // starts on the first row
	for r in t.rows {
		testing.expect_value(tt, r.depth, 0)
	}
	testing.expect_value(tt, len(t.rows), len(t.procs)) // collapsed branches are listed too

	s2 := base()
	append(&s2, mk(40, 21, 500, "big", SEC / 10, 20 << 20), mk(41, 21, 501, "tie", 0, 6 << 20))
	for &p in s2 {
		switch p.key.pid {
		case 30:
			p.cpu_ns = SEC / 2 // cc 50%
		case 31:
			p.cpu_ns = SEC / 2 // ld 50%: ties with cc, PID order
		case 10:
			p.cpu_ns = SEC / 4 // shell 25%
		}
	}
	update(&t, s2[:], 2 * SEC, 0)
	testing.expect_value(tt, sel_name(&t), "big") // MEM order unchanged
	set_sort(&t, .Cpu)
	// CPU: cc, ld (tie), shell, big (10%), then the measured zeros by PID, then unknowns
	// (root and daemon have no CPU reading) by PID.
	expect_rows(tt, &t, {"cc", "ld", "shell", "big", "build", "editor", "tie", "root", "daemon"})
	testing.expect_value(tt, sel_name(&t), "big") // the selection stays on its process
	testing.expect_value(tt, t.sel_row, 3)
	right(&t) // tree keys do nothing in the list
	left(&t)
	toggle(&t)
	expect_rows(tt, &t, {"cc", "ld", "shell", "big", "build", "editor", "tie", "root", "daemon"})
}

@(test)
test_flat_selection_follows_rank :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	update(&t, base()[:], SEC, 0)
	select_pid(&t, 31) // ld, last known row
	t.top = 4
	testing.expect_value(tt, t.sel_row, 5)
	s := base()
	s[6].mem = 30 << 20 // ld grows to the top
	update(&t, s[:], 2 * SEC, 0)
	expect_rows(tt, &t, {"ld", "daemon", "shell", "build", "editor", "cc", "root"})
	testing.expect_value(tt, sel_name(&t), "ld")
	testing.expect_value(tt, t.sel_row, 0)

	// ld exits: in the list, the selection takes the same row number, not ld's parent.
	select_pid(&t, 20) // build, row 3
	rest := make([dynamic]Proc, context.temp_allocator)
	for p in s {
		if p.key.pid != 20 && p.key.pid != 30 && p.key.pid != 31 {
			append(&rest, p)
		}
	}
	update(&t, rest[:], 3 * SEC, 0)
	expect_rows(tt, &t, {"daemon", "shell", "editor", "root"})
	testing.expect_value(tt, sel_name(&t), "root") // row 3
}

@(test)
test_toggle_keeps_identity :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	update(&t, base()[:], SEC, 0)
	select_pid(&t, 30) // cc, hidden in the tree under build
	set_flat(&t, false)
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	testing.expect_value(tt, sel_name(&t), "cc")
	testing.expect_value(tt, t.rows[t.sel_row].depth, 3)
	move(&t, 2) // editor
	set_flat(&t, true)
	testing.expect_value(tt, sel_name(&t), "editor")
	testing.expect_value(tt, len(t.rows), 7)
	set_flat(&t, false)
	testing.expect_value(tt, sel_name(&t), "editor")
}

@(test)
test_tree_sorts_siblings_only :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	s := base()
	s[6].mem = 50 << 20 // ld: the largest process, but it stays under build
	update(&t, s[:], SEC, 0)
	select_pid(&t, 30)
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "ld", "cc", "editor"})
	testing.expect_value(tt, t.rows[4].depth, 3)
	set_sort(&t, .Cpu) // all CPU unknown on the first sample: PID order
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	testing.expect_value(tt, sel_name(&t), "cc")
	s2 := base()
	s2[4].cpu_ns = SEC // editor busy: before build among shell's children
	update(&t, s2[:], 2 * SEC, 0)
	// shell (measured 0) now sorts before daemon (no CPU reading).
	expect_rows(tt, &t, {"root", "shell", "editor", "build", "cc", "ld", "daemon"})
	testing.expect_value(tt, sel_name(&t), "cc")
	testing.expect_value(tt, t.sel_row, 4)
}
