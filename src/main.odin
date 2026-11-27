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
import "../fallback"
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
SWAP_LANE_MIN_W :: 30 // narrower MEM charts show swap only in the readout
SWAP_LANE_MIN_H :: 5 // rule + 2 RAM rows + swap label + 1 swap row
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
	// On the gray track of the tiles and ticker layouts (256 colors; else = the above).
	Track,
	Ok_T,
	Warn_T,
	Hot_T,
	Mem_T,
	Swap_T,
}

// Pair p on the gray track.
on_track :: proc(p: Pair) -> Pair {
	#partial switch p {
	case .Ok:
		return .Ok_T
	case .Warn:
		return .Warn_T
	case .Hot:
		return .Hot_T
	case .Mem:
		return .Mem_T
	case .Swap:
		return .Swap_T
	case .None:
		return .Track
	}
	return p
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
	braille: bool, // false: plots use ASCII by dot count
	marker: string,
	dot:    string,
	keys:   string,
	fold:   string,
	delta:  string,
	open:   string, // expanded tree node
	closed: string,
	up:     string, // "in parent < grandparent" in the search detail line
	hline:  string, // 100% rule
	dotted: string, // swap lane label row
	times:   string, // group count, "zsh ×7"
	down:    string, // active sort, "MEM ↓"
	atleast: string, // partial group total
}

UNICODE_GLYPHS :: Glyphs {
	braille = true,
	marker = "›",
	dot    = "·",
	keys   = "↑/↓",
	fold   = "←/→",
	delta  = "Δ",
	open   = "▾",
	closed = "▸",
	up     = "‹",
	hline  = "─",
	dotted = "┈",
	times   = "×",
	down    = "↓",
	atleast = "≥",
}

