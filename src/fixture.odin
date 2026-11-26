package zmon

// Deterministic demo data for --demo and the screen tests. Not live. Same values as
// the Bubble Tea playground, so screens can be compared.
Proc :: struct {
	name:       string,
	mem_mib:    int,
	change_mib: int, // change over the last hour
}

DEMO_PROCS := [?]Proc {
	{"worker", 780, 240},
	{"editor", 620, 12},
	{"terminal", 140, 0},
	{"helper", 96, -16},
}

DEMO_MEM_TOTAL_MIB :: 16384
DEMO_SWAP_TOTAL_MIB :: 2048

// Endpoints for the chart tests: 0% at i = 0, 100% at i = 42.
demo_cpu :: proc(i: int) -> f64 {
	switch i {
	case 0:
		return 0
	case 42:
		return 100
	}
	v := 12 + (7 * i) % 31
	if i >= 40 && i <= 44 {
		v += 40
	}
	return f64(v)
}

demo_ram_mib :: proc(i: int) -> f64 {
	return f64(8192 + 24 * i)
}

// Swap: zero, then up to a 1200 MiB peak at i = 44, then down to 600. Not read at i = 30.
demo_swap_mib :: proc(i: int) -> f64 {
	switch {
	case i < 20:
		return 0
	case i == 30:
		return -1
	case i <= 44:
		return f64(48 * (i - 19))
	}
	return f64(1200 - 40 * (i - 44))
}
