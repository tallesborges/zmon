package zmon

import "core:c"
import "core:strings"
import "core:sys/posix"

import "../fallback"
import "../ptree"

// Child processes that never block the UI: posix_spawn with stdout on a non-blocking
// pipe, read and reaped from the main loop. A child gets its own process group (terminal
// signals do not reach it), default signal handling, an empty signal mask, and only fds
// 0-2 (stdin and stderr are /dev/null). Used by the ps fallback query (at most one at a
// time, killed after fallback.TIMEOUT_NS, run with LC_ALL=C so `time` uses a "."
// decimal) and by the app helper (see endproc.odin).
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

Child :: struct {
	pid:      posix.pid_t, // 0 = not running
	fd:       posix.FD, // read end; -1 once closed
	out:      [dynamic]u8,
	start_ns: i64,
	too_big:  bool,
}

child_active :: proc(ch: ^Child) -> bool {
	return ch.pid > 0
}

// Starts argv (argv[0] is the absolute path) with envp. False if the spawn failed.
child_spawn :: proc(ch: ^Child, argv: []cstring, envp: []cstring, now_ns: i64) -> bool {
	assert(!child_active(ch))
	clear(&ch.out)
	ch.too_big = false
	ch.start_ns = now_ns
	av := make([]cstring, len(argv) + 1, context.temp_allocator)
	copy(av, argv)
	ev := make([]cstring, len(envp) + 1, context.temp_allocator)
	copy(ev, envp)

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
	err := posix.posix_spawn(&pid, av[0], &fa, &attr, raw_data(av), raw_data(ev))
	posix.close(fds[1])
	if err != .NONE {
		posix.close(fds[0])
		return false
	}
	ch.pid, ch.fd = pid, fds[0]
	return true
}

Child_Exit :: struct {
	done:   bool, // the child has exited and was reaped
	normal: bool, // it exited (not killed by a signal) and its output fit
	code:   int,
}

// Reads what is ready, then reaps the child if it has exited. Never blocks.
child_step :: proc(ch: ^Child) -> Child_Exit {
	if !child_active(ch) {
		return {}
	}
	for ch.fd >= 0 {
		buf: [4096]u8
		n := posix.read(ch.fd, &buf[0], len(buf))
		if n > 0 {
			if len(ch.out) + int(n) > fallback.OUTPUT_MAX {
				ch.too_big = true
			} else {
				append(&ch.out, ..buf[:n])
			}
			continue
		}
		if n < 0 && (posix.errno() == .EAGAIN || posix.errno() == .EINTR) {
			break
		}
		posix.close(ch.fd) // EOF or a read error
		ch.fd = -1
	}
	status: c.int
	r := posix.waitpid(ch.pid, &status, {.NOHANG})
	if r == 0 {
		return {}
	}
	ch.pid = 0
	if ch.fd >= 0 {
		posix.close(ch.fd)
		ch.fd = -1
	}
	if r < 0 || ch.too_big || !posix.WIFEXITED(status) {
		return {done = true}
	}
	return {true, true, int(posix.WEXITSTATUS(status))}
}

// Kills a running child and reaps it (quick after SIGKILL). Only our own child, by its
// PID, never a process group.
child_kill :: proc(ch: ^Child) {
	if !child_active(ch) {
		return
	}
	posix.kill(ch.pid, .SIGKILL)
	status: c.int
	for posix.waitpid(ch.pid, &status, {}) < 0 && posix.errno() == .EINTR {
	}
	ch.pid = 0
	if ch.fd >= 0 {
		posix.close(ch.fd)
		ch.fd = -1
	}
}

child_destroy :: proc(ch: ^Child) {
	child_kill(ch)
	delete(ch.out)
}

Ps_Query :: struct {
	using child: Child,
	bin:         string, // PS_BIN, or ZMON_PS_BIN (test hook)
	keys:        [dynamic]ptree.Key, // what the running query asked for
}

Ps_Result :: enum {
	Running,
	Ok, // exit 0: out holds the rows
	Empty, // exit 1 with no output: none of the asked PIDs exists any more
	Failed,
}

ps_active :: proc(q: ^Ps_Query) -> bool {
	return child_active(&q.child)
}

// Starts a query for keys. False if the spawn failed (a failed query, not a crash).
ps_start :: proc(q: ^Ps_Query, keys: []ptree.Key, now_ns: i64) -> bool {
	clear(&q.keys)
	append(&q.keys, ..keys)
	b := strings.builder_make(context.temp_allocator)
	for k, i in keys {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_int(&b, int(k.pid))
	}
	bin := strings.clone_to_cstring(q.bin, context.temp_allocator)
	return child_spawn(&q.child, {bin, "-o", "pid=,rss=,time=", "-p", strings.to_cstring(&b)}, {"LC_ALL=C"}, now_ns)
}

ps_step :: proc(q: ^Ps_Query) -> Ps_Result {
	e := child_step(&q.child)
	switch {
	case !e.done:
		return .Running
	case !e.normal:
		return .Failed
	case e.code == 0:
		return .Ok
	case e.code == 1 && len(q.out) == 0:
		return .Empty
	}
	return .Failed
}

ps_kill :: proc(q: ^Ps_Query) {
	child_kill(&q.child)
}

ps_destroy :: proc(q: ^Ps_Query) {
	child_destroy(&q.child)
	delete(q.keys)
}
