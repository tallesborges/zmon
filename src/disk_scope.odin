package zmon

import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import "../disk"

// s in the Disk view counts the folder shown, with everything under it: the root at the
// top, else that folder alone (also from its Files list, which is read again at once).
// A folder count runs on its own scan (app.sub) while the view keeps showing the last
// count. When it completes, its folders replace that folder's in the tree shown
// (disk.merge): other folders keep their numbers and dates, the folders above it get the
// difference and are marked mixed, and the view stays where it is. The new tree is
// saved like a root count. A cancelled or failed folder count changes nothing.

// The names of node's folders under the root, outermost first.
node_names :: proc(src: Disk_Src, node: int, allocator := context.temp_allocator) -> []string {
	names := make([dynamic]string, allocator)
	for k := node; k > 0; k = src.nodes[k].parent {
		append(&names, strings.clone(src.nodes[k].name, allocator))
	}
	slice.reverse(names[:])
	return names[:]
}

// The child folder of parent named name, or -1.
find_child :: proc(src: Disk_Src, parent: int, name: string) -> int {
	for i in parent + 1 ..< src.n {
		if src.nodes[i].parent == parent && src.nodes[i].name == name {
			return i
		}
	}
	return -1
}

// The folder at names under the root, or -1.
find_path :: proc(src: Disk_Src, names: []string) -> int {
	if src.n == 0 {
		return -1
	}
	at := 0
	for name in names {
		if at = find_child(src, at, name); at < 0 {
			return -1
		}
	}
	return at
}

// A folder count is running, stopping, or done but not used yet (disk_folder_done runs
// after the keys of the same loop turn).
folder_busy :: proc(app: ^App) -> bool {
	st := scan_state(app.sub)
	return scan_active(app.sub) || ((st == .Complete || st == .Cancelled) && app.sub_done != app.sub.gen)
}

// The root at its path is not the one src counted (it was moved or replaced).
root_replaced :: proc(app: ^App, src: Disk_Src) -> bool {
	dev, ino := app.scan.root_dev, app.scan.root_ino
	if src.tree != nil {
		dev, ino = src.tree.meta.root_dev, src.tree.meta.root_ino
	}
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(app.scan.root, context.temp_allocator), &st) != .OK {
		return true
	}
	return u64(st.st_dev) != dev || u64(st.st_ino) != ino
}

// Why the folder at names under the root cannot be counted now, or "": each folder on
// its path must still be a folder, not a symlink (the path is made from names counted
// earlier, and only its last part is opened with O_NOFOLLOW).
path_problem :: proc(app: ^App, names: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, app.scan.root)
	for name in names {
		if strings.to_string(b) != "/" {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, name)
		st: posix.stat_t
		switch {
		case posix.lstat(strings.clone_to_cstring(strings.to_string(b), context.temp_allocator), &st) != .OK:
			return "this folder is gone: the last count kept"
		case posix.S_ISLNK(st.st_mode):
			return "a folder on its path is a symlink now: not counted"
		case !posix.S_ISDIR(st.st_mode):
			return "it is not a folder now: not counted"
		}
	}
	return ""
}

// While a folder count runs: node is that folder or a folder under it, in src.
in_folder_count :: proc(app: ^App, src: Disk_Src, node: int) -> bool {
	if !scan_active(app.sub) || src.id != app.sub_src {
		return false
	}
	for k := node; k >= 0; k = src.nodes[k].parent {
		if k == app.sub_node {
			return true
		}
	}
	return false
}

// A new count of the whole root: the view goes back to the root (no path points into
// another count's folders).
disk_count_root :: proc(app: ^App) {
	if folder_busy(app) {
		return
	}
	if scan_start(app.scan) {
		app.scan_shown = true
		cache_free(&app.merged)
	}
}

// s: the root at the top (or before any count), else the folder shown.
disk_count :: proc(app: ^App) {
	if scan_active(app.scan) || folder_busy(app) {
		return
	}
	src := disk_src(app)
	lv := disk_level(app)
	if src.n == 0 || lv.node == 0 {
		disk_count_root(app)
		return
	}
	if root_replaced(app, src) {
		disk_note(app, "the root was replaced: s at the top counts it again")
		return
	}
	names := node_names(src, lv.node)
	if why := path_problem(app, names); why != "" {
		disk_note(app, why)
		return
	}
	path := disk_path(app, src, lv.node)
	delete(app.sub.root)
	app.sub.root = strings.clone(path)
	for n in app.sub_names {
		delete(n)
	}
	clear(&app.sub_names)
	for n in names {
		append(&app.sub_names, strings.clone(n))
	}
	app.sub_node, app.sub_src = lv.node, src.id
	dev := app.scan.root_dev // stay on the root's volume, as a root count does
	if src.tree != nil {
		dev = src.tree.meta.root_dev
	}
	scan_start(app.sub, dev)
	if lv.files {
		lv.sel, lv.top = -1, 0
		files_request(&app.files, path) // the list now, not when the count ends
	}
}

