package zmon

import "core:c"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

import nc "../curses"
import "../endproc"
import "../ptree"

// Ending one process with K (live list and tree). Flow, each step its own key press:
//
//   K -> checks -> "Quit app ...? y/N" (a macOS app: a normal Quit, it may ask to save)
//                or "Send SIGTERM to ...? y/N" (any other process)
//   K again on the same process while it still runs -> "f force quit · r ask again"
//     -> f -> "FORCE QUIT ...? Unsaved data will be lost. y/N" -> SIGKILL
//
// Only y confirms; any other key cancels. Nothing escalates by itself. The target is a
// ptree.Key (PID + start time), checked again (endproc.check) right before each signal
// or quit request. Signals go to that one PID only: never a process group, never its
// children. No sudo.
//
// Whether a process is an app needs AppKit (NSRunningApplication). zmon does not load
// AppKit itself: it runs its own executable as a short helper ("--app-helper"), with
// stderr on /dev/null and without blocking the UI.

APP_HELPER_FLAG :: "--app-helper"
HELPER_OK :: 0 // probe: it is an app; quit: the request was sent
HELPER_NOT_APP :: 10
HELPER_REFUSED :: 11 // the target failed endproc.check in the helper
HELPER_DECLINED :: 12 // terminate returned NO
HELPER_NO_APPKIT :: 13
HELPER_PROBE_TIMEOUT_NS :: 3 * SEC_NS
HELPER_QUIT_TIMEOUT_NS :: 5 * SEC_NS
NOTICE_NS :: 6 * SEC_NS
SENT_NOTICE_NS :: 10 * SEC_NS

@(private = "file")
SEC_NS :: i64(1_000_000_000)

End_Stage :: enum {
	None,
	Checking, // the helper is checking whether it is an app
	Confirm,
	Requesting, // the helper is sending the app a quit request
	Choose, // a graceful request was sent and it still runs
	Confirm_Force,
}

End_Method :: enum {
	Term, // SIGTERM
	App, // NSRunningApplication terminate: the app's normal Quit
}

End_State :: struct {
	stage:        End_Stage,
	key:          ptree.Key,
	name:         ptree.Name,
	method:       End_Method,
	kids:         int,
	helper:       Child,
	self_path:    string, // zmon's executable, for the helper
	// The last graceful request (SIGTERM or app quit), for the force step.
	sent:         bool,
	sent_key:     ptree.Key,
	sent_name:    ptree.Name,
	sent_method:  End_Method,
	sent_ns:      i64,
	forced:       bool,
	notice:       [256]u8,
	notice_n:     int,
	notice_attr:  c.int,
	notice_until: i64,
}

// zmon's ancestors, nearest first (its shell, terminal, multiplexer, ...): ending one
// would end zmon's own session.
self_ancestors :: proc(out: []i32) -> []i32 {
	n := 0
	info: endproc.Info
	pid := i32(posix.getppid())
	for pid > 1 && n < len(out) {
		out[n] = pid
		n += 1
		read_proc_info(pid, &info)
		if !info.found || info.ppid == pid {
			break
		}
		pid = info.ppid
	}
	return out[:n]
}

// The checks for want, on a fresh reading, right now.
validate :: proc(want: ptree.Key) -> endproc.Verdict {
	info: endproc.Info
	read_proc_info(want.pid, &info)
	buf: [64]i32
	return endproc.check(&info, want, u32(posix.getuid()), i32(posix.getpid()), self_ancestors(buf[:]))
}

// --- the helper: zmon --app-helper probe|quit PID START_US -------------------------

NS_ACTIVATION_PROHIBITED :: 2 // background-only: not an app the user quits

