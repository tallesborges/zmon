package zmon

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:time"

import nc "../curses"
import "../disk"
import "../inspect"

// The Disk view (2): two panels. Volume: what statfs says about the volume that holds
// the scan root (free, size, this volume's own use), read when the view opens and every
// few seconds. Counted: what the scan adds up for regular files under the root on its
// volume, one row per folder in the folder shown, ranked by allocated bytes (st_blocks
// x 512, a hard-linked file once), with logical sizes (st_size) and file counts beside
// them. Enter opens a folder, backspace goes back up to where you were; both only read
// totals already held, so nothing is scanned again. Nothing is scanned until s; x
// cancels and keeps the partial totals; a new s starts again at the root. Before any s,
// the last complete count from the cache shows, dated, while the Volume panel stays
// live. From 80 columns the panels sit side by side; below, they stack. The volume's
// use and the scan's sums are never one bar.

DISK_WIDE_MIN :: 80
VOL_PANEL_W :: 38
VOL_LABEL_W :: 10

// A folder opened in the Disk view: its scan node, the selected row's key (disk.key_of;
// -1: the first row; in a files level, the row's index), and the first row shown. files:
// the files directly in node, read on demand (see disk_files.odin).
Disk_Level :: struct {
	node, sel, top: int,
	files:          bool,
}

// What the Counted panel shows: the live root count (once one ran this session, until a
// folder count replaces a folder in it), the tree made by the last folder count, or the
// saved count. id changes when the source does, so a path never points into another
// source's folders. tree: nil for the live count.
Disk_Src :: struct {
	nodes:  []Scan_Node,
	n:      int,
	id:     int,
	cached: bool,
	tree:   ^Disk_Cache,
}

disk_src :: proc(app: ^App) -> Disk_Src {
	s := app.scan
	switch {
	case app.scan_shown:
	case app.merged.loaded:
		return {app.merged.nodes, len(app.merged.nodes), app.merged.id, true, &app.merged}
	case app.cache.loaded:
		return {app.cache.nodes, len(app.cache.nodes), app.cache.id, true, &app.cache}
	}
	return {s.nodes, scan_nodes(s), s.gen, false, nil}
}

@(private = "file")
stat_of :: proc(src: Disk_Src, node: int, k: disk.Stat) -> i64 {
	return sync.atomic_load(&src.nodes[node].st[k])
}

disk_open :: proc(app: ^App) {
	app.view = .Disk
	volume_read(&app.vol, app.scan.root)
}

// The folder shown. The path is reset to the root when the scan it was opened in is no
// longer the scan's (a new s), so no level points into another scan's folders.
disk_level :: proc(app: ^App) -> ^Disk_Level {
	src := disk_src(app)
	if app.disk_gen != src.id || len(app.disk_levels) == 0 {
		if len(app.disk_levels) > 0 && app.disk_levels[len(app.disk_levels) - 1].files {
			files_drop(&app.files)
		}
		clear(&app.disk_levels)
		append(&app.disk_levels, Disk_Level{0, -1, 0, false})
		app.disk_gen = src.id
	}
	return &app.disk_levels[len(app.disk_levels) - 1]
}

// A short answer to a key in the footer for 3 s: a warning, or (good) a plain answer.
disk_note :: proc(app: ^App, text: string, good := false) {
	app.disk_note, app.disk_note_ns, app.disk_note_good = text, mono_ns(app) + 3_000_000_000, good
}

// The absolute path of folder node, from the scan root and the raw names (not cleaned):
// what reveal and the file listing open.
disk_path :: proc(app: ^App, src: Disk_Src, node: int) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for k := node; k > 0; k = src.nodes[k].parent {
		append(&names, src.nodes[k].name)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, app.scan.root)
	#reverse for n in names {
		if strings.to_string(b) != "/" {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, n)
	}
	return strings.to_string(b)
}

// The files level's rows, or nil while they are being read.
disk_file_rows :: proc(app: ^App) -> (rows: []File_Row, ready: bool) {
	f := &app.files
	if f.res_gen != f.want {
		return nil, false
	}
	return f.res.rows[:], true
}

