package zmon

import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import "../disk"

// Read-only folder-size scan. A fixed pool of SCAN_WORKERS threads shares one queue of
// directory paths. The queue holds at most QUEUE_MAX paths; a worker that finds the
// queue full walks the subdirectory itself, so memory stays bounded on wide trees.
// Symlinks are never followed (d_type LNK is skipped, stats use AT_SYMLINK_NOFOLLOW,
// directories open with O_NOFOLLOW), and the scan stays on the root's device: a folder
// on another one (a mounted disk image, a network share) is counted as a mount point and
// not read. Nothing is written to disk here (the cache is written elsewhere, from the
// totals).
//
// Measures per regular file: its entry (files), st_size (logical bytes), and
// st_blocks x 512 (allocated bytes). A file with several hard links is allocated once:
// its links are gathered as the scan meets them and, when it ends, the file's blocks go
// to the link with the alphabetically first path (the same folder every scan). Clones
// can still share blocks between files, so allocated is what the files have, not what
// deleting them would free.
//
// Folder totals: each folder the scan reads gets a node (the root is node 0), up to
// SCAN_NODES_MAX. A worker adds what it read in a folder to that folder's node (own)
// and to its node and every ancestor's (tot), every SCAN_FLUSH entries and when the
// folder ends: a few atomic adds per folder, not per file. Past the limit a folder gets
// no node: its sizes go to its nearest ancestor's tot, and that ancestor counts it in
// Untracked.
//
// The same scan counts one folder under the Disk root on its own (the folder shown, on
// s): root is then that folder, and dev the Disk root's device, so a mount point is not
// crossed there either. links_out then says how many hard-linked files also have links
// outside that folder.
SCAN_WORKERS :: 4
QUEUE_MAX :: 1024
SCAN_NODES_MAX :: 200_000
SCAN_LINKS_MAX :: 100_000 // hard-linked file entries kept for the once-only rule
SCAN_FLUSH :: 4096 // entries between flushes inside one large folder
SF_DATALESS :: 0x40000000 // st_flags: the file's data is not on this Mac

// A directory to read and the node its sizes go to: its own (own), or its nearest
// ancestor's when it is past SCAN_NODES_MAX.
Scan_Item :: struct {
	path: string,
	node: int,
	own:  bool,
}

// One folder's totals. name and parent are written before ready; the counters are
// atomic. counted, links_out, mixed, and partial are set only in a saved or merged tree
// (see disk.Cache_Node); a live scan leaves them zero.
Scan_Node :: struct {
	name:      string,
	parent:    int, // -1 for the root
	ready:     bool, // atomic
	st:        disk.Stats,
	dev:       u64, // atomic: the folder's device and inode (from its parent's entry, then
	ino:       u64, // from fstat when it is read); 0: not known
	counted:   i64,
	links_out: i64,
	mixed:     bool,
	partial:   bool,
}

// A file entry with more than one hard link, until the scan ends and the file's blocks
// go to one of its links.
Scan_Link :: struct {
	dev, ino: u64,
	alloc:    i64,
	node:     int,
	own:      bool,
	nlink:    u32,
	path:     string,
}

Scan_State :: enum i32 {
	Idle, // never started
	Running,
	Cancelling, // cancel requested, workers still stopping
	Complete,
	Cancelled, // partial result
}

