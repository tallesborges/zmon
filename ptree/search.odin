package ptree

import "core:slice"
import "core:strings"

// Search over every process in the current snapshot, collapsed branches included. Hits
// are grouped by exact name: a name with one hit is a plain process row, a name with
// more is a group row that expands to its processes. Search only reads the tree;
// search_enter on a process is the one call that changes the tree's selection.
// All state is rebuilt from the current snapshot, so it is bounded by its size.
QUERY_MAX :: 64

Match :: struct {
	idx:  int, // into Tree.procs; valid until the next update
	rank: int,
}

// Rank order: exact PID, name prefix, name substring, PID prefix.
RANK_PID :: 0
RANK_PREFIX :: 1
RANK_SUBSTR :: 2
RANK_PID_PREFIX :: 3

// A process name as a comparable value, so it can be a map key.
Name :: struct {
	n: u8,
	b: [NAME_MAX]u8,
}

name_of :: proc(p: ^Proc) -> Name {
	return Name{p.name_len, p.name}
}

name_str :: proc(n: ^Name) -> string {
	return string(n.b[:n.n])
}

Group :: struct {
	name:      Name,
	rank:      int, // best rank of its members
	first:     int, // members are matches[first:first+count], in PID order
	count:     int,
	pid:       i32, // lowest member PID; orders groups of the same rank
	cpu:       f64, // sum over the members with a CPU reading
	cpu_known: int,
	mem:       i64, // sum of footprint over the members with a native reading
	mem_known: int,
	rss:       i64, // sum of RSS over the members read by the ps fallback; never added to mem
	rss_known: int,
}

// A visible row: a group header (member < 0) or a process (member indexes matches).
// A group with one member has no header; its process row stands for it.
Entry :: struct {
	group:  int,
	member: int,
}

// The highlighted row, by identity: a process (Key) or a group header (Name).
Cursor :: struct {
	name:   Name,
	key:    Key,
	member: bool,
}

Search :: struct {
	buf:      [QUERY_MAX]u8, // the query as typed
	n:        int,
	matches:  [dynamic]Match, // contiguous per group
	groups:   [dynamic]Group, // in rank order, then lowest PID
	entries:  [dynamic]Entry,
	expanded: map[Name]struct{}, // names of current groups only
	cur:      Cursor,
	has_cur:  bool,
	row:      int, // index of cur in entries
	top:      int,
}

search_destroy :: proc(s: ^Search) {
	delete(s.matches)
	delete(s.groups)
	delete(s.entries)
	delete(s.expanded)
}

query :: proc(s: ^Search) -> string {
	return string(s.buf[:s.n])
}

// Replaces the query (cut to QUERY_MAX bytes on a UTF-8 boundary) and highlights the
// first row. An exact PID match is highlighted itself, with its group expanded, so
// "/1234 enter" reveals PID 1234.
search_set :: proc(t: ^Tree, s: ^Search, q: string) {
	n := min(len(q), QUERY_MAX)
	for n > 0 && n < len(q) && q[n] & 0xC0 == 0x80 {
		n -= 1
	}
	copy(s.buf[:], q[:n])
	s.n = n
	s.has_cur, s.row, s.top = false, 0, 0
	search_refresh(t, s)
	if len(s.groups) == 0 || s.groups[0].rank != RANK_PID {
		return
	}
	g := &s.groups[0]
	for m in g.first ..< g.first + g.count {
		if s.matches[m].rank == RANK_PID {
			if g.count > 1 {
				s.expanded[g.name] = {}
			}
			s.cur, s.has_cur = Cursor{g.name, t.procs[s.matches[m].idx].key, true}, true
			build_entries(s)
			relocate(t, s)
			return
		}
	}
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

// Recomputes the hits, groups, and rows against the tree's current snapshot. Call after
// each update. The highlight follows its process; if that process is gone, or now sits
// in a collapsed group, it moves to its name's row, and if the name is gone, to the row
// now at the same position.
search_refresh :: proc(t: ^Tree, s: ^Search) {
	clear(&s.matches)
	clear(&s.groups)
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
	}

	// Sort the hits by name, then PID, so each group is contiguous and in PID order.
	Hit :: struct {
		m:    Match,
		name: Name,
		pid:  i32,
	}
	hits := make([]Hit, len(s.matches), context.temp_allocator)
	for m, i in s.matches {
		hits[i] = Hit{m, name_of(&t.procs[m.idx]), t.procs[m.idx].key.pid}
	}
	slice.sort_by(hits, proc(a, b: Hit) -> bool {
		x, y := a, b
		na, nb := name_str(&x.name), name_str(&y.name)
		return na < nb || (na == nb && x.pid < y.pid)
	})
	for h, i in hits {
		s.matches[i] = h.m
		if len(s.groups) == 0 || h.name != s.groups[len(s.groups) - 1].name {
			append(&s.groups, Group{name = h.name, rank = h.m.rank, first = i, pid = h.pid})
		}
		g := &s.groups[len(s.groups) - 1]
		g.count += 1
		g.rank = min(g.rank, h.m.rank)
		if c := t.cpu_pct[h.m.idx]; c >= 0 {
			g.cpu += c
			g.cpu_known += 1
		}
		if p := &t.procs[h.m.idx]; p.mem >= 0 && p.ps {
			g.rss += p.mem
			g.rss_known += 1
		} else if p.mem >= 0 {
			g.mem += p.mem
			g.mem_known += 1
		}
	}
	slice.sort_by(s.groups[:], proc(a, b: Group) -> bool {
		return a.rank < b.rank || (a.rank == b.rank && a.pid < b.pid)
	})

	live := make(map[Name]struct{}, len(s.groups), context.temp_allocator)
	for g in s.groups {
		live[g.name] = {}
	}
	dead := make([dynamic]Name, context.temp_allocator)
	for k in s.expanded {
		if k not_in live {
			append(&dead, k)
		}
	}
	for k in dead {
		delete_key(&s.expanded, k)
	}

	build_entries(s)
	relocate(t, s)
}

