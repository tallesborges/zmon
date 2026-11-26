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


CPU_LINE = re.compile(r"CPU (\d+)%  peak (\d+)%")
SWAP = re.compile(r"MEM [^\n]*?  swap (-|0|<1 MiB|\d+ MiB|\d+\.\d GiB)")
MEM_LINE = re.compile(r"MEM (\d+)%  (\d+\.\d) of (\d+) GiB")


def vm_used_gib():
    """Activity Monitor "Memory Used": anonymous - purgeable + wired + compressor pages."""
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    page = int(re.search(r"page size of (\d+) bytes", out).group(1))
    n = {k.strip(): int(v.strip().rstrip(".")) for k, v in (l.split(":", 1) for l in out.splitlines()[1:] if ":" in l)}
    pages = n["Anonymous pages"] - n["Pages purgeable"] + n["Pages wired down"] + n["Pages occupied by compressor"]
    return pages * page / (1 << 30)


EIGHTHS = {c: i for i, c in enumerate(" ▁▂▃▄▅▆▇█")}


BLOCKS = "▁▂▃▄▅▆▇█"
HLINE = "─"


def panel(screen, x, w):
    """Column slice [x, x+w) of every screen line, padded."""
    return [l.ljust(x + w)[x:x + w] for l in (screen or "").splitlines()]


def chart(rows, header):
    """Parse one chart block in a panel, found by its readout prefix.
    Returns dict(border=row, bars=[rows], strip=row or None), or None."""
    h = next((i for i, l in enumerate(rows) if l.startswith(header)), None)
    if h is None or h + 1 >= len(rows) or not rows[h + 1].startswith("100% "):
        return None
    bottom = next((i for i in range(h + 2, len(rows)) if rows[i].startswith("  0% ")), None)
    if bottom is None:
        return None
    strip = rows[bottom + 1] if bottom + 1 < len(rows) and rows[bottom + 1].startswith("swap ") else None
    return {"border": rows[h + 1], "bars": rows[h + 2:bottom + 1], "strip": strip}


def eighths(bars, col):
    """Filled eighths in one plot column, bottom row first; None if a cell is not a bar."""
    total = 0
    for r in bars:
        ch = r[col]
        if ch == " ":
            continue
        if ch not in EIGHTHS:
            return None
        total += EIGHTHS[ch]
    return total


def want_eighths(pct, rows):
    e = int(math.floor(pct / 100 * rows * 8 + 0.5))
    return max(e, 1) if pct > 0 else e


def border_ok(c, w):
    """Labeled 100% line over the whole plot width (label column = 5)."""
    return c is not None and c["border"][:5] == "100% " and set(c["border"][5:w]) == {HLINE}


def bar_cells(screen):
    """Filled cells in the CPU chart's bottom row (side-by-side layout, 100 cols)."""
    c = chart(panel(screen, 0, 49), "CPU ")
    return sum(ch in BLOCKS for ch in c["bars"][-1][5:]) if c else 0


def mem_scale(screen):
    """MEM chart, side-by-side layout at 100 cols: (bar rows, eighths in the newest column)."""
    c = chart(panel(screen, 51, 49), "MEM ")
    if c is None:
        return None
    e = eighths(c["bars"], 48)
    return None if e is None else (len(c["bars"]), e)