app_helper_main :: proc(args: []string) -> int {
	if len(args) != 3 || (args[0] != "probe" && args[0] != "quit") {
		return 2
	}
	pid, ok1 := strconv.parse_i64(args[1])
	start, ok2 := strconv.parse_i64(args[2])
	if !ok1 || !ok2 || pid <= 1 || pid > i64(max(i32)) {
		return 2
	}
	want := ptree.Key{i32(pid), start}
	if validate(want) != .Ok {
		return HELPER_REFUSED
	}
	// AppKit is loaded only here. The Objective-C runtime calls come from it with dlsym
	// (zmon itself does not link libobjc), each objc_msgSend cast to its message's
	// exact signature.
	kit := posix.dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", {.NOW})
	if kit == nil {
		return HELPER_NO_APPKIT
	}
	look_up := cast(proc "c" (name: cstring) -> rawptr)posix.dlsym(kit, "objc_lookUpClass")
	sel_of := cast(proc "c" (name: cstring) -> rawptr)posix.dlsym(kit, "sel_registerName")
	pool_push := cast(proc "c" () -> rawptr)posix.dlsym(kit, "objc_autoreleasePoolPush")
	pool_pop := cast(proc "c" (pool: rawptr))posix.dlsym(kit, "objc_autoreleasePoolPop")
	msg := posix.dlsym(kit, "objc_msgSend")
	if look_up == nil || sel_of == nil || pool_push == nil || pool_pop == nil || msg == nil {
		return HELPER_NO_APPKIT
	}
	send_pid := cast(proc "c" (obj, sel: rawptr, pid: c.int) -> rawptr)msg
	send_int := cast(proc "c" (obj, sel: rawptr) -> int)msg
	send_bool := cast(proc "c" (obj, sel: rawptr) -> c.bool)msg
	pool := pool_push()
	defer pool_pop(pool)
	cls := look_up("NSRunningApplication")
	if cls == nil {
		return HELPER_NO_APPKIT
	}
	app := send_pid(cls, sel_of("runningApplicationWithProcessIdentifier:"), c.int(pid))
	if app == nil || send_int(app, sel_of("activationPolicy")) == NS_ACTIVATION_PROHIBITED {
		return HELPER_NOT_APP
	}
	if args[0] == "probe" {
		return HELPER_OK
	}
	if validate(want) != .Ok { // again, as close to the request as possible
		return HELPER_REFUSED
	}
	return send_bool(app, sel_of("terminate")) ? HELPER_OK : HELPER_DECLINED
}

// --- the UI -------------------------------------------------------------------------

end_init :: proc(app: ^App) {
	e := &app.end
	e.helper.fd = -1
	buf: [endproc.PATH_MAX]u8
	if n := proc_pidpath(c.int(posix.getpid()), &buf[0], len(buf)); n > 0 {
		e.self_path = strings.clone(string(buf[:n]))
	}
}

end_destroy :: proc(app: ^App) {
	child_destroy(&app.end.helper)
	delete(app.end.self_path)
}

@(private = "file")
notice :: proc(app: ^App, attr: c.int, dur_ns: i64, format: string, args: ..any) {
	e := &app.end
	e.notice_n = len(fmt.bprintf(e.notice[:], format, ..args))
	e.notice_attr = attr
	e.notice_until = mono_ns(app) + dur_ns
}

@(private = "file")
target :: proc(e: ^End_State) -> string {
	return fmt.tprintf("\"%s\" (pid %d)", ptree.name_str(&e.name), e.key.pid)
}

@(private = "file")
refused :: proc(app: ^App, v: endproc.Verdict) {
	e := &app.end
	e.stage = .None
	attr := attr_of(app, .Warn)
	if v == .Gone || v == .Reused {
		notice(app, nc.A_DIM, NOTICE_NS, "%s: %s; nothing sent", target(e), endproc.reason(v))
		return
	}
	notice(app, attr, NOTICE_NS, "refused: %s: %s", target(e), endproc.reason(v))
}

@(private = "file")
cancelled :: proc(app: ^App) {
	app.end.stage = .None
	notice(app, nc.A_DIM, NOTICE_NS, "cancelled: nothing sent to %s", target(&app.end))
}

@(private = "file")
spawn_helper :: proc(app: ^App, mode: cstring) -> bool {
	e := &app.end
	if e.self_path == "" {
		return false
	}
	path := strings.clone_to_cstring(e.self_path, context.temp_allocator)
	pid := fmt.ctprintf("%d", e.key.pid)
	start := fmt.ctprintf("%d", e.key.start_us)
	return child_spawn(&e.helper, {path, APP_HELPER_FLAG, mode, pid, start}, {}, mono_ns(app))
}