Scan :: struct {
	root:       string,
	delay:      time.Duration, // test hook: sleep per entry (ZMON_SCAN_DELAY_MS)

	mu:         sync.Mutex,
	cond:       sync.Cond,
	queue:      [dynamic]Scan_Item,
	busy:       int, // workers inside a directory; guarded by mu
	nodes:      []Scan_Node, // SCAN_NODES_MAX, allocated by the first scan
	reserved:   int, // atomic: nodes handed out (may pass len(nodes))
	gen:        int, // scans started; a view's path is only valid for its generation
	root_dev:   u64, // the root's device and inode at the start
	root_ino:   u64,
	link_mu:    sync.Mutex,
	links:      [dynamic]Scan_Link, // guarded by link_mu
	links_over: i64, // atomic: hard-linked entries past SCAN_LINKS_MAX, not in alloc
	pending:    int, // atomic: links whose blocks are added when the scan ends
	links_out:  i64, // hard-linked files with links the scan did not meet (set at the end)
	root_errno: posix.Errno, // why the root could not be opened; .NONE when it was

	state:      Scan_State, // atomic
	cancel:     bool, // atomic
	files:      i64, // atomic: regular file entries
	bytes:      i64, // atomic: summed st_size of those entries
	dirs:       i64, // atomic: directories read
	errors:     i64, // atomic: directories or entries that could not be read
	live:       int, // atomic: worker threads not yet finished
	started:    time.Tick,
	started_ms: i64, // unix milliseconds
	elapsed:    time.Duration, // written by the last worker before the final state
	finished:   time.Tick, // likewise
	threads:    [SCAN_WORKERS]^thread.Thread,
}

scan_state :: proc(s: ^Scan) -> Scan_State {
	return sync.atomic_load(&s.state)
}

scan_active :: proc(s: ^Scan) -> bool {
	st := scan_state(s)
	return st == .Running || st == .Cancelling
}

scan_elapsed :: proc(s: ^Scan) -> time.Duration {
	if scan_active(s) {
		return time.tick_since(s.started)
	}
	return s.elapsed
}

// Nodes that may be read: [0, n), each still to be checked for ready.
scan_nodes :: proc(s: ^Scan) -> int {
	return min(sync.atomic_load(&s.reserved), len(s.nodes))
}

// Join finished workers and free what a cancelled scan left in the queue.
scan_reap :: proc(s: ^Scan) {
	for &t in s.threads {
		if t != nil {
			thread.join(t)
			thread.destroy(t)
			t = nil
		}
	}
	for it in s.queue {
		delete(it.path)
	}
	clear(&s.queue)
}

// A node for a folder under parent, or -1 past SCAN_NODES_MAX.
@(private = "file")
new_node :: proc(s: ^Scan, parent: int, name: string, dev, ino: u64) -> int {
	k := sync.atomic_add(&s.reserved, 1)
	if k >= len(s.nodes) {
		return -1
	}
	n := &s.nodes[k]
	n.name, n.parent = strings.clone(name), parent
	sync.atomic_store(&n.dev, dev)
	sync.atomic_store(&n.ino, ino)
	sync.atomic_store(&n.ready, true)
	return k
}

@(private = "file")
free_links :: proc(s: ^Scan) {
	for l in s.links {
		delete(l.path)
	}
	clear(&s.links)
}

// Frees the nodes' names and clears them. Only while no scan runs.
scan_free :: proc(s: ^Scan) {
	for i in 0 ..< scan_nodes(s) {
		delete(s.nodes[i].name)
		s.nodes[i] = {}
	}
	sync.atomic_store(&s.reserved, 0)
	free_links(s)
}

scan_destroy :: proc(s: ^Scan) {
	scan_stop(s)
	scan_free(s)
	delete(s.nodes)
	delete(s.queue)
	delete(s.links)
}

