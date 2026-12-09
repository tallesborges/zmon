package zmon

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"

import nc "../curses"
import "../disk"

// The top band: CPU, memory, and swap over the last 60 s (1 s samples), in one of two
// layouts. tiles is the default; --layout ticker starts with the other, and v switches.
// Both read the same histories, so switching keeps everything else as it is.
//
//   tiles (J): CPU, MEM, swap, and live also DISK (free space on the scan root's volume),
//     each with a large number (a 3x5 dot font in half blocks, 3 rows), its context, and
//     one row under it: the CPU and swap history as a braille line on a gray track, the
//     MEM share and the disk's share not free as meters, swap on its own GiB scale (see
//     swap_ceiling_gib). 5 rows. Narrower than TILES4_WIDE_MIN (live) the four tiles sit
//     2x2, 2 rows each; narrower than TILES_WIDE_MIN (demo) the three stack, 3 rows each.
//   ticker (K): everything on one line (two below 96 columns, three below 50), like a
//     status bar, so the process list gets the rows back.
//
// Live, tiles are boxed (P3): each tile a titled frame, 6 rows (4 boxes side by side) or
// 8 (2x2 below TILES4_WIDE_MIN); a short pane falls back to the unboxed tiles, then the
// ticker. On Disk, the inspector, and search a rule under the band names the two views,
// 1 processes and 2 disk; the current one is heavy. On the process list the views are
// in the list's top border instead. If the pane is too short for a layout, the next
// smaller form is used.

Layout :: enum {
	Tiles,
	Ticker,
}

LAYOUT_NAMES := [Layout]string {
	.Tiles  = "tiles",
	.Ticker = "ticker",
}

layout_of :: proc(name: string) -> (Layout, bool) {
	for n, l in LAYOUT_NAMES {
		if n == name {
			return l, true
		}
	}
	return .Tiles, false
}

TILES_WIDE_MIN :: 54
TILES4_WIDE_MIN :: 80 // four tiles of 17 columns: "DISK free of 926G"
BOXED_SLACK :: 4
TICKER_ONE_MIN :: 96
TICKER_TWO_MIN :: 50
BAND_LIST_MIN :: 5 // rows the band leaves the list (header, 3 rows, detail)

// 3x5 dot font: each digit is 3 columns, 5 dot rows, drawn 2 dot rows per terminal row.
@(rodata)
big_font := [?]struct {
	ch:   u8,
	rows: [5]string,
} {
	{'0', {"111", "101", "101", "101", "111"}},
	{'1', {"010", "110", "010", "010", "111"}},
	{'2', {"111", "001", "111", "100", "111"}},
	{'3', {"111", "001", "111", "001", "111"}},
	{'4', {"101", "101", "111", "001", "001"}},
	{'5', {"111", "100", "111", "001", "111"}},
	{'6', {"111", "100", "111", "101", "111"}},
	{'7', {"111", "001", "001", "001", "001"}},
	{'8', {"111", "101", "111", "101", "111"}},
	{'9', {"111", "101", "111", "001", "111"}},
	{'%', {"101", "001", "010", "100", "101"}},
	{'.', {"0", "0", "0", "0", "1"}},
	{'G', {"111", "100", "101", "101", "111"}},
	{'M', {"101", "111", "111", "101", "101"}},
	{'-', {"000", "000", "111", "000", "000"}},
	{'T', {"111", "010", "010", "010", "010"}},
}

@(private = "file")
glyph_of :: proc(ch: u8) -> (rows: [5]string, ok: bool) {
	for g in big_font {
		if g.ch == ch {
			return g.rows, true
		}
	}
	return
}

big_width :: proc(s: string) -> int {
	w := 0
	for i in 0 ..< len(s) {
		if rows, ok := glyph_of(s[i]); ok {
			w += len(rows[0]) + 1
		}
	}
	return max(0, w - 1)
}

// Draws s in the dot font at (y, x), 3 rows. Returns the width.
draw_big :: proc(app: ^App, y, x: int, s: string, attr: c.int) -> int {
	cx := x
	for i in 0 ..< len(s) {
		rows, ok := glyph_of(s[i])
		if !ok {
			continue
		}
		gw := len(rows[0])
		for col in 0 ..< gw {
			for r in 0 ..< 3 {
				top := rows[2 * r][col] == '1'
				bot := 2 * r + 1 < 5 && rows[2 * r + 1][col] == '1'
				g := ""
				switch {
				case top && bot:
					g = app.g.braille ? "█" : "#"
				case top:
					g = app.g.braille ? "▀" : "\""
				case bot:
					g = app.g.braille ? "▄" : "_"
				}
				if g != "" {
					put(app, y + r, cx + col, g, 1, attr)
				}
			}
		}
		cx += gw + 1
	}
	return cx - x - 1
}

