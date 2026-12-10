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
//   tiles (J): CPU, MEM, swap, and live also DISK free (free space on the scan root's
//     volume) and DISK io (the internal disk's activity), each with a large number (a 3x5
//     dot font in half blocks, 3 rows), its context, and one row under it: the CPU, swap,
//     and disk busy history as a braille line on a gray track, the MEM share and the
//     disk's share not free as meters, swap on its own GiB scale (see swap_ceiling_gib).
//     Live, the CPU tile shows the E-core and P-core shares beside its number. 5 rows.
//     Narrower than TILES5_WIDE_MIN (live) the five tiles are small, 2 rows each;
//     narrower than TILES_WIDE_MIN (demo) the three stack, 3 rows each.
//   ticker (K): everything on one line (two below 96 columns, three below 50), like a
//     status bar, so the process list gets the rows back.
//
// Live, tiles are boxed (P3): each tile a titled frame, 6 rows (5 boxes side by side),
// 4 (5 compact boxes, below TILES5_WIDE_MIN), or 8 or 12 (compact boxes 3 or 2 per row,
// below TILES5_COMPACT_MIN); a short pane falls back to the unboxed tiles, then the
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
TILES5_WIDE_MIN :: 135 // five boxes of 27: "100%" and "E 100%", "172%" and "R 670.5"
TILES5_COMPACT_MIN :: 90 // five compact boxes of 18: "DISK io 172%", "R 28 W 670M/s"
TILES_GRID3_MIN :: 48 // below TILES5_COMPACT_MIN: 3 boxes per row, 2 rows (else 2 per row)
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
	split:    ^Cpu_Split,
	dio:      ^Disk_Io,
	busy:     []f64, // disk busy %, summed operation time over wall time (can pass 100)
	busy_now: f64,
	mem_pr:   Pair, // the MEM value and meter: mem_pair
	free_pr:  Pair, // the DISK free value and meter: free_pair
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
	v.split = &app.split
	v.dio = &app.dio
	v.busy = samples(&app.dio.busy)
	v.busy_now = len(v.busy) > 0 ? v.busy[len(v.busy) - 1] : -1
	v.mem_pr = mem_pair(app.mem_press)
	v.free_pr = free_pair(&app.vol)
	return
}

// MEM: macOS memory pressure, as the kernel reports it to apps: green normal, yellow
// warn (the compressor holds about as much as is left uncompressed), red critical. Blue
// when not read (--demo). Used % alone is not the signal: compressed memory counts as
// used, and macOS fills memory on purpose.
mem_pair :: proc(press: int) -> Pair {
	switch press {
	case 4:
		return .Hot
	case 2:
		return .Warn
	case 1:
		return .Ok
	}
	return .Mem
}

// DISK free: green, yellow below 10% or 35G free, red below 5% or 15G (disk.free_level).
// The volume color when not read.
free_pair :: proc(vol: ^Volume) -> Pair {
	if !vol.ok {
		return .Disk
	}
	switch disk.free_level(vol.n) {
	case .Critical:
		return .Hot
	case .Low:
		return .Warn
	case .Ok:
	}
	return .Ok
}

// Disk busy: green, yellow from 60%, red from 100% (operations overlap: more than one at
// a time on average).
busy_pair :: proc(v: f64) -> Pair {
	switch {
	case v >= 100:
		return .Hot
	case v >= 60:
		return .Warn
	}
	return .Ok
}

// MB/s in a tile: "4.4", "670.5", "1234".
@(private = "file")
fmt_mbs :: proc(v: f64) -> string {
	switch {
	case v < 0:
		return "-"
	case v < 999.95:
		return fmt.tprintf("%.1f", v)
	}
	return fmt.tprintf("%.0f", v)
}

// MB/s in a compact tile: "4.4", "28", "670".
@(private = "file")
fmt_mbs_short :: proc(v: f64) -> string {
	switch {
	case v < 0:
		return "-"
	case v == 0:
		return "0"
	case v < 9.95:
		return fmt.tprintf("%.1f", v)
	}
	return fmt.tprintf("%.0f", v)
}

// Per-process and per-disk throughput: yellow from 10 MB/s, red from 100 MB/s.
io_pair :: proc(mbs: f64) -> Pair {
	switch {
	case mbs >= 100:
		return .Hot
	case mbs >= 10:
		return .Warn
	}
	return .None
}

