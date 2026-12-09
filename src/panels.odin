package zmon

import "core:c"
import "core:slice"
import "core:strings"

import nc "../curses"
import "../inspect"

// Text segments, lines, and titled panels ("╭─ Title ── note ─╮ … ╰──╯") for the
// inspector and the Disk view.

Seg :: struct {
	t:    string,
	attr: c.int,
}

// One line inside a panel. In wrap mode (w) a line longer than the panel continues on
// more rows, `indent` columns in; otherwise it is cut with "…".
Insp_Line :: struct {
	segs:   []Seg,
	indent: int,
}

Row :: []Seg

L :: proc(segs: ..Seg, indent := 0) -> Insp_Line {
	return {slice.clone(segs, context.temp_allocator), indent}
}

seg_len :: proc(segs: []Seg) -> int {
	n := 0
	for s in segs {
		n += inspect.runes(s.t)
	}
	return n
}

spaces :: proc(n: int) -> Seg {
	return {strings.repeat(" ", max(n, 0), context.temp_allocator), 0}
}

// Draws segs from x, up to max_x; when they do not fit, cut with a dim "…".
draw_segs :: proc(app: ^App, y, x, max_x: int, segs: []Seg) -> int {
	cx := x
	fits := cx + seg_len(segs) <= max_x
	limit := fits ? max_x : max_x - 1
	for s in segs {
		if cx >= limit {
			break
		}
		t := inspect.cut(s.t, limit - cx)
		if !fits && inspect.runes(t) < inspect.runes(s.t) {
			t = strings.trim_suffix(t, "…")
		}
		put(app, y, cx, t, limit - cx, s.attr)
		cx += inspect.runes(t)
	}
	if !fits && cx < max_x {
		put(app, y, cx, "…", 1, nc.A_DIM)
		cx += 1
	}
	return cx
}

// segs in exactly w columns: padded with spaces, or cut with a dim "…".
fit_segs :: proc(segs: []Seg, w: int) -> Row {
	out := make([dynamic]Seg, context.temp_allocator)
	n := seg_len(segs)
	if n <= w {
		append(&out, ..segs)
		if n < w {
			append(&out, spaces(w - n))
		}
		return out[:]
	}
	limit, used := w - 1, 0
	for s in segs {
		if used >= limit {
			break
		}
		t := s.t
		if inspect.runes(t) > limit - used {
			t = fit(t, limit - used)
		}
		append(&out, Seg{t, s.attr})
		used += inspect.runes(t)
	}
	if w >= 1 {
		append(&out, Seg{"…", nc.A_DIM})
	}
	return out[:]
}

// Lines to rows of width w: whole, or (wrap) continued at each line's indent. Rows that
// are too long are cut later, by fit_segs.
to_rows :: proc(lines: []Insp_Line, w: int, wrap: bool) -> [dynamic]Row {
	rows := make([dynamic]Row, context.temp_allocator)
	for l in lines {
		if !wrap || seg_len(l.segs) <= w {
			append(&rows, l.segs)
			continue
		}
		cur := make([dynamic]Seg, context.temp_allocator)
		used := 0
		for s in l.segs {
			rest := s.t
			for len(rest) > 0 {
				room := w - used
				if room <= 0 {
					append(&rows, cur[:])
					cur = make([dynamic]Seg, context.temp_allocator)
					ind := min(l.indent, w - 1)
					append(&cur, spaces(ind))
					used = ind
					room = w - used
				}
				n := min(room, inspect.runes(rest))
				pieces := make([dynamic]string, context.temp_allocator)
				inspect.wrap_hard(rest, n, &pieces)
				append(&cur, Seg{pieces[0], s.attr})
				used += inspect.runes(pieces[0])
				rest = rest[len(pieces[0]):]
			}
		}
		append(&rows, cur[:])
	}
	return rows
}

// Parts flowed onto lines of width w with sep between them; a part never breaks.
flow :: proc(out: ^[dynamic]Insp_Line, parts: [][]Seg, w: int, sep: string, sep_attr: c.int = nc.A_DIM) {
	cur := make([dynamic]Seg, context.temp_allocator)
	used := 0
	for p in parts {
		need := seg_len(p) + (used > 0 ? inspect.runes(sep) : 0)
		if used > 0 && used + need > w {
			append(out, Insp_Line{cur[:], 0})
			cur = make([dynamic]Seg, context.temp_allocator)
			used = 0
		}
		if used > 0 {
			append(&cur, Seg{sep, sep_attr})
			used += inspect.runes(sep)
		}
		append(&cur, ..p)
		used += seg_len(p)
	}
	if len(cur) > 0 {
		append(out, Insp_Line{cur[:], 0})
	}
}

part :: proc(segs: ..Seg) -> []Seg {
	return slice.clone(segs, context.temp_allocator)
}

lpad :: proc(s: string, w: int) -> string {
	return fit(s, max(w, inspect.runes(s)), right = true)
}

pad :: proc(s: string, w: int) -> string {
	return fit(s, max(w, inspect.runes(s)))
}


cyan :: proc(app: ^App) -> c.int {
	return attr_of(app, .Busy)
}

// Box lines and other quiet marks: faint gray with 256 colors, else dim.
faint :: proc(app: ^App) -> c.int {
	return app.track ? attr_of(app, .Faint) : nc.A_DIM
}


// --- panels --------------------------------------------------------------------

Panel :: struct {
	title, right: []Seg,
	lines:        [dynamic]Insp_Line,
}

