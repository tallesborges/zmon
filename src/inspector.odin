package zmon

import "core:c"
import "core:fmt"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

import nc "../curses"
import "../endproc"
import "../inspect"
import "../ptree"

// The inspector (i in the live list and tree): one process's executable, arguments,
// working directory, parent, owner, threads, and CPU time; (f) a snapshot of its open
// files; (n) a snapshot of its sockets. Read on demand for that process only, never for
// the whole list, bounded by inspect.MAX_ARGS and inspect.MAX_FDS.
//
// The reads run on one worker thread, so a call that stalls (a file on a hung network
// volume, say) never blocks the UI: keys, refresh, esc, and q keep working. At most one
// read runs at a time; a request made meanwhile waits (one per view, the latest only).
// A read's result is used only if it is still wanted: the inspector is open, on the same
// process, and no newer request for that view was made. Otherwise it is zeroed and
// dropped. A read that never returns is left behind at quit (the process exit ends it).
//
// A job copies everything it needs from App when it starts, and the worker touches
// nothing else. Each snapshot is checked against the process's PID and start time before
// and after it is read; if the process exited or its PID was reused, the snapshot is
// dropped. The environment that sysctl returns after the arguments is never parsed, and
// its buffer is zeroed and freed. Nothing is written to disk.

PROC_PIDLISTFDS :: 1
PROC_PIDFDVNODEPATHINFO :: 2
PROC_PIDFDSOCKETINFO :: 3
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
// struct socket_fdinfo (<sys/proc_info.h>), offsets from the start of the struct.
SOCKET_FDINFO_SIZE :: 792
SO_TYPE :: 176 // psi.soi_type, i32
SO_PROTOCOL :: 180 // psi.soi_protocol, i32
SO_FAMILY :: 184 // psi.soi_family, i32
SO_KIND :: 256 // psi.soi_kind, i32: SOCKINFO_*
SO_IN_FPORT :: 264 // psi.soi_proto.pri_in.insi_fport, i32, port in network order
SO_IN_LPORT :: 268
SO_IN_VFLAG :: 288 // insi_vflag, u8: INI_IPV4 1, INI_IPV6 2
SO_IN_FADDR :: 296 // insi_faddr, struct in4in6_addr (16 bytes)
SO_IN_LADDR :: 312
SO_TCP_STATE :: 344 // psi.soi_proto.pri_tcp.tcpsi_state, i32
SOCKINFO_IN :: 1
SOCKINFO_TCP :: 2
AF_UNIX :: 1
AF_INET :: 2
AF_INET6 :: 30

foreign import libsystem_inspect "system:System"

@(default_calling_convention = "c")
foreign libsystem_inspect {
	proc_pidfdinfo :: proc(pid: c.int, fd: c.int, flavor: c.int, buffer: rawptr, size: c.int) -> c.int ---
}

Insp_View :: enum {
	Details,
	Files,
	Network,
}

// One read, owned by the worker until done is set, then by the main thread.
Insp_Job :: struct {
	view:          Insp_View,
	key:           ptree.Key,
	gen:           u64,
	// Inputs, copied at start.
	my_uid:        u32,
	numer, denom:  u64,
	t0:            time.Tick,
	delay:         time.Duration, // test hook: ZMON_INSPECT_DELAY_MS
	parent_pid:    i32, // the parent zmon's list has, and its name
	parent_name:   ptree.Name,
	ps_ok:         bool, // the last ps fallback sample of this process
	ps_cpu_ns:     i64,
	ps_t_ns:       i64,
	io_ok:         bool, // the last disk counters, for the I/O since then
	io_read:       u64,
	io_write:      u64,
	io_ns:         i64,
	// Outputs.
	snap:          inspect.Snap,
	taken_ns:      i64,
	io_out_ok:     bool,
	io_out_read:   u64,
	io_out_write:  u64,
	io_out_ns:     i64,
	started_ns:    i64, // main thread only
	done:          bool, // atomic
	worker:        ^thread.Thread,
}

Inspector :: struct {
	open:       bool,
	view:       Insp_View,
	key:        ptree.Key,
	name:       ptree.Name,
	snaps:      [Insp_View]inspect.Snap,
	taken:      [Insp_View]i64, // when each was read; 0 = not yet
	gen:        [Insp_View]u64, // the latest request per view
	pending:    bit_set[Insp_View], // requests waiting for the running read
	running:    ^Insp_Job,
	wrap:       bool, // w: long values wrap in full instead of being cut
	io_ok:      bool, // io_* hold the last disk counters of this process
	io_read:    u64,
	io_write:   u64,
	io_ns:      i64,
	top:        [Insp_View]int,
	page:       int, // rows shown at the last draw, for page keys
	delay:      time.Duration,
}

