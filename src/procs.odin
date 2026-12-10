package zmon

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"

import "../endproc"
import "../ptree"

// Live process list. sysctl(KERN_PROC_ALL) lists every process with its PPID and start
// time. CPU time, memory, and the long name come from libproc, which only answers for
// the user's own processes; for the rest they stay ptree.UNKNOWN. Read-only.
foreign import libsystem "system:System"

@(default_calling_convention = "c")
foreign libsystem {
	@(link_name = "sysctl")
	sysctl_raw :: proc(name: [^]c.int, namelen: c.uint, oldp: rawptr, oldlenp: ^c.size_t, newp: rawptr, newlen: c.size_t) -> c.int ---
	proc_pidinfo :: proc(pid: c.int, flavor: c.int, arg: u64, buffer: rawptr, size: c.int) -> c.int ---
	proc_pid_rusage :: proc(pid: c.int, flavor: c.int, buffer: rawptr) -> c.int ---
	mach_timebase_info :: proc(info: ^[2]u32) -> c.int ---
	proc_pidpath :: proc(pid: c.int, buffer: rawptr, size: u32) -> c.int ---
}

CTL_KERN :: 1
KERN_PROC :: 14
KERN_PROC_ALL :: 0
SZOMB :: 5

// struct kinfo_proc (<sys/sysctl.h>), arm64. Offsets checked with offsetof on macOS 26.
KINFO_SIZE :: 648
KI_START_SEC :: 0 // kp_proc.p_starttime.tv_sec, i64
KI_START_USEC :: 8 // .tv_usec, i32
KI_STAT :: 36 // kp_proc.p_stat, i8
KI_PID :: 40 // kp_proc.p_pid, i32
KI_COMM :: 243 // kp_proc.p_comm, [17]u8
KI_PPID :: 560 // kp_eproc.e_ppid, i32
KI_RUID :: 392 // kp_eproc.e_pcred.p_ruid, u32
KI_SVUID :: 396 // kp_eproc.e_pcred.p_svuid, u32
KI_EUID :: 420 // kp_eproc.e_ucred.cr_uid, u32
KERN_PROC_PID :: 1

// struct proc_bsdinfo (<sys/proc_info.h>)
PROC_PIDTBSDINFO :: 3
BSDINFO_SIZE :: 136
BSD_NAME :: 64 // pbi_name, [32]u8
BSD_START_SEC :: 120 // pbi_start_tvsec, u64
BSD_START_USEC :: 128 // pbi_start_tvusec, u64

// struct rusage_info_v6 (<sys/resource.h>), the first with the P-core times. Times are
// in mach absolute time units. Offsets checked with offsetof on macOS 26. Same cost per
// call as v4 (measured).
RUSAGE_INFO_V6 :: 6
RUSAGE_V6_SIZE :: 464
RU_USER :: 16
RU_SYSTEM :: 24
RU_FOOTPRINT :: 72
// ri_diskio_bytesread and ri_diskio_byteswritten: RU_DISK_READ, RU_DISK_WRITTEN (inspector.odin)
RU_RUNNABLE :: 288 // ri_runnable_time: ready to run, on a core or waiting for one
RU_USER_P :: 304 // ri_user_ptime: the part of ri_user_time on performance cores
RU_SYSTEM_P :: 312 // ri_system_ptime

Collector :: struct {
	buf:   [dynamic]u8, // reused sysctl buffer
	numer: u64,
	denom: u64,
	// Long names from the executable path, read once per process: the names of the
	// processes seen in the last collect (names), and of this collect (next). Swapped
	// after each collect, so only live processes are kept.
	names: map[ptree.Key]Long_Name,
	next:  map[ptree.Key]Long_Name,
}

Long_Name :: struct {
	len: u8,
	b:   [ptree.NAME_MAX]u8,
}

COMM_MAX :: 16 // p_comm: a longer name is cut to this
BSD_NAME_MAX :: 31 // pbi_name: a longer name is cut to this

collector_init :: proc(col: ^Collector) {
	tb: [2]u32
	mach_timebase_info(&tb)
	col.numer, col.denom = u64(max(tb[0], 1)), u64(max(tb[1], 1))
}