// Meter: the share frac of w cells, filled from the left in eighths, on the gray track;
// the track's end is 100%. Without a track color, the empty part is dim dots.
draw_meter :: proc(app: ^App, y, x, w: int, frac: f64, pair: Pair) {
	if w <= 0 {
		return
	}
	full := clamp(frac, 0, 1) * f64(w)
	left_eighths := [9]string{"", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"}
	for cx in 0 ..< w {
		e := int(math.round(clamp(full - f64(cx), 0, 1) * 8))
		switch {
		case !app.g.braille:
			put(app, y, x + cx, e >= 4 ? "#" : "-", 1, e >= 4 ? attr_of(app, pair) : nc.A_DIM)
		case e > 0:
			put(app, y, x + cx, left_eighths[e], 1, attr_of(app, on_track(pair)))
		case app.track:
			put(app, y, x + cx, " ", 1, attr_of(app, .Track))
		case:
			put(app, y, x + cx, app.g.dot, 1, nc.A_DIM)
		}
	}
}

// "600M", "1.2G", "0", "-".
fmt_swap_short :: proc(mib: f64) -> string {
	switch {
	case mib < 0:
		return "-"
	case mib == 0:
		return "0"
	case mib < 999.5:
		return fmt.tprintf("%.0fM", mib)
	}
	return fmt.tprintf("%.1fG", mib / 1024)
}

// The values the band shows, from the histories. Negative: unknown.
Band_Values :: struct {
	cpu:      []f64,
	ram_pct:  []f64,
	swap:     []f64,
	cpu_now:  f64,
	cpu_peak: f64,
	mem_pct:  f64,
	used_gib: f64,
	tot_gib:  f64,
	delta:    f64, // GiB over the window; valid when has_delta
	has_delta: bool,
	swap_now: f64,
	swap_pk:  f64,
	ceil_gib: int,
	vol:      ^Volume,
}

band_values :: proc(app: ^App) -> (v: Band_Values) {
	v.cpu = samples(&app.cpu)
	ram := samples(&app.ram)
	v.swap = samples(&app.swap)
	v.cpu_now, v.cpu_peak = -1, -1
	if len(v.cpu) > 0 {
		v.cpu_now = v.cpu[len(v.cpu) - 1]
		for x in v.cpu {
			v.cpu_peak = max(v.cpu_peak, x)
		}
	}
	pct := make([]f64, len(ram), context.temp_allocator)
	first := -1.0
	for x, i in ram {
		pct[i] = mem_pct(x, app.mem_total)
		if first < 0 && x >= 0 {
			first = x
		}
	}
	v.ram_pct = pct
	v.mem_pct, v.used_gib = -1, -1
	if len(ram) > 0 && ram[len(ram) - 1] >= 0 {
		now := ram[len(ram) - 1]
		v.mem_pct, v.used_gib = mem_pct(now, app.mem_total), now / 1024
		v.delta, v.has_delta = (now - first) / 1024, first >= 0
	}
	v.tot_gib = app.mem_total / 1024
	v.swap_now, v.swap_pk = -1, -1
	if len(v.swap) > 0 {
		v.swap_now = v.swap[len(v.swap) - 1]
		for x in v.swap {
			v.swap_pk = max(v.swap_pk, x)
		}
	}
	v.ceil_gib = swap_ceiling_gib(app.swap_total, v.swap_pk)
	v.vol = &app.vol
	return
}

@(private = "file")
pct_text :: proc(p: f64) -> string {
	return p < 0 ? "-" : fmt.tprintf("%.0f%%", p)
}

Tile :: struct {
	label, ctx, ctx2, big: string,
	label_attr, big_attr:  c.int,
	which:                 enum {
		Cpu,
		Mem,
		Swap,
		Disk,
	},
	mini_label, mini_ctx:  string, // in the 2x2 band
}

@(private = "file")
tiles_of :: proc(app: ^App, v: ^Band_Values) -> [4]Tile {
	cpu_pr := v.cpu_now >= 0 ? cpu_pair(v.cpu_now) : Pair.None
	mem_ctx := v.used_gib >= 0 ? fmt.tprintf("%.1f of %.0fG", v.used_gib, v.tot_gib) : "not read"
	mem_ctx2 := v.has_delta ? fmt.tprintf("%+.1fG/60s", v.delta) : ""
	swap_ctx := "not read"
	switch {
	case v.swap_pk > 0:
		swap_ctx = fmt.tprintf("peak %s", fmt_swap_short(v.swap_pk))
	case v.swap_pk == 0:
		swap_ctx = "none in 60 s"
	}
	swap_attr := v.swap_now > 0 ? attr_of(app, .Swap) : nc.A_DIM
	vol := v.vol
	disk_big, disk_ctx, disk_mini := "-", "not read", "not read"
	if vol.ok {
		total := disk.fmt_short(vol.n.total)
		disk_big, disk_ctx, disk_mini = disk.fmt_short(vol.n.avail), fmt.tprintf("of %s", total), fmt.tprintf("free/%s", total)
	}
	return {
		{"CPU", v.cpu_now >= 0 ? fmt.tprintf("peak %.0f%%", v.cpu_peak) : "sampling", "", pct_text(v.cpu_now), nc.A_BOLD | attr_of(app, cpu_pr), attr_of(app, cpu_pr), .Cpu, "CPU", v.cpu_now >= 0 ? fmt.tprintf("pk %.0f%%", v.cpu_peak) : "sampling"},
		{"MEM", mem_ctx, mem_ctx2, pct_text(v.mem_pct), nc.A_BOLD | attr_of(app, .Mem), attr_of(app, .Mem), .Mem, "MEM", v.used_gib >= 0 ? fmt.tprintf("%.1f/%.0fG", v.used_gib, v.tot_gib) : "not read"},
		{"swap", swap_ctx, fmt.tprintf("of %dG", v.ceil_gib), fmt_swap_short(v.swap_now), nc.A_BOLD | (v.swap_pk > 0 ? attr_of(app, .Swap) : nc.A_DIM), swap_attr, .Swap, "swap", v.swap_pk > 0 ? fmt.tprintf("pk %s", fmt_swap_short(v.swap_pk)) : (v.swap_pk == 0 ? "none 60s" : "not read")},
		{"DISK free", disk_ctx, "", disk_big, nc.A_BOLD | attr_of(app, .Disk), vol.ok ? attr_of(app, .Disk) : nc.A_DIM, .Disk, "DISK", disk_mini},
	}
}

@(private = "file")
tile_line :: proc(app: ^App, y, x, w: int, t: ^Tile, v: ^Band_Values) {
	switch t.which {
	case .Cpu:
		draw_braille(app, y, x, w, 1, v.cpu, 0, 100, .Ok, cpu_pair, track = true)
	case .Mem:
		draw_meter(app, y, x, w, max(v.mem_pct, 0) / 100, .Mem)
	case .Swap:
		draw_braille(app, y, x, w, 1, v.swap, 0, f64(v.ceil_gib) * 1024, .Swap, track = true)
	case .Disk:
		if v.vol.ok {
			draw_meter(app, y, x, w, disk.not_free(v.vol.n), .Disk)
		} else {
			draw_meter(app, y, x, w, 0, .Disk)
		}
	}
}

// n tiles side by side (3, or 4 with DISK), 5 rows: label and context, the number (3
// rows; the second context on its last row), and the line or meter. Returns the tile
// width and the gap, for the view rule.
@(private = "file")
draw_tiles_wide :: proc(app: ^App, y, cols, n: int, v: ^Band_Values) -> (tw, gap: int) {
	gap = 3
	tw = (cols - (n - 1) * gap) / n
	all := tiles_of(app, v)
	for &t, i in all[:n] {
		x := i * (tw + gap)
		if i > 0 {
			for r in 0 ..< 5 {
				put(app, y + r, x - 2, app.g.braille ? "│" : "|", 1, nc.A_DIM)
			}
		}
		put(app, y, x, t.label, tw, t.label_attr)
		if len(t.label) + 1 + strings.rune_count(t.ctx) <= tw {
			put(app, y, x + tw - strings.rune_count(t.ctx), t.ctx, tw, nc.A_DIM)
		}
		bw := draw_big(app, y + 1, x, t.big, t.big_attr)
		if t.ctx2 != "" && bw + 2 + strings.rune_count(t.ctx2) <= tw {
			put(app, y + 3, x + tw - strings.rune_count(t.ctx2), t.ctx2, tw, nc.A_DIM)
		}
		tile_line(app, y + 4, x, tw, &t, v)
	}
	return
}

// Live, narrower than TILES4_WIDE_MIN: the four tiles 2x2, 2 rows each: "CPU 38%" with
// the context at the right, then the line or meter. A rule between the columns.
@(private = "file")
draw_tiles_mini :: proc(app: ^App, y, cols: int, v: ^Band_Values) {
	tw := (cols - 2) / 2
	tiles := tiles_of(app, v)
	for &t, i in tiles {
		x := (i % 2) * (tw + 2)
		ty := y + 2 * (i / 2)
		w := i % 2 == 0 ? tw : cols - x
		if i % 2 == 1 {
			for r in 0 ..< 2 {
				put(app, ty + r, x - 1, app.g.braille ? "│" : "|", 1, nc.A_DIM)
			}
		}
		put(app, ty, x, t.mini_label, w, t.label_attr)
		vx := x + len(t.mini_label) + 1
		put(app, ty, vx, t.big, x + w - vx, nc.A_BOLD | t.big_attr)
		cx := vx + len(t.big)
		if cx + 1 + strings.rune_count(t.mini_ctx) <= x + w {
			put(app, ty, x + w - strings.rune_count(t.mini_ctx), t.mini_ctx, w, nc.A_DIM)
		}
		tile_line(app, ty + 1, x, w, &t, v)
	}
}

// Live tiles in titled frames. Wide: 4 boxes of 6 rows, the label in the top border and
// the context at its right; inside, the number (with the second context on its last
// row) and the line. Narrow: 2x2 boxes of 4 rows titled "CPU 38%", the context, then
// the line. Returns the rows used.
@(private = "file")
draw_tiles_boxed :: proc(app: ^App, y, cols: int, v: ^Band_Values) -> int {
	tiles := tiles_of(app, v)
	if cols >= TILES4_WIDE_MIN {
		w := cols / 4
		for &t, i in tiles {
			x := i * w
			bw := i == 3 ? cols - x : w
			iw := bw - 4
			title := []Seg{{t.label, t.label_attr}}
			if t.which == .Disk {
				title = {{"DISK", t.label_attr}, {" free", nc.A_DIM}}
			}
			draw_frame(app, y, x, bw, 6, title, {{t.ctx, nc.A_DIM}}, nil)
			bwid := draw_big(app, y + 1, x + 2, t.big, t.big_attr)
			if t.ctx2 != "" && bwid + 2 + strings.rune_count(t.ctx2) <= iw {
				put(app, y + 3, x + 2 + iw - strings.rune_count(t.ctx2), t.ctx2, iw, nc.A_DIM)
			}
			tile_line(app, y + 4, x + 2, iw, &t, v)
		}
		return 6
	}
	w := cols / 2
	for &t, i in tiles {
		x := (i % 2) * w
		ty := y + 4 * (i / 2)
		bw := i % 2 == 1 ? cols - w : w
		iw := bw - 4
		draw_frame(app, ty, x, bw, 4, {{t.mini_label, t.label_attr}, {fmt.tprintf(" %s", t.big), nc.A_BOLD | t.big_attr}}, nil, nil)
		ctx := t.ctx
		if t.which == .Disk && v.vol.ok {
			ctx = fmt.tprintf("free %s", t.ctx)
		}
		put(app, ty + 1, x + 2, ctx, iw, nc.A_DIM)
		tile_line(app, ty + 2, x + 2, iw, &t, v)
	}
	return 8
}

// Narrow panes: the tiles stack, 3 rows each: the number on the left; the label and
// context, the second context, and the line on its right.
@(private = "file")
draw_tiles_stacked :: proc(app: ^App, y, cols: int, v: ^Band_Values) {
	all := tiles_of(app, v)
	tiles := all[:3]
	bw_max := 0
	for &t in tiles {
		bw_max = max(bw_max, big_width(t.big))
	}
	for &t, i in tiles {
		ty := y + 3 * i
		draw_big(app, ty, 0, t.big, t.big_attr)
		rx := bw_max + 2
		rw := cols - rx
		if rw <= 0 {
			continue
		}
		put(app, ty, rx, t.label, rw, t.label_attr)
		put(app, ty, rx + len(t.label) + 1, t.ctx, rw - len(t.label) - 1, nc.A_DIM)
		put(app, ty + 1, rx, t.ctx2, rw, nc.A_DIM)
		if rw >= 6 {
			tile_line(app, ty + 2, rx, rw, &t, v)
		}
	}
}

// --- ticker ---

@(private = "file")
ticker_cpu :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	pr := v.cpu_now >= 0 ? cpu_pair(v.cpu_now) : Pair.None
	put(app, y, x, "CPU", w, nc.A_BOLD | attr_of(app, pr))
	put(app, y, x + 3, fit(pct_text(v.cpu_now), 5, right = true), w - 3)
	tail := v.cpu_peak >= 0 ? fmt.tprintf(" pk %.0f%%", v.cpu_peak) : ""
	gw := w - 9 - 8
	if gw < 4 {
		tail, gw = "", w - 9
	}
	if gw >= 4 {
		draw_braille(app, y, x + 9, gw, 1, v.cpu, 0, 100, .Ok, cpu_pair, track = true)
	}
	if tail != "" {
		put(app, y, x + w - 8, tail, 8, nc.A_DIM)
	}
}

