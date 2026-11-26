// Process tree model: snapshots in, visible rows out. No OS calls, so it is tested
// with synthetic snapshots. All state is rebuilt from the current snapshot on each
// update, so memory is bounded by the number of live processes.
package ptree

import "core:slice"

NAME_MAX :: 32
UNKNOWN :: -1

// A process identity. A reused PID has a new start time, so it is a new Key.
Key :: struct {
	pid:      i32,
	start_us: i64, // start time, microseconds since the Unix epoch
}

Proc :: struct {
	key:      Key,
	ppid:     i32,
	cpu_ns:   i64, // cumulative user + system CPU time; UNKNOWN without access
	mem:      i64, // physical footprint in bytes; UNKNOWN without access
	name_len: u8,
	name:     [NAME_MAX]u8,
}

Row :: struct {
	idx:   int, // into Tree.procs
	depth: int,
}

Tree :: struct {
	procs:     [dynamic]Proc, // current snapshot, sorted by PID
	cpu_pct:   [dynamic]f64, // per proc, percent of one core; < 0 = unknown
	parent:    [dynamic]int, // per proc, index of the parent or -1 for a root
	kid_start: [dynamic]int, // children of i are kids[kid_start[i]:kid_start[i+1]], PID order
	kids:      [dynamic]int,
	by_pid:    map[i32]int,
	prev_cpu:  map[Key]i64, // cpu_ns at the previous update, live keys only
	prev_ns:   i64, // monotonic time of the previous update; 0 = none
	now_us:    i64, // wall time of the last update, for uptime
	expanded:  map[Key]struct{}, // live keys only
	rows:      [dynamic]Row,
	sel:       Key,
	has_sel:   bool,
	chain:     [dynamic]Key, // sel and its ancestors, nearest first, from the last update
	sel_row:   int,
	top:       int, // first visible row
}

name :: proc(p: ^Proc) -> string {
	return string(p.name[:p.name_len])
}

// Copies at most NAME_MAX bytes, cut on a UTF-8 boundary. Control bytes become '?'.
set_name :: proc(p: ^Proc, s: string) {
	n := min(len(s), NAME_MAX)
	for n > 0 && n < len(s) && s[n] & 0xC0 == 0x80 {
		n -= 1
	}
	for i in 0 ..< n {
		b := s[i]
		p.name[i] = b < 0x20 || b == 0x7f ? '?' : b
	}
	p.name_len = u8(n)
}

destroy :: proc(t: ^Tree) {
	delete(t.procs)
	delete(t.cpu_pct)
	delete(t.parent)
	delete(t.kid_start)
	delete(t.kids)
	delete(t.by_pid)
	delete(t.prev_cpu)
	delete(t.expanded)
	delete(t.rows)
	delete(t.chain)
}

find :: proc(t: ^Tree, k: Key) -> (int, bool) {
	i, ok := t.by_pid[k.pid]
	if !ok || t.procs[i].key != k {
		return -1, false
	}
	return i, true
}

kid_count :: proc(t: ^Tree, i: int) -> int {
	return t.kid_start[i + 1] - t.kid_start[i]
}

is_expanded :: proc(t: ^Tree, i: int) -> bool {
	return t.procs[i].key in t.expanded
}

selected :: proc(t: ^Tree) -> (int, bool) {
	if !t.has_sel || t.sel_row >= len(t.rows) {
		return -1, false
	}
	return t.rows[t.sel_row].idx, true
}

// Replaces the snapshot. now_ns is a monotonic clock for CPU %, now_us the wall clock.
// The selection follows its process; if that process is gone (exited, or its PID was
// reused), it moves to the nearest ancestor that is still alive, else stays on the same
// row number. The selected row keeps its screen offset.
update :: proc(t: ^Tree, snap: []Proc, now_ns, now_us: i64) {
	offset := t.sel_row - t.top
	old_row := t.sel_row

	clear(&t.procs)
	append(&t.procs, ..snap)
	slice.sort_by(t.procs[:], proc(a, b: Proc) -> bool {return a.key.pid < b.key.pid})
	n := 0
	for i in 0 ..< len(t.procs) {
		if n == 0 || t.procs[i].key.pid != t.procs[n - 1].key.pid {
			t.procs[n] = t.procs[i]
			n += 1
		}
	}
	resize(&t.procs, n)
	clear(&t.by_pid)
	for p, i in t.procs {
		t.by_pid[p.key.pid] = i
	}

	resize(&t.cpu_pct, n)
	dt := now_ns - t.prev_ns
	for p, i in t.procs {
		t.cpu_pct[i] = -1
		if prev, ok := t.prev_cpu[p.key]; ok && t.prev_ns > 0 && dt > 0 && p.cpu_ns >= prev {
			t.cpu_pct[i] = f64(p.cpu_ns - prev) * 100 / f64(dt)
		}
	}
	clear(&t.prev_cpu)
	for p in t.procs {
		if p.cpu_ns >= 0 {
			t.prev_cpu[p.key] = p.cpu_ns
		}
	}
	t.prev_ns = now_ns
	t.now_us = now_us

	// A parent must sort before its child by (start, pid). That always holds for real
	// parents, and it makes cycles impossible; a process that fails it becomes a root.
	resize(&t.parent, n)
	resize(&t.kid_start, n + 1)
	slice.fill(t.kid_start[:], 0)
	for p, i in t.procs {
		t.parent[i] = -1
		if j, ok := t.by_pid[p.ppid]; ok && j != i {
			q := t.procs[j].key
			if q.start_us < p.key.start_us || (q.start_us == p.key.start_us && q.pid < p.key.pid) {
				t.parent[i] = j
				t.kid_start[j + 1] += 1
			}
		}
	}
	for i in 0 ..< n {
		t.kid_start[i + 1] += t.kid_start[i]
	}
	resize(&t.kids, t.kid_start[n])
	fill := make([]int, n, context.temp_allocator)
	for i in 0 ..< n {
		if j := t.parent[i]; j >= 0 {
			t.kids[t.kid_start[j] + fill[j]] = i
			fill[j] += 1
		}
	}

	dead := make([dynamic]Key, context.temp_allocator)
	for k in t.expanded {
		if _, ok := find(t, k); !ok {
			append(&dead, k)
		}
	}
	for k in dead {
		delete_key(&t.expanded, k)
	}

	if t.has_sel {
		t.has_sel = false
		for k in t.chain {
			if _, ok := find(t, k); ok {
				t.sel, t.has_sel = k, true
				break
			}
		}
	}
	if t.has_sel {
		expand_ancestors(t)
	}
	build_rows(t)
	if !t.has_sel && len(t.rows) > 0 {
		t.sel_row = clamp(old_row, 0, len(t.rows) - 1)
		t.sel, t.has_sel = t.procs[t.rows[t.sel_row].idx].key, true
	}
	locate(t)
	t.top = t.sel_row - offset
	set_chain(t)
}

