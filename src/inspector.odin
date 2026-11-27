package zmon

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

import nc "../curses"
import "../endproc"
import "../inspect"
import "../ptree"

// The inspector (i in the live list and tree): one process's executable, arguments,
// working directory, parent, and owner, and (f) a snapshot of its open files. Read on
// demand for that process only, never for the whole list: a few sysctl and libproc
// calls, bounded by inspect.MAX_ARGS and inspect.MAX_FDS. Each snapshot is checked
// against the process's PID and start time before and after it is read; if the process
// exited or its PID was reused, the snapshot is dropped. The environment that sysctl
// returns after the arguments is never parsed, and its buffer is zeroed and freed.
// Nothing is written to disk.

PROC_PIDLISTFDS :: 1
PROC_PIDFDVNODEPATHINFO :: 2
PROC_PIDVNODEPATHINFO :: 9
RUSAGE_INFO_V2 :: 2
KERN_PROCARGS2 :: 49
KERN_ARGMAX :: 8
VNODE_FDINFO_SIZE :: 1200 // struct vnode_fdinfowithpath
VNODE_FD_OPENFLAGS :: 0 // pfi.fi_openflags, u32
VNODE_FD_PATH :: 176 // pvip.vip_path, [1024]u8
VNODEPATHINFO_SIZE :: 2352 // struct proc_vnodepathinfo
VNODEPATH_CDIR :: 152 // pvi_cdir.vip_path, [1024]u8
PROC_PIDTASKINFO :: 4
TASKINFO_SIZE :: 96 // struct proc_taskinfo
TI_TOTAL_USER :: 16 // pti_total_user, u64, mach time units
TI_TOTAL_SYSTEM :: 24 // pti_total_system
TI_THREADNUM :: 84 // pti_threadnum, i32
TI_NUMRUNNING :: 88 // pti_numrunning, i32
RUSAGE_V2_SIZE :: 160
RU_DISK_READ :: 144
RU_DISK_WRITTEN :: 152

foreign import libsystem_inspect "system:System"

@(default_calling_convention = "c")
foreign libsystem_inspect {
	proc_pidfdinfo :: proc(pid: c.int, fd: c.int, flavor: c.int, buffer: rawptr, size: c.int) -> c.int ---
}

Insp_View :: enum {
	Details,
	Files,
}

Inspector :: struct {
	open:      bool,
	view:      Insp_View,
	key:       ptree.Key,
	name:      ptree.Name,
	details:   inspect.Doc,
	files:     inspect.Doc,
	det_ns:    i64, // when each was taken; 0 = not yet
	files_ns:  i64,
	nfiles:    int, // listed in the last files snapshot; -1 = could not list
	io_ok:     bool, // io_* hold the last disk counters of this process
	io_read:   u64,
	io_write:  u64,
	io_ns:     i64,
	top:       [Insp_View]int,
	page:      int, // rows shown at the last draw, for page keys
}

@(private = "file")
snapshot_identity :: proc(key: ptree.Key) -> (inspect.Identity, endproc.Info) {
	info: endproc.Info
	read_proc_info(key.pid, &info)
	return inspect.identity(info.found, info.zombie, info.start_us, key), info
}

@(private = "file")
gone_line :: proc(d: ^inspect.Doc, id: inspect.Identity) {
	inspect.reset(d)
	if id == .Reused {
		inspect.add(d, "", "its PID is now another process; nothing read", .Warn)
	} else {
		inspect.add(d, "", "it has exited; nothing read", .Warn)
	}
}

@(private = "file")
denied_text :: proc(app: ^App, info: ^endproc.Info) -> string {
	if info.euid != app.my_uid || info.ruid != app.my_uid {
		return "permission denied (another user's process)"
	}
	return "permission denied"
}

