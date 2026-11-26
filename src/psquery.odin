package zmon

import "core:c"
import "core:strings"
import "core:sys/posix"

import "../fallback"
import "../ptree"

// Runs the ps fallback query without blocking the UI: posix_spawn with stdout on a
// non-blocking pipe that the main poll() watches. At most one query runs at a time; it
// is killed after fallback.TIMEOUT_NS. The child gets its own process group (terminal
// signals do not reach it), default signal handling, an empty signal mask, only fds
// 0-2 (stdin and stderr are /dev/null), and LC_ALL=C so `time` uses a "." decimal.
foreign import libsystem_spawn "system:System"

@(default_calling_convention = "c")
foreign libsystem_spawn {
	posix_spawn_file_actions_init :: proc(fa: ^rawptr) -> c.int ---
	posix_spawn_file_actions_destroy :: proc(fa: ^rawptr) -> c.int ---
	posix_spawn_file_actions_adddup2 :: proc(fa: ^rawptr, fd, newfd: c.int) -> c.int ---
	posix_spawn_file_actions_addopen :: proc(fa: ^rawptr, fd: c.int, path: cstring, oflag: c.int, mode: posix.mode_t) -> c.int ---
	posix_spawnattr_init :: proc(attr: ^rawptr) -> c.int ---
	posix_spawnattr_destroy :: proc(attr: ^rawptr) -> c.int ---
	posix_spawnattr_setflags :: proc(attr: ^rawptr, flags: c.short) -> c.int ---
	posix_spawnattr_setpgroup :: proc(attr: ^rawptr, pgroup: posix.pid_t) -> c.int ---
	posix_spawnattr_setsigmask :: proc(attr: ^rawptr, mask: ^posix.sigset_t) -> c.int ---
	posix_spawnattr_setsigdefault :: proc(attr: ^rawptr, mask: ^posix.sigset_t) -> c.int ---
}

POSIX_SPAWN_SETPGROUP :: 0x0002
POSIX_SPAWN_SETSIGDEF :: 0x0004
POSIX_SPAWN_SETSIGMASK :: 0x0008
POSIX_SPAWN_CLOEXEC_DEFAULT :: 0x4000
O_RDONLY :: 0x0000
O_WRONLY :: 0x0001

PS_BIN :: "/bin/ps"

Ps_Query :: struct {
	bin:      string, // PS_BIN, or ZMON_PS_BIN (test hook)
	pid:      posix.pid_t, // 0 = no query running
	fd:       posix.FD, // read end; -1 once closed
	out:      [dynamic]u8,
	keys:     [dynamic]ptree.Key, // what the running query asked for
	start_ns: i64,
	too_big:  bool,
}

Ps_Result :: enum {
	Running,
	Ok, // exit 0: out holds the rows
	Empty, // exit 1 with no output: none of the asked PIDs exists any more
	Failed,
}

ps_active :: proc(q: ^Ps_Query) -> bool {
	return q.pid > 0
}

// Starts a query for keys. False if the spawn failed (a failed query, not a crash).
ps_start :: proc(q: ^Ps_Query, keys: []ptree.Key, now_ns: i64) -> bool {
	assert(!ps_active(q))
	clear(&q.out)
	clear(&q.keys)
	append(&q.keys, ..keys)
	q.too_big = false
	q.start_ns = now_ns

	b := strings.builder_make(context.temp_allocator)
	for k, i in keys {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_int(&b, int(k.pid))
	}
	bin := strings.clone_to_cstring(q.bin, context.temp_allocator)
	argv := [?]cstring{bin, "-o", "pid=,rss=,time=", "-p", strings.to_cstring(&b), nil}
	envp := [?]cstring{"LC_ALL=C", nil}

	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		return false
	}
	posix.fcntl(fds[0], .SETFL, posix.O_Flags{.NONBLOCK})
	posix.fcntl(fds[0], .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(fds[1], .SETFD, posix.FD_CLOEXEC)

	fa, attr: rawptr
	posix_spawn_file_actions_init(&fa)
	defer posix_spawn_file_actions_destroy(&fa)
	posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, {})
	posix_spawn_file_actions_adddup2(&fa, c.int(fds[1]), 1)
	posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, {})
	posix_spawnattr_init(&attr)
	defer posix_spawnattr_destroy(&attr)
	posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)
	posix_spawnattr_setpgroup(&attr, 0)
	empty, defaults: posix.sigset_t
	posix.sigemptyset(&empty)
	posix_spawnattr_setsigmask(&attr, &empty)
	posix.sigemptyset(&defaults)
	for sig in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGPIPE, .SIGCHLD, posix.Signal(posix.SIGWINCH)}) {
		posix.sigaddset(&defaults, sig)
	}
	posix_spawnattr_setsigdefault(&attr, &defaults)

	pid: posix.pid_t
	err := posix.posix_spawn(&pid, bin, &fa, &attr, raw_data(argv[:]), raw_data(envp[:]))
	posix.close(fds[1])
	if err != .NONE {
		posix.close(fds[0])
		return false
	}
	q.pid, q.fd = pid, fds[0]
	return true
}

// Reads what is ready, then reaps the child if it has exited. Never blocks.
ps_step :: proc(q: ^Ps_Query) -> Ps_Result {
	if !ps_active(q) {
		return .Running
	}
	for q.fd >= 0 {
		buf: [4096]u8
		n := posix.read(q.fd, &buf[0], len(buf))
		if n > 0 {
			if len(q.out) + int(n) > fallback.OUTPUT_MAX {
				q.too_big = true
			} else {
				append(&q.out, ..buf[:n])
			}
			continue
		}
		if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) {
			break
		}
		posix.close(q.fd) // EOF or a read error
		q.fd = -1
	}
	status: c.int
	r := posix.waitpid(q.pid, &status, {.NOHANG})
	if r == 0 {
		return .Running
	}
	q.pid = 0
	if q.fd >= 0 {
		posix.close(q.fd)
		q.fd = -1
	}
	switch {
	case r < 0 || q.too_big || !posix.WIFEXITED(status):
		return .Failed
	case posix.WEXITSTATUS(status) == 0:
		return .Ok
	case posix.WEXITSTATUS(status) == 1 && len(q.out) == 0:
		return .Empty
	}
	return .Failed
}

// Kills a running query and reaps it (quick after SIGKILL).
ps_kill :: proc(q: ^Ps_Query) {
	if !ps_active(q) {
		return
	}
	posix.kill(q.pid, .SIGKILL)
	status: c.int
	for posix.waitpid(q.pid, &status, {}) < 0 && posix.errno() == .EINTR {
	}
	q.pid = 0
	if q.fd >= 0 {
		posix.close(q.fd)
		q.fd = -1
	}
}

ps_destroy :: proc(q: ^Ps_Query) {
	ps_kill(q)
	delete(q.out)
	delete(q.keys)
}
