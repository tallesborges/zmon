package zmon

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import nc "../curses"
import "../ptree"

foreign import system "system:System"

@(default_calling_convention = "c")
foreign system {
	ioctl :: proc(fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

FIONREAD :: 0x4004667f

MIN_COLS :: 20
MIN_ROWS :: 3
SIDE_BY_SIDE_MIN :: 80
CHART_MAX_H :: 8
AXIS_MIN_W :: 30 // charts narrower than this drop the y-axis labels
AXIS_LABEL_W :: 5 // "100%" plus a space
NAME_MAX_W :: 32 // keeps the numbers near the names on wide panes
SAMPLES :: 60
SAMPLE_INTERVAL :: time.Second
VERSION :: "0.1.0"

Pair :: enum c.short {
	None,
	Ok,
	Warn,
	Hot,
	Mem,
	Busy,
	Swap,
}

cpu_pair :: proc(v: f64) -> Pair {
	switch {
	case v >= 75:
		return .Hot
	case v >= 50:
		return .Warn
	}
	return .Ok
}

Glyphs :: struct {
	blocks: [9]string, // 0..8 eighths of a cell
	marker: string,
	dot:    string,
	keys:   string,
	fold:   string,
	delta:  string,
	open:   string, // expanded tree node
	closed: string,
	up:     string, // "in parent < grandparent" in the search detail line
	hline:  string, // 100% border
	times:   string, // group count, "zsh ×7"
	down:    string, // active sort, "MEM ↓"
	atleast: string, // partial group total
}

UNICODE_GLYPHS :: Glyphs {
	blocks = {" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"},
	marker = "›",
	dot    = "·",
	keys   = "↑/↓",
	fold   = "←/→",
	delta  = "Δ",
	open   = "▾",
	closed = "▸",
	up     = "‹",
	hline  = "─",
	times   = "×",
	down    = "↓",
	atleast = "≥",
}

ASCII_GLYPHS :: Glyphs {
	blocks = {" ", "_", "_", ".", ".", "-", "-", "=", "#"},
	marker = ">",
	dot    = "-",
	keys   = "up/down",
	fold   = "left/right",
	delta  = "chg",
	open   = "-",
	closed = "+",
	up     = "<",
	hline  = "-",
	times   = "x",
	down    = "v",
	atleast = ">",
}

// Sample history, oldest first. The newest sample is always buf[SAMPLES-1]; the valid
// samples are the last n.
History :: struct {
	buf: [SAMPLES]f64,
	n:   int,
}

push :: proc(h: ^History, v: f64) {
	copy(h.buf[:SAMPLES - 1], h.buf[1:])
	h.buf[SAMPLES - 1] = v
	h.n = min(h.n + 1, SAMPLES)
}

samples :: proc(h: ^History) -> []f64 {
	return h.buf[SAMPLES - h.n:]
}

App :: struct {
	win:         nc.Window,
	live:        bool, // false: --demo fixture
	sampler:     Sampler,
	next_sample: time.Tick,
	mem_total:   f64, // MiB
	cpu:         History,
	ram:         History, // MiB; -1 = not read. Pushed together with swap, so they align.
	swap:        History, // MiB in use; -1 = not read
	procs:       []Proc, // demo only; empty when live
	t0:          time.Tick,
	col:         Collector, // live only, with snap and tree
	snap:        [dynamic]ptree.Proc,
	tree:        ptree.Tree,
	procs_ok:    bool, // the last process read succeeded
	tree_h:      int, // tree rows shown at the last draw, for page keys
	sel:         int,
	top:         int,
	colors:      bool,
	g:           Glyphs,
	scan:        ^Scan,
	scan_on:     bool, // --scan or --scan-root: show the scan line and s/c keys
	searching:   bool, // live only: the footer is the search prompt, keys are text
	search:      ptree.Search,
	home:        string,
}

curses_active: bool
quit_signal: posix.Signal
wake_wr: posix.FD = -1 // signal handlers and the last scan worker write one byte here
ncurses_winch: posix.sigaction_t

wake :: proc "contextless" () {
	b := [1]byte{1}
	posix.write(wake_wr, &b[0], 1)
}

restore_terminal :: proc "contextless" () {
	if curses_active {
		curses_active = false
		nc.endwin()
		// On Darwin, endwin's switch back to ICANON sets PENDIN. The kernel clears it on
		// the next read or FIONREAD; do it now so the shell gets its exact termios back.
		n: c.int
		ioctl(0, FIONREAD, &n)
	}
}

on_signal :: proc "c" (sig: posix.Signal) {
	quit_signal = sig
	wake()
}

// Runs ncurses' own SIGWINCH handler (it queues KEY_RESIZE), then wakes poll(). Without
// the wake, a resize that lands between draw() and poll() would wait for the next key.
on_winch :: proc "c" (sig: posix.Signal) {
	h := ncurses_winch.sa_handler
	if h != nil && rawptr(h) != rawptr(posix.SIG_IGN) && rawptr(h) != rawptr(posix.SIG_DFL) {
		h(sig)
	}
	wake()
}

install_winch :: proc() {
	act := posix.sigaction_t {
		sa_handler = on_winch,
	}
	posix.sigemptyset(&act.sa_mask)
	posix.sigaction(posix.Signal(posix.SIGWINCH), &act, &ncurses_winch)
}

// SIGINT/SIGTERM/SIGHUP only set a flag. Without SA_RESTART, poll() in the main loop
// fails with EINTR and the loop exits through scan_stop and restore_terminal.
// ncurses keeps its own handlers off because these are no longer SIG_DFL.
install_signals :: proc() {
	act := posix.sigaction_t {
		sa_handler = on_signal,
	}
	posix.sigemptyset(&act.sa_mask)
	for sig in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP}) {
		posix.sigaction(sig, &act, nil)
	}
}

