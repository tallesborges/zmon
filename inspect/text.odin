package inspect

import "core:strings"
import "core:unicode/utf8"

// Text helpers for the inspector layout. Widths are in runes: zmon's text is one column
// per rune (wide characters can misalign a row).

runes :: proc(s: string) -> int {
	return utf8.rune_count_in_string(s)
}

// The first n runes of s.
@(private)
head :: proc(s: string, n: int) -> string {
	k := 0
	for _, i in s {
		if k == n {
			return s[:i]
		}
		k += 1
	}
	return s
}

// The last n runes of s.
@(private)
tail :: proc(s: string, n: int) -> string {
	total := runes(s)
	if n >= total {
		return s
	}
	skip, k := total - n, 0
	for _, i in s {
		if k == skip {
			return s[i:]
		}
		k += 1
	}
	return ""
}

// s in w runes: whole if it fits, else cut with "…" at the end.
cut :: proc(s: string, w: int) -> string {
	switch {
	case runes(s) <= w:
		return s
	case w <= 0:
		return ""
	case w == 1:
		return "…"
	}
	return strings.concatenate({head(s, w - 1), "…"}, context.temp_allocator)
}

// s in w runes: whole if it fits, else its start and end with "…" between, so both the
// folder and the file name stay readable.
mid :: proc(s: string, w: int) -> string {
	n := runes(s)
	switch {
	case n <= w:
		return s
	case w <= 1:
		return w == 1 ? "…" : ""
	}
	h := (w - 1 + 1) / 2
	return strings.concatenate({head(s, h), "…", tail(s, w - 1 - h)}, context.temp_allocator)
}

// "~/x" for a path under home.
tilde :: proc(path, home: string) -> string {
	switch {
	case home == "" || home == "/":
		return path
	case path == home:
		return "~"
	case strings.has_prefix(path, home) && len(path) > len(home) && path[len(home)] == '/':
		return strings.concatenate({"~", path[len(home):]}, context.temp_allocator)
	}
	return path
}

base_name :: proc(path: string) -> string {
	if i := strings.last_index_byte(path, '/'); i >= 0 {
		return path[i + 1:]
	}
	return path
}

// The outermost "X.app" in a path, or "".
app_of :: proc(path: string) -> string {
	i := strings.index(path, ".app/")
	if i < 0 {
		if strings.has_suffix(path, ".app") {
			return base_name(path)
		}
		return ""
	}
	return base_name(path[:i + 4])
}

// A path under an app bundle from the app's name on: "Example.app/Contents/...".
from_app :: proc(path: string) -> string {
	i := strings.index(path, ".app/")
	if i < 0 {
		return path
	}
	return strings.concatenate({app_of(path), path[i + 4:]}, context.temp_allocator)
}

SHELLS :: [?]string{"sh", "bash", "zsh", "dash", "ksh", "mksh", "ash", "fish", "csh", "tcsh"}

is_shell :: proc(path: string) -> bool {
	name := strings.trim_left(base_name(path), "-") // "-bash": a login shell
	for s in SHELLS {
		if name == s {
			return true
		}
	}
	return false
}

// For a shell given its script with -c ("sh -c 'script' ...", "bash -lc 'script'",
// "bash --norc -o pipefail -c 'script'"): the index of the -c option and of the script.
// args[0] or exe must name a shell. ok is false for anything else, such as a script file.
shell_script :: proc(args: []string, exe: string) -> (flag, script: int, ok: bool) {
	if len(args) == 0 || !(is_shell(args[0]) || is_shell(exe)) {
		return
	}
	flag = -1
	for k := 1; k < len(args); k += 1 {
		a := args[k]
		switch {
		case a == "--":
			if flag > 0 && k + 1 < len(args) {
				return flag, k + 1, true
			}
			return
		case strings.has_prefix(a, "--"):
		// a long option: --norc, --login
		case len(a) > 1 && (a[0] == '-' || a[0] == '+'):
			if a[0] == '-' && strings.index_byte(a, 'c') >= 0 {
				flag = k
			}
			if strings.index_any(a[1:], "oO") >= 0 {
				k += 1 // -o pipefail: the option's value
			}
		case:
			if flag > 0 {
				return flag, k, true
			}
			return
		}
	}
	return
}

// Splits s into lines of at most w runes, at one of `breaks` (a space, "/" or "," by
// default) in the last part of the line when there is one (the break character stays on
// the first line), else at w. Joined again, the lines are s.
wrap_soft :: proc(s: string, width: int, out: ^[dynamic]string, breaks := " /,") {
	w := max(width, 1)
	rest := s
	for runes(rest) > w {
		line := head(rest, w)
		cut_at := -1
		k := 0
		lo := w * 45 / 100
		for r, i in line {
			if k >= lo && strings.contains_rune(breaks, r) {
				cut_at = i + 1
			}
			k += 1
		}
		if cut_at <= 0 {
			cut_at = len(line)
		}
		append(out, rest[:cut_at])
		rest = rest[cut_at:]
	}
	append(out, rest)
}

// Splits s into lines of exactly w runes (the last may be shorter).
wrap_hard :: proc(s: string, w: int, out: ^[dynamic]string) {
	wrap(s, w, out)
}

File_Kind :: enum u8 {
	File,
	Socket,
	Pipe,
	Other,
}

file_kind :: proc(t: u32) -> File_Kind {
	switch t {
	case 1:
		return .File
	case 2:
		return .Socket
	case 6:
		return .Pipe
	}
	return .Other
}

kind_counts :: proc(fds: []Fd_Row) -> (k: [File_Kind]int) {
	for f in fds {
		k[file_kind(f.kind)] += 1
	}
	return
}

// The composition bar: cells per kind, each kind present at least 1, summing to w (the
// largest kind takes the rounding).
kind_cells :: proc(k: [File_Kind]int, w: int) -> (cells: [File_Kind]int) {
	total := 0
	for n in k {
		total += n
	}
	if total == 0 || w <= 0 {
		return
	}
	sum, big := 0, File_Kind.File
	for n, kind in k {
		if n == 0 {
			continue
		}
		cells[kind] = max(1, int(f64(n) / f64(total) * f64(w) + 0.5))
		sum += cells[kind]
		if cells[kind] > cells[big] || k[big] == 0 {
			big = kind
		}
	}
	cells[big] = max(1, cells[big] + w - sum)
	return
}

// Listening TCP first, then other TCP, then UDP, then other IP sockets; fd order inside.
socket_rank :: proc(s: ^Socket) -> int {
	switch {
	case s.proto == .Tcp && s.state == TSI_LISTEN:
		return 0
	case s.proto == .Tcp:
		return 1
	case s.proto == .Udp:
		return 2
	}
	return 3
}
