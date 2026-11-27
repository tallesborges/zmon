# /// script
# requires-python = ">=3.9"
# dependencies = []
# ///
"""PTY screen tests for zmon, driven through a private tmux server.

    ./build.sh
    taskpolicy -a uv run tests/pty_zmon.py

Layout, keys, and exit checks run on the deterministic --demo fixture. The live checks
compare the default screen with an independent reading of `vm_stat` and `sysctl`.
tmux is the terminal emulator (TERM=tmux-256color). The private server (tmux -L <socket>)
never touches the user's sessions. Screens are saved under ZMON_SCREENS (default: a temp dir).
"""

import math
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("ZMON_BIN", os.path.join(ROOT, "build", "zmon"))
SOCK = f"zmon-pty-{os.getpid()}"
OUT = os.environ.get("ZMON_SCREENS") or tempfile.mkdtemp(prefix="zmon-pty.")
DEMO = ["--demo"]
os.makedirs(OUT, exist_ok=True)
CONF = os.path.join(OUT, "tmux.conf")
RESULTS = []


def tmux(*args, check=True):
    r = subprocess.run(["tmux", "-L", SOCK, "-f", CONF, *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        raise RuntimeError(f"tmux {args}: {r.stderr.strip()}")
    return r.stdout


def cap():
    return tmux("capture-pane", "-p", "-t", "s")


def wait_for(pred, timeout=5.0):
    if isinstance(pred, str):
        text = pred
        pred = lambda s: text in s
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        screen = cap()
        if pred(screen):
            return screen
        time.sleep(0.02)
    return None


def record(name, ok, detail=""):
    RESULTS.append((name, ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}{('  -- ' + detail) if detail else ''}", flush=True)


def save(name, screen):
    with open(os.path.join(OUT, f"{name}.txt"), "w") as f:
        f.write(screen or "")


def setup():
    with open(CONF, "w") as f:
        f.write('set -g default-terminal "tmux-256color"\nset -g status off\n')


def start(w, h, name, env="LANG=en_US.UTF-8", args=(), cwd=None, kid=False, pre=""):
    tmux("kill-session", "-t", "s", check=False)
    pfx = os.path.join(OUT, name)
    for ext in (".before", ".after", ".exit", ".err", ".pid", ".ppid", ".kid"):
        if os.path.exists(pfx + ext):
            os.remove(pfx + ext)
    runner = pfx + ".sh"
    with open(runner, "w") as f:
        f.write(
            "#!/bin/sh\n"
            + (f"cd '{cwd}'\n" if cwd else "")
            + f"echo $$ > '{pfx}.ppid'\n"
            + (f"/bin/sleep 600 & echo $! > '{pfx}.kid'\n" if kid else "")
            + pre
            + f"stty -g > '{pfx}.before'\n"
            f"env {env} sh -c 'echo $$ > \"{pfx}.pid\"; exec \"$@\"' sh '{BIN}' {' '.join(shlex.quote(a) for a in args)} 2> '{pfx}.err'\n"
            "code=$?\n"
            f"stty -g > '{pfx}.after'\n"
            f"echo \"EXIT=$code\"; echo $code > '{pfx}.exit'\n"
            "exec sleep 600\n"
        )
    os.chmod(runner, 0o755)
    tmux("new-session", "-d", "-s", "s", "-x", str(w), "-y", str(h), runner)
    return pfx


def resize(w, h):
    tmux("resize-window", "-t", "s", "-x", str(w), "-y", str(h))


def keys(*k):
    tmux("send-keys", "-t", "s", *k)


def type_text(text):
    tmux("send-keys", "-t", "s", "-l", text)


def exited(pfx, timeout=3.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if os.path.exists(pfx + ".exit"):
            with open(pfx + ".before") as a, open(pfx + ".after") as b, open(pfx + ".exit") as e:
                return e.read().strip(), a.read() == b.read()
        time.sleep(0.02)
    return None, False


def selected(screen):
    for line in screen.splitlines():
        if line.startswith("› ") or line.startswith("> "):
            return line[2:].split()[0]
    return None




def vm_used_gib():
    """Activity Monitor "Memory Used": anonymous - purgeable + wired + compressor pages."""
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    page = int(re.search(r"page size of (\d+) bytes", out).group(1))
    n = {k.strip(): int(v.strip().rstrip(".")) for k, v in (l.split(":", 1) for l in out.splitlines()[1:] if ":" in l)}
    pages = n["Anonymous pages"] - n["Pages purgeable"] + n["Pages wired down"] + n["Pages occupied by compressor"]
    return pages * page / (1 << 30)


SAMPLES = 60
BITS = [[0x01, 0x02, 0x04, 0x40], [0x08, 0x10, 0x20, 0x80]]  # [dot column][dot row from top]


def is_braille(ch):
    return "\u2800" <= ch <= "\u28ff"


def ref_dot(history, j, d):
    """Reference for zmon's dot_value: max over the window samples of dot column j."""
    a = j * SAMPLES // d
    b = max(a + 1, (j + 1) * SAMPLES // d)
    first = SAMPLES - len(history)
    vals = [history[i - first] for i in range(max(a, first), b)]
    if not vals:
        return -2
    return max(vals)


def ref_level(v, lo, hi, h):
    f = min(1, max(0, (v - lo) / (hi - lo)))
    e = int(math.floor(f * h * 4 + 0.5))
    return 1 if v > lo and e == 0 else e


def ref_plot(history, w, h, lo, hi):
    """Expected plot cells, top row first: braille, ' ', or '?' (missing)."""
    rows = [[" "] * w for _ in range(h)]
    for cx in range(w):
        vs = [ref_dot(history, 2 * cx, 2 * w), ref_dot(history, 2 * cx + 1, 2 * w)]
        if -1 in vs:
            rows[h - 1][cx] = "?"
            continue
        lv = [ref_level(v, lo, hi, h) if v >= 0 else 0 for v in vs]
        for r in range(h):
            bits = 0
            for side in range(2):
                for dr in range(4):
                    if (h - 1 - r) * 4 + (4 - dr) <= lv[side]:
                        bits |= BITS[side][dr]
            if bits:
                rows[r][cx] = chr(0x2800 + bits)
    return ["".join(r) for r in rows]


TILE_XS = (0, 34, 68)  # tile columns at 100 cols: (100 - 6) // 3 = 31 wide, 3 apart


def tiles_at(s, cols=100):
    """The wide tiles of a live screen (band on rows 0-4): per tile (label row, big number,
    second context row, line row), or None."""
    lines = (s or "").splitlines()
    if len(lines) < 5:
        return None
    tw = (cols - 6) // 3
    xs = [0, tw + 3, 2 * (tw + 3)]
    out = []
    for x in xs:
        seg = [l.ljust(cols)[x:x + tw] for l in lines[:5]]
        out.append({"label": seg[0], "big": big_decode(seg[1:4], 0), "ctx2": seg[3], "line": seg[4]})
    return out


def live_checks():
    """Plain zmon: the tiles band, against the system."""
    pfx = start(100, 30, "live")
    s = wait_for(lambda s: (t := tiles_at(s)) is not None and t[0]["big"] not in (None, "-"), timeout=4)
    save("live-100x30", s if s is not None else cap())
    record("live: plain zmon opens with tiles; the first CPU reading within 4s", s is not None, "" if s else repr(cap()))
    s = s or ""
    lines = s.splitlines()
    t = tiles_at(s)
    record("live: row 0 is the tile labels, no title line", bool(lines) and lines[0].startswith("CPU ") and " │ MEM " in lines[0] and " │ swap " in lines[0], lines[0] if lines else "")
    record("live: no demo label", "DEMO" not in s and "not live" not in s and "LIVE" not in s)
    record("live: no scan row or scan keys", "SCAN" not in s and "s scan" not in s and "/ search" in s)
    record("live: no demo rows", all(row(s, n) is None for n in ("worker", "editor", "helper")))
    cpu = t[0]["big"] if t else None
    pk = re.search(r"peak (\d+)%", t[0]["label"]) if t else None
    record("live: CPU now and peak in 0..100", cpu is not None and pk is not None and 0 <= int(cpu[:-1]) <= int(pk.group(1)) <= 100, f"{cpu} {pk and pk.group(0)}")
    m = re.search(r"(\d+\.\d) of (\d+)G", t[1]["label"]) if t else None
    total = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / (1 << 30)
    want = vm_used_gib()
    record("live: MEM total matches hw.memsize", m is not None and int(m.group(2)) == round(total), f"{m and m.group(0)} want {total:.0f}")
    record("live: MEM used within 1 GiB of vm_stat", m is not None and abs(float(m.group(1)) - want) < 1.0, f"{m and m.group(1)} want {want:.1f}")
    pct = int(t[1]["big"][:-1]) if t and t[1]["big"] and t[1]["big"].endswith("%") else None
    # The shown GiB is rounded to 0.1, so the percent can differ from it by 0.2 points.
    record("live: MEM % = used / total", pct is not None and m is not None and abs(pct - float(m.group(1)) / total * 100) <= 0.5 + 0.05 / total * 100, f"{pct}%")
    record("live: MEM % within 3 points of vm_stat", pct is not None and abs(pct - want / total * 100) <= 3, f"{pct}% want {want / total * 100:.1f}%")
    filled = sum(ch in "█▉▊▋▌▍▎▏" for ch in t[1]["line"]) if t else 0
    record("live: MEM meter filled to the percent", pct is not None and abs(filled - pct / 100 * 31) <= 1.5, f"{filled}/31 cells for {pct}%")
    sw = subprocess.run(["sysctl", "vm.swapusage"], capture_output=True, text=True).stdout
    used = float(re.search(r"used = ([\d.]+)M", sw).group(1))
    swap_total = float(re.search(r"total = ([\d.]+)M", sw).group(1))
    shown_s = t[2]["big"] if t else None
    shown = None if shown_s is None else 0.0 if shown_s == "0" else float(shown_s[:-1]) * (1024 if shown_s.endswith("G") else 1)
    record("live: swap matches sysctl vm.swapusage", shown is not None and abs(shown - used) <= max(64, used * 0.06), f"{shown_s} want {used:.0f} MiB")
    want_ceil = max(1, math.ceil(max(swap_total, used) / 1024))
    record("live: swap scale = swap file size in whole GiB", t is not None and t[2]["ctx2"].rstrip().endswith(f"of {want_ceil}G"), f"{t and t[2]['ctx2'].strip()} want of {want_ceil}G")
    keys("s")  # scan is hidden: s does nothing
    time.sleep(0.4)
    record("live: s starts no hidden scan", "SCAN" not in cap() and threads(pfx) == 1, str(threads(pfx)))
    cells = lambda s: sum(is_braille(ch) for ch in (tiles_at(s) or [{"line": ""}])[0]["line"])
    first = cells(s)
    s = wait_for(lambda s: cells(s) >= first + 1, timeout=5)
    record("live: CPU line grows from the right as samples arrive", s is not None, f"{first} -> {cells(cap())}")
    resize(52, 30)
    s = wait_for(lambda s: big_decode(s.splitlines()[0:3], 0) not in (None, "-") and re.search(r"^.{8,} CPU peak \d+%", s.splitlines()[0]) is not None, timeout=3)
    save("live-52x30", s if s is not None else cap())
    record("live: 52 cols: stacked tiles", s is not None and s.splitlines()[9].startswith(" PROCESS"), "" if s else repr(cap()))
    resize(40, 12)
    s = wait_for(lambda s: [l[:4] for l in s.splitlines()[:3]] == ["CPU ", "MEM ", "swap"], timeout=3)
    save("live-40x12", s if s is not None else cap())
    record("live: 40x12: too short for tiles, the 3-row ticker", s is not None and s.splitlines()[3].startswith(" PROCESS"), "" if s else repr(cap()))
    resize(22, 12)
    s = wait_for(lambda s: re.match(r"^CPU +\d+%", s.splitlines()[0]) is not None and re.match(r"^MEM +\d+%", s.splitlines()[1]) is not None, timeout=3)
    save("live-22x12", s if s is not None else cap())
    record("live: 22 cols: the ticker keeps the percents", s is not None, "" if s else repr(cap()))
    keys("q")
    code, same = exited(pfx)
    record("live: q exits 0, termios restored", code == "0" and same, f"exit={code}")


def read(path):
    with open(path) as f:
        return int(f.read().strip())


def detail(screen):
    """The selected process's detail line: (pid, ppid, children, uptime, rest), or with
    a narrow pane cutting the line, (pid, None, None, uptime-or-None, "")."""
    for line in (screen or "").splitlines():
        # In the tree, "· self … · desc … · tree …" (and coverage notes) sit after up.
        m = re.match(r"pid (\d+) · up (\S+)(?: · self .+?)? · (\d+) child(?:ren)? · ppid (\d+)(.*)", line)
        if m:
            return int(m.group(1)), int(m.group(4)), int(m.group(3)), m.group(2), m.group(5)
        m = re.match(r"pid (\d+)(?: · up (\S+))?", line)
        if m:
            return int(m.group(1)), None, None, m.group(2), ""
    return None


CURSOR = "▌"
BAR_RUN = re.compile(r" [█▉▊▋▌▍▎▏#]+(?= |$)")


def norm(line):
    """A process-list row without its gutter (col 0: the cursor mark or a space) and
    without its memory bar, so the cells parse as before."""
    if line[:1] in (" ", CURSOR, ">"):
        line = line[1:]
    return BAR_RUN.sub("", line)


def row(screen, name):
    """Cells of the first tree row named `name`: (indent, cpu, mem, up)."""
    for line in map(norm, (screen or "").splitlines()[2:]):
        # PID and USER sit between the name and CPU when the pane is wide enough.
        m = re.match(r"^( *)[▾▸ ] (\S+)(?: +(\d+) +([A-Za-z_][\w.-]*))? +(\S+) +((?:R )?\S+)(?: +(\S+))?\s*$", line)
        if m and m.group(2) == name:
            return len(m.group(1)), m.group(5), m.group(6), m.group(7)
    return None


def goto_pid(pid):
    """Select a process through search: / PID enter. Returns the screen after."""
    keys("/")
    type_text(str(pid))
    wait_for(lambda s: (p := prompt(s)) is not None and p[0] == str(pid) and f"pid {pid} " in s)
    keys("Enter")
    return wait_for(lambda s: prompt(s) is None and (d := detail(s)) is not None and d[0] == pid)


SGR = re.compile(r"\x1b\[[0-9;]*m")


def cap_marked():
    """(plain lines, index of the selected process row or None), from one capture: the
    row with the cursor mark in its gutter."""
    lines = cap().splitlines()
    sel = next((i for i, l in enumerate(lines) if l.startswith(CURSOR)), None)
    return lines, sel


def to_bytes(v):
    m = re.fullmatch(r"(?:R )?(\d+(?:\.\d+)?)([KMG])", v)
    return None if m is None else float(m.group(1)) * {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}[m.group(2)]


def list_rows(lines):
    """(name, cpu, mem) of each flat-list row (100 cols: name, CPU, MEM, UP), from the
    line after the header to the detail line."""
    h = next((i for i, l in enumerate(lines) if l.startswith(" PROCESS ")), None)
    if h is None:
        return None, []
    has_pid, has_user = " PID " in lines[h], " USER " in lines[h]
    out = []
    for l in lines[h + 1:]:
        if l.startswith("pid "):
            break
        parts = norm(l).split()
        if len(parts) >= 5 and parts[-3] == "R":  # RSS from the ps fallback: "R 232M"
            parts = parts[:-3] + ["R " + parts[-2], parts[-1]]
        if len(parts) >= 4 + has_pid + has_user:
            rest = parts[:-3]
            user = rest.pop() if has_user else None
            pid = int(rest.pop()) if has_pid else None
            out.append((" ".join(rest), parts[-3], parts[-2], pid, user))
    return h, out


def ordered(vals, key):
    """Known values non-increasing, then only unknowns ('-')."""
    known = [key(v) for v in vals if v != "-"]
    first_unknown = next((i for i, v in enumerate(vals) if v == "-"), len(vals))
    return all(a >= b for a, b in zip(known, known[1:])) and all(v == "-" for v in vals[first_unknown:])


def sort_now(key, header, _unused):
    """Press key and capture before the next 1 s refresh; retry up to 5 times."""
    for tries in range(1, 6):
        keys(key)
        wait_for(lambda s: re.search(header, s) is not None, timeout=1)
        time.sleep(0.15)  # on a retry the header is already there; let zmon take the key
        lines, _ = cap_marked()
        _, rows = list_rows(lines)
        if rows and ordered([r[1] for r in rows] if "CPU ↓" in header else [r[2] for r in rows], float if "CPU ↓" in header else to_bytes):
            return lines, rows, tries
        time.sleep(0.3)
    return lines, rows, tries


def order_of(rows):
    return [r[0] for r in rows]


def common_order(a, b):
    """Names unique in both lists and in both, in each list's order."""
    common = {n for n in a if a.count(n) == 1 and b.count(n) == 1}
    return [n for n in a if n in common], [n for n in b if n in common]


def sort_checks():
    """Flat list, sort keys, and the list/tree toggle, with the runner's /bin/sleep child."""
    pfx = start(100, 30, "sort", kid=True)
    spawned = []
    try:
        s = wait_for(lambda s: detail(s) is not None and re.search(r"^ *\d+\.\d|^.* \d+ +\S+ +\S+$", s, re.M) is not None, timeout=4)
        kid = read(pfx + ".kid")
        lines, sel = cap_marked()
        save("sort-start", "\n".join(lines))
        h, rows = list_rows(lines)
        record("sort: starts as a flat list, MEM ↓ in the header", h is not None and re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +MEM ↓ +UP", lines[h]) is not None
               and not any(re.match(r"^ *[▸▾] ", l) for l in lines[h + 1:]) and "t tree" in lines[-1], lines[h] if h is not None else "")
        # The start screen can be a refresh after the first rank, so check the order right
        # after m (same key: reranks now).
        _, mrows, tries = sort_now("m", r"PROCESS +(?:PID +(?:USER +)?)?CPU% +MEM ↓ +UP", 1)
        record("sort: m ranks by MEM at once, highest first, unknown last", len(mrows) > 10 and ordered([r[2] for r in mrows], to_bytes), f"{tries} tries: {[r[2] for r in mrows][:12]}")
        record("sort: selection starts on the top row", sel is not None and h is not None and sel == h + 1, f"{sel} vs {h}")

        # c ranks at once. The values refresh each second but the order only every 5 s, so
        # the CPU column is in order only until the next refresh: retry if one came first.
        lines, rows, tries = sort_now("c", r"PROCESS +(?:PID +(?:USER +)?)?CPU ↓ +MEM +UP", 1)
        save("sort-cpu", "\n".join(lines))
        record("sort: c sorts by CPU at once, unknown last", ordered([r[1] for r in rows], float), f"{tries} tries: {[r[1] for r in rows][:12]}")
        record("sort: c does not start or show a scan", "SCAN" not in lines[0] and threads(pfx) == 1)

        # Cadence, with a CPU burner started now: it is new, so it is placed by its first
        # value (no CPU yet: at the bottom, off screen) and held there until a rerank, when
        # it jumps to the top. That makes the rerank visible on any machine.
        before = order_of(rows)
        burner = subprocess.Popen(["/usr/bin/yes"], stdout=subprocess.DEVNULL)
        spawned.append(burner)
        time.sleep(2.5)
        _, rows2 = list_rows(cap_marked()[0])
        same = common_order(before, order_of(rows2))
        record("sort: order held over 2 refreshes, burner not on top", same[0] == same[1] and len(same[0]) >= 8 and rows2 and rows2[0][0] != "yes", f"{len(same[0])} names, top {rows2[0][0] if rows2 else None}")
        tops = []
        for _ in range(4):
            keys("j")
            time.sleep(1.2)
            _, r = list_rows(cap_marked()[0])
            tops.append(r[0][0] if r else None)
        lines3, _ = cap_marked()
        record("sort: j every 1.2 s holds the rerank past 5 s", "yes" not in tops, str(tops))
        # The selected row keeps its screen row through a rerank, so the burner can rank
        # above it out of view; g (first row) shows the rank.
        d = detail("\n".join(lines3))
        time.sleep(6.5)  # the hold ends 5 s after the last j; the next sample reranks
        dd = detail(cap())
        record("sort: selection kept through the rerank", dd is not None and d is not None and dd[0] == d[0], f"{d and d[0]} -> {dd and dd[0]}")
        keys("g")
        s = wait_for(lambda s: (_r := list_rows(s.splitlines())[1]) and _r[0][0] == "yes", timeout=1)
        record("sort: reranked 5 s after the last j (burner first)", s is not None, str(list_rows(cap().splitlines())[1][:1]))
        burner.kill()
        lines, rows, tries = sort_now("c", r"PROCESS +(?:PID +(?:USER +)?)?CPU ↓ +MEM +UP", 1)
        record("sort: c again (same key) reranks at once", ordered([r[1] for r in rows], float), f"{tries} tries")

        s = goto_pid(kid)
        record("sort: / PID enter selects it in the list, view stays a list", s is not None and "t tree" in s and tree_line(s, "sleep") is None, str(detail(cap())))
        time.sleep(2.2)  # two refreshes; CPU ranks move
        d = detail(cap())
        record("sort: selection kept across refreshes as ranks move", d is not None and d[0] == kid, str(d))

        keys("t")
        s = wait_for(lambda s: "t list" in s and tree_line(s, "sleep") is not None)
        save("sort-tree", s if s is not None else cap())
        d = detail(s)
        line = tree_line(s, "sleep") or ""
        record("sort: t shows the tree, same process, ancestors expanded", s is not None and d is not None and d[0] == kid and len(line) - len(line.lstrip()) > 0, str(d))
        keys("m")
        s = wait_for(lambda s: re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +TREE MEM ↓ +UP", s) is not None and tree_line(s, "sleep") is not None and tree_line(s, "zmon") is not None)
        lines = [norm(l) for l in (s or "").splitlines()]
        zi = next((i for i, l in enumerate(lines) if l == tree_line(s, "zmon")), -1)
        ki = next((i for i, l in enumerate(lines) if l == tree_line(s, "sleep")), -1)
        record("sort: tree siblings by MEM (zmon before its smaller sibling sleep)", s is not None and 0 <= zi < ki and detail(s)[0] == kid, f"zmon row {zi}, sleep row {ki}")
        keys("t")
        s = wait_for(lambda s: "t tree" in s and (d := detail(s)) is not None)
        record("sort: t back to the list keeps the process", s is not None and detail(s)[0] == kid and tree_line(s, "sleep") is None, str(detail(s)))
        keys("x")  # scan cancel is x, and only with --scan
        keys("q")
        code, same = exited(pfx)
        record("sort: q exits 0, termios restored", code == "0" and same, f"exit={code}")
    finally:
        for p in spawned:
            p.kill()
            p.wait()
        try:
            os.kill(read(pfx + ".kid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass


def tree_checks():
    """Live tree against a known pair: the runner shell and its /bin/sleep child."""
    pfx = start(100, 30, "tree", kid=True)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        zmon, runner, kid = read(pfx + ".pid"), read(pfx + ".ppid"), read(pfx + ".kid")
        keys("t")
        s = goto_pid(zmon)
        save("tree-start", s)
        d = detail(s)
        record("tree: t, then / PID enter selects zmon, ppid = runner shell", d is not None and d[:2] == (zmon, runner), f"{d} want {zmon}/{runner}")
        record("tree: header", s is not None and re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +TREE MEM ↓ +UP", s) is not None and "t list" in s)

        keys("h")  # zmon is a leaf: h goes to the parent
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] == runner)
        d = detail(s)
        record("tree: h selects the parent with 2 children", d is not None and d[2] == 2, str(d))
        keys("l")  # expanded: l goes to the first child
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] in (kid, zmon))
        if detail(s) and detail(s)[0] != kid:
            keys("j")
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] == kid)
        record("tree: l then j reaches the child", s is not None, str(detail(cap())))

        s = wait_for(lambda s: (r := row(s, "sleep")) is not None and r[1] != "-", timeout=4)
        save("tree-kid", s)
        r = row(s, "sleep")
        record("tree: idle child shows CPU 0.0 (measured zero), memory known", r is not None and r[1] == "0.0" and r[2] != "-", str(r))
        z = row(s, "zmon")
        record("tree: child indented under the parent", r is not None and z is not None and r[0] == z[0] > 0, f"{r} {z}")
        m = re.fullmatch(r"(\d+)s", detail(s)[3] if detail(s) else "")
        age = time.time() - os.stat(pfx + ".kid").st_mtime
        record("tree: child uptime matches", m is not None and abs(int(m.group(1)) - age) <= 2, f"{m and m.group(0)} want ~{age:.0f}s")
        time.sleep(2.2)  # two refreshes
        d = detail(cap())
        record("tree: selection kept across refreshes", d is not None and d[0] == kid, str(d))

        os.kill(kid, 15)
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] == runner and d[2] == 1, timeout=4)
        save("tree-kid-exited", s)
        record("tree: child exit moves selection to the parent", s is not None and row(s, "sleep") is None, str(detail(cap())))

        # The runner can be the last row on screen, with its children below it, so check
        # its marker rather than the zmon row.
        keys("h")  # expanded parent: h collapses it
        s = wait_for(lambda s: re.search(r"▸ bash ", s) is not None and row(s, "zmon") is None)
        record("tree: h collapses, zmon row hidden", s is not None and detail(s)[0] == runner)
        keys("Enter")
        s = wait_for(lambda s: re.search(r"▾ bash ", s) is not None)
        record("tree: enter expands again", s is not None)

        keys("g")
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] == 0)
        save("tree-kernel", s)
        r = row(s, "kernel_task")
        # In the tree the MEM cell is the tree total; the process's own memory is "self".
        record("tree: kernel_task self '-' and CPU '-' (unknown, not 0)", s is not None and tree_detail(s) is not None and tree_detail(s)[0] == "-" and r is not None and r[1] == "-", f"{r} {tree_detail(s)}")

        resize(34, 14)
        s = wait_for(lambda s: re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +TREE ↓\s*$", s, re.M) is not None and (d := detail(s)) is not None and d[3] is not None)
        save("tree-34x14", s if s is not None else cap())
        record("tree: 34x14 drops UP, detail line keeps uptime", s is not None, "" if s else repr(cap()))
        keys("G")
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] != 0)
        record("tree: G jumps to the last row", s is not None)
        keys("q")
        code, same = exited(pfx)
        record("tree: q exits 0, termios restored", code == "0" and same, f"exit={code}")
    finally:
        if os.path.exists(pfx + ".kid"):
            try:
                os.kill(read(pfx + ".kid"), 15)
            except ProcessLookupError:
                pass