on_assert :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	restore_terminal()
	runtime.default_assertion_failure_proc(prefix, message, loc)
}

is_utf8 :: proc(locale: cstring) -> bool {
	l := strings.to_lower(string(locale), context.temp_allocator)
	return strings.contains(l, "utf-8") || strings.contains(l, "utf8")
}

// Use the environment's locale; if it is not UTF-8, try a UTF-8 one before ASCII.
setup_locale :: proc() -> Glyphs {
	libc.setlocale(.ALL, "")
	if is_utf8(libc.setlocale(.CTYPE, nil)) {
		return UNICODE_GLYPHS
	}
	for cand in ([]cstring{"C.UTF-8", "en_US.UTF-8"}) {
		if libc.setlocale(.CTYPE, cand) != nil {
			return UNICODE_GLYPHS
		}
	}
	return ASCII_GLYPHS
}

attr_of :: proc(app: ^App, p: Pair) -> c.int {
	return app.colors && p != .None ? nc.color_pair(c.short(p)) : 0
}

// Pad or cut s to exactly w display columns. All zmon text is one column per rune.
fit :: proc(s: string, w: int, right := false) -> string {
	if w <= 0 {
		return ""
	}
	n := strings.rune_count(s)
	if n >= w {
		left := w
		for _, i in s {
			if left == 0 {
				return s[:i]
			}
			left -= 1
		}
		return s
	}
	pad := strings.repeat(" ", w - n, context.temp_allocator)
	return right ? strings.concatenate({pad, s}, context.temp_allocator) : strings.concatenate({s, pad}, context.temp_allocator)
}

put :: proc(app: ^App, y, x: int, s: string, max_w: int, attr: c.int = 0) {
	if max_w <= 0 || s == "" {
		return
	}
	text := s
	if strings.rune_count(s) > max_w {
		text = fit(s, max_w)
	}
	if attr != 0 {
		nc.wattron(app.win, attr)
	}
	nc.mvwaddstr(app.win, c.int(y), c.int(x), strings.clone_to_cstring(text, context.temp_allocator))
	if attr != 0 {
		nc.wattroff(app.win, attr)
	}
}

// Value of plot column col out of cols. When the plot is narrower than the history, each
// column is the max of its bucket, so short spikes stay visible. Missing samples are
// negative, so they only win when the whole bucket is missing.
bucket :: proc(data: []f64, col, cols: int) -> f64 {
	n := len(data)
	if cols >= n {
		return data[col]
	}
	v := -1.0
	for s in data[col * n / cols:(col + 1) * n / cols] {
		v = max(v, s)
	}
	return v
}