@(private = "file")
read_args :: proc(app: ^App, d: ^inspect.Doc, info: ^endproc.Info) {
	pid := app.insp.key.pid
	argmax: c.int
	sz := c.size_t(size_of(argmax))
	mib2 := [2]c.int{CTL_KERN, KERN_ARGMAX}
	if sysctl_raw(&mib2[0], 2, &argmax, &sz, nil, 0) != 0 || argmax <= 0 {
		argmax = 1 << 20
	}
	mib := [3]c.int{CTL_KERN, KERN_PROCARGS2, c.int(pid)}
	size: c.size_t
	if sysctl_raw(&mib[0], 3, nil, &size, nil, 0) != 0 {
		inspect.add(d, "args", denied_or_gone(app, info, posix.errno()), .Warn)
		return
	}
	size = min(size + 256, c.size_t(argmax))
	buf := make([]u8, int(size))
	defer {
		mem.zero_slice(buf) // it also holds the environment
		delete(buf)
	}
	if sysctl_raw(&mib[0], 3, raw_data(buf), &size, nil, 0) != 0 {
		inspect.add(d, "args", denied_or_gone(app, info, posix.errno()), .Warn)
		return
	}
	a := inspect.parse_procargs2(buf[:size])
	if !a.ok {
		inspect.add(d, "args", "could not be parsed", .Warn)
		return
	}
	if a.argc == 0 {
		inspect.add(d, "args", "none", .Dim)
	}
	for k in 0 ..< a.n {
		v := a.args[k]
		cut := len(v) > inspect.ARG_MAX_BYTES
		if cut {
			v = v[:inspect.ARG_MAX_BYTES]
		}
		inspect.add(d, fmt.tprintf("arg %d", k), cut ? strings.concatenate({v, " [cut]"}, context.temp_allocator) : v)
	}
	if a.argc > a.n {
		inspect.add(d, "", fmt.tprintf("showing %d of %d arguments", a.n, a.argc), .Warn)
	}
}

// KERN_PROCARGS2 answers EINVAL both for another user's process and for one that is
// gone; the fresh reading tells them apart.
@(private = "file")
denied_or_gone :: proc(app: ^App, info: ^endproc.Info, err: posix.Errno) -> string {
	if id, _ := snapshot_identity(app.insp.key); id != .Same {
		return "it has exited"
	}
	if err == .EPERM || err == .EINVAL {
		return denied_text(app, info)
	}
	return fmt.tprintf("could not be read (%s)", posix.strerror(err))
}

inspect_details :: proc(app: ^App) {
	ins := &app.insp
	d := &ins.details
	inspect.reset(d)
	d.label_w = 7 // "cputime"
	ins.det_ns = mono_ns(app)
	id, info := snapshot_identity(ins.key)
	if id != .Same {
		gone_line(d, id)
		return
	}
	pid := ins.key.pid
	path: [endproc.PATH_MAX]u8
	if n := proc_pidpath(c.int(pid), &path[0], len(path)); n > 0 {
		inspect.add(d, "path", string(path[:n]))
	} else {
		inspect.add(d, "path", "could not be read", .Warn)
	}
	read_args(app, d, &info)
	vp: [VNODEPATHINFO_SIZE]u8
	if proc_pidinfo(c.int(pid), PROC_PIDVNODEPATHINFO, 0, &vp, VNODEPATHINFO_SIZE) == VNODEPATHINFO_SIZE {
		inspect.add(d, "cwd", cstr_of(vp[VNODEPATH_CDIR:VNODEPATH_CDIR + 1024]))
	} else {
		inspect.add(d, "cwd", denied_or_gone(app, &info, posix.errno()), .Warn)
	}
	parent := fmt.tprintf("pid %d", info.ppid)
	if j, ok := app.tree.by_pid[info.ppid]; ok {
		parent = fmt.tprintf("%s (pid %d)", ptree.name(&app.tree.procs[j]), info.ppid)
	}
	inspect.add(d, "parent", parent)
	owner := user_name(&app.users, info.euid)
	if info.euid == app.my_uid {
		inspect.add(d, "user", fmt.tprintf("%s (uid %d, you)", owner, info.euid))
	} else {
		inspect.add(d, "user", fmt.tprintf("%s (uid %d)", owner, info.euid))
	}
	inspect.add(d, "pid", fmt.tprintf("%d", pid))
	read_task(app, d, &info)
	if id2, _ := snapshot_identity(ins.key); id2 != .Same {
		gone_line(d, id2) // it exited or was replaced while being read
	}
}

