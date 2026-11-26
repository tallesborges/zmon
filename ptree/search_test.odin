package ptree

import "core:testing"

// shell(10) has build(20) -> {cc(30), ld(31)} and editor(21). Two "cc" exist: 30 and 130.
search_snap :: proc() -> [dynamic]Proc {
	s := base()
	append(&s, mk(130, 21, 600, "cc", 0, 0), mk(301, 1, 700, "Worker-30", 0, 0), mk(3, 1, 105, "xcc", 0, 0))
	return s
}

// Three "job" under editor: 40 and 41 readable, 42 not. "job-go" 43 is a different name.
// Two "kd" (50, 51) with no readings at all.
job_snap :: proc(cpu40, cpu41: i64) -> [dynamic]Proc {
	s := base()
	append(&s, mk(40, 21, 800, "job", cpu40, 100 << 20), mk(41, 21, 801, "job", cpu41, 50 << 20), mk(42, 21, 802, "job"))
	append(&s, mk(43, 21, 803, "job-go", 0, 1 << 20), mk(50, 1, 900, "kd"), mk(51, 1, 901, "kd"))
	return s
}

// Rows as "name" for a process, "[name xN]" for a group header.
rows_of :: proc(t: ^Tree, s: ^Search) -> []string {
	out := make([]string, len(s.entries), context.temp_allocator)
	for e, i in s.entries {
		g := &s.groups[e.group]
		if e.member < 0 {
			out[i] = fmt_group(g)
		} else {
			out[i] = pid_str(t.procs[s.matches[e.member].idx].key.pid)
		}
	}
	return out
}

fmt_group :: proc(g: ^Group) -> string {
	b := make([]u8, int(g.name.n) + 6, context.temp_allocator)
	b[0] = '['
	copy(b[1:], name_str(&g.name))
	n := 1 + int(g.name.n)
	b[n], b[n + 1] = ' ', 'x'
	b[n + 2] = u8('0' + g.count % 10)
	b[n + 3] = ']'
	return string(b[:n + 4])
}

pid_str :: proc(pid: i32) -> string {
	b := make([]u8, 12, context.temp_allocator)
	n, v := 0, pid
	for {
		b[11 - n] = u8('0' + v % 10)
		n += 1
		v /= 10
		if v == 0 {
			break
		}
	}
	return string(b[12 - n:])
}

cur_row :: proc(t: ^Tree, s: ^Search) -> string {
	if !s.has_cur || s.row >= len(s.entries) {
		return ""
	}
	return rows_of(t, s)[s.row]
}

expect_srows :: proc(tt: ^testing.T, t: ^Tree, s: ^Search, want: []string, loc := #caller_location) {
	got := rows_of(t, s)
	testing.expectf(tt, len(got) == len(want), "rows %v, want %v", got, want, loc = loc)
	for i in 0 ..< min(len(got), len(want)) {
		testing.expectf(tt, got[i] == want[i], "rows %v, want %v", got, want, loc = loc)
	}
}

group_named :: proc(s: ^Search, nm: string) -> ^Group {
	for &g in s.groups {
		if name_str(&g.name) == nm {
			return &g
		}
	}
	return nil
}

@(test)
test_search_finds_hidden_and_enter_reveals :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	select_pid(&t, 10)
	expect_rows(tt, &t, {"root", "daemon", "shell", "xcc", "Worker-30"})
	search_set(&t, &s, "LD") // case-insensitive; ld is under collapsed build
	expect_srows(tt, &t, &s, {"31", "20"}) // "ld" (prefix), then "build" (substring)
	expect_rows(tt, &t, {"root", "daemon", "shell", "xcc", "Worker-30"}) // search does not change the tree
	testing.expect_value(tt, sel_name(&t), "shell")
	testing.expect(tt, search_enter(&t, &s))
	testing.expect_value(tt, sel_name(&t), "ld")
	testing.expect(tt, is_expanded(&t, t.by_pid[20]))
	testing.expect(tt, is_expanded(&t, t.by_pid[10]))
	testing.expect_value(tt, t.rows[t.sel_row].depth, 3)
}