@(private = "file")
ticker_mem :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	put(app, y, x, "MEM", w, nc.A_BOLD | attr_of(app, .Mem))
	put(app, y, x + 3, fit(pct_text(v.mem_pct), 5, right = true), w - 3)
	tail := v.used_gib >= 0 ? fmt.tprintf(" %.1f/%.0fG", v.used_gib, v.tot_gib) : ""
	gw := w - 9 - strings.rune_count(tail)
	if gw < 4 {
		tail, gw = "", w - 9
	}
	if gw >= 4 {
		draw_meter(app, y, x + 9, gw, max(v.mem_pct, 0) / 100, .Mem)
	}
	put(app, y, x + w - strings.rune_count(tail), tail, strings.rune_count(tail), nc.A_DIM)
}

// "disk 70G free": free space on the scan root's volume.
@(private = "file")
ticker_disk :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	put(app, y, x, "disk", w, nc.A_BOLD | attr_of(app, .Disk))
	if !v.vol.ok {
		put(app, y, x + 4, " -", w - 4, nc.A_DIM)
		return
	}
	t := strings.concatenate({" ", disk.fmt_short(v.vol.n.avail)}, context.temp_allocator)
	put(app, y, x + 4, t, w - 4)
	put(app, y, x + 4 + len(t), " free", w - 4 - len(t), nc.A_DIM)
}