// --- the worker: reads for one job; touches nothing outside it --------------------

@(private = "file")
job_now :: proc(j: ^Insp_Job) -> i64 {
	return i64(time.tick_diff(j.t0, time.tick_now())) + 1
}

@(private = "file")
snapshot_identity :: proc(key: ptree.Key) -> (inspect.Identity, endproc.Info) {
	info: endproc.Info
	read_proc_info(key.pid, &info)
	return inspect.identity(info.found, info.zombie, info.start_us, key), info
}

// Calls that fail for another user's process (EPERM, or EINVAL for KERN_PROCARGS2) and
// for a process that is gone; a fresh reading tells them apart.
@(private = "file")
denied_or_gone :: proc(j: ^Insp_Job, info: ^endproc.Info, err: posix.Errno) -> string {
	if id, _ := snapshot_identity(j.key); id != .Same {
		return "it has exited"
	}
	if err == .EPERM || err == .EINVAL {
		if info.euid != j.my_uid || info.ruid != j.my_uid {
			return "permission denied (another user's process)"
		}
		return "permission denied"
	}
	return fmt.tprintf("could not be read (%s)", posix.strerror(err))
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

@(private = "file")
read_args :: proc(j: ^Insp_Job, s: ^inspect.Snap, info: ^endproc.Info) {
	argmax: c.int
	sz := c.size_t(size_of(argmax))
	mib2 := [2]c.int{CTL_KERN, KERN_ARGMAX}
	if sysctl_raw(&mib2[0], 2, &argmax, &sz, nil, 0) != 0 || argmax <= 0 {
		argmax = 1 << 20
	}
	mib := [3]c.int{CTL_KERN, KERN_PROCARGS2, c.int(j.key.pid)}
	size: c.size_t
	s.argc = -1
	if sysctl_raw(&mib[0], 3, nil, &size, nil, 0) != 0 {
		s.args_msg = inspect.put(s, denied_or_gone(j, info, posix.errno()))
		return
	}
	size = min(size + 256, c.size_t(argmax))
	buf := make([]u8, int(size))
	defer {
		mem.zero_slice(buf) // it also holds the environment
		delete(buf)
	}
	if sysctl_raw(&mib[0], 3, raw_data(buf), &size, nil, 0) != 0 {
		s.args_msg = inspect.put(s, denied_or_gone(j, info, posix.errno()))
		return
	}
	a := inspect.parse_procargs2(buf[:size])
	if !a.ok {
		s.args_msg = inspect.put(s, "could not be parsed")
		return
	}
	s.argc = a.argc
	for k in 0 ..< a.n {
		v := a.args[k]
		append(&s.args, inspect.Arg{inspect.put(s, v, inspect.ARG_MAX_BYTES), inspect.runes(v), len(v) > inspect.ARG_MAX_BYTES})
	}
}

// Thread count and cumulative CPU time (user + system), PROC_PIDTASKINFO. For another
// user's process that call is refused: the thread count is then unavailable, and the
// CPU time comes from the last ps fallback sample of this same process, with its age.
@(private = "file")
read_task :: proc(j: ^Insp_Job, s: ^inspect.Snap, info: ^endproc.Info) {
	ti: [TASKINFO_SIZE]u8
	if proc_pidinfo(c.int(j.key.pid), PROC_PIDTASKINFO, 0, &ti, TASKINFO_SIZE) == TASKINFO_SIZE {
		to_ns :: proc(j: ^Insp_Job, t: u64) -> i64 {
			return i64(t / j.denom * j.numer + t % j.denom * j.numer / j.denom)
		}
		s.task_ok = true
		s.threads = (^i32)(&ti[TI_THREADNUM])^
		s.running = (^i32)(&ti[TI_NUMRUNNING])^
		s.cpu_user = to_ns(j, (^u64)(&ti[TI_TOTAL_USER])^)
		s.cpu_sys = to_ns(j, (^u64)(&ti[TI_TOTAL_SYSTEM])^)
		return
	}
	s.task_msg = inspect.put(s, denied_or_gone(j, info, posix.errno()))
	if j.ps_ok {
		s.cpu_ps, s.cpu_ps_ns = true, j.ps_cpu_ns
		s.cpu_ps_age = time.duration_seconds(time.Duration(job_now(j) - j.ps_t_ns))
	}
}

@(private = "file")
read_details :: proc(j: ^Insp_Job, s: ^inspect.Snap, info: ^endproc.Info) {
	pid := j.key.pid
	s.ppid, s.euid = info.ppid, info.euid
	path: [endproc.PATH_MAX]u8
	if n := proc_pidpath(c.int(pid), &path[0], len(path)); n > 0 {
		s.path, s.path_ok = inspect.put(s, string(path[:n])), true
	} else {
		s.path = inspect.put(s, "could not be read")
	}
	read_args(j, s, info)
	vp: [VNODEPATHINFO_SIZE]u8
	if proc_pidinfo(c.int(pid), PROC_PIDVNODEPATHINFO, 0, &vp, VNODEPATHINFO_SIZE) == VNODEPATHINFO_SIZE {
		s.cwd, s.cwd_ok = inspect.put(s, cstr_of(vp[VNODEPATH_CDIR:VNODEPATH_CDIR + 1024])), true
	} else {
		s.cwd = inspect.put(s, denied_or_gone(j, info, posix.errno()))
	}
	read_task(j, s, info)
}

// The fd table, up to inspect.MAX_FDS entries of 8 bytes. n < 0: msg says why.
@(private = "file")
list_fds :: proc(j: ^Insp_Job, info: ^endproc.Info) -> (fds: []u8, n: int, msg: string) {
	fds = make([]u8, inspect.MAX_FDS * 8, context.temp_allocator)
	posix.errno(.NONE) // 0 with no error means no open files
	r := proc_pidinfo(c.int(j.key.pid), PROC_PIDLISTFDS, 0, raw_data(fds), c.int(len(fds)))
	if r < 0 || (r == 0 && posix.errno() != .NONE) {
		return fds, -1, denied_or_gone(j, info, posix.errno())
	}
	return fds, int(r) / 8, ""
}

@(private = "file")
read_files :: proc(j: ^Insp_Job, s: ^inspect.Snap, info: ^endproc.Info) {
	pid := c.int(j.key.pid)
	fds, count, msg := list_fds(j, info)
	if count < 0 {
		inspect.message(s, msg)
		return
	}
	s.nfds, s.capped = count, count >= inspect.MAX_FDS
	if count == 0 {
		inspect.message(s, "no open files", .Dim)
		return
	}
	// Disk I/O of the whole process since the last snapshot: open is not the same as
	// in use, and macOS has no per-file counter.
	ru: [RUSAGE_V2_SIZE]u8
	if proc_pid_rusage(pid, RUSAGE_INFO_V2, &ru) == 0 {
		rd := (^u64)(&ru[RU_DISK_READ])^
		wr := (^u64)(&ru[RU_DISK_WRITTEN])^
		s.io = .First
		if j.io_ok && rd >= j.io_read && wr >= j.io_write {
			s.io, s.io_read, s.io_write = .Measured, rd - j.io_read, wr - j.io_write
			s.io_secs = time.duration_seconds(time.Duration(j.taken_ns - j.io_ns))
		}
		j.io_out_ok, j.io_out_read, j.io_out_write, j.io_out_ns = true, rd, wr, j.taken_ns
	}
	for k in 0 ..< count {
		row := inspect.Fd_Row {
			fd   = (^i32)(&fds[k * 8])^,
			kind = (^u32)(&fds[k * 8 + 4])^,
		}
		if row.kind == 1 {
			v: [VNODE_FDINFO_SIZE]u8
			if proc_pidfdinfo(pid, c.int(row.fd), PROC_PIDFDVNODEPATHINFO, &v, VNODE_FDINFO_SIZE) == VNODE_FDINFO_SIZE {
				row.openflags, row.has_mode = (^u32)(&v[VNODE_FD_OPENFLAGS])^, true
				row.name, row.name_ok = inspect.put(s, cstr_of(v[VNODE_FD_PATH:VNODE_FD_PATH + 1024])), true
			}
		}
		append(&s.fds, row)
	}
}

@(private = "file")
port_of :: proc(v: i32) -> u16 {
	p := u16(u32(v) & 0xffff)
	return p >> 8 | p << 8 // network to host order
}

// Sockets: the fd table, then PROC_PIDFDSOCKETINFO for each socket fd. Local OS state
// only: nothing is sent, opened, or resolved.
@(private = "file")
read_net :: proc(j: ^Insp_Job, s: ^inspect.Snap, info: ^endproc.Info) {
	pid := c.int(j.key.pid)
	fds, count, msg := list_fds(j, info)
	if count < 0 {
		inspect.message(s, msg)
		return
	}
	s.net_ok = true
	s.counts.capped = count >= inspect.MAX_FDS
	for k in 0 ..< count {
		if (^u32)(&fds[k * 8 + 4])^ != 2 { // PROX_FDTYPE_SOCKET
			continue
		}
		fd := (^i32)(&fds[k * 8])^
		s.counts.sockets += 1
		b: [SOCKET_FDINFO_SIZE]u8
		if proc_pidfdinfo(pid, c.int(fd), PROC_PIDFDSOCKETINFO, &b, SOCKET_FDINFO_SIZE) != SOCKET_FDINFO_SIZE {
			if posix.errno() == .EBADF {
				s.counts.sockets -= 1 // closed since the list: not there any more
			} else {
				s.counts.unread += 1
			}
			continue
		}
		family := (^i32)(&b[SO_FAMILY])^
		kind := (^i32)(&b[SO_KIND])^
		switch {
		case family == AF_UNIX:
			s.counts.unix += 1
			continue
		case (family != AF_INET && family != AF_INET6) || (kind != SOCKINFO_IN && kind != SOCKINFO_TCP):
			s.counts.other += 1
			continue
		}
		sk := inspect.Socket {
			fd    = fd,
			lport = port_of((^i32)(&b[SO_IN_LPORT])^),
			fport = port_of((^i32)(&b[SO_IN_FPORT])^),
		}
		vflag := b[SO_IN_VFLAG]
		sk.v4, sk.v6 = vflag & 1 != 0, vflag & 2 != 0
		if !sk.v4 && !sk.v6 {
			sk.v6 = family == AF_INET6
			sk.v4 = !sk.v6
		}
		copy(sk.laddr[:], b[SO_IN_LADDR:SO_IN_LADDR + 16])
		copy(sk.faddr[:], b[SO_IN_FADDR:SO_IN_FADDR + 16])
		protocol := (^i32)(&b[SO_PROTOCOL])^
		switch {
		case kind == SOCKINFO_TCP || protocol == 6:
			sk.proto = .Tcp
			if kind == SOCKINFO_TCP {
				sk.state = (^i32)(&b[SO_TCP_STATE])^
			}
		case protocol == 17:
			sk.proto = .Udp
		case:
			sk.proto = .Other_Inet
		}
		append(&s.socks, sk)
	}
}

insp_worker :: proc(j: ^Insp_Job) {
	defer free_all(context.temp_allocator)
	if j.delay > 0 {
		time.sleep(j.delay)
	}
	sn := &j.snap
	inspect.reset(sn)
	j.taken_ns = job_now(j)
	id, info := snapshot_identity(j.key)
	if id == .Same {
		switch j.view {
		case .Details:
			read_details(j, sn, &info)
		case .Files:
			read_files(j, sn, &info)
		case .Network:
			read_net(j, sn, &info)
		}
		id, _ = snapshot_identity(j.key) // it exited or was replaced while being read
	}
	if id != .Same {
		inspect.reset(sn) // nothing read is kept
		sn.id = id
		j.io_out_ok = false
	}
	sync.atomic_store(&j.done, true)
	wake()
}

// --- the main thread ---------------------------------------------------------------

inspector_init :: proc(app: ^App, delay: time.Duration) {
	app.insp.delay = delay
}

@(private = "file")
start_job :: proc(app: ^App, view: Insp_View) {
	ins := &app.insp
	j := new(Insp_Job)
	j.view, j.key, j.gen, j.started_ns = view, ins.key, ins.gen[view], mono_ns(app)
	j.my_uid, j.numer, j.denom, j.t0, j.delay = app.my_uid, app.col.numer, app.col.denom, app.t0, ins.delay
	if i, ok := ptree.find(&app.tree, ins.key); ok {
		if pp, ok2 := app.tree.by_pid[app.tree.procs[i].ppid]; ok2 {
			j.parent_pid, j.parent_name = app.tree.procs[pp].key.pid, ptree.name_of(&app.tree.procs[pp])
		}
	}
	if e, ok := app.psc.entries[ins.key.pid]; ok && e.key == ins.key {
		j.ps_ok, j.ps_cpu_ns, j.ps_t_ns = true, e.cpu_ns, e.t_ns
	}
	j.io_ok, j.io_read, j.io_write, j.io_ns = ins.io_ok, ins.io_read, ins.io_write, ins.io_ns
	// The worker inherits this mask, so terminal signals always reach the UI thread.
	set, old: posix.sigset_t
	posix.sigemptyset(&set)
	for sig in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, posix.Signal(posix.SIGWINCH)}) {
		posix.sigaddset(&set, sig)
	}
	posix.pthread_sigmask(.BLOCK, &set, &old)
	j.worker = thread.create_and_start_with_poly_data(j, insp_worker)
	posix.pthread_sigmask(.SETMASK, &old, nil)
	ins.running = j
}

