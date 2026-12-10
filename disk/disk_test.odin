package disk

import "core:testing"

@(test)
test_numbers :: proc(tt: ^testing.T) {
	n, ok := numbers(4096, 1000, 400, 300)
	testing.expect(tt, ok)
	testing.expect_value(tt, n, Numbers{300 * 4096, 1000 * 4096})
	testing.expect_value(tt, not_free(n), 0.7)
	_, ok = numbers(0, 1000, 400, 300) // no block size
	testing.expect(tt, !ok)
	_, ok = numbers(4096, 0, 0, 0) // no blocks
	testing.expect(tt, !ok)
	_, ok = numbers(4096, 1000, 1001, 300) // more free than total
	testing.expect(tt, !ok)
	_, ok = numbers(4096, 1000, 400, 1001)
	testing.expect(tt, !ok)
	_, ok = numbers(1 << 20, max(u64) / 1000, 0, 0) // overflows
	testing.expect(tt, !ok)
}

@(test)
test_space_used :: proc(tt: ^testing.T) {
	buf: [16]u8
	(^u32)(&buf[0])^ = 12
	(^i64)(&buf[4])^ = 600 * 4096
	used, ok := space_used(buf[:], 1000 * 4096)
	testing.expect(tt, ok && used == 600 * 4096)
	_, ok = space_used(buf[:], 500 * 4096) // more than the volume's size
	testing.expect(tt, !ok)
	(^i64)(&buf[4])^ = -1
	_, ok = space_used(buf[:], 1000 * 4096)
	testing.expect(tt, !ok)
	_, ok = space_used(buf[:8], 1000 * 4096)
	testing.expect(tt, !ok)
}

@(test)
test_formats :: proc(tt: ^testing.T) {
	testing.expect_value(tt, fmt_short(283 * GIB + GIB / 4), "283G")
	testing.expect_value(tt, fmt_short(9 * GIB + GIB / 2), "9.5G")
	testing.expect_value(tt, fmt_short(512 * MIB), "512M")
	testing.expect_value(tt, fmt_short(1229 * GIB), "1.2T")
	testing.expect_value(tt, fmt_short(0), "0M")
	testing.expect_value(tt, fmt_size(512), "512 B")
	testing.expect_value(tt, fmt_size(3 * KIB), "3.0K")
	testing.expect_value(tt, fmt_size(74 * MIB), "74.0M")
	testing.expect_value(tt, fmt_size(926 * GIB + 2 * GIB / 5), "926.4G")
	testing.expect_value(tt, fmt_size(TIB + TIB / 5), "1.2T")
	testing.expect_value(tt, device("/dev/disk3s1"), "disk3s1")
	testing.expect_value(tt, device("map auto_home"), "map auto_home")
}

@(test)
test_free_level :: proc(tt: ^testing.T) {
	big :: 926 * GIB
	testing.expect_value(tt, free_level({146 * GIB, big}), Free_Level.Ok) // 15.8%
	testing.expect_value(tt, free_level({93 * GIB, big}), Free_Level.Ok) // 10.04%
	testing.expect_value(tt, free_level({92 * GIB, big}), Free_Level.Low) // 9.9%
	testing.expect_value(tt, free_level({47 * GIB, big}), Free_Level.Low) // 5.08%
	testing.expect_value(tt, free_level({46 * GIB, big}), Free_Level.Critical) // 4.97%
	small :: 228 * GIB
	testing.expect_value(tt, free_level({35 * GIB, small}), Free_Level.Ok) // 15.4%
	testing.expect_value(tt, free_level({34 * GIB, small}), Free_Level.Low) // the 35G floor
	testing.expect_value(tt, free_level({15 * GIB, small}), Free_Level.Low)
	testing.expect_value(tt, free_level({15 * GIB - 1, small}), Free_Level.Critical) // the 15G floor
	testing.expect_value(tt, free_level({0, 0}), Free_Level.Critical)
}