collector_destroy :: proc(col: ^Collector) {
	delete(col.buf)
	delete(col.names)
	delete(col.next)
}

// A name that may have been cut (exactly COMM_MAX or BSD_NAME_MAX bytes) is replaced by
// the executable's file name when that starts with it, so "Brave Origin Helper (Aperitif
// R" becomes "Brave Origin Helper (Aperitif Renderer)". The path is read once per
// process (PID and start time); an unreadable path or another name keeps the name.
@(private = "file")
full_name :: proc(col: ^Collector, p: ^ptree.Proc) {
	n := int(p.name_len)
	if n != COMM_MAX && n != BSD_NAME_MAX {
		return
	}
	ln, cached := col.names[p.key]
	if !cached {
		ln = {u8(n), p.name}
		path: [endproc.PATH_MAX]u8
		if got := proc_pidpath(c.int(p.key.pid), &path[0], endproc.PATH_MAX); got > 0 {
			full := string(path[:got])
			if i := strings.last_index_byte(full, '/'); i >= 0 {
				full = full[i + 1:]
			}
			if len(full) > n && strings.has_prefix(full, ptree.name(p)) {
				tmp: ptree.Proc
				ptree.set_name(&tmp, full)
				ln = {tmp.name_len, tmp.name}
			}
		}
	}
	col.next[p.key] = ln
	p.name, p.name_len = ln.b, ln.len
}

@(private = "file")
load :: #force_inline proc($T: typeid, b: []u8, off: int) -> T {
	return intrinsics.unaligned_load((^T)(&b[off]))
}

@(private = "file")
cstr :: proc(b: []u8) -> string {
	for ch, i in b {
		if ch == 0 {
			return string(b[:i])
		}
	}
	return string(b)
}

// Fills out with the live processes, zombies left out. False if sysctl fails.
collect :: proc(col: ^Collector, out: ^[dynamic]ptree.Proc) -> bool {
	clear(out)
	mib := [3]c.int{CTL_KERN, KERN_PROC, KERN_PROC_ALL}
	size: c.size_t
	got := false
	for _ in 0 ..< 4 { // the list can grow between the size query and the read
		if sysctl_raw(&mib[0], 3, nil, &size, nil, 0) != 0 {
			return false
		}
		size += size / 8 + 32 * KINFO_SIZE
		resize(&col.buf, int(size))
		if sysctl_raw(&mib[0], 3, raw_data(col.buf), &size, nil, 0) == 0 {
			got = true
			break
		}
		if posix.errno() != .ENOMEM {
			return false
		}
	}
	if !got || size % KINFO_SIZE != 0 {
		return false
	}
	for off := 0; off < int(size); off += KINFO_SIZE {
		k := col.buf[off:off + KINFO_SIZE]
		if load(i8, k, KI_STAT) == SZOMB {
			continue
		}
		sec, usec := load(i64, k, KI_START_SEC), i64(load(i32, k, KI_START_USEC))
		p := ptree.Proc {
			key    = {load(i32, k, KI_PID), sec * 1_000_000 + usec},
			ppid   = load(i32, k, KI_PPID),
			cpu_ns  = ptree.UNKNOWN,
			mem     = ptree.UNKNOWN,
			run_ns  = ptree.UNKNOWN,
			pcpu_ns = ptree.UNKNOWN,
			rd      = ptree.UNKNOWN,
			wr      = ptree.UNKNOWN,
			uid     = load(u32, k, KI_EUID),
		}
		ptree.set_name(&p, cstr(k[KI_COMM:KI_COMM + 17]))
		add_details(col, &p, sec, usec)
		full_name(col, &p)
		append(out, p)
	}
	col.names, col.next = col.next, col.names
	clear(&col.next)
	return true
}