// E-core load: green, yellow from 80%, red from 95%. In normal use the E-cores often
// pass the CPU thresholds (50%, 75%) with nothing wrong, so red here means "the E-cores
// are full and background work waits".
e_pair :: proc(v: f64) -> Pair {
	switch {
	case v >= 95:
		return .Hot
	case v >= 80:
		return .Warn
	}
	return .Ok
}

// "E 100% · P 6%" (or "E100 P6" with short), "" when the split is not known.
ep_segs :: proc(app: ^App, v: ^Band_Values, short := false) -> []Seg {
	sp := v.split
	if !sp.ok || sp.e < 0 || sp.p < 0 {
		return nil
	}
	dim := nc.A_DIM
	if short {
		return part({"E", dim}, {fmt.tprintf("%.0f", sp.e), nc.A_BOLD | attr_of(app, e_pair(sp.e))}, {" P", dim}, {fmt.tprintf("%.0f", sp.p), nc.A_BOLD | attr_of(app, cpu_pair(sp.p))})
	}
	return part({"E ", dim}, {fmt.tprintf("%.0f%%", sp.e), nc.A_BOLD | attr_of(app, e_pair(sp.e))}, {fmt.tprintf(" %s ", app.g.dot), dim}, {"P ", dim}, {fmt.tprintf("%.0f%%", sp.p), nc.A_BOLD | attr_of(app, cpu_pair(sp.p))})
}

// The E and P rows right of the CPU tile's number: "E 100%" and "P   6%", each with a
// small bar per core when the tile is wide enough. x..x+w is the room right of the number.
@(private = "file")
draw_ep_rows :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	sp := v.split
	if !sp.ok || w < 6 {
		return
	}
	low := [9]string{" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"}
	per_core := w >= 7 + max(sp.ne, sp.np) && app.g.braille
	for cl in 0 ..< 2 {
		e := cl == 0
		pct := e ? sp.e : sp.p
		level := e ? e_pair : cpu_pair
		put(app, y + cl, x, e ? "E " : "P ", w, nc.A_DIM)
		if pct < 0 {
			put(app, y + cl, x + 2, fit("-", 4, right = true), w - 2, nc.A_DIM)
			continue
		}
		put(app, y + cl, x + 2, fit(fmt.tprintf("%.0f%%", pct), 4, right = true), w - 2, nc.A_BOLD | attr_of(app, level(pct)))
		if !per_core {
			continue
		}
		cx := x + 7
		for i in 0 ..< sp.ncpu {
			if sp.is_e[i] != e {
				continue
			}
			c := sp.core[i]
			k := clamp(int(c / 100 * 8 + 0.5), 0, 8)
			attr := k > 0 ? attr_of(app, on_track(level(c))) : attr_of(app, .Track)
			put(app, y + cl, cx, low[k], 1, attr)
			cx += 1
		}
	}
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
		Io,
	},
	mini_label, mini_ctx:  string, // in the small boxes and the bare grid
}

@(private = "file")
tiles_of :: proc(app: ^App, v: ^Band_Values) -> [5]Tile {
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
		{"MEM", mem_ctx, mem_ctx2, pct_text(v.mem_pct), nc.A_BOLD | attr_of(app, .Mem), attr_of(app, v.mem_pr), .Mem, "MEM", v.used_gib >= 0 ? fmt.tprintf("%.1f/%.0fG", v.used_gib, v.tot_gib) : "not read"},
		{"swap", swap_ctx, fmt.tprintf("of %dG", v.ceil_gib), fmt_swap_short(v.swap_now), nc.A_BOLD | (v.swap_pk > 0 ? attr_of(app, .Swap) : nc.A_DIM), swap_attr, .Swap, "swap", v.swap_pk > 0 ? fmt.tprintf("pk %s", fmt_swap_short(v.swap_pk)) : (v.swap_pk == 0 ? "none 60s" : "not read")},
		{"DISK free", disk_ctx, "", disk_big, nc.A_BOLD | attr_of(app, .Disk), vol.ok ? attr_of(app, v.free_pr) : nc.A_DIM, .Disk, "DISK", disk_mini},
		io_tile(app, v),
	}
}