@(test)
test_vol_name :: proc(tt: ^testing.T) {
	name := "Example Volume"
	buf: [64]u8
	(^u32)(&buf[0])^ = u32(12 + len(name) + 1)
	(^i32)(&buf[4])^ = 8 // from the reference at offset 4 to offset 12
	(^u32)(&buf[8])^ = u32(len(name) + 1)
	copy(buf[12:], name)
	got, ok := vol_name(buf[:])
	testing.expect(tt, ok)
	testing.expect_value(tt, got, name)
	(^i32)(&buf[4])^ = 60 // past the end
	_, ok = vol_name(buf[:])
	testing.expect(tt, !ok)
	_, ok = vol_name(buf[:8])
	testing.expect(tt, !ok)
}

@(test)
test_sort_children :: proc(tt: ^testing.T) {
	c := [?]Child {
		{name = "zqx-b", alloc = 10, bytes = 999, node = 4}, // ranked by alloc, not bytes
		{name = "", alloc = 30, kind = .Files, node = -1},
		{name = "zqx-a", alloc = 30, node = 2},
		{name = "zqx-c", alloc = 50, node = 7},
		{name = "", alloc = 10, bytes = 5, kind = .Past_Limit, node = -1},
	}
	sort_children(c[:])
	order := [5]string{}
	for x, i in c {
		order[i] = x.kind == .Folder ? x.name : (x.kind == .Files ? "<files>" : "<past>")
	}
	testing.expect_value(tt, order, [5]string{"zqx-c", "zqx-a", "<files>", "zqx-b", "<past>"})
	// Keys follow a row through a new order; a gone key falls back to the first row.
	testing.expect_value(tt, index_of(c[:], 2), 1)
	testing.expect_value(tt, index_of(c[:], FILES_KEY), 2)
	testing.expect_value(tt, index_of(c[:], PAST_LIMIT_KEY), 4)
	testing.expect_value(tt, index_of(c[:], 99), 0)
	testing.expect_value(tt, key_of(c[0]), 7)
}

@(test)
test_keep_nodes :: proc(tt: ^testing.T) {
	// 0 root(100) > 1 a(60) > 3 a/x(50); 2 b(30) > 4 b/y(30, a tie with its parent); 5 c(1)
	parent := []int{-1, 0, 0, 1, 2, 0}
	alloc := []i64{100, 60, 30, 50, 30, 1}
	keep := keep_nodes(parent, alloc, 4, context.temp_allocator)
	testing.expect_value(tt, len(keep), 4)
	testing.expect(tt, keep[0] == 0 && keep[1] == 1 && keep[2] == 2 && keep[3] == 3) // b before b/y on the tie
	all := keep_nodes(parent, alloc, 100, context.temp_allocator)
	testing.expect_value(tt, len(all), 6)
	one := keep_nodes(parent, alloc, 1, context.temp_allocator)
	testing.expect(tt, len(one) == 1 && one[0] == 0)
}

