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
DOC_MAX_LINES :: 2048
DOC_MAX_BYTES :: 256 << 10
LABEL_MAX :: 16

Kind :: enum u8 {
	Normal,
	Dim,
	Warn,
	Bold,
}

Line :: struct {
	label:   [LABEL_MAX]u8,
	label_n: u8,
	start:   int, // into Doc.text
	n:       int,
	kind:    Kind,
}

// One snapshot's text. reset zeroes the bytes before reuse, so old command lines and
// paths do not stay in memory.
Doc :: struct {
	text:      [dynamic]u8,
	lines:     [dynamic]Line,
	label_w:   int, // label column width when drawn
	truncated: bool, // a line or byte cap was hit
}

reset :: proc(d: ^Doc) {
	mem.zero_slice(d.text[:])
	clear(&d.text)
	clear(&d.lines)
	d.truncated = false
}

// Frees the doc; it can be used again afterwards (it starts empty).
destroy :: proc(d: ^Doc) {
	reset(d)
	delete(d.text)
	delete(d.lines)
	d^ = {}
}

line_label :: proc(l: ^Line) -> string {
	return string(l.label[:l.label_n])
}

line_text :: proc(d: ^Doc, l: ^Line) -> string {
	return string(d.text[l.start:l.start + l.n])
}

// Adds a cleaned line. False (and truncated set) when the doc is full.
add :: proc(d: ^Doc, label, value: string, kind := Kind.Normal) -> bool {
	if len(d.lines) >= DOC_MAX_LINES || len(d.text) >= DOC_MAX_BYTES {
		d.truncated = true
		return false
	}
	l := Line {
		start = len(d.text),
		kind  = kind,
	}
	lb: [dynamic]u8
	lb.allocator = context.temp_allocator
	clean(&lb, label, LABEL_MAX)
	l.label_n = u8(copy(l.label[:], lb[:]))
	if clean(&d.text, value, DOC_MAX_BYTES - len(d.text)) {
		d.truncated = true
	}
	l.n = len(d.text) - l.start
	append(&d.lines, l)
	return true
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