// DISK io: the internal disk's busy share now as the number, read time per operation as
// the context, read and write MB/s beside the number, and the busy history.
@(private = "file")
io_tile :: proc(app: ^App, v: ^Band_Values) -> Tile {
	d := v.dio
	busy := v.busy_now
	big := busy < 0 ? "-" : fmt.tprintf("%.0f%%", min(busy, 999))
	ctx := d.rd_ms >= 0 ? fmt.tprintf("read %.2f ms", d.rd_ms) : (busy < 0 ? "not read" : "no reads")
	mini := busy < 0 ? "not read" : fmt.tprintf("R %s W %sM/s", fmt_mbs_short(d.rd_mbs), fmt_mbs_short(d.wr_mbs))
	pr := busy < 0 ? Pair.None : busy_pair(busy)
	return {"DISK io", ctx, "", big, nc.A_BOLD | attr_of(app, .Disk), busy < 0 ? nc.A_DIM : attr_of(app, pr), .Io, "DISK io", mini}
}

// "R  28.5" and "W 670.5" right of the io tile's number, and "MB/s" under them.
@(private = "file")
draw_io_rows :: proc(app: ^App, y, x, w: int, v: ^Band_Values, unit_row := true) {
	d := v.dio
	if w < 4 {
		return
	}
	vw := min(5, w - 2)
	for r in 0 ..< 2 {
		mbs := r == 0 ? d.rd_mbs : d.wr_mbs
		put(app, y + r, x, r == 0 ? "R " : "W ", w, nc.A_DIM)
		put(app, y + r, x + 2, fit(fmt_mbs(mbs), max(vw, len(fmt_mbs(mbs))), right = true), w - 2, mbs < 0 ? nc.A_DIM : attr_of(app, io_pair(mbs)))
	}
	if unit_row {
		put(app, y + 2, x + w - 4, "MB/s", 4, nc.A_DIM)
	}
}

@(private = "file")
tile_line :: proc(app: ^App, y, x, w: int, t: ^Tile, v: ^Band_Values) {
	switch t.which {
	case .Cpu:
		draw_braille(app, y, x, w, 1, v.cpu, 0, 100, .Ok, cpu_pair, track = true)
	case .Mem:
		draw_meter(app, y, x, w, max(v.mem_pct, 0) / 100, v.mem_pr)
	case .Swap:
		draw_braille(app, y, x, w, 1, v.swap, 0, f64(v.ceil_gib) * 1024, .Swap, track = true)
	case .Disk:
		if v.vol.ok {
			draw_meter(app, y, x, w, disk.not_free(v.vol.n), v.free_pr)
		} else {
			draw_meter(app, y, x, w, 0, .Disk)
		}
	case .Io:
		draw_braille(app, y, x, w, 1, v.busy, 0, 200, .Ok, busy_pair, track = true)
	}
}

// n tiles side by side (3 in the demo; live, 5: CPU, MEM, swap, DISK free, DISK io), 5
// rows: label and context, the number (3 rows; the second context on its last row, or
// the CPU's E and P rows, or the disk's R and W rows), and the line or meter. Returns
// the tile width and the gap, for the view rule.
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
		tile_side(app, y + 1, x + bw, tw - bw, &t, v)
		tile_line(app, y + 4, x, tw, &t, v)
	}
	return
}

// What sits right of a tile's number (x..x+w), 3 rows: the CPU's E and P rows, the
// disk's R and W rows, else the second context on the last row.
@(private = "file")
tile_side :: proc(app: ^App, y, x, w: int, t: ^Tile, v: ^Band_Values) {
	#partial switch t.which {
	case .Cpu:
		gap := w >= 8 ? 2 : 1
		draw_ep_rows(app, y, x + gap, w - gap, v)
	case .Io:
		draw_io_rows(app, y, x + 1, w - 1, v)
	case:
		if t.ctx2 != "" && 2 + strings.rune_count(t.ctx2) <= w {
			put(app, y + 2, x + w - strings.rune_count(t.ctx2), t.ctx2, w, nc.A_DIM)
		}
	}
}

// The context line of a small tile: the CPU's "E 100% · P 6%" (or "E100 P6"), else
// short (the compact context) or the tile's context. The DISK free tile says "free".
@(private = "file")
small_ctx :: proc(app: ^App, t: ^Tile, v: ^Band_Values, w: int, short: bool) -> []Seg {
	if t.which == .Cpu {
		if s := ep_segs(app, v); s != nil && seg_len(s) <= w {
			return s
		}
		if s := ep_segs(app, v, short = true); s != nil && seg_len(s) <= w {
			return s
		}
	}
	text := short ? t.mini_ctx : t.ctx
	if !short && t.which == .Disk && v.vol.ok {
		text = fmt.tprintf("free %s", t.ctx)
	}
	if !short && t.which == .Io {
		text = t.mini_ctx
	}
	return part({text, nc.A_DIM})
}

