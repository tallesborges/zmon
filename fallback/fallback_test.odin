package fallback

import "core:testing"

import "../ptree"

proc_of :: proc(pid: i32, start: i64, denied := true) -> ptree.Proc {
	p := ptree.Proc {
		key    = {pid, start},
		ppid   = 1,
		cpu_ns = ptree.UNKNOWN,
		mem    = ptree.UNKNOWN,
		denied = denied,
	}
	ptree.set_name(&p, "daemon")
	return p
}

@(test)
test_parse_cputime :: proc(tt: ^testing.T) {
	cases := [?]struct {
		s:  string,
		ns: i64,
		ok: bool,
	} {
		{"0:00.00", 0, true},
		{"0:01.50", 1_500_000_000, true},
		{"9634:14.10", (9634 * 60 + 14) * SEC + 100_000_000, true}, // minutes past 59
		{"1:02:03.45", (3600 + 2 * 60 + 3) * SEC + 450_000_000, true},
		{"2-01:00:00.00", (2 * 86400 + 3600) * SEC, true},
		{"0:60.00", 0, false},
		{"1:2:3:4.00", 0, false},
		{"0:01", 0, false},
		{"0:01.5", 0, false},
		{"0:0x.00", 0, false},
		{"0:01,50", 0, false}, // a comma decimal (non-C locale) is rejected, not misread
		{"", 0, false},
	}
	for c in cases {
		ns, ok := parse_cputime(c.s)
		testing.expectf(tt, ok == c.ok && (!ok || ns == c.ns), "%q: got %v %v, want %v %v", c.s, ns, ok, c.ns, c.ok)
	}
}

@(test)
test_parse_output :: proc(tt: ^testing.T) {
	rows: [dynamic]Row
	defer delete(rows)
	testing.expect(tt, parse("    1  24960 636:27.68\n  408 237936 9640:23.95\n", &rows))
	testing.expect_value(tt, len(rows), 2)
	testing.expect_value(tt, rows[0], Row{1, 24960 * 1024, (636 * 60 + 27) * SEC + 680_000_000})
	testing.expect_value(tt, rows[1].pid, 408)
	testing.expect(tt, parse("", &rows))
	testing.expect_value(tt, len(rows), 0)
	testing.expect(tt, parse("\n  \n", &rows))
	testing.expect(tt, !parse("1 24960\n", &rows)) // missing field
	testing.expect(tt, !parse("1 24960 0:00.00 extra\n", &rows))
	testing.expect(tt, !parse("PID RSS TIME\n1 24960 0:00.00\n", &rows)) // a header
	testing.expect(tt, !parse("0 100 0:00.00\n", &rows)) // PID 0 is never asked for
	testing.expect(tt, !parse("1 -5 0:00.00\n", &rows))
}

@(test)
test_wanted :: proc(tt: ^testing.T) {
	snap := [?]ptree.Proc{proc_of(0, 1), proc_of(1, 2), proc_of(5, 3, denied = false), proc_of(7, 4)}
	keys: [dynamic]ptree.Key
	defer delete(keys)
	wanted(snap[:], &keys)
	testing.expect_value(tt, len(keys), 2) // PID 0 and the readable one are left out
	testing.expect_value(tt, keys[0], ptree.Key{1, 2})
	testing.expect_value(tt, keys[1], ptree.Key{7, 4})
}

