// Process tree model: snapshots in, visible rows out. No OS calls, so it is tested
// with synthetic snapshots. All state is rebuilt from the current snapshot on each
// update, so memory is bounded by the number of live processes.
package ptree

import "core:slice"

NAME_MAX :: 64 // bytes; the executable name can pass the 31 of proc_pidinfo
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
	mem:      i64, // physical footprint in bytes (RSS when ps); UNKNOWN without access
	run_ns:   i64, // cumulative runnable time (on a core or waiting for one); UNKNOWN without access
	pcpu_ns:  i64, // the part of cpu_ns on performance cores; UNKNOWN without access
	rd, wr:   i64, // cumulative disk bytes read and written; UNKNOWN without access
	read_ns:  i64, // monotonic time of this process's reading; 0 = use the update's time
	denied:   bool, // the native read was refused (EPERM)
	ps:       bool, // mem and ps_cpu come from the ps fallback; mem is RSS, not footprint
	ps_cpu:   f64, // with ps: CPU % over the last ps interval; < 0 = unknown
	uid:      u32, // effective user ID (owner)
	name_len: u8,
	name:     [NAME_MAX]u8,
}

Row :: struct {
	idx:   int, // into Tree.procs
	depth: int,
}

// Memory of a set of processes (one process, or a process and all its live
// descendants). Footprint and RSS (ps fallback) are kept apart and never added together;
// n - mem_n - rss_n processes have no memory reading.
Total :: struct {
	n:     int,
	mem:   i64, // footprint sum over native readings
	mem_n: int,
	rss:   i64, // RSS sum over ps readings
	rss_n: int,
}

// Row order: highest first, unknown values last, ties by PID. In the tree it orders
// siblings only; in the flat list, every process. Values refresh every update, but the
// order is reranked only every RERANK_NS (and at once on set_sort), so rows do not jump
// each second. Between reranks, each process keeps the value it was ranked by: its value
// at the last rerank, or, for a process that started since, its value when first seen.
// Exited processes leave at once and new ones show at once.
RERANK_NS :: i64(5_000_000_000)

Sort :: enum {
	Mem,
	Cpu,
	Wait, // wait_ms: ready to run, no free core
	Disk, // rd_bps + wr_bps
}