panel :: proc(title: []Seg, right: []Seg = nil) -> Panel {
	return {slice.clone(title, context.temp_allocator), slice.clone(right, context.temp_allocator), make([dynamic]Insp_Line, context.temp_allocator)}
}

// A panel as rows of width w: "╭─ Title ───── right ─╮", the lines inside "│ … │" (cut
// with "…", or wrapped with w), then "╰────╯". right is left out when it does not fit.
box :: proc(app: ^App, p: ^Panel, w: int, wrap: bool) -> [dynamic]Row {
	g := &app.g
	ft := faint(app)
	out := make([dynamic]Row, context.temp_allocator)
	tw := min(seg_len(p.title), max(0, w - 6))
	rw := seg_len(p.right)
	top := make([dynamic]Seg, context.temp_allocator)
	append(&top, Seg{strings.concatenate({g.tl, g.hline, " "}, context.temp_allocator), ft})
	append(&top, ..fit_segs(p.title, tw))
	if fill := w - 8 - tw - rw; rw > 0 && fill >= 1 {
		append(&top, Seg{strings.concatenate({" ", strings.repeat(g.hline, fill, context.temp_allocator), " "}, context.temp_allocator), ft})
		append(&top, ..p.right)
		append(&top, Seg{strings.concatenate({" ", g.hline, g.tr}, context.temp_allocator), ft})
	} else {
		append(&top, Seg{strings.concatenate({" ", strings.repeat(g.hline, max(0, w - 5 - tw), context.temp_allocator), g.tr}, context.temp_allocator), ft})
	}
	append(&out, top[:])
	iw := max(1, w - 4)
	for r in to_rows(p.lines[:], iw, wrap) {
		append(&out, side(app, fit_segs(r, iw)))
	}
	append(&out, part({strings.concatenate({g.bl, strings.repeat(g.hline, max(0, w - 2), context.temp_allocator), g.br}, context.temp_allocator), ft}))
	return out
}

side :: proc(app: ^App, inner: []Seg) -> Row {
	ft := faint(app)
	row := make([dynamic]Seg, context.temp_allocator)
	append(&row, Seg{strings.concatenate({app.g.vline, " "}, context.temp_allocator), ft})
	append(&row, ..inner)
	append(&row, Seg{strings.concatenate({" ", app.g.vline}, context.temp_allocator), ft})
	return row[:]
}

// Two boxes side by side, a column apart; the shorter one gets empty rows before its
// bottom edge, so both end on the same row.
hjoin :: proc(app: ^App, out: ^[dynamic]Row, a, b: [dynamic]Row, wa, wb: int) {
	grow :: proc(app: ^App, r: ^[dynamic]Row, n, w: int) {
		for len(r) < n {
			inject_at(r, len(r) - 1, side(app, {spaces(w - 4)}))
		}
	}
	a, b := a, b
	n := max(len(a), len(b))
	grow(app, &a, n, wa)
	grow(app, &b, n, wb)
	for k in 0 ..< n {
		row := make([dynamic]Seg, context.temp_allocator)
		append(&row, ..a[k])
		append(&row, Seg{" ", 0})
		append(&row, ..b[k])
		append(out, row[:])
	}
}

add_box :: proc(app: ^App, out: ^[dynamic]Row, p: ^Panel, w: int, wrap: bool) {
	append(out, ..box(app, p, w, wrap)[:])
}

// A label (dim, padded to lw) and its value; wrapped rows continue under the value.
kv :: proc(p: ^Panel, label: string, lw: int, segs: ..Seg) {
	row := make([dynamic]Seg, context.temp_allocator)
	append(&row, Seg{pad(label, lw), nc.A_DIM})
	append(&row, ..segs)
	append(&p.lines, Insp_Line{row[:], lw})
}

// A titled frame h rows tall at (y, x): "╭─ title ──── note ─╮", sides, and "╰─ bottom ──╯".
// The note is left out when it does not fit after the title; title and bottom are cut
// with "…". Lines faint; the inside is not cleared.
draw_frame :: proc(app: ^App, y, x, w, h: int, title, note, bottom: []Seg) {
	if w < 4 || h < 2 {
		return
	}
	g := &app.g
	ft := faint(app)
	put(app, y, x, strings.concatenate({g.tl, strings.repeat(g.hline, w - 2, context.temp_allocator), g.tr}, context.temp_allocator), w, ft)
	for r in 1 ..< h - 1 {
		put(app, y + r, x, g.vline, 1, ft)
		put(app, y + r, x + w - 1, g.vline, 1, ft)
	}
	put(app, y + h - 1, x, strings.concatenate({g.bl, strings.repeat(g.hline, w - 2, context.temp_allocator), g.br}, context.temp_allocator), w, ft)
	edge :: proc(app: ^App, y, x, max_x: int, segs: []Seg) -> int {
		if len(segs) == 0 || max_x - x < 3 {
			return x
		}
		put(app, y, x, " ", 1, 0)
		end := draw_segs(app, y, x + 1, max_x - 1, segs)
		put(app, y, end, " ", 1, 0)
		return end + 1
	}
	tx := edge(app, y, x + 2, x + w - 2, title)
	if nl := seg_len(note) + 2; len(note) > 0 && x + w - 2 - nl >= tx {
		edge(app, y, x + w - 2 - nl, x + w - 2, note)
	}
	edge(app, y + h - 1, x + 2, x + w - 2, bottom)
}
