package ptree

import "core:slice"
import "core:strings"

// Search over every process in the current snapshot, collapsed branches included. It
// only reads the tree; search_accept is the one call that changes the tree's selection.
QUERY_MAX :: 64

Match :: struct {
	idx:  int, // into Tree.procs; valid until the next update
	rank: int,
}

// Rank order: exact PID, name prefix, name substring, PID prefix. Then PID order.
RANK_PID :: 0
RANK_PREFIX :: 1
RANK_SUBSTR :: 2
RANK_PID_PREFIX :: 3

Search :: struct {
	buf:     [QUERY_MAX]u8, // the query as typed
	n:       int,
	matches: [dynamic]Match,
	cur:     Key, // highlighted match
	has_cur: bool,
	row:     int, // index of cur in matches
	top:     int,
}

search_destroy :: proc(s: ^Search) {
	delete(s.matches)
}

query :: proc(s: ^Search) -> string {
	return string(s.buf[:s.n])
}

// Replaces the query (cut to QUERY_MAX bytes on a UTF-8 boundary) and highlights the
// best match.
search_set :: proc(t: ^Tree, s: ^Search, q: string) {
	n := min(len(q), QUERY_MAX)
	for n > 0 && n < len(q) && q[n] & 0xC0 == 0x80 {
		n -= 1
	}
	copy(s.buf[:], q[:n])
	s.n = n
	s.has_cur, s.row, s.top = false, 0, 0
	search_refresh(t, s)
}

// Adds one typed byte. Control bytes are ignored.
search_type :: proc(t: ^Tree, s: ^Search, b: u8) {
	if b < 0x20 || b == 0x7f || s.n >= QUERY_MAX {
		return
	}
	tmp := s.buf
	tmp[s.n] = b
	search_set(t, s, string(tmp[:s.n + 1]))
}

// Removes the last character (a whole UTF-8 sequence).
search_backspace :: proc(t: ^Tree, s: ^Search) {
	n := s.n
	for n > 0 {
		n -= 1
		if s.buf[n] & 0xC0 != 0x80 {
			break
		}
	}
	tmp := s.buf
	search_set(t, s, string(tmp[:n]))
}

// Recomputes the matches against the tree's current snapshot. Call after each update.
// The highlight follows its process; if that process is gone, the match now at the same
// position is highlighted.
search_refresh :: proc(t: ^Tree, s: ^Search) {
	clear(&s.matches)
	q := strings.to_lower(query(s), context.temp_allocator)
	if q != "" {
		qpid, digits := parse_pid(q)
		lower: [NAME_MAX]u8
		for &p, i in t.procs {
			nm := name(&p)
			for j in 0 ..< len(nm) {
				lower[j] = 'A' <= nm[j] && nm[j] <= 'Z' ? nm[j] + 32 : nm[j]
			}
			ln := string(lower[:len(nm)])
			rank := -1
			switch {
			case digits && p.key.pid == qpid:
				rank = RANK_PID
			case strings.has_prefix(ln, q):
				rank = RANK_PREFIX
			case strings.contains(ln, q):
				rank = RANK_SUBSTR
			case digits && pid_has_prefix(p.key.pid, q):
				rank = RANK_PID_PREFIX
			}
			if rank >= 0 {
				append(&s.matches, Match{i, rank})
			}
		}
		// Procs are in PID order, so a stable sort by rank keeps PID order inside a rank.
		slice.stable_sort_by(s.matches[:], proc(a, b: Match) -> bool {return a.rank < b.rank})
	}

	if len(s.matches) == 0 {
		s.has_cur, s.row, s.top = false, 0, 0
		return
	}
	if s.has_cur {
		for m, r in s.matches {
			if t.procs[m.idx].key == s.cur {
				s.row = r
				return
			}
		}
	}
	search_select(t, s, s.row)
}

search_move :: proc(t: ^Tree, s: ^Search, delta: int) {
	search_select(t, s, s.row + delta)
}

search_select :: proc(t: ^Tree, s: ^Search, r: int) {
	if len(s.matches) == 0 {
		return
	}
	s.row = clamp(r, 0, len(s.matches) - 1)
	s.cur, s.has_cur = t.procs[s.matches[s.row].idx].key, true
}

search_current :: proc(t: ^Tree, s: ^Search) -> (int, bool) {
	if !s.has_cur || s.row >= len(s.matches) {
		return -1, false
	}
	return s.matches[s.row].idx, true
}

// Selects the highlighted match in the tree and expands its ancestors. False when there
// is no match; the tree is then unchanged.
search_accept :: proc(t: ^Tree, s: ^Search) -> bool {
	return s.has_cur && select_key(t, s.cur)
}

search_scroll :: proc(s: ^Search, visible: int) {
	if visible <= 0 {
		return
	}
	if s.row < s.top {
		s.top = s.row
	}
	if s.row >= s.top + visible {
		s.top = s.row - visible + 1
	}
	s.top = clamp(s.top, 0, max(0, len(s.matches) - visible))
}

@(private)
parse_pid :: proc(q: string) -> (pid: i32, ok: bool) {
	if q == "" || len(q) > 10 {
		return 0, false
	}
	v: i64
	for ch in transmute([]u8)q {
		if ch < '0' || ch > '9' {
			return 0, false
		}
		v = v * 10 + i64(ch - '0')
	}
	return i32(min(v, i64(max(i32)))), true
}

@(private)
pid_has_prefix :: proc(pid: i32, q: string) -> bool {
	digits: [12]u8
	n := 0
	v := pid
	for {
		digits[len(digits) - 1 - n] = u8('0' + v % 10)
		n += 1
		v /= 10
		if v == 0 {
			break
		}
	}
	return strings.has_prefix(string(digits[len(digits) - n:]), q)
}
