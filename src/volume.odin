package zmon

import "core:c"
import "core:strings"
import "core:sys/posix"

import "../disk"
import "../inspect"

// The volume that holds the scan root: free space and size from one statfs call, and
// this volume's own use from getattrlist (no scan). Read at start, every VOLUME_EVERY samples, and when the
// Disk view opens. statfs runs on the UI thread: on a local volume it returns at once;
// a hung network mount would stall it (see "Disk limits" in docs/design.md).
VOLUME_EVERY :: 5

MFSTYPENAMELEN :: 16
MAXPATHLEN :: 1024

// struct statfs (64-bit inodes; <sys/mount.h>).
Statfs :: struct {
	f_bsize:       u32,
	f_iosize:      i32,
	f_blocks:      u64,
	f_bfree:       u64,
	f_bavail:      u64,
	f_files:       u64,
	f_ffree:       u64,
	f_fsid:        [2]i32,
	f_owner:       u32,
	f_type:        u32,
	f_flags:       u32,
	f_fssubtype:   u32,
	f_fstypename:  [MFSTYPENAMELEN]u8,
	f_mntonname:   [MAXPATHLEN]u8,
	f_mntfromname: [MAXPATHLEN]u8,
	f_flags_ext:   u32,
	f_reserved:    [7]u32,
}

Attrlist :: struct {
	bitmapcount: u16,
	reserved:    u16,
	commonattr:  u32,
	volattr:     u32,
	dirattr:     u32,
	fileattr:    u32,
	forkattr:    u32,
}

ATTR_BIT_MAP_COUNT :: 5
ATTR_VOL_INFO :: 0x80000000
ATTR_VOL_NAME :: 0x00002000
ATTR_VOL_SPACEUSED :: 0x00800000
FSOPT_NOFOLLOW :: 0x1
MNT_LOCAL :: 0x00001000

foreign import libsystem_volume "system:System"

@(default_calling_convention = "c")
foreign libsystem_volume {
	@(link_name = "statfs$INODE64" when ODIN_ARCH == .amd64 else "statfs")
	statfs :: proc(path: cstring, buf: ^Statfs) -> c.int ---
	getattrlist :: proc(path: cstring, attrs: ^Attrlist, buf: rawptr, size: c.size_t, options: c.uint) -> c.int ---
}

Volume :: struct {
	ok:      bool, // n holds a checked reading
	n:       disk.Numbers,
	used:    u64, // this volume's own use (df's Used)
	used_ok: bool,
	err:     string, // why not ok (static text)
	name:    string, // owned; "" when getattrlist gave none
	mount:   string, // owned
	from:    string, // owned
	fstype:  string, // owned
	local:   bool,
	count:   int, // samples since the last read
}

@(private = "file")
c_text :: proc(b: []u8) -> string {
	n := 0
	for n < len(b) && b[n] != 0 {
		n += 1
	}
	return string(b[:n])
}

// Replaces dst with v, cleaned for the terminal.
@(private = "file")
set_text :: proc(dst: ^string, v: string) {
	buf := make([dynamic]u8, context.temp_allocator)
	inspect.clean(&buf, v, MAXPATHLEN)
	if dst^ == string(buf[:]) {
		return
	}
	delete(dst^)
	dst^ = strings.clone(string(buf[:]))
}

volume_read :: proc(v: ^Volume, root: string) {
	v.count = 0
	st: Statfs
	if statfs(strings.clone_to_cstring(root, context.temp_allocator), &st) != 0 {
		v.ok, v.err = false, posix.errno() == .EACCES ? "permission denied" : "could not be read"
		return
	}
	n, ok := disk.numbers(st.f_bsize, st.f_blocks, st.f_bfree, st.f_bavail)
	if !ok {
		v.ok, v.err = false, "statfs gave numbers that do not add up"
		return
	}
	v.ok, v.n, v.err = true, n, ""
	v.local = st.f_flags & MNT_LOCAL != 0
	mount := c_text(st.f_mntonname[:])
	cmount := strings.clone_to_cstring(mount, context.temp_allocator)
	ua := Attrlist {
		bitmapcount = ATTR_BIT_MAP_COUNT,
		volattr     = ATTR_VOL_INFO | ATTR_VOL_SPACEUSED,
	}
	ubuf: [16]u8
	v.used_ok = false
	if getattrlist(cmount, &ua, &ubuf[0], len(ubuf), FSOPT_NOFOLLOW) == 0 {
		v.used, v.used_ok = disk.space_used(ubuf[:], n.total)
	}
	if mount != v.mount || v.name == "" {
		set_text(&v.mount, mount)
		set_text(&v.from, c_text(st.f_mntfromname[:]))
		set_text(&v.fstype, c_text(st.f_fstypename[:]))
		al := Attrlist {
			bitmapcount = ATTR_BIT_MAP_COUNT,
			volattr     = ATTR_VOL_INFO | ATTR_VOL_NAME,
		}
		buf: [512]u8
		name := ""
		if getattrlist(cmount, &al, &buf[0], len(buf), FSOPT_NOFOLLOW) == 0 {
			name, _ = disk.vol_name(buf[:])
		}
		set_text(&v.name, name)
	}
}

// Once per sample: read again every VOLUME_EVERY samples.
volume_tick :: proc(app: ^App) {
	app.vol.count += 1
	if app.vol.count >= VOLUME_EVERY {
		volume_read(&app.vol, app.scan.root)
	}
}

volume_destroy :: proc(v: ^Volume) {
	delete(v.name)
	delete(v.mount)
	delete(v.from)
	delete(v.fstype)
	v^ = {}
}