// Selects the process with this PID and expands its ancestors. False if it is not listed.
select_pid :: proc(t: ^Tree, pid: i32) -> bool {
	i, ok := t.by_pid[pid]
	return ok && select_key(t, t.procs[i].key)
}

// Selects this exact process and expands its ancestors. False if it is gone.
select_key :: proc(t: ^Tree, k: Key) -> bool {
	if _, ok := find(t, k); !ok {
		return false
	}
	t.sel, t.has_sel = k, true
	expand_ancestors(t)
	build_rows(t)
	locate(t)
	set_chain(t)
	return true
}

move :: proc(t: ^Tree, delta: int) {
	select_row(t, t.sel_row + delta)
}

select_row :: proc(t: ^Tree, r: int) {
	if len(t.rows) == 0 {
		return
	}
	t.sel_row = clamp(r, 0, len(t.rows) - 1)
	t.sel, t.has_sel = t.procs[t.rows[t.sel_row].idx].key, true
	set_chain(t)
}

// Right: expand, or go to the first child when already expanded.
right :: proc(t: ^Tree) {
	i, ok := selected(t)
	if !ok || kid_count(t, i) == 0 {
		return
	}
	if !is_expanded(t, i) {
		t.expanded[t.procs[i].key] = {}
		build_rows(t)
	} else {
		select_row(t, t.sel_row + 1)
	}
}

// Left: collapse, or go to the parent when collapsed or a leaf.
left :: proc(t: ^Tree) {
	i, ok := selected(t)
	if !ok {
		return
	}
	if kid_count(t, i) > 0 && is_expanded(t, i) {
		delete_key(&t.expanded, t.procs[i].key)
		build_rows(t)
		return
	}
	if p := t.parent[i]; p >= 0 {
		t.sel = t.procs[p].key
		locate(t)
		set_chain(t)
	}
}

toggle :: proc(t: ^Tree) {
	i, ok := selected(t)
	if !ok || kid_count(t, i) == 0 {
		return
	}
	if is_expanded(t, i) {
		delete_key(&t.expanded, t.procs[i].key)
	} else {
		t.expanded[t.procs[i].key] = {}
	}
	build_rows(t)
}

// Clamps the scroll position so the selected row is visible in `visible` rows.
scroll :: proc(t: ^Tree, visible: int) {
	if visible <= 0 {
		return
	}
	if t.sel_row < t.top {
		t.top = t.sel_row
	}
	if t.sel_row >= t.top + visible {
		t.top = t.sel_row - visible + 1
	}
	t.top = clamp(t.top, 0, max(0, len(t.rows) - visible))
}

@(private)
expand_ancestors :: proc(t: ^Tree) {
	i, ok := find(t, t.sel)
	if !ok {
		return
	}
	for p := t.parent[i]; p >= 0; p = t.parent[p] {
		t.expanded[t.procs[p].key] = {}
	}
}

@(private)
build_rows :: proc(t: ^Tree) {
	clear(&t.rows)
	add :: proc(t: ^Tree, i, depth: int) {
		append(&t.rows, Row{i, depth})
		if is_expanded(t, i) {
			for k in t.kids[t.kid_start[i]:t.kid_start[i + 1]] {
				add(t, k, depth + 1)
			}
		}
	}
	for i in 0 ..< len(t.procs) {
		if t.parent[i] < 0 {
			add(t, i, 0)
		}
	}
	locate(t)
}

// Finds the selected process's row. If it is hidden, selects the row with the same number.
@(private)
locate :: proc(t: ^Tree) {
	if !t.has_sel {
		return
	}
	for r, ri in t.rows {
		if t.procs[r.idx].key == t.sel {
			t.sel_row = ri
			return
		}
	}
	if len(t.rows) == 0 {
		t.has_sel, t.sel_row = false, 0
		return
	}
	t.sel_row = clamp(t.sel_row, 0, len(t.rows) - 1)
	t.sel = t.procs[t.rows[t.sel_row].idx].key
}

@(private)
set_chain :: proc(t: ^Tree) {
	clear(&t.chain)
	i, ok := find(t, t.sel)
	for ok && i >= 0 {
		append(&t.chain, t.procs[i].key)
		i = t.parent[i]
	}
}
