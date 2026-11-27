package inspect

import "core:testing"

v4 :: proc(a, b, c, d: u8) -> (r: [16]u8) {
	r[12], r[13], r[14], r[15] = a, b, c, d
	return
}

v6 :: proc(groups: [8]u16) -> (r: [16]u8) {
	for g, i in groups {
		r[2 * i], r[2 * i + 1] = u8(g >> 8), u8(g)
	}
	return
}

doc_texts :: proc(d: ^Doc) -> []string {
	out := make([]string, len(d.lines), context.temp_allocator)
	for &l, i in d.lines {
		lb := line_label(&l)
		out[i] = lb == "" ? line_text(d, &l) : string_cat(lb, " | ", line_text(d, &l))
	}
	return out
}

string_cat :: proc(a, b, c: string) -> string {
	buf := make([]u8, len(a) + len(b) + len(c), context.temp_allocator)
	copy(buf, a)
	copy(buf[len(a):], b)
	copy(buf[len(a) + len(b):], c)
	return string(buf)
}

expect_lines :: proc(tt: ^testing.T, d: ^Doc, want: []string, loc := #caller_location) {
	got := doc_texts(d)
	testing.expectf(tt, len(got) == len(want), "lines %v, want %v", got, want, loc = loc)
	for i in 0 ..< min(len(got), len(want)) {
		testing.expectf(tt, got[i] == want[i], "line %d: %q, want %q", i, got[i], want[i], loc = loc)
	}
}

@(test)
test_addresses :: proc(tt: ^testing.T) {
	testing.expect_value(tt, fmt_addr(v4(127, 0, 0, 1), false), "127.0.0.1")
	testing.expect_value(tt, fmt_addr(v6({0, 0, 0, 0, 0, 0, 0, 1}), true), "::1")
	testing.expect_value(tt, fmt_addr(v6({}), true), "::")
	testing.expect_value(tt, fmt_addr(v6({0x2001, 0xdb8, 0, 0, 1, 0, 0, 1}), true), "2001:db8::1:0:0:1") // first longest run
	testing.expect_value(tt, fmt_addr(v6({0x2001, 0xdb8, 0, 1, 0, 0, 0, 1}), true), "2001:db8:0:1::1") // a lone 0 stays
	testing.expect_value(tt, fmt_addr(v6({0xfe80, 0, 0, 0, 0xabcd, 0, 0, 0}), true), "fe80::abcd:0:0:0")
	testing.expect_value(tt, fmt_addr(v6({1, 2, 3, 4, 5, 6, 7, 8}), true), "1:2:3:4:5:6:7:8")
	mapped := v4(127, 0, 0, 1)
	mapped[10], mapped[11] = 0xff, 0xff
	testing.expect_value(tt, fmt_addr(mapped, true), "::ffff:127.0.0.1")
	testing.expect_value(tt, fmt_endpoint(v6({0, 0, 0, 0, 0, 0, 0, 1}), 8080, true), "[::1]:8080")
	testing.expect_value(tt, fmt_endpoint(v4(0, 0, 0, 0), 53, false), "0.0.0.0:53")
	testing.expect_value(tt, scope_of(v4(127, 5, 0, 1), false), Scope.Loopback)
	testing.expect_value(tt, scope_of(v4(0, 0, 0, 0), false), Scope.Any)
	testing.expect_value(tt, scope_of(v4(192, 0, 2, 7), false), Scope.Other)
	testing.expect_value(tt, scope_of(v6({0, 0, 0, 0, 0, 0, 0, 1}), true), Scope.Loopback)
	testing.expect_value(tt, scope_of(v6({}), true), Scope.Any)
	testing.expect_value(tt, scope_of(mapped, true), Scope.Loopback)
	testing.expect_value(tt, scope_of(v6({0x2001, 0xdb8, 0, 0, 0, 0, 0, 1}), true), Scope.Other)
	testing.expect_value(tt, tcp_state_name(4), "ESTABLISHED")
	testing.expect_value(tt, tcp_state_name(10), "TIME_WAIT")
	testing.expect_value(tt, tcp_state_name(42), "state 42")
}

@(test)
test_net_doc_groups :: proc(tt: ^testing.T) {
	d: Doc
	defer destroy(&d)
	lo := v4(127, 0, 0, 1)
	socks := [?]Socket {
		{fd = 3, proto = .Tcp, v4 = true, laddr = lo, lport = 40000, state = 1},
		{fd = 4, proto = .Tcp, v6 = true, laddr = v6({0, 0, 0, 0, 0, 0, 0, 1}), lport = 40001, state = 1},
		{fd = 5, proto = .Tcp, v4 = true, v6 = true, lport = 40002, state = 1}, // dual-stack ::
		{fd = 6, proto = .Tcp, v4 = true, laddr = lo, lport = 51000, faddr = lo, fport = 40000, state = 4},
		{fd = 7, proto = .Tcp, v4 = true, laddr = lo, lport = 51001, faddr = lo, fport = 40000, state = 5},
		{fd = 8, proto = .Udp, v4 = true, laddr = lo, lport = 5000}, // bound, no peer
		{fd = 9, proto = .Udp, v4 = true, laddr = lo, lport = 5001, faddr = lo, fport = 5000}, // connected
		{fd = 10, proto = .Udp, v4 = true, lport = 5353}, // 0.0.0.0
	}
	net_doc(&d, socks[:], {sockets = 11, unix = 2, unread = 1})
	expect_lines(tt, &d, {
		"TCP listening (3)",
		"tcp4 fd3 | 127.0.0.1:40000  loopback only",
		"tcp6 fd4 | [::1]:40001  loopback only",
		"tcp46 fd5 | [::]:40002  all interfaces",
		"TCP connections (2)",
		"tcp4 fd6 | ESTABLISHED 127.0.0.1:51000 -> 127.0.0.1:40000",
		"tcp4 fd7 | CLOSE_WAIT 127.0.0.1:51001 -> 127.0.0.1:40000",
		"UDP (3)",
		"udp4 fd8 | 127.0.0.1:5000  no peer  loopback only",
		"udp4 fd9 | 127.0.0.1:5001 -> 127.0.0.1:5000",
		"udp4 fd10 | 0.0.0.0:5353  no peer  all interfaces",
		"also 2 local (unix) and 0 other sockets, not listed",
		"1 of 11 sockets could not be read",
	})
	l, c, u := net_summary(socks[:])
	testing.expect_value(tt, [3]int{l, c, u}, [3]int{3, 2, 3}) // UDP never counts as listening
}

@(test)
test_net_doc_empty_cases :: proc(tt: ^testing.T) {
	d: Doc
	defer destroy(&d)
	net_doc(&d, {}, {})
	expect_lines(tt, &d, {"no sockets"})
	reset(&d)
	net_doc(&d, {}, {sockets = 2, unix = 2})
	expect_lines(tt, &d, {"no TCP or UDP sockets", "also 2 local (unix) and 0 other sockets, not listed"})
	reset(&d)
	net_doc(&d, {}, {sockets = 3, unread = 3})
	expect_lines(tt, &d, {"3 sockets could not be read"})
	reset(&d)
	net_doc(&d, {}, {capped = true})
	expect_lines(tt, &d, {"no sockets", "only the first 1024 file descriptors were checked"})
}
