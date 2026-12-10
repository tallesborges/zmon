// Disk model: checks and formats volume numbers from statfs, reads a volume name from a
// getattrlist buffer, orders the per-folder totals of a scan, chooses which folders a
// cache keeps, and encodes and decodes that cache. No OS calls, so it is tested with
// synthetic input. Sizes are in binary units: K = KiB, G = GiB.
package disk

import "core:fmt"
import "core:slice"
import "core:strings"

// What one statfs call says about a volume, in bytes. On APFS both are the container's,
// shared by its volumes: f_blocks - f_bfree there is what all of them use, not this
// volume, so it is not kept. This volume's own use comes from getattrlist (space_used).
Numbers :: struct {
	avail: u64, // f_bavail: free blocks a non-root user may use
	total: u64, // f_blocks
}

// The numbers from statfs's fields, or ok = false when they do not make sense (no block
// size, no blocks, more free than total, or a product that overflows).
numbers :: proc(bsize: u32, blocks, bfree, bavail: u64) -> (n: Numbers, ok: bool) {
	if bsize == 0 || blocks == 0 || bfree > blocks || bavail > blocks {
		return
	}
	b := u64(bsize)
	if blocks > max(u64) / b {
		return
	}
	return {bavail * b, blocks * b}, true
}

// getattrlist with ATTR_VOL_SPACEUSED returns: a u32 length, then an off_t, the bytes
// this volume uses (what df shows as Used). ok = false when the buffer is short or the
// value is negative or larger than total.
space_used :: proc(buf: []u8, total: u64) -> (used: u64, ok: bool) {
	if len(buf) < 12 || int((^u32)(raw_data(buf))^) < 12 {
		return
	}
	v := (^i64)(raw_data(buf[4:]))^
	if v < 0 || u64(v) > total {
		return
	}
	return u64(v), true
}

// The share of the volume that is not available, 0..1.
not_free :: proc(n: Numbers) -> f64 {
	if n.total == 0 {
		return 0
	}
	return 1 - f64(n.avail) / f64(n.total)
}

Free_Level :: enum {
	Ok,
	Low,
	Critical,
}

// Low below 10% of the volume or 35G free, Critical below 5% or 15G, whichever is more
// free. The floors are about what a major and a minor macOS update need to stage.
free_level :: proc(n: Numbers) -> Free_Level {
	pct := n.total > 0 ? 100 * f64(n.avail) / f64(n.total) : 0
	switch {
	case pct < 5 || n.avail < 15 * GIB:
		return .Critical
	case pct < 10 || n.avail < 35 * GIB:
		return .Low
	}
	return .Ok
}

KIB :: 1024
MIB :: 1024 * KIB
GIB :: 1024 * MIB
TIB :: 1024 * GIB

// For the band's large digits: "283G", "9.5G", "512M", "1.2T". Only digits, ".", and the
// unit, so the dot font can draw it.
fmt_short :: proc(b: u64) -> string {
	v := f64(b)
	switch {
	case b >= 1000 * GIB:
		return fmt.tprintf("%.1fT", v / TIB)
	case b >= 10 * GIB:
		return fmt.tprintf("%.0fG", v / GIB)
	case b >= GIB:
		return fmt.tprintf("%.1fG", v / GIB)
	}
	return fmt.tprintf("%.0fM", v / MIB)
}

// For rows: "512 B", "3.0K", "74.0M", "926.4G", "1.2T".
fmt_size :: proc(b: u64) -> string {
	v := f64(b)
	switch {
	case b >= TIB:
		return fmt.tprintf("%.1fT", v / TIB)
	case b >= GIB:
		return fmt.tprintf("%.1fG", v / GIB)
	case b >= MIB:
		return fmt.tprintf("%.1fM", v / MIB)
	case b >= KIB:
		return fmt.tprintf("%.1fK", v / KIB)
	}
	return fmt.tprintf("%d B", b)
}

// "/dev/disk3s1" -> "disk3s1"; anything else stays.
device :: proc(from: string) -> string {
	return strings.trim_prefix(from, "/dev/")
}