Tree :: struct {
	procs:     [dynamic]Proc, // current snapshot, sorted by PID
	cpu_pct:   [dynamic]f64, // per proc, percent of one core; < 0 = unknown
	wait_ms:   [dynamic]f64, // per proc, ms per second it was ready but not on a core; < 0 = unknown
	rd_bps:    [dynamic]f64, // per proc, disk bytes read per second; < 0 = unknown
	wr_bps:    [dynamic]f64, // per proc, disk bytes written per second; < 0 = unknown
	p_share:   [dynamic]f64, // per proc, share of its CPU time on performance cores, 0..1; < 0 = unknown
	parent:    [dynamic]int, // per proc, index of the parent or -1 for a root
	kid_start: [dynamic]int, // children of i are kids[kid_start[i]:kid_start[i+1]], in sort order
	kids:      [dynamic]int,
	sub:       [dynamic]Total, // per proc: itself and all its live descendants
	order:     [dynamic]int, // every proc, in sort order
	roots:     [dynamic]int, // procs without a parent, in sort order
	sort:      Sort,
	flat:      bool, // a flat list of every process instead of the tree
	ranked:    map[Key]f64, // value each live process is ordered by until the next rerank
	ranked2:   map[Key]f64, // spare map, swapped with ranked
	ranked_ns: i64, // time of the last rerank; 0 = never
	hold_ns:   i64, // no automatic rerank before this time (row navigation)
	by_pid:    map[i32]int,
	prev_cpu:  map[Key][6]i64, // cpu_ns, run_ns, rd, wr, read_ns, pcpu_ns at the previous update; keys with a cpu_ns only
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
	delete(t.wait_ms)
	delete(t.rd_bps)
	delete(t.wr_bps)
	delete(t.p_share)
	delete(t.parent)
	delete(t.kid_start)
	delete(t.kids)
	delete(t.sub)
	delete(t.order)
	delete(t.roots)
	delete(t.ranked)
	delete(t.ranked2)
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

// Wait, read, and write rates from the deltas since the previous update. Wait is the
// runnable time that was not CPU time: ready to run, but no core was free (runnable time
// includes the time on a core). Needs the previous reading of the same process (same
// start time); a process with no reading (another user's, root) stays unknown. The
// P-core share is of the CPU time in the interval, so it needs some CPU time there.
@(private = "file")
update_io :: proc(t: ^Tree, dt: i64) {
	n := len(t.procs)
	resize(&t.wait_ms, n)
	resize(&t.rd_bps, n)
	resize(&t.wr_bps, n)
	resize(&t.p_share, n)
	for p, i in t.procs {
		t.wait_ms[i], t.rd_bps[i], t.wr_bps[i], t.p_share[i] = -1, -1, -1, -1
		prev, ok := t.prev_cpu[p.key]
		if !ok || t.prev_ns <= 0 || dt <= 0 || p.cpu_ns < 0 {
			continue
		}
		if p.pcpu_ns >= 0 && prev[5] >= 0 && p.cpu_ns > prev[0] && p.pcpu_ns >= prev[5] {
			t.p_share[i] = min(1, f64(p.pcpu_ns - prev[5]) / f64(p.cpu_ns - prev[0]))
		}
		if p.run_ns < 0 || p.rd < 0 || p.wr < 0 {
			continue
		}
		cur := [4]i64{p.cpu_ns, p.run_ns, p.rd, p.wr}
		if prev[1] < 0 || prev[2] < 0 || prev[3] < 0 || cur[0] < prev[0] || cur[1] < prev[1] || cur[2] < prev[2] || cur[3] < prev[3] {
			continue
		}
		// Each process's own reading times, when known: a sweep of ~900 processes takes
		// long enough under load that the update's interval would skew the rates.
		pdt := dt
		if p.read_ns > 0 && prev[4] > 0 {
			pdt = p.read_ns - prev[4]
			if pdt <= 0 {
				continue
			}
		}
		secs := f64(pdt) / 1e9
		t.wait_ms[i] = max(0, f64((cur[1] - prev[1]) - (cur[0] - prev[0]))) / 1e6 / secs
		t.rd_bps[i] = f64(cur[2] - prev[2]) / secs
		t.wr_bps[i] = f64(cur[3] - prev[3]) / secs
	}
}

// Replaces the snapshot. now_ns is a monotonic clock for CPU %, now_us the wall clock.
// The selection follows its process, also when the new values move it to another row.
// If that process is gone (exited, or its PID was reused), the tree moves it to the
// nearest ancestor that is still alive; otherwise, and in the flat list, it takes the
// same row number. The selected row keeps its screen offset.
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
		if prev, ok := t.prev_cpu[p.key]; ok && t.prev_ns > 0 && dt > 0 && p.cpu_ns >= prev[0] {
			t.cpu_pct[i] = f64(p.cpu_ns - prev[0]) * 100 / f64(dt)
		} else if p.cpu_ns < 0 && p.ps && p.ps_cpu >= 0 {
			t.cpu_pct[i] = p.ps_cpu
		}
	}
	update_io(t, dt)
	clear(&t.prev_cpu)
	for p in t.procs {
		if p.cpu_ns >= 0 {
			t.prev_cpu[p.key] = {p.cpu_ns, p.run_ns, p.rd, p.wr, p.read_ns, p.pcpu_ns}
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
	sum_subtrees(t)
	arrange(t, rerank_due(t, now_ns), now_ns)

	dead := make([dynamic]Key, context.temp_allocator)
	for k in t.expanded {
		if _, ok := find(t, k); !ok {
			append(&dead, k)
		}
	}
	for k in dead {
		delete_key(&t.expanded, k)
	}

	// The flat list has no tree position to fall back to: a gone selection takes the
	// row with the same number.
	if t.has_sel {
		t.has_sel = false
		for k in t.chain[:t.flat ? min(1, len(t.chain)) : len(t.chain)] {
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

// Sets the sort and reranks now with the current values, also for the same sort. The
// next automatic rerank comes RERANK_NS later; a navigation hold is dropped. The
// selection stays on its process.
set_sort :: proc(t: ^Tree, s: Sort, now_ns: i64) {
	t.sort = s
	t.hold_ns = 0
	arrange(t, true, now_ns)
	build_rows(t)
}

// Row navigation (moving the selection, folding): the order must not move under the
// user, so the next automatic rerank waits until RERANK_NS after the last navigation.
navigated :: proc(t: ^Tree, now_ns: i64) {
	t.hold_ns = now_ns + RERANK_NS
}

rerank_due :: proc(t: ^Tree, now_ns: i64) -> bool {
	return t.ranked_ns == 0 || now_ns >= max(t.ranked_ns + RERANK_NS, t.hold_ns)
}

// Switches between the flat list and the tree. The selection stays on its process; in
// the tree its ancestors expand, so it is visible. With the MEM sort the two views rank
// by different values (process vs tree memory), so the switch reranks at once.
set_flat :: proc(t: ^Tree, flat: bool, now_ns: i64) {
	t.flat = flat
	if t.sort == .Mem {
		arrange(t, true, now_ns)
	}
	if t.has_sel {
		expand_ancestors(t)
	}
	build_rows(t)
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

// Right: expand, or go to the first child when already expanded. Tree only.
right :: proc(t: ^Tree) {
	i, ok := selected(t)
	if !ok || t.flat || kid_count(t, i) == 0 {
		return
	}
	if !is_expanded(t, i) {
		t.expanded[t.procs[i].key] = {}
		build_rows(t)
	} else {
		select_row(t, t.sel_row + 1)
	}
}

// Left: collapse, or go to the parent when collapsed or a leaf. Tree only.
left :: proc(t: ^Tree) {
	i, ok := selected(t)
	if !ok || t.flat {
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
	if !ok || t.flat || kid_count(t, i) == 0 {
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

// Sort value of a proc; negative when unknown.
// The value shown in the sort column: in the list, the process's memory; in the tree,
// its tree memory (see tree_value).
sort_value :: proc(t: ^Tree, i: int) -> f64 {
	switch t.sort {
	case .Cpu:
		return t.cpu_pct[i]
	case .Mem:
		return t.flat ? f64(t.procs[i].mem) : tree_value(t.sub[i])
	case .Wait:
		return t.wait_ms[i]
	case .Disk:
		rd, wr := t.rd_bps[i], t.wr_bps[i]
		return rd < 0 || wr < 0 ? -1 : rd + wr
	}
	return -1
}

self_total :: proc(p: ^Proc) -> Total {
	tot := Total {
		n = 1,
	}
	switch {
	case p.mem >= 0 && p.ps:
		tot.rss, tot.rss_n = p.mem, 1
	case p.mem >= 0:
		tot.mem, tot.mem_n = p.mem, 1
	}
	return tot
}

// The live descendants of proc i, without i itself.
descendants :: proc(t: ^Tree, i: int) -> Total {
	all, me := t.sub[i], self_total(&t.procs[i])
	return Total{all.n - me.n, all.mem - me.mem, all.mem_n - me.mem_n, all.rss - me.rss, all.rss_n - me.rss_n}
}

// The number a tree total shows: the footprint sum when any member has one, else the
// RSS sum, else unknown (-1).
tree_value :: proc(tot: Total) -> f64 {
	switch {
	case tot.mem_n > 0:
		return f64(tot.mem)
	case tot.rss_n > 0:
		return f64(tot.rss)
	}
	return -1
}

// Fills sub. A parent always sorts before its child by (start, pid) (see update), so
// adding each process into its parent in descending (start, pid) order adds a subtree
// only once it is complete: one sort and one pass, each process counted once.
@(private)
sum_subtrees :: proc(t: ^Tree) {
	n := len(t.procs)
	resize(&t.sub, n)
	Item :: struct {
		start: i64,
		pid:   i32,
		idx:   int,
	}
	items := make([]Item, n, context.temp_allocator)
	for i in 0 ..< n {
		t.sub[i] = self_total(&t.procs[i])
		items[i] = Item{t.procs[i].key.start_us, t.procs[i].key.pid, i}
	}
	slice.sort_by(items, proc(a, b: Item) -> bool {
		return a.start > b.start || (a.start == b.start && a.pid > b.pid)
	})
	for it in items {
		if j := t.parent[it.idx]; j >= 0 {
			s, c := &t.sub[j], t.sub[it.idx]
			s.n += c.n
			s.mem += c.mem
			s.mem_n += c.mem_n
			s.rss += c.rss
			s.rss_n += c.rss_n
		}
	}
}

// Fills order, roots, and each kids range in sort order. Parents and kid_start must be
// set. Walking the global order once keeps every sibling range sorted too. With rerank,
// every process is ordered by its current value; otherwise by its ranked value (see
// RERANK_NS). The ranked map is rebuilt from the live processes, so it never holds an
// exited one.
@(private)
arrange :: proc(t: ^Tree, rerank: bool, now_ns: i64) {
	n := len(t.procs)
	Item :: struct {
		v:   f64,
		pid: i32,
		idx: int,
	}
	clear(&t.ranked2)
	items := make([]Item, n, context.temp_allocator)
	for i in 0 ..< n {
		k := t.procs[i].key
		v, ok := t.ranked[k]
		if rerank || !ok {
			v = sort_value(t, i)
		}
		t.ranked2[k] = v
		items[i] = Item{v, k.pid, i}
	}
	t.ranked, t.ranked2 = t.ranked2, t.ranked
	if rerank {
		t.ranked_ns = now_ns
	}
	slice.sort_by(items, proc(a, b: Item) -> bool {
		if (a.v >= 0) != (b.v >= 0) {
			return a.v >= 0
		}
		if a.v != b.v {
			return a.v > b.v
		}
		return a.pid < b.pid
	})
	resize(&t.order, n)
	clear(&t.roots)
	resize(&t.kids, t.kid_start[n])
	fill := make([]int, n, context.temp_allocator)
	for it, r in items {
		i := it.idx
		t.order[r] = i
		if j := t.parent[i]; j >= 0 {
			t.kids[t.kid_start[j] + fill[j]] = i
			fill[j] += 1
		} else {
			append(&t.roots, i)
		}
	}
}

@(private)
build_rows :: proc(t: ^Tree) {
	clear(&t.rows)
	if t.flat {
		for i in t.order {
			append(&t.rows, Row{i, 0})
		}
		locate(t)
		return
	}
	add :: proc(t: ^Tree, i, depth: int) {
		append(&t.rows, Row{i, depth})
		if is_expanded(t, i) {
			for k in t.kids[t.kid_start[i]:t.kid_start[i + 1]] {
				add(t, k, depth + 1)
			}
		}
	}
	for i in t.roots {
		add(t, i, 0)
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
