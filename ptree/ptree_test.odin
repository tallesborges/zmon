package ptree

import "core:testing"
import "core:time"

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
// Memory falls with the PID among siblings, so the default MEM order is also PID order,
// in the list (process memory) and in the tree (tree memory: daemon 31M > shell's 30M).
base :: proc() -> [dynamic]Proc {
	s := make([dynamic]Proc, context.temp_allocator)
	append(&s, mk(1, 0, 100, "root"), mk(5, 1, 110, "daemon", UNKNOWN, 31 << 20), mk(10, 1, 200, "shell", 0, 8 << 20))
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
test_wait_and_disk_rates :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	s := base()
	s[3].run_ns, s[3].rd, s[3].wr = SEC, 1000, 0
	update(&t, s[:], 1 * SEC, 1000)
	for v in t.wait_ms {
		testing.expect(tt, v < 0) // first sample: no delta yet
	}
	s = base()
	// build, over 2 s: 0.5 s on a core, 1.3 s runnable, so 0.8 s waiting for one.
	s[3].cpu_ns, s[3].run_ns, s[3].rd, s[3].wr = SEC / 2, SEC + SEC * 13 / 10, 5000, 4000
	update(&t, s[:], 3 * SEC, 3000)
	at :: proc(a: [dynamic]f64, t: ^Tree, pid: i32) -> f64 {return a[t.by_pid[pid]]}
	testing.expect_value(tt, at(t.wait_ms, &t, 20), 400) // ms per second
	testing.expect_value(tt, at(t.rd_bps, &t, 20), 2000)
	testing.expect_value(tt, at(t.wr_bps, &t, 20), 2000)
	testing.expect_value(tt, at(t.wait_ms, &t, 21), 0) // measured zero
	testing.expect(tt, at(t.wait_ms, &t, 1) < 0) // no access stays unknown, not zero
	testing.expect(tt, at(t.rd_bps, &t, 1) < 0)
	// Runnable time below CPU time (seen once in ~570 processes) is not a negative wait.
	s2 := base()
	s2[3].cpu_ns, s2[3].run_ns, s2[3].rd, s2[3].wr = SEC, SEC + SEC * 13 / 10, 5000, 4000
	update(&t, s2[:], 4 * SEC, 4000)
	testing.expect_value(tt, at(t.wait_ms, &t, 20), 0)
	// With its own reading times (0.5 s apart in a 1 s update), a process's rates use them.
	s3 := base()
	s3[3].cpu_ns, s3[3].run_ns, s3[3].rd, s3[3].wr, s3[3].read_ns = SEC, SEC + SEC * 13 / 10, 5000, 4000, 10 * SEC
	update(&t, s3[:], 5 * SEC, 5000)
	s3[3].cpu_ns, s3[3].run_ns, s3[3].rd, s3[3].read_ns = SEC + SEC / 10, SEC + SEC * 18 / 10, 6000, 10 * SEC + SEC / 2
	update(&t, s3[:], 6 * SEC, 6000)
	testing.expect_value(tt, at(t.wait_ms, &t, 20), 800) // (0.5 - 0.1) s in 0.5 s
	testing.expect_value(tt, at(t.rd_bps, &t, 20), 2000)
}