def threads(pfx):
    pid = read(pfx + ".pid")
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True).stdout
    return len(out.strip().splitlines()) - 1


KID_C = r"""
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc > 1 && fork() == 0) {
        char *args[] = {argv[1], 0};
        execv(argv[1], args);
        _exit(1);
    }
    for (;;) pause();
}
"""


def build_kids():
    d = os.path.join(OUT, "kids")
    os.makedirs(d, exist_ok=True)
    src = os.path.join(d, "kid.c")
    with open(src, "w") as f:
        f.write(KID_C)
    subprocess.run(["cc", "-o", os.path.join(d, "zqx-dup"), src], check=True)
    for n in ("zqx-parent", "zqx-leaf", "zqx-dup-go"):
        subprocess.run(["cp", os.path.join(d, "zqx-dup"), os.path.join(d, n)], check=True)
    return d


def prompt(screen):
    """The search prompt: (query, status) from the footer, or None."""
    lines = (screen or "").splitlines()
    if not lines:
        return None
    m = re.match(r"^/(\S*) +(name or PID|no matches|\d+ match(?:es)?)", lines[-1])
    return (m.group(1), m.group(2)) if m else None


def matches(screen):
    """(name, pid) of each single-process match row, in order: "  name" alone, or
    "    name" inside an expanded group."""
    out = []
    for line in (screen or "").splitlines():
        m = re.match(r"^(?:  |    )(\S+) +(\d+)(?: +\S+){0,3}\s*$", line)
        if m:
            out.append((m.group(1), int(m.group(2))))
    return out


def members(screen):
    """(name, pid) of the rows inside expanded groups (4-space indent)."""
    return [(m.group(1), int(m.group(2))) for l in (screen or "").splitlines()
            if (m := re.match(r"^    (\S+) +(\d+)", l))]


def group_row(screen, name):
    """A group row: (open, count, cpu, mem), or None."""
    for line in (screen or "").splitlines():
        m = re.match(rf"^([▸▾]) {re.escape(name)} ×(\d+) +(\S+) +((?:R )?\S+)\s*$", line)
        if m:
            return m.group(1) == "▾", int(m.group(2)), m.group(3), m.group(4)
    return None


def other_users_dup():
    """A process name with 2+ processes, all of another user (so zmon cannot read their
    CPU or memory), and none of ours. None if there is none."""
    me = os.environ.get("USER", "")
    out = subprocess.run(["ps", "-axo", "user=,comm="], capture_output=True, text=True).stdout
    users = {}
    for line in out.splitlines():
        user, _, comm = line.strip().partition(" ")
        nm = os.path.basename(comm.strip())[:16]
        users.setdefault(nm, []).append(user)
    for nm, us in sorted(users.items()):
        if len(us) >= 2 and me not in us and re.fullmatch(r"[A-Za-z0-9_.-]{3,16}", nm):
            return nm
    return None


def tree_line(screen, name):
    for line in map(norm, (screen or "").splitlines()):
        if re.match(rf"^ *[▾▸ ] {re.escape(name)} ", line):
            return line
    return None


def child_of(pid, timeout=2.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        out = subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True).stdout
        kids = [int(a) for a, b in (l.split() for l in out.splitlines()) if int(b) == pid]
        if kids:
            return kids[0]
        time.sleep(0.05)
    raise RuntimeError(f"no child of {pid}: {subprocess.run(['ps', '-axo', 'pid,ppid,comm'], capture_output=True, text=True).stdout[-2000:]}")


def search_checks():
    kids = build_kids()
    pre = (f"'{kids}/zqx-parent' '{kids}/zqx-leaf' & echo $! > '{OUT}/search.parent'\n"
           f"'{kids}/zqx-dup' & echo $! > '{OUT}/search.dup1'\n"
           f"'{kids}/zqx-dup' & echo $! > '{OUT}/search.dup2'\n"
           f"'{kids}/zqx-dup-go' & echo $! > '{OUT}/search.go'\n")
    pfx = start(100, 30, "search", pre=pre)
    pids = []
    try:
        # Tree view on zmon, so the runner's children show. The first snapshot can come
        # before zqx-parent forks its leaf; wait for the marker.
        wait_for(lambda s: detail(s) is not None, timeout=4)
        # In MEM order zmon can be first of the runner's 5 children and the last row on
        # screen; h then 5 x j walks all of them into view.
        keys("t")
        goto_pid(read(pfx + ".pid"))
        keys("h", *["j"] * 5)
        s = wait_for(lambda s: detail(s) is not None and "▸ zqx-parent" in (tree_line(s, "zqx-parent") or ""), timeout=4)
        parent = read(OUT + "/search.parent")
        dups = sorted([read(OUT + "/search.dup1"), read(OUT + "/search.dup2")])
        go = read(OUT + "/search.go")
        leaf = child_of(parent)
        pids = [parent, leaf, *dups, go]
        spawned = []
        start_sel = detail(s)[0]
        save("search-start", s)
        record("search: leaf hidden under collapsed parent", s is not None and "▸ zqx-parent" in (tree_line(s, "zqx-parent") or "") and tree_line(s, "zqx-leaf") is None)

        keys("/")
        s = wait_for(lambda s: prompt(s) == ("", "name or PID"))
        record("search: / opens the prompt", s is not None and "type a name or PID" in s)
        type_text("ZQX-LEAF")  # Q would quit outside the prompt
        s = wait_for(lambda s: prompt(s) == ("ZQX-LEAF", "1 match"))
        save("search-leaf", s)
        record("search: case-insensitive, finds the hidden leaf", s is not None and matches(s) == [("zqx-leaf", leaf)], str(matches(s)))
        record("search: detail names the ancestors", s is not None and f"pid {leaf} " in s and "in zqx-parent" in s)
        keys("Enter")
        s = wait_for(lambda s: prompt(s) is None and (d := detail(s)) is not None and d[0] == leaf)
        save("search-accepted", s)
        record("search: enter selects it in the tree", s is not None, str(detail(cap())))
        record("search: enter expands its parent", s is not None and "▾ zqx-parent" in (tree_line(s, "zqx-parent") or "") and tree_line(s, "zqx-leaf") is not None)

        keys("/")
        type_text("zqx-dup")
        s = wait_for(lambda s: prompt(s) == ("zqx-dup", "3 matches") and group_row(s, "zqx-dup") is not None)
        save("search-group", s)
        g = group_row(s, "zqx-dup")
        record("search: same name grouped, other name apart", g is not None and g[:2] == (False, 2) and matches(s) == [("zqx-dup-go", go)], f"{g} {matches(s)}")
        record("search: group totals, all read (plain numbers, no ≥ or -)", g is not None and re.fullmatch(r"\d+\.\d|\d+", g[2]) is not None and re.fullmatch(r"\d+(K|M)", g[3]) is not None, str(g))
        record("search: group detail line", s is not None and re.search(r"^2 zqx-dup · CPU [\d.]+ · MEM \d+[KM]\s*$", s, re.M) is not None)

        # A new member has memory at once but no CPU until its second reading: partial.
        new = subprocess.Popen([os.path.join(kids, "zqx-dup")])
        spawned.append(new)
        pids.append(new.pid)
        s = wait_for(lambda s: (g := group_row(s, "zqx-dup")) is not None and g[1] == 3 and g[2].startswith("≥"), timeout=4)
        save("search-group-partial", s if s is not None else cap())
        record("search: partial CPU total marked ≥, memory complete", s is not None and not group_row(s, "zqx-dup")[3].startswith("≥") and "read CPU 2/3 MEM 3/3" in s, "" if s else repr(cap()))
        s = wait_for(lambda s: (g := group_row(s, "zqx-dup")) is not None and g[1] == 3 and not g[2].startswith("≥") and "read CPU" not in s, timeout=4)
        record("search: next refresh completes the total", s is not None)
        dups = sorted([*dups, new.pid])

        keys("Right")
        s = wait_for(lambda s: (g := group_row(s, "zqx-dup")) is not None and g[0])
        record("search: right expands the group, members in PID order", s is not None and members(s) == [("zqx-dup", p) for p in dups], str(members(s)))
        keys("Right")
        s = wait_for(lambda s: f"pid {dups[0]} " in s)
        record("search: right again goes to the first member", s is not None)
        keys("Down")
        s = wait_for(lambda s: f"pid {dups[1]} " in s)
        record("search: down goes to the second", s is not None)
        time.sleep(2.2)
        s = cap()
        record("search: highlight kept across refreshes", f"pid {dups[1]} " in s and prompt(s) == ("zqx-dup", "4 matches"), str(prompt(s)))
        os.kill(dups[1], 15)
        s = wait_for(lambda s: (g := group_row(s, "zqx-dup")) is not None and g[1] == 2, timeout=4)
        save("search-member-exited", s)
        record("search: highlighted member exits, highlight moves to its group", s is not None and "2 zqx-dup · CPU" in s and members(s) == [("zqx-dup", dups[0]), ("zqx-dup", dups[2])], str(members(s)))
        keys("Left")
        s = wait_for(lambda s: (g := group_row(s, "zqx-dup")) is not None and not g[0])
        record("search: left collapses", s is not None and members(s) == [])
        keys("Enter")
        s = wait_for(lambda s: (g := group_row(s, "zqx-dup")) is not None and g[0])
        record("search: enter on a group expands it, prompt stays", s is not None and prompt(s) is not None)
        keys("Escape")
        s = wait_for(lambda s: prompt(s) is None and detail(s) is not None)
        record("search: esc cancels, selection unchanged", s is not None and detail(s)[0] == leaf, str(detail(s)))

        nm = other_users_dup()
        if nm is None:
            print("SKIP  search: no other-user duplicate name on this machine for the all-unknown check")
        else:
            keys("/")
            type_text(nm)
            # Other users' processes: the ps fallback fills CPU and RSS within 2 queries.
            s = wait_for(lambda s: (g := group_row(s, nm)) is not None and g[3].startswith("R ") and g[2] != "-", timeout=12)
            save("search-other-users", s if s is not None else cap())
            g = group_row(cap(), nm)
            record(f"search: other users' group ({nm}) totals via ps, MEM labeled R", s is not None and "via ps: MEM is RSS" in s, str(g))
            keys("Escape")
            wait_for(lambda s: prompt(s) is None)

        keys("/")
        type_text("zqx-scq-none")
        s = wait_for(lambda s: prompt(s) == ("zqx-scq-none", "no matches"))
        save("search-none", s)
        record("search: no matches", s is not None and "no matches" in s)
        keys("Enter", "Right", "Left")
        time.sleep(0.3)
        s = cap()
        record("search: q/s/c are text, not commands", not os.path.exists(pfx + ".exit") and "SCAN" not in s and threads(pfx) == 1)
        record("search: enter with no match keeps the prompt", prompt(s) == ("zqx-scq-none", "no matches"))
        keys("C-u")
        type_text(str(parent))
        s = wait_for(lambda s: (p := prompt(s)) is not None and p[0] == str(parent) and p[1] != "no matches")
        record("search: exact PID ranks first", s is not None and matches(s)[:1] == [("zqx-parent", parent)], str(matches(s)[:3]))
        keys("Enter")
        s = wait_for(lambda s: prompt(s) is None and (d := detail(s)) is not None and d[0] == parent)
        record("search: enter on a PID match selects it", s is not None)

        keys("/")
        type_text(str(dups[2]))
        s = wait_for(lambda s: prompt(s) == (str(dups[2]), "1 match") and f"pid {dups[2]} " in s)
        save("search-pid-of-member", s if s is not None else cap())
        record("search: exact PID of a duplicate is a single row, not its group", s is not None and matches(s) == [("zqx-dup", dups[2])] and group_row(s, "zqx-dup") is None, "" if s else repr(cap()))
        keys("Enter")
        s = wait_for(lambda s: prompt(s) is None and (d := detail(s)) is not None and d[0] == dups[2])
        record("search: one enter reveals that PID in the tree", s is not None)

        keys("/")
        type_text("zqx-dup")
        wait_for(lambda s: prompt(s) == ("zqx-dup", "3 matches"))
        for pid in (dups[0], dups[2], go):
            os.kill(pid, 15)
        s = wait_for(lambda s: prompt(s) == ("zqx-dup", "no matches"), timeout=4)
        record("search: every match exits, list shows no matches", s is not None)
        keys("Enter")
        time.sleep(0.2)
        record("search: enter after the matches exited does nothing", prompt(cap()) == ("zqx-dup", "no matches"))
        keys("Escape")
        s = wait_for(lambda s: prompt(s) is None)
        record("search: selection still the revealed PID's parent chain", s is not None and detail(s) is not None)

        for _ in range(2):
            p = subprocess.Popen([os.path.join(kids, "zqx-dup")])
            spawned.append(p)
            pids.append(p.pid)
        resize(30, 12)
        keys("/")
        type_text("zqx-")
        s = wait_for(lambda s: (p := prompt(s)) is not None and p[0] == "zqx-" and re.search(r"^▸ zqx-\S* ×2 ", s, re.M) is not None and ("zqx-leaf", leaf) in matches(s))
        save("search-30x12", s if s is not None else cap())
        record("search: 30x12 keeps the group count and single rows", s is not None, "" if s else repr(cap()))
        keys("Escape")
        wait_for(lambda s: prompt(s) is None)
        keys("q")
        code, same = exited(pfx)
        record("search: q after esc exits 0, termios restored", code == "0" and same, f"exit={code}")
    finally:
        for pid in pids:
            try:
                os.kill(pid, 15)
            except ProcessLookupError:
                pass
        for p in spawned:
            p.wait()