// After a folder count ends: a complete one replaces that folder in the tree shown and
// is saved; a cancelled or failed one leaves everything as it was, with a note.
disk_folder_done :: proc(app: ^App) {
	s := app.sub
	app.sub_done = s.gen
	if scan_state(s) == .Cancelled {
		disk_note(app, "folder count cancelled: the last count kept")
		return
	}
	if s.root_errno != .NONE || (sync.atomic_load(&s.dirs) == 0 && s.nodes[0].st[.Tot_Mounts] == 0) {
		#partial switch s.root_errno {
		case .ENOENT, .ENOTDIR:
			disk_note(app, "this folder is gone: the last count kept")
		case .EACCES, .EPERM:
			disk_note(app, "permission denied: the last count kept")
		case .ELOOP:
			disk_note(app, "it is a symlink now, not followed: the last count kept")
		case:
			disk_note(app, "the folder could not be read: the last count kept")
		}
		return
	}
	src := disk_src(app)
	if src.id != app.sub_src || root_replaced(app, src) {
		disk_note(app, "the count shown changed: the folder count was not used")
		return
	}
	scope := find_path(src, app.sub_names[:])
	if scope <= 0 {
		disk_note(app, "the count shown changed: the folder count was not used")
		return
	}
	now := scan_end_ms(s)
	// The levels shown, by name, to find them again in the new tree.
	lv_names := make([][]string, len(app.disk_levels), context.temp_allocator)
	sel_names := make([]string, len(app.disk_levels), context.temp_allocator)
	for lv, k in app.disk_levels {
		lv_names[k] = node_names(src, lv.node)
		if !lv.files && lv.sel > 0 && lv.sel < src.n {
			sel_names[k] = strings.clone(src.nodes[lv.sel].name, context.temp_allocator)
		}
	}
	meta: disk.Cache
	partial: bool
	if src.tree != nil {
		meta, partial = src.tree.meta, src.nodes[0].partial
	} else {
		sc := app.scan
		partial = scan_state(sc) == .Cancelled
		meta = {
			root          = sc.root,
			root_dev      = sc.root_dev,
			root_ino      = sc.root_ino,
			finished_unix = scan_end_ms(sc) / 1000,
			elapsed_ms    = i64(time.duration_milliseconds(sc.elapsed)),
			links_over    = sync.atomic_load(&sc.links_over),
		}
	}
	base := tree_nodes(src.nodes, src.n, src.tree != nil ? 0 : scan_end_ms(app.scan), partial)
	defer delete(base)
	sub := tree_nodes(s.nodes, scan_nodes(s))
	defer delete(sub)
	merged := disk.merge(base, scope, sub, now, s.links_out)
	defer delete(merged)
	// In memory: at most SCAN_NODES_MAX folders, the paths shown and counted kept first.
	pri := make([]bool, len(merged), context.temp_allocator)
	mark :: proc(nodes: []disk.Cache_Node, pri: []bool, names: []string) {
		for k := disk.resolve(nodes, names); k > 0; k = nodes[k].parent {
			pri[k] = true
		}
	}
	mark(merged, pri, app.sub_names[:])
	for n in lv_names {
		mark(merged, pri, n)
	}
	kept := disk.trim(merged, SCAN_NODES_MAX, pri)
	defer delete(kept)
	meta.errors = kept[0].st[.Tot_Errors]
	meta.links_over += sync.atomic_load(&s.links_over)
	next: Disk_Cache
	cache_set(&next, meta, kept)

	// Saved: this tree when the count shown was complete; else (a cancelled root count)
	// the saved tree with the same folder replaced, when it has that folder.
	if !partial {
		cache_write(&app.cache, meta, kept)
	} else if app.cache.loaded && !root_replaced(app, Disk_Src{tree = &app.cache}) {
		cn := tree_nodes(app.cache.nodes, len(app.cache.nodes))
		defer delete(cn)
		if k := disk.resolve(cn, app.sub_names[:]); k > 0 {
			m2 := disk.merge(cn, k, sub, now, s.links_out)
			defer delete(m2)
			cm := app.cache.meta
			cm.errors = m2[0].st[.Tot_Errors]
			cm.links_over += sync.atomic_load(&s.links_over)
			cache_write(&app.cache, cm, m2)
		}
	}
	// base, merged, and kept borrow names from the old tree: not used past here.
	cache_free(&app.merged)
	app.merged = next
	app.scan_shown = false

	// The same folders and selections in the new tree; a level that is gone ends the path.
	nsrc := disk_src(app)
	for k := 0; k < len(app.disk_levels); k += 1 {
		lv := &app.disk_levels[k]
		node := find_path(nsrc, lv_names[k])
		if node < 0 {
			if app.disk_levels[len(app.disk_levels) - 1].files {
				files_drop(&app.files)
			}
			resize(&app.disk_levels, max(k, 1))
			break
		}
		lv.node = node
		if sel_names[k] != "" {
			lv.sel = find_child(nsrc, node, sel_names[k])
		}
	}
	app.disk_gen = nsrc.id
}
