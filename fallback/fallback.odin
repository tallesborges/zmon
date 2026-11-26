// ps fallback model: for processes whose native libproc read was denied (EPERM), zmon
// asks `/bin/ps -o pid=,rss=,time= -p <pids>` every INTERVAL_NS. This package parses
// that output and keeps one sample per process. No OS calls, so it is tested with
// synthetic output and a synthetic clock.
//
// - CPU % is the change in cumulative CPU time between two samples of the same process
//   (same Key), over the real time between them. One sample alone gives no CPU.
// - Memory is RSS (ps has no footprint), so a filled process is marked `ps`, and the UI
//   labels its memory as RSS.
// - A sample is used only while it is fresh (STALE_NS). A failed query keeps the last
//   samples until then; a query that no longer lists a process drops it at once.
// - The state holds only the processes of the last query, so it is bounded.
package fallback

import "../ptree"

SEC :: i64(1_000_000_000)
INTERVAL_NS :: 5 * SEC
TIMEOUT_NS :: 4 * SEC // a query running longer is killed and counts as failed
STALE_NS :: 12 * SEC // two intervals plus slack
OUTPUT_MAX :: 1 << 20

Row :: struct {
	pid:    i32,
	rss:    i64, // bytes
	cpu_ns: i64, // cumulative user + system CPU time
}

Entry :: struct {
	key:    ptree.Key,
	cpu_ns: i64,
	rss:    i64,
	t_ns:   i64, // when the query that read it started
	pct:    f64, // CPU % over the time since the previous sample; < 0 = unknown
}

Status :: enum {
	None, // no query finished yet
	Ok,
	Failed, // the last query failed: spawn error, timeout, exit status, or bad output
}

Cache :: struct {
	entries: map[i32]Entry,
	spare:   map[i32]Entry,
	status:  Status,
}

destroy :: proc(c: ^Cache) {
	delete(c.entries)
	delete(c.spare)
}

// Processes to ask ps about: the denied ones. PID 0 (kernel_task) is left out, because
// ps never lists it.
wanted :: proc(snap: []ptree.Proc, out: ^[dynamic]ptree.Key) {
	clear(out)
	for p in snap {
		if p.denied && p.key.pid > 0 {
			append(out, p.key)
		}
	}
}

// Parses ps output: one "pid rss time" line per process, RSS in KiB. Any line that does
// not parse fails the whole output, so a format change is never read as numbers.
parse :: proc(out: string, rows: ^[dynamic]Row) -> bool {
	clear(rows)
	rest := out
	for len(rest) > 0 {
		line := rest
		if i := index_byte(rest, '\n'); i >= 0 {
			line, rest = rest[:i], rest[i + 1:]
		} else {
			rest = ""
		}
		f: [3]string
		n := fields(line, &f)
		if n == 0 {
			continue
		}
		if n != 3 {
			return false
		}
		pid, ok1 := parse_uint(f[0])
		kib, ok2 := parse_uint(f[1])
		cpu, ok3 := parse_cputime(f[2])
		if !ok1 || !ok2 || !ok3 || pid <= 0 || pid > i64(max(i32)) {
			return false
		}
		append(rows, Row{i32(pid), kib * 1024, cpu})
	}
	return true
}

// ps `time`: [[days-]hours:]minutes:seconds.hundredths. Minutes can pass 59 when there is
// no hours field ("9634:14.10").
parse_cputime :: proc(s: string) -> (ns: i64, ok: bool) {
	s := s
	days: i64
	if i := index_byte(s, '-'); i >= 0 {
		days = parse_uint(s[:i]) or_return
		s = s[i + 1:]
	}
	dot := index_byte(s, '.')
	if dot < 0 || len(s) - dot - 1 != 2 {
		return 0, false
	}
	hundredths := parse_uint(s[dot + 1:]) or_return
	parts: [3]i64
	np := 0
	head := s[:dot]
	for len(head) > 0 {
		if np == 3 {
			return 0, false
		}
		i := index_byte(head, ':')
		field := head
		if i >= 0 {
			field, head = head[:i], head[i + 1:]
		} else {
			head = ""
		}
		parts[np] = parse_uint(field) or_return
		np += 1
	}
	secs: i64
	switch np {
	case 2:
		if parts[1] > 59 {
			return 0, false
		}
		secs = parts[0] * 60 + parts[1]
	case 3:
		if parts[1] > 59 || parts[2] > 59 {
			return 0, false
		}
		secs = parts[0] * 3600 + parts[1] * 60 + parts[2]
	case:
		return 0, false
	}
	return ((days * 86400 + secs) * 100 + hundredths) * (SEC / 100), true
}

// Applies a finished query: requested are the keys it asked for, t_ns when it started.
// Each listed process gets a new sample; CPU % needs a previous sample of the same Key
// with a lower or equal CPU time. Processes not listed (exited) and not requested are
// dropped.
apply :: proc(c: ^Cache, requested: []ptree.Key, rows: []Row, t_ns: i64) {
	by_pid := make(map[i32]Row, len(rows), context.temp_allocator)
	for r in rows {
		by_pid[r.pid] = r
	}
	clear(&c.spare)
	for k in requested {
		r, ok := by_pid[k.pid]
		if !ok {
			continue
		}
		e := Entry{k, r.cpu_ns, r.rss, t_ns, -1}
		if prev, had := c.entries[k.pid]; had && prev.key == k && r.cpu_ns >= prev.cpu_ns && t_ns > prev.t_ns {
			e.pct = f64(r.cpu_ns - prev.cpu_ns) * 100 / f64(t_ns - prev.t_ns)
		}
		c.spare[k.pid] = e
	}
	c.entries, c.spare = c.spare, c.entries
	c.status = .Ok
}

// A query failed. The last samples stay until they are stale.
failed :: proc(c: ^Cache) {
	c.status = .Failed
}

// Fills ps values into the denied processes of a snapshot: mem = RSS, ps = true, and
// ps_cpu = the sample's CPU %. Only for the same process (Key) and while the sample is
// fresh; stale samples are dropped.
fill :: proc(c: ^Cache, snap: []ptree.Proc, now_ns: i64) {
	for &p in snap {
		if !p.denied {
			continue
		}
		e, ok := c.entries[p.key.pid]
		if !ok || e.key != p.key {
			continue
		}
		if now_ns - e.t_ns > STALE_NS {
			delete_key(&c.entries, p.key.pid)
			continue
		}
		p.ps = true
		p.mem = e.rss
		p.ps_cpu = e.pct
	}
}

@(private)
index_byte :: proc(s: string, b: u8) -> int {
	for i in 0 ..< len(s) {
		if s[i] == b {
			return i
		}
	}
	return -1
}

// Splits a line on spaces and tabs. Returns the field count; only the first 3 are kept.
@(private)
fields :: proc(line: string, f: ^[3]string) -> (n: int) {
	i := 0
	for i < len(line) {
		for i < len(line) && (line[i] == ' ' || line[i] == '\t' || line[i] == '\r') {
			i += 1
		}
		if i == len(line) {
			break
		}
		j := i
		for j < len(line) && line[j] != ' ' && line[j] != '\t' && line[j] != '\r' {
			j += 1
		}
		if n < 3 {
			f[n] = line[i:j]
		}
		n += 1
		i = j
	}
	return
}

@(private)
parse_uint :: proc(s: string) -> (v: i64, ok: bool) {
	if len(s) == 0 || len(s) > 15 {
		return 0, false
	}
	for ch in transmute([]u8)s {
		if ch < '0' || ch > '9' {
			return 0, false
		}
		v = v * 10 + i64(ch - '0')
	}
	return v, true
}