// K on the selected process.
end_begin :: proc(app: ^App) {
	e := &app.end
	t := &app.tree
	i, ok := ptree.selected(t)
	if !ok {
		return
	}
	p := &t.procs[i]
	e.key, e.name, e.kids = p.key, ptree.name_of(p), ptree.kid_count(t, i)
	if v := validate(e.key); v != .Ok {
		refused(app, v)
		return
	}
	if e.sent && e.sent_key == e.key {
		e.method = e.sent_method
		e.stage = .Choose
		return
	}
	if !spawn_helper(app, "probe") {
		notice(app, attr_of(app, .Warn), NOTICE_NS, "could not check whether %s is an app; nothing sent", target(e))
		return
	}
	e.stage = .Checking
}

@(private = "file")
mark_sent :: proc(app: ^App, method: End_Method) {
	e := &app.end
	e.sent, e.sent_key, e.sent_name, e.sent_method = true, e.key, e.name, method
	e.sent_ns, e.forced = mono_ns(app), false
}

@(private = "file")
graceful :: proc(app: ^App) {
	e := &app.end
	if v := validate(e.key); v != .Ok {
		refused(app, v)
		return
	}
	switch e.method {
	case .App:
		if !spawn_helper(app, "quit") {
			notice(app, attr_of(app, .Warn), NOTICE_NS, "could not ask %s to quit; nothing sent", target(e))
			e.stage = .None
			return
		}
		e.stage = .Requesting
	case .Term:
		e.stage = .None
		assert(e.key.pid > 1)
		if posix.kill(posix.pid_t(e.key.pid), .SIGTERM) != .OK {
			notice(app, attr_of(app, .Warn), NOTICE_NS, "SIGTERM to %s failed: %s", target(e), posix.strerror())
			return
		}
		mark_sent(app, .Term)
		notice(app, 0, SENT_NOTICE_NS, "SIGTERM sent to %s %s K again if it keeps running", target(e), app.g.dot)
	}
}

@(private = "file")
force :: proc(app: ^App) {
	e := &app.end
	e.stage = .None
	if v := validate(e.key); v != .Ok {
		refused(app, v)
		return
	}
	assert(e.key.pid > 1)
	if posix.kill(posix.pid_t(e.key.pid), .SIGKILL) != .OK {
		notice(app, attr_of(app, .Warn), NOTICE_NS, "force quit of %s failed: %s", target(e), posix.strerror())
		return
	}
	e.forced = true
	notice(app, attr_of(app, .Hot), SENT_NOTICE_NS, "force quit sent to %s", target(e))
}

// Keys while a step is open. Only y confirms; everything else cancels.
end_key :: proc(app: ^App, ch: c.int) {
	e := &app.end
	switch e.stage {
	case .None:
	case .Checking:
		child_kill(&e.helper)
		cancelled(app)
	case .Confirm:
		if ch == 'y' || ch == 'Y' {
			graceful(app)
		} else {
			cancelled(app)
		}
	case .Requesting: // the request may already be on its way: wait for the helper
	case .Choose:
		switch ch {
		case 'f', 'F':
			e.stage = .Confirm_Force
		case 'r', 'R':
			e.stage = .Confirm
		case:
			cancelled(app)
		}
	case .Confirm_Force:
		if ch == 'y' || ch == 'Y' {
			force(app)
		} else {
			cancelled(app)
		}
	}
}