@(test)
test_p_core_share :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	s := base()
	s[1].pcpu_ns = UNKNOWN // daemon: no access
	s[3].cpu_ns, s[3].pcpu_ns = SEC, SEC / 2
	update(&t, s[:], 1 * SEC, 1000)
	at :: proc(t: ^Tree, pid: i32) -> f64 {return t.p_share[t.by_pid[pid]]}
	for v in t.p_share {
		testing.expect(tt, v < 0) // first sample: no delta yet
	}
	// build, over 1 s: 0.8 s CPU, 0.6 s of it on P cores. editor: no CPU time.
	s[3].cpu_ns, s[3].pcpu_ns = SEC + SEC * 8 / 10, SEC / 2 + SEC * 6 / 10
	update(&t, s[:], 2 * SEC, 2000)
	testing.expect_value(tt, at(&t, 20), 0.75)
	testing.expect(tt, at(&t, 21) < 0) // no CPU time in the interval: no share
	testing.expect(tt, at(&t, 5) < 0) // no access stays unknown
	// All on E cores, and a P time that grows more than the CPU time is capped at 1.
	s[3].cpu_ns += SEC / 2
	s[4].cpu_ns, s[4].pcpu_ns = SEC / 10, SEC / 5
	update(&t, s[:], 3 * SEC, 3000)
	testing.expect_value(tt, at(&t, 20), 0)
	testing.expect_value(tt, at(&t, 21), 1)
	// A P time that goes down (a reused PID would be a new key) is not a share.
	s[3].cpu_ns += SEC / 2
	s[3].pcpu_ns -= 1
	update(&t, s[:], 4 * SEC, 4000)
	testing.expect(tt, at(&t, 20) < 0)
}

@(test)
test_sort_by_wait_and_disk :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	io :: proc(s: [dynamic]Proc, run, rd, wr: [4]i64) {
		// build, editor, cc, ld (indexes 3..6) get readable I/O; root and daemon do not.
		for k in 0 ..< 4 {
			s[3 + k].run_ns, s[3 + k].rd, s[3 + k].wr = run[k], rd[k], wr[k]
		}
	}
	s := base()
	io(s, {0, 0, 0, 0}, {0, 0, 0, 0}, {0, 0, 0, 0})
	update(&t, s[:], 1 * SEC, 1000)
	s = base()
	// Over 1 s (no CPU time): waits 100, 0, 300, 50 ms; disk 0, 5000, 1000+1000, 0 B/s.
	io(s, {SEC / 10, 0, SEC * 3 / 10, SEC / 20}, {0, 5000, 1000, 0}, {0, 0, 1000, 0})
	update(&t, s[:], 2 * SEC, 2000)
	set_sort(&t, .Wait, 2 * SEC)
	expect_rows(tt, &t, {"cc", "build", "ld", "shell", "editor", "root", "daemon"})
	set_sort(&t, .Disk, 2 * SEC)
	expect_rows(tt, &t, {"editor", "cc", "shell", "build", "ld", "root", "daemon"})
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
	long :: "0123456789012345678901234567890123456789012345678901234567890123"
	set_name(&p, long[:NAME_MAX - 1] + "é") // é would cross byte NAME_MAX
	testing.expect_value(tt, name(&p), long[:NAME_MAX - 1])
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
	append(&s, mk(40, 21, 500, "big", 0, 40 << 20), mk(41, 21, 501, "tie", 0, 6 << 20)) // tie: same MEM as editor
	update(&t, s[:], SEC, 0)
	// MEM: highest first, ties by PID (editor 21 before tie 41), unknown (root) last.
	expect_rows(tt, &t, {"big", "daemon", "shell", "build", "editor", "tie", "cc", "ld", "root"})
	testing.expect_value(tt, sel_name(&t), "big") // starts on the first row
	for r in t.rows {
		testing.expect_value(tt, r.depth, 0)
	}
	testing.expect_value(tt, len(t.rows), len(t.procs)) // collapsed branches are listed too

	s2 := base()
	append(&s2, mk(40, 21, 500, "big", SEC / 10, 40 << 20), mk(41, 21, 501, "tie", 0, 6 << 20))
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
	set_sort(&t, .Cpu, 2 * SEC)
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
	s[6].mem = 40 << 20 // ld grows to the top
	update(&t, s[:], 6 * SEC, 0) // 5 s after the first rank: rerank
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
	update(&t, rest[:], 7 * SEC, 0)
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
	set_flat(&t, false, SEC)
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	testing.expect_value(tt, sel_name(&t), "cc")
	testing.expect_value(tt, t.rows[t.sel_row].depth, 3)
	move(&t, 2) // editor
	set_flat(&t, true, SEC)
	testing.expect_value(tt, sel_name(&t), "editor")
	testing.expect_value(tt, len(t.rows), 7)
	set_flat(&t, false, SEC)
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
	// shell's tree (76M with ld) passes daemon (31M); ld passes cc under build.
	expect_rows(tt, &t, {"root", "shell", "build", "ld", "cc", "editor", "daemon"})
	testing.expect_value(tt, t.rows[3].depth, 3)
	set_sort(&t, .Cpu, SEC) // all CPU unknown on the first sample: PID order
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	testing.expect_value(tt, sel_name(&t), "cc")
	s2 := base()
	s2[4].cpu_ns = SEC // editor busy: before build among shell's children
	update(&t, s2[:], 6 * SEC, 0) // rerank 5 s after set_sort
	// shell (measured 0) now sorts before daemon (no CPU reading).
	expect_rows(tt, &t, {"root", "shell", "editor", "build", "cc", "ld", "daemon"})
	testing.expect_value(tt, sel_name(&t), "cc")
	testing.expect_value(tt, t.sel_row, 4)
}