// getattrlist with ATTR_VOL_NAME returns: a u32 length, an attrreference_t (i32 offset
// from the reference itself, u32 length with the NUL), then the name.
vol_name :: proc(buf: []u8) -> (name: string, ok: bool) {
	if len(buf) < 12 {
		return
	}
	total := int((^u32)(raw_data(buf))^)
	off := int((^i32)(raw_data(buf[4:]))^)
	n := int((^u32)(raw_data(buf[8:]))^)
	start := 4 + off
	if total > len(buf) || off < 8 || n < 1 || start + n > min(total, len(buf)) {
		return
	}
	s := string(buf[start:start + n])
	if i := strings.index_byte(s, 0); i >= 0 {
		s = s[:i]
	}
	return s, s != ""
}

Child_Kind :: enum u8 {
	Folder,
	Files, // regular files directly in the shown folder
	Past_Limit, // folders past the scan's node limit, together
}

// One row of a folder's listing. node: the folder's node, -1 for the other kinds.
// One row of a folder's listing. node: the folder's node, -1 for the other kinds. alloc:
// allocated bytes (the ranking); bytes: logical sizes; files: file entries.
Child :: struct {
	name:                        string,
	files, bytes, alloc, errors: i64,
	kind:                        Child_Kind,
	node:                        int,
	mounts:                      i64, // mount points under it, not crossed
}

// A row's key, stable while sizes change and rows reorder: the node for a folder, else
// FILES_KEY or PAST_LIMIT_KEY.
FILES_KEY :: -2
PAST_LIMIT_KEY :: -3

key_of :: proc(c: Child) -> int {
	switch c.kind {
	case .Folder:
		return c.node
	case .Files:
		return FILES_KEY
	case .Past_Limit:
	}
	return PAST_LIMIT_KEY
}

// The row index of key in rows, or 0 when it is gone (or -1: none chosen yet).
index_of :: proc(rows: []Child, key: int) -> int {
	for c, i in rows {
		if key_of(c) == key {
			return i
		}
	}
	return 0
}

// Largest allocated first; then logical size, kind (folders first), and name, so the
// order is stable.
sort_children :: proc(c: []Child) {
	slice.sort_by(c, proc(a, b: Child) -> bool {
		if a.alloc != b.alloc {
			return a.alloc > b.alloc
		}
		if a.bytes != b.bytes {
			return a.bytes > b.bytes
		}
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		return a.name < b.name
	})
}

// --- folder totals and the cache ------------------------------------------------

// A folder's counters. Own_*: entries directly in it; Tot_*: it and everything under it.
// Alloc is st_blocks x 512 (blocks the file has, which clones may share with other
// files: not unique, not what deleting it would free); Bytes is st_size (logical).
Stat :: enum u8 {
	Own_Files,
	Own_Bytes,
	Own_Alloc,
	Own_Other, // symlinks, sockets, devices, fifos: not followed, not counted
	Own_Errors, // the folder or entries in it that could not be read
	Own_Sparse, // files with fewer blocks than their size (sparse or compressed)
	Own_Dataless, // files whose data is not on this Mac (st_flags SF_DATALESS)
	Own_Links, // file entries with more than one hard link
	Tot_Files,
	Tot_Bytes,
	Tot_Alloc,
	Tot_Errors,
	Tot_Mounts, // folders on another device: not crossed
	Untracked, // folders under it past the scan's node limit
	Dropped, // child folders a cache left out (the smallest), counted in its tot
}

Stats :: [Stat]i64

// What a scan measures, in words that change when the measurement does: a cache written
// under other semantics is not read.
SEMANTICS :: "alloc=st_blocks*512 logical=st_size hardlinks=once,first-path xdev=no-cross symlinks=not-followed"
CACHE_MAGIC :: "ZMONSC"
// 2: each folder's device and inode, to check a folder before revealing it. 3: each
// folder's count date, mixed flag, and hard links that may count twice (a folder counted
// again on its own). A version 2 file is still read: one date for all its folders.
CACHE_VERSION :: 3
CACHE_NODES_MAX :: 20_000
CACHE_BYTES_MAX :: 16 << 20