// Plot columns: the newest sample is at the right edge. Shared by every chart and the
// swap strip, so a sample sits in the same column in each.
plot_span :: proc(x, w, label_w, n: int) -> (start, cols: int) {
	plot_w := w - label_w
	cols = min(plot_w, n)
	return x + label_w + plot_w - cols, cols
}

axis_w :: proc(w, h: int) -> int {
	return w >= AXIS_MIN_W && h >= 2 ? AXIS_LABEL_W : 0
}

// Bar chart. With border and h >= 3, the first row is a labeled line at the ceiling, and
// the bars use the rows below it, so a value at hi fills the top bar row and stays
// visible. A nil level colors every column with pair; otherwise each column gets
// level(its value). A missing sample shows a dim "?" on the bottom row.
draw_chart :: proc(app: ^App, y, x, w, h: int, data: []f64, lo, hi: f64, top_label, bottom_label: string, pair: Pair, level: proc(v: f64) -> Pair = nil, border := false) {
	y, h := y, h
	label_w := axis_w(w, h)
	top := top_label
	if border && h >= 3 {
		draw_border(app, y, x, w, label_w, top_label)
		y, h, top = y + 1, h - 1, ""
	}
	if label_w > 0 {
		put(app, y, x, fit(top, label_w - 1, right = true), label_w - 1, nc.A_DIM)
		put(app, y + h - 1, x, fit(bottom_label, label_w - 1, right = true), label_w - 1, nc.A_DIM)
	}
	start, cols := plot_span(x, w, label_w, len(data))
	for col in 0 ..< cols {
		v := bucket(data, col, cols)
		if v < 0 {
			put(app, y + h - 1, start + col, "?", 1, nc.A_DIM)
			continue
		}
		frac := clamp((v - lo) / (hi - lo), 0, 1)
		eighths := int(math.round(frac * f64(h * 8)))
		if v > lo && eighths == 0 {
			eighths = 1
		}
		attr := attr_of(app, level != nil ? level(v) : pair)
		for r in 0 ..< h {
			cell := clamp(eighths - r * 8, 0, 8)
			if cell > 0 {
				put(app, y + h - 1 - r, start + col, app.g.blocks[cell], 1, attr)
			}
		}
	}
}

// The ceiling line spans the whole plot width, also before the history fills it.
draw_border :: proc(app: ^App, y, x, w, label_w: int, label: string) {
	lx := x + label_w
	if label_w > 0 {
		put(app, y, x, fit(label, label_w - 1, right = true), label_w - 1, nc.A_DIM)
	} else {
		put(app, y, x, label, w, nc.A_DIM)
		lx = x + len(label)
	}
	if lx < x + w {
		put(app, y, lx, strings.repeat(app.g.hline, x + w - lx, context.temp_allocator), x + w - lx, nc.A_DIM)
	}
}

// One-row swap history, in the same columns as the RAM bars above it. A full block is the
// highest swap in the window; "·" is a measured zero, "?" a sample that could not be read.
draw_swap_strip :: proc(app: ^App, y, x, w, label_w: int, data: []f64) {
	put(app, y, x, "swap", label_w - 1, attr_of(app, .Swap))
	peak := 0.0
	for v in data {
		peak = max(peak, v)
	}
	start, cols := plot_span(x, w, label_w, len(data))
	attr := attr_of(app, .Swap)
	for col in 0 ..< cols {
		v := bucket(data, col, cols)
		switch {
		case v < 0:
			put(app, y, start + col, "?", 1, nc.A_DIM)
		case v == 0:
			put(app, y, start + col, app.g.dot, 1, nc.A_DIM)
		case:
			e := clamp(int(math.round(v / peak * 8)), 1, 8)
			put(app, y, start + col, app.g.blocks[e], 1, attr)
		}
	}
}

Chart :: enum {
	Cpu,
	Mem,
}

