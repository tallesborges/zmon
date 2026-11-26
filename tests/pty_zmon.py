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


def start(w, h, name, env="LANG=en_US.UTF-8", args=(), cwd=None, kid=False):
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
MEM_LINE = re.compile(r"MEM (\d+\.\d) of (\d+) GiB")


def vm_used_gib():
    """Activity Monitor "Memory Used": anonymous - purgeable + wired + compressor pages."""
    out = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    page = int(re.search(r"page size of (\d+) bytes", out).group(1))
    n = {k.strip(): int(v.strip().rstrip(".")) for k, v in (l.split(":", 1) for l in out.splitlines()[1:] if ":" in l)}
    pages = n["Anonymous pages"] - n["Pages purgeable"] + n["Pages wired down"] + n["Pages occupied by compressor"]
    return pages * page / (1 << 30)


def bar_cells(screen):
    """Filled cells in the CPU chart's bottom row (the row with the 0% label)."""
    for line in screen.splitlines():
        if line.lstrip().startswith("0% "):
            half = line[: len(line) // 2]
            return sum(ch in "▁▂▃▄▅▆▇█" for ch in half)
    return 0


def live_checks():
    pfx = start(100, 30, "live")
    s = wait_for(lambda s: CPU_LINE.search(s) is not None, timeout=4)
    save("live-100x30", s if s is not None else cap())
    record("live: first CPU reading within 4s", s is not None, "" if s else repr(cap()))
    s = s or ""
    record("live: LIVE label, no demo label", "LIVE" in s and "DEMO" not in s and "not live" not in s)
    record("live: no demo rows", "DEMO" not in s and all(row(s, n) is None for n in ("worker", "editor", "helper")))
    m = CPU_LINE.search(s)
    record("live: CPU now and peak in 0..100", m is not None and 0 <= int(m.group(1)) <= int(m.group(2)) <= 100, m and m.group(0))
    m = MEM_LINE.search(s)
    total = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / (1 << 30)
    want = vm_used_gib()
    record("live: MEM total matches hw.memsize", m is not None and int(m.group(2)) == round(total), f"{m and m.group(0)} want {total:.0f}")
    record("live: MEM used within 1 GiB of vm_stat", m is not None and abs(float(m.group(1)) - want) < 1.0, f"{m and m.group(1)} want {want:.1f}")
    first = bar_cells(s)
    s = wait_for(lambda s: bar_cells(s) >= first + 2, timeout=5)
    record("live: chart grows by one sample per second", s is not None, f"{first} -> {bar_cells(cap())}")
    resize(40, 12)
    s = wait_for(lambda s: any(l.startswith("CPU ") for l in s.splitlines()) and any(l.startswith("MEM ") for l in s.splitlines()))
    save("live-40x12", s if s is not None else cap())
    record("live: stacked at 40x12", s is not None, "" if s else repr(cap()))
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


def tree_checks():
    """Live tree against a known pair: the runner shell and its /bin/sleep child."""
    pfx = start(100, 30, "tree", kid=True)
    try:
        s = wait_for(lambda s: detail(s) is not None, timeout=4)
        zmon, runner, kid = read(pfx + ".pid"), read(pfx + ".ppid"), read(pfx + ".kid")
        save("tree-start", s)
        d = detail(s)
        record("tree: starts on zmon, ppid = runner shell", d is not None and d[:2] == (zmon, runner), f"{d} want {zmon}/{runner}")
        record("tree: header", s is not None and re.search(r"PROCESS +CPU% +MEM +UP", s) is not None)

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

        keys("h")  # expanded parent: h collapses it
        s = wait_for(lambda s: row(s, "zmon") is None and "▸" in s)
        record("tree: h collapses, zmon row hidden", s is not None and detail(s)[0] == runner)
        keys("Enter")
        s = wait_for(lambda s: row(s, "zmon") is not None)
        record("tree: enter expands again", s is not None)

        keys("g")
        s = wait_for(lambda s: (d := detail(s)) is not None and d[0] == 0)
        save("tree-kernel", s)
        r = row(s, "kernel_task")
        record("tree: no access shows '-', not 0", s is not None and "metrics: no access" in s and r is not None and r[1:3] == ("-", "-"), str(r))

        resize(34, 14)
        s = wait_for(lambda s: re.search(r"PROCESS +CPU% +MEM\s*$", s, re.M) is not None and (d := detail(s)) is not None and d[3] is not None)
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


def main():
    setup()

    pfx = start(100, 30, "wide", args=DEMO)
    s = wait_for("1H CHANGE")
    save("100x30", s)
    record("first frame at 100x30", s is not None)
    s = s or ""
    record("demo label visible", "DEMO DATA" in s and "not live" in s)
    record("CPU readout: now 22%, peak 81%", "CPU 22%  peak 81%" in s)
    record("MEM readout: 9.4 GiB, +1.4 GiB", "MEM 9.4 GiB  +1.4 GiB in window" in s)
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

    live_checks()
    tree_checks()

    tmux("kill-server", check=False)
    failed = [n for n, ok in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed; screens in {OUT}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    try:
        main()
    finally:
        subprocess.run(["tmux", "-L", SOCK, "kill-server"], capture_output=True)