// Keys in the Disk view. Returns false to quit.
disk_key :: proc(app: ^App, ch: c.int) -> bool {
	src := disk_src(app)
	lv := disk_level(app)
	switch ch {
	case 'q', 'Q':
		return false
	case 27:
		app.view = .Processes
		return true
	case 's', 'S':
		disk_count(app)
		return true
	case 'x', 'X':
		scan_cancel(app.scan)
		scan_cancel(app.sub)
		return true
	case 'v':
		next_layout(app)
		return true
	case nc.KEY_BACKSPACE, 127, 8, nc.KEY_LEFT, 'h':
		if len(app.disk_levels) > 1 {
			if lv.files {
				files_drop(&app.files)
			}
			pop(&app.disk_levels)
		} else {
			disk_note(app, "this is the scan root")
		}
		return true
	}
	// Moving the selection: by key in a folder (rows reorder while a scan runs), by index
	// in a files level (its rows do not change until r).
	n, i: int
	rows: []disk.Child
	files: []File_Row
	if lv.files {
		files, _ = disk_file_rows(app)
		n, i = len(files), max(lv.sel, 0)
	} else {
		rows = rows_of(src, lv.node)
		n, i = len(rows), disk.index_of(rows, lv.sel)
	}
	to := i
	switch ch {
	case nc.KEY_UP, 'k':
		to = i - 1
	case nc.KEY_DOWN, 'j':
		to = i + 1
	case nc.KEY_PPAGE:
		to = i - max(1, app.disk_page)
	case nc.KEY_NPAGE:
		to = i + max(1, app.disk_page)
	case nc.KEY_HOME, 'g':
		to = 0
	case nc.KEY_END, 'G':
		to = n - 1
	}
	if to != i && n > 0 {
		to = clamp(to, 0, n - 1)
		lv.sel = lv.files ? to : disk.key_of(rows[to])
		return true
	}
	switch ch {
	case nc.KEY_ENTER, '\n', '\r', nc.KEY_RIGHT, 'l':
		switch {
		case lv.files:
			disk_note(app, "files are not opened here: f shows one in Finder")
		case n == 0:
			disk_note(app, src.n == 0 ? "nothing counted yet: s counts" : "no folders here")
		case rows[i].kind == .Past_Limit:
			disk_note(app, "these folders are not listed one by one")
		case rows[i].kind == .Files:
			lv.sel = disk.FILES_KEY
			node := lv.node // lv points into disk_levels, which the append may move
			append(&app.disk_levels, Disk_Level{node, -1, 0, true})
			files_request(&app.files, disk_path(app, src, node))
		case:
			lv.sel = rows[i].node
			append(&app.disk_levels, Disk_Level{rows[i].node, -1, 0, false})
		}
	case 'r', 'R':
		if lv.files {
			lv.sel, lv.top = -1, 0
			files_request(&app.files, disk_path(app, src, lv.node))
		}
	case 'f', 'F':
		switch {
		case lv.files:
			if fr, ok := disk_file_rows(app); ok && i < len(fr) {
				r := fr[i]
				reveal(app, strings.concatenate({disk_path(app, src, lv.node), "/", r.name}, context.temp_allocator), .File, r.dev, r.ino)
			} else {
				disk_note(app, "no file selected")
			}
		case n > 0 && rows[i].kind == .Folder:
			x := &src.nodes[rows[i].node]
			reveal(app, disk_path(app, src, rows[i].node), .Folder, sync.atomic_load(&x.dev), sync.atomic_load(&x.ino))
		case:
			disk_note(app, "pick a folder, or a file under files here")
		}
	}
	return true
}

// The root as shown: "~" for your home folder, cleaned for the terminal, cut in the
// middle to w runes (w <= 0: whole).
disk_root :: proc(app: ^App, w := 0) -> string {
	buf := make([dynamic]u8, context.temp_allocator)
	inspect.clean(&buf, inspect.tilde(app.scan.root, app.home), 4096)
	return w > 0 ? inspect.mid(string(buf[:]), w) : string(buf[:])
}

// The root in a short phrase ("count ~"), or "" when it is too long for one.
@(private = "file")
short_root :: proc(app: ^App) -> string {
	r := disk_root(app)
	return inspect.runes(r) <= 12 ? r : ""
}

@(private = "file")
cleaned :: proc(s: string) -> string {
	buf := make([dynamic]u8, context.temp_allocator)
	inspect.clean(&buf, s, 4096)
	return string(buf[:])
}

// The rows of folder node: its child folders (with everything under them), the files
// directly in it, and the folders not listed one by one (past the scan's limit, or left
// out of the cache) together; largest allocated first. One pass over the nodes, so it
// costs the same at any depth.
rows_of :: proc(src: Disk_Src, node: int) -> []disk.Child {
	out := make([dynamic]disk.Child, context.temp_allocator)
	if node < 0 || node >= src.n || !sync.atomic_load(&src.nodes[node].ready) {
		return out[:]
	}
	sum_b, sum_a, sum_f: i64
	for i in 1 ..< src.n {
		x := &src.nodes[i]
		if !sync.atomic_load(&x.ready) || x.parent != node {
			continue
		}
		f, b, a := stat_of(src, i, .Tot_Files), stat_of(src, i, .Tot_Bytes), stat_of(src, i, .Tot_Alloc)
		sum_f, sum_b, sum_a = sum_f + f, sum_b + b, sum_a + a
		append(&out, disk.Child{cleaned(x.name), f, b, a, stat_of(src, i, .Tot_Errors), .Folder, i, stat_of(src, i, .Tot_Mounts)})
	}
	f, b, a := stat_of(src, node, .Own_Files), stat_of(src, node, .Own_Bytes), stat_of(src, node, .Own_Alloc)
	if f > 0 || b > 0 || a > 0 {
		append(&out, disk.Child{"", f, b, a, 0, .Files, -1, 0})
		sum_f, sum_b, sum_a = sum_f + f, sum_b + b, sum_a + a
	}
	if stat_of(src, node, .Untracked) > 0 || stat_of(src, node, .Dropped) > 0 {
		// the counters move while a scan runs: never below 0
		rf := max(0, stat_of(src, node, .Tot_Files) - sum_f)
		rb := max(0, stat_of(src, node, .Tot_Bytes) - sum_b)
		ra := max(0, stat_of(src, node, .Tot_Alloc) - sum_a)
		append(&out, disk.Child{"", rf, rb, ra, 0, .Past_Limit, -1, 0})
	}
	disk.sort_children(out[:])
	return out[:]
}

// s in w runes, cut at the start ("…lpha/zqx-deep") so the folder shown stays whole.
@(private = "file")
head_cut :: proc(s: string, w: int) -> string {
	n := inspect.runes(s)
	if n <= w {
		return s
	}
	skip := n - (w - 1)
	for _, i in s {
		if skip == 0 {
			return strings.concatenate({"…", s[i:]}, context.temp_allocator)
		}
		skip -= 1
	}
	return s
}

// "~/zqx-alpha/zqx-deep": the root, then the opened folders' names.
@(private = "file")
level_path :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, disk_root(app))
	for lv in app.disk_levels[1:] {
		if lv.files {
			continue // the same folder as the level before it
		}
		if strings.to_string(b) != "/" {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, cleaned(disk_src(app).nodes[lv.node].name))
	}
	return strings.to_string(b)
}

