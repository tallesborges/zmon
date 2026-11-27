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
test_socket_order_and_summary :: proc(tt: ^testing.T) {
	socks := [?]Socket {
		{fd = 8, proto = .Udp},
		{fd = 6, proto = .Tcp, state = 4},
		{fd = 3, proto = .Tcp, state = 1},
		{fd = 9, proto = .Other_Inet},
		{fd = 5, proto = .Tcp, state = 1},
	}
	ranks := [5]int{}
	for &sk, i in socks {
		ranks[i] = socket_rank(&sk)
	}
	testing.expect_value(tt, ranks, [5]int{2, 1, 0, 3, 0})
	l, c, u := net_summary(socks[:])
	testing.expect_value(tt, [3]int{l, c, u}, [3]int{2, 1, 1}) // UDP is never listening
	s := Socket{proto = .Tcp, v4 = true, v6 = true}
	testing.expect_value(tt, proto_label(&s), "tcp46")
	s = Socket{proto = .Udp, v6 = true}
	testing.expect_value(tt, proto_label(&s), "udp6")
}