DEMO_N = 60


def demo_cpu(i):
    if i == 0:
        return 0
    if i == 42:
        return 100
    return 12 + (7 * i) % 31 + (40 if 40 <= i <= 44 else 0)


def demo_swap(i):
    if i < 20:
        return 0
    if i == 30:
        return None
    return 48 * (i - 19) if i <= 44 else 1200 - 40 * (i - 44)


FAKE_PS = r"""#!/bin/sh
d='@DIR@'
n=$(/bin/cat "$d/n" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$d/n"
t=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')
echo "start $n $t $$ $LC_ALL $*" >> "$d/log"
case $(/bin/cat "$d/mode") in
count)
    cs=$((n * 250))
    for p in $(echo "$4" | /usr/bin/tr , ' '); do
        printf '%5d %6d %d:%02d.%02d\n' "$p" $((2048 * n)) $((cs / 6000)) $((cs % 6000 / 100)) $((cs % 100))
    done ;;
garbage) echo "PID RSS TIME" ;;
fail) exit 2 ;;
slow) echo $$ > "$d/slow.pid"; exec /bin/sleep 30 ;;
esac
echo "end $n" >> "$d/log"
"""


def fake_ps(mode):
    d = tempfile.mkdtemp(prefix="zmon-fakeps.", dir=OUT)
    path = os.path.join(d, "ps")
    with open(path, "w") as f:
        f.write(FAKE_PS.replace("@DIR@", d))
    os.chmod(path, 0o755)
    set_mode(d, mode)
    return d, path


def set_mode(d, mode):
    with open(os.path.join(d, "mode"), "w") as f:
        f.write(mode)


def ps_log(d):
    """The fake's "start" lines: [start, n, time, pid, LC_ALL, args...]."""
    try:
        with open(os.path.join(d, "log")) as f:
            return [l.split() for l in f if l.startswith("start ")]
    except FileNotFoundError:
        return []


def sel_cells():
    """(name, cpu, mem, up) of the selected list row, from its reverse video."""
    lines, sel = cap_marked()
    if sel is None:
        return None
    parts = norm(lines[sel]).split()
    if len(parts) >= 5 and parts[-3] == "R":
        parts = parts[:-3] + ["R " + parts[-2], parts[-1]]
    return (" ".join(parts[:-3]), parts[-3], parts[-2], parts[-1]) if len(parts) >= 4 else None


def ps_fake_checks():
    """The ps fallback with a fake ps (ZMON_PS_BIN): cadence, values, failures, timeout."""
    d, path = fake_ps("count")
    t0 = time.time()
    pfx = start(100, 30, "psfake", env=f"LANG=en_US.UTF-8 ZMON_PS_BIN={path}")
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        goto_pid(1)  # launchd: root, so the native read is refused
        s = wait_for(lambda s: (c := sel_cells()) is not None and c[2] == "R 2M", timeout=4)
        c = sel_cells()
        record("psfake: first query at start fills RSS, CPU unknown ('-')", s is not None and c is not None and c[1] == "-", str(c))
        log = ps_log(d)
        args = log[0][5:] if log else []
        req = args[3].split(",") if len(args) == 4 else []
        record("psfake: one query: -o pid=,rss=,time= -p <pids>, LC_ALL=C", log and log[0][4] == "C" and args[:3] == ["-o", "pid=,rss=,time=", "-p"], str(args[:3]))
        me = read(pfx + ".pid")
        record("psfake: asks for denied PIDs only: 1 in, 0 and zmon out", "1" in req and "0" not in req and str(me) not in req, f"{len(req)} pids")
        s = wait_for(lambda s: (c := sel_cells()) is not None and c[2] == "R 4M", timeout=7)
        c = sel_cells()
        log = ps_log(d)
        dt = float(log[1][2]) - float(log[0][2]) if len(log) >= 2 else 0
        # dt is measured inside the fake ps, after its own start-up (which varies); zmon
        # measures from its spawn, so allow 12%.
        want = 2.5 / dt * 100 if dt else 0
        record("psfake: second query 5 s later", 4.5 <= dt <= 6.2, f"{dt:.2f} s")
        record("psfake: CPU = CPU time change / real interval", c is not None and c[1] != "-" and abs(float(c[1]) - want) <= max(4, want * 0.12), f"{c and c[1]} want {want:.1f}")
        record("psfake: detail says via ps, MEM is RSS", "via ps: MEM is RSS" in cap())

        set_mode(d, "garbage")  # bad output: a failed query; values stay until stale
        s = wait_for(lambda s: len(ps_log(d)) >= 3, timeout=7)
        time.sleep(1.2)
        c = sel_cells()
        record("psfake: bad output keeps the last values for now", c is not None and c[2] == "R 4M", str(c))
        s = wait_for(lambda s: (c := sel_cells()) is not None and c[1:3] == ("-", "-"), timeout=10)
        n_fail = len(ps_log(d))
        record("psfake: after 12 s without a good query, back to '-' (not 0), 'ps failed'", s is not None and "no access (ps failed)" in cap(), f"{n_fail} queries")

        set_mode(d, "slow")  # timeout: killed after 4 s, UI keeps working
        s = wait_for(lambda s: os.path.exists(os.path.join(d, "slow.pid")), timeout=7)
        slow = read(os.path.join(d, "slow.pid"))
        before = detail(cap())
        keys("j")
        s = wait_for(lambda s: (x := detail(s)) is not None and before is not None and x[0] != before[0], timeout=1)
        record("psfake: UI answers keys while ps runs", s is not None)
        keys("k")
        wait_for(lambda s: (x := detail(s)) is not None and x[0] == 1, timeout=1)
        s = wait_for(lambda s: not alive(slow), timeout=6)
        record("psfake: slow ps killed after the timeout", s is not None)
        starts = [float(l[2]) for l in ps_log(d)]
        gaps = [b - a for a, b in zip(starts, starts[1:])]
        record("psfake: never two queries at once (starts >= 4.5 s apart)", gaps and min(gaps) >= 4.5, str([round(g, 1) for g in gaps]))

        os.remove(os.path.join(d, "slow.pid"))
        s = wait_for(lambda s: os.path.exists(os.path.join(d, "slow.pid")), timeout=7)
        slow = read(os.path.join(d, "slow.pid"))
        keys("q")  # quit while a query runs
        code, same = exited(pfx)
        record("psfake: q during a query exits 0 and kills the query", code == "0" and same and not alive(slow), f"exit={code}")
    finally:
        if os.path.exists(os.path.join(d, "slow.pid")):
            try:
                os.kill(read(os.path.join(d, "slow.pid")), 9)
            except ProcessLookupError:
                pass

    d, path = fake_ps("fail")
    pfx = start(100, 30, "psfail", env=f"LANG=en_US.UTF-8 ZMON_PS_BIN={path}")
    nm = other_users_dup()
    wait_for(lambda s: detail(s) is not None, timeout=4)
    if nm:
        keys("/")
        type_text(nm)
        s = wait_for(lambda s: group_row(s, nm) is not None and len(ps_log(d)) >= 2, timeout=8)
        g = group_row(cap(), nm)
        record(f"psfail: unreadable group ({nm}) shows '-', not 0", g is not None and g[2:] == ("-", "-") and "no access" in cap(), str(g))
        keys("Escape")
    goto_pid(1)
    s = wait_for(lambda s: "no access (ps failed)" in s, timeout=3)
    record("psfail: ps exit 2 is a failure: '-' and 'ps failed'", s is not None and (c := sel_cells()) is not None and c[1:3] == ("-", "-"))
    keys("q")
    exited(pfx)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def ps_real_checks():
    """The real /bin/ps on system PIDs of this Mac."""
    pfx = start(100, 30, "psreal")
    wait_for(lambda s: detail(s) is not None, timeout=4)
    goto_pid(1)
    s = wait_for(lambda s: (c := sel_cells()) is not None and c[2].startswith("R ") and c[1] != "-", timeout=13)
    c = sel_cells()
    rss = int(subprocess.run(["/bin/ps", "-o", "rss=", "-p", "1"], capture_output=True, text=True).stdout) * 1024
    shown = to_bytes(c[2]) if c else None
    record("psreal: launchd (root) gets CPU and RSS via ps within 2 queries", s is not None, str(c))
    record("psreal: launchd RSS within 10% of /bin/ps", shown is not None and abs(shown - rss) <= rss * 0.1, f"{c and c[2]} vs {rss >> 20}M")
    ws = subprocess.run(["pgrep", "-x", "WindowServer"], capture_output=True, text=True).stdout.split()
    if ws:
        goto_pid(int(ws[0]))
        s = wait_for(lambda s: (c := sel_cells()) is not None and c[2].startswith("R ") and c[1] != "-", timeout=8)
        record("psreal: WindowServer CPU and RSS via ps", s is not None and "via ps: MEM is RSS" in cap(), str(sel_cells()))
    goto_pid(read(pfx + ".pid"))
    c = sel_cells()
    record("psreal: zmon itself stays native (footprint, no R)", c is not None and not c[2].startswith("R ") and "via ps" not in cap(), str(c))
    s = goto_pid(0)
    c = sel_cells()
    record("psreal: PID 0 (kernel_task) stays '-' and 'no access'", s is not None and "metrics: no access" in s and "ps failed" not in s and c is not None and c[1:3] == ("-", "-"), str(c))
    t_cpu = subprocess.run(["/bin/ps", "-o", "time=", "-p", str(read(pfx + ".pid"))], capture_output=True, text=True).stdout.strip()
    keys("q")
    code, same = exited(pfx)
    record("psreal: q exits 0", code == "0" and same, f"exit={code} zmon cpu {t_cpu}")


FAM_C = r"""
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern char **environ;
// "40[10[60],30]": hold 40 MiB (touched, so it counts in the footprint), then start one
// copy of this program per child spec, and wait.
int main(int argc, char **argv) {
    char *s = argv[1];
    long mb = strtol(s, &s, 10);
    char *p = malloc(mb << 20);
    memset(p, 1, mb << 20);
    if (*s == '[') {
        s++;
        while (*s && *s != ']') {
            char *b = s;
            int depth = 0;
            while (*s && !(depth == 0 && (*s == ',' || *s == ']'))) {
                depth += (*s == '[') - (*s == ']');
                s++;
            }
            char *args[] = {argv[0], strndup(b, s - b), 0};
            pid_t pid;
            posix_spawn(&pid, argv[0], 0, 0, args, environ);
            if (*s == ',') s++;
        }
    }
    for (;;) pause();
}
"""


def build_fam():
    d = os.path.join(OUT, "kids")
    os.makedirs(d, exist_ok=True)
    src = os.path.join(d, "fam.c")
    with open(src, "w") as f:
        f.write(FAM_C)
    subprocess.run(["cc", "-o", os.path.join(d, "zqx-fam"), src], check=True)
    return os.path.join(d, "zqx-fam")


def kids_of(pid):
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,rss="], capture_output=True, text=True).stdout
    return {int(a): int(c) for a, b, c in (l.split() for l in out.splitlines()) if int(b) == pid}


TREE_MEM = re.compile(r"· self ((?:R )?\S+) · desc ((?:R )?\S+) · tree ((?:R )?\S+)")


def tree_detail(screen):
    m = TREE_MEM.search(screen or "")
    return m.groups() if m else None


def fam_lines(screen):
    """(indent, marker, tree mem) of each zqx-fam row, top to bottom."""
    out = []
    for line in map(norm, (screen or "").splitlines()):
        m = re.match(r"^( *)([▾▸ ]) zqx-fam(?: +\d+ +[A-Za-z_][\w.-]*)? +(\S+) +((?:R )?\S+) +\S+\s*$", line)
        if m:
            out.append((len(m.group(1)), m.group(2), m.group(4)))
    return out


def near(a, b, tol):
    return a is not None and b is not None and abs(a - b) <= tol