// Thread count and cumulative CPU time (user + system), read now for this process only
// (PROC_PIDTASKINFO). For another user's process that call is refused: the thread count
// is then unavailable, and the CPU time comes from the last ps fallback sample of this
// same process, with its age.
@(private = "file")
read_task :: proc(app: ^App, d: ^inspect.Doc, info: ^endproc.Info) {
	ins := &app.insp
	ti: [TASKINFO_SIZE]u8
	if proc_pidinfo(c.int(ins.key.pid), PROC_PIDTASKINFO, 0, &ti, TASKINFO_SIZE) == TASKINFO_SIZE {
		threads := (^i32)(&ti[TI_THREADNUM])^
		running := (^i32)(&ti[TI_NUMRUNNING])^
		inspect.add(d, "threads", fmt.tprintf("%d (%d running now)", threads, running))
		to_ns :: proc(col: ^Collector, t: u64) -> i64 {
			return i64(t / col.denom * col.numer + t % col.denom * col.numer / col.denom)
		}
		user := to_ns(&app.col, (^u64)(&ti[TI_TOTAL_USER])^)
		sys := to_ns(&app.col, (^u64)(&ti[TI_TOTAL_SYSTEM])^)
		inspect.add(d, "cputime", fmt.tprintf("%s (user %s, system %s; total since start)", inspect.fmt_cputime(user + sys), inspect.fmt_cputime(user), inspect.fmt_cputime(sys)))
		return
	}
	why := denied_or_gone(app, info, posix.errno())
	inspect.add(d, "threads", fmt.tprintf("unavailable: %s", why), .Warn)
	if e, ok := app.psc.entries[ins.key.pid]; ok && e.key == ins.key {
		age := time.duration_seconds(time.Duration(mono_ns(app) - e.t_ns))
		inspect.add(d, "cputime", fmt.tprintf("%s via ps, %.0fs old (user + system, total since start)", inspect.fmt_cputime(e.cpu_ns), age))
	} else {
		inspect.add(d, "cputime", fmt.tprintf("unavailable: %s", why), .Warn)
	}
}