@(test)
test_search_groups_exact_name_and_totals :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, job_snap(0, 0)[:], SEC, 0)
	update(&t, job_snap(SEC / 2, SEC / 4)[:], 2 * SEC, 0) // 40: 50%, 41: 25%
	search_set(&t, &s, "job")
	expect_srows(tt, &t, &s, {"[job x3]", "43"}) // job-go is its own name, not in "job"
	g := group_named(&s, "job")
	testing.expect_value(tt, g.count, 3)
	testing.expect_value(tt, g.cpu, 75)
	testing.expect_value(tt, g.cpu_known, 2) // 42 unknown: partial, not counted as 0
	testing.expect_value(tt, g.mem, 150 << 20)
	testing.expect_value(tt, g.mem_known, 2)

	search_set(&t, &s, "kd")
	g = group_named(&s, "kd")
	testing.expect_value(tt, g.count, 2)
	testing.expect_value(tt, g.cpu_known, 0) // all unknown stays unknown
	testing.expect_value(tt, g.mem_known, 0)

	search_set(&t, &s, "JOB-GO")
	expect_srows(tt, &t, &s, {"43"}) // one hit: a plain process row, no group
	testing.expect_value(tt, group_named(&s, "job-go").cpu_known, 1) // measured 0 is known
}

@(test)
test_search_group_navigation :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	select_pid(&t, 21)
	search_set(&t, &s, "cc")
	expect_srows(tt, &t, &s, {"[cc x2]", "3"}) // prefix group first, then substring "xcc"
	testing.expect_value(tt, cur_row(&t, &s), "[cc x2]")
	_, on_proc := search_current(&t, &s)
	testing.expect(tt, !on_proc)
	search_right(&t, &s)
	expect_srows(tt, &t, &s, {"[cc x2]", "30", "130", "3"})
	testing.expect_value(tt, cur_row(&t, &s), "[cc x2]")
	search_right(&t, &s) // expanded: go to the first process
	testing.expect_value(tt, cur_row(&t, &s), "30")
	search_move(&t, &s, 1)
	testing.expect_value(tt, cur_row(&t, &s), "130")
	search_right(&t, &s) // a process: nothing
	testing.expect_value(tt, cur_row(&t, &s), "130")
	search_left(&t, &s) // a process in a group: go to the group
	testing.expect_value(tt, cur_row(&t, &s), "[cc x2]")
	search_left(&t, &s) // expanded group: collapse
	expect_srows(tt, &t, &s, {"[cc x2]", "3"})
	testing.expect(tt, !search_enter(&t, &s)) // enter on a group expands, no reveal
	expect_srows(tt, &t, &s, {"[cc x2]", "30", "130", "3"})
	testing.expect_value(tt, sel_name(&t), "editor")
	search_move(&t, &s, 2)
	testing.expect(tt, search_enter(&t, &s))
	testing.expect_value(tt, t.procs[t.rows[t.sel_row].idx].key.pid, 130) // the second cc
	testing.expect_value(tt, t.procs[t.parent[t.by_pid[130]]].key.pid, 21)
	search_move(&t, &s, 1) // "3", a single process
	search_left(&t, &s)
	testing.expect_value(tt, cur_row(&t, &s), "3")
	testing.expect(tt, !search_enter(&t, &Search{})) // no rows
}

@(test)
test_search_pid :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	// "30": exact PID 30 (cc; 130 does not match "30"), then "Worker-30" by name.
	search_set(&t, &s, "30")
	expect_srows(tt, &t, &s, {"30", "301"})
	testing.expect_value(tt, cur_row(&t, &s), "30")
	// "3": exact PID 3, the name "Worker-30", then PID prefixes 30 and 31 (not 130).
	search_set(&t, &s, "3")
	expect_srows(tt, &t, &s, {"3", "301", "30", "31"})
	search_set(&t, &s, "99999999999") // too long for a PID: name search only
	testing.expect_value(tt, len(s.entries), 0)

	// Exact PID inside a group of the same name: the group opens on that PID.
	snap := search_snap()
	append(&snap, mk(4, 1, 104, "p4", 0, 0), mk(60, 1, 1000, "p4", 0, 0), mk(61, 1, 1001, "p4", 0, 0))
	update(&t, snap[:], 2 * SEC, 0)
	search_set(&t, &s, "4")
	expect_srows(tt, &t, &s, {"[p4 x3]", "4", "60", "61"})
	testing.expect_value(tt, cur_row(&t, &s), "4")
	testing.expect(tt, search_enter(&t, &s))
	testing.expect_value(tt, sel_name(&t), "p4")
	testing.expect_value(tt, t.procs[t.rows[t.sel_row].idx].key.pid, 4)
}

@(test)
test_search_no_match_and_empty :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	select_pid(&t, 21)
	search_set(&t, &s, "")
	testing.expect_value(tt, len(s.entries), 0)
	for b in transmute([]u8)string("nope") {
		search_type(&t, &s, b)
	}
	testing.expect_value(tt, query(&s), "nope")
	testing.expect_value(tt, len(s.entries), 0)
	testing.expect(tt, !search_enter(&t, &s))
	search_right(&t, &s)
	search_left(&t, &s)
	testing.expect_value(tt, sel_name(&t), "editor") // unchanged
	search_backspace(&t, &s)
	search_backspace(&t, &s)
	testing.expect_value(tt, query(&s), "no")
	testing.expect_value(tt, len(s.entries), 0)
	search_backspace(&t, &s)
	testing.expect_value(tt, query(&s), "n")
	expect_srows(tt, &t, &s, {"5"}) // "daemon"
	search_type(&t, &s, '\t') // control bytes are not text
	testing.expect_value(tt, query(&s), "n")
}