DISK_TICKER_W :: 14 // "disk 1.2T free"

// "swap 1.0G ⣀⣤⣶" (a short line only when the window had swap), or "swap 0".
@(private = "file")
ticker_swap :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	used := v.swap_pk > 0
	put(app, y, x, "swap", w, nc.A_BOLD | (used ? attr_of(app, .Swap) : nc.A_DIM))
	t := strings.concatenate({" ", fmt_swap_short(v.swap_now)}, context.temp_allocator)
	put(app, y, x + 4, t, w - 4, used ? 0 : nc.A_DIM)
	if used {
		gx := x + 4 + len(t) + 1
		draw_braille(app, y, gx, min(x + w - gx, 12), 1, v.swap, 0, f64(v.ceil_gib) * 1024, .Swap, track = true)
	}
}

ticker_rows :: proc(cols: int) -> int {
	switch {
	case cols >= TICKER_ONE_MIN:
		return 1
	case cols >= TICKER_TWO_MIN:
		return 2
	}
	return 3
}

// with_disk (live): the disk segment after swap, behind its own bar.
@(private = "file")
draw_ticker :: proc(app: ^App, y, cols: int, v: ^Band_Values, with_disk: bool) {
	bar := app.g.braille ? "│" : "|"
	swap_w := v.swap_pk > 0 ? 18 : 6
	disk_w := with_disk ? DISK_TICKER_W + 3 : 0 // with its bar
	switch ticker_rows(cols) {
	case 1:
		rest := cols - swap_w - 6 - disk_w
		cw := rest * 56 / 100
		mw := rest - cw
		ticker_cpu(app, y, 0, cw, v)
		put(app, y, cw + 1, bar, 1, nc.A_DIM)
		ticker_mem(app, y, cw + 3, mw, v)
		put(app, y, cw + 3 + mw + 1, bar, 1, nc.A_DIM)
		ticker_swap(app, y, cols - swap_w - disk_w, swap_w, v)
	case 2:
		ticker_cpu(app, y, 0, cols, v)
		ticker_mem(app, y + 1, 0, cols - swap_w - 3 - disk_w, v)
		put(app, y + 1, cols - swap_w - 2 - disk_w, bar, 1, nc.A_DIM)
		ticker_swap(app, y + 1, cols - swap_w - disk_w, swap_w, v)
	case:
		ticker_cpu(app, y, 0, cols, v)
		ticker_mem(app, y + 1, 0, cols, v)
		ticker_swap(app, y + 2, 0, cols - disk_w, v)
	}
	if with_disk {
		dy := y + ticker_rows(cols) - 1
		put(app, dy, cols - DISK_TICKER_W - 2, bar, 1, nc.A_DIM)
		ticker_disk(app, dy, cols - DISK_TICKER_W, DISK_TICKER_W, v)
	}
}