@(test)
test_cpu_from_two_samples :: proc(tt: ^testing.T) {
	c: Cache
	defer destroy(&c)
	k := ptree.Key{408, 100}
	apply(&c, {k}, {{408, 200 << 20, 10 * SEC}}, 1 * SEC)
	testing.expect_value(tt, c.entries[408].pct, -1) // one sample: no CPU
	// 2.5 s of CPU over 5.2 s real time (the interval drifts): 48.08%.
	apply(&c, {k}, {{408, 210 << 20, 12 * SEC + SEC / 2}}, 6 * SEC + SEC / 5)
	testing.expect(tt, abs(c.entries[408].pct - 250.0 / 5.2) < 1e-9)
	testing.expect_value(tt, c.entries[408].rss, 210 << 20)
	// Idle: a measured 0, not unknown.
	apply(&c, {k}, {{408, 210 << 20, 12 * SEC + SEC / 2}}, 11 * SEC)
	testing.expect_value(tt, c.entries[408].pct, 0)
	// A lower CPU time (counter reset) gives no CPU instead of a negative one.
	apply(&c, {k}, {{408, 210 << 20, 1 * SEC}}, 16 * SEC)
	testing.expect_value(tt, c.entries[408].pct, -1)
	// Over 200%: several cores.
	apply(&c, {k}, {{408, 210 << 20, 11 * SEC}}, 21 * SEC)
	testing.expect_value(tt, c.entries[408].pct, 200)
}

@(test)
test_pid_reuse_and_exit :: proc(tt: ^testing.T) {
	c: Cache
	defer destroy(&c)
	old := ptree.Key{50, 100}
	apply(&c, {old, {51, 100}}, {{50, 1 << 20, 50 * SEC}, {51, 1 << 20, 0}}, 1 * SEC)
	// PID 50 is a new process now (new start time): no delta against the old one.
	reused := ptree.Key{50, 900}
	apply(&c, {reused, {51, 100}}, {{50, 1 << 20, 1 * SEC}, {51, 1 << 20, 0}}, 6 * SEC)
	testing.expect_value(tt, c.entries[50].key, reused)
	testing.expect_value(tt, c.entries[50].pct, -1)
	// 51 exited between the snapshot and the query: ps does not list it, so it is dropped.
	apply(&c, {reused, {51, 100}}, {{50, 1 << 20, 1 * SEC}}, 11 * SEC)
	_, has := c.entries[51]
	testing.expect(tt, !has)
	// Not requested any more (readable again, or gone): dropped too. State stays bounded.
	apply(&c, {}, {{50, 1 << 20, 1 * SEC}}, 16 * SEC)
	testing.expect_value(tt, len(c.entries), 0)
}

@(test)
test_fill_fresh_only :: proc(tt: ^testing.T) {
	c: Cache
	defer destroy(&c)
	k := ptree.Key{408, 100}
	apply(&c, {k}, {{408, 200 << 20, 10 * SEC}}, 1 * SEC)
	apply(&c, {k}, {{408, 200 << 20, 11 * SEC}}, 6 * SEC)
	snap := [?]ptree.Proc{proc_of(408, 100), proc_of(409, 100), proc_of(5, 3, denied = false)}
	fill(&c, snap[:], 7 * SEC)
	testing.expect(tt, snap[0].ps)
	testing.expect_value(tt, snap[0].mem, 200 << 20)
	testing.expect_value(tt, snap[0].ps_cpu, 20)
	testing.expect(tt, !snap[1].ps) // no sample: stays unknown
	testing.expect_value(tt, snap[1].mem, ptree.UNKNOWN)
	testing.expect(tt, !snap[2].ps)

	// A query fails: the last sample is kept, but only until it is stale.
	failed(&c)
	testing.expect_value(tt, c.status, Status.Failed)
	snap2 := [?]ptree.Proc{proc_of(408, 100)}
	fill(&c, snap2[:], 6 * SEC + STALE_NS)
	testing.expect(tt, snap2[0].ps)
	snap3 := [?]ptree.Proc{proc_of(408, 100)}
	fill(&c, snap3[:], 6 * SEC + STALE_NS + 1)
	testing.expect(tt, !snap3[0].ps)
	testing.expect_value(tt, snap3[0].mem, ptree.UNKNOWN)
	testing.expect_value(tt, len(c.entries), 0) // the stale sample is gone for good

	// A different process on the same PID never gets the sample.
	apply(&c, {k}, {{408, 300 << 20, 12 * SEC}}, 20 * SEC)
	snap4 := [?]ptree.Proc{proc_of(408, 777)}
	fill(&c, snap4[:], 21 * SEC)
	testing.expect(tt, !snap4[0].ps)
}