ASCII_GLYPHS :: Glyphs {
	braille = false,
	marker = ">",
	dot    = "-",
	keys   = "up/down",
	fold   = "left/right",
	delta  = "chg",
	open   = "-",
	closed = "+",
	up     = "<",
	hline  = "-",
	dotted = ".",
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
	swap_total:  f64, // MiB of swap files now; -1 = not read
	procs:       []Proc, // demo only; empty when live
	t0:          time.Tick,
	col:         Collector, // live only, with snap and tree
	snap:        [dynamic]ptree.Proc,
	psq:         Ps_Query, // live only: the ps fallback query
	psc:         fallback.Cache,
	ps_keys:     [dynamic]ptree.Key,
	ps_next_ns:  i64, // when the next ps query may start
	end:         End_State, // live only: K, ending one process
	users:       User_Names, // owner names by UID, looked up once each
	my_uid:      u32,
	layout:      Layout, // the top band: charts (default), tiles, or ticker
	layout_note: i64, // show "layout: ..." in the footer until this time
	track:       bool, // a gray track color is available (256 colors)
	insp:        Inspector, // live only: i, details and open files of one process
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

// Braille plots: a cell is 2 dot columns by 4 dot rows. A plot w cells wide has 2*w dot
// columns over the 60 s window, and h rows give h*4 levels. Values fill from the bottom.
@(rodata)
braille_bits := [2][4]u8{{0x01, 0x02, 0x04, 0x40}, {0x08, 0x10, 0x20, 0x80}} // [dot column][dot row from top]
BEFORE_HISTORY :: -2.0

// Value of dot column j out of d. The history holds the newest len(history) samples of
// the window, ending at the right edge. A dot column covers window samples
// [j*S/d, max(that+1, (j+1)*S/d)), so it repeats a sample when d > S and takes the max
// of several when d < S. Missing samples are -1 and lose to any reading; the result is
// BEFORE_HISTORY when the range is older than the history.
dot_value :: proc(history: []f64, j, d: int) -> f64 {
	a := j * SAMPLES / d
	b := max(a + 1, (j + 1) * SAMPLES / d)
	first := SAMPLES - len(history)
	v := BEFORE_HISTORY
	for i in max(a, first) ..< b {
		v = max(v, history[i - first])
	}
	return v
}

// Filled dot rows for a value: 0..h*4. A value above lo shows at least one dot.
dot_level :: proc(v, lo, hi: f64, h: int) -> int {
	e := int(math.round(clamp((v - lo) / (hi - lo), 0, 1) * f64(h * 4)))
	return v > lo && e == 0 ? 1 : e
}

braille_glyph :: proc(app: ^App, bits: u8) -> string {
	if app.g.braille {
		return fmt.tprintf("%c", rune(0x2800 + int(bits)))
	}
	switch n := card(transmute(bit_set[0 ..< 8;u8])bits); {
	case n >= 6:
		return "#"
	case n >= 3:
		return ":"
	}
	return "."
}

// Braille area plot of data on lo..hi. A nil level colors every cell with pair;
// otherwise each cell gets level(the higher of its two values). A cell with a missing
// sample shows a dim "?" on the bottom row. With guide, an even h >= 4 gets a dim dotted
// line in the empty cells of the row whose bottom edge is the middle (50%).
draw_braille :: proc(app: ^App, y, x, w, h: int, data: []f64, lo, hi: f64, pair: Pair, level: proc(v: f64) -> Pair = nil, guide := false, track := false) {
	if w <= 0 || h <= 0 {
		return
	}
	if track && app.track {
		blank := strings.repeat(" ", w, context.temp_allocator)
		for r in 0 ..< h {
			put(app, y + r, x, blank, w, attr_of(app, .Track))
		}
	}
	guide_row := guide && app.g.braille && h >= 4 && h % 2 == 0 ? h / 2 - 1 : -1
	d := 2 * w
	for cx in 0 ..< w {
		vs := [2]f64{dot_value(data, 2 * cx, d), dot_value(data, 2 * cx + 1, d)}
		if vs[0] == -1 || vs[1] == -1 {
			put(app, y + h - 1, x + cx, "?", 1, nc.A_DIM | (track ? attr_of(app, .Track) : 0))
			continue
		}
		lv: [2]int
		vmax := BEFORE_HISTORY
		for v, side in vs {
			if v >= 0 {
				lv[side] = dot_level(v, lo, hi, h)
				vmax = max(vmax, v)
			}
		}
		cp := level != nil && vmax >= 0 ? level(vmax) : pair
		attr := attr_of(app, track ? on_track(cp) : cp)
		for r in 0 ..< h {
			bits: u8
			for side in 0 ..< 2 {
				for dr in 0 ..< 4 {
					if (h - 1 - r) * 4 + (4 - dr) <= lv[side] {
						bits |= braille_bits[side][dr]
					}
				}
			}
			if bits != 0 {
				put(app, y + r, x + cx, braille_glyph(app, bits), 1, attr)
			} else if r == guide_row {
				put(app, y + r, x + cx, app.g.dotted, 1, nc.A_DIM)
			}
		}
	}
}

// A dim line across the plot width with a label at its right end: "──── 100%".
draw_rule :: proc(app: ^App, y, x, w: int, fill, label: string, attr: c.int = nc.A_DIM) {
	n := w - len(label) - 1
	if n <= 0 {
		put(app, y, x, label, w, nc.A_DIM)
		return
	}
	put(app, y, x, strings.repeat(fill, n, context.temp_allocator), n, attr)
	put(app, y, x + n + 1, label, len(label), nc.A_DIM)
}

// Percent plot: a "100%" rule above the dots (h >= 3), so a value at 100% fills the top
// dot row and never covers the rule. Below 3 rows, dots only.
draw_pct_plot :: proc(app: ^App, y, x, w, h: int, data: []f64, pair: Pair, level: proc(v: f64) -> Pair = nil) {
	if h >= 3 {
		draw_rule(app, y, x, w, app.g.hline, "100%")
		draw_braille(app, y + 1, x, w, h - 1, data, 0, 100, pair, level, guide = true)
	} else {
		draw_braille(app, y, x, w, h, data, 0, 100, pair, level)
	}
}

// Swap lane scale: whole GiB, at least 1, covering the swap files' size and the window
// peak. Swap has no fixed total, so this is a scale, not a percent.
swap_ceiling_gib :: proc(total, peak: f64) -> int {
	return max(1, int(math.ceil(max(total, peak, 0) / 1024)))
}

// "swap 600 MiB  peak 1.2 GiB ┈┈┈┈ 2G": the label row above the swap dots. The peak is
// dropped first when the row is short; the scale label always stays.
draw_swap_label :: proc(app: ^App, y, x, w: int, now, peak: f64, ceil_gib: int) {
	right := fmt.tprintf("%dG", ceil_gib)
	left := fmt.tprintf(" %s", fmt_swap(now))
	if pk := fmt.tprintf("  peak %s", fmt_swap(peak)); 4 + strings.rune_count(left) + strings.rune_count(pk) + 5 + len(right) <= w {
		left = strings.concatenate({left, pk}, context.temp_allocator)
	}
	put(app, y, x, "swap", w, nc.A_BOLD | attr_of(app, .Swap))
	put(app, y, x + 4, left, w - 4)
	used := 4 + strings.rune_count(left) + 1
	if used < x + w {
		draw_rule(app, y, x + used, w - used, app.g.dotted, right)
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
		draw_pct_plot(app, y + 1, x, w, h, data, .Ok, cpu_pair)
		return
	}
	data := samples(&app.ram)
	if len(data) == 0 {
		put(app, y, x, "MEM", w, nc.A_BOLD)
		put(app, y, x + 4, "unavailable", w - 4, nc.A_DIM)
		return
	}
	swap := samples(&app.swap)
	lane := w >= SWAP_LANE_MIN_W && h >= SWAP_LANE_MIN_H && len(swap) == len(data)
	draw_mem_readout(app, y, x, w, data, swap, with_swap = !lane)
	// Share of physical RAM on a fixed 0-100% scale, like CPU. Swap is disk, not part of
	// that share, so it gets its own labeled lane and GiB scale under the RAM dots.
	pct := make([]f64, len(data), context.temp_allocator)
	for v, i in data {
		pct[i] = mem_pct(v, app.mem_total)
	}
	if !lane {
		draw_pct_plot(app, y + 1, x, w, h, pct, .Mem)
		return
	}
	swap_rows := h >= 7 ? 2 : 1
	ram_rows := h - 2 - swap_rows
	draw_rule(app, y + 1, x, w, app.g.hline, "100%")
	draw_braille(app, y + 2, x, w, ram_rows, pct, 0, 100, .Mem, guide = true)
	peak := -1.0
	for v in swap {
		peak = max(peak, v)
	}
	ceil_gib := swap_ceiling_gib(app.swap_total, peak)
	ly := y + 2 + ram_rows
	draw_swap_label(app, ly, x, w, swap[len(swap) - 1], peak, ceil_gib)
	draw_braille(app, ly + 1, x, w, swap_rows, swap, 0, f64(ceil_gib) * 1024, .Swap)
}

// MEM readout in priority order: RAM %, GiB used of total, swap (with its window peak,
// else alone; only with_swap, when there is no swap lane), RAM change in the window.
// Each part is drawn whole; the first that does not fit ends the line.
draw_mem_readout :: proc(app: ^App, y, x, w: int, ram, swap: []f64, with_swap: bool) {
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
		{},
		{now >= 0 && first >= 0 ? fmt.tprintf("  %+.1f GiB in window", (now - first) / 1024) : "", "", 0},
	}
	if with_swap {
		parts[2] = {swap_peak >= 0 ? fmt.tprintf("  swap %s  peak %s", fmt_swap(swap_now), fmt_swap(swap_peak)) : "", fmt.tprintf("  swap %s", fmt_swap(swap_now)), attr_of(app, .Swap)}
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
		} else if app.insp.open {
			put(app, rows - 1, 0, inspector_footer(app), cols, nc.A_DIM)
		} else if !draw_end_footer(app, rows - 1, cols) && !draw_layout_note(app, rows - 1, cols) {
			view := app.tree.flat ? "" : fmt.tprintf("%s fold  ", app.g.fold)
			put(app, rows - 1, 0, fmt.tprintf("%s select  %sm/c sort  t %s  i inspect  / search  %sq quit  K end process  v layout", app.g.keys, view, app.tree.flat ? "tree" : "list", scan_keys), cols, nc.A_DIM)
		}
	} else {
		put(app, 0, 0, fmt.tprintf("DEMO DATA %s fixture, not live", app.g.dot), cols, attr_of(app, .Warn))
		body_y, body_h = 1, rows - 2
		if !draw_layout_note(app, rows - 1, cols) {
			footer := fmt.tprintf("%s select  %sq quit  v layout  %s %d/%d %s", app.g.keys, scan_keys, app.g.dot, app.sel + 1, len(app.procs), app.procs[app.sel].name)
			put(app, rows - 1, 0, footer, cols, nc.A_DIM)
		}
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
	if app.layout != .Charts {
		band_room := app.live ? body_h - BAND_LIST_MIN : body_h - (1 + len(app.procs))
		used = draw_band(app, body_y, band_room, cols)
	} else if room >= blocks {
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
	} else if app.live && app.insp.open {
		draw_inspector(app, body_y + used, body_h - used, cols)
	} else if app.live {
		draw_tree(app, body_y + used, body_h - used, cols)
	} else {
		draw_table(app, body_y + used, body_h - used, cols)
	}
}

