// Safety rules for ending a process (K in zmon). No OS calls: the caller reads a fresh
// Info for the target right before acting, and check decides. Tested with synthetic
// values.
package endproc

import "core:strings"

import "../ptree"

PATH_MAX :: 4096

// A fresh reading of one process (sysctl KERN_PROC_PID and proc_pidpath).
Info :: struct {
	found:    bool,
	pid:      i32,
	ppid:     i32,
	start_us: i64,
	zombie:   bool,
	ruid:     u32, // real
	euid:     u32, // effective
	svuid:    u32, // saved
	path_n:   int, // 0 = path could not be read
	path:     [PATH_MAX]u8,
}

path_of :: proc(i: ^Info) -> string {
	return string(i.path[:i.path_n])
}

set_path :: proc(i: ^Info, s: string) {
	i.path_n = copy(i.path[:], s)
}

Verdict :: enum {
	Ok,
	Gone, // no such process, or a zombie
	Reused, // the PID belongs to another process now (other start time)
	System_Pid, // PID 0 or 1
	Self, // zmon itself
	Ancestor, // a process zmon runs under (its shell, terminal, multiplexer)
	Other_User, // any of its real, effective, or saved UIDs is not ours
	Unverified, // its executable path cannot be read
	Protected, // a macOS system process (see protected_path)
}

reason :: proc(v: Verdict) -> string {
	switch v {
	case .Ok:
		return "ok"
	case .Gone:
		return "it has exited"
	case .Reused:
		return "it has exited (its PID is now another process)"
	case .System_Pid:
		return "system process"
	case .Self:
		return "that is zmon itself"
	case .Ancestor:
		return "zmon runs inside it"
	case .Other_User:
		return "another user's process"
	case .Unverified:
		return "cannot read its path"
	case .Protected:
		return "macOS system process"
	}
	return "?"
}

// Whether want (the process the user chose) may be ended: info is a fresh reading of
// want.pid; uid and self are zmon's; ancestors are zmon's ancestors, nearest first.
check :: proc(info: ^Info, want: ptree.Key, uid: u32, self: i32, ancestors: []i32) -> Verdict {
	switch {
	case !info.found || info.pid != want.pid || info.zombie:
		return .Gone
	case info.start_us != want.start_us:
		return .Reused
	case want.pid <= 1:
		return .System_Pid
	case want.pid == self:
		return .Self
	}
	for a in ancestors {
		if a == want.pid {
			return .Ancestor
		}
	}
	switch {
	case info.ruid != uid || info.euid != uid || info.svuid != uid:
		return .Other_User
	case info.path_n == 0:
		return .Unverified
	case protected_path(path_of(info)):
		return .Protected
	}
	return .Ok
}

// macOS system executables: the system volume and Apple's daemon and agent folders. Apple
// apps the user opens (TextEdit, Safari, ...) live in /System/Applications or the App
// cryptex and stay allowed; so do user commands in /bin and /usr/bin.
protected_path :: proc(path: string) -> bool {
	allowed := [?]string{"/System/Applications/", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/"}
	for a in allowed {
		if strings.has_prefix(path, a) {
			return false
		}
	}
	protected := [?]string{"/System/", "/usr/libexec/", "/usr/sbin/", "/usr/lib/", "/sbin/", "/Library/Apple/"}
	for p in protected {
		if strings.has_prefix(path, p) {
			return true
		}
	}
	return false
}