// Start a new scan of s.root if none is running. Returns false while one is active.
// dev: the device to stay on (0: the root's own).
scan_start :: proc(s: ^Scan, dev: u64 = 0) -> bool {
	if scan_active(s) {
		return false
	}
	scan_reap(s)
	scan_free(s)
	if s.nodes == nil {
		s.nodes = make([]Scan_Node, SCAN_NODES_MAX) // zeroed pages, touched as used
	}
	s.gen += 1
	st: posix.stat_t
	s.root_dev, s.root_ino = 0, 0
	if posix.stat(strings.clone_to_cstring(s.root, context.temp_allocator), &st) == .OK {
		s.root_dev, s.root_ino = u64(st.st_dev), u64(st.st_ino)
	}
	root := new_node(s, -1, "", s.root_dev, s.root_ino)
	if dev != 0 {
		s.root_dev = dev
	}
	sync.atomic_store(&s.files, 0)
	sync.atomic_store(&s.bytes, 0)
	sync.atomic_store(&s.dirs, 0)
	sync.atomic_store(&s.errors, 0)
	sync.atomic_store(&s.links_over, 0)
	sync.atomic_store(&s.pending, 0)
	sync.atomic_store(&s.cancel, false)
	s.links_out, s.root_errno = 0, .NONE
	s.busy = 0
	s.elapsed = 0
	append(&s.queue, Scan_Item{strings.clone(s.root), root, true})
	s.started = time.tick_now()
	s.started_ms = unix_ms()
	sync.atomic_store(&s.live, SCAN_WORKERS)
	sync.atomic_store(&s.state, Scan_State.Running)

	// Workers inherit this mask, so SIGINT/SIGTERM/SIGHUP/SIGWINCH always reach the UI
	// thread, where they interrupt poll().
	set, old: posix.sigset_t
	posix.sigemptyset(&set)
	for sig in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, posix.Signal(posix.SIGWINCH)}) {
		posix.sigaddset(&set, sig)
	}
	posix.pthread_sigmask(.BLOCK, &set, &old)
	for &t in s.threads {
		t = thread.create_and_start_with_poly_data(s, scan_worker)
	}
	posix.pthread_sigmask(.SETMASK, &old, nil)
	return true
}

scan_cancel :: proc(s: ^Scan) {
	if sync.atomic_compare_exchange_strong(&s.state, Scan_State.Running, Scan_State.Cancelling) == .Running {
		sync.atomic_store(&s.cancel, true)
		sync.mutex_lock(&s.mu)
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mu)
	}
}

// Cancel and wait for the workers. Each worker checks the flag before every entry.
scan_stop :: proc(s: ^Scan) {
	scan_cancel(s)
	scan_reap(s)
}

scan_worker :: proc(s: ^Scan) {
	for {
		sync.mutex_lock(&s.mu)
		for len(s.queue) == 0 && s.busy > 0 && !sync.atomic_load(&s.cancel) {
			sync.cond_wait(&s.cond, &s.mu)
		}
		if sync.atomic_load(&s.cancel) || len(s.queue) == 0 {
			sync.cond_broadcast(&s.cond)
			sync.mutex_unlock(&s.mu)
			break
		}
		it := pop(&s.queue)
		s.busy += 1
		sync.mutex_unlock(&s.mu)

		scan_dir(s, it)
		delete(it.path)

		sync.mutex_lock(&s.mu)
		s.busy -= 1
		if s.busy == 0 && len(s.queue) == 0 {
			sync.cond_broadcast(&s.cond)
		}
		sync.mutex_unlock(&s.mu)
	}

	if sync.atomic_sub(&s.live, 1) == 1 {
		settle_links(s) // the other workers are done: the links are all here
		s.elapsed = time.tick_since(s.started)
		s.finished = time.tick_now()
		final := sync.atomic_load(&s.cancel) ? Scan_State.Cancelled : Scan_State.Complete
		sync.atomic_store(&s.state, final)
		wake()
	}
}

// Adds alloc to a node's own (when it is the folder's own node) and to its tot and every
// ancestor's.
@(private = "file")
add_alloc :: proc(s: ^Scan, node: int, own: bool, alloc: i64) {
	if own {
		sync.atomic_add(&s.nodes[node].st[.Own_Alloc], alloc)
	}
	for k := node; k >= 0; k = s.nodes[k].parent {
		sync.atomic_add(&s.nodes[k].st[.Tot_Alloc], alloc)
	}
}