def live_checks():
    pfx = start(100, 30, "live")
    s = wait_for(lambda s: CPU_LINE.search(s) is not None, timeout=4)
    save("live-100x30", s if s is not None else cap())
    record("live: first CPU reading within 4s", s is not None, "" if s else repr(cap()))
    s = s or ""
    lines = s.splitlines()
    record("live: row 0 is the CPU readout, no title line", bool(lines) and lines[0].startswith("CPU "), lines[0] if lines else "")
    record("live: no demo label", "DEMO" not in s and "not live" not in s and "LIVE" not in s)
    record("live: no scan row or scan keys", "SCAN" not in s and "s scan" not in s and "/ search" in s)
    record("live: no demo rows", "DEMO" not in s and all(row(s, n) is None for n in ("worker", "editor", "helper")))
    m = CPU_LINE.search(s)
    record("live: CPU now and peak in 0..100", m is not None and 0 <= int(m.group(1)) <= int(m.group(2)) <= 100, m and m.group(0))
    m = MEM_LINE.search(s)
    total = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / (1 << 30)
    want = vm_used_gib()
    record("live: MEM total matches hw.memsize", m is not None and int(m.group(3)) == round(total), f"{m and m.group(0)} want {total:.0f}")
    record("live: MEM used within 1 GiB of vm_stat", m is not None and abs(float(m.group(2)) - want) < 1.0, f"{m and m.group(2)} want {want:.1f}")
    # The shown GiB is rounded to 0.1, so the percent can differ from it by 0.2 points.
    pct = m and int(m.group(1))
    record("live: MEM % = used / total", m is not None and abs(pct - float(m.group(2)) / total * 100) <= 0.5 + 0.05 / total * 100, f"{pct}% of {m and m.group(2)}/{total:.0f}")
    record("live: MEM % within 3 points of vm_stat", m is not None and abs(pct - want / total * 100) <= 3, f"{pct}% want {want / total * 100:.1f}%")
    scale = mem_scale(s)
    charts = s.split("\nPROCESS ")[0]  # the list below has sizes like 2.9G
    record("live: MEM chart has a fixed 100%/0% scale, no GiB labels", scale is not None and not re.search(r"\d+G\b", charts), str(scale))
    cpu, mem = chart(panel(s, 0, 49), "CPU "), chart(panel(s, 51, 49), "MEM ")
    record("live: 100% border over both plots, full width with few samples", border_ok(cpu, 49) and border_ok(mem, 49) and bar_cells(s) <= 3)
    strip = mem and mem["strip"]
    ram_cols = [i for i, ch in enumerate(mem["bars"][-1]) if i >= 5 and ch != " "] if mem else []
    strip_cols = [i for i, ch in enumerate(strip or "") if i >= 5 and ch != " "]
    record("live: swap strip under the RAM bars, same columns", strip is not None and ram_cols and strip_cols == ram_cols, f"{ram_cols} vs {strip_cols}")
    newest = (strip or " " * 49)[48]
    swap_text = (SWAP.search(s) or [None, None])[1]
    record("live: newest swap cell agrees with the readout", (swap_text == "0" and newest == "·") or (swap_text not in ("0", "-", None) and newest in BLOCKS), f"{swap_text!r} {newest!r}")
    if scale:
        h, got = scale
        expect = pct / 100 * h * 8
        record("live: MEM bar height matches the percent", abs(got - expect) <= 0.5 + h * 8 * 0.005 + 1, f"{got}/{h * 8} eighths for {pct}%")
    m = SWAP.search(s)
    used = int(re.search(r"used = ([\d.]+)M", subprocess.run(["sysctl", "vm.swapusage"], capture_output=True, text=True).stdout).group(1).replace(".", "")) / 100
    shown = None if m is None else 0.0 if m.group(1) == "0" else float(m.group(1).split()[0]) * (1024 if "GiB" in m.group(1) else 1)
    record("live: swap matches sysctl vm.swapusage", shown is not None and abs(shown - used) <= max(64, used * 0.06), f"{m and m.group(1)} want {used:.0f} MiB")
    keys("s")  # scan is hidden: s and c do nothing
    time.sleep(0.4)
    s2 = cap()
    record("live: s starts no hidden scan", "SCAN" not in s2 and threads(pfx) == 1, str(threads(pfx)))
    first = bar_cells(s)
    s = wait_for(lambda s: bar_cells(s) >= first + 2, timeout=5)
    record("live: chart grows by one sample per second", s is not None, f"{first} -> {bar_cells(cap())}")
    resize(40, 12)
    s = wait_for(lambda s: any(l.startswith("CPU ") for l in s.splitlines()) and any(l.startswith("MEM ") for l in s.splitlines()))
    save("live-40x12", s if s is not None else cap())
    record("live: stacked at 40x12", s is not None, "" if s else repr(cap()))
    record("live: 40 cols still has swap", s is not None and SWAP.search(s) is not None)
    resize(30, 12)
    s = wait_for(lambda s: re.search(r"^MEM \d+%  \d+\.\d of \d+ GiB\s*$", s, re.M) is not None)
    save("live-30x12", s if s is not None else cap())
    record("live: 30 cols keeps % and GiB, drops swap whole", s is not None, "" if s else repr(cap()))
    resize(22, 12)
    s = wait_for(lambda s: re.search(r"^MEM \d+%\s*$", s, re.M) is not None)
    save("live-22x12", s if s is not None else cap())
    record("live: 22 cols keeps the percent first", s is not None, "" if s else repr(cap()))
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
        m = re.match(r"pid (\d+) · up (\S+) · (\d+) child(?:ren)? · ppid (\d+)(.*)", line)
        if m:
            return int(m.group(1)), int(m.group(4)), int(m.group(3)), m.group(2), m.group(5)
        m = re.match(r"pid (\d+)(?: · up (\S+))?", line)
        if m:
            return int(m.group(1)), None, None, m.group(2), ""
    return None