inspect_files :: proc(app: ^App) {
	ins := &app.insp
	d := &ins.files
	inspect.reset(d)
	d.label_w = 14
	ins.nfiles = -1
	now := mono_ns(app)
	ins.files_ns = now
	id, info := snapshot_identity(ins.key)
	if id != .Same {
		gone_line(d, id)
		ins.io_ok = false
		return
	}
	pid := c.int(ins.key.pid)
	fds := make([]u8, inspect.MAX_FDS * 8, context.temp_allocator)
	posix.errno(.NONE) // 0 with no error means no open files
	n := proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw_data(fds), c.int(len(fds)))
	if n <= 0 {
		err := posix.errno()
		if n == 0 && err == .NONE {
			ins.nfiles = 0
			inspect.add(d, "", "no open files", .Dim)
		} else {
			inspect.add(d, "", denied_or_gone(app, &info, err), .Warn)
		}
		ins.io_ok = false
		return
	}
	count := int(n) / 8
	ins.nfiles = count

	// Disk I/O of the whole process since the last snapshot: open is not the same as
	// in use, and macOS has no per-file counter.
	ru: [RUSAGE_V2_SIZE]u8
	if proc_pid_rusage(pid, RUSAGE_INFO_V2, &ru) == 0 {
		rd := (^u64)(&ru[RU_DISK_READ])^
		wr := (^u64)(&ru[RU_DISK_WRITTEN])^
		if ins.io_ok && rd >= ins.io_read && wr >= ins.io_write {
			secs := time.duration_seconds(time.Duration(now - ins.io_ns))
			inspect.add(d, "disk I/O", fmt.tprintf("read %s, wrote %s in the last %.0fs (whole process)", human_bytes(i64(rd - ins.io_read)), human_bytes(i64(wr - ins.io_write)), secs))
		} else {
			inspect.add(d, "disk I/O", "r again to measure (whole process)", .Dim)
		}
		ins.io_ok, ins.io_read, ins.io_write, ins.io_ns = true, rd, wr, now
	} else {
		ins.io_ok = false
		inspect.add(d, "disk I/O", "could not be read", .Dim)
	}
	inspect.add(d, "", "open is not in use: a file can be open and idle", .Dim)
	if count >= inspect.MAX_FDS {
		inspect.add(d, "", fmt.tprintf("first %d shown; more are not listed", inspect.MAX_FDS), .Warn)
	}
	inspect.add(d, "  FD MODE TYPE", "NAME", .Bold)
	for k in 0 ..< count {
		fd := (^i32)(&fds[k * 8])^
		kind := (^u32)(&fds[k * 8 + 4])^
		mode, name := "", ""
		if kind == 1 {
			v: [VNODE_FDINFO_SIZE]u8
			if proc_pidfdinfo(pid, c.int(fd), PROC_PIDFDVNODEPATHINFO, &v, VNODE_FDINFO_SIZE) == VNODE_FDINFO_SIZE {
				mode = inspect.mode_of((^u32)(&v[VNODE_FD_OPENFLAGS])^)
				name = cstr_of(v[VNODE_FD_PATH:VNODE_FD_PATH + 1024])
			} else {
				name = "(path not readable)"
			}
		}
		if !inspect.add(d, fmt.tprintf("%s %-4s %-5s", fit(fmt.tprintf("%d", fd), 4, right = true), mode, inspect.fd_type_name(kind)), name) {
			break
		}
	}
	if id2, _ := snapshot_identity(ins.key); id2 != .Same {
		gone_line(d, id2)
		ins.nfiles = -1
		ins.io_ok = false
	}
}

@(private = "file")
cstr_of :: proc(b: []u8) -> string {
	for ch, i in b {
		if ch == 0 {
			return string(b[:i])
		}
	}
	return string(b)
}

// i on the selected process.
inspector_open :: proc(app: ^App) {
	i, ok := ptree.selected(&app.tree)
	if !ok {
		return
	}
	ins := &app.insp
	p := &app.tree.procs[i]
	if ins.key != p.key {
		ins.io_ok = false
		ins.files_ns = 0
		inspect.reset(&ins.files)
	}
	ins.key, ins.name = p.key, ptree.name_of(p)
	ins.open, ins.view, ins.top = true, .Details, {}
	inspect_details(app)
}

// Closes the inspector and zeroes what it read.
inspector_close :: proc(app: ^App) {
	ins := &app.insp
	ins.open = false
	inspect.destroy(&ins.details)
	inspect.destroy(&ins.files)
	ins.files_ns, ins.io_ok = 0, false
}

inspector_key :: proc(app: ^App, ch: c.int) {
	ins := &app.insp
	switch ch {
	case 27, 'q', 'i':
		if ins.view == .Files && ch == 27 {
			ins.view = .Details
		} else {
			inspector_close(app)
		}
	case 'f':
		if ins.view == .Details {
			ins.view = .Files
			if ins.files_ns == 0 {
				inspect_files(app)
			}
		}
	case 'r':
		if ins.view == .Details {
			inspect_details(app)
		} else {
			inspect_files(app)
		}
	case nc.KEY_UP, 'k':
		ins.top[ins.view] -= 1
	case nc.KEY_DOWN, 'j':
		ins.top[ins.view] += 1
	case nc.KEY_PPAGE:
		ins.top[ins.view] -= max(1, ins.page)
	case nc.KEY_NPAGE:
		ins.top[ins.view] += max(1, ins.page)
	case nc.KEY_HOME, 'g':
		ins.top[ins.view] = 0
	case nc.KEY_END, 'G':
		ins.top[ins.view] = max(int)
	}
}

