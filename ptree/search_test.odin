package ptree

import "core:testing"

// shell(10) has build(20) -> {cc(30), ld(31)} and editor(21). Two "cc" exist: 30 and 130.
search_snap :: proc() -> [dynamic]Proc {
	s := base()
	append(&s, mk(130, 21, 600, "cc", 0, 0), mk(301, 1, 700, "Worker-30", 0, 0), mk(3, 1, 105, "xcc", 0, 0))
	return s
}

match_names :: proc(t: ^Tree, s: ^Search) -> []string {
	out := make([]string, len(s.matches), context.temp_allocator)
	for m, i in s.matches {
		out[i] = name(&t.procs[m.idx])
	}
	return out
}

match_pids :: proc(t: ^Tree, s: ^Search) -> []i32 {
	out := make([]i32, len(s.matches), context.temp_allocator)
	for m, i in s.matches {
		out[i] = t.procs[m.idx].key.pid
	}
	return out
}

cur_pid :: proc(t: ^Tree, s: ^Search) -> i32 {
	i, ok := search_current(t, s)
	return ok ? t.procs[i].key.pid : -1
}

expect_pids :: proc(tt: ^testing.T, got, want: []i32, loc := #caller_location) {
	testing.expectf(tt, len(got) == len(want), "pids %v, want %v", got, want, loc = loc)
	for i in 0 ..< min(len(got), len(want)) {
		testing.expectf(tt, got[i] == want[i], "pids %v, want %v", got, want, loc = loc)
	}
}

@(test)
test_search_finds_hidden_and_accept_reveals :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	select_pid(&t, 10)
	expect_rows(tt, &t, {"root", "xcc", "daemon", "shell", "Worker-30"})
	search_set(&t, &s, "LD") // case-insensitive; ld is under collapsed build
	expect_pids(tt, match_pids(&t, &s), {31, 20}) // "ld" (prefix), then "build" (substring)
	expect_rows(tt, &t, {"root", "xcc", "daemon", "shell", "Worker-30"}) // search does not change the tree
	testing.expect_value(tt, sel_name(&t), "shell")
	testing.expect(tt, search_accept(&t, &s))
	testing.expect_value(tt, sel_name(&t), "ld")
	testing.expect(tt, is_expanded(&t, t.by_pid[20]))
	testing.expect(tt, is_expanded(&t, t.by_pid[10]))
	testing.expect_value(tt, t.rows[t.sel_row].depth, 3)
}

@(test)
test_search_duplicates_and_rank :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	search_set(&t, &s, "cc")
	// prefix matches (cc 30, cc 130) before substring matches (xcc 3); PID order inside.
	expect_pids(tt, match_pids(&t, &s), {30, 130, 3})
	testing.expect_value(tt, cur_pid(&t, &s), 30)
	search_move(&t, &s, 1)
	testing.expect_value(tt, cur_pid(&t, &s), 130)
	search_move(&t, &s, 10)
	testing.expect_value(tt, cur_pid(&t, &s), 3)
	search_move(&t, &s, -10)
	testing.expect_value(tt, cur_pid(&t, &s), 30)
	search_move(&t, &s, 1)
	testing.expect(tt, search_accept(&t, &s))
	testing.expect_value(tt, t.procs[t.rows[t.sel_row].idx].key.pid, 130) // the second cc, not the first
	testing.expect_value(tt, t.procs[t.parent[t.by_pid[130]]].key.pid, 21)
}

@(test)
test_search_pid :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	// "30": exact PID 30, then 301 by its name "Worker-30" (also a PID prefix match).
	search_set(&t, &s, "30")
	expect_pids(tt, match_pids(&t, &s), {30, 301})
	testing.expect_value(tt, s.matches[0].rank, RANK_PID)
	testing.expect_value(tt, s.matches[1].rank, RANK_SUBSTR) // matched by name, ranked as such
	search_set(&t, &s, "3")
	// exact PID 3, the name "Worker-30", then PID prefixes 30 and 31 (not 130).
	expect_pids(tt, match_pids(&t, &s), {3, 301, 30, 31})
	testing.expect_value(tt, s.matches[2].rank, RANK_PID_PREFIX)
	search_set(&t, &s, "99999999999") // too long for a PID: name search only
	testing.expect_value(tt, len(s.matches), 0)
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
	testing.expect_value(tt, len(s.matches), 0)
	for b in transmute([]u8)string("nope") {
		search_type(&t, &s, b)
	}
	testing.expect_value(tt, query(&s), "nope")
	testing.expect_value(tt, len(s.matches), 0)
	testing.expect(tt, !search_accept(&t, &s))
	testing.expect_value(tt, sel_name(&t), "editor") // unchanged
	search_backspace(&t, &s)
	search_backspace(&t, &s)
	testing.expect_value(tt, query(&s), "no")
	testing.expect_value(tt, len(s.matches), 0)
	search_backspace(&t, &s)
	testing.expect_value(tt, query(&s), "n")
	expect_pids(tt, match_pids(&t, &s), {5}) // "daemon"
	search_type(&t, &s, '\t') // control bytes are not text
	testing.expect_value(tt, query(&s), "n")
}

@(test)
test_search_refresh_when_match_exits :: proc(tt: ^testing.T) {
	t: Tree
	s: Search
	defer destroy(&t)
	defer search_destroy(&s)
	update(&t, search_snap()[:], SEC, 0)
	search_set(&t, &s, "cc")
	search_move(&t, &s, 1) // highlight cc 130
	snap := search_snap()
	append(&snap, mk(7, 1, 106, "cc", 0, 0)) // new cc with a lower PID appears
	update(&t, snap[:], 2 * SEC, 0)
	search_refresh(&t, &s)
	expect_pids(tt, match_pids(&t, &s), {7, 30, 130, 3})
	testing.expect_value(tt, cur_pid(&t, &s), 130) // highlight follows its process

	rest := make([dynamic]Proc, context.temp_allocator)
	for p in snap {
		if p.key.pid != 130 {
			append(&rest, p)
		}
	}
	update(&t, rest[:], 3 * SEC, 0)
	search_refresh(&t, &s)
	expect_pids(tt, match_pids(&t, &s), {7, 30, 3})
	testing.expect_value(tt, cur_pid(&t, &s), 3) // same position, next match

	// PID reuse: 3 is now a new process "cc-new" that also matches. The highlight does not
	// follow the PID; it takes the match now at the same position.
	for &p in rest {
		if p.key.pid == 3 {
			p = mk(3, 1, 999, "cc-new", 0, 0)
		}
	}
	update(&t, rest[:], 4 * SEC, 0)
	search_refresh(&t, &s)
	expect_pids(tt, match_pids(&t, &s), {3, 7, 30})
	testing.expect_value(tt, s.row, 2)
	testing.expect_value(tt, cur_pid(&t, &s), 30)

	// Every match exits: no highlight, accept is a no-op.
	only := [?]Proc{mk(1, 0, 100, "root")}
	update(&t, only[:], 5 * SEC, 0)
	search_refresh(&t, &s)
	testing.expect_value(tt, len(s.matches), 0)
	testing.expect(tt, !search_accept(&t, &s))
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