draw_chart_block :: proc(app: ^App, which: Chart, y, x, w, h: int) {
	if which == .Cpu {
		data := samples(&app.cpu)
		if len(data) == 0 {
			put(app, y, x, "CPU", w, nc.A_BOLD)
			put(app, y, x + 4, "sampling...", w - 4, nc.A_DIM)
			return
		}
		now, peak := data[len(data) - 1], 0.0
		for v in data {
			peak = max(peak, v)
		}
		put(app, y, x, "CPU", w, nc.A_BOLD | attr_of(app, cpu_pair(now)))
		put(app, y, x + 4, fmt.tprintf("%.0f%%  peak %.0f%%", now, peak), w - 4)
		if h > 0 {
			draw_chart(app, y + 1, x, w, h, data, 0, 100, "100%", "0%", .Ok, cpu_pair, border = true)
		}
	} else {
		data := samples(&app.ram)
		if len(data) == 0 {
			put(app, y, x, "MEM", w, nc.A_BOLD)
			put(app, y, x + 4, "unavailable", w - 4, nc.A_DIM)
			return
		}
		swap := samples(&app.swap)
		draw_mem_readout(app, y, x, w, data, swap)
		if h <= 0 {
			return
		}
		// Share of physical RAM on a fixed 0-100% scale, like CPU. Swap is disk, not
		// part of that share, so it gets its own row and scale under the RAM bars.
		pct := make([]f64, len(data), context.temp_allocator)
		for v, i in data {
			pct[i] = mem_pct(v, app.mem_total)
		}
		label_w := axis_w(w, h)
		if label_w > 0 && h >= 4 && len(swap) == len(data) {
			draw_chart(app, y + 1, x, w, h - 1, pct, 0, 100, "100%", "0%", .Mem, border = true)
			draw_swap_strip(app, y + h, x, w, label_w, swap)
		} else {
			draw_chart(app, y + 1, x, w, h, pct, 0, 100, "100%", "0%", .Mem, border = true)
		}
	}
}

// MEM readout in priority order: RAM %, GiB used of total, swap (with its window peak,
// else alone), RAM change in the window. Each part is drawn whole; the first that does
// not fit ends the line.
draw_mem_readout :: proc(app: ^App, y, x, w: int, ram, swap: []f64) {
	put(app, y, x, "MEM", w, nc.A_BOLD | attr_of(app, .Mem))
	now := ram[len(ram) - 1]
	first := -1.0
	for v in ram {
		if v >= 0 {
			first = v
			break
		}
	}
	swap_now, swap_peak := -1.0, -1.0
	if len(swap) > 0 {
		swap_now = swap[len(swap) - 1]
		for v in swap {
			swap_peak = max(swap_peak, v)
		}
	}
	Part :: struct {
		long, short: string,
		attr:        c.int,
	}
	parts := [4]Part {
		{now < 0 ? "-" : fmt.tprintf("%.0f%%", mem_pct(now, app.mem_total)), "", 0},
		{now < 0 ? "" : fmt.tprintf("  %.1f of %.0f GiB", now / 1024, app.mem_total / 1024), "", 0},
		{swap_peak >= 0 ? fmt.tprintf("  swap %s  peak %s", fmt_swap(swap_now), fmt_swap(swap_peak)) : "", fmt.tprintf("  swap %s", fmt_swap(swap_now)), attr_of(app, .Swap)},
		{now >= 0 && first >= 0 ? fmt.tprintf("  %+.1f GiB in window", (now - first) / 1024) : "", "", 0},
	}
	room, used := w - 4, 0
	for p, i in parts {
		text := p.long != "" ? p.long : p.short
		if text == "" {
			continue
		}
		if i > 0 && used + strings.rune_count(text) > room {
			text = p.short
			if text == "" || used + strings.rune_count(text) > room {
				break
			}
		}
		put(app, y, x + 4 + used, text, room - used, p.attr)
		used += strings.rune_count(text)
	}
}

// Used share of physical RAM, 0..100; negative (not read) stays negative.
mem_pct :: proc(used, total: f64) -> f64 {
	if used < 0 {
		return -1
	}
	return total > 0 ? clamp(100 * used / total, 0, 100) : 0
}

// Swap in use, in MiB: "-" when not read, "0" when none is used.
fmt_swap :: proc(mib: f64) -> string {
	switch {
	case mib < 0:
		return "-"
	case mib == 0:
		return "0"
	case mib < 1:
		return "<1 MiB"
	case mib < 999.5:
		return fmt.tprintf("%.0f MiB", mib)
	}
	return fmt.tprintf("%.1f GiB", mib / 1024)
}

