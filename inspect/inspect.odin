// Process inspector model: bounded, sanitized text for one process's details and open
// files. No OS calls, so it is tested with synthetic input. The caller reads the OS and
// adds lines; this package caps the size, cleans the text for the terminal, parses
// KERN_PROCARGS2 output (arguments only, never the environment that follows them), and
// decides whether a snapshot still belongs to the inspected process.
package inspect

import "core:fmt"
import "core:mem"
import "core:unicode/utf8"

import "../ptree"

MAX_ARGS :: 64 // arguments shown; the count says how many there are
ARG_MAX_BYTES :: 1024 // per argument, after cleaning
MAX_FDS :: 1024 // file descriptors listed
SNAP_MAX_BYTES :: 256 << 10 // text of one snapshot

Kind :: enum u8 {
	Normal,
	Dim,
	Warn,
	Bold,
}

// Text in Snap.text.
Str :: struct {
	start, n: int,
}

Arg :: struct {
	v:     Str,
	runes: int, // of the whole argument, before any cut
	cut:   bool, // only its first ARG_MAX_BYTES bytes were kept
}

Fd_Row :: struct {
	fd:        i32,
	kind:      u32, // PROX_FDTYPE_*
	openflags: u32,
	has_mode:  bool,
	name:      Str, // files only
	name_ok:   bool, // false: a file whose path could not be read
}

Io_State :: enum u8 {
	Unread, // disk counters could not be read
	First, // the first reading: r again to measure
	Measured,
}

// One view's snapshot of one process. Text values from the process (paths, arguments)
// are cleaned for the terminal on the way in (see clean). reset zeroes the text before
// reuse, so old command lines and paths do not stay in memory.
Snap :: struct {
	text:       [dynamic]u8,
	truncated:  bool, // SNAP_MAX_BYTES was hit
	id:         Identity, // .Exited or .Reused: nothing else was read
	msg:        Str, // the view's message when it has no rows: denied, no open files, ...
	msg_kind:   Kind,
	// details
	path:       Str,
	path_ok:    bool,
	argc:       int,
	args:       [dynamic]Arg,
	args_msg:   Str, // when the arguments could not be read
	cwd:        Str,
	cwd_ok:     bool,
	ppid:       i32,
	euid:       u32,
	task_ok:    bool,
	threads:    i32,
	running:    i32,
	cpu_user:   i64, // ns
	cpu_sys:    i64,
	task_msg:   Str, // why threads and CPU time are unavailable
	cpu_ps:     bool, // the CPU time below comes from the ps fallback
	cpu_ps_ns:  i64,
	cpu_ps_age: f64, // seconds
	// files
	fds:        [dynamic]Fd_Row,
	nfds:       int, // -1: could not list
	capped:     bool, // the list hit MAX_FDS
	io:         Io_State,
	io_read:    u64, // bytes since the previous files snapshot
	io_write:   u64,
	io_secs:    f64,
	// network
	socks:      [dynamic]Socket,
	counts:     Net_Counts,
	net_ok:     bool,
}

reset :: proc(s: ^Snap) {
	mem.zero_slice(s.text[:])
	clear(&s.text)
	clear(&s.args)
	clear(&s.fds)
	clear(&s.socks)
	text, args, fds, socks := s.text, s.args, s.fds, s.socks
	s^ = {}
	s.text, s.args, s.fds, s.socks = text, args, fds, socks
	s.nfds = -1
}

// Frees the snapshot; it can be used again afterwards (it starts empty).
destroy :: proc(s: ^Snap) {
	reset(s)
	delete(s.text)
	delete(s.args)
	delete(s.fds)
	delete(s.socks)
	s^ = {}
	s.nfds = -1
}

get :: proc(s: ^Snap, t: Str) -> string {
	return string(s.text[t.start:t.start + t.n])
}

// Stores v, cleaned, at most max bytes of it. When the snapshot is full, stores what fits
// and sets truncated.
put :: proc(s: ^Snap, v: string, max := SNAP_MAX_BYTES) -> Str {
	t := Str {
		start = len(s.text),
	}
	left := SNAP_MAX_BYTES - len(s.text)
	if clean(&s.text, v, min(max, left)) && left <= max {
		s.truncated = true // the snapshot's limit cut it, not the value's own
	}
	t.n = len(s.text) - t.start
	return t
}

message :: proc(s: ^Snap, v: string, kind := Kind.Warn) {
	s.msg, s.msg_kind = put(s, v), kind
}