def row(screen, name):
    """Cells of the first tree row named `name`: (indent, cpu, mem, up)."""
    for line in (screen or "").splitlines()[2:]:
        m = re.match(r"^( *)[▾▸ ] (\S+) +(\S+) +(\S+)(?: +(\S+))?\s*$", line)
        if m and m.group(2) == name:
            return len(m.group(1)), m.group(3), m.group(4), m.group(5)
    return None


def goto_pid(pid):
    """Select a process through search: / PID enter. Returns the screen after."""
    keys("/")
    type_text(str(pid))
    wait_for(lambda s: (p := prompt(s)) is not None and p[0] == str(pid) and f"pid {pid} " in s)
    keys("Enter")
    return wait_for(lambda s: prompt(s) is None and (d := detail(s)) is not None and d[0] == pid)


SGR_REVERSE = re.compile(r"\x1b\[(?:[0-9;]*;)?7m")
SGR = re.compile(r"\x1b\[[0-9;]*m")


def cap_marked():
    """(plain lines, index of the reverse-video line or None), from one capture."""
    raw = tmux("capture-pane", "-e", "-p", "-t", "s").splitlines()
    sel = next((i for i, l in enumerate(raw) if SGR_REVERSE.search(l)), None)
    return [SGR.sub("", l) for l in raw], sel


def to_bytes(v):
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([KMG])", v)
    return None if m is None else float(m.group(1)) * {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}[m.group(2)]


def list_rows(lines):
    """(name, cpu, mem) of each flat-list row (100 cols: name, CPU, MEM, UP), from the
    line after the header to the detail line."""
    h = next((i for i, l in enumerate(lines) if l.startswith("PROCESS ")), None)
    if h is None:
        return None, []
    out = []
    for l in lines[h + 1:]:
        if l.startswith("pid "):
            break
        parts = l.split()
        if len(parts) >= 4:
            out.append((" ".join(parts[:-3]), parts[-3], parts[-2]))
    return h, out


def ordered(vals, key):
    """Known values non-increasing, then only unknowns ('-')."""
    known = [key(v) for v in vals if v != "-"]
    first_unknown = next((i for i, v in enumerate(vals) if v == "-"), len(vals))
    return all(a >= b for a, b in zip(known, known[1:])) and all(v == "-" for v in vals[first_unknown:])