USAGE :: "usage: zmon [--demo] [--layout charts|tiles|ticker] [--scan | --scan-root PATH] [-version]"

// "layout: tiles · v: charts, tiles, ticker" in the footer for 3 s after v.
draw_layout_note :: proc(app: ^App, y, cols: int) -> bool {
	if mono_ns(app) > app.layout_note {
		return false
	}
	put(app, y, 0, fmt.tprintf("layout: %s %s v: charts, tiles, ticker", LAYOUT_NAMES[app.layout], app.g.dot), cols, nc.A_BOLD)
	return true
}

// Handle one key. Returns false to quit.
handle_key :: proc(app: ^App, ch: c.int) -> bool {
	if app.searching {
		handle_search_key(app, ch)
		return true
	}
	if app.end.stage != .None {
		end_key(app, ch) // a K step is open: every key answers it, q included
		return true
	}
	if app.insp.open {
		inspector_key(app, ch) // q, esc, i: back; no list keys, no K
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
	case 'v':
		app.layout = Layout((int(app.layout) + 1) % len(Layout))
		app.layout_note = mono_ns(app) + 3_000_000_000
	}
	if app.live {
		t := &app.tree
		switch ch {
		case 'K':
			end_begin(app)
		case 'i':
			inspector_open(app)
		case '/':
			app.searching = true
			ptree.search_set(t, &app.search, "")
		case 'm':
			ptree.set_sort(t, .Mem, mono_ns(app))
		case 'c':
			ptree.set_sort(t, .Cpu, mono_ns(app))
		case 't':
			ptree.set_flat(t, !t.flat, mono_ns(app))
		}
		// Row navigation holds the automatic rerank for 5 s, so rows stay put.
		switch ch {
		case nc.KEY_UP, 'k', nc.KEY_DOWN, 'j', nc.KEY_PPAGE, nc.KEY_NPAGE, nc.KEY_HOME, 'g', nc.KEY_END, 'G', nc.KEY_RIGHT, 'l', nc.KEY_LEFT, 'h', nc.KEY_ENTER, '\n', '\r', ' ':
			ptree.navigated(t, mono_ns(app))
		}
		switch ch {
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
	swap, swap_total, swap_ok := sample_swap()
	push(&app.swap, swap_ok ? f64(swap) / (1 << 20) : -1)
	app.swap_total = swap_ok ? f64(swap_total) / (1 << 20) : -1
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
	if left := app.layout_note - mono_ns(app); left > 0 {
		lm := int(left / 1_000_000) + 1 // redraw when the layout note ends
		ms = ms < 0 ? lm : min(ms, lm)
	}
	if scan_active(app.scan) || ps_active(&app.psq) || end_active(app) || insp_busy(app) {
		ms = ms < 0 ? 100 : min(ms, 100) // also catches the ps timeout and its reaping
	}
	return c.int(ms)
}

// Redraws on input, on the scan's wake byte, on each live sample, and every 100 ms
// while a scan runs.
run :: proc(app: ^App, wake_rd: posix.FD) {
	for quit_signal == .NONE {
		draw(app)
		// fds[2] is the running ps query's output; -1 (ignored by poll) when none runs.
		fds := [3]posix.pollfd{{fd = posix.STDIN_FILENO, events = {.IN}}, {fd = wake_rd, events = {.IN}}, {fd = app.psq.fd, events = {.IN}}}
		posix.poll(&fds[0], 3, poll_timeout(app)) // EINTR: fall through
		service_ps(app) // before sampling, so a finished query feeds this sample
		service_end(app)
		service_inspector(app)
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
	if len(os.args) > 1 && os.args[1] == APP_HELPER_FLAG {
		os.exit(app_helper_main(os.args[2:]))
	}
	root_arg := "."
	demo, scan_on := false, false
	layout := Layout.Charts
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
		case a == "--layout" || strings.has_prefix(a, "--layout="):
			name := a[min(len(a), len("--layout=")):]
			if a == "--layout" {
				if i + 1 >= len(args) {
					fmt.eprintln(USAGE)
					os.exit(2)
				}
				i += 1
				name = args[i]
			}
			l, ok := layout_of(name)
			if !ok {
				fmt.eprintfln("zmon: unknown layout %q (charts, tiles, ticker)", name)
				os.exit(2)
			}
			layout = l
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
		layout = layout,
		home = os.get_env("HOME", context.allocator),
	}
	app.psq.fd = -1
	app.my_uid = u32(posix.getuid())
	insp_delay: time.Duration
	if ms, ok := strconv.parse_int(os.get_env("ZMON_INSPECT_DELAY_MS", context.temp_allocator)); ok && ms > 0 {
		insp_delay = time.Duration(ms) * time.Millisecond // test hook: a slow read
	}
	inspector_init(&app, insp_delay)
	end_init(&app)
	app.psq.bin = PS_BIN
	if bin := os.get_env("ZMON_PS_BIN", context.allocator); strings.has_prefix(bin, "/") {
		app.psq.bin = bin // test hook: a fake ps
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
		app.swap_total = DEMO_SWAP_TOTAL_MIB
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
		track_bg := c.short(-1)
		if nc.COLORS >= 256 {
			track_bg, app.track = 236, true // xterm-256 gray
		}
		nc.init_pair(c.short(Pair.Track), -1, track_bg)
		nc.init_pair(c.short(Pair.Ok_T), nc.COLOR_GREEN, track_bg)
		nc.init_pair(c.short(Pair.Warn_T), nc.COLOR_YELLOW, track_bg)
		nc.init_pair(c.short(Pair.Hot_T), nc.COLOR_RED, track_bg)
		nc.init_pair(c.short(Pair.Mem_T), nc.COLOR_BLUE, track_bg)
		nc.init_pair(c.short(Pair.Swap_T), nc.COLOR_MAGENTA, track_bg)
		app.colors = true
	}

	run(&app, pipe_fds[0])

	scan_stop(&scan) // q or a signal mid-scan: cancel, then join the workers
	ps_destroy(&app.psq) // a running ps query is killed and reaped
	end_destroy(&app) // and a running app helper
	inspector_quit(&app)
	user_names_destroy(&app.users)
	restore_terminal()
	if quit_signal != .NONE {
		os.exit(128 + int(quit_signal))
	}
}