search_move :: proc(t: ^Tree, s: ^Search, delta: int) {
	search_select(t, s, s.row + delta)
}

search_select :: proc(t: ^Tree, s: ^Search, r: int) {
	if len(s.entries) == 0 {
		return
	}
	s.row = clamp(r, 0, len(s.entries) - 1)
	e := s.entries[s.row]
	g := &s.groups[e.group]
	if e.member < 0 {
		s.cur = Cursor{name = g.name}
	} else {
		s.cur = Cursor{g.name, t.procs[s.matches[e.member].idx].key, true}
	}
	s.has_cur = true
}

// The highlighted row. member < 0 means a group header.
search_entry :: proc(s: ^Search) -> (Entry, bool) {
	if !s.has_cur || s.row >= len(s.entries) {
		return {}, false
	}
	return s.entries[s.row], true
}

// The highlighted process, as an index into Tree.procs. False on a group header.
search_current :: proc(t: ^Tree, s: ^Search) -> (int, bool) {
	e, ok := search_entry(s)
	if !ok || e.member < 0 {
		return -1, false
	}
	return s.matches[e.member].idx, true
}

// Right: expand a group; on an expanded group, go to its first process.
search_right :: proc(t: ^Tree, s: ^Search) {
	e, ok := search_entry(s)
	if !ok || e.member >= 0 {
		return
	}
	g := &s.groups[e.group]
	if g.name in s.expanded {
		search_select(t, s, s.row + 1)
		return
	}
	s.expanded[g.name] = {}
	build_entries(s)
	relocate(t, s)
}

// Left: collapse a group; on a process inside a group, go to the group row.
search_left :: proc(t: ^Tree, s: ^Search) {
	e, ok := search_entry(s)
	if !ok {
		return
	}
	g := &s.groups[e.group]
	switch {
	case e.member < 0 && g.name in s.expanded:
		delete_key(&s.expanded, g.name)
		build_entries(s)
		relocate(t, s)
	case e.member >= 0 && g.count > 1:
		s.cur = Cursor{name = g.name}
		relocate(t, s)
	}
}

// Enter: on a process, select it in the tree, expand its ancestors, and return true. On
// a group, expand or collapse it and return false. With no rows, false.
search_enter :: proc(t: ^Tree, s: ^Search) -> bool {
	e, ok := search_entry(s)
	if !ok {
		return false
	}
	if e.member >= 0 {
		return select_key(t, t.procs[s.matches[e.member].idx].key)
	}
	g := &s.groups[e.group]
	if g.name in s.expanded {
		delete_key(&s.expanded, g.name)
	} else {
		s.expanded[g.name] = {}
	}
	build_entries(s)
	relocate(t, s)
	return false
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
	s.top = clamp(s.top, 0, max(0, len(s.entries) - visible))
}

@(private)
build_entries :: proc(s: ^Search) {
	clear(&s.entries)
	for g, gi in s.groups {
		if g.count == 1 {
			append(&s.entries, Entry{gi, g.first})
			continue
		}
		append(&s.entries, Entry{gi, -1})
		if g.name in s.expanded {
			for m in g.first ..< g.first + g.count {
				append(&s.entries, Entry{gi, m})
			}
		}
	}
}

// Puts s.row on the cursor's row, falling back as search_refresh describes.
@(private)
relocate :: proc(t: ^Tree, s: ^Search) {
	if len(s.entries) == 0 {
		s.has_cur, s.row, s.top = false, 0, 0
		return
	}
	if s.has_cur {
		if s.cur.member {
			for e, r in s.entries {
				if e.member >= 0 && t.procs[s.matches[e.member].idx].key == s.cur.key {
					s.row = r
					return
				}
			}
		}
		for e, r in s.entries {
			if s.groups[e.group].name == s.cur.name {
				search_select(t, s, r) // the group row, or its only process
				return
			}
		}
	}
	search_select(t, s, s.row)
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
