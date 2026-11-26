package zimon

import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// Read-only folder-size scan. A fixed pool of SCAN_WORKERS threads shares one queue of
// directory paths. The queue holds at most QUEUE_MAX paths; a worker that finds the
// queue full walks the subdirectory itself, so memory stays bounded on wide trees.
// Symlinks are never followed (d_type LNK is skipped, stats use AT_SYMLINK_NOFOLLOW,
// directories open with O_NOFOLLOW). Nothing is written to disk.
SCAN_WORKERS :: 4
QUEUE_MAX :: 1024

Scan_State :: enum i32 {
	Idle, // never started
	Running,
	Cancelling, // cancel requested, workers still stopping
	Complete,
	Cancelled, // partial result
}

Scan :: struct {
	root:      string,
	delay:     time.Duration, // test hook: sleep per entry (ZIMON_SCAN_DELAY_MS)

	mu:        sync.Mutex,
	cond:      sync.Cond,
	queue:     [dynamic]string,
	busy:      int, // workers inside a directory; guarded by mu

	state:     Scan_State, // atomic
	cancel:    bool, // atomic
	files:     i64, // atomic: regular file entries
	bytes:     i64, // atomic: summed st_size of those entries
	dirs:      i64, // atomic: directories read
	errors:    i64, // atomic: directories or entries that could not be read
	live:      int, // atomic: worker threads not yet finished
	started:   time.Tick,
	elapsed:   time.Duration, // written by the last worker before the final state
	threads:   [SCAN_WORKERS]^thread.Thread,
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

// Join finished workers and free what a cancelled scan left in the queue.
scan_reap :: proc(s: ^Scan) {
	for &t in s.threads {
		if t != nil {
			thread.join(t)
			thread.destroy(t)
			t = nil
		}
	}
	for p in s.queue {
		delete(p)
	}
	clear(&s.queue)
}

// Start a new scan if none is running. Returns false while one is active.
scan_start :: proc(s: ^Scan) -> bool {
	if scan_active(s) {
		return false
	}
	scan_reap(s)
	sync.atomic_store(&s.files, 0)
	sync.atomic_store(&s.bytes, 0)
	sync.atomic_store(&s.dirs, 0)
	sync.atomic_store(&s.errors, 0)
	sync.atomic_store(&s.cancel, false)
	s.busy = 0
	s.elapsed = 0
	append(&s.queue, strings.clone(s.root))
	s.started = time.tick_now()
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
		dir := pop(&s.queue)
		s.busy += 1
		sync.mutex_unlock(&s.mu)

		scan_dir(s, dir)
		delete(dir)

		sync.mutex_lock(&s.mu)
		s.busy -= 1
		if s.busy == 0 && len(s.queue) == 0 {
			sync.cond_broadcast(&s.cond)
		}
		sync.mutex_unlock(&s.mu)
	}

	if sync.atomic_sub(&s.live, 1) == 1 {
		s.elapsed = time.tick_since(s.started)
		final := sync.atomic_load(&s.cancel) ? Scan_State.Cancelled : Scan_State.Complete
		sync.atomic_store(&s.state, final)
		wake()
	}
}

scan_dir :: proc(s: ^Scan, path: string) {
	cpath := strings.clone_to_cstring(path)
	fd := posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	delete(cpath)
	if fd < 0 {
		sync.atomic_add(&s.errors, 1)
		return
	}
	d := posix.fdopendir(fd)
	if d == nil {
		posix.close(fd)
		sync.atomic_add(&s.errors, 1)
		return
	}
	defer posix.closedir(d)
	sync.atomic_add(&s.dirs, 1)

	for !sync.atomic_load(&s.cancel) {
		e := posix.readdir(d)
		if e == nil {
			break
		}
		name := cstring(&e.d_name[0])
		if name == "." || name == ".." {
			continue
		}
		if s.delay > 0 {
			time.sleep(s.delay)
		}
		is_dir := false
		#partial switch e.d_type {
		case .DIR:
			is_dir = true
		case .REG, .UNKNOWN:
			st: posix.stat_t
			if posix.fstatat(fd, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
				sync.atomic_add(&s.errors, 1)
				continue
			}
			if posix.S_ISREG(st.st_mode) {
				sync.atomic_add(&s.files, 1)
				sync.atomic_add(&s.bytes, i64(st.st_size))
			} else if posix.S_ISDIR(st.st_mode) {
				is_dir = true
			}
		}
		if !is_dir {
			continue // symlinks, sockets, devices, fifos
		}
		child := strings.concatenate({path, path == "/" ? "" : "/", string(name)})
		sync.mutex_lock(&s.mu)
		queued := len(s.queue) < QUEUE_MAX
		if queued {
			append(&s.queue, child)
			sync.cond_signal(&s.cond)
		}
		sync.mutex_unlock(&s.mu)
		if !queued {
			scan_dir(s, child)
			delete(child)
		}
	}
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