// Each hard-linked file's blocks, once: to the link with the alphabetically first path
// among those the scan met (on a tie of path, which cannot happen, the first met). A
// file with fewer links met than it has counts in links_out.
@(private = "file")
settle_links :: proc(s: ^Scan) {
	slice.stable_sort_by(s.links[:], proc(a, b: Scan_Link) -> bool {
		if a.dev != b.dev {
			return a.dev < b.dev
		}
		if a.ino != b.ino {
			return a.ino < b.ino
		}
		return a.path < b.path
	})
	met := 0
	for l, i in s.links {
		if i == 0 || l.dev != s.links[i - 1].dev || l.ino != s.links[i - 1].ino {
			add_alloc(s, l.node, l.own, l.alloc)
			met = 0
		}
		met += 1
		last := i == len(s.links) - 1 || l.dev != s.links[i + 1].dev || l.ino != s.links[i + 1].ino
		if last && met < int(l.nlink) {
			s.links_out += 1
		}
	}
	sync.atomic_store(&s.pending, 0)
}

// What one folder read adds, kept locally and flushed into the nodes.
@(private = "file")
Tally :: distinct disk.Stats

// Adds t to it's node: the own counters (when the folder has its own node), then the
// tot counters up to the root.
@(private = "file")
flush :: proc(s: ^Scan, it: Scan_Item, t: ^Tally) {
	if t^ == {} {
		return
	}
	n := &s.nodes[it.node]
	if it.own {
		for k in ([]disk.Stat{.Own_Files, .Own_Bytes, .Own_Alloc, .Own_Other, .Own_Errors, .Own_Sparse, .Own_Dataless, .Own_Links}) {
			if t[k] != 0 {
				sync.atomic_add(&n.st[k], t[k])
			}
		}
	}
	for k := it.node; k >= 0; k = s.nodes[k].parent {
		a := &s.nodes[k]
		sync.atomic_add(&a.st[.Tot_Files], t[.Own_Files])
		sync.atomic_add(&a.st[.Tot_Bytes], t[.Own_Bytes])
		sync.atomic_add(&a.st[.Tot_Alloc], t[.Own_Alloc])
		sync.atomic_add(&a.st[.Tot_Errors], t[.Own_Errors])
		if t[.Tot_Mounts] != 0 {
			sync.atomic_add(&a.st[.Tot_Mounts], t[.Tot_Mounts])
		}
	}
	t^ = {}
}

