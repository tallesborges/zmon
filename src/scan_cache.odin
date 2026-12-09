package zmon

import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "../disk"

// The scan cache: a completed scan's folder totals (the largest disk.CACHE_NODES_MAX
// folders, dated; no file names), one file per root in a private folder:
// $ZMON_CACHE_DIR, else ~/Library/Caches/zmon (0700; files 0600). It is written only
// when a scan completes, to a temporary file renamed over the old one, so a cancelled or
// failed scan, or a crash while writing, leaves the last complete result. At most
// CACHE_FILES_MAX files: the oldest goes first. A file that is cut, corrupt, from
// another version of the measurement, or for a root that was replaced (another device
// or inode at the same path) is not shown.

CACHE_FILES_MAX :: 16

// A complete count's folder tree held in memory: the one loaded from the cache file, or
// one made by counting a folder again on its own (see disk_folder_done). id changes
// whenever the tree does, so a Disk path never points into another tree's folders.
Disk_Cache :: struct {
	loaded: bool,
	meta:   disk.Cache, // nodes left empty; the root's path is owned
	nodes:  []Scan_Node, // owned; ready set on all
	note:   string, // why no cache is shown, or why saving failed (static text)
	saved:  int, // the scan generation last written
	id:     int,
}

@(private = "file")
tree_ids := 0

// Makes c the tree of nodes (names cloned) and meta (root cloned).
cache_set :: proc(c: ^Disk_Cache, meta: disk.Cache, nodes: []disk.Cache_Node) {
	cache_free(c)
	c.nodes = make([]Scan_Node, len(nodes))
	for &n, i in nodes {
		c.nodes[i] = Scan_Node{strings.clone(n.name), n.parent, true, n.st, n.dev, n.ino, n.counted, n.links_out, n.mixed, n.partial}
	}
	c.meta = meta
	c.meta.nodes = nil
	c.meta.root = strings.clone(meta.root)
	c.loaded = true
	tree_ids -= 1 // negative: never a scan generation
	c.id = tree_ids
}

// A tree's nodes as cache nodes (names borrowed). From a live scan, every folder gets the
// scan's end as its date, and partial when it was cancelled.
tree_nodes :: proc(nodes: []Scan_Node, n: int, counted: i64 = 0, partial := false, allocator := context.allocator) -> []disk.Cache_Node {
	out := make([]disk.Cache_Node, n, allocator)
	for i in 0 ..< n {
		x := &nodes[i]
		out[i] = {x.name, x.parent, x.st, sync.atomic_load(&x.dev), sync.atomic_load(&x.ino), x.counted, x.links_out, x.mixed, x.partial}
		for k in disk.Stat {
			out[i].st[k] = sync.atomic_load(&x.st[k])
		}
		if counted != 0 {
			out[i].counted, out[i].partial = counted, partial
		}
	}
	return out
}

// When a scan that is over ended, in unix milliseconds.
scan_end_ms :: proc(s: ^Scan) -> i64 {
	return s.started_ms + i64(time.duration_milliseconds(s.elapsed))
}

unix_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

cache_dir :: proc() -> string {
	if d := os.get_env("ZMON_CACHE_DIR", context.temp_allocator); strings.has_prefix(d, "/") {
		return d
	}
	home := os.get_env("HOME", context.temp_allocator)
	if home == "" {
		return ""
	}
	return strings.concatenate({home, "/Library/Caches/zmon"}, context.temp_allocator)
}

@(private = "file")
cache_path :: proc(root: string) -> string {
	d := cache_dir()
	if d == "" {
		return ""
	}
	return strings.concatenate({d, "/", disk.cache_name(root)}, context.temp_allocator)
}

cache_free :: proc(c: ^Disk_Cache) {
	for n in c.nodes {
		delete(n.name)
	}
	delete(c.nodes)
	delete(c.meta.root)
	c.nodes, c.meta, c.loaded = nil, {}, false
}

// Reads at most CACHE_BYTES_MAX + 1 bytes of path into temp memory; ok = false when the
// file is missing or unreadable.
@(private = "file")
read_small :: proc(path: string) -> (b: []u8, ok: bool) {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return
	}
	defer posix.close(fd)
	buf := make([]u8, disk.CACHE_BYTES_MAX + 1, context.temp_allocator)
	n := 0
	for n < len(buf) {
		r := posix.read(fd, &buf[n], uint(len(buf)) - uint(n))
		if r < 0 {
			return
		}
		if r == 0 {
			break
		}
		n += int(r)
	}
	return buf[:n], true
}