// Flat MEM list with three known processes: a(10) 30M, b(11) 20M, c(12) 10M.
abc :: proc(ma, mb, mc: i64) -> [dynamic]Proc {
	s := make([dynamic]Proc, context.temp_allocator)
	append(&s, mk(1, 0, 100, "root"), mk(10, 1, 200, "a", 0, ma << 20), mk(11, 1, 201, "b", 0, mb << 20), mk(12, 1, 202, "c", 0, mc << 20))
	return s
}

@(test)
test_rerank_every_5s :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	update(&t, abc(30, 20, 10)[:], 1 * SEC, 0) // first update ranks
	expect_rows(tt, &t, {"a", "b", "c", "root"})
	testing.expect_value(tt, t.ranked_ns, 1 * SEC)
	// c grows past a and b at 2 s: values refresh, the order holds.
	for sec in i64(2) ..= 5 {
		update(&t, abc(30, 20, 50)[:], sec * SEC, 0)
		expect_rows(tt, &t, {"a", "b", "c", "root"})
		testing.expect_value(tt, t.procs[t.by_pid[12]].mem, 50 << 20) // the shown value is live
	}
	update(&t, abc(30, 20, 50)[:], 6 * SEC, 0) // 5 s after the last rank
	expect_rows(tt, &t, {"c", "a", "b", "root"})
	testing.expect_value(tt, t.ranked_ns, 6 * SEC)
	// No averaging: a rerank uses the values of that update only.
	update(&t, abc(30, 20, 5)[:], 10 * SEC, 0)
	expect_rows(tt, &t, {"c", "a", "b", "root"})
	update(&t, abc(30, 20, 5)[:], 11 * SEC, 0)
	expect_rows(tt, &t, {"a", "b", "c", "root"})
}

@(test)
test_rerank_new_and_exited :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	update(&t, abc(30, 20, 10)[:], 1 * SEC, 0)
	select_pid(&t, 11)
	// b exits and d (25M) starts between reranks: b leaves at once, d shows at once,
	// placed by its value when first seen. a and c keep their ranked order even though
	// c (40M) is now above a.
	s := abc(30, 20, 40)
	ordered_remove(&s, 2)
	append(&s, mk(13, 1, 300, "d", 0, 25 << 20))
	update(&t, s[:], 2 * SEC, 0)
	expect_rows(tt, &t, {"a", "d", "c", "root"})
	testing.expect_value(tt, sel_name(&t), "d") // b's row number (1), b being gone
	testing.expect(tt, len(t.ranked) == 4) // only live processes
	// d grows: it was ranked when first seen, so it holds too.
	s[3].mem = 90 << 20
	update(&t, s[:], 3 * SEC, 0)
	expect_rows(tt, &t, {"a", "d", "c", "root"})
	// PID reuse: c's PID is a new process now; it is ranked by its first-seen value.
	s[2] = mk(12, 1, 999, "c2", 0, 1 << 20)
	update(&t, s[:], 4 * SEC, 0)
	expect_rows(tt, &t, {"a", "d", "c2", "root"})
	update(&t, s[:], 6 * SEC, 0)
	expect_rows(tt, &t, {"d", "a", "c2", "root"})
}