draw_table :: proc(app: ^App, y, h, cols: int) {
	if h <= 0 {
		return
	}
	wide := cols >= 34
	mem_w, chg_w := 5, 6
	mem_hdr, chg_hdr := "MiB", fmt.tprintf("1h %s", app.g.delta)
	if wide {
		mem_w, chg_w = 10, 11
		mem_hdr, chg_hdr = "MEM", "1H CHANGE"
	}
	name_w := min(cols - 2 - mem_w - chg_w, NAME_MAX_W)

	row_y := y
	visible := h
	if h >= 2 {
		hdr := strings.concatenate({"  ", fit("PROCESS", name_w), fit(mem_hdr, mem_w, true), fit(chg_hdr, chg_w, true)}, context.temp_allocator)
		put(app, y, 0, hdr, len(hdr), nc.A_BOLD)
		row_y += 1
		visible -= 1
	}
	if app.sel < app.top {
		app.top = app.sel
	}
	if app.sel >= app.top + visible {
		app.top = app.sel - visible + 1
	}
	app.top = clamp(app.top, 0, max(0, len(app.procs) - visible))

	for i in 0 ..< min(visible, len(app.procs) - app.top) {
		idx := app.top + i
		p := app.procs[idx]
		mem := wide ? fmt.tprintf("%d MiB", p.mem_mib) : fmt.tprintf("%d", p.mem_mib)
		chg := wide ? fmt.tprintf("%+d MiB", p.change_mib) : fmt.tprintf("%+d", p.change_mib)
		ry := row_y + i
		if idx == app.sel {
			line := strings.concatenate({fit(app.g.marker, 2), fit(p.name, name_w), fit(mem, mem_w, true), fit(chg, chg_w, true)}, context.temp_allocator)
			put(app, ry, 0, line, cols, nc.A_REVERSE | nc.A_BOLD)
			continue
		}
		put(app, ry, 2, fit(p.name, name_w), name_w)
		put(app, ry, 2 + name_w, fit(mem, mem_w, true), mem_w)
		chg_attr := nc.A_DIM
		if p.change_mib > 100 {
			chg_attr = attr_of(app, .Hot)
		} else if p.change_mib > 0 {
			chg_attr = attr_of(app, .Warn)
		} else if p.change_mib < 0 {
			chg_attr = attr_of(app, .Ok)
		}
		put(app, ry, 2 + name_w + mem_w, fit(chg, chg_w, true), chg_w, chg_attr)
	}
}