def sort_checks():
    """Flat list, sort keys, and the list/tree toggle, with the runner's /bin/sleep child."""
    pfx = start(100, 30, "sort", kid=True)
    try:
        s = wait_for(lambda s: detail(s) is not None and re.search(r"^ *\d+\.\d|^.* \d+ +\S+ +\S+$", s, re.M) is not None, timeout=4)
        kid = read(pfx + ".kid")
        lines, sel = cap_marked()
        save("sort-start", "\n".join(lines))
        h, rows = list_rows(lines)
        record("sort: starts as a flat list, MEM ↓ in the header", h is not None and re.search(r"PROCESS +CPU% +MEM ↓ +UP", lines[h]) is not None
               and not any(re.match(r"^ *[▸▾] ", l) for l in lines[h + 1:]) and "t tree" in lines[-1], lines[h] if h is not None else "")
        record("sort: rows by MEM, highest first, unknown last", len(rows) > 10 and ordered([r[2] for r in rows], to_bytes), str([r[2] for r in rows][:12]))
        record("sort: selection starts on the top row", sel is not None and h is not None and sel == h + 1, f"{sel} vs {h}")

        keys("c")
        s = wait_for(lambda s: re.search(r"PROCESS +CPU ↓ +MEM +UP", s) is not None)
        lines, _ = cap_marked()
        save("sort-cpu", "\n".join(lines))
        _, rows = list_rows(lines)
        record("sort: c sorts by CPU, unknown last", s is not None and len(rows) > 10 and ordered([r[1] for r in rows], float), str([r[1] for r in rows][:12]))
        record("sort: c does not start or show a scan", "SCAN" not in lines[0] and threads(pfx) == 1)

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
        s = wait_for(lambda s: re.search(r"PROCESS +CPU% +MEM ↓ +UP", s) is not None and tree_line(s, "sleep") is not None and tree_line(s, "zmon") is not None)
        lines = (s or "").splitlines()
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
        record("tree: header", s is not None and re.search(r"PROCESS +CPU% +MEM ↓ +UP", s) is not None and "t list" in s)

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
        record("tree: no access shows '-', not 0", s is not None and "metrics: no access" in s and r is not None and r[1:3] == ("-", "-"), str(r))

        resize(34, 14)
        s = wait_for(lambda s: re.search(r"PROCESS +CPU% +MEM ↓\s*$", s, re.M) is not None and (d := detail(s)) is not None and d[3] is not None)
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
        m = re.match(rf"^([▸▾]) {re.escape(name)} ×(\d+) +(\S+) +(\S+)\s*$", line)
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
    for line in (screen or "").splitlines():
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
            s = wait_for(lambda s: group_row(s, nm) is not None)
            save("search-no-access", s if s is not None else cap())
            g = group_row(s, nm)
            record(f"search: unreadable group ({nm}) shows '-', not 0", g is not None and g[2:] == ("-", "-") and "no access" in s, str(g))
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


