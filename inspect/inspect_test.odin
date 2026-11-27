package inspect

import "core:strings"
import "core:testing"

import "../ptree"

procargs :: proc(argc: i32, exec_path: string, args: []string, env: []string) -> []u8 {
	b := make([dynamic]u8, context.temp_allocator)
	nb := transmute([4]u8)argc
	append(&b, ..nb[:])
	append(&b, exec_path)
	append(&b, 0, 0, 0) // padding
	for a in args {
		append(&b, a)
		append(&b, 0)
	}
	for e in env {
		append(&b, e)
		append(&b, 0)
	}
	return b[:]
}

@(test)
test_parse_args_not_env :: proc(tt: ^testing.T) {
	buf := procargs(3, "/tmp/zqx/bin/tool", {"tool", "one two", ""}, {"ZQX_SECRET=zqx-env-value", "HOME=/tmp/zqx"})
	a := parse_procargs2(buf)
	testing.expect(tt, a.ok)
	testing.expect_value(tt, a.argc, 3)
	testing.expect_value(tt, a.exec_path, "/tmp/zqx/bin/tool")
	testing.expect_value(tt, a.n, 3)
	testing.expect_value(tt, a.args[1], "one two")
	testing.expect_value(tt, a.args[2], "") // an empty argument is kept
	for k in 0 ..< a.n {
		testing.expect(tt, !strings.contains(a.args[k], "ZQX_SECRET"))
	}
}

@(test)
test_parse_args_caps_and_bad_input :: proc(tt: ^testing.T) {
	many := make([]string, 80, context.temp_allocator)
	for &s in many {
		s = "x"
	}
	a := parse_procargs2(procargs(80, "/p", many, {"ZQX_SECRET=v"}))
	testing.expect_value(tt, a.argc, 80)
	testing.expect_value(tt, a.n, MAX_ARGS) // the rest are counted, not read
	short := parse_procargs2(procargs(5, "/p", {"a", "b"}, {}))
	testing.expect(tt, short.ok)
	testing.expect_value(tt, short.n, 2) // argc says 5, the buffer holds 2
	testing.expect(tt, !parse_procargs2({1, 0}).ok)
	testing.expect(tt, !parse_procargs2({1, 0, 0, 0, 'a', 'b'}).ok) // path never ends
	neg := i32(-1)
	nb := transmute([4]u8)neg
	testing.expect(tt, !parse_procargs2(nb[:]).ok)
}

@(test)
test_clean :: proc(tt: ^testing.T) {
	run :: proc(s: string, max_bytes := 1 << 20) -> (string, bool) {
		b := make([dynamic]u8, context.temp_allocator)
		cut := clean(&b, s, max_bytes)
		return string(b[:]), cut
	}
	got, _ := run("plain é ✓")
	testing.expect_value(tt, got, "plain é ✓")
	got, _ = run("\x1b[31mred\x1b[0m\ttab\nnl\x7f")
	testing.expect_value(tt, got, "?[31mred?[0m?tab?nl?")
	got, _ = run("c1\u009b2J") // C1 CSI
	testing.expect_value(tt, got, "c1?2J")
	got, _ = run("bidi\u202eevil\u2066x")
	testing.expect_value(tt, got, "bidi?evil?x")
	got, _ = run("bad\xff\xfeutf8")
	testing.expect_value(tt, got, "bad??utf8")
	got2, cut := run("ééé", 5) // never splits a character
	testing.expect_value(tt, got2, "éé")
	testing.expect(tt, cut)
}

@(test)
test_snap_caps_and_reset :: proc(tt: ^testing.T) {
	s: Snap
	defer destroy(&s)
	t := put(&s, "/tmp/zqx\x07")
	testing.expect_value(tt, get(&s, t), "/tmp/zqx?")
	testing.expect_value(tt, get(&s, put(&s, "abcdef", 3)), "abc") // a per-value cap
	testing.expect(tt, !s.truncated)
	append(&s.args, Arg{})
	s.argc, s.threads = 3, 7
	reset(&s)
	testing.expect_value(tt, len(s.args), 0)
	testing.expect_value(tt, s.argc, 0)
	testing.expect_value(tt, s.nfds, -1)
	old := ([^]u8)(raw_data(s.text))[:cap(s.text)]
	for b in old {
		testing.expect_value(tt, b, 0) // old text zeroed
		if b != 0 {
			break
		}
	}
	big := strings.repeat("z", SNAP_MAX_BYTES + 10, context.temp_allocator)
	put(&s, big)
	testing.expect_value(tt, len(s.text), SNAP_MAX_BYTES)
	testing.expect(tt, s.truncated)
	destroy(&s)
	testing.expect_value(tt, get(&s, put(&s, "after destroy")), "after destroy") // reusable
}

@(test)
test_identity_wrap_names :: proc(tt: ^testing.T) {
	k := ptree.Key{42, 1000}
	testing.expect_value(tt, identity(true, false, 1000, k), Identity.Same)
	testing.expect_value(tt, identity(false, false, 0, k), Identity.Exited)
	testing.expect_value(tt, identity(true, true, 1000, k), Identity.Exited)
	testing.expect_value(tt, identity(true, false, 2000, k), Identity.Reused)
	out := make([dynamic]string, context.temp_allocator)
	wrap("abcdéfg", 3, &out)
	testing.expect_value(tt, len(out), 3)
	testing.expect_value(tt, out[1], "déf")
	testing.expect_value(tt, out[2], "g")
	clear(&out)
	wrap("", 5, &out)
	testing.expect_value(tt, len(out), 1)
	testing.expect_value(tt, mode_of(1), "r")
	testing.expect_value(tt, mode_of(3), "rw")
	testing.expect_value(tt, mode_of(0x400002), "w")
	testing.expect_value(tt, fd_type_name(1), "file")
	testing.expect_value(tt, fd_type_name(99), "other")
}

@(test)
test_fmt_cputime :: proc(tt: ^testing.T) {
	testing.expect_value(tt, fmt_cputime(0), "0.00 s") // a measured zero, not unknown
	testing.expect_value(tt, fmt_cputime(350_000_000), "0.35 s")
	testing.expect_value(tt, fmt_cputime(62_350_000_000), "1m02.35s")
	testing.expect_value(tt, fmt_cputime((3 * 3600 + 4 * 60 + 5) * 1_000_000_000), "3h04m05s")
}