// Asks for a fresh read of view. It runs now, or after the running read.
@(private = "file")
request :: proc(app: ^App, view: Insp_View) {
	ins := &app.insp
	ins.gen[view] += 1
	if ins.running != nil {
		ins.pending += {view}
		return
	}
	start_job(app, view)
}

insp_busy :: proc(app: ^App) -> bool {
	return app.insp.running != nil
}

// After each poll: takes a finished read, then starts the next waiting one.
service_inspector :: proc(app: ^App) {
	ins := &app.insp
	j := ins.running
	if j == nil || !sync.atomic_load(&j.done) {
		return
	}
	thread.join(j.worker)
	thread.destroy(j.worker)
	ins.running = nil
	if ins.open && j.key == ins.key && j.gen == ins.gen[j.view] {
		inspect.destroy(&ins.snaps[j.view])
		ins.snaps[j.view] = j.snap
		j.snap = {}
		ins.taken[j.view] = j.taken_ns
		if j.view == .Files {
			ins.io_ok, ins.io_read, ins.io_write, ins.io_ns = j.io_out_ok, j.io_out_read, j.io_out_write, j.io_out_ns
		}
	}
	inspect.destroy(&j.snap) // a dropped result is zeroed
	free(j)
	if !ins.open {
		ins.pending = {}
		return
	}
	next := ins.view in ins.pending ? ins.view : .Details
	if next not_in ins.pending {
		for v in Insp_View {
			if v in ins.pending {
				next = v
				break
			}
		}
	}
	if next in ins.pending {
		ins.pending -= {next}
		start_job(app, next)
	}
}