@(test)
test_navigation_holds_rerank :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	update(&t, abc(30, 20, 10)[:], 1 * SEC, 0)
	move(&t, 2) // c
	navigated(&t, 4 * SEC)
	update(&t, abc(30, 20, 50)[:], 6 * SEC, 0) // 5 s after the rank, but 2 s after navigation
	expect_rows(tt, &t, {"a", "b", "c", "root"})
	move(&t, -1)
	navigated(&t, 8 * SEC)
	update(&t, abc(30, 20, 50)[:], 12 * SEC, 0) // 4 s after the last navigation
	expect_rows(tt, &t, {"a", "b", "c", "root"})
	testing.expect_value(tt, sel_name(&t), "b")
	update(&t, abc(30, 20, 50)[:], 13 * SEC, 0) // 5 s after it
	expect_rows(tt, &t, {"c", "a", "b", "root"})
	testing.expect_value(tt, sel_name(&t), "b") // identity, not the row
	testing.expect_value(tt, t.sel_row, 2)
}

@(test)
test_manual_sort_reranks_now :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	t.flat = true
	update(&t, abc(30, 20, 10)[:], 1 * SEC, 0)
	update(&t, abc(30, 20, 50)[:], 2 * SEC, 0)
	expect_rows(tt, &t, {"a", "b", "c", "root"})
	navigated(&t, 2 * SEC)
	set_sort(&t, .Mem, 2 * SEC) // same key: reranks now, and drops the hold
	expect_rows(tt, &t, {"c", "a", "b", "root"})
	testing.expect_value(tt, t.ranked_ns, 2 * SEC)
	update(&t, abc(30, 60, 50)[:], 3 * SEC, 0)
	expect_rows(tt, &t, {"c", "a", "b", "root"}) // next auto rerank at 7 s
	update(&t, abc(30, 60, 50)[:], 7 * SEC, 0)
	expect_rows(tt, &t, {"b", "c", "a", "root"})

	// CPU: a 50%, b 20%, c 0% over the last second; the switch ranks at once.
	s := abc(30, 60, 50)
	s[1].cpu_ns, s[2].cpu_ns = SEC / 2, SEC / 5
	update(&t, s[:], 8 * SEC, 0)
	set_sort(&t, .Cpu, 8 * SEC)
	expect_rows(tt, &t, {"a", "b", "c", "root"})
	set_flat(&t, false, 8 * SEC) // the tree uses the same ranked values for siblings
	select_pid(&t, 12)
	expect_rows(tt, &t, {"root", "a", "b", "c"})
}

@(test)
test_tree_siblings_hold :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, base()[:], 1 * SEC, 0)
	select_pid(&t, 30)
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	s := base()
	s[6].mem = 90 << 20 // ld passes cc, and shell's tree passes daemon
	update(&t, s[:], 2 * SEC, 0)
	expect_rows(tt, &t, {"root", "daemon", "shell", "build", "cc", "ld", "editor"})
	update(&t, s[:], 6 * SEC, 0)
	expect_rows(tt, &t, {"root", "shell", "build", "ld", "cc", "editor", "daemon"})
	testing.expect_value(tt, sel_name(&t), "cc")
}

