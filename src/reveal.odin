package zmon

import "core:os"
import "core:strings"
import "core:sys/posix"

// Reveal in Finder: `open -R PATH` selects one file or folder in a Finder window; it
// does not open or run it. Only a real entry is a target (a file row, or a folder row),
// never a summary row, and only when it is still what was read: just before running
// open, lstat on the path must find the same kind of entry (not a symlink) with the
// same device and inode. open runs as a child that never blocks the UI; one at a time.
// ZMON_REVEAL_BIN (an absolute path) replaces /usr/bin/open, for tests.

REVEAL_BIN :: "/usr/bin/open"
REVEAL_TIMEOUT_NS :: 10_000_000_000

Reveal_Kind :: enum u8 {
	File,
	Folder,
}

reveal_bin :: proc() -> string {
	if b := os.get_env("ZMON_REVEAL_BIN", context.temp_allocator); strings.has_prefix(b, "/") {
		return b
	}
	return REVEAL_BIN
}

// Checks path against what was read (dev and ino 0: not known, the kind only) and, if it
// still matches, starts open -R. Says what happened in the footer.
reveal :: proc(app: ^App, path: string, kind: Reveal_Kind, dev, ino: u64) {
	if child_active(&app.reveal) {
		disk_note(app, "Finder is still busy with the last one")
		return
	}
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK {
		disk_note(app, posix.errno() == .ENOENT ? "it is gone: not revealed" : "it could not be checked: not revealed")
		return
	}
	switch {
	case posix.S_ISLNK(st.st_mode):
		disk_note(app, "it is a symlink now: not revealed")
		return
	case kind == .File && !posix.S_ISREG(st.st_mode), kind == .Folder && !posix.S_ISDIR(st.st_mode):
		disk_note(app, "it is another kind of entry now: not revealed")
		return
	case ino != 0 && (u64(st.st_dev) != dev || u64(st.st_ino) != ino):
		disk_note(app, "it was replaced since it was read: not revealed")
		return
	}
	bin := reveal_bin()
	env := make([dynamic]cstring, context.temp_allocator)
	for k in ([]string{"HOME", "USER", "LOGNAME", "TMPDIR"}) {
		if v := os.get_env(k, context.temp_allocator); v != "" {
			append(&env, strings.clone_to_cstring(strings.concatenate({k, "=", v}, context.temp_allocator), context.temp_allocator))
		}
	}
	argv := []cstring{strings.clone_to_cstring(bin, context.temp_allocator), "-R", strings.clone_to_cstring(path, context.temp_allocator)}
	if !child_spawn(&app.reveal, argv, env[:], mono_ns(app)) {
		disk_note(app, "Finder could not be asked: open did not start")
		return
	}
	disk_note(app, kind == .File ? "file shown in Finder (selected, not opened)" : "folder shown in Finder (selected, not opened)", good = true)
}

// After every poll: reaps the open child; a failure or a timeout replaces the note.
service_reveal :: proc(app: ^App) {
	ch := &app.reveal
	if !child_active(ch) {
		return
	}
	if mono_ns(app) - ch.start_ns > REVEAL_TIMEOUT_NS {
		child_kill(ch)
		disk_note(app, "Finder did not answer")
		return
	}
	if ex := child_step(ch); ex.done && (!ex.normal || ex.code != 0) {
		disk_note(app, "Finder could not show it")
	}
}