// "━━ 1 processes ━━━━━━━━━━  ── 2 disk ─────": the views, the current one heavy and
// bright, the other light and faint. split: where the processes part ends (under the
// CPU, MEM, and swap tiles when they are wide); the disk part starts 2 columns later.
draw_view_rule :: proc(app: ^App, y, cols, split: int) {
	seg :: proc(app: ^App, y, x0, x1: int, on: bool, key, label, short: string) {
		w := x1 - x0
		if w <= 0 {
			return
		}
		line := on ? app.g.heavy : app.g.hline
		put(app, y, x0, strings.repeat(line, w, context.temp_allocator), w, on ? nc.A_BOLD : faint(app))
		l := w >= len(label) + 6 ? label : short
		if w < len(l) + 6 {
			return
		}
		put(app, y, x0 + 2, " ", 1, 0)
		put(app, y, x0 + 3, key, 1, nc.A_BOLD | attr_of(app, .Busy))
		put(app, y, x0 + 4, fmt.tprintf(" %s ", l), w - 4, on ? nc.A_BOLD : nc.A_DIM)
	}
	disk_on := app.view == .Disk
	seg(app, y, 0, split, !disk_on, "1", "processes", "procs")
	seg(app, y, split + 2, cols, disk_on, "2", "disk", "disk")
}