@(test)
test_ps_values :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	snap := make([dynamic]Proc, context.temp_allocator)
	a := mk(60, 1, 500, "svc", UNKNOWN, 0)
	a.denied, a.ps, a.mem, a.ps_cpu = true, true, 30 << 20, 12.5
	b := mk(61, 1, 501, "svc", UNKNOWN, 0)
	b.denied, b.ps, b.mem, b.ps_cpu = true, true, 10 << 20, 0
	c := mk(62, 1, 502, "svc", 0, 5 << 20) // native
	d := mk(63, 1, 503, "svc") // denied, no ps sample yet
	d.denied, d.ps_cpu = true, 99 // ps_cpu is ignored without ps
	append(&snap, mk(1, 0, 100, "root"), a, b, c, d)
	update(&t, snap[:], SEC, 0)
	testing.expect_value(tt, t.cpu_pct[t.by_pid[60]], 12.5) // ps CPU on the first update
	testing.expect_value(tt, t.cpu_pct[t.by_pid[61]], 0) // measured 0
	testing.expect(tt, t.cpu_pct[t.by_pid[63]] < 0)
	search_set(&t, &s, "svc")
	g := &s.groups[0]
	testing.expect_value(tt, g.count, 4)
	testing.expect_value(tt, g.mem, 5 << 20) // footprint only
	testing.expect_value(tt, g.mem_known, 1)
	testing.expect_value(tt, g.rss, 40 << 20) // RSS kept apart
	testing.expect_value(tt, g.rss_known, 2)
	testing.expect_value(tt, g.cpu_known, 2) // 60 and 61; 62 needs a second native reading
}

// Tree memory fixture: browser(10) self 100M with helpers gpu(11) 300M, tab(12) 200M,
// and tab's child render(13) 50M. sys(20) is a root daemon read via ps (RSS 80M) with a
// native child agent(21) 10M and an unreadable child hidden(22).
family :: proc() -> [dynamic]Proc {
	s := make([dynamic]Proc, context.temp_allocator)
	append(&s, mk(1, 0, 100, "root"), mk(10, 1, 200, "browser", 0, 100 << 20))
	append(&s, mk(11, 10, 201, "gpu", 0, 300 << 20), mk(12, 10, 202, "tab", 0, 200 << 20), mk(13, 12, 203, "render", 0, 50 << 20))
	sys := mk(20, 1, 300, "sys", UNKNOWN, 80 << 20)
	sys.denied, sys.ps = true, true
	hidden := mk(22, 20, 302, "hidden")
	hidden.denied = true
	append(&s, sys, mk(21, 20, 301, "agent", 0, 10 << 20), hidden)
	return s
}

tot :: proc(t: ^Tree, pid: i32) -> Total {
	return t.sub[t.by_pid[pid]]
}

@(test)
test_tree_totals :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, family()[:], SEC, 0)
	expect_rows(tt, &t, {"root"}) // all collapsed: totals do not depend on what is shown
	testing.expect_value(tt, tot(&t, 10), Total{4, 650 << 20, 4, 0, 0})
	testing.expect_value(tt, tot(&t, 12), Total{2, 250 << 20, 2, 0, 0})
	testing.expect_value(tt, tot(&t, 13), Total{1, 50 << 20, 1, 0, 0})
	d := descendants(&t, t.by_pid[10])
	testing.expect_value(tt, d, Total{3, 550 << 20, 3, 0, 0})
	// Mixed: sys's RSS is kept apart from agent's footprint; hidden has no reading.
	testing.expect_value(tt, tot(&t, 20), Total{3, 10 << 20, 1, 80 << 20, 1})
	testing.expect_value(tt, tree_value(tot(&t, 20)), f64(10 << 20)) // shown: footprint part
	testing.expect_value(tt, descendants(&t, t.by_pid[20]), Total{2, 10 << 20, 1, 0, 0})
	// root has no reading itself: everything below, each process once.
	testing.expect_value(tt, tot(&t, 1), Total{8, 660 << 20, 5, 80 << 20, 1})
	testing.expect_value(tt, tree_value(Total{n = 2}), -1) // all unknown stays unknown
	testing.expect_value(tt, tree_value(Total{2, 0, 0, 5, 1}), 5) // RSS only

	select_pid(&t, 13)
	testing.expect_value(tt, tot(&t, 10), Total{4, 650 << 20, 4, 0, 0}) // expanding changes nothing
}