// 1234567 -> "1,234,567"
group :: proc(n: i64) -> string {
	digits := fmt.tprintf("%d", n)
	b := strings.builder_make(context.temp_allocator)
	for r, i in digits {
		if i > 0 && (len(digits) - i) % 3 == 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

human_bytes :: proc(n: i64) -> string {
	units := [?]string{"B", "KiB", "MiB", "GiB", "TiB"}
	v, u := f64(n), 0
	for v >= 1024 && u < len(units) - 1 {
		v /= 1024
		u += 1
	}
	return u == 0 ? fmt.tprintf("%d B", n) : fmt.tprintf("%.1f %s", v, units[u])
}

draw_scan_line :: proc(app: ^App, y, cols: int) {
	s := app.scan
	st := scan_state(s)
	root := s.root
	if app.home != "" && strings.has_prefix(root, app.home) && (len(root) == len(app.home) || root[len(app.home)] == '/') {
		root = strings.concatenate({"~", root[len(app.home):]}, context.temp_allocator)
	}
	put(app, y, 0, "SCAN", cols, nc.A_BOLD)
	x := 5
	if st == .Idle {
		put(app, y, x, fmt.tprintf("press s to scan %s", root), cols - x, nc.A_DIM)
		return
	}
	files := sync.atomic_load(&s.files)
	bytes := sync.atomic_load(&s.bytes)
	errs := sync.atomic_load(&s.errors)
	secs := time.duration_seconds(scan_elapsed(s))
	narrow := cols < 50
	label: string
	attr := c.int(0)
	switch st {
	case .Idle:
	case .Running:
		label = narrow ? "run" : "running"
		attr = nc.A_BOLD | attr_of(app, .Busy)
	case .Cancelling:
		label = narrow ? "stop" : "cancelling"
		attr = nc.A_BOLD | attr_of(app, .Busy)
	case .Complete:
		label = narrow ? "done" : "complete"
		attr = attr_of(app, .Ok)
	case .Cancelled:
		label = narrow ? "part" : "cancelled (partial)"
		attr = nc.A_BOLD | attr_of(app, .Warn)
	}
	put(app, y, x, label, cols - x, attr)
	x += len(label) + 1
	text: string
	if narrow {
		text = fmt.tprintf("%sf %s", group(files), human_bytes(bytes))
	} else {
		text = fmt.tprintf(" %s files  %s (%s B)  %.2fs", group(files), human_bytes(bytes), group(bytes), secs)
		if errs > 0 {
			text = fmt.tprintf("%s  %s unreadable", text, group(errs))
		}
		text = fmt.tprintf("%s  %s", text, root)
	}
	put(app, y, x, text, cols - x)
}

draw :: proc(app: ^App) {
	defer free_all(context.temp_allocator)
	nc.werase(app.win)
	defer nc.wrefresh(app.win)
	rows, cols := int(nc.getmaxy(app.win)), int(nc.getmaxx(app.win))
	if cols < MIN_COLS || rows < MIN_ROWS {
		put(app, 0, 0, fmt.tprintf("%dx%d: too small", cols, rows), cols)
		return
	}

	// Live starts with the charts on row 0. Demo keeps one label line, so fixture data
	// is never mistaken for live data.
	scan_keys := app.scan_on ? "s scan  x cancel  " : ""
	body_y, body_h := 0, rows - 1
	if app.live {
		if app.searching {
			draw_prompt(app, rows - 1, cols)
		} else {
			view := app.tree.flat ? "" : fmt.tprintf("%s fold  ", app.g.fold)
			put(app, rows - 1, 0, fmt.tprintf("%s select  %sm/c sort  t %s  / search  %sq quit", app.g.keys, view, app.tree.flat ? "tree" : "list", scan_keys), cols, nc.A_DIM)
		}
	} else {
		put(app, 0, 0, fmt.tprintf("DEMO DATA %s fixture, not live", app.g.dot), cols, attr_of(app, .Warn))
		body_y, body_h = 1, rows - 2
		footer := fmt.tprintf("%s select  %sq quit  %s %d/%d %s", app.g.keys, scan_keys, app.g.dot, app.sel + 1, len(app.procs), app.procs[app.sel].name)
		put(app, rows - 1, 0, footer, cols, nc.A_DIM)
	}

	if app.scan_on && body_h >= 2 {
		draw_scan_line(app, body_y, cols)
		body_y += 1
		body_h -= 1
	}
	side := cols >= SIDE_BY_SIDE_MIN
	blocks := side ? 1 : 2
	// Demo: the full process table comes first; the charts get what is left. Live: the
	// charts get at most a third of the body and the process tree the rest. With room for
	// titles only, the charts collapse to their one-line readouts.
	room := app.live ? body_h / 3 : body_h - (1 + len(app.procs))
	used := 0
	if room >= blocks {
		h := min(room / blocks - 1, CHART_MAX_H)
		if side {
			lw := (cols - 2) / 2
			draw_chart_block(app, .Cpu, body_y, 0, lw, h)
			draw_chart_block(app, .Mem, body_y, lw + 2, cols - lw - 2, h)
		} else {
			draw_chart_block(app, .Cpu, body_y, 0, cols, h)
			draw_chart_block(app, .Mem, body_y + 1 + h, 0, cols, h)
		}
		used = blocks * (1 + h)
	}
	if app.live && app.searching {
		draw_matches(app, body_y + used, body_h - used, cols)
	} else if app.live {
		draw_tree(app, body_y + used, body_h - used, cols)
	} else {
		draw_table(app, body_y + used, body_h - used, cols)
	}
}

USAGE :: "usage: zmon [--demo] [--scan | --scan-root PATH] [-version]"

// Handle one key. Returns false to quit.
handle_key :: proc(app: ^App, ch: c.int) -> bool {
	if app.searching {
		handle_search_key(app, ch)
		return true
	}
	switch ch {
	case 'q', 'Q':
		return false
	case 's', 'S':
		if app.scan_on {
			scan_start(app.scan)
		}
	case 'x', 'X':
		if app.scan_on {
			scan_cancel(app.scan)
		}
	}
	if app.live {
		t := &app.tree
		switch ch {
		case '/':
			app.searching = true
			ptree.search_set(t, &app.search, "")
		case 'm':
			ptree.set_sort(t, .Mem)
		case 'c':
			ptree.set_sort(t, .Cpu)
		case 't':
			ptree.set_flat(t, !t.flat)
		case nc.KEY_UP, 'k':
			ptree.move(t, -1)
		case nc.KEY_DOWN, 'j':
			ptree.move(t, 1)
		case nc.KEY_PPAGE:
			ptree.move(t, -max(1, app.tree_h))
		case nc.KEY_NPAGE:
			ptree.move(t, max(1, app.tree_h))
		case nc.KEY_HOME, 'g':
			ptree.select_row(t, 0)
		case nc.KEY_END, 'G':
			ptree.select_row(t, len(t.rows) - 1)
		case nc.KEY_RIGHT, 'l':
			ptree.right(t)
		case nc.KEY_LEFT, 'h':
			ptree.left(t)
		case nc.KEY_ENTER, '\n', '\r', ' ':
			ptree.toggle(t)
		}
		return true
	}
	switch ch {
	case nc.KEY_UP, 'k':
		app.sel = max(0, app.sel - 1)
	case nc.KEY_DOWN, 'j':
		app.sel = min(len(app.procs) - 1, app.sel + 1)
	case nc.KEY_HOME, 'g':
		app.sel = 0
	case nc.KEY_END, 'G':
		app.sel = len(app.procs) - 1
	}
	return true
}

// RAM and swap are always pushed together, -1 when not read, so their columns align.
push_memory :: proc(app: ^App) {
	ram, ram_ok := sample_mem_used(&app.sampler)
	push(&app.ram, ram_ok ? f64(ram) / (1 << 20) : -1)
	swap, swap_ok := sample_swap_used()
	push(&app.swap, swap_ok ? f64(swap) / (1 << 20) : -1)
}

take_sample :: proc(app: ^App) {
	if pct, ok := sample_cpu(&app.sampler); ok {
		push(&app.cpu, pct)
	}
	push_memory(app)
	sample_procs(app)
}

// Poll timeout in ms: until the next live sample, and at most 100 ms while a scan runs.
poll_timeout :: proc(app: ^App) -> c.int {
	ms := -1
	if app.live {
		left := time.tick_diff(time.tick_now(), app.next_sample)
		ms = max(0, int(math.ceil(time.duration_milliseconds(left))))
	}
	if scan_active(app.scan) {
		ms = ms < 0 ? 100 : min(ms, 100)
	}
	return c.int(ms)
}

// Redraws on input, on the scan's wake byte, on each live sample, and every 100 ms
// while a scan runs.
run :: proc(app: ^App, wake_rd: posix.FD) {
	for quit_signal == .NONE {
		draw(app)
		fds := [2]posix.pollfd{{fd = posix.STDIN_FILENO, events = {.IN}}, {fd = wake_rd, events = {.IN}}}
		posix.poll(&fds[0], 2, poll_timeout(app)) // EINTR: fall through
		if app.live && time.tick_diff(app.next_sample, time.tick_now()) >= 0 {
			take_sample(app)
			app.next_sample = time.tick_add(app.next_sample, SAMPLE_INTERVAL)
			if time.tick_diff(app.next_sample, time.tick_now()) >= 0 {
				app.next_sample = time.tick_add(time.tick_now(), SAMPLE_INTERVAL) // fell behind, e.g. after sleep
			}
		}
		if .IN in fds[1].revents {
			buf: [16]byte
			posix.read(wake_rd, &buf[0], len(buf))
		}
		if !scan_active(app.scan) {
			scan_reap(app.scan) // join finished workers right away
		}
		got := false
		for {
			ch := nc.wgetch(app.win)
			if ch == nc.ERR {
				break
			}
			got = true
			if !handle_key(app, ch) {
				return
			}
		}
		// Readable stdin that yields no key means EOF; HUP/ERR/NVAL mean input is gone.
		if !got && (fds[0].revents & {.IN, .HUP, .ERR, .NVAL}) != {} {
			return
		}
	}
}

main :: proc() {
	root_arg := "."
	demo, scan_on := false, false
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "-version" || a == "--version":
			fmt.printfln("zmon %s (%s)", VERSION, nc.curses_version())
			return
		case a == "--demo" || a == "-demo":
			demo = true
		case a == "--scan" || a == "-scan":
			scan_on = true
		case a == "--scan-root" || a == "-scan-root":
			if i + 1 >= len(args) {
				fmt.eprintln(USAGE)
				os.exit(2)
			}
			i += 1
			root_arg, scan_on = args[i], true
		case strings.has_prefix(a, "--scan-root="):
			root_arg, scan_on = a[len("--scan-root="):], true
		case:
			fmt.eprintln(USAGE)
			os.exit(2)
		}
	}
	root: string
	if scan_on {
		root_err: string
		root, root_err = resolve_root(root_arg)
		if root_err != "" {
			fmt.eprintfln("zmon: --scan-root %q %s", root_arg, root_err)
			os.exit(2)
		}
	}

	pipe_fds: [2]posix.FD
	if posix.pipe(&pipe_fds) != .OK {
		fmt.eprintln("zmon: pipe failed")
		os.exit(1)
	}
	for fd in pipe_fds {
		posix.fcntl(fd, .SETFL, posix.O_Flags{.NONBLOCK})
		posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	}
	wake_wr = pipe_fds[1]
	scan := Scan {
		root = root,
	}
	if ms, ms_ok := strconv.parse_int(os.get_env("ZMON_SCAN_DELAY_MS", context.temp_allocator)); ms_ok && ms > 0 {
		scan.delay = time.Duration(ms) * time.Millisecond
	}

	app := App {
		live = !demo,
		scan = &scan,
		scan_on = scan_on,
		home = os.get_env("HOME", context.allocator),
	}
	if app.live {
		if !sampler_init(&app.sampler) {
			fmt.eprintln("zmon: cannot read macOS host statistics")
			os.exit(1)
		}
		app.mem_total = f64(app.sampler.mem_total) / (1 << 20)
		push_memory(&app) // CPU needs two readings; memory is instant
		app.t0 = time.tick_now()
		collector_init(&app.col)
		app.tree.flat = true // memory-first list; the first update selects its top row
		sample_procs(&app)
		app.next_sample = time.tick_add(time.tick_now(), SAMPLE_INTERVAL)
	} else {
		app.procs = DEMO_PROCS[:]
		app.mem_total = DEMO_MEM_TOTAL_MIB
		for i in 0 ..< SAMPLES {
			push(&app.cpu, demo_cpu(i))
			push(&app.ram, demo_ram_mib(i))
			push(&app.swap, demo_swap_mib(i))
		}
	}
	app.g = setup_locale()

	context.assertion_failure_proc = on_assert
	install_signals()
	app.win = nc.initscr() // exits with a message if the terminal is unusable
	curses_active = true
	nc.cbreak()
	nc.noecho()
	nc.keypad(app.win, true)
	nc.nodelay(app.win, true)
	nc.set_escdelay(25)
	nc.curs_set(0)
	install_winch() // after initscr, which installs the ncurses handler
	if os.get_env("NO_COLOR", context.temp_allocator) == "" && nc.has_colors() {
		nc.start_color()
		nc.use_default_colors()
		nc.init_pair(c.short(Pair.Ok), nc.COLOR_GREEN, -1)
		nc.init_pair(c.short(Pair.Warn), nc.COLOR_YELLOW, -1)
		nc.init_pair(c.short(Pair.Hot), nc.COLOR_RED, -1)
		nc.init_pair(c.short(Pair.Mem), nc.COLOR_BLUE, -1)
		nc.init_pair(c.short(Pair.Busy), nc.COLOR_CYAN, -1)
		nc.init_pair(c.short(Pair.Swap), nc.COLOR_MAGENTA, -1)
		app.colors = true
	}

	run(&app, pipe_fds[0])

	scan_stop(&scan) // q or a signal mid-scan: cancel, then join the workers
	restore_terminal()
	if quit_signal != .NONE {
		os.exit(128 + int(quit_signal))
	}
}