def tree_mem_checks():
    """Tree memory with a controlled family: root 40M with A (10M, child G 60M) and B
    (30M). List order by self (B before A); tree order by tree memory (A before B)."""
    fam = build_fam()
    pre = f"'{fam}' '40[10[60],30]' & echo $! > '{OUT}/fam.pid'\n"
    pfx = start(100, 40, "treemem", pre=pre)
    pids = []
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        root = read(OUT + "/fam.pid")
        end = time.monotonic() + 4
        while time.monotonic() < end and not (len(k := kids_of(root)) == 2 and all(v > 5000 for v in k.values())):
            time.sleep(0.1)
        kids = kids_of(root)
        a = min(kids, key=kids.get)
        b = max(kids, key=kids.get)
        g = child_of(a)
        pids = [root, a, b, g]
        time.sleep(1.5)  # every member read at least once

        selfs = {}
        keys("t")
        for pid in (g, a, b, root):
            s = goto_pid(pid)
            td = tree_detail(s)
            selfs[pid] = to_bytes(td[0]) if td else None
        s = cap()
        save("treemem-root", s)
        td = tree_detail(s)
        mib = 1 << 20
        self_r, desc_r, tree_r = (to_bytes(x) for x in td) if td else (None, None, None)
        record("treemem: root detail self, desc, tree", td is not None, str(td))
        record("treemem: tree = self + desc (1 MiB rounding)", near(tree_r, (self_r or 0) + (desc_r or 0), 2 * mib), str(td))
        want_desc = sum(selfs[p] for p in (a, b, g)) if all(selfs.get(p) for p in (a, b, g)) else None
        record("treemem: desc = sum of the 3 descendants' self (each once, grandchild too)", near(desc_r, want_desc, 3 * mib), f"{desc_r and desc_r / mib:.0f}M vs {want_desc and want_desc / mib:.0f}M")
        record("treemem: tree holds the touched 140 MiB", tree_r is not None and tree_r >= 140 * mib, str(td))
        lines = fam_lines(s)
        record("treemem: root row TREE MEM cell = detail tree", lines and lines[0][2] == td[2], str(lines[:1]))
        record("treemem: siblings by tree memory: A (10M + 60M child) before B (30M)", len(lines) >= 3 and lines[1][1] in "▾▸" and lines[2][1] == " "
               or len(lines) >= 4 and lines[1][1] in "▾▸" and lines[3][1] == " ", str(lines))

        keys("h")  # collapse the root: its cell keeps the whole tree
        s = wait_for(lambda s: (l := fam_lines(s)) and l[0][1] == "▸" and len(l) == 1)
        record("treemem: collapsed root keeps the same TREE MEM", s is not None and near(to_bytes(fam_lines(s)[0][2]), tree_r, 2 * mib), str(fam_lines(s)))
        keys("l")
        wait_for(lambda s: (l := fam_lines(s)) and l[0][1] == "▾")

        os.kill(a, 15)  # A exits; G is reparented to launchd
        s = wait_for(lambda s: (td := tree_detail(s)) is not None and (d := detail(s)) is not None and d[2] == 1, timeout=4)
        save("treemem-after-exit", s if s is not None else cap())
        td = tree_detail(s)
        record("treemem: after A exits, root tree = self + B only (G reparented)", td is not None and near(to_bytes(td[2]), selfs[root] + selfs[b], 3 * mib), f"{td} want {(selfs[root] + selfs[b]) / mib:.0f}M")
        out = subprocess.run(["ps", "-o", "ppid=", "-p", str(g)], capture_output=True, text=True).stdout.strip()
        record("treemem: G now has ppid 1", out == "1", out)

        # Mixed and partial coverage: everything is under kernel_task (PID 0, unreadable).
        resize(140, 40)  # its detail line is long
        s = goto_pid(0)
        s = wait_for(lambda s: "via ps, not added" in s and "unread" in s, timeout=12)
        save("treemem-kernel", s if s is not None else cap())
        r = row(s, "kernel_task")
        record("treemem: kernel_task: self '-', tree ≥ footprint, RSS apart, unread counted", s is not None and tree_detail(s)[0] == "-" and tree_detail(s)[2].startswith("≥") and r is not None and r[2].startswith("≥"), str(tree_detail(s)))

        keys("t")  # back to the list: memory per process again
        s = wait_for(lambda s: "t tree" in s)
        record("treemem: list shows MEM per process, no tree detail", s is not None and re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +MEM ↓ +UP", s) is not None and tree_detail(s) is None)
        keys("q")
        exited(pfx)
    finally:
        for pid in pids:
            try:
                os.kill(pid, 15)
            except ProcessLookupError:
                pass


END_C = r"""
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
// zqx-end MODE LOG: "term" exits on SIGTERM, "stubborn" ignores it; both log it.
static int fd;
static int stubborn;
static void on_term(int s) {
    (void)s;
    if (stubborn) { write(fd, "TERM-ignored\n", 13); return; }
    write(fd, "TERM\n", 5);
    _exit(0);
}
int main(int argc, char **argv) {
    stubborn = strcmp(argv[1], "stubborn") == 0;
    fd = open(argv[2], O_WRONLY | O_CREAT | O_APPEND, 0644);
    signal(SIGTERM, on_term);
    for (;;) pause();
}
"""

APP_M = r"""
#import <AppKit/AppKit.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
// A disposable test app: ZqxQuit MODE LOG. Logs a quit request; "refuse" cancels it
// (like a document that is not saved), "ok" quits. SIGTERM is logged too, so the test
// can tell a normal Quit from a signal.
static int logfd = -1;
static void on_term(int s) { (void)s; write(logfd, "SIGTERM\n", 8); _exit(0); }
@interface D : NSObject <NSApplicationDelegate>
@property BOOL refuse;
@end
@implementation D
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a {
    dprintf(logfd, "quit-request\n");
    return self.refuse ? NSTerminateCancel : NSTerminateNow;
}
@end
int main(int argc, char **argv) {
    @autoreleasepool {
        logfd = open(argv[2], O_WRONLY | O_CREAT | O_APPEND, 0644);
        signal(SIGTERM, on_term);
        dprintf(logfd, "start %d\n", getpid());
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        D *d = [D new];
        d.refuse = strcmp(argv[1], "refuse") == 0;
        app.delegate = d;
        [app run];
    }
}
"""

APP_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ZqxQuit</string>
<key>CFBundleIdentifier</key><string>dev.example.zqx-quit-test</string>
<key>CFBundleName</key><string>ZqxQuit</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
"""
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def build_end():
    d = os.path.join(OUT, "kids")
    os.makedirs(d, exist_ok=True)
    src = os.path.join(d, "end.c")
    with open(src, "w") as f:
        f.write(END_C)
    subprocess.run(["cc", "-o", os.path.join(d, "zqx-end"), src], check=True)
    return os.path.join(d, "zqx-end")


def build_app():
    app = os.path.join(OUT, "ZqxQuit.app")
    os.makedirs(os.path.join(app, "Contents", "MacOS"), exist_ok=True)
    with open(os.path.join(app, "Contents", "Info.plist"), "w") as f:
        f.write(APP_PLIST)
    src = os.path.join(OUT, "app.m")
    with open(src, "w") as f:
        f.write(APP_M)
    subprocess.run(["cc", "-fobjc-arc", "-framework", "AppKit", "-o", os.path.join(app, "Contents", "MacOS", "ZqxQuit"), src], check=True)
    return app


def launch_app(app, mode):
    """Starts a new instance in the background (-g: it does not take focus); its PID."""
    log = os.path.join(OUT, f"app-{mode}-{time.monotonic_ns()}.log")
    subprocess.run(["open", "-g", "-n", app, "--args", mode, log], check=True)
    end = time.monotonic() + 10
    while time.monotonic() < end:
        if os.path.exists(log):
            with open(log) as f:
                m = re.search(r"start (\d+)", f.read())
            if m:
                return int(m.group(1)), log
        time.sleep(0.1)
    raise RuntimeError("test app did not start")


def text(path):
    try:
        with open(path) as f:
            return f.read()
    except FileNotFoundError:
        return ""


def running(pid):
    """Alive and not a zombie."""
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return out != "" and not out.startswith("Z")


def footer(s):
    lines = (s or "").splitlines()
    return lines[-1] if lines else ""


def end_prompt(pid):
    return lambda s: re.search(rf'\(pid {pid}\)\? .*y/N', footer(s)) is not None


def end_checks():
    """K: only disposable processes and a disposable app get a signal or a quit request.
    Refusal checks press K on real processes but never confirm."""
    end_bin = build_end()
    fam = build_fam()
    app = build_app()
    pids, apps = [], []
    logs = {m: os.path.join(OUT, f"end-{m}.log") for m in ("term", "stubborn")}
    pre = (f"'{end_bin}' term '{logs['term']}' & echo $! > '{OUT}/end.term'\n"
           f"'{end_bin}' stubborn '{logs['stubborn']}' & echo $! > '{OUT}/end.stubborn'\n"
           f"'{end_bin}' term /dev/null & echo $! > '{OUT}/end.gone'\n"
           f"'{fam}' '5[5,5]' & echo $! > '{OUT}/end.fam'\n")
    pfx = start(120, 30, "end", pre=pre)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        term, stub, gone, famp = (read(f"{OUT}/end.{n}") for n in ("term", "stubborn", "gone", "fam"))
        pids += [term, stub, gone, famp]
        me, runner = read(pfx + ".pid"), read(pfx + ".ppid")
        record("end: footer hints K end process", "K end process" in footer(cap()), footer(cap()))

        # Graceful, CLI: cancel three ways, then SIGTERM.
        goto_pid(term)
        keys("K")
        s = wait_for(end_prompt(term), timeout=3)
        record("end: K on a CLI process: SIGTERM prompt with name and PID, y/N", s is not None and f'Send SIGTERM to "zqx-end" (pid {term})? y/N' in footer(s), footer(cap()))
        for key, label in (("n", "n"), ("Enter", "enter (default is no)"), ("q", "q (cancels, does not quit zmon)")):
            if key != "n":
                keys("K")
                wait_for(end_prompt(term), timeout=3)
            keys(key)
            s = wait_for(lambda s: "cancelled: nothing sent" in footer(s), timeout=2)
            record(f"end: {label} cancels, nothing sent", s is not None and running(term) and text(logs["term"]) == "" and not os.path.exists(pfx + ".exit"))
        keys("K")
        wait_for(end_prompt(term), timeout=3)
        keys("y")
        s = wait_for(lambda s: f'"zqx-end" (pid {term}) has exited' in footer(s), timeout=4)
        record("end: y sends SIGTERM, footer reports the exit", s is not None and text(logs["term"]) == "TERM\n" and not running(term), text(logs["term"]))

        # A process that ignores SIGTERM: nothing escalates; force quit is explicit.
        goto_pid(stub)
        keys("K")
        wait_for(end_prompt(stub), timeout=3)
        keys("y")
        s = wait_for(lambda s: "SIGTERM sent to" in footer(s), timeout=3)
        time.sleep(6.5)
        record("end: SIGTERM ignored, still running 6.5 s later (no auto force)", s is not None and running(stub) and text(logs["stubborn"]) == "TERM-ignored\n", text(logs["stubborn"]))
        keys("K")
        s = wait_for(lambda s: f'(pid {stub}) still running (SIGTERM sent' in footer(s) and "f force quit" in footer(s), timeout=2)
        record("end: K again offers force quit as its own choice", s is not None, footer(cap()))
        keys("x")
        s = wait_for(lambda s: "cancelled" in footer(s), timeout=2)
        record("end: other key at the choice cancels", s is not None and running(stub))
        keys("K")
        wait_for(lambda s: "f force quit" in footer(s), timeout=2)
        keys("r")
        s = wait_for(end_prompt(stub), timeout=2)
        record("end: r at the choice asks for SIGTERM again (a y/N prompt)", s is not None and "Send SIGTERM to" in footer(s), footer(cap()))
        keys("n")
        wait_for(lambda s: "cancelled" in footer(s), timeout=2)
        keys("K")
        wait_for(lambda s: "f force quit" in footer(s), timeout=2)
        keys("f")
        s = wait_for(lambda s: f'FORCE QUIT "zqx-end" (pid {stub})? Unsaved data will be lost. y/N' in footer(s), timeout=2)
        record("end: f asks a separate force confirmation with the data warning", s is not None, footer(cap()))
        keys("n")
        s = wait_for(lambda s: "cancelled" in footer(s), timeout=2)
        record("end: n at the force confirmation cancels", s is not None and running(stub))
        keys("K")
        wait_for(lambda s: "f force quit" in footer(s), timeout=2)
        keys("f")
        wait_for(lambda s: "FORCE QUIT" in footer(s), timeout=2)
        keys("y")
        s = wait_for(lambda s: f'(pid {stub}) was force quit' in footer(s), timeout=4)
        record("end: f then y force quits (SIGKILL)", s is not None and not running(stub))

        # The target exits while the prompt is open.
        goto_pid(gone)
        keys("K")
        wait_for(end_prompt(gone), timeout=3)
        os.kill(gone, 9)
        s = wait_for(lambda s: f'(pid {gone}) has exited' in footer(s), timeout=3)
        keys("y")  # no prompt any more: y is not a command
        time.sleep(0.3)
        record("end: target exits during the prompt: prompt closes, y does nothing", s is not None and "y/N" not in footer(cap()), footer(cap()))

        # Tree: K on a parent signals that PID only, not its children.
        kids = list(kids_of(famp))
        pids += kids
        keys("t")
        goto_pid(famp)
        keys("K")
        s = wait_for(end_prompt(famp), timeout=3)
        record("end: tree parent: prompt says only this process, not its 2 children", s is not None and "only this process, not its 2 children" in footer(s), footer(cap()))
        keys("y")
        s = wait_for(lambda s: f'(pid {famp}) has exited' in footer(s), timeout=4)
        record("end: parent ended, its 2 children still run", s is not None and len(kids) == 2 and all(running(k) for k in kids), str([running(k) for k in kids]))
        keys("t")

        # Refusals: K on real processes, never confirmed.
        def refusal(pid, want, label):
            goto_pid(pid)
            keys("K")
            s = wait_for(lambda s: footer(s).startswith("refused:") or "y/N" in footer(s), timeout=3)
            f = footer(s)
            if "y/N" in f:
                keys("Escape")  # a bug: it was not refused; cancel without confirming
            record(f"end: refused: {label}", s is not None and f.startswith(f"refused: ") and f"(pid {pid}): {want}" in f, f)
        refusal(1, "system process", "launchd (PID 1)")
        refusal(me, "that is zmon itself", "zmon itself")
        refusal(runner, "zmon runs inside it", "zmon's shell (an ancestor)")
        ws = subprocess.run(["pgrep", "-x", "WindowServer"], capture_output=True, text=True).stdout.split()
        if ws:
            refusal(int(ws[0]), "another user's process", "WindowServer (another user)")
        mine_sys = subprocess.run(["pgrep", "-U", str(os.getuid()), "-x", "cfprefsd"], capture_output=True, text=True).stdout.split()
        if mine_sys:
            refusal(int(mine_sys[0]), "macOS system process", "our own cfprefsd (/usr/sbin)")
        goto_pid(0)
        keys("K")
        s = wait_for(lambda s: footer(s).startswith("refused:") or "y/N" in footer(s), timeout=3)
        if "y/N" in footer(s):
            keys("Escape")
        record("end: refused: kernel_task (PID 0)", s is not None and footer(s).startswith("refused:") and "(pid 0)" in footer(s), footer(s))

        # Search: K is text; group rows never act.
        keys("/")
        type_text("zqxK")
        s = wait_for(lambda s: (p := prompt(s)) is not None and p[0] == "zqxK", timeout=2)
        record("end: K typed in search is query text", s is not None and "y/N" not in cap())
        keys("Escape")
        wait_for(lambda s: prompt(s) is None)

        # Apps: a normal Quit, never SIGTERM; force quit only after it is declined.
        apid, alog = launch_app(app, "ok")
        apps.append(apid)
        goto_pid(apid)
        keys("K")
        s = wait_for(end_prompt(apid), timeout=4)
        record("end: K on an app: Quit app prompt, not SIGTERM", s is not None and f'Quit app "ZqxQuit" (pid {apid})? It may ask to save. y/N' in footer(s), footer(cap()))
        keys("y")
        s = wait_for(lambda s: f'(pid {apid}) has exited' in footer(s), timeout=6)
        record("end: y asks the app to quit; it quits; no SIGTERM", s is not None and "quit-request" in text(alog) and "SIGTERM" not in text(alog) and not running(apid), text(alog))
        rpid, rlog = launch_app(app, "refuse")
        apps.append(rpid)
        goto_pid(rpid)
        keys("K")
        wait_for(end_prompt(rpid), timeout=4)
        keys("y")
        s = wait_for(lambda s: "quit requested:" in footer(s), timeout=6)
        time.sleep(3)
        record("end: an app that declines the quit keeps running, no force", s is not None and "quit-request" in text(rlog) and running(rpid), text(rlog))
        keys("K")
        s = wait_for(lambda s: f'(pid {rpid}) still running (quit asked' in footer(s), timeout=2)
        record("end: K again on the app offers force quit", s is not None, footer(cap()))
        keys("f")
        wait_for(lambda s: "FORCE QUIT" in footer(s), timeout=2)
        keys("y")
        s = wait_for(lambda s: f'(pid {rpid}) was force quit' in footer(s), timeout=4)
        record("end: force quit ends the app (no SIGTERM first)", s is not None and not running(rpid) and "SIGTERM" not in text(rlog), text(rlog))

        helpers = subprocess.run(["pgrep", "-f", "zmon --app-helper"], capture_output=True, text=True).stdout.split()
        record("end: no helper left running", helpers == [], str(helpers))
        keys("q")
        code, same = exited(pfx)
        record("end: q exits 0, termios restored", code == "0" and same, f"exit={code}")
    finally:
        for pid in pids + apps:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass
        subprocess.run([LSREGISTER, "-u", app], capture_output=True)


def demo_end_check():
    pfx = start(100, 30, "end-demo", args=DEMO)
    s = wait_for("1H CHANGE")
    before = footer(s)
    keys("K")
    time.sleep(0.4)
    record("end: K does nothing in --demo", footer(cap()) == before and "y/N" not in cap(), footer(cap()))
    keys("q")
    exited(pfx)


def ps_user(pid):
    return subprocess.run(["ps", "-o", "user=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()


def column_checks():
    """PID and USER columns: values against ps, and which widths keep them."""
    pfx = start(100, 30, "cols", kid=True)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        kid = read(pfx + ".kid")
        lines, _ = cap_marked()
        h, rows = list_rows(lines)
        record("cols: 100 cols list header has PID and USER", h is not None and re.search(r"PROCESS +PID +USER +CPU% +MEM ↓ +UP", lines[h]) is not None, lines[h] if h is not None else "")
        bad = [r for r in rows if r[3] is not None and ps_user(r[3]) and ps_user(r[3])[:8] != r[4]]
        record("cols: every visible row's USER matches ps (first 8 characters)", rows and not bad, f"{len(rows)} rows, mismatches {[(r[3], r[4]) for r in bad][:3]}")
        goto_pid(kid)
        _, rows = list_rows(cap_marked()[0])
        me = [r for r in rows if r[3] == kid]
        record("cols: our child: PID and our user", me and me[0][4] == ps_user(kid)[:8], str(me[:1] and me[0][3:]))
        s = goto_pid(1)
        _, rows = list_rows(cap_marked()[0])
        ld = [r for r in rows if r[3] == 1]
        record("cols: launchd (PID 1) is root", ld and ld[0][4] == "root" and "· user root" in (detail(s) or ("",) * 5)[4], str(ld[:1] and ld[0][3:]))
        ws = subprocess.run(["pgrep", "-x", "WindowServer"], capture_output=True, text=True).stdout.split()
        if ws:
            goto_pid(int(ws[0]))
            _, rows = list_rows(cap_marked()[0])
            w = [r for r in rows if r[3] == int(ws[0])]
            record("cols: WindowServer shows its system user", w and w[0][4] == ps_user(int(ws[0]))[:8] and w[0][4] != ps_user(kid)[:8], str(w[:1] and w[0][3:]))
        for wd, want_pid, want_user in ((60, True, True), (40, True, False), (30, True, False), (24, False, False)):
            resize(wd, 30)
            s = wait_for(lambda s: (hl := next((l for l in s.splitlines() if l.startswith(" PROCESS")), None)) is not None and len(hl) <= wd
                         and (" PID" in hl) == want_pid and (" USER" in hl) == want_user, timeout=2)
            hl = next((l for l in (s or cap()).splitlines() if l.startswith(" PROCESS")), "")
            record(f"cols: {wd} cols: PID {'kept' if want_pid else 'dropped'}, USER {'kept' if want_user else 'dropped'}", s is not None, hl)
        resize(60, 30)
        keys("t")
        s = wait_for(lambda s: re.search(r"PROCESS +PID +USER +CPU% +TREE(?: MEM)? ↓", s) is not None, timeout=2)
        record("cols: tree at 60 cols keeps PID and USER", s is not None, next((l for l in cap().splitlines() if l.startswith(" PROCESS")), ""))
        keys("q")
        exited(pfx)
    finally:
        try:
            os.kill(read(pfx + ".kid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass


INSP_C = r"""
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
static void *idle(void *a) { (void)a; for (;;) pause(); }
// zqx-insp MODE DIR [ARGS...]. normal: 2 extra idle threads (3 in all), about 0.3 s of
// CPU at start, cwd DIR/zqx-cwd, zqx-known.txt open rw and
// zqx-io.bin open w; SIGUSR1 closes zqx-known.txt and opens zqx-second.txt; SIGUSR2
// writes 4 MiB to zqx-io.bin and syncs it. empty: no open files. many: 1100 open fds.
static volatile sig_atomic_t u1, u2;
static void h1(int s) { (void)s; u1 = 1; }
static void h2(int s) { (void)s; u2 = 1; }
static char buf[1 << 20];
int main(int argc, char **argv) {
    const char *mode = argv[1], *dir = argv[2];
    char p[4096];
    if (!strcmp(mode, "empty")) {
        for (int fd = 0; fd < 1024; fd++) close(fd);
        for (;;) pause();
    }
    if (!strcmp(mode, "many")) {
        struct rlimit r = {4096, 4096};
        setrlimit(RLIMIT_NOFILE, &r);
        for (int i = 0; i < 1100; i++) open("/dev/null", O_RDONLY);
        for (;;) pause();
    }
    snprintf(p, sizeof p, "%s/zqx-cwd", dir);
    chdir(p);
    snprintf(p, sizeof p, "%s/zqx-known.txt", dir);
    int known = open(p, O_RDWR | O_CREAT, 0644);
    snprintf(p, sizeof p, "%s/zqx-io.bin", dir);
    int io = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    pthread_t t;
    pthread_create(&t, 0, idle, 0);
    pthread_create(&t, 0, idle, 0);
    volatile unsigned long x = 0;
    while (clock() < CLOCKS_PER_SEC * 3 / 10) x++;
    snprintf(p, sizeof p, "%s/ready", dir);
    close(open(p, O_WRONLY | O_CREAT, 0644));
    signal(SIGUSR1, h1);
    signal(SIGUSR2, h2);
    for (;;) {
        pause();
        if (u1) {
            u1 = 0;
            close(known);
            snprintf(p, sizeof p, "%s/zqx-second.txt", dir);
            open(p, O_RDONLY | O_CREAT, 0644);
        }
        if (u2) {
            u2 = 0;
            memset(buf, 7, sizeof buf);
            for (int i = 0; i < 4; i++) write(io, buf, sizeof buf);
            fsync(io);
        }
    }
}
"""


def build_insp():
    d = os.path.join(OUT, "kids")
    os.makedirs(d, exist_ok=True)
    src = os.path.join(d, "insp.c")
    with open(src, "w") as f:
        f.write(INSP_C)
    subprocess.run(["cc", "-o", os.path.join(d, "zqx-insp"), src], check=True)
    return os.path.join(d, "zqx-insp")


TABS = re.compile(r"^── (esc )?Details ─ (f )?Files( \d+)? ─ (n )?Network( \d+)?")
TITLE_RIGHT = re.compile(r"(snapshot \d+s ago|\d+s ago|reading \d+s\.\.\.|reading\.\.\.|waiting for an earlier read \(\d+s\))\s*$")


def insp(s):
    """The inspector on a screen: view, counts, title parts, header, body, footer; or None."""
    lines = (s or "").splitlines()
    ti = next((i for i, l in enumerate(lines) if TABS.match(l)), None)
    if ti is None:
        return None
    m = TABS.match(lines[ti])
    view = "details" if m.group(1) is None else "files" if m.group(2) is None else "network"
    has_hdr = ti >= 4 and re.search(r"  pid \d+", lines[ti - 4]) is not None
    hi = ti - 4 if has_hdr else ti - 1
    title = lines[hi] if hi >= 0 else ""
    tm = re.match(r"^(.*?)  pid (\d+)", title)
    rm = TITLE_RIGHT.search(title)
    body = lines[ti + 1:-1]
    if body:  # the "↓ N more" mark sits at the right end of the last body row
        body[-1] = re.sub(r" [↓v] \d+ more\s*$", "", body[-1])
    return {
        "view": view, "files": int(m.group(3)) if m.group(3) else None, "net": int(m.group(5)) if m.group(5) else None,
        "title": title, "name": tm.group(1) if tm else None, "pid": int(tm.group(2)) if tm else None,
        "right": rm.group(1) if rm else "", "exited": "exited ·" in title,
        "header": lines[hi + 1:ti] if has_hdr else [], "tabs": lines[ti], "tabs_y": ti, "body": body,
        "footer": lines[-1] if lines else "", "more": re.search(r"[↓v] (\d+) more", lines[-2] if len(lines) > 1 else ""),
    }


def insp_title(s):
    i = insp(s)
    return i["title"] if i else None


def header_fields(i, cols):
    """{label: value} from the 3 header rows, by column (B1: id, live, and from 80 cols snapshot)."""
    out = {}
    id_w = min(42, cols - 14)
    for l in i["header"]:
        l = l.ljust(cols)
        for a, b in ((0, id_w - 1), (id_w, id_w + 14), (id_w + 14, id_w + 38)):
            m = re.match(r"^\s*([a-z]+)  (.*?)\s*$", l[a:b])
            if m:
                out[m.group(1)] = m.group(2)
    return out


def d_args(i):
    """[(index, text)] of the COMMAND rows (continuation rows of a wrapped argument join)."""
    out, on = [], False
    for l in i["body"]:
        if l.startswith("COMMAND"):
            on = True
            continue
        if not on:
            continue
        if l.strip() == "":
            break
        if len(l) > 4 and l[:3].strip().isdigit() and l[3] == " ":
            out.append([int(l[:3]), l[4:].rstrip()])
        elif out and l.startswith("    ") and not l.strip().startswith("showing"):
            out[-1][1] += l[4:].rstrip()
    return [tuple(a) for a in out]


def d_field(i, label):
    for l in i["body"]:
        if l.startswith(label + " "):
            return l[len(label) + 1:].strip()
    return None


def d_path(i):
    body = i["body"]
    k = next((n for n, l in enumerate(body) if l == "PATH"), None)
    if k is None:
        return None
    parts = []
    for l in body[k + 1:]:
        if not l.startswith("    "):
            break
        parts.append(l[4:].rstrip())
    return "".join(parts)


FD_TYPES = ("file", "socket", "pipe", "kqueue", "other", "shm", "sem", "fsevt", "chan", "nexus", "netpol")


def file_rows(i):
    """(fd, mode, type, name) rows under "  FD MODE TYPE   NAME" (17-column lead)."""
    if not i:
        return []
    out, on = [], False
    for l in i["body"]:
        if l.startswith("  FD MODE TYPE"):
            on = True
            continue
        if not on:
            continue
        if l[:4].strip().isdigit() and l[10:17].strip() in FD_TYPES:
            out.append([int(l[:4]), l[5:9].strip(), l[10:17].strip(), l[17:].rstrip()])
        elif out and l.startswith(" " * 17) and l.strip():
            out[-1][3] += l[17:].rstrip()
    return [tuple(r) for r in out]


def net_rows(i):
    """{fd: (proto, state, local, far)} from the network table (wide: with an FD column)."""
    out, on = {}, False
    if not i:
        return out
    for l in i["body"]:
        if l.startswith("PROTO"):
            on = True
            wide = " FD " in l
            continue
        if not on or not l.strip():
            continue
        if wide:
            m = re.match(r"^(\S+) +fd(\d+) +(\S+) +(\S+) +(.*?)\s*$", l)
            if m:
                out[int(m.group(2))] = (m.group(1), m.group(3), m.group(4), m.group(5))
        else:
            m = re.match(r"^(\S+) +(\S+) +(\S+) +(.*?)\s*$", l)
            if m:
                out[len(out)] = (m.group(1), m.group(2), m.group(3), m.group(4))
    return out


SGR_RE = re.compile(r"\x1b\[([0-9;]*)m")


def styled(raw):
    """Screen rows as lists of (char, attrs): attrs is a frozenset of 'bold', 'dim',
    'rev', 'fg<N>' (8 colors), 'fg:<N>' and 'bg:<N>' (256 colors), following tmux's SGR
    output across rows."""
    st = set()
    rows = []
    for line in raw.splitlines():
        row, pos = [], 0
        for m in SGR_RE.finditer(line):
            for ch in line[pos:m.start()]:
                row.append((ch, frozenset(st)))
            codes = [int(x) if x else 0 for x in m.group(1).split(";")] if m.group(1) else [0]
            k = 0
            while k < len(codes):
                c = codes[k]
                if c == 0:
                    st = set()
                elif c == 1:
                    st.add("bold")
                elif c == 2:
                    st.add("dim")
                elif c == 7:
                    st.add("rev")
                elif c == 22:
                    st -= {"bold", "dim"}
                elif c == 27:
                    st.discard("rev")
                elif 30 <= c <= 37:
                    st = {a for a in st if not a.startswith("fg")} | {f"fg{c}"}
                elif c == 39:
                    st = {a for a in st if not a.startswith("fg")}
                elif c in (38, 48) and k + 2 < len(codes) and codes[k + 1] == 5:
                    kind = "fg" if c == 38 else "bg"
                    st = {a for a in st if not a.startswith(kind)} | {f"{kind}:{codes[k + 2]}"}
                    k += 2
                elif 40 <= c <= 47:
                    st = {a for a in st if not a.startswith("bg")} | {f"bg{c}"}
                elif c == 49:
                    st = {a for a in st if not a.startswith("bg")}
                k += 1
            pos = m.end()
        for ch in line[pos:]:
            row.append((ch, frozenset(st)))
        rows.append(row)
    return rows


def attrs_at(rows, y, x0, x1):
    """The set of attrs shared by the non-space cells in row y, columns [x0, x1)."""
    cells = [a for ch, a in rows[y][x0:x1] if ch != " "]
    if not cells:
        return None
    common = set(cells[0])
    for a in cells[1:]:
        common &= a
    return common


def inspector_checks():
    """i, f, n, and w, on disposable processes only (no real process's details are saved)."""
    fx = build_insp()
    d = os.path.join(OUT, "insp")
    os.makedirs(os.path.join(d, "zqx-cwd"), exist_ok=True)
    long = "zqx-" + "L" * 1500
    pre = (f"ZQX_SECRET=zqx-env-value '{fx}' normal '{d}' 'zqx two words' \"$(printf '\\033[31mzqx-red')\" '{long}' & echo $! > '{OUT}/insp.normal'\n"
           f"'{fx}' normal '{d}' & echo $! > '{OUT}/insp.doomed'\n"
           f"'{fx}' empty '{d}' & echo $! > '{OUT}/insp.empty'\n"
           f"'{fx}' many '{d}' & echo $! > '{OUT}/insp.many'\n"
           f"'{fx}' args '{d}' {' '.join(['zqx-a'] * 80)} & echo $! > '{OUT}/insp.args'\n")
    pfx = start(104, 40, "insp", env="-u NO_COLOR LANG=en_US.UTF-8", pre=pre)
    pids = []
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        normal, doomed, empty, many, args = (read(f"{OUT}/insp.{n}") for n in ("normal", "doomed", "empty", "many", "args"))
        pids = [normal, doomed, empty, many, args]
        runner = read(pfx + ".ppid")
        end = time.monotonic() + 5
        while time.monotonic() < end and not os.path.exists(os.path.join(d, "ready")):
            time.sleep(0.05)  # the fixture has its threads, CPU time, cwd, and files
        goto_pid(normal)
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == normal and "snapshot" in i["right"] and d_args(i) and header_fields(i, 104).get("cpu") != "-", timeout=4)
        save("insp-details-104", s)
        i = insp(s)
        record("insp: i opens Details: name, PID, snapshot age, tabs", i is not None and i["view"] == "details" and i["name"] == "zqx-insp" and re.fullmatch(r"snapshot \d+s ago", i["right"]) is not None, i and i["title"])
        a = dict(d_args(i))
        record("insp: arguments one per row, spaces kept", a.get(1) == "normal" and a.get(3) == "zqx two words", str(a.get(3)))
        record("insp: control characters shown as '?', not sent to the terminal", a.get(4) == "?[31mzqx-red", repr(a.get(4)))
        record("insp: COMMAND counts the arguments", "COMMAND  6 args, as typed" in i["body"], "")
        record("insp: a 1,504-character argument is cut to the row with its length", re.fullmatch(r"zqx-L+…  1504 ch", a.get(5) or "") is not None and len(i["body"][[n for n, l in enumerate(i["body"]) if l.startswith("  5 ")][0]]) <= 104, (a.get(5) or "")[-12:])
        record("insp: PATH is the fixture", (d_path(i) or "").endswith("/kids/zqx-insp"), "")
        record("insp: CWD", (d_field(i, "CWD") or "").endswith("/insp/zqx-cwd"), "")
        record("insp: THREADS 3, 1 or 0 running", re.fullmatch(r"3  [01] running now", d_field(i, "THREADS") or "") is not None, d_field(i, "THREADS"))
        m = re.match(r"TIME (\d+)\.(\d\d) s  user [\d.]+ s · system [\d.]+ s", d_field(i, "CPU") or "")
        ps_t = subprocess.run(["ps", "-o", "time=", "-p", str(normal)], capture_output=True, text=True).stdout.strip()
        pm = re.fullmatch(r"(\d+):(\d+)\.(\d+)", ps_t)
        shown = int(m.group(1)) + int(m.group(2)) / 100 if m else None
        want = int(pm.group(1)) * 60 + int(pm.group(2)) + int(pm.group(3)) / 100 if pm else None
        record("insp: CPU TIME = user + system, about 0.3 s, matches ps", shown is not None and want is not None and shown >= 0.25 and abs(shown - want) <= 0.06, f"{d_field(i, 'CPU')} vs ps {ps_t}")
        h = header_fields(i, 104)
        record("insp: header: cwd, parent, user (you)", h.get("cwd", "").startswith(d.replace(os.environ["HOME"], "~")[:20]) or h.get("cwd", "").endswith("…"), str({k: h.get(k) for k in ("cwd", "parent", "user")}))
        record("insp: header: parent bash with its pid, user is you", h.get("parent") == f"bash  pid {runner}" and (h.get("user") or "").endswith("(you)"), str(h.get("parent")))
        record("insp: header (104 cols): live cpu/mem/up, snapshot threads/cputime", re.fullmatch(r"[\d.]+%", h.get("cpu", "")) is not None and re.fullmatch(r"\d+[KMG]", h.get("mem", "")) is not None
               and re.fullmatch(r"\d+s|\d+m \d\ds", h.get("up", "")) is not None and re.fullmatch(r"3  [01] running", h.get("threads", "")) is not None and h.get("cputime", "").endswith(" s"), str(h))
        raw = tmux("capture-pane", "-e", "-p", "-t", "s")
        record("insp: no raw escape from the argument reaches the screen", "\x1b[31mzqx" not in raw)
        rows = styled(raw)
        hy = i["tabs_y"] - 3
        lab, val = attrs_at(rows, hy, 0, 6), attrs_at(rows, hy + 1, 8, 12)
        record("insp: header labels dim and right-aligned, values bright", rows[hy][0][0] == " " and "dim" in (lab or set()) and val is not None and "dim" not in val, f"{''.join(c for c, _ in rows[hy][:12])!r} {lab} {val}")
        cpu_attrs = attrs_at(rows, hy, 47, 54) or set()
        record("insp: cpu value bold in the CPU chart color", "bold" in cpu_attrs and cpu_attrs & {"fg31", "fg32", "fg33"}, str(cpu_attrs))
        mem_attrs = attrs_at(rows, hy + 1, 47, 54) or set()
        record("insp: mem value bold blue (the MEM chart color)", "bold" in mem_attrs and "fg34" in mem_attrs, str(mem_attrs))
        tabs = i["tabs"]
        x = tabs.index(" Details ")
        record("insp: the current tab is reverse video; the others' keys cyan", "rev" in (attrs_at(rows, i["tabs_y"], x, x + 9) or set())
               and "fg36" in (attrs_at(rows, i["tabs_y"], tabs.index(" f ") + 1, tabs.index(" f ") + 2) or set()), tabs[:40])
        record("insp: footer", i["footer"].startswith("esc back  f files  n network  w wrap long values  r refresh"), i["footer"])

        keys("w")
        s = wait_for(lambda s: (i := insp(s)) is not None and "w cut long values" in i["footer"], timeout=2)
        i = insp(s)
        a = dict(d_args(i))
        record("insp: w wraps long values in full", a.get(5) == "zqx-" + "L" * 1020 + "  [first 1024 bytes]", f"{len(a.get(5) or '')} chars")
        seen = s
        keys("G")
        s = wait_for(lambda s: (i := insp(s)) is not None and d_field(i, "CWD") is not None, timeout=2)
        seen += s or ""
        record("insp: the environment is not shown", "ZQX_SECRET" not in seen and "zqx-env-value" not in seen)
        keys("w", "g")

        keys("m", "c", "t", "K", "/")  # list keys do nothing in the inspector
        time.sleep(0.3)
        s = cap()
        record("insp: m, c, t, K, / do nothing here", insp(s) is not None and insp(s)["view"] == "details" and "y/N" not in s and prompt(s) is None)

        keys("f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and file_rows(i), timeout=2)
        save("insp-files-104", s)
        i = insp(s)
        rows_f = file_rows(i)
        known = [r for r in rows_f if r[3].endswith("/zqx-known.txt")]
        record("insp: f: Files tab; the known file is open rw", known and known[0][1:3] == ("rw", "file"), str(known[:1] and known[0][:3]))
        record("insp: the Files tab counts the open files", i["files"] == len(rows_f) == 5, f"{i['files']} vs {len(rows_f)} rows")
        record("insp: kind bar and legend", set(i["body"][0]) == {"█"} and len(i["body"][0]) == 104 and i["body"][1].strip() == "█ 5 files", i["body"][1])
        record("insp: first snapshot: disk I/O needs r again; open is not in use", "disk I/O r again to measure · whole process · open is not in use" in i["body"], "")
        os.kill(normal, signal.SIGUSR1)
        os.kill(normal, signal.SIGUSR2)
        time.sleep(1.2)
        keys("r")
        s = wait_for(lambda s: any(r[3].endswith("/zqx-second.txt") for r in file_rows(insp(s))), timeout=3)
        save("insp-files-refreshed", s if s is not None else cap())
        rows_f = file_rows(insp(s))
        record("insp: r: the closed file is gone, the new one is open r", s is not None and not any(r[3].endswith("/zqx-known.txt") for r in rows_f)
               and [r[1] for r in rows_f if r[3].endswith("/zqx-second.txt")] == ["r"], "")
        m = re.search(r"wrote ([\d.]+) (B|KiB|MiB|GiB) in \d+ s · whole process", s or "")
        wrote = float(m.group(1)) * {"B": 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30}[m.group(2)] if m else 0
        record("insp: disk I/O since the last snapshot shows the 4 MiB write", wrote >= 4 * (1 << 20) * 0.95, m.group(0) if m else "no I/O line")

        keys("Escape")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "details", timeout=2)
        record("insp: esc in Files goes back to Details; the Files count stays on its tab", s is not None and insp(s)["files"] == 5)
        keys("Escape")
        s = wait_for(lambda s: insp(s) is None and detail(s) is not None, timeout=2)
        record("insp: esc again: the list, same selection", s is not None and detail(s)[0] == normal, str(detail(s) and detail(s)[0]))

        goto_pid(empty)
        keys("i", "f")
        s = wait_for(lambda s: (i := insp(s)) is not None and "no open files" in i["body"], timeout=2)
        record("insp: no open files: 'no open files', Files 0", s is not None and insp(s)["files"] == 0, "")
        keys("q")
        goto_pid(many)
        t0 = time.monotonic()
        keys("i", "f")
        s = wait_for(lambda s: "more are not listed" in s, timeout=3)
        dt = time.monotonic() - t0
        record("insp: 1,100 open fds: first 1024 listed, the rest flagged", s is not None and insp(s)["files"] == 1024 and insp(s)["more"] is not None, f"{dt:.2f} s key to screen")
        keys("q")
        goto_pid(args)
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and "COMMAND  83 args, as typed" in i["body"], timeout=2)
        keys("G")
        s = wait_for(lambda s: "showing 64 of 83 arguments" in s, timeout=2)
        record("insp: 83 arguments: 64 shown, the count given", s is not None)
        keys("q")

        goto_pid(doomed)
        keys("i")
        wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == doomed and d_args(i), timeout=2)
        os.kill(doomed, 9)
        s = wait_for(lambda s: (i := insp(s)) is not None and i["exited"], timeout=3)
        record("insp: the process exits: the title says so, the snapshot stays, live values '-'", s is not None and dict(d_args(insp(s))).get(1) == "normal" and header_fields(insp(s), 104).get("cpu") == "-")
        keys("r")
        s = wait_for(lambda s: (i := insp(s)) is not None and "it has exited; nothing read" in i["body"], timeout=2)
        record("insp: r after the exit: nothing read", s is not None and not d_args(insp(s)))
        keys("f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and "it has exited; nothing read" in i["body"], timeout=2)
        record("insp: f after the exit: nothing read", s is not None)
        keys("q")

        goto_pid(1)  # another user's process: only check the words; the screen is not saved
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == 1 and "snapshot" in i["right"], timeout=2)
        i = insp(s)
        record("insp: another user's process: COMMAND and CWD denied", s is not None and not d_args(i) and "COMMAND  permission denied (another user's process)" in i["body"]
               and (d_field(i, "CWD") or "").startswith("permission denied"), "")
        record("insp: another user's process: threads unavailable (not 0), CPU TIME via ps with its age", (d_field(i, "THREADS") or "").startswith("unavailable: permission denied")
               and re.search(r" via ps, \d+s old · user \+ system", d_field(i, "CPU") or "") is not None, "")
        h = header_fields(i, 104)
        record("insp: another user's process: header threads '-', cputime via ps, user not you", h.get("threads") == "-" and h.get("cputime", "").endswith("via ps") and "(you)" not in h.get("user", ""), "")
        keys("f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and "snapshot" in i["right"], timeout=2)
        record("insp: another user's open files: denied, not 'no open files'", s is not None and "permission denied (another user's process)" in insp(s)["body"] and "no open files" not in s)
        keys("q")

        keys("/")
        type_text("zqxi")
        s = wait_for(lambda s: (p := prompt(s)) is not None and p[0] == "zqxi", timeout=2)
        record("insp: i typed in search is query text", s is not None and insp(s) is None)
        keys("Escape")
        keys("q")
        code, same = exited(pfx)
        record("insp: q exits 0, termios restored", code == "0" and same, f"exit={code}")
    finally:
        for pid in pids:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass


def width_checks():
    """B1 at 104, 72, and 52 columns on the same disposable process: the header columns,
    the tab row, and each body."""
    fx = build_insp()
    d = os.path.join(OUT, "insp-w")
    os.makedirs(os.path.join(d, "zqx-cwd"), exist_ok=True)
    pre = f"'{fx}' normal '{d}' --zqx-flag=one 'zqx two words' & echo $! > '{OUT}/inspw-fx.pid'\n"
    pfx = start(104, 40, "insp-w", pre=pre)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        pid = read(f"{OUT}/inspw-fx.pid")
        wait_file(os.path.join(d, "ready"))
        goto_pid(pid)
        keys("i")
        wait_for(lambda s: (i := insp(s)) is not None and d_args(i), timeout=2)
        def laid_out(s, cols):
            """Drawn at this width (not old rows cut by the resize): the title's right side
            and the header's snapshot column follow the width."""
            i = insp(s)
            if i is None or not d_args(i) or len(i["tabs"]) != cols:
                return False
            wide_ok = i["right"].startswith("snapshot") if cols >= 72 else re.fullmatch(r"\d+s ago", i["right"]) is not None
            snap_ok = ("threads" in i["header"][0]) == (cols >= 80)
            return wide_ok and snap_ok
        for cols in (104, 72, 52):
            resize(cols, 40)
            s = wait_for(lambda s: laid_out(s, cols), timeout=3)
            save(f"insp-details-{cols}", s if s is not None else cap())
            i = insp(s)
            id_w = min(42, cols - 14)
            hdr = [l.ljust(cols) for l in i["header"]]
            labels_ok = [l[:6] for l in hdr] == ["   cwd", "parent", "  user"] and [l[id_w:id_w + 3] for l in hdr] == ["cpu", "mem", " up"]
            snap_ok = ([l[id_w + 14:id_w + 21] for l in hdr[:2]] == ["threads", "cputime"]) if cols >= 80 else all(l[id_w + 14:].strip() == "" for l in hdr)
            record(f"insp {cols}: header columns: id at 0, live at {id_w}, snapshot {'at ' + str(id_w + 14) if cols >= 80 else 'left out'}", labels_ok and snap_ok, " | ".join(l.rstrip() for l in hdr))
            record(f"insp {cols}: values start 2 after the labels; long ones end with …", all(l[6:8] == "  " and l[8] != " " for l in hdr) and all(len(l.rstrip()) <= cols for l in hdr)
                   and (hdr[0][:id_w - 1].rstrip().endswith("…") or len(hdr[0][:id_w - 1].rstrip()) < id_w - 1), "")
            right = "snapshot" if cols >= 72 else ""
            record(f"insp {cols}: title right side {'snapshot Ns ago' if right else 'Ns ago'}", (i["right"].startswith("snapshot") if right else re.fullmatch(r"\d+s ago", i["right"]) is not None), i["right"])
            record(f"insp {cols}: tab row spans the pane", re.match(r"^── Details ─ f Files( \d+)? ─ n Network( \d+)? ─", i["tabs"]) is not None and len(i["tabs"]) == cols and i["tabs"].endswith("─"), i["tabs"][:40])
            a = dict(d_args(i))
            rows_ok = all(len(l) <= cols for l in i["body"])
            record(f"insp {cols}: arguments fit, flags whole", a.get(3) == "--zqx-flag=one" and a.get(4) == "zqx two words" and rows_ok, str(a))
            p = d_path(i)
            record(f"insp {cols}: PATH wraps soft, in full", p is not None and p.endswith("/kids/zqx-insp") and os.path.realpath(p) == os.path.realpath(fx), "")
            keys("f")
            s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and file_rows(i), timeout=2)
            save(f"insp-files-{cols}", s if s is not None else cap())
            i = insp(s)
            fr = file_rows(i)
            names_ok = all(len(r[3]) <= cols - 17 for r in fr) and any("…" in r[3] for r in fr if len(r[3]) == cols - 18) or all(len(r[3]) <= cols - 18 for r in fr)
            record(f"insp {cols}: files: bar is the pane wide, names middle-cut to fit", len(i["body"][0]) == cols and names_ok, str([r[3][-20:] for r in fr][3:5]))
            keys("n")
            s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and "snapshot" in i["right"] or (i := insp(s)) is not None and i["view"] == "network" and re.fullmatch(r"\d+s ago", i["right"]), timeout=2)
            save(f"insp-net-{cols}", s if s is not None else cap())
            i = insp(s)
            record(f"insp {cols}: network: no sockets for this process", i is not None and i["body"][0] == "no sockets" and i["net"] == 0, i and i["body"][0])
            keys("Escape")
            wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "details", timeout=2)
        keys("q")
        keys("q")
        exited(pfx)
    finally:
        try:
            os.kill(read(f"{OUT}/inspw-fx.pid"), 9)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass


NET_C = r"""
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
// zqx-net DIR: loopback only. A TCP listener on 127.0.0.1, a TCP listener on [::1], a
// client connected to the first (and the accepted side), a UDP socket bound to
// 127.0.0.1 with no peer, a UDP socket connected to it, and a unix socket pair. Writes
// "name port" lines to DIR/ports, then DIR/ready. SIGUSR1 closes the TCP client, the
// accepted side, and the connected UDP socket, then writes DIR/closed.
static volatile sig_atomic_t u1;
static void h1(int s) { (void)s; u1 = 1; }
static int port_of(int fd) {
    struct sockaddr_storage a;
    socklen_t n = sizeof a;
    getsockname(fd, (struct sockaddr *)&a, &n);
    return a.ss_family == AF_INET ? ntohs(((struct sockaddr_in *)&a)->sin_port) : ntohs(((struct sockaddr_in6 *)&a)->sin6_port);
}
int main(int argc, char **argv) {
    char p[4096];
    struct sockaddr_in lo = {.sin_len = sizeof lo, .sin_family = AF_INET};
    lo.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int l4 = socket(AF_INET, SOCK_STREAM, 0);
    bind(l4, (struct sockaddr *)&lo, sizeof lo);
    listen(l4, 4);
    struct sockaddr_in6 lo6 = {.sin6_len = sizeof lo6, .sin6_family = AF_INET6, .sin6_addr = IN6ADDR_LOOPBACK_INIT};
    int l6 = socket(AF_INET6, SOCK_STREAM, 0);
    bind(l6, (struct sockaddr *)&lo6, sizeof lo6);
    listen(l6, 4);
    struct sockaddr_in to = lo;
    to.sin_port = htons(port_of(l4));
    int cl = socket(AF_INET, SOCK_STREAM, 0);
    connect(cl, (struct sockaddr *)&to, sizeof to);
    int ac = accept(l4, 0, 0);
    int ub = socket(AF_INET, SOCK_DGRAM, 0);
    bind(ub, (struct sockaddr *)&lo, sizeof lo);
    struct sockaddr_in uto = lo;
    uto.sin_port = htons(port_of(ub));
    int uc = socket(AF_INET, SOCK_DGRAM, 0);
    connect(uc, (struct sockaddr *)&uto, sizeof uto);
    int sp[2];
    socketpair(AF_UNIX, SOCK_STREAM, 0, sp);
    snprintf(p, sizeof p, "%s/ports", argv[1]);
    FILE *f = fopen(p, "w");
    fprintf(f, "l4 %d\nl6 %d\ncl %d\nub %d\nuc %d\n", port_of(l4), port_of(l6), port_of(cl), port_of(ub), port_of(uc));
    fprintf(f, "fd_l4 %d\nfd_l6 %d\nfd_cl %d\nfd_ac %d\nfd_ub %d\nfd_uc %d\n", l4, l6, cl, ac, ub, uc);
    fclose(f);
    snprintf(p, sizeof p, "%s/ready", argv[1]);
    close(open(p, O_WRONLY | O_CREAT, 0644));
    signal(SIGUSR1, h1);
    for (;;) {
        pause();
        if (u1) {
            u1 = 0;
            close(cl);
            close(ac);
            close(uc);
            snprintf(p, sizeof p, "%s/closed", argv[1]);
            close(open(p, O_WRONLY | O_CREAT, 0644));
        }
    }
}
"""