// Bare small tiles, 2 rows each ("CPU 38%" with the context at the right, then the line):
// 5 across from TILES5_COMPACT_MIN columns, else 3 (from TILES_GRID3_MIN) or 2 per row.
@(private = "file")
draw_tiles_mini :: proc(app: ^App, y, cols: int, v: ^Band_Values) {
	tiles := tiles_of(app, v)
	per := mini_per_row(cols)
	for &t, i in tiles {
		row, col := i / per, i % per
		in_row := min(per, len(tiles) - row * per)
		tw := (cols - 2 * (in_row - 1)) / in_row
		x := col * (tw + 2)
		ty := y + 2 * row
		w := col == in_row - 1 ? cols - x : tw
		if col > 0 {
			for r in 0 ..< 2 {
				put(app, ty + r, x - 1, app.g.braille ? "│" : "|", 1, nc.A_DIM)
			}
		}
		put(app, ty, x, t.mini_label, w, t.label_attr)
		vx := x + len(t.mini_label) + 1
		put(app, ty, vx, t.big, x + w - vx, nc.A_BOLD | t.big_attr)
		cx := vx + len(t.big)
		ctx := small_ctx(app, &t, v, x + w - cx - 1, true)
		if n := seg_len(ctx); cx + 1 + n <= x + w {
			draw_segs(app, ty, x + w - n, x + w, ctx)
		}
		tile_line(app, ty + 1, x, w, &t, v)
	}
}

mini_per_row :: proc(cols: int) -> int {
	switch {
	case cols >= TILES5_COMPACT_MIN:
		return 5
	case cols >= TILES_GRID3_MIN:
		return 3
	}
	return 2
}

// Rows of the bare live tiles.
tiles_bare_h :: proc(cols: int) -> int {
	if cols >= TILES5_WIDE_MIN {
		return 5
	}
	per := mini_per_row(cols)
	return 2 * ((5 + per - 1) / per)
}

// Rows of the boxed live tiles.
tiles_boxed_h :: proc(cols: int) -> int {
	switch {
	case cols >= TILES5_WIDE_MIN:
		return 6
	case cols >= TILES5_COMPACT_MIN:
		return 4
	}
	per := mini_per_row(cols)
	return 4 * ((5 + per - 1) / per)
}

@(private = "file")
box_title :: proc(app: ^App, t: ^Tile, with_big: bool) -> []Seg {
	segs := make([dynamic]Seg, context.temp_allocator)
	switch t.which {
	case .Disk:
		append(&segs, Seg{"DISK", t.label_attr})
		if !with_big {
			append(&segs, Seg{" free", nc.A_DIM})
		}
	case .Io:
		append(&segs, Seg{"DISK", t.label_attr}, Seg{" io", nc.A_DIM})
	case .Cpu, .Mem, .Swap:
		append(&segs, Seg{with_big ? t.mini_label : t.label, t.label_attr})
	}
	if with_big {
		append(&segs, Seg{fmt.tprintf(" %s", t.big), nc.A_BOLD | t.big_attr})
	}
	return segs[:]
}