// Appends s to buf for display: control characters (C0, DEL, C1), invalid UTF-8, and
// bidirectional controls become '?', so a name or argument cannot move the cursor,
// change colors, or reorder text. Stops before max_bytes; true when it cut s.
clean :: proc(buf: ^[dynamic]u8, s: string, max_bytes: int) -> (cut: bool) {
	used := 0
	rest := s
	for len(rest) > 0 {
		r, w := utf8.decode_rune_in_string(rest)
		chunk := rest[:w]
		if (r == utf8.RUNE_ERROR && w <= 1) || r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) || (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) {
			chunk = "?"
		}
		if used + len(chunk) > max_bytes {
			return true
		}
		append(buf, chunk)
		used += len(chunk)
		rest = rest[w:]
	}
	return false
}

Args :: struct {
	ok:        bool, // the buffer had the expected shape
	argc:      int,
	exec_path: string,
	args:      [MAX_ARGS]string, // slices into the buffer
	n:         int, // args filled (min(argc, MAX_ARGS, what the buffer holds))
}

// KERN_PROCARGS2: a 32-bit argc, the executable path, NUL padding, then argc NUL-ended
// arguments, then the environment. Only the arguments are returned; the scan stops
// after the argc-th one, so the environment is never read.
parse_procargs2 :: proc(buf: []u8) -> (a: Args) {
	if len(buf) < 4 {
		return
	}
	argc := int((^i32)(raw_data(buf))^)
	if argc < 0 {
		return
	}
	i := 4
	start := i
	for i < len(buf) && buf[i] != 0 {
		i += 1
	}
	if i >= len(buf) {
		return
	}
	a.exec_path = string(buf[start:i])
	for i < len(buf) && buf[i] == 0 {
		i += 1
	}
	a.argc, a.ok = argc, true
	for k in 0 ..< argc {
		if i >= len(buf) {
			break
		}
		start = i
		for i < len(buf) && buf[i] != 0 {
			i += 1
		}
		if k < MAX_ARGS {
			a.args[k] = string(buf[start:i])
			a.n = k + 1
		} else {
			break // enough: do not walk further into the buffer
		}
		i += 1
	}
	return
}

Identity :: enum {
	Same,
	Exited, // no such process, or a zombie
	Reused, // the PID belongs to another process (other start time)
}

identity :: proc(found, zombie: bool, start_us: i64, want: ptree.Key) -> Identity {
	switch {
	case !found || zombie:
		return .Exited
	case start_us != want.start_us:
		return .Reused
	}
	return .Same
}

// Splits s into pieces of at most width runes (the last may be shorter).
wrap :: proc(s: string, width: int, out: ^[dynamic]string) {
	w := max(width, 1)
	if s == "" {
		append(out, "")
		return
	}
	rest := s
	for len(rest) > 0 {
		n, cut := 0, len(rest)
		for _, bi in rest {
			if n == w {
				cut = bi
				break
			}
			n += 1
		}
		append(out, rest[:cut])
		rest = rest[cut:]
	}
}

// fi_openflags FREAD (1) and FWRITE (2).
mode_of :: proc(openflags: u32) -> string {
	switch openflags & 3 {
	case 1:
		return "r"
	case 2:
		return "w"
	case 3:
		return "rw"
	}
	return "-"
}

// PROX_FDTYPE_* (<sys/proc_info.h>).
fd_type_name :: proc(t: u32) -> string {
	switch t {
	case 1:
		return "file"
	case 2:
		return "socket"
	case 3:
		return "shm"
	case 4:
		return "sem"
	case 5:
		return "kqueue"
	case 6:
		return "pipe"
	case 7:
		return "fsevt"
	case 9:
		return "netpol"
	case 10:
		return "chan"
	case 11:
		return "nexus"
	}
	return "other"
}

// Cumulative CPU time: "0.35 s", "1m02.35s", "3h04m05s".
fmt_cputime :: proc(ns: i64) -> string {
	cs := max(ns, 0) / 10_000_000 // hundredths
	s := cs / 100
	switch {
	case s < 60:
		return fmt.tprintf("%d.%02d s", s, cs % 100)
	case s < 3600:
		return fmt.tprintf("%dm%02d.%02ds", s / 60, s % 60, cs % 100)
	}
	return fmt.tprintf("%dh%02dm%02ds", s / 3600, s / 60 % 60, s % 60)
}