def build_net():
    d = os.path.join(OUT, "kids")
    os.makedirs(d, exist_ok=True)
    src = os.path.join(d, "net.c")
    with open(src, "w") as f:
        f.write(NET_C)
    subprocess.run(["cc", "-o", os.path.join(d, "zqx-net"), src], check=True)
    return os.path.join(d, "zqx-net")


def wait_file(path, timeout=5.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end and not os.path.exists(path):
        time.sleep(0.05)
    return os.path.exists(path)


def net_checks():
    """n in the inspector, on a disposable process with loopback sockets only."""
    fx = build_net()
    d = os.path.join(OUT, "net")
    os.makedirs(d, exist_ok=True)
    pre = f"'{fx}' '{d}' & echo $! > '{OUT}/netfx.pid'\n"
    pfx = start(104, 40, "net", env="-u NO_COLOR LANG=en_US.UTF-8", pre=pre)
    pids = []
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        pid = read(f"{OUT}/netfx.pid")
        pids.append(pid)
        record("net: fixture ready", wait_file(os.path.join(d, "ready")))
        ports = dict(l.split() for l in text(os.path.join(d, "ports")).splitlines())
        P = {k: int(v) for k, v in ports.items()}
        goto_pid(pid)
        keys("i")
        wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "details", timeout=3)
        keys("n")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and "snapshot" in i["right"], timeout=3)
        save("net-104x40", s if s is not None else cap())
        i = insp(s)
        record("net: n opens the Network tab; it counts 6 sockets", i is not None and i["net"] == 6, i and i["tabs"][:50])
        record("net: summary: 2 listening, 2 connected, 2 UDP, 2 unix not listed", i is not None and i["body"][0] == "2 listening   2 connected   2 UDP   2 unix, not listed", i and i["body"][0])
        rows = net_rows(i)
        lo4 = f"127.0.0.1:{P['l4']}"
        record("net: TCP listener on 127.0.0.1, LISTEN, loopback only", rows.get(P["fd_l4"]) == ("tcp4", "LISTEN", lo4, "loopback only"), str(rows.get(P["fd_l4"])))
        record("net: TCP listener on [::1], IPv6, loopback only", rows.get(P["fd_l6"]) == ("tcp6", "LISTEN", f"[::1]:{P['l6']}", "loopback only"), str(rows.get(P["fd_l6"])))
        record("net: client and accepted side ESTABLISHED, numeric, both directions",
               rows.get(P["fd_cl"]) == ("tcp4", "ESTABLISHED", f"127.0.0.1:{P['cl']}", lo4) and rows.get(P["fd_ac"]) == ("tcp4", "ESTABLISHED", lo4, f"127.0.0.1:{P['cl']}"), str([rows.get(P[k]) for k in ("fd_cl", "fd_ac")]))
        record("net: UDP bound: state '-', no peer (not a listener)", rows.get(P["fd_ub"]) == ("udp4", "-", f"127.0.0.1:{P['ub']}", "no peer"), str(rows.get(P["fd_ub"])))
        record("net: connected UDP shows its peer, no TCP state", rows.get(P["fd_uc"]) == ("udp4", "-", f"127.0.0.1:{P['uc']}", f"127.0.0.1:{P['ub']}"), str(rows.get(P["fd_uc"])))
        order = list(rows)
        record("net: order: listening, then connections, then UDP", order == [P["fd_l4"], P["fd_l6"], P["fd_cl"], P["fd_ac"], P["fd_ub"], P["fd_uc"]], str(order))
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        y = next(n for n, l in enumerate(s.splitlines()) if re.match(rf"^tcp4 +fd{P['fd_cl']} ", l))
        lyn = next(n for n, l in enumerate(s.splitlines()) if re.match(rf"^tcp4 +fd{P['fd_l4']} ", l))
        record("net: ESTABLISHED green, LISTEN cyan", "fg32" in (attrs_at(st, y, 13, 24) or set()) and "fg36" in (attrs_at(st, lyn, 13, 19) or set()), "")
        os.kill(pid, signal.SIGUSR1)
        wait_file(os.path.join(d, "closed"))
        keys("r")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["net"] == 3, timeout=3)
        save("net-after-close", s if s is not None else cap())
        rows = net_rows(insp(s))
        record("net: r after closing: connections and connected UDP gone, listeners stay", s is not None and P["fd_cl"] not in rows and P["fd_uc"] not in rows and P["fd_l4"] in rows, str(sorted(rows)))
        keys("Escape")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "details", timeout=2)
        record("net: esc goes back to Details", s is not None)
        keys("q")
        goto_pid(read(pfx + ".ppid"))  # the runner shell: no sockets
        keys("i", "n")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and i["body"] and i["body"][0] in ("no sockets", "no TCP or UDP sockets"), timeout=3)
        record("net: a process without IP sockets says so", s is not None)
        keys("q")
        goto_pid(1)  # only the words are checked; this screen is not saved
        keys("i", "n")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and "snapshot" in i["right"], timeout=3)
        record("net: another user's process: permission denied, not 'no sockets'", s is not None and "permission denied (another user's process)" in insp(s)["body"] and "no sockets" not in insp(s)["body"])
        keys("q")
        resize(52, 30)
        goto_pid(pid)
        keys("i", "n")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and net_rows(i), timeout=3)
        save("net-52x30", s if s is not None else cap())
        i = insp(s)
        rows = list(net_rows(i).values())
        record("net: 52 cols: narrow table (no FD column), listeners first", rows[:2] == [("tcp4", "LISTEN", lo4, "loopback only"), ("tcp6", "LISTEN", f"[::1]:{P['l6']}", "loopback only")]
               and "PROTO STATE       LOCAL           REMOTE / SCOPE" in i["body"] and all(len(l) <= 52 for l in i["body"]), str(rows[:2]))
        keys("q")
        resize(104, 40)
        keys("q")
        code, same = exited(pfx)
        record("net: q exits 0", code == "0" and same, f"exit={code}")
    finally:
        for p in pids:
            try:
                os.kill(p, 9)
            except ProcessLookupError:
                pass


