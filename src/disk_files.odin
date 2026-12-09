package zmon

import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// Files in one folder, read on demand for the Disk view (enter on "files here"): one
// directory read on a worker thread, no recursion, nothing saved. It keeps the largest
// FILES_KEEP regular files by allocated bytes, and the count and sums of all of them;
// it stops after FILES_READ_MAX entries and says so. A read that is no longer wanted
// (back, another folder, r) is cancelled and its result dropped. Symlinks are not
// followed: entries are lstat'ed, and the folder opens with O_NOFOLLOW.

FILES_KEEP :: 500
FILES_READ_MAX :: 500_000

File_Row :: struct {
	name:     string, // owned; raw, cleaned only when drawn
	size:     i64, // st_size
	alloc:    i64, // st_blocks x 512
	nlink:    u32,
	dev, ino: u64,
	dataless: bool,
}

Files_Result :: struct {
	ok:        bool, // the folder was read (maybe partly)
	err:       string, // why not (static text)
	rows:      [dynamic]File_Row, // largest allocated first, at most FILES_KEEP
	files:     i64, // regular files seen
	size:      i64, // their st_size, all of them
	alloc:     i64, // their allocated bytes, all of them, a hard-linked file once
	linked:    i64, // entries with more than one hard link
	other:     i64, // folders, symlinks, and other entries (not listed here)
	errors:    i64, // entries that could not be stat'ed
	stopped:   bool, // FILES_READ_MAX entries were read: there may be more
	dev, ino:  u64, // the folder's identity as read
	read_unix: i64,
}

Files_Job :: struct {
	path:   string, // owned
	gen:    int,
	cancel: bool, // atomic
	done:   bool, // atomic: res is complete; the UI joins the thread
	delay:  time.Duration, // test hook: ZMON_FILES_DELAY_MS, sleep per entry
	res:    Files_Result,
	th:     ^thread.Thread,
}

files_result_free :: proc(r: ^Files_Result) {
	for f in r.rows {
		delete(f.name)
	}
	delete(r.rows)
	r^ = {}
}

@(private = "file")
larger :: proc(a, b: File_Row) -> bool {
	if a.alloc != b.alloc {
		return a.alloc > b.alloc
	}
	if a.size != b.size {
		return a.size > b.size
	}
	return a.name < b.name
}

// Keeps the largest n rows, freeing the names of the rest.
@(private = "file")
keep_largest :: proc(rows: ^[dynamic]File_Row, n: int) {
	slice.sort_by(rows[:], larger)
	for f in rows[min(n, len(rows)):] {
		delete(f.name)
	}
	if len(rows) > n {
		resize(rows, n)
	}
}

@(private = "file")
files_worker :: proc(j: ^Files_Job) {
	defer wake() // after done is set (defers run last first)
	defer free_all(context.temp_allocator) // this thread's own temp memory
	defer sync.atomic_store(&j.done, true)
	r := &j.res
	r.read_unix = time.to_unix_seconds(time.now())
	fd := posix.open(strings.clone_to_cstring(j.path, context.temp_allocator), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		#partial switch posix.errno() {
		case .ENOENT, .ENOTDIR:
			r.err = "this folder is gone"
		case .EACCES, .EPERM:
			r.err = "permission denied"
		case .ELOOP:
			r.err = "it is a symlink now: not followed"
		case:
			r.err = "could not be read"
		}
		return
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) == .OK {
		r.dev, r.ino = u64(st.st_dev), u64(st.st_ino)
	}
	d := posix.fdopendir(fd)
	if d == nil {
		posix.close(fd)
		r.err = "could not be read"
		return
	}
	defer posix.closedir(d)
	r.ok = true
	seen := 0
	inodes := make(map[[2]u64]bool, context.temp_allocator) // hard-linked files met here
	for !sync.atomic_load(&j.cancel) {
		e := posix.readdir(d)
		if e == nil {
			break
		}
		name := cstring(&e.d_name[0])
		if name == "." || name == ".." {
			continue
		}
		if seen += 1; seen > FILES_READ_MAX {
			r.stopped = true
			break
		}
		if j.delay > 0 {
			time.sleep(j.delay)
		}
		#partial switch e.d_type {
		case .REG, .UNKNOWN:
		case:
			r.other += 1
			continue
		}
		fs: posix.stat_t
		if posix.fstatat(fd, name, &fs, {.SYMLINK_NOFOLLOW}) != .OK {
			r.errors += 1
			continue
		}
		if !posix.S_ISREG(fs.st_mode) {
			r.other += 1
			continue
		}
		row := File_Row{strings.clone(string(name)), i64(fs.st_size), i64(fs.st_blocks) * 512, u32(fs.st_nlink), u64(fs.st_dev), u64(fs.st_ino), fs.st_flags & SF_DATALESS != 0}
		r.files += 1
		r.size += row.size
		if row.nlink > 1 {
			r.linked += 1
			id := [2]u64{row.dev, row.ino}
			if id not_in inodes {
				inodes[id] = true
				r.alloc += row.alloc // each row shows its blocks; the total has them once
			}
		} else {
			r.alloc += row.alloc
		}
		append(&r.rows, row)
		if len(r.rows) >= 2 * FILES_KEEP {
			keep_largest(&r.rows, FILES_KEEP)
		}
	}
	keep_largest(&r.rows, FILES_KEEP)
}

