package zmon

import "core:c"

// The E-core and P-core split of the CPU (per logical CPU ticks from Mach, grouped by the
// cluster type in the IODeviceTree) and the internal disk's activity (the IOKit
// statistics of disk0's IOBlockStorageDriver). Read-only, no privileges.
foreign import iokit "system:IOKit.framework"
foreign import cf "system:CoreFoundation.framework"
foreign import machk "system:System"

PROCESSOR_CPU_LOAD_INFO :: 2
CF_UTF8 :: 0x08000100
CF_SINT64 :: 4 // kCFNumberSInt64Type

@(default_calling_convention = "c")
foreign machk {
	host_processor_info :: proc(host: u32, flavor: c.int, count: ^u32, info: ^rawptr, info_count: ^u32) -> c.int ---
	@(link_name = "mach_task_self")
	task_self :: proc() -> u32 ---
	vm_deallocate :: proc(task: u32, addr: uintptr, size: uintptr) -> c.int ---
}

@(default_calling_convention = "c")
foreign cf {
	CFStringCreateWithCString :: proc(alloc: rawptr, s: cstring, enc: u32) -> rawptr ---
	CFDictionaryGetValue :: proc(d, key: rawptr) -> rawptr ---
	CFNumberGetValue :: proc(n: rawptr, type: c.long, out: rawptr) -> u8 ---
	CFGetTypeID :: proc(v: rawptr) -> c.ulong ---
	CFNumberGetTypeID :: proc() -> c.ulong ---
	CFDataGetTypeID :: proc() -> c.ulong ---
	CFDictionaryGetTypeID :: proc() -> c.ulong ---
	CFDataGetLength :: proc(d: rawptr) -> c.long ---
	CFDataGetBytePtr :: proc(d: rawptr) -> [^]u8 ---
	CFRelease :: proc(v: rawptr) ---
}

@(default_calling_convention = "c")
foreign iokit {
	IOServiceGetMatchingService :: proc(port: u32, matching: rawptr) -> u32 ---
	IOBSDNameMatching :: proc(port: u32, options: u32, name: cstring) -> rawptr ---
	IORegistryEntryGetParentEntry :: proc(entry: u32, plane: cstring, parent: ^u32) -> c.int ---
	IOObjectConformsTo :: proc(obj: u32, class: cstring) -> b32 ---
	IORegistryEntryCreateCFProperty :: proc(entry: u32, key: rawptr, alloc: rawptr, options: u32) -> rawptr ---
	IORegistryEntryFromPath :: proc(port: u32, path: cstring) -> u32 ---
	IORegistryEntryGetChildIterator :: proc(entry: u32, plane: cstring, it: ^u32) -> c.int ---
	IOIteratorNext :: proc(it: u32) -> u32 ---
	IOObjectRelease :: proc(obj: u32) -> c.int ---
}

// A CFString key, made once and kept for the run.
@(private = "file")
cf_key :: proc(s: cstring) -> rawptr {
	return CFStringCreateWithCString(nil, s, CF_UTF8)
}

@(private = "file")
cf_i64 :: proc(dict, key: rawptr) -> (v: i64, ok: bool) {
	n := CFDictionaryGetValue(dict, key)
	if n == nil || CFGetTypeID(n) != CFNumberGetTypeID() {
		return 0, false
	}
	ok = CFNumberGetValue(n, CF_SINT64, &v) != 0 // before v is returned: it fills v
	return
}

@(private = "file")
entry_i64 :: proc(entry: u32, key: rawptr) -> (v: i64, ok: bool) {
	n := IORegistryEntryCreateCFProperty(entry, key, nil, 0)
	if n == nil {
		return 0, false
	}
	defer CFRelease(n)
	if CFGetTypeID(n) != CFNumberGetTypeID() {
		return 0, false
	}
	ok = CFNumberGetValue(n, CF_SINT64, &v) != 0 // before v is returned: it fills v
	return
}

// --- E-core and P-core split ---

MAX_CPUS :: 256

Cpu_Split :: struct {
	ok:        bool, // the cluster map was read and matches the CPU count
	ncpu:      int,
	is_e:      [MAX_CPUS]bool,
	ne, np:    int,
	prev:      [MAX_CPUS][4]u32, // user, system, idle, nice; cumulative
	have_prev: bool,
	e, p:      f64, // busy % of each cluster over the last interval; < 0 = unknown
	core:      [MAX_CPUS]f64, // busy % per logical CPU; < 0 = unknown
}