Cache_Node :: struct {
	name:      string,
	parent:    int, // -1 for the root
	st:        Stats,
	dev, ino:  u64, // the folder's identity when it was counted; 0: not known
	counted:   i64, // unix milliseconds: when the count that measured this folder's own entries ended
	links_out: i64, // hard-linked files that may be in this total twice (see merge)
	mixed:     bool, // its totals add counts made at different times
	partial:   bool, // from a cancelled count; never saved
}

// A completed scan's folder totals, dated: the largest folders only (CACHE_NODES_MAX),
// never a list of files.
Cache :: struct {
	root:          string,
	root_dev:      u64,
	root_ino:      u64,
	finished_unix: i64, // seconds
	elapsed_ms:    i64,
	errors:        i64, // the whole scan's unreadable entries
	links_over:    i64, // hard-linked files past the scan's limit, not in alloc
	nodes:         []Cache_Node, // nodes[0] is the root; a parent comes before its child
}

// Which folders a cache keeps: the root, then the pri folders (each with its parents
// marked too, such as the path to the folder shown), then the largest by allocated
// bytes, at most max. A folder's allocation is at least each child's, and a parent was
// made before its children (smaller index), so taking them largest first (ties by
// index) keeps every kept folder's parent. parent[0] = -1.
keep_nodes :: proc(parent: []int, alloc: []i64, max_n: int, allocator := context.allocator, pri: []bool = nil) -> []int {
	n := len(parent)
	order := make([]int, n, context.temp_allocator)
	for i in 0 ..< n {
		order[i] = i
	}
	Sorter :: struct {
		alloc: []i64,
		pri:   []bool,
	}
	context.user_ptr = &Sorter{alloc, pri}
	slice.sort_by(order[:], proc(a, b: int) -> bool {
		so := (^Sorter)(context.user_ptr)
		al := so.alloc
		if a == 0 || b == 0 {
			return a == 0 && b != 0
		}
		if so.pri != nil && so.pri[a] != so.pri[b] {
			return so.pri[a]
		}
		if al[a] != al[b] {
			return al[a] > al[b]
		}
		return a < b
	})
	keep := make([dynamic]int, 0, min(n, max_n), allocator)
	kept := make([]bool, n, context.temp_allocator)
	for i in order {
		if len(keep) >= max_n {
			break
		}
		if i != 0 && (parent[i] < 0 || !kept[parent[i]]) {
			continue // its parent did not make it: keep the tree connected
		}
		kept[i] = true
		append(&keep, i)
	}
	slice.sort(keep[:]) // parents before children, as in the scan
	return keep[:]
}

// The folders keep_nodes keeps, numbered again (names borrowed). A kept folder whose
// child folders were left out counts them in Dropped, so its listing shows them as one
// row.
trim :: proc(nodes: []Cache_Node, max_n: int, pri: []bool = nil, allocator := context.allocator) -> []Cache_Node {
	n := len(nodes)
	parent := make([]int, n, context.temp_allocator)
	alloc := make([]i64, n, context.temp_allocator)
	for x, i in nodes {
		parent[i], alloc[i] = x.parent, x.st[.Tot_Alloc]
	}
	keep := keep_nodes(parent, alloc, max_n, context.temp_allocator, pri)
	at := make([]int, n, context.temp_allocator)
	slice.fill(at, -1)
	out := make([]Cache_Node, len(keep), allocator)
	for k, j in keep {
		at[k] = j
		out[j] = nodes[k]
		out[j].parent = k == 0 ? -1 : at[nodes[k].parent]
	}
	for i in 1 ..< n {
		if p := parent[i]; at[i] < 0 && p >= 0 && at[p] >= 0 {
			out[at[p]].st[.Dropped] += 1
		}
	}
	return out
}