def slow_checks():
    """A read that takes 2.5 s (ZMON_INSPECT_DELAY_MS): the UI keeps working, at most one
    read runs, a stale result is dropped, and q quits at once."""
    fx = build_insp()
    d = os.path.join(OUT, "slow")
    os.makedirs(os.path.join(d, "zqx-cwd"), exist_ok=True)
    pre = (f"'{fx}' normal '{d}' zqx-first & echo $! > '{OUT}/slow.a'\n"
           f"'{fx}' normal '{d}' zqx-second & echo $! > '{OUT}/slow.b'\n")
    pfx = start(100, 40, "slow", env="LANG=en_US.UTF-8 ZMON_INSPECT_DELAY_MS=2500", pre=pre)
    pids = []
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        a, b = read(f"{OUT}/slow.a"), read(f"{OUT}/slow.b")
        pids = [a, b]
        goto_pid(a)
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["right"].startswith("reading"), timeout=1)
        record("slow: i shows 'reading' at once", s is not None, insp_title(s))
        t0 = time.monotonic()
        keys("Escape")
        s = wait_for(lambda s: insp(s) is None and detail(s) is not None, timeout=1)
        record("slow: esc during the read returns to the list at once", s is not None and time.monotonic() - t0 < 0.6, f"{time.monotonic() - t0:.2f} s")
        before = detail(cap())
        keys("j")
        s = wait_for(lambda s: (x := detail(s)) is not None and before is not None and x[0] != before[0], timeout=1)
        record("slow: navigation works while the read runs", s is not None)
        n = threads(pfx)
        record("slow: one worker thread (main + 1)", n == 2, str(n))
        goto_pid(b)
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["right"].startswith("waiting for an earlier read"), timeout=1)
        record("slow: a new read waits for the running one", s is not None, insp_title(s))
        keys("r", "r", "r")  # refresh presses while waiting: still one read at a time
        time.sleep(0.3)
        record("slow: refreshes do not add threads", threads(pfx) == 2, str(threads(pfx)))
        s = wait_for(lambda s: (i := insp(s)) is not None and "snapshot" in i["right"], timeout=8)
        save("slow-done", s if s is not None else cap())
        i = insp(s)
        record("slow: the second process's details arrive; the first (stale) read is dropped", s is not None and i["pid"] == b
               and dict(d_args(i)).get(3) == "zqx-second" and "zqx-first" not in s, insp_title(s))
        time.sleep(0.3)
        record("slow: the worker is gone when idle", threads(pfx) == 1, str(threads(pfx)))
        keys("f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and i["right"].startswith("reading"), timeout=1)
        keys("Escape")
        s2 = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "details" and "snapshot" in i["right"], timeout=1)
        record("slow: esc from a files read shows the details at once", s is not None and s2 is not None)
        keys("q")
        keys("i")  # a read for the selected row, then quit during it
        wait_for(lambda s: (i := insp(s)) is not None and i["right"].startswith("reading"), timeout=1)
        t0 = time.monotonic()
        keys("q", "q")
        code, same = exited(pfx, timeout=3)
        dt = time.monotonic() - t0
        record("slow: q, q during a read exits 0 at once (the read is left)", code == "0" and same and dt < 1.0, f"exit={code} in {dt:.2f} s")
    finally:
        for p in pids:
            try:
                os.kill(p, 9)
            except ProcessLookupError:
                pass


BIG_FONT = {
    "0": ["111", "101", "101", "101", "111"], "1": ["010", "110", "010", "010", "111"], "2": ["111", "001", "111", "100", "111"],
    "3": ["111", "001", "111", "001", "111"], "4": ["101", "101", "111", "001", "001"], "5": ["111", "100", "111", "001", "111"],
    "6": ["111", "100", "111", "101", "111"], "7": ["111", "001", "001", "001", "001"], "8": ["111", "101", "111", "101", "111"],
    "9": ["111", "101", "111", "001", "111"], "%": ["101", "001", "010", "100", "101"], ".": ["0", "0", "0", "0", "1"],
    "G": ["111", "100", "101", "101", "111"], "M": ["101", "111", "111", "101", "101"], "-": ["000", "000", "111", "000", "000"],
}


def big_cells(ch):
    """The 3 rows of one glyph in half blocks."""
    rows = BIG_FONT[ch]
    out = []
    for r in range(3):
        line = ""
        for c in range(len(rows[0])):
            top = rows[2 * r][c] == "1"
            bot = 2 * r + 1 < 5 and rows[2 * r + 1][c] == "1"
            line += "█" if top and bot else "▀" if top else "▄" if bot else " "
        out.append(line)
    return out


def big_decode(rows, x):
    """Reads big text from 3 screen rows starting at column x; None if it does not parse."""
    out, cx = "", x
    rows = [r.ljust(cx + 64) for r in rows]
    while cx < len(rows[0]):
        hit = None
        for ch in "0123456789%GM-.":
            g = big_cells(ch)
            w = len(g[0])
            if all(rows[r][cx:cx + w] == g[r] for r in range(3)) and (ch != "." or out):
                if ch == "-" and all(rows[r][cx:cx + w].strip() == "" for r in (0, 2)) and rows[1][cx:cx + w] != g[1]:
                    continue
                hit = (ch, w)
                break
        if hit is None or all(rows[r][cx:cx + hit[1]].strip() == "" for r in range(3)):
            break
        out += hit[0]
        cx += hit[1] + 1
    return out or None


def ref_meter(frac, w):
    left = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"]
    full = min(1, max(0, frac)) * w
    out = ""
    for cx in range(w):
        e = int(math.floor(min(1, max(0, full - cx)) * 8 + 0.5))
        out += left[e] if e > 0 else "·"
    return out


