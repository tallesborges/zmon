package inspect

import "core:fmt"
import "core:strings"

// Socket snapshot model: one process's sockets, read by the caller from the OS
// (PROC_PIDFDSOCKETINFO per socket fd), grouped and formatted here. Addresses are shown
// as numbers; nothing is resolved.

Sock_Proto :: enum u8 {
	Tcp,
	Udp,
	Other_Inet, // raw IP, ICMP, ...
}

Socket :: struct {
	fd:    i32,
	proto: Sock_Proto,
	v4:    bool, // INI_IPV4
	v6:    bool, // INI_IPV6 (both: a dual-stack IPv6 socket)
	laddr: [16]u8, // IPv4 in the last 4 bytes, as in struct in4in6_addr
	faddr: [16]u8,
	lport: u16, // host order
	fport: u16,
	state: i32, // TCP only: TSI_S_*
}

TSI_LISTEN :: 1

tcp_state_name :: proc(s: i32) -> string {
	names := [?]string{"CLOSED", "LISTEN", "SYN_SENT", "SYN_RECEIVED", "ESTABLISHED", "CLOSE_WAIT", "FIN_WAIT_1", "CLOSING", "LAST_ACK", "FIN_WAIT_2", "TIME_WAIT"}
	if s >= 0 && int(s) < len(names) {
		return names[s]
	}
	return fmt.tprintf("state %d", s)
}

// "tcp4", "tcp6", "tcp46" (an IPv6 socket that also takes IPv4), "udp4", ...
proto_label :: proc(s: ^Socket) -> string {
	base := s.proto == .Tcp ? "tcp" : s.proto == .Udp ? "udp" : "ip"
	switch {
	case s.v4 && s.v6:
		return strings.concatenate({base, "46"}, context.temp_allocator)
	case s.v6:
		return strings.concatenate({base, "6"}, context.temp_allocator)
	}
	return strings.concatenate({base, "4"}, context.temp_allocator)
}

// The numeric address: dotted IPv4, or IPv6 in the RFC 5952 short form.
fmt_addr :: proc(a: [16]u8, v6: bool) -> string {
	if !v6 {
		return fmt.tprintf("%d.%d.%d.%d", a[12], a[13], a[14], a[15])
	}
	g: [8]u16
	for i in 0 ..< 8 {
		g[i] = u16(a[2 * i]) << 8 | u16(a[2 * i + 1])
	}
	if g[0] == 0 && g[1] == 0 && g[2] == 0 && g[3] == 0 && g[4] == 0 && g[5] == 0xffff {
		return fmt.tprintf("::ffff:%d.%d.%d.%d", a[12], a[13], a[14], a[15])
	}
	best, best_n := -1, 1 // the longest run of 2+ zero groups; the first one on a tie
	for i := 0; i < 8; {
		if g[i] != 0 {
			i += 1
			continue
		}
		j := i
		for j < 8 && g[j] == 0 {
			j += 1
		}
		if j - i > best_n {
			best, best_n = i, j - i
		}
		i = j
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < 8; i += 1 {
		if i == best {
			strings.write_string(&b, "::")
			i += best_n - 1
			continue
		}
		if i > 0 && i != best + best_n {
			strings.write_byte(&b, ':')
		}
		fmt.sbprintf(&b, "%x", g[i])
	}
	return strings.to_string(b)
}

// "127.0.0.1:8080", "[::1]:8080", "*:8080" is not used: the wildcard stays numeric
// (0.0.0.0 or ::) so it is not mistaken for a resolved name.
fmt_endpoint :: proc(a: [16]u8, port: u16, v6: bool) -> string {
	if v6 {
		return fmt.tprintf("[%s]:%d", fmt_addr(a, true), port)
	}
	return fmt.tprintf("%s:%d", fmt_addr(a, false), port)
}

Scope :: enum {
	Other,
	Loopback, // 127.0.0.0/8, ::1, ::ffff:127.x
	Any, // 0.0.0.0 or ::: every interface
}

scope_of :: proc(addr: [16]u8, v6: bool) -> Scope {
	a := addr
	if !v6 || (a[10] == 0xff && a[11] == 0xff && all_zero(a[:10])) {
		switch {
		case a[12] == 127:
			return .Loopback
		case a[12] == 0 && a[13] == 0 && a[14] == 0 && a[15] == 0:
			return .Any
		}
		return .Other
	}
	switch {
	case all_zero(a[:15]) && a[15] == 1:
		return .Loopback
	case all_zero(a[:]):
		return .Any
	}
	return .Other
}

@(private)
all_zero :: proc(b: []u8) -> bool {
	for x in b {
		if x != 0 {
			return false
		}
	}
	return true
}

Net_Counts :: struct {
	sockets:  int, // socket fds listed
	unread:   int, // socket fds whose details could not be read
	unix:     int, // local (unix-domain) sockets: counted, not listed
	other:    int, // other socket kinds: counted, not listed
	capped:   bool, // the fd list hit MAX_FDS
}

net_summary :: proc(socks: []Socket) -> (listen, conns, udp: int) {
	for &s in socks {
		switch {
		case s.proto == .Tcp && s.state == TSI_LISTEN:
			listen += 1
		case s.proto == .Tcp:
			conns += 1
		case s.proto == .Udp:
			udp += 1
		}
	}
	return
}