def chart_checks():
    """Exact chart cells on the --demo fixture. At 79 cols the plot (74) is wider than the
    60 samples, so each sample has its own column: x = 5 + 74 - 60 + i."""
    pfx = start(79, 30, "charts", args=DEMO)
    s = wait_for("1H CHANGE")
    save("charts-79x30", s)
    rows = panel(s, 0, 79)
    cpu, mem = chart(rows, "CPU "), chart(rows, "MEM ")
    record("charts: CPU and MEM have a labeled 100% border", border_ok(cpu, 79) and border_ok(mem, 79))
    x0 = 5 + 74 - DEMO_N
    if cpu and mem:
        h = len(cpu["bars"])
        bad = [i for i in range(DEMO_N) if eighths(cpu["bars"], x0 + i) != want_eighths(demo_cpu(i), h)]
        record(f"charts: every CPU column height ({h} rows)", not bad, f"bad samples {bad[:5]}")
        record("charts: 100% fills the top bar row, under the border", cpu["bars"][0][x0 + 42] == "█" and cpu["border"][x0 + 42] == HLINE)
        record("charts: 0% is an empty column", all(r[x0] == " " for r in cpu["bars"]))
        record("charts: no bars left of the history", all(r[5:x0] == " " * (x0 - 5) for r in cpu["bars"]))
        h = len(mem["bars"])
        pct = [(8192 + 24 * i) / 16384 * 100 for i in range(DEMO_N)]
        bad = [i for i in range(DEMO_N) if eighths(mem["bars"], x0 + i) != want_eighths(pct[i], h)]
        record(f"charts: every MEM column height ({h} rows, % of 16 GiB)", not bad, f"bad samples {bad[:5]}")
        strip = mem["strip"] or ""
        want = []
        for i in range(DEMO_N):
            v = demo_swap(i)
            want.append("?" if v is None else "·" if v == 0 else BLOCKS[min(8, max(1, int(math.floor(v / 1200 * 8 + 0.5)))) - 1])
        got = list(strip[x0:x0 + DEMO_N])
        record("charts: swap strip, zero '·', missing '?', full block at the peak", got == want, f"{''.join(got)!r} want {''.join(want)!r}")
        record("charts: swap strip is labeled and has no cells left of the history", strip[:5] == "swap " and strip[5:x0] == " " * (x0 - 5))
        record("charts: swap peak and change in the readout", "MEM 59%  9.4 of 16 GiB  swap 600 MiB  peak 1.2 GiB  +1.4 GiB in window" in s)

    for w, h, name, check in [
        (60, 22, "charts-60x22", lambda s: (m := chart(panel(s, 0, 60), "MEM ")) is not None and border_ok(m, 60) and m["strip"] is not None
            and sum(ch != " " for ch in m["strip"][5:]) == 55 == sum(ch != " " for ch in m["bars"][-1][5:])),
        (26, 40, "charts-26x40", lambda s: s.splitlines()[2].startswith("100%" + HLINE * 22) and "swap ·" not in s and "  0%" not in s),
        (40, 12, "charts-40x12", lambda s: not re.search(r"^ *100%", s, re.M) and "swap ·" not in s and re.search(r"^MEM 59%  9\.4 of 16 GiB  swap 600 MiB\s*$", s, re.M)),
        (100, 30, "charts-100x30", lambda s: s.splitlines()[2].count("100% " + HLINE) == 2 and "swap ·" in s),
    ]:
        resize(w, h)
        s = wait_for(check)
        save(name, s if s is not None else cap())
        record(f"charts: resize {name[7:]}", s is not None, "" if s else repr(cap()))
    keys("q")
    exited(pfx)


def main():
    setup()

    pfx = start(100, 30, "wide", args=DEMO)
    s = wait_for("1H CHANGE")
    save("100x30", s)
    record("first frame at 100x30", s is not None)
    s = s or ""
    record("demo label visible", "DEMO DATA" in s and "not live" in s)
    record("CPU readout: now 22%, peak 100%", "CPU 22%  peak 100%" in s)
    record("MEM readout at 49 cols: %, GiB, swap; peak and change dropped whole", re.search(r"MEM 59%  9\.4 of 16 GiB  swap 600 MiB\s*$", s, re.M) is not None)
    record("charts side by side at 100 cols", any("CPU" in l and "MEM" in l for l in s.splitlines()))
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
        (60, 22, "60x22", lambda s: "1H CHANGE" in s and "100%" in s and not any("CPU" in l and "MEM" in l for l in s.splitlines())),
        (40, 12, "40x12", lambda s: "CPU 22%" in s and "helper" in s),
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
    record("C locale falls back to UTF-8 glyphs", s is not None and "█" in s and "›" in s)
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

    chart_checks()
    live_checks()
    sort_checks()
    tree_checks()
    search_checks()

    tmux("kill-server", check=False)
    failed = [n for n, ok in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed; screens in {OUT}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    try:
        main()
    finally:
        subprocess.run(["tmux", "-L", SOCK, "kill-server"], capture_output=True)