// base with the folder scope's subtree replaced by sub, a complete count of that folder
// alone (sub[0] is the folder) that ended at `counted`. Folders outside scope keep their
// numbers and dates. Each ancestor of scope gets the difference in the totals and is
// marked mixed: its totals now add counts made at different times. links_out is how
// many of sub's hard-linked files also have links outside scope: those blocks are in
// scope now and may also be in a folder outside it (the first path of the earlier
// count), so the ancestors' totals may hold them twice. Names are borrowed; parents
// stay before their children.
merge :: proc(base: []Cache_Node, scope: int, sub: []Cache_Node, counted, links_out: i64, allocator := context.allocator) -> []Cache_Node {
	drop := make([]bool, len(base), context.temp_allocator)
	at := make([]int, len(base), context.temp_allocator)
	for i in scope + 1 ..< len(base) {
		p := base[i].parent
		drop[i] = p >= 0 && (p == scope || drop[p])
	}
	out := make([dynamic]Cache_Node, 0, len(base) + len(sub), allocator)
	fresh :: proc(n: ^Cache_Node, counted: i64) {
		n.counted, n.links_out, n.mixed, n.partial = counted, 0, false, false
	}
	for b, i in base {
		if drop[i] {
			at[i] = -1
			continue
		}
		at[i] = len(out)
		n := b
		if i > 0 {
			n.parent = at[b.parent]
		}
		if i == scope {
			n.st, n.dev, n.ino = sub[0].st, sub[0].dev, sub[0].ino
			fresh(&n, counted)
		}
		append(&out, n)
	}
	off := len(out) - 1 // sub[k], k >= 1, goes to out[off + k]
	for k in 1 ..< len(sub) {
		n := sub[k]
		n.parent = n.parent == 0 ? at[scope] : off + n.parent
		fresh(&n, counted)
		append(&out, n)
	}
	old := base[scope]
	for p := out[at[scope]].parent; p >= 0; p = out[p].parent {
		a := &out[p]
		for k in ([]Stat{.Tot_Files, .Tot_Bytes, .Tot_Alloc, .Tot_Errors, .Tot_Mounts}) {
			a.st[k] = max(0, a.st[k] - old.st[k] + sub[0].st[k])
		}
		a.links_out = max(0, a.links_out - old.links_out + links_out)
		a.mixed = true
	}
	return out[:]
}

// The folder at names (one per level under the root) in nodes, or -1.
resolve :: proc(nodes: []Cache_Node, names: []string) -> int {
	at := 0
	next: for name in names {
		for i in at + 1 ..< len(nodes) {
			if nodes[i].parent == at && nodes[i].name == name {
				at = i
				continue next
			}
		}
		return -1
	}
	return len(nodes) > 0 ? at : -1
}

@(private = "file")
put_u32 :: proc(b: ^[dynamic]u8, v: u32) {
	x := transmute([4]u8)u32le(v)
	append(b, ..x[:])
}

@(private = "file")
put_i64 :: proc(b: ^[dynamic]u8, v: i64) {
	x := transmute([8]u8)i64le(v)
	append(b, ..x[:])
}

@(private = "file")
put_str :: proc(b: ^[dynamic]u8, s: string) {
	put_u32(b, u32(len(s)))
	append(b, s)
}

// The cache as bytes: magic, version, the semantics, the root and its identity, the
// dates and whole-scan counts, then each node (name, parent, counters). Little-endian.
encode :: proc(c: ^Cache, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, allocator)
	append(&b, CACHE_MAGIC)
	put_u32(&b, CACHE_VERSION)
	put_str(&b, SEMANTICS)
	put_str(&b, c.root)
	put_i64(&b, i64(c.root_dev))
	put_i64(&b, i64(c.root_ino))
	put_i64(&b, c.finished_unix)
	put_i64(&b, c.elapsed_ms)
	put_i64(&b, c.errors)
	put_i64(&b, c.links_over)
	put_u32(&b, u32(len(c.nodes)))
	for &n in c.nodes {
		put_str(&b, n.name)
		put_i64(&b, i64(n.parent))
		put_i64(&b, i64(n.dev))
		put_i64(&b, i64(n.ino))
		for v in n.st {
			put_i64(&b, v)
		}
		put_i64(&b, n.counted)
		put_i64(&b, n.mixed ? 1 : 0)
		put_i64(&b, n.links_out)
	}
	return b[:]
}