Insp_Row :: struct {
	label: string,
	text:  string,
	kind:  inspect.Kind,
}

// The inspector in place of the process list: a title row, then the lines, wrapped to
// the pane. A label column that would leave less than 12 columns for the text goes on
// its own row instead.
draw_inspector :: proc(app: ^App, y, h, cols: int) {
	ins := &app.insp
	if h <= 0 {
		return
	}
	d := ins.view == .Details ? &ins.details : &ins.files
	taken := ins.view == .Details ? ins.det_ns : ins.files_ns
	ago := time.duration_seconds(time.Duration(mono_ns(app) - taken))
	what := ins.view == .Details ? "INSPECT" : "OPEN FILES"
	count := ""
	if ins.view == .Files && ins.nfiles >= 0 {
		count = fmt.tprintf(" %s %d open", app.g.dot, ins.nfiles)
	}
	put(app, y, 0, fmt.tprintf("%s %s (pid %d)%s %s snapshot %.0fs ago", what, ptree.name_str(&ins.name), ins.key.pid, count, app.g.dot, ago), cols, nc.A_BOLD)
	if _, alive := ptree.find(&app.tree, ins.key); !alive {
		put(app, y, cols - 18, " has exited since ", 18, nc.A_BOLD | attr_of(app, .Warn))
	}
	if h < 2 {
		return
	}
	rows := make([dynamic]Insp_Row, context.temp_allocator)
	pieces := make([dynamic]string, context.temp_allocator)
	lw := d.label_w + 1
	stacked := cols - lw < 12
	for &l in d.lines {
		label, text := inspect.line_label(&l), inspect.line_text(d, &l)
		if stacked && label != "" {
			append(&rows, Insp_Row{label, "", l.kind})
			label = ""
		}
		width := stacked ? cols - 2 : cols - lw
		clear(&pieces)
		inspect.wrap(text, width, &pieces)
		for piece, k in pieces {
			append(&rows, Insp_Row{k == 0 ? label : "", piece, l.kind})
		}
	}
	if d.truncated {
		append(&rows, Insp_Row{"", "more not shown (size limit)", .Warn})
	}
	visible := h - 1
	ins.page = visible
	top := clamp(ins.top[ins.view], 0, max(0, len(rows) - visible))
	ins.top[ins.view] = top
	for r, k in rows[top:min(len(rows), top + visible)] {
		yy := y + 1 + k
		attr: c.int
		switch r.kind {
		case .Normal:
		case .Dim:
			attr = nc.A_DIM
		case .Warn:
			attr = attr_of(app, .Warn)
		case .Bold:
			attr = nc.A_BOLD
		}
		if stacked {
			if r.label != "" {
				put(app, yy, 0, r.label, cols, nc.A_BOLD)
			} else {
				put(app, yy, 2, r.text, cols - 2, attr)
			}
			continue
		}
		put(app, yy, 0, fit(r.label, lw - 1), lw - 1, r.kind == .Bold ? nc.A_BOLD : nc.A_DIM)
		put(app, yy, lw, r.text, cols - lw, attr)
	}
}

inspector_footer :: proc(app: ^App) -> string {
	if app.insp.view == .Details {
		return fmt.tprintf("esc back  f open files  r refresh  %s scroll", app.g.keys)
	}
	return fmt.tprintf("esc details  r refresh  %s scroll", app.g.keys)
}