// The logical CPU ids of the E cores, from IODeviceTree:/cpus/cpuN ("logical-cpu-id",
// "cluster-type" = "E" or "P"). The sysctls hw.perflevelN give the counts only, not
// which logical CPU is which.
@(private = "file")
read_cluster_map :: proc(s: ^Cpu_Split, ncpu: int) -> bool {
	cpus := IORegistryEntryFromPath(0, "IODeviceTree:/cpus")
	if cpus == 0 {
		return false
	}
	defer IOObjectRelease(cpus)
	it: u32
	if IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &it) != 0 {
		return false
	}
	defer IOObjectRelease(it)
	id_key, type_key := cf_key("logical-cpu-id"), cf_key("cluster-type")
	defer CFRelease(id_key)
	defer CFRelease(type_key)
	seen: [MAX_CPUS]bool
	n := 0
	for child := IOIteratorNext(it); child != 0; child = IOIteratorNext(it) {
		defer IOObjectRelease(child)
		id, id_ok := entry_i64(child, id_key)
		if !id_ok || id < 0 || id >= i64(ncpu) || seen[id] {
			return false
		}
		t := IORegistryEntryCreateCFProperty(child, type_key, nil, 0)
		if t == nil {
			return false
		}
		kind: u8
		if CFGetTypeID(t) == CFDataGetTypeID() && CFDataGetLength(t) >= 1 {
			kind = CFDataGetBytePtr(t)[0]
		}
		CFRelease(t)
		if kind != 'E' && kind != 'P' {
			return false
		}
		seen[id] = true
		s.is_e[id] = kind == 'E'
		n += 1
	}
	return n == ncpu
}

@(private = "file")
read_core_ticks :: proc(host: u32, out: ^[MAX_CPUS][4]u32) -> (n: int, ok: bool) {
	count, info_count: u32
	info: rawptr
	if host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &info_count) != KERN_SUCCESS {
		return 0, false
	}
	defer vm_deallocate(task_self(), uintptr(info), uintptr(info_count) * size_of(c.int))
	if int(count) > MAX_CPUS || int(info_count) < int(count) * 4 {
		return 0, false
	}
	ticks := ([^][4]u32)(info)
	for i in 0 ..< int(count) {
		out[i] = ticks[i]
	}
	return int(count), true
}

cpu_split_init :: proc(s: ^Cpu_Split, host: u32) {
	s.e, s.p = -1, -1
	n, ok := read_core_ticks(host, &s.prev)
	if !ok || !read_cluster_map(s, n) {
		return
	}
	s.ncpu = n
	for i in 0 ..< n {
		if s.is_e[i] {
			s.ne += 1
		} else {
			s.np += 1
		}
	}
	s.ok = s.ne > 0 && s.np > 0
	s.have_prev = s.ok
}

// Busy share of each cluster since the last call. u32 subtraction handles wraparound.
cpu_split_sample :: proc(s: ^Cpu_Split, host: u32) {
	if !s.ok {
		return
	}
	cur: [MAX_CPUS][4]u32
	n, ok := read_core_ticks(host, &cur)
	if !ok || n != s.ncpu {
		s.e, s.p = -1, -1
		return
	}
	busy, total: [2]u64 // [0] E, [1] P
	for i in 0 ..< n {
		b, t: u32
		for k in 0 ..< 4 {
			d := cur[i][k] - s.prev[i][k]
			t += d
			if k != 2 {
				b += d
			}
		}
		s.core[i] = t > 0 ? 100 * f64(b) / f64(t) : 0
		cl := s.is_e[i] ? 0 : 1
		busy[cl] += u64(b)
		total[cl] += u64(t)
	}
	s.prev = cur
	s.e = total[0] > 0 ? 100 * f64(busy[0]) / f64(total[0]) : 0
	s.p = total[1] > 0 ? 100 * f64(busy[1]) / f64(total[1]) : 0
}

// --- internal disk activity ---

DISK_IO_BSD :: "disk0" // the internal SSD on Apple silicon Macs

Disk_Stats :: struct {
	rd_bytes, wr_bytes, rd_ops, wr_ops, rd_ns, wr_ns: i64,
}

