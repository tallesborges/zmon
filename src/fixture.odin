package zimon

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

demo_cpu :: proc(i: int) -> f64 {
	v := 12 + (7 * i) % 31
	if i >= 40 && i <= 44 {
		v += 40
	}
	return f64(v)
}

demo_ram_mib :: proc(i: int) -> f64 {
	return f64(8192 + 24 * i)
}