@(private = "file")
drop_all :: proc(app: ^App) {
	ins := &app.insp
	for v in Insp_View {
		ins.gen[v] += 1 // a running read's result is dropped when it ends
		inspect.destroy(&ins.snaps[v])
		ins.taken[v], ins.top[v] = 0, 0
	}
	ins.pending = {}
	ins.io_ok = false
}

// i on the selected process.
inspector_open :: proc(app: ^App) {
	i, ok := ptree.selected(&app.tree)
	if !ok {
		return
	}
	ins := &app.insp
	p := &app.tree.procs[i]
	drop_all(app)
	ins.key, ins.name = p.key, ptree.name_of(p)
	ins.open, ins.view = true, .Details
	request(app, .Details)
}

// Closes the inspector and zeroes what it read. A running read is left to finish; its
// result is dropped.
inspector_close :: proc(app: ^App) {
	drop_all(app)
	app.insp.open = false
}

// At quit: a finished read is cleaned up; one that is still running is left (it may be
// stuck in a system call; the process exit ends it).
inspector_quit :: proc(app: ^App) {
	inspector_close(app)
	service_inspector(app)
}

@(private = "file")
show :: proc(app: ^App, view: Insp_View) {
	ins := &app.insp
	ins.view = view
	if ins.taken[view] == 0 && view not_in ins.pending && !(ins.running != nil && ins.running.view == view && ins.running.gen == ins.gen[view]) {
		request(app, view)
	}
}

inspector_key :: proc(app: ^App, ch: c.int) {
	ins := &app.insp
	switch ch {
	case 27:
		if ins.view == .Details {
			inspector_close(app)
		} else {
			ins.view = .Details
		}
	case 'q', 'i':
		inspector_close(app)
	case 'f':
		show(app, .Files)
	case 'n':
		show(app, .Network)
	case 'r':
		request(app, ins.view)
	case 'w':
		ins.wrap = !ins.wrap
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