// Starts reading path's files on a worker (signals blocked there, as for the scan).
files_start :: proc(path: string, gen: int, delay: time.Duration) -> ^Files_Job {
	j := new(Files_Job)
	j.path, j.gen, j.delay = strings.clone(path), gen, delay
	set, old: posix.sigset_t
	posix.sigemptyset(&set)
	for sig in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, posix.Signal(posix.SIGWINCH)}) {
		posix.sigaddset(&set, sig)
	}
	posix.pthread_sigmask(.BLOCK, &set, &old)
	j.th = thread.create_and_start_with_poly_data(j, files_worker)
	posix.pthread_sigmask(.SETMASK, &old, nil)
	return j
}

files_job_free :: proc(j: ^Files_Job) {
	thread.join(j.th)
	thread.destroy(j.th)
	files_result_free(&j.res)
	delete(j.path)
	free(j)
}

// The Disk view's file listing: jobs still running (a cancelled one drains here), the
// wanted generation, and the last result for it.
Disk_Files :: struct {
	jobs:    [dynamic]^Files_Job,
	want:    int, // the generation the files level shows; 0: none
	res:     Files_Result,
	res_gen: int, // the generation res belongs to
	started: time.Tick, // when the wanted read started
	delay:   time.Duration, // test hook: ZMON_FILES_DELAY_MS
}

// Reads path's files for a new generation; earlier reads are cancelled.
files_request :: proc(f: ^Disk_Files, path: string) {
	files_drop(f)
	f.want += 1
	f.started = time.tick_now()
	append(&f.jobs, files_start(path, f.want, f.delay))
}

// Nothing wanted any more: cancel the reads, keep no result.
files_drop :: proc(f: ^Disk_Files) {
	for j in f.jobs {
		sync.atomic_store(&j.cancel, true)
	}
	f.want += 1
	files_result_free(&f.res)
	f.res_gen = 0
}

files_busy :: proc(f: ^Disk_Files) -> bool {
	return len(f.jobs) > 0
}

// After every poll: joins finished reads; the wanted one's result replaces res.
files_service :: proc(f: ^Disk_Files) {
	for i := 0; i < len(f.jobs); {
		j := f.jobs[i]
		if !sync.atomic_load(&j.done) {
			i += 1
			continue
		}
		if j.gen == f.want && !sync.atomic_load(&j.cancel) {
			files_result_free(&f.res)
			f.res, f.res_gen = j.res, j.gen
			j.res = {}
		}
		files_job_free(j)
		unordered_remove(&f.jobs, i)
	}
}

// At quit: finished reads are freed; a read still running (a hung volume) is left, and
// the process exit ends it, as for the inspector.
files_destroy :: proc(f: ^Disk_Files) {
	for j in f.jobs {
		sync.atomic_store(&j.cancel, true)
		if sync.atomic_load(&j.done) {
			files_job_free(j)
		}
	}
	delete(f.jobs)
	files_result_free(&f.res)
}