def layout_checks():
    """--layout tiles|ticker and v: exact cells on --demo, then live values."""
    cpu_hist = [demo_cpu(i) for i in range(DEMO_N)]
    swap_hist = [-1 if demo_swap(i) is None else demo_swap(i) for i in range(DEMO_N)]
    pct = (8192 + 24 * 59) / 16384 * 100
    nocolor = "LANG=en_US.UTF-8 NO_COLOR=1"  # no track color: the meter's empty part is dots

    pfx = start(100, 30, "tiles", env=nocolor, args=[*DEMO, "--layout", "tiles"])
    s = wait_for("1H CHANGE")
    save("tiles-100x30", s)
    rows = (s or "").splitlines()
    tw, xs = (100 - 6) // 3, [0, 34, 68]
    band = rows[1:6]
    seg = [[r.ljust(100)[x:x + tw] for r in band] for x in xs]
    record("tiles: 5-row band, 3 tiles with separators", all(r.ljust(100)[x - 2] == "│" for r in band for x in xs[1:]), "")
    record("tiles: titles and context", seg[0][0].rstrip() == "CPU" + " " * (tw - 12) + "peak 100%" and seg[1][0].startswith("MEM") and seg[1][0].rstrip().endswith("9.4 of 16G")
           and seg[2][0].startswith("swap") and seg[2][0].rstrip().endswith("peak 1.2G"), str([t[0].strip() for t in seg]))
    nums = [big_decode(t[1:4], 0) for t in seg]
    record("tiles: big numbers 22%, 59%, 600M", nums == ["22%", "59%", "600M"], str(nums))
    record("tiles: second context: +1.4G/60s, of 2G", seg[1][3].rstrip().endswith("+1.4G/60s") and seg[2][3].rstrip().endswith("of 2G"), "")
    record("tiles: CPU line = the 60 s history, 0-100%, every cell", seg[0][4] == ref_plot(cpu_hist, tw, 1, 0, 100)[0], repr(seg[0][4]))
    record("tiles: MEM meter: 59% of the track", seg[1][4] == ref_meter(pct / 100, tw), repr(seg[1][4]))
    record("tiles: swap line on 0-2 GiB, missing sample '?', every cell", seg[2][4] == ref_plot(swap_hist, tw, 1, 0, 2048)[0], repr(seg[2][4]))
    record("tiles: the process table follows", rows[6].startswith("  PROCESS"), rows[6])
    keys("v")
    s = wait_for(lambda s: footer(s).startswith("layout: ticker") and s.splitlines()[1].startswith("CPU  22%"), timeout=2)
    record("tiles: v -> ticker, the footer says so", s is not None and footer(s).startswith("layout: ticker · v: tiles, ticker"), footer(s or cap()))
    keys("Down")
    keys("v")
    s = wait_for(lambda s: footer(s).startswith("layout: tiles") and big_decode(s.splitlines()[2:5], 0) == "22%", timeout=2)
    record("tiles: v -> tiles again (two layouts only); selection kept (editor)", s is not None and selected(s) == "editor", selected(s or ""))
    t0 = time.monotonic()
    s = wait_for(lambda s: "v layout" in footer(s), timeout=5)
    record("tiles: in --demo (no timer) the note still ends after 3 s", s is not None and 1.5 <= time.monotonic() - t0 <= 4.2, f"{time.monotonic() - t0:.1f} s")
    resize(40, 30)
    s = wait_for(lambda s: big_decode(s.splitlines()[1:4], 0) == "22%" and "PROCESS" in s.splitlines()[10], timeout=2)
    save("tiles-40x30", s if s is not None else cap())
    rows = (s or cap()).splitlines()
    record("tiles: 40 cols: 3 stacked tiles, 9 rows", s is not None and [big_decode(rows[1 + 3 * i:4 + 3 * i], 0) for i in range(3)] == ["22%", "59%", "600M"], "")
    record("tiles: 40 cols: labels right of the numbers", s is not None and rows[1][17:].startswith("CPU peak 100%") and rows[4][17:].startswith("MEM 9.4 of 16G") and rows[7][17:].startswith("swap peak 1.2G"), "")
    record("tiles: 40 cols: MEM meter and swap line", s is not None and rows[6][17:40] == ref_meter(pct / 100, 23) and rows[9][17:40] == ref_plot(swap_hist, 23, 1, 0, 2048)[0], repr(rows[6][17:40]))
    keys("q")
    exited(pfx)

    for wd, nrows in ((100, 1), (70, 2), (40, 3)):
        pfx = start(wd, 30, f"ticker-{wd}", env=nocolor, args=[*DEMO, "--layout=ticker"])
        s = wait_for("1H CHANGE")
        save(f"ticker-{wd}", s)
        rows = (s or "").splitlines()
        band = rows[1:1 + nrows]
        joined = " | ".join(band)
        ok = rows[1 + nrows].startswith("  PROCESS") and re.match(r"^CPU  22% [ ⠀-⣿]+ +pk 100%", band[0]) is not None
        ok = ok and re.search(r"MEM  59% [█▉▊▋▌▍▎▏·]+ 9\.4/16G", joined) is not None and re.search(r"swap 600M +[⠀-⣿?]+", joined) is not None
        record(f"ticker: {wd} cols: {nrows} row(s), CPU, MEM, swap", ok, joined[:140])
        keys("q")
        exited(pfx)

    # Live: the same numbers as the system, the band falling back on short panes, and v
    # keeping the selection, search, and inspector as they are.
    pfx = start(100, 30, "tiles-live", args=["--layout", "tiles"], kid=True)
    try:
        s = wait_for(lambda s: big_decode(s.splitlines()[1:4], 0) not in (None, "-"), timeout=4)
        save("tiles-live", s if s is not None else cap())
        rows = (s or cap()).splitlines()
        nums = [big_decode(rows[1:4], x) for x in (0, 34, 68)]
        total = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / (1 << 30)
        mem = int(nums[1][:-1]) if nums[1] and nums[1].endswith("%") else None
        record("tiles live: CPU in 0..100", nums[0] is not None and nums[0].endswith("%") and 0 <= int(nums[0][:-1]) <= 100, str(nums))
        record("tiles live: MEM % within 3 points of vm_stat", mem is not None and abs(mem - vm_used_gib() / total * 100) <= 3, str(nums[1]))
        sw = subprocess.run(["sysctl", "vm.swapusage"], capture_output=True, text=True).stdout
        used = float(re.search(r"used = ([\d.]+)M", sw).group(1))
        shown = nums[2]
        val = None if shown is None else 0.0 if shown == "0" else float(shown[:-1]) * (1024 if shown.endswith("G") else 1)
        record("tiles live: swap matches vm.swapusage", val is not None and abs(val - used) <= max(64, used * 0.06), f"{shown} vs {used:.0f}M")
        kid = read(pfx + ".kid")
        goto_pid(kid)
        keys("v")
        s = wait_for(lambda s: footer(s).startswith("layout: ticker") and re.match(r"^CPU +\d+% ", s.splitlines()[0]) is not None, timeout=2)
        record("tiles live: v -> ticker (1 row at 100 cols)", s is not None and s.splitlines()[1].startswith(" PROCESS"), "")
        s = wait_for(lambda s: "v layout" in footer(s), timeout=4)  # the note goes after 3 s
        d = detail(cap())
        record("tiles live: selection kept through v (by identity)", d is not None and d[0] == kid, str(d))
        record("tiles live: footer hints v layout", "v layout" in footer(cap()), footer(cap()))
        keys("/")
        type_text("zqxv")
        s = wait_for(lambda s: (p := prompt(s)) is not None and p[0] == "zqxv", timeout=2)
        record("tiles live: v in search is query text", s is not None and re.match(r"^CPU +\d+% ", s.splitlines()[0]) is not None)
        keys("Escape")
        wait_for(lambda s: prompt(s) is None)
        keys("i")
        wait_for(lambda s: (t := insp_title(s)) is not None and "snapshot" in t, timeout=3)
        keys("v")
        time.sleep(0.3)
        s = cap()
        record("tiles live: v in the inspector does nothing", insp_title(s) is not None and re.match(r"^CPU +\d+% ", s.splitlines()[0]) is not None)
        keys("q")
        resize(100, 10)
        keys("v")
        s = wait_for(lambda s: footer(s).startswith("layout: tiles") and re.match(r"^CPU +\d+% ", s.splitlines()[0]) is not None, timeout=2)
        record("tiles live: 10 rows: tiles fall back to the ticker, the list keeps 5 rows", s is not None and s.splitlines()[1].startswith(" PROCESS"), (s or cap()).splitlines()[0][:60])
        keys("q")
        code, same = exited(pfx)
        record("tiles live: q exits 0", code == "0" and same, f"exit={code}")
    finally:
        try:
            os.kill(read(pfx + ".kid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass
    for name in ("nope", "charts"):
        r = subprocess.run([BIN, "--layout", name], capture_output=True, text=True)
        record(f"layout: --layout {name} exits 2 with the choices", r.returncode == 2 and "(tiles, ticker)" in r.stderr, r.stderr.strip())
    r = subprocess.run([BIN, "--bogus"], capture_output=True, text=True)
    record("layout: usage lists tiles|ticker only", r.returncode == 2 and "[--layout tiles|ticker]" in r.stderr, r.stderr.strip())

    # Colors on the tiles' CPU line: each cell in the CPU color of its higher value.
    pfx = start(100, 30, "tiles-color", env="-u NO_COLOR LANG=en_US.UTF-8", args=DEMO)
    s = wait_for("1H CHANGE")
    st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
    cols = {}
    for cx in range(31):
        ch, a = st[5][cx]
        if is_braille(ch):
            v = max(ref_dot(cpu_hist, 2 * cx, 62), ref_dot(cpu_hist, 2 * cx + 1, 62))
            want = "fg31" if v >= 75 else "fg33" if v >= 50 else "fg32"
            cols[cx] = (want in a)
    record("tiles: CPU line cells green, yellow at 50%, red at 75% (ANSI capture)", cols and all(cols.values()) and any(st[5][cx][1] & {"fg31"} for cx in cols), f"{sum(cols.values())}/{len(cols)} cells")
    keys("q")
    exited(pfx)


BAR_CHARS = "█▉▊▋▌▍▎▏"
EIGHTH = {"█": 8, "▉": 7, "▊": 6, "▋": 5, "▌": 4, "▍": 3, "▎": 2, "▏": 1}


def bar_of(line, start, width):
    """Eighths filled in a bar of `width` cells starting at column `start`."""
    return sum(EIGHTH.get(ch, 0) for ch in line.ljust(start + width)[start:start + width])


def list_layout(header, cols):
    """Column starts of a list header with a gutter: name at 1, then PID, USER, CPU, MEM,
    the bar, UP (the widths zmon uses)."""
    wide = cols >= 40
    cpu_w, mem_w, up_w = (6, 7, 6) if wide else (5, 7, 0)
    if "TREE" in header:
        mem_w = 11 if wide else 8
    name_w = cols - 1 - cpu_w - mem_w - up_w
    pid_w = 6 if name_w - 6 >= 12 else 0
    user_w = 9 if pid_w and name_w - 6 - 9 >= 14 else 0
    name_w -= pid_w + user_w
    want = 13 if cols >= 90 else 9
    bar_w = want if name_w - want >= 14 else 0
    name_w -= bar_w
    x_mem = 1 + name_w + pid_w + user_w + cpu_w
    return {"cpu": x_mem - cpu_w, "cpu_w": cpu_w, "mem": x_mem, "mem_w": mem_w, "bar": x_mem + mem_w + 1, "bar_w": bar_w - 1 if bar_w else 0}


def polish_checks():
    """The process list: the selection band and cursor, faint idle CPU, and memory bars."""
    pfx = start(104, 30, "polish", env="-u NO_COLOR LANG=en_US.UTF-8", kid=True)
    try:
        wait_for(lambda s: detail(s) is not None and re.search(r"^.{60,}\d+\.\d ", s, re.M) is not None, timeout=5)
        time.sleep(1.2)
        lines, sel = cap_marked()
        save("polish-list-104", "\n".join(lines))
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        h = next(i for i, l in enumerate(lines) if l.startswith(" PROCESS "))
        L = list_layout(lines[h], 104)
        body = [i for i in range(h + 1, len(lines)) if lines[i].strip() and not lines[i].startswith("pid ")][:20]
        record("polish: one row has the cursor mark ▌ in the gutter", sel == h + 1 and sum(lines[i].startswith(CURSOR) for i in body) == 1, f"row {sel}")
        sel_cells_st = [a for ch, a in st[sel][1:104]]
        record("polish: the selected row is a quiet band (256-color gray 237), not reverse video", all("bg:237" in a for a in sel_cells_st) and not any("rev" in a for a in sel_cells_st), "")
        name_attrs = attrs_at(st, sel, 1, 10) or set()
        record("polish: selected text bold on the band", "bold" in name_attrs and "dim" not in name_attrs, str(name_attrs))
        others = [a for i in body if i != sel for ch, a in st[i] if ch != " "]
        record("polish: other rows have no band and no reverse", not any("bg:237" in a or "rev" in a for a in others), "")
        record("polish: header aligned with the names (gutter)", lines[h].startswith(" PROCESS") and all(lines[i][0] in " " + CURSOR for i in body), lines[h][:12])
        # CPU: colored when busy, faint at 0.0, dim "-" when unknown.
        busy = idle = 0
        for i in body:
            v = lines[i][L["cpu"]:L["cpu"] + L["cpu_w"]].strip()
            a = attrs_at(st, i, L["cpu"], L["cpu"] + L["cpu_w"]) or set()
            if i == sel:
                continue
            if v == "0.0":
                idle += 1
                if "fg:240" not in a:
                    record("polish: an idle 0.0 CPU cell is faint gray", False, f"{v} {a}")
                    break
            elif v not in ("-", "") and float(v) >= 0.1:
                busy += 1
                if not a & {"fg31", "fg32", "fg33"}:
                    record("polish: a busy CPU cell is colored", False, f"{v} {a}")
                    break
        else:
            record("polish: idle 0.0 faint gray, busy CPU colored", idle > 0 and busy > 0, f"{idle} idle, {busy} busy")
        # Memory bars: relative to the largest row on screen, footprint blue, RSS gray.
        vals = []
        for i in body:
            m = lines[i][L["mem"]:L["mem"] + L["mem_w"]].strip()
            vals.append((i, m, to_bytes(m), bar_of(lines[i], L["bar"], L["bar_w"])))
        top = max(v for _, _, v, _ in vals if v)
        bad = [(m, e) for _, m, v, e in vals if v and abs(e - v / top * L["bar_w"] * 8) > L["bar_w"] * 8 * 0.05 + 1]
        record(f"polish: each bar is MEM / the largest MEM on screen ({L['bar_w']} cells)", L["bar_w"] == 12 and not bad and any(e == 96 for *_, e in vals), str(bad[:3]))
        rss = [i for i, m, *_ in vals if m.startswith("R ")]
        foot = [i for i, m, *_ in vals if not m.startswith("R ") and m != "-" and i != sel]
        rss_ok = all("fg:67" not in (attrs_at(st, i, L["bar"], L["bar"] + L["bar_w"]) or {"fg:67"}) and "dim" in (attrs_at(st, i, L["bar"], L["bar"] + L["bar_w"]) or set()) for i in rss)
        foot_ok = all("fg:67" in (attrs_at(st, i, L["bar"], L["bar"] + L["bar_w"]) or set()) for i in foot)
        record("polish: footprint bars muted blue, RSS (R) bars dim gray", foot and foot_ok and rss_ok, f"{len(foot)} footprint, {len(rss)} RSS")
        rmark = [lines[i][L["mem"]:L["mem"] + L["mem_w"]] for i in rss]
        record("polish: the R of RSS stays in the MEM cell, dim", all(re.fullmatch(r" *R +\S+", c) for c in rmark) and all("dim" in (attrs_at(st, i, L["mem"], L["mem"] + L["mem_w"] - len(lines[i][L["mem"]:L["mem"] + L["mem_w"]].split()[-1]) - 1) or set()) for i in rss), str(rmark[:2]))
        # An RSS row (another user's process, read by ps): its bar dim gray, its R dim.
        ws = subprocess.run(["pgrep", "-x", "WindowServer"], capture_output=True, text=True).stdout.split()
        if ws:
            goto_pid(int(ws[0]))
            s = wait_for(lambda s: (c := sel_cells()) is not None and c[2].startswith("R "), timeout=12)
            lines, wsel = cap_marked()
            st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
            ba = attrs_at(st, wsel, L["bar"], L["bar"] + L["bar_w"]) or set()
            record("polish: an RSS row's bar is dim gray, not blue", s is not None and bar_of(lines[wsel], L["bar"], L["bar_w"]) > 0 and "dim" in ba and not ba & {"fg34", "fg:67"}, str(ba))
            keys("g")
            wait_for(lambda s: next((i for i, l in enumerate(s.splitlines()) if l.startswith(CURSOR)), None) == sel, timeout=2)
        # Navigation moves the cursor mark by one row; the band follows.
        keys("j")
        s = wait_for(lambda s: (x := next((i for i, l in enumerate(s.splitlines()) if l.startswith(CURSOR)), None)) == sel + 1, timeout=2)
        record("polish: j moves the cursor mark down one row", s is not None)
        keys("k")
        wait_for(lambda s: next((i for i, l in enumerate(s.splitlines()) if l.startswith(CURSOR)), None) == sel, timeout=2)
        # Tree: tree memory bars; kernel_task and launchd get none.
        keys("t", "g")
        s = wait_for(lambda s: (x := tree_line(s, "kernel_task")) is not None, timeout=2)
        lines = s.splitlines()
        save("polish-tree-104", s)
        h = next(i for i, l in enumerate(lines) if l.startswith(" PROCESS "))
        L = list_layout(lines[h], 104)
        rows_t = [(i, norm(lines[i])) for i in range(h + 1, len(lines)) if lines[i].strip() and not lines[i].startswith("pid ")]
        top2 = [i for i, l in rows_t if re.match(r"^ *[▾▸ ] (kernel_task|launchd) ", l)]
        record("polish: tree: no bar for kernel_task and launchd", len(top2) == 2 and all(bar_of(lines[i], L["bar"], L["bar_w"]) == 0 for i in top2), "")
        deep = [i for i, l in rows_t if i not in top2 and to_bytes(lines[i][L["mem"]:L["mem"] + L["mem_w"]].strip().lstrip("≥").replace("R ", "")) or 0]
        record("polish: tree: deeper rows have bars on the tree memory scale", deep and any(bar_of(lines[i], L["bar"], L["bar_w"]) == 96 for i in deep), str(len(deep)))
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        kt = top2[0]
        record("polish: unknown CPU ('-') is dim, not the faint idle gray", lines[kt][L["cpu"]:L["cpu"] + L["cpu_w"]].strip() == "-" and "fg:240" not in (attrs_at(st, kt, L["cpu"], L["cpu"] + L["cpu_w"]) or {"fg:240"})
               and "dim" in (attrs_at(st, kt, L["cpu"], L["cpu"] + L["cpu_w"]) or set()), "")
        keys("t")
        # Widths: bars only while the numbers keep room.
        for wd, bar_w, pid in ((64, 8, True), (40, 0, True), (30, 0, False)):
            resize(wd, 30)
            s = wait_for(lambda s: (hl := next((l for l in s.splitlines() if l.startswith(" PROCESS")), None)) is not None and len(hl) <= wd and (" PID" in hl) == pid
                         and "MEM ↓" in hl and (" USER" in hl) == (wd >= 60), timeout=3)
            lines = (s or cap()).splitlines()
            save(f"polish-list-{wd}", "\n".join(lines))
            hi = next((i for i, l in enumerate(lines) if l.startswith(" PROCESS")), None)
            L = list_layout(lines[hi], wd) if hi is not None else {"bar_w": -1}
            got = max((bar_of(lines[i], L["bar"], L["bar_w"]) for i in range(hi + 1, hi + 6)), default=0) if hi is not None and L["bar_w"] else 0
            record(f"polish: {wd} cols: bars {bar_w} cells{' (max full)' if bar_w else ' (none)'}, PID {'kept' if pid else 'dropped'}, numbers kept",
                   s is not None and L["bar_w"] == bar_w and (got == bar_w * 8 if bar_w else not any(ch in BAR_CHARS for l in lines[hi + 1:hi + 6] for ch in l[1:])) and re.search(r"MEM ↓", lines[hi]) is not None, lines[hi] if hi is not None else "")
        keys("q")
        exited(pfx)

        # Without color: the cursor mark and bold carry the selection.
        pfx = start(104, 30, "polish-nocolor", env="LANG=en_US.UTF-8 NO_COLOR=1")
        wait_for(lambda s: detail(s) is not None, timeout=5)
        raw = tmux("capture-pane", "-e", "-p", "-t", "s")
        st = styled(raw)
        lines, sel = cap_marked()
        save("polish-nocolor", "\n".join(lines))
        record("polish: NO_COLOR: the cursor mark, bold text, no color or reverse", sel is not None and "bold" in (attrs_at(st, sel, 1, 10) or set())
               and not any(a & {"rev"} or any(x.startswith(("fg", "bg")) for x in a) for row in st for _, a in row), "")
        keys("q")
        exited(pfx)
    finally:
        try:
            os.kill(read(pfx + ".kid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass


def main():
    setup()

    pfx = start(100, 30, "wide", args=DEMO)
    s = wait_for("1H CHANGE")
    save("100x30", s)
    record("first frame at 100x30", s is not None)
    s = s or ""
    record("demo label visible", "DEMO DATA" in s and "not live" in s)
    lines = s.splitlines()
    record("plain launch: the tiles layout (22%, 59%, 600M)", [big_decode(lines[2:5], x) for x in TILE_XS] == ["22%", "59%", "600M"], str([big_decode(lines[2:5], x) for x in TILE_XS]))
    record("tiles side by side at 100 cols", len(lines) > 1 and lines[1].count(" │ ") == 2 and lines[1].startswith("CPU"), lines[1] if len(lines) > 1 else "")
    rows = [l.split() for l in s.splitlines() if l[2:].split()[:1] and l[2:].split()[0] in ("worker", "editor", "terminal", "helper")]
    want = [["worker", "780", "MiB", "+240", "MiB"], ["editor", "620", "MiB", "+12", "MiB"],
            ["terminal", "140", "MiB", "+0", "MiB"], ["helper", "96", "MiB", "-16", "MiB"]]
    got = [r[-5:] for r in rows]
    record("fixture rows in order", got == want, str(got))
    record("worker selected at start", selected(s) == "worker")

    keys("Down")
    s = wait_for("2/4 editor")
    record("down selects editor", s is not None and selected(s) == "editor")
    keys("Down", "Down", "Down")
    s = wait_for("4/4 helper")
    record("down stops at last row", s is not None and selected(s) == "helper")
    keys("Up")
    s = wait_for("3/4 terminal")
    record("up selects terminal", s is not None and selected(s) == "terminal")

    for w, h, name, check in [
        (60, 22, "60x22", lambda s: "1H CHANGE" in s and big_decode(s.splitlines()[2:5], 0) == "22%" and s.splitlines()[1].count(" │ ") == 2),
        (40, 12, "40x12", lambda s: s.splitlines()[1].startswith("CPU  22%") and s.splitlines()[3].startswith("swap 600M") and "helper" in s),
        (24, 8, "24x8", lambda s: "1h Δ" in s and "terminal" in s),
        (24, 5, "24x5", lambda s: selected(s) == "terminal"),
        (18, 5, "18x5", lambda s: "18x5: too small" in s),
        (100, 30, "back-100x30", lambda s: "1H CHANGE" in s and "3/4 terminal" in s),
    ]:
        resize(w, h)
        s = wait_for(check)
        save(name, s if s is not None else cap())
        record(f"resize {name}", s is not None, "" if s else repr(cap()))

    keys("q")
    code, same = exited(pfx)
    record("q exits 0", code == "0", f"exit={code}")
    record("q restores termios", same)

    pfx = start(80, 24, "ctrlc", args=DEMO)
    wait_for("1H CHANGE")
    keys("C-c")
    code, same = exited(pfx)
    record("ctrl-c exits 130", code == "130", f"exit={code}")
    record("ctrl-c restores termios", same)

    pfx = start(80, 24, "clocale", env="-u LANG LC_ALL=C", args=DEMO)
    s = wait_for("1H CHANGE")
    save("80x24-LC_ALL=C", s)
    record("C locale falls back to UTF-8 glyphs", s is not None and re.search("[\u2801-\u28ff]", s) is not None and "›" in s and "│" in s and "▀" in s)
    keys("q")
    exited(pfx)

    # dyld also lists the system /usr/lib/libncurses.5.4.dylib from the shared cache, even
    # for an empty C program ("move loaded to delayed"). What matters is where the curses
    # symbols bind (two-level namespace) and which library answers curses_version().
    lib = subprocess.run([BIN, "-version"], env={**os.environ, "DYLD_PRINT_LIBRARIES": "1"},
                         capture_output=True, text=True)
    loaded = [l.split("> ", 1)[-1] for l in lib.stderr.splitlines() if "curses" in l and "> " in l]
    record("-version names zmon and ncurses 6.6", lib.stdout.startswith("zmon ") and "(ncurses 6.6" in lib.stdout, lib.stdout.strip())
    record("Homebrew libncursesw.6 loaded", any("/opt/homebrew/" in l and l.endswith("libncursesw.6.dylib") for l in loaded), str(loaded))
    nm = subprocess.run(["nm", "-m", BIN], capture_output=True, text=True).stdout
    curses_syms = [l for l in nm.splitlines() if "(undefined)" in l and any(k in l for k in ("initscr", "wgetch", "mvwaddstr", "endwin", "keypad"))]
    record("curses symbols bind to libncursesw", len(curses_syms) == 5 and all("(from libncursesw)" in l for l in curses_syms), str(len(curses_syms)))

    live_checks()
    sort_checks()
    tree_checks()
    tree_mem_checks()
    ps_fake_checks()
    ps_real_checks()
    search_checks()
    end_checks()
    demo_end_check()
    column_checks()
    inspector_checks()
    width_checks()
    net_checks()
    slow_checks()
    layout_checks()
    polish_checks()

    tmux("kill-server", check=False)
    failed = [n for n, ok in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed; screens in {OUT}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    try:
        main()
    finally:
        subprocess.run(["tmux", "-L", SOCK, "kill-server"], capture_output=True)