// Long name, CPU time (and its P-core part), memory, runnable time, and disk bytes, only when libproc answers for the same process (same
// start time, so not a new process that reused the PID). A refusal (EPERM) marks the
// process denied, for the ps fallback; an exit race (ESRCH) or a start time mismatch
// does not.
@(private = "file")
add_details :: proc(col: ^Collector, p: ^ptree.Proc, sec, usec: i64) {
	bsd: [BSDINFO_SIZE]u8
	if proc_pidinfo(c.int(p.key.pid), PROC_PIDTBSDINFO, 0, &bsd, BSDINFO_SIZE) != BSDINFO_SIZE {
		p.denied = posix.errno() == .EPERM
		return
	}
	if i64(load(u64, bsd[:], BSD_START_SEC)) != sec || i64(load(u64, bsd[:], BSD_START_USEC)) != usec {
		return
	}
	if long := cstr(bsd[BSD_NAME:BSD_NAME + 32]); long != "" {
		ptree.set_name(p, long)
	}
	ru: [RUSAGE_V6_SIZE]u8
	if proc_pid_rusage(c.int(p.key.pid), RUSAGE_INFO_V6, &ru) != 0 {
		p.denied = posix.errno() == .EPERM
		return
	}
	p.read_ns = i64(time.tick_now()._nsec)
	to_ns :: proc(col: ^Collector, ticks: u64) -> i64 {
		return i64(ticks / col.denom * col.numer + ticks % col.denom * col.numer / col.denom)
	}
	p.cpu_ns = to_ns(col, load(u64, ru[:], RU_USER) + load(u64, ru[:], RU_SYSTEM))
	p.run_ns = to_ns(col, load(u64, ru[:], RU_RUNNABLE))
	p.pcpu_ns = to_ns(col, load(u64, ru[:], RU_USER_P) + load(u64, ru[:], RU_SYSTEM_P))
	p.mem = i64(load(u64, ru[:], RU_FOOTPRINT))
	p.rd = i64(load(u64, ru[:], RU_DISK_READ))
	p.wr = i64(load(u64, ru[:], RU_DISK_WRITTEN))
}

// A fresh reading of one process for the end-process checks and the inspector:
// sysctl(KERN_PROC_PID) for its identity, state, and UIDs, and proc_pidpath for its
// executable (empty when it cannot be read, as for PID 0).
read_proc_info :: proc(pid: i32, info: ^endproc.Info) {
	info^ = {}
	if pid < 0 {
		return
	}
	mib := [4]c.int{CTL_KERN, KERN_PROC, KERN_PROC_PID, c.int(pid)}
	k: [KINFO_SIZE]u8
	size := c.size_t(KINFO_SIZE)
	if sysctl_raw(&mib[0], 4, &k[0], &size, nil, 0) != 0 || size != KINFO_SIZE {
		return // no such process: size 0
	}
	info.found = true
	info.pid = load(i32, k[:], KI_PID)
	info.ppid = load(i32, k[:], KI_PPID)
	info.start_us = load(i64, k[:], KI_START_SEC) * 1_000_000 + i64(load(i32, k[:], KI_START_USEC))
	info.zombie = load(i8, k[:], KI_STAT) == SZOMB
	info.ruid = load(u32, k[:], KI_RUID)
	info.svuid = load(u32, k[:], KI_SVUID)
	info.euid = load(u32, k[:], KI_EUID)
	if n := proc_pidpath(c.int(pid), &info.path[0], endproc.PATH_MAX); n > 0 {
		info.path_n = int(n)
	}
}

// User names by UID, looked up once each (getpwuid_r, no subprocess) and kept for the
// run; a UID with no name shows as its number. Bounded by the UIDs seen.
User_Names :: struct {
	names: map[u32]string,
}

user_name :: proc(u: ^User_Names, uid: u32) -> string {
	if n, ok := u.names[uid]; ok {
		return n
	}
	pw: posix.passwd
	res: ^posix.passwd
	buf: [1024]u8
	name: string
	if posix.getpwuid_r(posix.uid_t(uid), &pw, &buf[0], len(buf), &res) == .NONE && res != nil && pw.pw_name != nil && len(pw.pw_name) > 0 {
		name = strings.clone(string(pw.pw_name))
	} else {
		name = fmt.aprintf("%d", uid)
	}
	u.names[uid] = name
	return name
}

user_names_destroy :: proc(u: ^User_Names) {
	for _, n in u.names {
		delete(n)
	}
	delete(u.names)
}