@(test)
test_cache_round_trip :: proc(tt: ^testing.T) {
	nodes := []Cache_Node {
		{name = "", parent = -1, dev = 1, ino = 2, counted = 1_700_000_000, mixed = true, links_out = 2},
		{name = "zqx-a", parent = 0, dev = 1, ino = 3, counted = 1_700_000_500},
		{name = "zqx-a2", parent = 1, dev = 1, ino = 4, counted = 1_700_000_500},
	}
	nodes[0].st[.Tot_Alloc], nodes[1].st[.Tot_Alloc], nodes[2].st[.Own_Bytes] = 4096, 2048, 64 << 20
	c := Cache{"/tmp/zqx-root", 1, 2, 1_700_000_000, 1234, 3, 0, nodes}
	b := encode(&c, context.temp_allocator)
	got, err := decode(b, context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.None)
	testing.expect_value(tt, got.root, "/tmp/zqx-root")
	testing.expect(tt, got.root_dev == 1 && got.root_ino == 2 && got.finished_unix == 1_700_000_000 && got.elapsed_ms == 1234 && got.errors == 3)
	testing.expect_value(tt, len(got.nodes), 3)
	testing.expect(tt, got.nodes[2].name == "zqx-a2" && got.nodes[2].parent == 1 && got.nodes[2].st[.Own_Bytes] == 64 << 20 && got.nodes[2].dev == 1 && got.nodes[2].ino == 4)
	testing.expect_value(tt, got.nodes[0].st[.Tot_Alloc], 4096)
	testing.expect(tt, got.nodes[0].mixed && got.nodes[0].links_out == 2 && got.nodes[0].counted == 1_700_000_000 && !got.nodes[1].mixed && got.nodes[1].counted == 1_700_000_500)
	// Cut short, a wrong magic, trailing bytes, other semantics, a bad parent, a negative.
	_, err = decode(b[:len(b) - 3], context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Not_A_Cache)
	bad := make([]u8, len(b) + 1, context.temp_allocator)
	copy(bad, b)
	_, err = decode(bad, context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Not_A_Cache)
	copy(bad, b)
	bad[0] = 'X'
	_, err = decode(bad[:len(b)], context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Not_A_Cache)
	copy(bad, b)
	bad[len(CACHE_MAGIC) + 4 + 4] ~= 0x20 // a letter of the semantics
	_, err = decode(bad[:len(b)], context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Other_Version)
	nodes[2].parent = 5
	_, err = decode(encode(&c, context.temp_allocator), context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Not_A_Cache)
	nodes[2].parent = 1
	nodes[1].st[.Own_Files] = -1
	_, err = decode(encode(&c, context.temp_allocator), context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Not_A_Cache)
	nodes[1].st[.Own_Files] = 0
	for bad_name in ([]string{"zqx/a", "..", ".", ""}) { // not one path part
		nodes[1].name = bad_name
		_, err = decode(encode(&c, context.temp_allocator), context.temp_allocator)
		testing.expect_value(tt, err, Decode_Error.Not_A_Cache)
	}
	testing.expect(tt, cache_name("/tmp/a") != cache_name("/tmp/b") && len(cache_name("/x")) == len("zmon-") + 16 + len(".zsc"))
}

@(test)
test_cache_v2 :: proc(tt: ^testing.T) {
	// A version 2 file (no dates per folder) is still read: every folder gets the file's date.
	b := make([dynamic]u8, context.temp_allocator)
	u32_ :: proc(b: ^[dynamic]u8, v: u32) {x := transmute([4]u8)u32le(v); append(b, ..x[:])}
	i64_ :: proc(b: ^[dynamic]u8, v: i64) {x := transmute([8]u8)i64le(v); append(b, ..x[:])}
	str_ :: proc(b: ^[dynamic]u8, s: string) {u32_(b, u32(len(s))); append(b, s)}
	append(&b, CACHE_MAGIC)
	u32_(&b, 2)
	str_(&b, SEMANTICS)
	str_(&b, "/tmp/zqx-root")
	for v in ([]i64{1, 2, 1_600_000_000, 10, 0, 0}) {
		i64_(&b, v)
	}
	u32_(&b, 2)
	for k in 0 ..< 2 {
		str_(&b, k == 0 ? "" : "zqx-a")
		for v in ([]i64{i64(k) - 1, 1, 2 + i64(k)}) {
			i64_(&b, v)
		}
		for _ in Stat {
			i64_(&b, 7)
		}
	}
	got, err := decode(b[:], context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.None)
	testing.expect(tt, len(got.nodes) == 2 && got.nodes[1].name == "zqx-a" && got.nodes[1].st[.Tot_Alloc] == 7)
	testing.expect(tt, got.nodes[0].counted == 1_600_000_000_000 && got.nodes[1].counted == 1_600_000_000_000 && !got.nodes[1].mixed)
	b[len(CACHE_MAGIC)] = 1 // version 1: not read
	_, err = decode(b[:], context.temp_allocator)
	testing.expect_value(tt, err, Decode_Error.Other_Version)
}