// After each poll: the helper's result, and its timeout.
service_end :: proc(app: ^App) {
	e := &app.end
	if !child_active(&e.helper) {
		return
	}
	r := child_step(&e.helper)
	if !r.done {
		limit := e.stage == .Requesting ? HELPER_QUIT_TIMEOUT_NS : HELPER_PROBE_TIMEOUT_NS
		if mono_ns(app) - e.helper.start_ns <= limit {
			return
		}
		child_kill(&e.helper)
		r = {done = true}
	}
	code := r.normal ? r.code : -1
	#partial switch e.stage {
	case .Checking:
		switch code {
		case HELPER_OK:
			e.method, e.stage = .App, .Confirm
		case HELPER_NOT_APP:
			e.method, e.stage = .Term, .Confirm
		case HELPER_REFUSED:
			refused(app, validate(e.key))
		case:
			e.stage = .None
			notice(app, attr_of(app, .Warn), NOTICE_NS, "could not check whether %s is an app; nothing sent", target(e))
		}
	case .Requesting:
		e.stage = .None
		switch code {
		case HELPER_OK:
			mark_sent(app, .App)
			notice(app, 0, SENT_NOTICE_NS, "quit requested: %s; it may ask to save %s K again if it keeps running", target(e), app.g.dot)
		case HELPER_NOT_APP:
			notice(app, attr_of(app, .Warn), NOTICE_NS, "%s is no longer an app; nothing sent", target(e))
		case HELPER_REFUSED:
			refused(app, validate(e.key))
		case HELPER_DECLINED:
			mark_sent(app, .App)
			notice(app, attr_of(app, .Warn), SENT_NOTICE_NS, "%s did not take the quit request %s K again to force quit", target(e), app.g.dot)
		case:
			mark_sent(app, .App) // it may have been sent
			notice(app, attr_of(app, .Warn), SENT_NOTICE_NS, "no answer from the quit request to %s %s K again if it keeps running", target(e), app.g.dot)
		}
	}
}

// After each sample: the target or the last request's process has exited.
end_after_sample :: proc(app: ^App) {
	e := &app.end
	_, alive := ptree.find(&app.tree, e.key)
	if e.stage != .None && !alive {
		child_kill(&e.helper)
		e.stage = .None
		notice(app, 0, NOTICE_NS, "%s has exited", target(e))
	}
	if e.sent {
		if _, ok := ptree.find(&app.tree, e.sent_key); !ok {
			e.sent = false
			name := e.sent_name
			notice(app, 0, NOTICE_NS, "\"%s\" (pid %d) %s", ptree.name_str(&name), e.sent_key.pid, e.forced ? "was force quit" : "has exited")
		}
	}
}

end_active :: proc(app: ^App) -> bool {
	return app.end.stage != .None || child_active(&app.end.helper)
}

// The footer while a step is open, or a recent notice. False when there is neither.
draw_end_footer :: proc(app: ^App, y, cols: int) -> bool {
	e := &app.end
	text: string
	attr := nc.A_BOLD | attr_of(app, .Warn)
	switch e.stage {
	case .None:
		if e.notice_n == 0 || mono_ns(app) > e.notice_until {
			return false
		}
		put(app, y, 0, string(e.notice[:e.notice_n]), cols, e.notice_attr)
		return true
	case .Checking:
		text, attr = fmt.tprintf("checking %s...", target(e)), nc.A_DIM
	case .Confirm:
		kids := ""
		if e.kids > 0 {
			kids = fmt.tprintf(" %s only this process, not its %d %s", app.g.dot, e.kids, e.kids == 1 ? "child" : "children")
		}
		if e.method == .App {
			text = fmt.tprintf("Quit app %s? It may ask to save. y/N%s", target(e), kids)
		} else {
			text = fmt.tprintf("Send SIGTERM to %s? y/N%s", target(e), kids)
		}
	case .Requesting:
		text, attr = fmt.tprintf("asking %s to quit...", target(e)), nc.A_DIM
	case .Choose:
		ago := time.Duration(mono_ns(app) - e.sent_ns)
		text = fmt.tprintf("%s still running (%s %.0fs ago): f force quit %s r ask again %s other key cancels", target(e), e.sent_method == .App ? "quit asked" : "SIGTERM sent", time.duration_seconds(ago), app.g.dot, app.g.dot)
	case .Confirm_Force:
		text = fmt.tprintf("FORCE QUIT %s? Unsaved data will be lost. y/N", target(e))
		attr = nc.A_BOLD | attr_of(app, .Hot)
	}
	put(app, y, 0, text, cols, attr)
	return true
}