Disk_Io :: struct {
	entry:      u32, // disk0's IOBlockStorageDriver, kept for the run; 0 = not found
	retry_ns:   i64, // when to look it up again
	keys:       [7]rawptr, // Statistics, then the six counters, as CFStrings
	prev:       Disk_Stats,
	prev_ns:    i64, // 0 = no previous reading
	busy:       History, // % of the interval with an operation running, summed (can pass 100)
	rd_mbs:     f64, // MB/s (10^6 bytes); < 0 = unknown
	wr_mbs:     f64,
	rd_ms:      f64, // average time per read in the last interval; < 0 = no reads or unknown
}

disk_io_init :: proc(d: ^Disk_Io) {
	d.rd_mbs, d.wr_mbs, d.rd_ms = -1, -1, -1
	names := [7]cstring{"Statistics", "Bytes (Read)", "Bytes (Write)", "Operations (Read)", "Operations (Write)", "Total Time (Read)", "Total Time (Write)"}
	for n, i in names {
		d.keys[i] = cf_key(n)
	}
}

disk_io_destroy :: proc(d: ^Disk_Io) {
	if d.entry != 0 {
		IOObjectRelease(d.entry)
		d.entry = 0
	}
	for k in d.keys {
		if k != nil {
			CFRelease(k)
		}
	}
	d.keys = {}
}

@(private = "file")
disk_io_lookup :: proc(d: ^Disk_Io) -> bool {
	media := IOServiceGetMatchingService(0, IOBSDNameMatching(0, 0, DISK_IO_BSD))
	if media == 0 {
		return false
	}
	defer IOObjectRelease(media)
	parent: u32
	if IORegistryEntryGetParentEntry(media, "IOService", &parent) != 0 {
		return false
	}
	if !IOObjectConformsTo(parent, "IOBlockStorageDriver") {
		IOObjectRelease(parent)
		return false
	}
	d.entry = parent
	return true
}

@(private = "file")
disk_io_read :: proc(d: ^Disk_Io) -> (st: Disk_Stats, ok: bool) {
	dict := IORegistryEntryCreateCFProperty(d.entry, d.keys[0], nil, 0)
	if dict == nil {
		return {}, false
	}
	defer CFRelease(dict)
	if CFGetTypeID(dict) != CFDictionaryGetTypeID() {
		return {}, false
	}
	v: [6]i64
	for i in 0 ..< 6 {
		v[i] = cf_i64(dict, d.keys[i + 1]) or_return
	}
	return {v[0], v[1], v[2], v[3], v[4], v[5]}, true
}

// One reading per sample. A failed lookup is tried again every 30 s; a sample that could
// not be read pushes -1 (shown as "?").
disk_io_sample :: proc(d: ^Disk_Io, now_ns: i64) {
	d.rd_mbs, d.wr_mbs, d.rd_ms = -1, -1, -1
	if d.entry == 0 {
		if now_ns < d.retry_ns || !disk_io_lookup(d) {
			d.retry_ns = now_ns + 30_000_000_000
			push(&d.busy, -1)
			d.prev_ns = 0
			return
		}
	}
	st, ok := disk_io_read(d)
	if !ok {
		IOObjectRelease(d.entry)
		d.entry = 0
		push(&d.busy, -1)
		d.prev_ns = 0
		return
	}
	defer {
		d.prev, d.prev_ns = st, now_ns
	}
	dt := now_ns - d.prev_ns
	if d.prev_ns == 0 || dt <= 0 || st.rd_bytes < d.prev.rd_bytes || st.wr_bytes < d.prev.wr_bytes || st.rd_ns < d.prev.rd_ns || st.wr_ns < d.prev.wr_ns || st.rd_ops < d.prev.rd_ops {
		return // first reading, or the counters were reset
	}
	secs := f64(dt) / 1e9
	d.rd_mbs = f64(st.rd_bytes - d.prev.rd_bytes) / 1e6 / secs
	d.wr_mbs = f64(st.wr_bytes - d.prev.wr_bytes) / 1e6 / secs
	if ops := st.rd_ops - d.prev.rd_ops; ops > 0 {
		d.rd_ms = f64(st.rd_ns - d.prev.rd_ns) / f64(ops) / 1e6
	}
	push(&d.busy, 100 * f64((st.rd_ns - d.prev.rd_ns) + (st.wr_ns - d.prev.wr_ns)) / f64(dt))
}