// Live tiles in titled frames. From TILES5_WIDE_MIN: 5 boxes of 6 rows, the label in the
// top border and the context at its right; inside, the number with its side rows and
// the line. From TILES5_COMPACT_MIN: 5 compact boxes of 4 rows titled "CPU 38%", the
// short context, then the line. Narrower: the compact boxes 3 (or 2) per row, with the
// longer context. Returns the rows used.
@(private = "file")
draw_tiles_boxed :: proc(app: ^App, y, cols: int, v: ^Band_Values) -> int {
	tiles := tiles_of(app, v)
	if cols >= TILES5_WIDE_MIN {
		w := cols / 5
		for &t, i in tiles {
			x := i * w
			bw := i == 4 ? cols - x : w
			iw := bw - 4
			draw_frame(app, y, x, bw, 6, box_title(app, &t, false), {{t.ctx, nc.A_DIM}}, nil)
			bwid := draw_big(app, y + 1, x + 2, t.big, t.big_attr)
			tile_side(app, y + 1, x + 2 + bwid, iw - bwid, &t, v)
			tile_line(app, y + 4, x + 2, iw, &t, v)
		}
		return 6
	}
	short := cols >= TILES5_COMPACT_MIN
	per := short ? 5 : mini_per_row(cols)
	for &t, i in tiles {
		row, col := i / per, i % per
		in_row := min(per, len(tiles) - row * per)
		w := cols / in_row
		x := col * w
		ty := y + 4 * row
		bw := col == in_row - 1 ? cols - x : w
		iw := bw - 4
		draw_frame(app, ty, x, bw, 4, box_title(app, &t, true), nil, nil)
		draw_segs(app, ty + 1, x + 2, x + 2 + iw, small_ctx(app, &t, v, iw, short))
		tile_line(app, ty + 2, x + 2, iw, &t, v)
	}
	return tiles_boxed_h(cols)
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
	ep := ep_segs(app, v, short = true)
	epw := ep != nil ? seg_len(ep) + 1 : 0
	gw := w - 9 - 8 - epw
	if gw < 4 {
		ep, epw, gw = nil, 0, w - 9 - 8
	}
	if gw < 4 {
		tail, gw = "", w - 9
	}
	if gw >= 4 {
		draw_braille(app, y, x + 9, gw, 1, v.cpu, 0, 100, .Ok, cpu_pair, track = true)
	}
	if ep != nil {
		draw_segs(app, y, x + 9 + gw + 1, x + w, ep)
	}
	if tail != "" {
		put(app, y, x + w - 8, tail, 8, nc.A_DIM)
	}
}

@(private = "file")
ticker_mem :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	put(app, y, x, "MEM", w, nc.A_BOLD | attr_of(app, .Mem))
	put(app, y, x + 3, fit(pct_text(v.mem_pct), 5, right = true), w - 3, v.mem_pct < 0 ? nc.A_DIM : attr_of(app, v.mem_pr))
	tail := v.used_gib >= 0 ? fmt.tprintf(" %.1f/%.0fG", v.used_gib, v.tot_gib) : ""
	gw := w - 9 - strings.rune_count(tail)
	if gw < 4 {
		tail, gw = "", w - 9
	}
	if gw >= 4 {
		draw_meter(app, y, x + 9, gw, max(v.mem_pct, 0) / 100, v.mem_pr)
	}
	put(app, y, x + w - strings.rune_count(tail), tail, strings.rune_count(tail), nc.A_DIM)
}

// "disk 70G free io 6%": free space on the scan root's volume, then the internal disk's
// busy share.
@(private = "file")
ticker_disk :: proc(app: ^App, y, x, w: int, v: ^Band_Values) {
	put(app, y, x, "disk", w, nc.A_BOLD | attr_of(app, .Disk))
	ix := x + 4
	if v.vol.ok {
		t := strings.concatenate({" ", disk.fmt_short(v.vol.n.avail)}, context.temp_allocator)
		put(app, y, ix, t, x + w - ix, attr_of(app, v.free_pr))
		put(app, y, ix + len(t), " free", x + w - ix - len(t), nc.A_DIM)
		ix += len(t) + 5
	} else {
		put(app, y, ix, " -", x + w - ix, nc.A_DIM)
		ix += 2
	}
	put(app, y, ix, " io ", x + w - ix, nc.A_DIM)
	if v.busy_now < 0 {
		put(app, y, ix + 4, "-", x + w - ix - 4, nc.A_DIM)
	} else {
		put(app, y, ix + 4, fmt.tprintf("%.0f%%", min(v.busy_now, 999)), x + w - ix - 4, attr_of(app, busy_pair(v.busy_now)))
	}
}

DISK_TICKER_W :: 22 // "disk 1.2T free io 172%"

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
	if app.layout == .Tiles {
		// Boxes cost 0 to 6 rows more than bare tiles: only when the view below keeps
		// BOXED_SLACK rows more than its minimum.
		if h := tiles_boxed_h(cols); h + r + BOXED_SLACK <= room {
			draw_tiles_boxed(app, y, cols, v)
			if rule {
				draw_view_rule(app, y + h, cols, cols >= TILES5_COMPACT_MIN ? 3 * (cols / 5) - 1 : cols / 2 - 1)
			}
			return h + r
		}
		h := tiles_bare_h(cols)
		if h + r <= room {
			if cols >= TILES5_WIDE_MIN {
				tw, gap := draw_tiles_wide(app, y, cols, 5, v)
				split = 3 * tw + 2 * gap
			} else {
				draw_tiles_mini(app, y, cols, v)
				if cols >= TILES5_COMPACT_MIN {
					split = 3 * ((cols - 8) / 5) + 4
				}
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