// Draws the band for app.layout (tiles or ticker) at y, in at most room rows. Returns the
// rows used. Falls back from tiles to the ticker when tiles do not fit. Live, the band
// has four tiles (boxed when they fit) and, with rule, the view rule under it (the rule
// alone when nothing else fits).
draw_band :: proc(app: ^App, y, room, cols: int, rule := true) -> int {
	v := band_values(app)
	if app.live {
		return draw_band_live(app, y, room, cols, &v, rule)
	}
	if app.layout == .Tiles {
		wide := cols >= TILES_WIDE_MIN
		h := wide ? 5 : 9
		if h <= room {
			if wide {
				draw_tiles_wide(app, y, cols, 3, &v)
			} else {
				draw_tiles_stacked(app, y, cols, &v)
			}
			return h
		}
	}
	h := ticker_rows(cols)
	if h > room {
		return 0
	}
	draw_ticker(app, y, cols, &v, false)
	return h
}

@(private = "file")
draw_band_live :: proc(app: ^App, y, room, cols: int, v: ^Band_Values, rule: bool) -> int {
	split := (cols - 2) / 2
	r := int(rule)
	wide := cols >= TILES4_WIDE_MIN
	if app.layout == .Tiles {
		// Boxes cost 1 to 4 rows more than bare tiles: only when the view below keeps
		// BOXED_SLACK rows more than its minimum.
		if h := wide ? 6 : 8; h + r + BOXED_SLACK <= room {
			draw_tiles_boxed(app, y, cols, v)
			if rule {
				draw_view_rule(app, y + h, cols, wide ? 3 * (cols / 4) - 1 : cols / 2 - 1)
			}
			return h + r
		}
		h := wide ? 5 : 4
		if h + r <= room {
			if wide {
				tw, gap := draw_tiles_wide(app, y, cols, 4, v)
				split = 3 * tw + 2 * gap
			} else {
				draw_tiles_mini(app, y, cols, v)
			}
			if rule {
				draw_view_rule(app, y + h, cols, split)
			}
			return h + r
		}
	}
	h := ticker_rows(cols)
	if h + r <= room {
		draw_ticker(app, y, cols, v, true)
		if rule {
			draw_view_rule(app, y + h, cols, split)
		}
		return h + r
	}
	if rule && room >= 1 {
		draw_view_rule(app, y, cols, split)
		return 1
	}
	return 0
}