scan_dir :: proc(s: ^Scan, it: Scan_Item) {
	t: Tally
	defer flush(s, it, &t)
	path := it.path
	cpath := strings.clone_to_cstring(path)
	fd := posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	delete(cpath)
	if fd < 0 {
		if it.node == 0 && it.own {
			s.root_errno = posix.errno()
		}
		sync.atomic_add(&s.errors, 1)
		t[.Own_Errors] += 1
		return
	}
	dst: posix.stat_t
	ok_st := posix.fstat(fd, &dst) == .OK
	if ok_st && it.own {
		sync.atomic_store(&s.nodes[it.node].dev, u64(dst.st_dev))
		sync.atomic_store(&s.nodes[it.node].ino, u64(dst.st_ino))
	}
	if ok_st && u64(dst.st_dev) != s.root_dev {
		posix.close(fd) // another device mounted here: not this scan's volume
		t[.Tot_Mounts] += 1
		return
	}
	d := posix.fdopendir(fd)
	if d == nil {
		if it.node == 0 && it.own {
			s.root_errno = posix.errno()
		}
		posix.close(fd)
		sync.atomic_add(&s.errors, 1)
		t[.Own_Errors] += 1
		return
	}
	defer posix.closedir(d)
	sync.atomic_add(&s.dirs, 1)

	seen := 0
	for !sync.atomic_load(&s.cancel) {
		posix.set_errno(.NONE)
		e := posix.readdir(d)
		if e == nil {
			if err := posix.errno(); err != .NONE { // a read error, not the end
				if it.node == 0 && it.own {
					s.root_errno = err
				}
				sync.atomic_add(&s.errors, 1)
				t[.Own_Errors] += 1
			}
			break
		}
		name := cstring(&e.d_name[0])
		if name == "." || name == ".." {
			continue
		}
		if s.delay > 0 {
			time.sleep(s.delay)
		}
		if seen += 1; seen % SCAN_FLUSH == 0 {
			flush(s, it, &t)
		}
		is_dir := false
		#partial switch e.d_type {
		case .DIR:
			is_dir = true
		case .REG, .UNKNOWN:
			st: posix.stat_t
			if posix.fstatat(fd, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
				sync.atomic_add(&s.errors, 1)
				t[.Own_Errors] += 1
				continue
			}
			switch {
			case posix.S_ISREG(st.st_mode):
				size, alloc := i64(st.st_size), i64(st.st_blocks) * 512
				sync.atomic_add(&s.files, 1)
				sync.atomic_add(&s.bytes, size)
				t[.Own_Files] += 1
				t[.Own_Bytes] += size
				if alloc < size {
					t[.Own_Sparse] += 1
				}
				if st.st_flags & SF_DATALESS != 0 {
					t[.Own_Dataless] += 1
				}
				if st.st_nlink > 1 {
					t[.Own_Links] += 1
					add_link(s, it, u64(st.st_dev), u64(st.st_ino), alloc, u32(st.st_nlink), string(name))
				} else {
					t[.Own_Alloc] += alloc
				}
			case posix.S_ISDIR(st.st_mode):
				is_dir = true
			case:
				t[.Own_Other] += 1
			}
		case:
			t[.Own_Other] += 1 // symlinks, sockets, devices, fifos
		}
		if !is_dir {
			continue
		}
		child := strings.concatenate({path, path == "/" ? "" : "/", string(name)})
		ci := Scan_Item{child, it.node, false}
		if it.own {
			if k := new_node(s, it.node, string(name), u64(dst.st_dev), u64(e.d_ino)); k >= 0 {
				ci.node, ci.own = k, true
			}
		}
		if !ci.own {
			sync.atomic_add(&s.nodes[it.node].st[.Untracked], 1)
		}
		sync.mutex_lock(&s.mu)
		queued := len(s.queue) < QUEUE_MAX
		if queued {
			append(&s.queue, ci)
			sync.cond_signal(&s.cond)
		}
		sync.mutex_unlock(&s.mu)
		if !queued {
			scan_dir(s, ci)
			delete(child)
		}
	}
}

// A hard-linked file entry, kept for settle_links; past SCAN_LINKS_MAX its blocks are
// counted nowhere (links_over says how many).
@(private = "file")
add_link :: proc(s: ^Scan, it: Scan_Item, dev, ino: u64, alloc: i64, nlink: u32, name: string) {
	sync.mutex_lock(&s.link_mu)
	defer sync.mutex_unlock(&s.link_mu)
	if len(s.links) >= SCAN_LINKS_MAX {
		sync.atomic_add(&s.links_over, 1)
		return
	}
	p := strings.concatenate({it.path, it.path == "/" ? "" : "/", name})
	append(&s.links, Scan_Link{dev, ino, alloc, it.node, it.own, nlink, p})
	sync.atomic_add(&s.pending, 1)
}

// Check and resolve the root once at startup. The path the user gave must not itself be
// a symlink (lstat on the last component). Symlinks earlier in the path, such as macOS
// /var -> private/var, are allowed; realpath then makes the root absolute.
resolve_root :: proc(p: string) -> (root: string, err: string) {
	// lstat("link/") follows the link, so drop trailing slashes first.
	last := strings.trim_right(p, "/")
	if last == "" {
		last = p // "/" or ""
	}
	lst: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(last, context.temp_allocator), &lst) != .OK {
		return "", "is not a readable directory"
	}
	if posix.S_ISLNK(lst.st_mode) {
		return "", "is a symlink; pass the target directory instead"
	}
	if !posix.S_ISDIR(lst.st_mode) {
		return "", "is not a directory"
	}
	real := posix.realpath(strings.clone_to_cstring(p, context.temp_allocator))
	if real == nil {
		return "", "is not a readable directory"
	}
	defer posix.free(rawptr(real))
	return strings.clone(string(real)), ""
}