@(test)
test_tree_totals_exit_and_reparent :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	update(&t, family()[:], SEC, 0)
	// tab exits; render is reparented to root (launchd adopts orphans).
	s := family()
	ordered_remove(&s, 3)
	s[3].ppid = 1
	update(&t, s[:], 2 * SEC, 0)
	testing.expect_value(tt, tot(&t, 10), Total{2, 400 << 20, 2, 0, 0})
	testing.expect_value(tt, t.parent[t.by_pid[13]], t.by_pid[1])
	// PID 12 is reused by a new child of browser: counted as the new process only.
	append(&s, mk(12, 10, 900, "tab2", 0, 1 << 20))
	update(&t, s[:], 3 * SEC, 0)
	testing.expect_value(tt, tot(&t, 10), Total{3, 401 << 20, 3, 0, 0})
}

@(test)
test_tree_sort_by_tree_memory :: proc(tt: ^testing.T) {
	t: Tree
	defer destroy(&t)
	// a(10) self 10M with child 60M; b(11) self 30M, leaf. List: b first; tree: a first.
	s := make([dynamic]Proc, context.temp_allocator)
	append(&s, mk(1, 0, 100, "root"), mk(10, 1, 200, "a", 0, 10 << 20), mk(11, 1, 201, "b", 0, 30 << 20), mk(12, 10, 202, "kid", 0, 60 << 20))
	t.flat = true
	update(&t, s[:], SEC, 0)
	expect_rows(tt, &t, {"kid", "b", "a", "root"})
	select_pid(&t, 11)
	set_flat(&t, false, 2 * SEC) // reranks at once by tree memory
	expect_rows(tt, &t, {"root", "a", "b"})
	testing.expect_value(tt, sel_name(&t), "b")
	testing.expect_value(tt, t.ranked_ns, 2 * SEC)
	// kid shrinks: a's tree (15M) falls under b; held until the 5 s rerank.
	s[3].mem = 5 << 20
	update(&t, s[:], 3 * SEC, 0)
	expect_rows(tt, &t, {"root", "a", "b"})
	update(&t, s[:], 7 * SEC, 0)
	expect_rows(tt, &t, {"root", "b", "a"})
	testing.expect_value(tt, sel_name(&t), "b")
	set_flat(&t, true, 8 * SEC) // back to the list: process memory again
	expect_rows(tt, &t, {"b", "a", "kid", "root"})
	set_sort(&t, .Cpu, 8 * SEC)
	set_flat(&t, false, 9 * SEC) // CPU: same values in both views, no extra rerank
	testing.expect_value(tt, t.ranked_ns, 8 * SEC)
}

// A fresh tree's first update() on a chain of n processes: the totals at both ends, and
// the seconds it took.
chain_update :: proc(tt: ^testing.T, n: int) -> f64 {
	t: Tree
	defer destroy(&t)
	s := make([dynamic]Proc, 0, n, context.temp_allocator)
	for i in 0 ..< n {
		append(&s, mk(i32(i + 1), i32(i), i64(i + 1), "n", 0, 1 << 10))
	}
	start := time.tick_now()
	update(&t, s[:], SEC, 0)
	took := time.duration_seconds(time.tick_since(start))
	testing.expect_value(tt, tot(&t, 1), Total{n, i64(n) << 10, n, 0, 0})
	testing.expect_value(tt, tot(&t, i32(n)), Total{1, 1 << 10, 1, 0, 0})
	return took
}

@(test)
test_tree_totals_linear :: proc(tt: ^testing.T) {
	// A chain of 100,000 processes: summing by walking ancestors would be ~5e9 steps.
	// Timed against a chain 10 times shorter in the same run, so a busy machine slows
	// both: linear takes about 10 times as long, quadratic about 100. The best of 3
	// interleaved runs of each keeps a burst of load in one run from deciding.
	SMALL :: 10_000
	N :: 100_000
	small, large := max(f64), max(f64)
	for _ in 0 ..< 3 {
		small = min(small, chain_update(tt, SMALL))
		large = min(large, chain_update(tt, N))
	}
	testing.expectf(tt, large < 30 * small, "update: %v s for %d, %v s for %d (linear: about 10 times; quadratic: about 100)", large, N, small, SMALL)
}