// root(0) > a(1) > a/x(2) > a/x/deep(3); root > b(4). Totals: alloc and files.
@(private = "file")
tree :: proc() -> []Cache_Node {
	n := make([]Cache_Node, 5, context.temp_allocator)
	set :: proc(n: ^Cache_Node, name: string, parent: int, alloc, files: i64) {
		n.name, n.parent, n.counted = name, parent, 100
		n.st[.Tot_Alloc], n.st[.Tot_Files], n.st[.Tot_Errors] = alloc, files, 1
	}
	set(&n[0], "", -1, 1000, 10)
	set(&n[1], "zqx-a", 0, 600, 6)
	set(&n[2], "zqx-x", 1, 300, 3)
	set(&n[3], "zqx-deep", 2, 100, 1)
	set(&n[4], "zqx-b", 0, 400, 4)
	n[1].links_out = 1 // from an earlier count of a folder under zqx-a
	n[0].links_out = 1
	return n
}

@(test)
test_merge :: proc(tt: ^testing.T) {
	base := tree()
	// zqx-a counted again on its own: 450 allocated in 5 files, one new folder zqx-y.
	sub := make([]Cache_Node, 2, context.temp_allocator)
	sub[0] = {name = "", parent = -1, dev = 9, ino = 90}
	sub[0].st[.Tot_Alloc], sub[0].st[.Tot_Files] = 450, 5
	sub[1] = {name = "zqx-y", parent = 0}
	sub[1].st[.Tot_Alloc], sub[1].st[.Tot_Files] = 50, 1
	m := merge(base, 1, sub, 200, 2, context.temp_allocator)
	testing.expect_value(tt, len(m), 4) // root, zqx-a, zqx-b, zqx-y (zqx-x and below gone)
	testing.expect(tt, m[1].name == "zqx-a" && m[1].parent == 0 && m[1].st[.Tot_Alloc] == 450 && m[1].ino == 90 && m[1].counted == 200 && !m[1].mixed && m[1].links_out == 0)
	testing.expect(tt, m[2].name == "zqx-b" && m[2].parent == 0 && m[2].st[.Tot_Alloc] == 400 && m[2].counted == 100 && !m[2].mixed)
	testing.expect(tt, m[3].name == "zqx-y" && m[3].parent == 1 && m[3].counted == 200)
	// The root: 1000 - 600 + 450, files 10 - 6 + 5, errors 1 - 1 + 0; its own date kept, mixed.
	testing.expect(tt, m[0].st[.Tot_Alloc] == 850 && m[0].st[.Tot_Files] == 9 && m[0].st[.Tot_Errors] == 0 && m[0].counted == 100 && m[0].mixed)
	testing.expect_value(tt, m[0].links_out, 2) // 1 - zqx-a's 1 + the new 2
	testing.expect_value(tt, resolve(m, {"zqx-a", "zqx-y"}), 3)
	testing.expect_value(tt, resolve(m, {"zqx-a", "zqx-x"}), -1)
	testing.expect_value(tt, resolve(m, {}), 0)

	// A deeper folder: every ancestor gets the difference.
	sub2 := make([]Cache_Node, 1, context.temp_allocator)
	sub2[0].st[.Tot_Alloc] = 40
	m2 := merge(base, 3, sub2, 300, 0, context.temp_allocator)
	testing.expect_value(tt, len(m2), 5)
	testing.expect(tt, m2[2].st[.Tot_Alloc] == 240 && m2[1].st[.Tot_Alloc] == 540 && m2[0].st[.Tot_Alloc] == 940 && m2[2].mixed && m2[1].mixed && m2[0].mixed && !m2[4].mixed)
}

@(test)
test_trim :: proc(tt: ^testing.T) {
	base := tree()
	// Two folders: the root and the largest, zqx-a; zqx-a counts its dropped zqx-x, the
	// root its dropped zqx-b.
	t := trim(base, 2, nil, context.temp_allocator)
	testing.expect(tt, len(t) == 2 && t[1].name == "zqx-a" && t[1].parent == 0 && t[1].st[.Dropped] == 1 && t[0].st[.Dropped] == 1)
	// With zqx-a/zqx-x/zqx-deep marked (the path shown), it is kept before zqx-b.
	pri := make([]bool, len(base), context.temp_allocator)
	pri[1], pri[2], pri[3] = true, true, true
	p := trim(base, 4, pri, context.temp_allocator)
	testing.expect(tt, len(p) == 4 && p[3].name == "zqx-deep" && p[3].parent == 2 && p[0].st[.Dropped] == 1)
}