@(test)
test_search_refresh_and_exits :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	snap := job_snap(0, 0)
	update(&t, snap[:], SEC, 0)
	search_set(&t, &s, "job")
	search_right(&t, &s)
	search_right(&t, &s)
	search_move(&t, &s, 1)
	testing.expect_value(tt, cur_row(&t, &s), "41")

	// A new job appears before 41 in the list: the highlight follows 41, count updates.
	append(&snap, mk(39, 21, 799, "job", 0, 0))
	update(&t, snap[:], 2 * SEC, 0)
	search_refresh(&t, &s)
	expect_srows(tt, &t, &s, {"[job x4]", "39", "40", "41", "42", "43"})
	testing.expect_value(tt, cur_row(&t, &s), "41")

	// PID 41 is reused by a new "job": not the same process, so the highlight goes to
	// the group row. The group stays expanded.
	for &p in snap {
		if p.key.pid == 41 {
			p = mk(41, 21, 5000, "job", 0, 0)
		}
	}
	update(&t, snap[:], 3 * SEC, 0)
	search_refresh(&t, &s)
	testing.expect_value(tt, cur_row(&t, &s), "[job x4]")

	// Members exit until one is left: the group becomes that process's row.
	drop :: proc(snap: ^[dynamic]Proc, pid: i32) {
		for p, i in snap {
			if p.key.pid == pid {
				ordered_remove(snap, i)
				return
			}
		}
	}
	drop(&snap, 39)
	drop(&snap, 41)
	drop(&snap, 42)
	update(&t, snap[:], 4 * SEC, 0)
	search_refresh(&t, &s)
	expect_srows(tt, &t, &s, {"40", "43"})
	testing.expect_value(tt, cur_row(&t, &s), "40")

	// A second "job" comes back: "job" still had a hit, so it reopens expanded and the
	// highlight stays on 40.
	append(&snap, mk(44, 21, 6000, "job", 0, 0))
	update(&t, snap[:], 5 * SEC, 0)
	search_refresh(&t, &s)
	expect_srows(tt, &t, &s, {"[job x2]", "40", "44", "43"})
	testing.expect_value(tt, cur_row(&t, &s), "40")

	// A single "job-go" that was never expanded gets a twin: it becomes a collapsed group,
	// and the highlight moves to the group row.
	search_move(&t, &s, 10)
	testing.expect_value(tt, cur_row(&t, &s), "43")
	append(&snap, mk(45, 21, 6001, "job-go", 0, 0))
	update(&t, snap[:], 6 * SEC, 0)
	search_refresh(&t, &s)
	expect_srows(tt, &t, &s, {"[job x2]", "40", "44", "[job-go x2]"})
	testing.expect_value(tt, cur_row(&t, &s), "[job-go x2]")

	// "job-go" is gone: the row now at the same position. "job" (44) keeps its state.
	drop(&snap, 43)
	drop(&snap, 45)
	drop(&snap, 40)
	update(&t, snap[:], 7 * SEC, 0)
	search_refresh(&t, &s)
	expect_srows(tt, &t, &s, {"44"})
	testing.expect_value(tt, cur_row(&t, &s), "44")
	testing.expect_value(tt, len(s.expanded), 1)

	// Every match exits: no highlight, enter is a no-op.
	only := [?]Proc{mk(1, 0, 100, "root")}
	update(&t, only[:], 8 * SEC, 0)
	search_refresh(&t, &s)
	testing.expect_value(tt, len(s.entries), 0)
	testing.expect_value(tt, len(s.expanded), 0) // no "job" left: its state is dropped
	testing.expect(tt, !search_enter(&t, &s))
	testing.expect_value(tt, sel_name(&t), "root")
}

@(test)
test_search_query_limits :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	for _ in 0 ..< QUERY_MAX + 10 {
		search_type(&t, &s, 'a')
	}
	testing.expect_value(tt, s.n, QUERY_MAX)
	search_set(&t, &s, "é")
	search_backspace(&t, &s) // removes both bytes
	testing.expect_value(tt, query(&s), "")
	search_backspace(&t, &s) // empty: no-op
	testing.expect_value(tt, query(&s), "")
}