// Loads the cache for root, if there is a good one. Missing is quiet; anything else
// says why in c.note.
cache_load :: proc(c: ^Disk_Cache, root: string) {
	cache_free(c)
	c.note = ""
	path := cache_path(root)
	if path == "" {
		return
	}
	b, ok := read_small(path)
	if !ok {
		return
	}
	m, err := disk.decode(b, context.temp_allocator)
	switch err {
	case .None:
	case .Other_Version:
		c.note = "saved count from another zmon version: s counts again"
		return
	case .Not_A_Cache:
		c.note = "saved count unreadable: s counts again"
		return
	}
	st: posix.stat_t
	if m.root != root || posix.stat(strings.clone_to_cstring(root, context.temp_allocator), &st) != .OK || u64(st.st_dev) != m.root_dev || u64(st.st_ino) != m.root_ino {
		c.note = "saved count is for a replaced folder: s counts again"
		return
	}
	cache_set(c, m, m.nodes)
}

// After a scan completes: keeps its largest folders in the cache file, atomically, and
// shows them as the cached result from then on. Called once per scan generation.
cache_save :: proc(c: ^Disk_Cache, s: ^Scan) {
	c.saved = s.gen
	nodes := tree_nodes(s.nodes, scan_nodes(s), scan_end_ms(s), false, context.temp_allocator)
	meta := disk.Cache {
		root          = s.root,
		root_dev      = s.root_dev,
		root_ino      = s.root_ino,
		finished_unix = scan_end_ms(s) / 1000,
		elapsed_ms    = i64(time.duration_milliseconds(s.elapsed)),
		errors        = sync.atomic_load(&s.errors),
		links_over    = sync.atomic_load(&s.links_over),
	}
	cache_write(c, meta, nodes)
}

// Writes the largest disk.CACHE_NODES_MAX folders of nodes, with meta, as the cache file
// of meta.root: to a temporary file, synced, renamed over the old one. Then loads it
// into c, as it will be read after a restart. On failure c stays as it was, with a note.
cache_write :: proc(c: ^Disk_Cache, meta: disk.Cache, nodes: []disk.Cache_Node) -> bool {
	dir := cache_dir()
	if dir == "" {
		c.note = "count not saved: no HOME"
		return false
	}
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	if posix.mkdir(cdir, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
		// a parent may be missing (a test's private folder): make the one level above
		parent := dir[:max(0, strings.last_index_byte(dir, '/'))]
		posix.mkdir(strings.clone_to_cstring(parent, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
		posix.mkdir(cdir, {.IRUSR, .IWUSR, .IXUSR})
	}
	m := meta
	m.nodes = disk.trim(nodes, disk.CACHE_NODES_MAX, nil, context.temp_allocator)
	b := disk.encode(&m, context.temp_allocator)
	tmpl := strings.clone_to_cstring(strings.concatenate({dir, "/.zmon-XXXXXX"}, context.temp_allocator), context.temp_allocator)
	fd := posix.mkstemp(tmpl) // 0600
	if fd < 0 {
		c.note = "count not saved: the cache folder is not writable"
		return false
	}
	done := 0
	for done < len(b) {
		w := posix.write(fd, &b[done], uint(len(b)) - uint(done))
		if w <= 0 {
			break
		}
		done += int(w)
	}
	synced := posix.fsync(fd) == .OK
	posix.close(fd)
	final := cache_path(meta.root)
	if done < len(b) || !synced || libc.rename(tmpl, strings.clone_to_cstring(final, context.temp_allocator)) != 0 {
		posix.unlink(tmpl)
		c.note = "count not saved: writing the cache failed"
		return false
	}
	cache_trim(dir)
	cache_load(c, strings.clone(meta.root, context.temp_allocator)) // meta.root may be c's own
	return true
}

// Keeps at most CACHE_FILES_MAX cache files in dir, removing the oldest (zmon's own
// zmon-*.zsc files only).
@(private = "file")
cache_trim :: proc(dir: string) {
	d := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if d == nil {
		return
	}
	defer posix.closedir(d)
	Entry :: struct {
		name:  string,
		mtime: i64,
	}
	files := make([dynamic]Entry, context.temp_allocator)
	for {
		e := posix.readdir(d)
		if e == nil {
			break
		}
		name := string(cstring(&e.d_name[0]))
		if !strings.has_prefix(name, "zmon-") || !strings.has_suffix(name, ".zsc") {
			continue
		}
		st: posix.stat_t
		full := strings.concatenate({dir, "/", name}, context.temp_allocator)
		if posix.lstat(strings.clone_to_cstring(full, context.temp_allocator), &st) == .OK && posix.S_ISREG(st.st_mode) {
			append(&files, Entry{strings.clone(name, context.temp_allocator), i64(st.st_mtim.tv_sec)})
		}
	}
	if len(files) <= CACHE_FILES_MAX {
		return
	}
	slice.sort_by(files[:], proc(a, b: Entry) -> bool {return a.mtime < b.mtime || (a.mtime == b.mtime && a.name < b.name)})
	for f in files[:len(files) - CACHE_FILES_MAX] {
		posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", dir, f.name), context.temp_allocator))
	}
}
