package zmon

import "core:c"
import "core:sys/unix"

// Live macOS system CPU and memory from the Mach host statistics. Read-only.
foreign import mach "system:System"

HOST_CPU_LOAD_INFO :: 3
HOST_VM_INFO64 :: 4
KERN_SUCCESS :: 0

Cpu_Ticks :: [4]u32 // user, system, idle, nice; cumulative since boot

// vm_statistics64 up to rev1 (<mach/vm_statistics.h>). The kernel fills only the first
// `count` integers, so this prefix is enough for HOST_VM_INFO64_REV1_COUNT.
Vm_Stats64 :: struct #align (8) {
	free_count:                             u32,
	active_count:                           u32,
	inactive_count:                         u32,
	wire_count:                             u32,
	zero_fill_count:                        u64,
	reactivations:                          u64,
	pageins:                                u64,
	pageouts:                               u64,
	faults:                                 u64,
	cow_faults:                             u64,
	lookups:                                u64,
	hits:                                   u64,
	purges:                                 u64,
	purgeable_count:                        u32,
	speculative_count:                      u32,
	decompressions:                         u64,
	compressions:                           u64,
	swapins:                                u64,
	swapouts:                               u64,
	compressor_page_count:                  u32,
	throttled_count:                        u32,
	external_page_count:                    u32,
	internal_page_count:                    u32,
	total_uncompressed_pages_in_compressor: u64,
}
#assert(size_of(Vm_Stats64) == 152)

@(default_calling_convention = "c")
foreign mach {
	mach_host_self :: proc() -> u32 ---
	host_statistics :: proc(host: u32, flavor: c.int, info: rawptr, count: ^u32) -> c.int ---
	host_statistics64 :: proc(host: u32, flavor: c.int, info: rawptr, count: ^u32) -> c.int ---
}

Sampler :: struct {
	host:       u32,
	page_size:  u64,
	mem_total:  u64, // bytes
	prev_ticks: Cpu_Ticks,
}

read_ticks :: proc(s: ^Sampler) -> (t: Cpu_Ticks, ok: bool) {
	count := u32(size_of(Cpu_Ticks) / size_of(i32))
	ok = host_statistics(s.host, HOST_CPU_LOAD_INFO, &t, &count) == KERN_SUCCESS
	return
}

sampler_init :: proc(s: ^Sampler) -> bool {
	s.host = mach_host_self() // one send right, kept for the process lifetime
	if !unix.sysctlbyname("hw.memsize", &s.mem_total) || s.mem_total == 0 {
		return false
	}
	page: i64
	if !unix.sysctlbyname("hw.pagesize", &page) || page <= 0 {
		return false
	}
	s.page_size = u64(page)
	t, ok := read_ticks(s)
	s.prev_ticks = t
	return ok
}

// Share of non-idle ticks since the previous call. u32 subtraction handles wraparound.
sample_cpu :: proc(s: ^Sampler) -> (pct: f64, ok: bool) {
	t := read_ticks(s) or_return
	busy, total: u32
	for i in 0 ..< 4 {
		d := t[i] - s.prev_ticks[i]
		total += d
		if i != 2 {
			busy += d
		}
	}
	s.prev_ticks = t
	if total == 0 {
		return 0, true
	}
	return 100 * f64(busy) / f64(total), true
}

// "Memory Used" as Activity Monitor counts it: app memory (anonymous minus purgeable)
// plus wired plus compressed. File cache does not count.
sample_mem_used :: proc(s: ^Sampler) -> (bytes: u64, ok: bool) {
	vm: Vm_Stats64
	count := u32(size_of(Vm_Stats64) / size_of(i32))
	if host_statistics64(s.host, HOST_VM_INFO64, &vm, &count) != KERN_SUCCESS {
		return 0, false
	}
	app := u64(vm.internal_page_count) - min(u64(vm.purgeable_count), u64(vm.internal_page_count))
	pages := app + u64(vm.wire_count) + u64(vm.compressor_page_count)
	return min(pages * s.page_size, s.mem_total), true
}

// The kernel's memory pressure level as apps get it: 1 normal, 2 warn, 4 critical (the
// DISPATCH_MEMORYPRESSURE_* values); 0 when it cannot be read. One sysctl, about 1 µs.
sample_pressure :: proc() -> int {
	v: i32
	if !unix.sysctlbyname("kern.memorystatus_vm_pressure_level", &v) {
		return 0
	}
	return int(v)
}

// struct xsw_usage (<sys/sysctl.h>)
Swap_Usage :: struct {
	total:    u64,
	avail:    u64,
	used:     u64,
	pagesize: u32,
	encrypt:  i32,
}
#assert(size_of(Swap_Usage) == 32)

// System-wide swap in use and the size of the swap files, in bytes. False when
// vm.swapusage cannot be read.
sample_swap :: proc() -> (used, total: u64, ok: bool) {
	u: Swap_Usage
	if !unix.sysctlbyname("vm.swapusage", &u) {
		return 0, 0, false
	}
	return u.used, u.total, true
}
