// Package level holds the thresholds that pick a value's color: which values are calm
// (Ok), worth a look (Warn), or too high (Hot). The app maps a Level to its color pairs;
// DISK free uses disk.free_level.
package level

Level :: enum u8 {
	None, // no color: not read, or calm where calm values stay plain
	Ok,
	Warn,
	Hot,
}

// CPU %: green, yellow from 50%, red from 75%. Also the P share.
cpu :: proc(v: f64) -> Level {
	switch {
	case v >= 75:
		return .Hot
	case v >= 50:
		return .Warn
	}
	return .Ok
}

// E-core load: green, yellow from 80%, red from 95%. In normal use the E-cores often
// pass the CPU thresholds (50%, 75%) with nothing wrong, so red here means "the E-cores
// are full and background work waits".
e_cores :: proc(v: f64) -> Level {
	switch {
	case v >= 95:
		return .Hot
	case v >= 80:
		return .Warn
	}
	return .Ok
}

// MEM: macOS memory pressure, as the kernel reports it to apps (1 normal, 2 warn, 4
// critical): green, yellow, red; None when not read (--demo). Used % alone is not the
// signal: compressed memory counts as used, and macOS fills memory on purpose.
pressure :: proc(press: int) -> Level {
	switch press {
	case 4:
		return .Hot
	case 2:
		return .Warn
	case 1:
		return .Ok
	}
	return .None
}

// Disk busy: green, yellow from 60%, red from 100% (operations overlap: more than one at
// a time on average).
busy :: proc(v: f64) -> Level {
	switch {
	case v >= 100:
		return .Hot
	case v >= 60:
		return .Warn
	}
	return .Ok
}

// Per-process and per-disk throughput: plain below 10 MB/s, yellow from 10, red from 100.
io :: proc(mbs: f64) -> Level {
	switch {
	case mbs >= 100:
		return .Hot
	case mbs >= 10:
		return .Warn
	}
	return .None
}

// Wait per second: plain below 100 ms, yellow from 100 ms (a tenth of each second ready
// but not on a core), red from 500 ms.
wait :: proc(ms: f64) -> Level {
	switch {
	case ms >= 500:
		return .Hot
	case ms >= 100:
		return .Warn
	}
	return .None
}