// A meter as segments: frac of w cells in eighths, on the gray track (dim dots without
// it), as draw_meter draws it.
@(private = "file")
meter_segs :: proc(app: ^App, w: int, frac: f64, pair: Pair) -> []Seg {
	out := make([dynamic]Seg, context.temp_allocator)
	full := clamp(frac, 0, 1) * f64(w)
	eighths := [9]string{"", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"}
	for cx in 0 ..< w {
		e := int(math.round(clamp(full - f64(cx), 0, 1) * 8))
		switch {
		case !app.g.braille:
			append(&out, Seg{e >= 4 ? "#" : "-", e >= 4 ? attr_of(app, pair) : nc.A_DIM})
		case e > 0:
			append(&out, Seg{eighths[e], attr_of(app, on_track(pair))})
		case app.track:
			append(&out, Seg{" ", attr_of(app, .Track)})
		case:
			append(&out, Seg{app.g.dot, nc.A_DIM})
		}
	}
	return out[:]
}

// A bar of eighths, no track: the folder's share of the largest folder.
@(private = "file")
bar_text :: proc(app: ^App, w: int, frac: f64) -> string {
	if w <= 0 {
		return ""
	}
	if !app.g.braille {
		return strings.repeat("#", int(math.round(clamp(frac, 0, 1) * f64(w))), context.temp_allocator)
	}
	eighths := [9]string{"", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"}
	cells := int(math.round(clamp(frac, 0, 1) * f64(w) * 8))
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< cells / 8 {
		strings.write_string(&b, "█")
	}
	strings.write_string(&b, eighths[cells % 8])
	return strings.to_string(b)
}

@(private = "file")
volume_panel :: proc(app: ^App, wide: bool, iw: int) -> Panel {
	v := &app.vol
	name := v.name != "" ? v.name : (v.mount != "" ? v.mount : "")
	p := panel({{"Volume", nc.A_BOLD | attr_of(app, .Disk)}, {name != "" ? fmt.tprintf("  %s", name) : "", nc.A_BOLD}})
	if !v.ok {
		append(&p.lines, L({"could not be read: ", attr_of(app, .Warn)}, {v.err, attr_of(app, .Warn)}))
		return p
	}
	free := Seg{disk.fmt_size(v.n.avail), nc.A_BOLD | attr_of(app, free_pair(v))}
	total := disk.fmt_size(v.n.total)
	where_ := fmt.tprintf("%s %s %s", disk.device(v.from), app.g.dot, v.fstype)
	if !v.local {
		where_ = fmt.tprintf("%s %s not local", where_, app.g.dot)
	}
	if wide {
		kv(&p, "free", VOL_LABEL_W, free, {fmt.tprintf("  of %s", total), nc.A_DIM})
		append(&p.lines, Insp_Line{meter_segs(app, iw, disk.not_free(v.n), free_pair(v)), 0})
		if v.used_ok {
			kv(&p, "used", VOL_LABEL_W, {disk.fmt_size(v.used), 0}, {"  by this volume", nc.A_DIM})
		} else {
			kv(&p, "used", VOL_LABEL_W, {"not read", nc.A_DIM})
		}
		kv(&p, "purgeable", VOL_LABEL_W, {"not read", nc.A_DIM})
		append(&p.lines, L())
		kv(&p, "mount", VOL_LABEL_W, {inspect.mid(v.mount, max(1, iw - VOL_LABEL_W)), 0})
		kv(&p, "device", VOL_LABEL_W, {where_, 0})
		if v.fstype == "apfs" {
			append(&p.lines, L({"the volumes of an APFS container", nc.A_DIM}))
			append(&p.lines, L({"share its size and free space", nc.A_DIM}))
		}
		return p
	}
	used := v.used_ok ? part({"used ", nc.A_DIM}, {disk.fmt_size(v.used), 0}, {" by this volume", nc.A_DIM}) : part({"used: not read", nc.A_DIM})
	flow(&p.lines, {part({"free ", nc.A_DIM}, free, {fmt.tprintf(" of %s", total), nc.A_DIM}), used}, iw, fmt.tprintf(" %s ", app.g.dot))
	append(&p.lines, Insp_Line{meter_segs(app, iw, disk.not_free(v.n), free_pair(v)), 0})
	flow(&p.lines, {part({where_, nc.A_DIM}), part({inspect.mid(v.mount, max(1, iw)), nc.A_DIM})}, iw, fmt.tprintf(" %s ", app.g.dot))
	if v.fstype == "apfs" {
		append(&p.lines, L({"APFS: the container's volumes share its free space", nc.A_DIM}))
	}
	append(&p.lines, L({"purgeable: not read", nc.A_DIM}))
	return p
}

// "1 file", "1,234 files".
@(private = "file")
n_files :: proc(n: i64) -> string {
	return fmt.tprintf("%s %s", group(n), n == 1 ? "file" : "files")
}

@(private = "file")
SPIN := [8]string{"⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"}

// The Counted panel with exactly `rows` lines inside (at least 7): a column header when
// there is room for the logical column, the shown folder's rows, then a blank row (or
// "↓ N more"), the folder's totals, the source's state, and up to 2 rows of what in the
// folder was measured apart or not at all.
@(private = "file")
counted_panel :: proc(app: ^App, iw, rows: int) -> Panel {
	s := app.scan
	st := scan_state(s)
	src := disk_src(app)
	lv := disk_level(app)
	path := head_cut(level_path(app), max(8, iw - 26))
	saved := src.tree != nil && lv.node < src.n && src.nodes[lv.node].counted < app.start_ms
	p := panel({{"Counted", nc.A_BOLD | attr_of(app, .Count)}, {fmt.tprintf("  in %s", path), nc.A_BOLD}}, {{saved ? "saved" : "allocated", nc.A_DIM}})
	key := nc.A_BOLD | attr_of(app, .Busy)
	warn := attr_of(app, .Warn)
	if lv.files {
		return files_panel(app, src, lv, iw, rows, path)
	}
	if src.n == 0 {
		append(&p.lines, L({"Not counted yet.", 0}))
		append(&p.lines, L({"s", key}, {fmt.tprintf(" count every file under %s", path), nc.A_DIM}))
		append(&p.lines, L({"x", key}, {" stops it. Nothing runs until s.", nc.A_DIM}))
		if app.cache.note != "" {
			append(&p.lines, L({app.cache.note, warn}))
		}
		for len(p.lines) < rows {
			append(&p.lines, L())
		}
		return p
	}
	kids := rows_of(src, lv.node)
	nd := &src.nodes[lv.node]
	recount := in_folder_count(app, src, lv.node) // these numbers are being counted again
	partial := (!src.cached && st != .Complete) || (src.tree != nil && nd.partial)
	dim := partial || recount
	name_w := iw >= 50 ? 22 : 16
	size_w := 9
	log_w := iw >= 50 ? 9 : 0
	files_w := iw >= 60 ? 12 : 0
	bar_w := max(0, iw - 1 - name_w - size_w - log_w - 2 - files_w - 1)
	if log_w > 0 {
		hdr := fmt.tprintf("%s%s%s", pad("", 1 + name_w), lpad("allocated", size_w), lpad("logical", log_w))
		append(&p.lines, L({hdr, nc.A_DIM}))
	}
	list_h := max(1, rows - 5 - len(p.lines))
	app.disk_page = list_h
	// The key is set only by keys: until one moves it, the first row is selected, so a
	// live scan's reordering does not pin whatever came first.
	sel := disk.index_of(kids, lv.sel)
	if sel < lv.top {
		lv.top = sel
	}
	if sel >= lv.top + list_h {
		lv.top = sel - list_h + 1
	}
	lv.top = clamp(lv.top, 0, max(0, len(kids) - list_h))
	biggest := i64(1)
	for k in kids {
		biggest = max(biggest, k.alloc)
	}
	here := lv.node == 0 ? short_root(app) : cleaned(src.nodes[lv.node].name)
	if len(kids) == 0 {
		append(&p.lines, L({partial ? "nothing counted here yet" : "no files or folders counted here", nc.A_DIM}))
	}
	for k in lv.top ..< min(len(kids), lv.top + list_h) {
		ch := kids[k]
		on := k == sel
		at :: proc(app: ^App, sel: bool, pr: Pair, flags: c.int) -> c.int {
			return attr_of(app, sel ? on_sel(pr) : pr) | flags | (sel ? nc.A_BOLD : 0)
		}
		name, name_attr := ch.name, c.int(0)
		unreadable := ch.kind == .Folder && ch.files == 0 && ch.errors > 0
		mount := ch.kind == .Folder && ch.files == 0 && ch.mounts > 0 && !unreadable
		switch ch.kind {
		case .Folder:
			name = strings.concatenate({ch.name, "/"}, context.temp_allocator) // a folder: enter opens it
		case .Files:
			name, name_attr = here != "" && inspect.runes(here) <= name_w - 10 ? fmt.tprintf("files in %s", here) : "files here", nc.A_DIM
		case .Past_Limit:
			name, name_attr = "other folders", nc.A_DIM
		}
		size, logical := disk.fmt_size(u64(ch.alloc)), disk.fmt_size(u64(ch.bytes))
		switch {
		case unreadable || mount:
			size, logical = "-", "-"
		case ch.errors > 0:
			size = strings.concatenate({app.g.atleast, size}, context.temp_allocator)
			logical = strings.concatenate({app.g.atleast, logical}, context.temp_allocator)
		}
		row := make([dynamic]Seg, context.temp_allocator)
		append(&row, Seg{on ? app.g.cursor : " ", on ? at(app, true, .Mem, 0) : 0})
		append(&row, Seg{pad(inspect.cut(name, name_w - 1), name_w), at(app, on, .None, name_attr)})
		append(&row, Seg{lpad(size, size_w), at(app, on, ch.errors > 0 ? .Warn : .None, dim || unreadable || mount ? nc.A_DIM : 0)})
		if log_w > 0 {
			append(&row, Seg{lpad(logical, log_w), at(app, on, .None, nc.A_DIM)})
		}
		append(&row, Seg{"  ", at(app, on, .None, 0)})
		// Unreadable and other-volume rows say so across the bar and file columns.
		switch {
		case unreadable:
			append(&row, Seg{pad(inspect.cut("unreadable", bar_w + files_w), bar_w + files_w), at(app, on, .Warn, 0)})
		case mount:
			append(&row, Seg{pad(inspect.cut("other volume", bar_w + files_w), bar_w + files_w), at(app, on, .None, nc.A_DIM)})
		case:
			bar := bar_text(app, bar_w, f64(ch.alloc) / f64(biggest))
			append(&row, Seg{pad(bar, bar_w), at(app, on, .Count, dim ? nc.A_DIM : 0)})
		}
		if files_w > 0 && !unreadable && !mount {
			append(&row, Seg{lpad(ch.kind == .Past_Limit && ch.files == 0 ? "" : n_files(ch.files), files_w), at(app, on, .None, nc.A_DIM)})
		}
		append(&row, Seg{" ", at(app, on, .None, 0)})
		append(&p.lines, Insp_Line{row[:], 0})
	}
	more := len(kids) - lv.top - list_h
	if more > 0 {
		append(&p.lines, L({fmt.tprintf("%s %d more", app.g.braille ? "↓" : "v", more), nc.A_DIM}))
	} else {
		append(&p.lines, L())
	}

	// The shown folder's totals in plain words: allocated, then logical, then file entries.
	tail := ""
	switch {
	case recount:
		tail = " (last count)"
	case src.cached:
		if nd.partial {
			tail = " (partial)"
		}
	case st == .Cancelled:
		tail = " (partial)"
	case st != .Complete:
		tail = " so far"
	}
	dot := fmt.tprintf(" %s ", app.g.dot)
	errs_here := stat_of(src, lv.node, .Tot_Errors)
	ge := errs_here > 0 ? app.g.atleast : ""
	append(&p.lines, L({strings.concatenate({ge, disk.fmt_size(u64(stat_of(src, lv.node, .Tot_Alloc)))}, context.temp_allocator), nc.A_BOLD | attr_of(app, .Count)}, {" allocated", nc.A_DIM}, {dot, nc.A_DIM},
		{strings.concatenate({ge, disk.fmt_size(u64(stat_of(src, lv.node, .Tot_Bytes)))}, context.temp_allocator), 0}, {" logical", nc.A_DIM}, {dot, nc.A_DIM}, {n_files(stat_of(src, lv.node, .Tot_Files)), 0}, {tail, nc.A_DIM}))

	// The state: a folder count running, the root count running, done, cancelled, or the
	// date of the count shown (saved: from before this zmon started).
	secs := time.duration_seconds(scan_elapsed(s))
	errs := src.cached ? errs_here : sync.atomic_load(&s.errors)
	unread := Seg{fmt.tprintf("%s unreadable", group(errs)), errs > 0 ? warn : nc.A_DIM}
	now := unix_ms()
	ago :: proc(now, t: i64) -> string {
		return fmt_up(max(now - t, 0) * 1000)
	}
	spin := app.g.braille ? SPIN[(mono_ns(app) / 100_000_000) % len(SPIN)] : "*"
	switch {
	case folder_busy(app):
		fs := app.sub
		what := "this folder"
		if !(src.id == app.sub_src && lv.node == app.sub_node) {
			what = strings.concatenate({cleaned(app.sub_names[len(app.sub_names) - 1]), "/"}, context.temp_allocator)
		}
		if scan_state(fs) == .Cancelling {
			append(&p.lines, L({"stopping...", warn}))
		} else {
			fsecs := time.duration_seconds(scan_elapsed(fs))
			append(&p.lines, L({spin, key}, {fmt.tprintf(" counting %s%s%s%s%.0f s%s", what, dot, n_files(sync.atomic_load(&fs.files)), dot, fsecs, dot), attr_of(app, .Busy)}, {"x", key}, {" cancel", nc.A_DIM}))
		}
	case src.cached:
		word := nd.counted < app.start_ms ? "saved" : "counted"
		switch {
		case nd.mixed:
			// The folders here counted at other times than the rest, with the newest date
			// under each.
			newest := make([]i64, src.n, context.temp_allocator)
			for i in 0 ..< src.n {
				newest[i] = src.nodes[i].counted
			}
			for i := src.n - 1; i > 0; i -= 1 {
				pa := src.nodes[i].parent
				newest[pa] = max(newest[pa], newest[i])
			}
			k, which, latest := 0, -1, i64(0)
			for i in 1 ..< src.n {
				if x := &src.nodes[i]; x.parent == lv.node && (x.counted != nd.counted || x.mixed) {
					k, which, latest = k + 1, i, max(latest, newest[i])
				}
			}
			rest := Seg{fmt.tprintf("the rest %s ago", ago(now, nd.counted)), nc.A_DIM}
			switch k {
			case 0:
				append(&p.lines, L({"counted at different times", attr_of(app, .Busy)}, {dot, nc.A_DIM}, rest))
			case 1:
				append(&p.lines, L({fmt.tprintf("%s/ counted %s ago", cleaned(src.nodes[which].name), ago(now, latest)), attr_of(app, .Busy)}, {dot, nc.A_DIM}, rest))
			case:
				append(&p.lines, L({fmt.tprintf("%d folders newer, last %s ago", k, ago(now, latest)), attr_of(app, .Busy)}, {dot, nc.A_DIM}, rest))
			}
		case nd.partial:
			append(&p.lines, L({fmt.tprintf("from a cancelled count %s ago", ago(now, nd.counted)), warn}, {dot, nc.A_DIM}, unread))
		case:
			append(&p.lines, L({fmt.tprintf("%s %s ago", word, ago(now, nd.counted)), attr_of(app, .Busy)}, {dot, nc.A_DIM}, unread, {dot, nc.A_DIM}, {"s", key}, {" counts again", nc.A_DIM}))
		}
	case st == .Running:
		line := L({spin, key}, {fmt.tprintf(" counting %s %.0f s %s ", app.g.dot, secs, app.g.dot), attr_of(app, .Busy)}, {"x", key}, {" cancel", nc.A_DIM}, {sync.atomic_load(&s.pending) > 0 ? fmt.tprintf("%shard-linked files added at the end", dot) : "", nc.A_DIM})
		append(&p.lines, line)
	case st == .Cancelling:
		append(&p.lines, L({"stopping...", warn}))
	case st == .Complete:
		done := time.duration_seconds(time.tick_since(s.finished))
		note := app.cache.note != "" && app.cache.saved == s.gen ? app.cache.note : ""
		append(&p.lines, L(unread, {fmt.tprintf("%s%.1f s%sdone %s ago", dot, secs, dot, fmt_up(i64(done * 1e6))), nc.A_DIM}, {note != "" ? strings.concatenate({dot, note}, context.temp_allocator) : "", warn}))
	case st == .Cancelled:
		kept := app.cache.loaded ? fmt.tprintf("%ssaved count kept", dot) : ""
		append(&p.lines, L({fmt.tprintf("cancelled after %.1f s", secs), warn}, {dot, nc.A_DIM}, unread, {kept, nc.A_DIM}))
	}

	// What here was measured apart or not at all.
	parts := make([dynamic][]Seg, context.temp_allocator)
	nt :: proc(parts: ^[dynamic][]Seg, n: i64, one, many: string, attr: c.int) {
		if n > 0 {
			append(parts, part({fmt.tprintf("%s %s", group(n), n == 1 ? one : many), attr}))
		}
	}
	nt(&parts, stat_of(src, lv.node, .Own_Errors), "unreadable here", "unreadable here", warn)
	if src.cached {
		if src.tree == &app.merged && app.cache.note != "" {
			append(&parts, part({app.cache.note, warn})) // the folder count was not saved
		}
		if n := nd.links_out; n > 0 {
			// one file per folder count that met it: an upper bound
			append(&parts, part({fmt.tprintf("up to %s hard-linked %s counted twice", group(n), n == 1 ? "file" : "files"), warn}))
		}
	}
	nt(&parts, stat_of(src, lv.node, .Tot_Mounts), "mount point not crossed", "mount points not crossed", nc.A_DIM)
	nt(&parts, stat_of(src, lv.node, .Own_Links), "hard-linked here (blocks once, first path)", "hard-linked here (blocks once, first path)", nc.A_DIM)
	nt(&parts, stat_of(src, lv.node, .Own_Sparse), "sparse or compressed here", "sparse or compressed here", nc.A_DIM)
	nt(&parts, stat_of(src, lv.node, .Own_Dataless), "cloud-only here (not on this Mac)", "cloud-only here (not on this Mac)", nc.A_DIM)
	nt(&parts, stat_of(src, lv.node, .Own_Other), "link or other entry not followed", "links or other entries not followed", nc.A_DIM)
	nt(&parts, stat_of(src, lv.node, .Untracked), fmt.tprintf("folder past the %s limit", group(SCAN_NODES_MAX)), fmt.tprintf("folders past the %s limit", group(SCAN_NODES_MAX)), nc.A_DIM)
	nt(&parts, stat_of(src, lv.node, .Dropped), "smaller folder not saved", "smaller folders not saved", nc.A_DIM)
	if lv.node == 0 {
		over := src.cached ? src.tree.meta.links_over : sync.atomic_load(&s.links_over)
		if src.cached && nd.mixed {
			// each folder count adds its own: past counts of the same folder are not taken off
			if over > 0 {
				append(&parts, part({fmt.tprintf("up to %s hard-linked past the limit: not in allocated", group(over)), warn}))
			}
		} else {
			nt(&parts, over, "hard-linked past the limit: not in allocated", "hard-linked past the limit: not in allocated", warn)
		}
	}
	notes := make([dynamic]Insp_Line, context.temp_allocator)
	flow(&notes, parts[:], iw, dot)
	for k in 0 ..< 2 {
		append(&p.lines, k < len(notes) ? notes[k] : L())
	}
	for len(p.lines) < rows {
		append(&p.lines, L())
	}
	return p
}

// The files directly in lv.node, read on demand: largest allocated first, at most
// FILES_KEEP, each with its logical size and what is special about it; then the folder's
// file totals, when it was read and how many are shown, and what was left out.
@(private = "file")
files_panel :: proc(app: ^App, src: Disk_Src, lv: ^Disk_Level, iw, rows: int, path: string) -> Panel {
	f := &app.files
	key := nc.A_BOLD | attr_of(app, .Busy)
	warn := attr_of(app, .Warn)
	p := panel({{"Files", nc.A_BOLD | attr_of(app, .Count)}, {fmt.tprintf("  in %s", path), nc.A_BOLD}}, {{"allocated", nc.A_DIM}})
	fill :: proc(p: ^Panel, rows: int) {
		for len(p.lines) < rows {
			append(&p.lines, L())
		}
	}
	list, ready := disk_file_rows(app)
	if !ready {
		append(&p.lines, L({fmt.tprintf("reading the files here, %.0f s...", time.duration_seconds(time.tick_since(f.started))), attr_of(app, .Busy)}))
		append(&p.lines, L({app.g.back, key}, {" goes back; the read stops", nc.A_DIM}))
		fill(&p, rows)
		return p
	}
	r := &f.res
	if !r.ok {
		append(&p.lines, L({fmt.tprintf("could not list the files: %s", r.err), warn}))
		append(&p.lines, L({"r", key}, {" reads again", nc.A_DIM}))
		fill(&p, rows)
		return p
	}
	name_w := iw >= 50 ? 26 : 16
	size_w := 9
	log_w := iw >= 50 ? 9 : 0
	tag_w := iw >= 60 ? 12 : 0
	bar_w := max(0, iw - 1 - name_w - size_w - log_w - 2 - tag_w - 1)
	if log_w > 0 {
		append(&p.lines, L({fmt.tprintf("%s%s%s", pad("", 1 + name_w), lpad("allocated", size_w), lpad("logical", log_w)), nc.A_DIM}))
	}
	list_h := max(1, rows - 5 - len(p.lines))
	app.disk_page = list_h
	sel := clamp(max(lv.sel, 0), 0, max(0, len(list) - 1))
	if sel < lv.top {
		lv.top = sel
	}
	if sel >= lv.top + list_h {
		lv.top = sel - list_h + 1
	}
	lv.top = clamp(lv.top, 0, max(0, len(list) - list_h))
	biggest := i64(1)
	for x in list {
		biggest = max(biggest, x.alloc)
	}
	if len(list) == 0 {
		append(&p.lines, L({"no regular files directly here", nc.A_DIM}))
	}
	for k in lv.top ..< min(len(list), lv.top + list_h) {
		x := list[k]
		on := k == sel
		at :: proc(app: ^App, sel: bool, pr: Pair, flags: c.int) -> c.int {
			return attr_of(app, sel ? on_sel(pr) : pr) | flags | (sel ? nc.A_BOLD : 0)
		}
		tag := ""
		switch {
		case x.dataless:
			tag = "cloud-only"
		case x.alloc < x.size:
			tag = "sparse/cmp"
		case x.nlink > 1:
			tag = fmt.tprintf("%d links", x.nlink)
		}
		row := make([dynamic]Seg, context.temp_allocator)
		append(&row, Seg{on ? app.g.cursor : " ", on ? at(app, true, .Mem, 0) : 0})
		append(&row, Seg{pad(inspect.mid(cleaned(x.name), name_w - 1), name_w), at(app, on, .None, 0)})
		append(&row, Seg{lpad(disk.fmt_size(u64(x.alloc)), size_w), at(app, on, .None, 0)})
		if log_w > 0 {
			append(&row, Seg{lpad(disk.fmt_size(u64(x.size)), log_w), at(app, on, .None, nc.A_DIM)})
		}
		append(&row, Seg{"  ", at(app, on, .None, 0)})
		append(&row, Seg{pad(bar_text(app, bar_w, f64(x.alloc) / f64(biggest)), bar_w), at(app, on, .Count, 0)})
		if tag_w > 0 {
			append(&row, Seg{lpad(tag, tag_w), at(app, on, .None, nc.A_DIM)})
		}
		append(&row, Seg{" ", at(app, on, .None, 0)})
		append(&p.lines, Insp_Line{row[:], 0})
	}
	more := len(list) - lv.top - list_h
	append(&p.lines, more > 0 ? L({fmt.tprintf("%s %d more", app.g.braille ? "↓" : "v", more), nc.A_DIM}) : L())
	dot := fmt.tprintf(" %s ", app.g.dot)
	append(&p.lines, L({disk.fmt_size(u64(r.alloc)), nc.A_BOLD | attr_of(app, .Count)}, {" allocated", nc.A_DIM}, {dot, nc.A_DIM}, {disk.fmt_size(u64(r.size)), 0}, {" logical", nc.A_DIM}, {dot, nc.A_DIM}, {n_files(r.files), 0}, {" here", nc.A_DIM}))
	ago := max(0, time.to_unix_seconds(time.now()) - r.read_unix)
	shown := i64(len(list)) < r.files ? fmt.tprintf("largest %d of %s shown", len(list), group(r.files)) : "all shown"
	append(&p.lines, L({fmt.tprintf("read %s ago", fmt_up(ago * 1_000_000)), nc.A_DIM}, {dot, nc.A_DIM}, {shown, i64(len(list)) < r.files ? warn : nc.A_DIM}, {dot, nc.A_DIM}, {"r", key}, {" reads again", nc.A_DIM}))
	parts := make([dynamic][]Seg, context.temp_allocator)
	if r.stopped {
		append(&parts, part({fmt.tprintf("stopped after %s entries: more not read", group(FILES_READ_MAX)), warn}))
	}
	if r.errors > 0 {
		append(&parts, part({fmt.tprintf("%s unreadable", group(r.errors)), warn}))
	}
	if x := &src.nodes[lv.node]; sync.atomic_load(&x.ino) != 0 && (sync.atomic_load(&x.ino) != r.ino || sync.atomic_load(&x.dev) != r.dev) {
		append(&parts, part({"this folder was replaced since the count", warn}))
	}
	if r.linked > 0 {
		append(&parts, part({fmt.tprintf("%s hard-linked: blocks once in the total", group(r.linked)), nc.A_DIM}))
	}
	if r.other > 0 {
		append(&parts, part({fmt.tprintf("%s folders, links, or other entries not listed here", group(r.other)), nc.A_DIM}))
	}
	notes := make([dynamic]Insp_Line, context.temp_allocator)
	flow(&notes, parts[:], iw, dot)
	for k in 0 ..< 2 {
		append(&p.lines, k < len(notes) ? notes[k] : L())
	}
	fill(&p, rows)
	return p
}

// "829.2G used by this volume  ≠  3.4M allocated under ~": the volume's use and the
// scan's sum side by side, never one bar. The sum is of the files under the root on its
// volume; clones can share blocks, so part of it may not be unique.
@(private = "file")
compare_line :: proc(app: ^App, wide: bool) -> []Seg {
	v := &app.vol
	out := make([dynamic]Seg, context.temp_allocator)
	append(&out, Seg{" ", 0})
	if v.ok && v.used_ok {
		append(&out, Seg{disk.fmt_size(v.used), nc.A_BOLD | attr_of(app, .Disk)}, Seg{" used by this volume", nc.A_DIM})
	} else {
		append(&out, Seg{"volume use not read", attr_of(app, .Warn)})
	}
	src := disk_src(app)
	if src.n == 0 {
		append(&out, Seg{fmt.tprintf(" %s nothing counted yet", app.g.dot), nc.A_DIM})
		return out[:]
	}
	st := scan_state(app.scan)
	append(&out, Seg{app.g.braille ? "  ≠  " : "  !=  ", nc.A_BOLD})
	append(&out, Seg{disk.fmt_size(u64(stat_of(src, 0, .Tot_Alloc))), nc.A_BOLD | attr_of(app, .Count)})
	words := " allocated under the root"
	switch {
	case src.cached:
		r := &src.nodes[0]
		switch {
		case r.partial:
			words = " allocated under the root (partial)"
		case r.mixed:
			words = " allocated under the root (counted at different times)"
		case r.counted < app.start_ms:
			words = " allocated under the root (saved)"
		}
	case st == .Cancelled:
		words = " allocated under the root (partial)"
	case st != .Complete:
		words = " allocated under the root so far"
	}
	append(&out, Seg{words, nc.A_DIM})
	if wide {
		append(&out, Seg{"   clones can share blocks: not all of it is unique", nc.A_DIM})
	}
	return out[:]
}

draw_disk :: proc(app: ^App, y, h, cols: int) {
	if h <= 0 {
		return
	}
	wide := cols >= DISK_WIDE_MIN
	rows := make([dynamic]Row, context.temp_allocator)
	short := h < 14 // no spacer row on top, no blank row before the compare line
	top := short ? 0 : 1
	trim :: proc(p: ^Panel, n: int) {
		if len(p.lines) > n {
			resize(&p.lines, max(n, 0))
		}
	}
	if wide {
		w1 := VOL_PANEL_W
		w2 := cols - w1 - 1
		below := short ? 1 : 2
		inner := max(7, h - top - 2 - below)
		vp := volume_panel(app, true, w1 - 4)
		if !short {
			inner = max(inner, len(vp.lines))
		}
		trim(&vp, inner) // a short pane keeps the Volume panel's first rows
		cp := counted_panel(app, w2 - 4, inner)
		hjoin(app, &rows, box(app, &vp, w1, false), box(app, &cp, w2, false), w1, w2)
		if !short {
			append(&rows, Row{})
		}
		append(&rows, compare_line(app, true))
	} else {
		vp := volume_panel(app, false, cols - 4)
		// The Counted panel keeps 5 rows inside; the Volume panel gives up rows first.
		trim(&vp, h - top - 9 - 2 - 1)
		if len(vp.lines) > 0 {
			vb := box(app, &vp, cols, false)
			append(&rows, ..vb[:])
		}
		inner := max(7, h - top - len(rows) - 3) // 2 borders, the compare line
		cp := counted_panel(app, cols - 4, inner)
		add_box(app, &rows, &cp, cols, false)
		append(&rows, compare_line(app, false))
	}
	for k in 0 ..< min(len(rows), h - top) {
		draw_segs(app, y + top + k, 0, cols, rows[k])
	}
}

// The Disk view's keys, each key bold cyan, its action dim; for 3 s after a key that
// did nothing, why (in the warning color).
draw_disk_footer :: proc(app: ^App, y, cols: int) {
	if draw_layout_note(app, y, cols) {
		return
	}
	if mono_ns(app) < app.disk_note_ns {
		put(app, y, 0, app.disk_note, cols, app.disk_note_good ? attr_of(app, .Busy) : attr_of(app, .Warn) | nc.A_BOLD)
		return
	}
	sr := short_root(app)
	src := disk_src(app)
	lv := disk_level(app)
	deep := len(app.disk_levels) > 1
	keys := make([dynamic][2]string, context.temp_allocator)
	st := scan_state(app.scan)
	busy := scan_active(app.scan) || folder_busy(app)
	// What s counts: the folder shown, by name ("~" or the root's own name at the top).
	what := sr
	switch {
	case src.n > 0 && lv.node > 0:
		what = fmt.tprintf("%s/", inspect.cut(cleaned(src.nodes[lv.node].name), 20))
	case sr == "":
		base := app.scan.root[strings.last_index_byte(app.scan.root, '/') + 1:]
		what = base != "" ? fmt.tprintf("%s/", inspect.cut(cleaned(base), 20)) : "/"
	}
	k :: proc(keys: ^[dynamic][2]string, key, action: string) {
		append(keys, [2]string{key, action})
	}
	switch {
	case lv.files:
		if busy {
			k(&keys, "x", "cancel")
		}
		k(&keys, app.g.back, "back")
		k(&keys, "f", "show in Finder")
		k(&keys, "r", "read again")
		k(&keys, app.g.keys, "select")
		if !busy {
			k(&keys, "s", fmt.tprintf("count %s", what))
		}
	case src.n == 0:
		k(&keys, "s", sr != "" ? fmt.tprintf("count %s", sr) : "count sizes")
	case:
		if busy {
			k(&keys, "x", "cancel")
		}
		k(&keys, app.g.enter, "open")
		if deep {
			k(&keys, app.g.back, "back")
		}
		k(&keys, "f", "Finder")
		k(&keys, app.g.keys, "select")
		if !busy {
			k(&keys, "s", fmt.tprintf("count %s", what))
		}
	}
	k(&keys, "1", "processes")
	if st != .Running && st != .Cancelling {
		k(&keys, "v", "layout")
	}
	k(&keys, "q", "quit")
	segs := make([dynamic]Seg, context.temp_allocator)
	for k in keys {
		if len(segs) > 0 {
			append(&segs, Seg{"  ", 0})
		}
		append(&segs, Seg{k[0], nc.A_BOLD | attr_of(app, .Busy)}, Seg{fmt.tprintf(" %s", k[1]), nc.A_DIM})
	}
	draw_segs(app, y, 0, cols, segs[:])
}