Decode_Error :: enum u8 {
	None,
	Not_A_Cache, // magic, size, or a field out of range
	Other_Version, // another version or other semantics: written by another zmon
}

@(private = "file")
Reader :: struct {
	b:   []u8,
	at:  int,
	bad: bool,
}

@(private = "file")
get_u32 :: proc(r: ^Reader) -> u32 {
	if r.bad || r.at + 4 > len(r.b) {
		r.bad = true
		return 0
	}
	v := (^u32le)(&r.b[r.at])^
	r.at += 4
	return u32(v)
}

@(private = "file")
get_i64 :: proc(r: ^Reader) -> i64 {
	if r.bad || r.at + 8 > len(r.b) {
		r.bad = true
		return 0
	}
	v := (^i64le)(&r.b[r.at])^
	r.at += 8
	return i64(v)
}

@(private = "file")
get_str :: proc(r: ^Reader, max_len: int) -> string {
	n := int(get_u32(r))
	if r.bad || n > max_len || r.at + n > len(r.b) {
		r.bad = true
		return ""
	}
	s := string(r.b[r.at:r.at + n])
	r.at += n
	return s
}

// A name readdir can return: one path part, so a folder's path is made only from them.
@(private = "file")
entry_name :: proc(s: string) -> bool {
	return s != "" && s != "." && s != ".." && strings.index_byte(s, '/') < 0 && strings.index_byte(s, 0) < 0
}

// The cache in b, or an error. Strings point into b. Every count, index, and length is
// checked against b and the limits: a cut, corrupt, or hostile file is not a cache.
decode :: proc(b: []u8, allocator := context.allocator) -> (c: Cache, err: Decode_Error) {
	if len(b) > CACHE_BYTES_MAX || len(b) < len(CACHE_MAGIC) || string(b[:len(CACHE_MAGIC)]) != CACHE_MAGIC {
		return {}, .Not_A_Cache
	}
	r := Reader{b, len(CACHE_MAGIC), false}
	version := get_u32(&r)
	if (version != CACHE_VERSION && version != 2) || get_str(&r, 1024) != SEMANTICS {
		return {}, r.bad ? .Not_A_Cache : .Other_Version
	}
	c.root = get_str(&r, 4096)
	c.root_dev = u64(get_i64(&r))
	c.root_ino = u64(get_i64(&r))
	c.finished_unix = get_i64(&r)
	c.elapsed_ms = get_i64(&r)
	c.errors = get_i64(&r)
	c.links_over = get_i64(&r)
	n := int(get_u32(&r))
	if r.bad || n < 1 || n > CACHE_NODES_MAX {
		return {}, .Not_A_Cache
	}
	nodes := make([]Cache_Node, n, allocator)
	for i in 0 ..< n {
		nd := &nodes[i]
		nd.name = get_str(&r, 1024)
		nd.parent = int(get_i64(&r))
		nd.dev = u64(get_i64(&r))
		nd.ino = u64(get_i64(&r))
		for &v in nd.st {
			v = get_i64(&r)
			if v < 0 {
				r.bad = true
			}
		}
		nd.counted = c.finished_unix * 1000
		if version >= 3 {
			nd.counted = get_i64(&r)
			flags := get_i64(&r)
			nd.mixed = flags == 1
			nd.links_out = get_i64(&r)
			if flags & ~i64(1) != 0 || nd.links_out < 0 {
				r.bad = true
			}
		}
		if r.bad || (i == 0) != (nd.parent == -1) || nd.parent >= i || nd.parent < -1 || (i > 0 && !entry_name(nd.name)) {
			delete(nodes, allocator)
			return {}, .Not_A_Cache
		}
	}
	if r.at != len(b) {
		delete(nodes, allocator)
		return {}, .Not_A_Cache
	}
	c.nodes = nodes
	return c, .None
}

// A cache file's name for a root: zmon-<fnv-1a 64 of the path>.zsc. The root is also
// stored inside, so a hash collision reads as another root's cache, not as this one.
cache_name :: proc(root: string) -> string {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(root) {
		h = (h ~ u64(root[i])) * 0x100000001b3
	}
	return fmt.tprintf("zmon-%016x.zsc", h)
}
