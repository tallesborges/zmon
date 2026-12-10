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
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("ZMON_BIN", os.path.join(ROOT, "build", "zmon"))
SOCK = f"zmon-pty-{os.getpid()}"
OUT = os.environ.get("ZMON_SCREENS") or tempfile.mkdtemp(prefix="zmon-pty.")
# Every zmon these tests start (and the private tmux server) saves scan counts here, never
# in ~/Library/Caches/zmon.
CACHE = os.path.join(OUT, "zmon-cache")
os.environ["ZMON_CACHE_DIR"] = CACHE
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


def tiles_at(s, cols=140):
    """The wide tiles of a live screen (CPU, MEM, swap, DISK free, DISK io; from 135
    columns): per tile (label, big number, second context row, line row), or None.
    Boxed (rows 0-5): the label is the title and the context from the top border ("CPU
    peak 39%"), the rest inside. Bare (rows 0-4): as drawn."""
    lines = (s or "").splitlines()
    if len(lines) < 6:
        return None
    n = 5
    if lines[0].startswith("╭─ CPU"):
        w = cols // n
        out = []
        for i in range(n):
            x = i * w
            bw = cols - x if i == n - 1 else w
            top = lines[0].ljust(cols)[x:x + bw]
            m = re.match(r"^╭─ (.+?) ─+ (.+?) ─╮$", top) or re.match(r"^╭─ (.+?) ─+╮$", top)
            label = (m.group(1) + (" " + m.group(2) if m.lastindex == 2 else "")) if m else ""
            inner = [l.ljust(cols)[x + 2:x + bw - 2] for l in lines[1:5]]
            out.append({"label": label, "big": big_decode(inner[0:3], 0), "ctx2": inner[2], "line": inner[3]})
        return out
    tw = (cols - 3 * (n - 1)) // n
    xs = [i * (tw + 3) for i in range(n)]
    out = []
    for x in xs:
        seg = [l.ljust(cols)[x:x + tw] for l in lines[:5]]
        out.append({"label": seg[0], "big": big_decode(seg[1:4], 0), "ctx2": seg[3], "line": seg[4]})
    return out


def live_checks():
    """Plain zmon: the tiles band, against the system."""
    pfx = start(140, 30, "live")
    s = wait_for(lambda s: (t := tiles_at(s)) is not None and t[0]["big"] not in (None, "-"), timeout=4)
    save("live-140x30", s if s is not None else cap())
    record("live: plain zmon opens with tiles; the first CPU reading within 4s", s is not None, "" if s else repr(cap()))
    s = s or ""
    lines = s.splitlines()
    t = tiles_at(s)
    record("live: row 0 is the boxed tiles' top borders, no title line", bool(lines) and lines[0].startswith("╭─ CPU ") and "╮╭─ MEM " in lines[0] and "╮╭─ swap " in lines[0] and "╮╭─ DISK free " in lines[0] and "╮╭─ DISK io " in lines[0], lines[0] if lines else "")
    record("live: the list frame under the band carries the views and the count", len(lines) > 7 and re.match(r"^╭─ 1 Processes   2 Disk ─+ \d+ processes ─╮$", lines[6]) is not None and lines[7].startswith("│ PROCESS"), lines[6] if len(lines) > 6 else "")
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
    mw = len(t[1]["line"]) if t else 24
    record("live: MEM meter filled to the percent", pct is not None and abs(filled - pct / 100 * mw) <= 1.5, f"{filled}/{mw} cells for {pct}%")
    sw = subprocess.run(["sysctl", "vm.swapusage"], capture_output=True, text=True).stdout
    used = float(re.search(r"used = ([\d.]+)M", sw).group(1))
    swap_total = float(re.search(r"total = ([\d.]+)M", sw).group(1))
    shown_s = t[2]["big"] if t else None
    shown = None if shown_s is None else 0.0 if shown_s == "0" else float(shown_s[:-1]) * (1024 if shown_s.endswith("G") else 1)
    record("live: swap matches sysctl vm.swapusage", shown is not None and abs(shown - used) <= max(64, used * 0.06), f"{shown_s} want {used:.0f} MiB")
    want_ceil = max(1, math.ceil(max(swap_total, used) / 1024))
    record("live: swap scale = swap file size in whole GiB", t is not None and t[2]["ctx2"].rstrip().endswith(f"of {want_ceil}G"), f"{t and t[2]['ctx2'].strip()} want of {want_ceil}G")
    ep = [re.search(r"([EP]) +(\d+)%", l) for l in lines[1:3]] if len(lines) > 3 else []
    ncl = {k: int(subprocess.run(["sysctl", "-n", f"hw.perflevel{i}.logicalcpu"], capture_output=True, text=True).stdout or 0) for i, k in ((0, "P"), (1, "E"))}
    if ncl["E"] > 0 and ncl["P"] > 0:
        record("live: CPU tile: E and P shares beside the number, each 0..100", len(ep) == 2 and all(ep) and [m.group(1) for m in ep] == ["E", "P"] and all(0 <= int(m.group(2)) <= 100 for m in ep), str([l[:30] for l in lines[1:3]]))
        cpu_now = int(t[0]["big"][:-1]) if t and t[0]["big"] and t[0]["big"].endswith("%") else None
        if cpu_now is not None and len(ep) == 2 and all(ep):
            mix = (int(ep[0].group(2)) * ncl["E"] + int(ep[1].group(2)) * ncl["P"]) / (ncl["E"] + ncl["P"])
            record("live: E and P shares, weighted by core count, give the total (within 3 points)", abs(mix - cpu_now) <= 3, f"E {ep[0].group(2)} P {ep[1].group(2)} -> {mix:.1f} vs {cpu_now}")
    io = t[4] if t else None
    record("live: DISK io: busy % as the number, read time per op (or no reads) in the title", io is not None and io["label"].startswith("DISK io") and re.search(r"read \d+\.\d\d ms|no reads", io["label"]) is not None and io["big"] is not None and io["big"].endswith("%"), str(io and (io["label"], io["big"])))
    io_rows = [lines[r][4 * 28 + 2:].rstrip(" │") for r in (1, 2, 3)] if len(lines) > 4 else []
    record("live: DISK io: R and W MB/s beside the number", len(io_rows) == 3 and re.search(r"R +\d+(\.\d)?$", io_rows[0]) is not None and re.search(r"W +\d+(\.\d)?$", io_rows[1]) is not None and io_rows[2].endswith("MB/s"), str(io_rows))
    hdr = next((unframe(l) for l in lines if unframe(l).startswith(" PROCESS ")), "")
    record("live: the list has WAIT and DISK between CPU and MEM", re.search(r"CPU(%| ↓) +WAIT +DISK +MEM", hdr) is not None, hdr)
    body = [unframe(l) for l in lines]
    hi = next((i for i, l in enumerate(body) if l.startswith(" PROCESS ")), None)
    end = next((i for i in range(hi + 1, len(body)) if body[i].startswith("╰")), len(body)) if hi is not None else 0
    cells = [io_cells(body, i) for i in range(hi + 1, end) if body[i].strip()] if hi is not None else []
    record("live: WAIT and DISK cells are empty when calm, never 0; · or a value otherwise", cells and all(c is not None and all(v == "" or v in ("·", "-") or re.fullmatch(r"\d+(\.\d)?(ms|s|M|G)", v) for v in c) for c in cells) and any(c == ("", "") for c in cells), str(cells[:6]))
    keys("s")  # scan is hidden: s does nothing
    time.sleep(0.4)
    record("live: s starts no hidden scan", "SCAN" not in cap() and threads(pfx) == 1, str(threads(pfx)))
    cells = lambda s: sum(is_braille(ch) for ch in (tiles_at(s) or [{"line": ""}])[0]["line"])
    first = cells(s)
    s = wait_for(lambda s: cells(s) >= first + 1, timeout=5)
    record("live: CPU line grows from the right as samples arrive", s is not None, f"{first} -> {cells(cap())}")
    framed_at = lambda ls, y: len(ls) > y + 1 and ls[y].startswith("╭─ 1 Processes") and unframe(ls[y + 1]).startswith(" PROCESS")
    mini = lambda s, w: (ls := s.splitlines()) and len(ls) > 5 and re.match(r"^CPU \d+% .*│MEM \d+%", ls[0]) is not None and re.match(r"^swap \S+ .*│DISK (\S+)", ls[2]) is not None \
        and len(ls[0]) <= w and framed_at(ls, 4)
    compact5 = lambda s: (ls := s.splitlines()) and len(ls) > 5 and re.match(r"^╭─ CPU \d+% ─+╮╭─ MEM \d+% ─+╮╭─ swap \S+ ─+╮╭─ DISK \S+ ─+╮╭─ DISK io (\d+%|-) ─+╮$", ls[0]) is not None \
        and re.match(r"^│ E \d+% · P \d+% +│", ls[1]) is not None and framed_at(ls, 4)
    resize(90, 30)
    s = wait_for(lambda s: compact5(s), timeout=3)
    save("live-90x30", s if s is not None else cap())
    record("live: 90 cols: 5 compact boxes (CPU with E and P), then the list frame", s is not None, "" if s else repr(cap()))
    boxed3 = lambda s: (ls := s.splitlines()) and len(ls) > 9 and re.match(r"^╭─ CPU \d+% ─+╮╭─ MEM \d+% ─+╮╭─ swap \S+ ─+╮$", ls[0]) is not None \
        and re.match(r"^╭─ DISK \S+ ─+╮╭─ DISK io \S+ ─+╮$", ls[4]) is not None and framed_at(ls, 8)
    resize(60, 30)
    s = wait_for(lambda s: boxed3(s), timeout=3)
    save("live-60x30", s if s is not None else cap())
    record("live: 60 cols: compact boxes 3 per row (CPU MEM swap / DISK, DISK io), then the list frame", s is not None, "" if s else repr(cap()))
    boxed2 = lambda s: (ls := s.splitlines()) and len(ls) > 13 and re.match(r"^╭─ CPU \d+% ─+╮╭─ MEM \d+% ─+╮$", ls[0]) is not None \
        and re.match(r"^╭─ swap \S+ ─+╮╭─ DISK \S+ ─+╮$", ls[4]) is not None and re.match(r"^╭─ DISK io \S+ ─+╮$", ls[8]) is not None and framed_at(ls, 12)
    resize(44, 34)
    s = wait_for(lambda s: boxed2(s), timeout=3)
    save("live-44x34", s if s is not None else cap())
    record("live: 44 cols: compact boxes 2 per row (CPU MEM / swap DISK / DISK io), then the list frame", s is not None, "" if s else repr(cap()))
    mini = lambda s, w: (ls := s.splitlines()) and len(ls) > 7 and re.match(r"^CPU \d+% .*│MEM \d+%", ls[0]) is not None and re.match(r"^swap \S+ .*│DISK (\S+)", ls[2]) is not None \
        and ls[4].startswith("DISK io ") and len(ls[0]) <= w and framed_at(ls, 6)
    resize(40, 14)
    s = wait_for(lambda s: mini(s, 40), timeout=3)
    save("live-40x14", s if s is not None else cap())
    record("live: 40x14: short: the bare band 2 per row, then the list frame", s is not None, "" if s else repr(cap()))
    resize(22, 14)
    s = wait_for(lambda s: (ls := s.splitlines()) and len(ls) > 7 and re.match(r"^CPU \d+% .*│MEM \d+%", ls[0]) is not None and re.match(r"^[━─]", ls[6]) is not None and ls[7].startswith(" PROCESS"), timeout=3)
    save("live-22x14", s if s is not None else cap())
    record("live: 22 cols: the bare band keeps the percents; below 30 the list is bare under the rule", s is not None, "" if s else repr(cap()))
    resize(40, 10)
    s = wait_for(lambda s: (ls := s.splitlines()) and len(ls) > 4 and [l[:4] for l in ls[:3]] == ["CPU ", "MEM ", "swap"] and "│ disk " in ls[2] and framed_at(ls, 3), timeout=3)
    save("live-40x10", s if s is not None else cap())
    record("live: 40x10: too short for the 2x2 band: the 3-row ticker with disk, then the list frame", s is not None, "" if s else repr(cap()))
    keys("q")
    code, same = exited(pfx)
    record("live: q exits 0, termios restored", code == "0" and same, f"exit={code}")


def read(path):
    with open(path) as f:
        return int(f.read().strip())


SEL_TITLE = re.compile(r"^╭─ (.+?)  pid (\d+) ─.*╮$")


def selected_panel(screen):
    """The Selected panel under the process list: (name, pid, inner rows) or None."""
    lines = (screen or "").splitlines()
    for n, l in enumerate(lines):
        m = SEL_TITLE.match(l)
        if m and n > 0 and lines[n - 1].startswith("╰"):
            rows = []
            for r in lines[n + 1:]:
                if not r.startswith("│"):
                    break
                rows.append(r[2:-1].rstrip())
            return m.group(1), int(m.group(2)), rows
    return None


def detail(screen):
    """The selected process: (pid, ppid, children, uptime, rest), from the Selected panel,
    the list frame's bottom border, or a bare detail line; with a narrow pane cutting
    the text, None for what is cut."""
    sp = selected_panel(screen)
    if sp is not None:
        text = " · ".join(sp[2])
        up = re.search(r"\bup (\d+[dhms](?: \d+[dhms])?)", text)
        kids = re.search(r"\b(\d+) child(?:ren)?\b", text)
        ppid = re.search(r"\bppid (\d+)", text)
        return sp[1], int(ppid.group(1)) if ppid else None, int(kids.group(1)) if kids else None, up.group(1).replace(" ", "") if up else None, text
    for line in (screen or "").splitlines():
        line = re.sub(r"^╰─ ", "", line)
        # In the tree, "· self … · desc … · tree …" (and coverage notes) sit after up.
        m = re.match(r"pid (\d+) · up (\S+)(?: · self .+?)? · (\d+) child(?:ren)? · ppid (\d+)(.*)", line)
        if m:
            return int(m.group(1)), int(m.group(4)), int(m.group(3)), m.group(2), m.group(5)
        m = re.match(r"pid (\d+)(?: · up (\S+))?", line)
        if m:
            return int(m.group(1)), None, None, m.group(2), ""
    return None


def unframe(line):
    """A row of the framed process list without its frame sides, so its columns are as
    in a bare list (col 0: the gutter)."""
    if line.startswith("│"):
        line = line[1:]
        if line.endswith("│"):
            line = line[:-1]
    return line


def unframe_st(row):
    """unframe for a styled row."""
    if row and row[0][0] == "│":
        row = row[1:]
        if row and row[-1][0] == "│":
            row = row[:-1]
    return row


def list_frame(screen):
    """The process list's frame: (top row, bottom row, title line) or None."""
    lines = (screen or "").splitlines()
    top = next((n for n, l in enumerate(lines) if re.match(r"^╭─ 1 Processes   2 Disk ", l)), None)
    if top is None:
        return None
    bot = next((n for n in range(top + 1, len(lines)) if lines[n].startswith("╰")), None)
    return top, bot, lines[top]


CURSOR = "▌"
BAR_RUN = re.compile(r" [█▉▊▋▌▍▎▏#]+(?= |$)")


def norm(line):
    """A process-list row without its gutter (col 0: the cursor mark or a space) and
    without its memory bar, so the cells parse as before."""
    line = unframe(line)
    if line[:1] in (" ", CURSOR, ">"):
        line = line[1:]
    return BAR_RUN.sub("", line)


IO_HDR = re.compile(r"(WAIT(?: ↓)?) +(DISK(?: ↓)?)")


def io_span(lines):
    """Columns [a, b) of the WAIT and DISK cells, from the list header; None without them.
    WAIT and DISK are 7 columns each, right-aligned; their cells can be empty."""
    for l in lines:
        if "PROCESS" in l and (m := IO_HDR.search(l)):
            return m.end(1) - 7, m.end(2)
    return None


def strip_io(lines):
    """The lines without the WAIT and DISK cells, so the other cells split as before."""
    sp = io_span(lines)
    return list(lines) if sp is None else [l[:sp[0]] + l[sp[1]:] for l in lines]


def io_cells(lines, i):
    """(wait, disk) cell text of row i, stripped; None without the columns."""
    sp = io_span(lines)
    if sp is None:
        return None
    cell = lines[i].ljust(sp[1])[sp[0]:sp[1]]
    return cell[:7].strip(), cell[7:].strip()


def row(screen, name):
    """Cells of the first tree row named `name`: (indent, cpu, mem, up)."""
    for line in map(norm, strip_io((screen or "").splitlines())[2:]):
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
    lines = [unframe(l) for l in cap().splitlines()]
    sel = next((i for i, l in enumerate(lines) if l.startswith(CURSOR)), None)
    return lines, sel


def to_bytes(v):
    m = re.fullmatch(r"(?:R )?(\d+(?:\.\d+)?)([KMG])", v)
    return None if m is None else float(m.group(1)) * {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}[m.group(2)]


def list_rows(lines):
    """(name, cpu, mem) of each flat-list row (100 cols: name, CPU, MEM, UP), from the
    line after the header to the detail line."""
    lines = strip_io([unframe(l) for l in lines])
    h = next((i for i, l in enumerate(lines) if l.startswith(" PROCESS ")), None)
    if h is None:
        return None, []
    has_pid, has_user = " PID " in lines[h], " USER " in lines[h]
    out = []
    for l in lines[h + 1:]:
        if l.startswith("pid ") or l.startswith("╰") or l.startswith("╭"):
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


WRITER = """
import os, sys, time
p, end, buf = sys.argv[1], time.time() + float(sys.argv[2]), b"z" * (1 << 20)
try:
    while time.time() < end:
        fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        for _ in range(64):
            os.write(fd, buf)
        os.fsync(fd)
        os.close(fd)
finally:
    if os.path.exists(p):
        os.unlink(p)
"""


def io_value(v):
    """A WAIT or DISK cell as a number (ms or MB/s); empty is 0; None for "·" or "-"."""
    if v in ("·", "-"):
        return None
    if v == "":
        return 0.0
    m = re.fullmatch(r"(\d+(?:\.\d+)?)(ms|s|M|G)", v)
    if m is None:
        return None
    return float(m.group(1)) * {"ms": 1, "s": 1000, "M": 1, "G": 1000}[m.group(2)]


def order_of(rows):
    """Each row's PID (its name when the pane has no PID column): a busy Mac can show
    several processes with one name, and those would drop out of common_order."""
    return [r[3] if r[3] is not None else r[0] for r in rows]


def common_order(a, b):
    """Keys unique in both lists and in both, in each list's order."""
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
        record("sort: starts as a flat list, MEM ↓ in the header", h is not None and re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?MEM ↓ +UP", lines[h]) is not None
               and not any(re.match(r"^ *[▸▾] ", l) for l in lines[h + 1:]) and "t tree" in lines[-1], lines[h] if h is not None else "")
        # The start screen can be a refresh after the first rank, so check the order right
        # after m (same key: reranks now).
        _, mrows, tries = sort_now("m", r"PROCESS +(?:PID +(?:USER +)?)?CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?MEM ↓ +UP", 1)
        record("sort: m ranks by MEM at once, highest first, unknown last", len(mrows) > 10 and ordered([r[2] for r in mrows], to_bytes), f"{tries} tries: {[r[2] for r in mrows][:12]}")
        record("sort: selection starts on the top row", sel is not None and h is not None and sel == h + 1, f"{sel} vs {h}")

        # c ranks at once. The values refresh each second but the order only every 5 s, so
        # the CPU column is in order only until the next refresh: retry if one came first.
        # CPU is unknown until the second sample; wait for it, or the order says nothing.
        wait_for(lambda s: sum(r[1] != "-" for r in list_rows(s.splitlines())[1]) >= 5, timeout=4)
        lines, rows, tries = sort_now("c", r"PROCESS +(?:PID +(?:USER +)?)?CPU ↓ +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?MEM +UP", 1)
        save("sort-cpu", "\n".join(lines))
        record("sort: c sorts by CPU at once, unknown last", sum(r[1] != "-" for r in rows) >= 5 and ordered([r[1] for r in rows], float), f"{tries} tries: {[r[1] for r in rows][:12]}")
        record("sort: c does not start or show a scan", "SCAN" not in lines[0] and threads(pfx) == 1)

        # Cadence, with a CPU burner started now: it is new, so it is placed by its first
        # value (no CPU yet: at the bottom, off screen) and held there until a rerank, when
        # it moves up among the busiest rows. That makes the rerank visible on any machine.
        # Other busy processes can outrank it, so only "on screen" is asserted, by PID.
        before = order_of(rows)
        burner = subprocess.Popen(["/usr/bin/yes"], stdout=subprocess.DEVNULL)
        spawned.append(burner)
        time.sleep(2.5)
        _, rows2 = list_rows(cap_marked()[0])
        same = common_order(before, order_of(rows2))
        on_screen = lambda rows: burner.pid in [r[3] for r in rows]
        record("sort: order held over 2 refreshes, burner off screen", same[0] == same[1] and len(same[0]) >= 8 and rows2 and not on_screen(rows2), f"{len(same[0])} rows, top {rows2[0][0] if rows2 else None}")
        seen = []
        for _ in range(4):
            keys("j")
            time.sleep(1.2)
            _, r = list_rows(cap_marked()[0])
            seen.append(on_screen(r))
        lines3, _ = cap_marked()
        record("sort: j every 1.2 s holds the rerank past 5 s", seen == [False] * 4, str(seen))
        # The selected row keeps its screen row through a rerank, so the burner can rank
        # above it out of view; g (first row) shows the rank.
        d = detail("\n".join(lines3))
        time.sleep(6.5)  # the hold ends 5 s after the last j; the next sample reranks
        dd = detail(cap())
        record("sort: selection kept through the rerank", dd is not None and d is not None and dd[0] == d[0], f"{d and d[0]} -> {dd and dd[0]}")
        keys("g")
        s = wait_for(lambda s: on_screen(list_rows(s.splitlines())[1]), timeout=1)
        r = list_rows((s or cap()).splitlines())[1]
        at = next((i for i, x in enumerate(r) if x[3] == burner.pid), None)
        record("sort: reranked 5 s after the last j (burner up on screen)", s is not None, f"burner row {at} of {len(r)}; above it {[(x[0], x[1]) for x in r[:at]] if at else []}")
        burner.kill()
        lines, rows, tries = sort_now("c", r"PROCESS +(?:PID +(?:USER +)?)?CPU ↓ +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?MEM +UP", 1)
        record("sort: c again (same key) reranks at once", ordered([r[1] for r in rows], float), f"{tries} tries")

        # w and d rank by WAIT and by DISK (read + write) at once, unknown ("·", "-") last.
        # A disposable writer (fsync'd writes to a file under OUT) must come up on screen
        # with d, from wherever it was. Another busy disk user can outrank it.
        wpath = os.path.join(OUT, "zqx-writer.bin")
        writer = subprocess.Popen([sys.executable, "-c", WRITER, wpath, "20"])
        spawned.append(writer)
        time.sleep(3)
        for key, name, col in (("w", "WAIT", 0), ("d", "DISK", 1)):
            got = None
            for tries in range(1, 6):
                keys(key)
                wait_for(lambda s: f"{name} ↓" in s, timeout=1)
                time.sleep(0.15)
                lines, _ = cap_marked()
                h, rows = list_rows(lines)
                cells = [io_cells(lines, i) for i in range(h + 1, h + 1 + len(rows))] if h is not None else []
                vals = [io_value(c[col]) for c in cells if c is not None]
                if vals and ordered([v if v is not None else "-" for v in vals], float):
                    got = (lines, rows, vals)
                    break
                time.sleep(0.3)
            record(f"sort: {key} sorts by {name} at once ({name} ↓), unknown last", got is not None, f"{tries} tries: {vals[:10]}")
            if key == "d":
                save("sort-disk", "\n".join(got[0] if got else cap_marked()[0]))
                at = next((i for i, r in enumerate(got[1]) if r[3] == writer.pid), None) if got else None
                record("sort: d puts the disposable writer on screen, in DISK order", at is not None, f"writer {writer.pid} at row {at}; above it {[r[0] for r in got[1][:at]] if at else []}")
        writer.kill()
        writer.wait()
        if os.path.exists(wpath):
            os.unlink(wpath)
        keys("c")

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
        s = wait_for(lambda s: re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?TREE MEM ↓ +UP", s) is not None and tree_line(s, "sleep") is not None and tree_line(s, "zmon") is not None)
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
        record("tree: header", s is not None and re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?TREE MEM ↓ +UP", s) is not None and "t list" in s)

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
        s = wait_for(lambda s: re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?TREE ↓\s*│?$", s, re.M) is not None and (d := detail(s)) is not None and d[3] is not None)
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


def threads_down_to(pfx, n, timeout=3.0):
    """zmon's thread count once it is n (or after the timeout): a finished thread can
    take a moment to exit after the screen shows its result, longer on a busy Mac."""
    end = time.monotonic() + timeout
    while (got := threads(pfx)) != n and time.monotonic() < end:
        time.sleep(0.05)
    return got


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
        nm = os.path.basename(comm.strip())  # zmon shows the full executable name
        users.setdefault(nm, []).append(user)
    for nm, us in sorted(users.items()):
        if len(us) >= 2 and me not in us and re.fullmatch(r"[A-Za-z0-9_.-]{3,64}", nm):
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
    pids, spawned = [], []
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
        save("search-start", s if s is not None else cap())
        parent = read(OUT + "/search.parent")
        dups = sorted([read(OUT + "/search.dup1"), read(OUT + "/search.dup2")])
        go = read(OUT + "/search.go")
        pids = [parent, *kids_of(parent), *dups, go]
        if s is None:
            record("search: start: the tree on the runner's children, zqx-parent collapsed", False, "screen saved as search-start")
            return
        leaf = child_of(parent)
        pids = [parent, leaf, *dups, go]
        start_sel = detail(s)[0]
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
echo "start $n $ZQX_T $$ $LC_ALL $*" >> "$d/log"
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


# The fake ps is this program, which notes the time first and then runs the script: the
# start-up of a shell and a timer program can take a second on a busy Mac and would shift
# the logged start of one query against the next. With no arguments it only exits: the
# first run of a new binary takes about 0.3 s more (macOS checks it), so fake_ps runs it
# once before zmon does.
STAMP_C = r"""
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <unistd.h>
int main(int argc, char **argv) {
    struct timeval tv;
    char t[32];
    char *args[64] = {"/bin/sh", SCRIPT};
    if (argc < 2) return 0;
    gettimeofday(&tv, 0);
    snprintf(t, sizeof t, "%ld.%03d", (long)tv.tv_sec, (int)(tv.tv_usec / 1000));
    setenv("ZQX_T", t, 1);
    for (int i = 1; i < argc && i < 62; i++) args[i + 1] = argv[i];
    execv("/bin/sh", args);
    return 127;
}
"""


def fake_ps(mode):
    d = tempfile.mkdtemp(prefix="zmon-fakeps.", dir=OUT)
    path = os.path.join(d, "ps")
    with open(path + ".sh", "w") as f:
        f.write(FAKE_PS.replace("@DIR@", d))
    with open(path + ".c", "w") as f:
        f.write(STAMP_C)
    subprocess.run(["cc", f"-DSCRIPT=\"{path}.sh\"", "-o", path, path + ".c"], check=True)
    subprocess.run([path], check=True)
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
    lines = strip_io(lines)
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
        # dt is measured inside the fake ps, right after its exec; zmon measures from its
        # spawn, so allow 12%.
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
    # zmon shows whole MiB (rounded) from a query up to 5 s older than this one: allow the
    # rounding's half MiB on top of 10% for the change in between.
    record("psreal: launchd RSS within 10% of /bin/ps, plus the rounding", shown is not None and abs(shown - rss) <= rss * 0.1 + (1 << 19), f"{c and c[2]} vs {rss / (1 << 20):.1f}M")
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


TREE_MEM = re.compile(r"\bself ((?:R )?\S+) · desc ((?:R )?\S+) · tree ((?:R )?\S+)")


def tree_detail(screen):
    m = TREE_MEM.search(screen or "")
    return m.groups() if m else None


def fam_lines(screen):
    """(indent, marker, tree mem) of each zqx-fam row, top to bottom."""
    out = []
    for line in map(norm, strip_io((screen or "").splitlines())):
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
        record("treemem: list shows MEM per process, no tree detail", s is not None and re.search(r"PROCESS +(?:PID +(?:USER +)?)?CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?MEM ↓ +UP", s) is not None and tree_detail(s) is None)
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


def e_color_checks():
    """The E share's color: green, yellow from 80%, red from 95% (P keeps the CPU colors:
    yellow from 50%, red from 75%). Checked now, then with six background-priority yes
    processes, which fill the E-cores."""
    pfx = start(140, 30, "ecolor", env="-u NO_COLOR LANG=en_US.UTF-8")
    want = lambda v, warn, hot: "fg31" if v >= hot else "fg33" if v >= warn else "fg32"
    yes = []

    def check(label):
        s = wait_for(lambda s: len(s.splitlines()) > 3 and re.search(r"E +\d+%", s.splitlines()[1]) and re.search(r"P +\d+%", s.splitlines()[2]), timeout=4)
        raw = tmux("capture-pane", "-e", "-p", "-t", "s")
        st = styled(raw)
        lines = [''.join(ch for ch, _ in r) for r in st]
        got = []
        for y, key, warn, hot in ((1, "E", 80, 95), (2, "P", 50, 75)):
            m = re.search(key + r" +(\d+)%", lines[y]) if len(lines) > y else None
            a = attrs_at(st, y, m.start(1), m.end(1) + 1) if m else None
            got.append((key, m and int(m.group(1)), a is not None and m is not None and want(int(m.group(1)), warn, hot) in a))
        record(f"ecolor: {label}: E green < 80%, yellow < 95%, red from 95%; P by the CPU colors", s is not None and all(ok for *_, ok in got), str([g[:2] for g in got]))
        return got

    try:
        check("now")
        yes = [subprocess.Popen(["taskpolicy", "-b", "/usr/bin/yes"], stdout=subprocess.DEVNULL) for _ in range(6)]
        time.sleep(3)
        got = check("E-cores full (6 background yes)")
        record("ecolor: with 6 background yes the E share is at least 95% (red)", got[0][1] is not None and got[0][1] >= 95, str(got[0][:2]))
        keys("q")
        exited(pfx)
    finally:
        for p in yes:
            p.kill()
            p.wait()


def mem_level():
    """kern.memorystatus_vm_pressure_level: 1 normal, 2 warn, 4 critical."""
    return int(subprocess.run(["sysctl", "-n", "kern.memorystatus_vm_pressure_level"], capture_output=True, text=True).stdout.strip())


def free_color(avail, total):
    """The DISK free color: red below 5% or 15G free, yellow below 10% or 35G."""
    pct = 100 * avail / total
    return "fg31" if pct < 5 or avail < 15 * (1 << 30) else "fg33" if pct < 10 or avail < 35 * (1 << 30) else "fg32"


def mem_disk_color_checks():
    """The MEM value and meter in the memory pressure color (green normal, yellow warn,
    red critical, read from the same sysctl) and the DISK free value and meter in the free
    space color (against df on the home folder), in the wide boxes (140), the compact
    boxes (104), and the ticker. The labels keep MEM blue and DISK in the volume color."""
    pfx = start(140, 30, "memcolor", env="-u NO_COLOR LANG=en_US.UTF-8")
    want_mem = lambda: {1: "fg32", 2: "fg33", 4: "fg31"}.get(mem_level())
    total, _, avail, _ = df_k(os.path.expanduser("~"))
    want_disk = free_color(avail, total)

    def grab(ready):
        for _ in range(3):
            before = want_mem()
            s = wait_for(ready, timeout=4)
            st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
            if want_mem() == before:
                return s, st, before
        return s, st, None

    def has(st, y, x0, x1, color):
        a = attrs_at(st, y, x0, x1)
        return a is not None and color in a, a

    s, st, wm = grab(lambda s: (t := tiles_at(s, 140)) is not None and t[1]["big"] not in (None, "-") and t[3]["big"] not in (None, "-"))
    w = 140 // 5
    for name, i, color in (("MEM", 1, wm), ("DISK free", 3, want_disk)):
        x = i * w
        big_ok, big_a = has(st, 1, x + 2, x + w - 2, color)
        line_ok, line_a = has(st, 4, x + 2, x + w - 2, color)
        record(f"memcolor 140: {name} number and meter are {color}", s is not None and big_ok and line_ok, f"{big_a} {line_a}")
    lab_m = attrs_at(st, 0, w + 3, w + 6) or set()
    lab_d = attrs_at(st, 0, 3 * w + 3, 3 * w + 7) or set()
    record("memcolor 140: labels keep MEM blue and DISK in the volume color (109)", "fg34" in lab_m and "fg:109" in lab_d, f"{lab_m} {lab_d}")

    resize(104, 30)
    s, st, wm = grab(lambda s: re.search(r"MEM \d+%", s.splitlines()[0]) and re.search(r"DISK [\d.]+[GMT]", s.splitlines()[0]))
    top = s.splitlines()[0] if s else ""
    for name, rx, i, color in (("MEM", r"MEM (\d+%)", 1, wm), ("DISK", r"DISK ([\d.]+[GMT])", 3, want_disk)):
        m = re.search(rx, top)
        x = i * (104 // 5)
        big_ok, big_a = has(st, 0, m.start(1), m.end(1), color) if m else (False, None)
        line_ok, line_a = has(st, 2, x + 2, x + 104 // 5 - 2, color)
        record(f"memcolor 104: compact {name} number and meter are {color}", big_ok and line_ok, f"{big_a} {line_a}")

    keys("v")
    s, st, wm = grab(lambda s: re.search(r"MEM +\d+%", s.splitlines()[0]) and re.search(r"disk [\d.]+[GMT] free", s.splitlines()[0]))
    top = s.splitlines()[0] if s else ""
    m = re.search(r"MEM +(\d+%)", top)
    d = re.search(r"disk ([\d.]+[GMT]) free", top)
    mem_ok, mem_a = has(st, 0, m.start(1), m.end(1), wm) if m else (False, None)
    meter_ok, meter_a = has(st, 0, m.start() + 9, m.start() + 13, wm) if m else (False, None)
    disk_ok, disk_a = has(st, 0, d.start(1), d.end(1), want_disk) if d else (False, None)
    record(f"memcolor ticker: MEM number and meter {wm}, disk free {want_disk}", mem_ok and meter_ok and disk_ok, f"{mem_a} {meter_a} {disk_a}")
    keys("q")
    exited(pfx)


PE_RE = re.compile(r"\bcpu ([\d.]+)% · P ([\d.]+)% E ([\d.]+)%")


def pe_checks():
    """The Selected panel's P/E split of a process's CPU: a normal-priority yes mostly on
    P cores, a background-priority yes on E cores only, an idle child with no split, and
    another user's busy process (WindowServer) as P/E ·. Nothing on a Mac with one kind
    of core."""
    two = subprocess.run(["sysctl", "-n", "hw.nperflevels"], capture_output=True, text=True).stdout.strip() == "2"
    busy = [subprocess.Popen(["/usr/bin/yes"], stdout=subprocess.DEVNULL), subprocess.Popen(["taskpolicy", "-b", "/usr/bin/yes"], stdout=subprocess.DEVNULL)]
    pfx = start(104, 51, "pe", kid=True)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        if not two:
            goto_pid(busy[0].pid)
            s = wait_for(lambda s: re.search(r"\bcpu [\d.]+%", s) is not None, timeout=4)
            record("pe: one kind of core: no P/E split", s is not None and " P/E" not in s and PE_RE.search(s) is None)
            return
        got = {}
        for label, p, ok in (
            # With free P cores the normal one runs there (99% in a quiet run); a loaded
            # Mac moves it to E cores too, so only "it can reach P cores" is asserted.
            ("normal priority: some of its CPU on P cores", busy[0], lambda c, pp, e: pp > 0),
            ("background priority: E at least 98% of its CPU", busy[1], lambda c, pp, e: e >= 0.98 * c),
        ):
            goto_pid(p.pid)
            # The split shows from 5% CPU. When normal work fills the E cores, macOS gives
            # a background process almost no CPU: then there is nothing to measure, and
            # the failure says so.
            s = wait_for(lambda s: (m := PE_RE.search(s)) is not None and float(m.group(1)) >= 5, timeout=10)
            sp = selected_panel(s if s is not None else cap())
            m = PE_RE.search(s or "")
            c, pp, e = (float(x) for x in m.groups()) if m else (0, 0, 0)
            got[label.split()[0]] = pp / c if c else -1
            record(f"pe: yes at {label}", m is not None and ok(c, pp, e), (sp[2][0][:70] if sp else "") + ("" if m else "  (under 5% CPU for 10 s: the cores it may use are busy)"))
            record(f"pe: {label.split(':')[0]}: P + E within 2 points of cpu, on the first row with up", m is not None and abs(pp + e - c) <= 2 and sp is not None and PE_RE.search(sp[2][0]) and re.search(r"\bup \d", sp[2][0]) is not None, sp and sp[2][0][:100])
            save(f"pe-{label.split()[0]}", s)
        record("pe: the normal one has the larger P share", got.get("background", -1) >= 0 and got.get("normal", -1) > got["background"], str(got))
        goto_pid(busy[0].pid)  # the normal one: it gets CPU on a busy Mac too
        resize(79, 40)
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and len(sp[2]) >= 3 and re.search(r"P [\d.]+% E [\d.]+%$", sp[2][0]) is not None, timeout=4)
        sp = selected_panel(s)
        record("pe: at 79 columns the split ends the first row, after disk", s is not None and "disk R" in sp[2][0] and sp[2][0].index("disk R") < sp[2][0].index(" P "), sp and sp[2][0])
        resize(104, 51)
        s = goto_pid(read(pfx + ".kid"))
        sp = selected_panel(s)
        record("pe: an idle process (under 5% CPU) shows no split", sp is not None and " P " not in sp[2][0] and "P/E" not in sp[2][0], sp and sp[2][0][:60])
        ws = subprocess.run(["pgrep", "-x", "WindowServer"], capture_output=True, text=True).stdout.split()
        if ws:
            goto_pid(int(ws[0]))
            s = wait_for(lambda s: "via ps" in s and re.search(r"\bcpu [\d.]+%", s) is not None, timeout=8)
            sp = selected_panel(s)
            m = re.search(r"\bcpu ([\d.]+)%", sp[2][0]) if sp else None
            if m and float(m.group(1)) >= 5:
                record("pe: WindowServer (another user) shows P/E · like wait and disk", "cpu " + m.group(1) + "% · P/E ·   wait ·   disk ·" in sp[2][0], sp[2][0][:70])
            else:
                record("pe: WindowServer under 5% CPU: no split", m is not None and "P/E" not in sp[2][0], sp and sp[2][0][:70])
        keys("q")
        exited(pfx)
    finally:
        for p in busy:
            p.kill()
            p.wait()


def long_name_checks():
    """A process whose executable name is longer than the 31 bytes of proc_pidinfo: zmon
    shows the executable's full name (an ad hoc signed copy of /bin/sleep under a long
    name)."""
    long = "zqx-a-long-executable-name-0123456789ab"  # 39 characters
    exe = os.path.join(OUT, long)
    shutil.copy("/bin/sleep", exe)
    subprocess.run(["codesign", "--force", "-s", "-", exe], check=True, capture_output=True)  # a copy's signature no longer matches
    pre = f"'{exe}' 600 & echo $! > '{OUT}/long.pid'\n"
    pfx = start(104, 40, "longname", pre=pre)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        pid = read(OUT + "/long.pid")
        s = goto_pid(pid)
        sp = selected_panel(s)
        record("names: an executable name past 31 bytes shows in full (Selected panel title)", sp is not None and sp[0] == long, str(sp and sp[0]))
        lines, sel = cap_marked()
        record("names: and in its list row (39 columns at 104)", sel is not None and long in lines[sel], lines[sel][:60] if sel is not None else "")
        keys("q")
        exited(pfx)
    finally:
        try:
            os.kill(read(OUT + "/long.pid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass


def column_checks():
    """PID and USER columns: values against ps, and which widths keep them."""
    pfx = start(100, 30, "cols", kid=True)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        kid = read(pfx + ".kid")
        lines, _ = cap_marked()
        h, rows = list_rows(lines)
        record("cols: 100 cols list header has PID and USER", h is not None and re.search(r"PROCESS +PID +USER +CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?MEM ↓ +UP", lines[h]) is not None, lines[h] if h is not None else "")
        bad = [r for r in rows if r[3] is not None and ps_user(r[3]) and ps_user(r[3])[:8] != r[4]]
        record("cols: every visible row's USER matches ps (first 8 characters)", rows and not bad, f"{len(rows)} rows, mismatches {[(r[3], r[4]) for r in bad][:3]}")
        goto_pid(kid)
        _, rows = list_rows(cap_marked()[0])
        me = [r for r in rows if r[3] == kid]
        record("cols: our child: PID and our user", me and me[0][4] == ps_user(kid)[:8], str(me[:1] and me[0][3:]))
        s = goto_pid(1)
        _, rows = list_rows(cap_marked()[0])
        ld = [r for r in rows if r[3] == 1]
        record("cols: launchd (PID 1) is root", ld and ld[0][4] == "root" and re.search(r"\buser root\b", (detail(s) or ("",) * 5)[4]) is not None, str(ld[:1] and ld[0][3:]))
        wait_for(lambda s: "wait, disk: no access (root)" in s, timeout=7)  # after the first ps reading
        lines, sel = cap_marked()
        io = io_cells(lines, sel) if sel is not None else None
        record("cols: launchd (root): WAIT and DISK are · (not readable), and the panel says so", io == ("·", "·") and "wait, disk: no access (root)" in cap() and "wait ·   disk ·" in cap(), f"{io} {(detail(cap()) or ('',) * 5)[4][:120]}")
        ws = subprocess.run(["pgrep", "-x", "WindowServer"], capture_output=True, text=True).stdout.split()
        if ws:
            goto_pid(int(ws[0]))
            _, rows = list_rows(cap_marked()[0])
            w = [r for r in rows if r[3] == int(ws[0])]
            record("cols: WindowServer shows its system user", w and w[0][4] == ps_user(int(ws[0]))[:8] and w[0][4] != ps_user(kid)[:8], str(w[:1] and w[0][3:]))
        # From 30 columns inside the list frame: 2 border columns and 1 blank column at the
        # right; below 30 the list is bare (the full width).
        for wd, want_pid, want_user in ((80, True, True), (60, True, False), (40, True, False), (33, True, False), (30, False, False), (24, False, False)):
            resize(wd, 30)
            s = wait_for(lambda s: (hl := next((unframe(l) for l in s.splitlines() if unframe(l).startswith(" PROCESS")), None)) is not None and len(hl) <= (wd - 2 if wd >= 30 else wd)
                         and (" PID" in hl) == want_pid and (" USER" in hl) == want_user, timeout=2)
            hl = next((unframe(l) for l in (s or cap()).splitlines() if unframe(l).startswith(" PROCESS")), "")
            record(f"cols: {wd} cols: PID {'kept' if want_pid else 'dropped'}, USER {'kept' if want_user else 'dropped'}", s is not None, hl)
        resize(90, 30)
        keys("t")
        s = wait_for(lambda s: re.search(r"PROCESS +PID +USER +CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?TREE(?: MEM)? ↓", s) is not None, timeout=2)
        record("cols: tree at 90 cols keeps PID and USER", s is not None, next((unframe(l) for l in cap().splitlines() if unframe(l).startswith(" PROCESS")), ""))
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


TITLE = re.compile(r"^(?:[─-] | )[●*] (.*?)  pid (\d+)")
TITLE_RIGHT = re.compile(r"(snapshot \d+s ago|\d+s ago|reading \d+s\.\.\.|reading\.\.\.|waiting for an earlier read \(\d+s\))(?: [─-])?\s*$")
TABS = re.compile(r"^ (esc )?\s?Details\s+(f )?\s?Files( \d+)?\s+(n )?\s?Network( \d+)?")


def panels(lines, y0=0):
    """Layout A's boxes in body lines: [{title, right, rows (inner text), y (screen row of
    the top edge), x0, x1 (columns of the corners)}], in screen order. Side-by-side boxes
    are two entries with the same y."""
    out = []
    for n, l in enumerate(lines):
        for m in re.finditer("╭", l):
            x0 = m.start()
            x1 = l.find("╮", x0)
            if x1 < 0:
                continue
            tm = re.match(r"^─ (.+?) ─+(?: (.+?) ─)?$", l[x0 + 1:x1])
            if not tm:
                continue
            rows = []
            for r in lines[n + 1:]:
                if len(r) <= x0 or r[x0] != "│":
                    break
                rows.append(r[x0 + 2:x1 - 1].rstrip())
            out.append({"title": tm.group(1), "right": tm.group(2), "rows": rows, "y": y0 + n, "x0": x0, "x1": x1})
    return out


def insp(s):
    """The inspector on a screen: view, counts, title parts, tabs, body, panels, footer;
    or None."""
    lines = (s or "").splitlines()
    ti = next((i for i, l in enumerate(lines) if TITLE.match(l) and i + 1 < len(lines) and TABS.match(lines[i + 1])), None)
    if ti is None:
        return None
    m = TABS.match(lines[ti + 1])
    view = "files" if m.group(2) is None else "network" if m.group(4) is None else "details"
    title = lines[ti]
    tm = TITLE.match(title)
    rm = TITLE_RIGHT.search(title)
    lv = re.search(r"   cpu (\S+)  mem (\S+)", title)
    body = lines[ti + 2:-1]
    if body:  # the "↓ N more" mark sits at the right end of the last body row
        body[-1] = re.sub(r" [↓v] \d+ more\s*$", "", body[-1])
    return {
        "view": view, "files": int(m.group(3)) if m.group(3) else None, "net": int(m.group(5)) if m.group(5) else None,
        "title": title, "title_y": ti, "name": tm.group(1), "pid": int(tm.group(2)),
        "right": rm.group(1) if rm else "", "exited": "exited ·" in title, "live": lv.groups() if lv else None,
        "tabs": lines[ti + 1], "tabs_y": ti + 1, "body": body, "body_y": ti + 2, "panels": panels(body, ti + 2),
        "footer": lines[-1] if lines else "", "more": re.search(r"[↓v] (\d+) more", lines[-2] if len(lines) > 1 else ""),
    }


def insp_title(s):
    i = insp(s)
    return i["title"] if i else None


def body_text(i):
    """The body as one string (panel rows and plain rows), for word checks."""
    return "\n".join(i["body"]) if i else ""


def pnl(i, title):
    """The first panel whose title starts with `title`, or None."""
    return next((p for p in (i or {}).get("panels", []) if p["title"] == title or p["title"].startswith(title + "  ")), None)


def kvs(p, lw):
    """{label: [value rows]} of a label/value panel; a row with an empty label continues
    the one above."""
    out, last = {}, None
    for r in (p or {}).get("rows", []):
        lab, val = r[:lw].strip(), r[lw:].rstrip()
        if lab:
            last = lab
            out[lab] = [val]
        elif last is not None and r.strip():
            out[last].append(val)
    return out


def kv(i, panel, label):
    """A label's value in a Details panel: the rows joined ("" between wrapped path rows,
    " " for the cpu time split)."""
    p = pnl(i, panel)
    lw = 11 if panel == "Binary" else 7 if panel == "Disk I/O" else 9
    v = kvs(p, lw).get(label)
    if v is None:
        return None
    return " ".join(v) if label == "cpu time" else "".join(v)


def d_args(i):
    """[(index, text)] of the argument rows in the Command or Arguments panel (wrapped
    rows join)."""
    p = pnl(i, "Arguments") or pnl(i, "Command")
    out = []
    for r in (p or {}).get("rows", []):
        m = re.match(r"^ ?(\d+)  (.*)$", r)
        if m:
            out.append([int(m.group(1)), m.group(2).rstrip()])
        elif out and r.startswith("    ") and not r.strip().startswith("showing"):
            out[-1][1] += r[4:].rstrip()
    return [tuple(a) for a in out]


def d_script(i):
    """(preview rows, hint) of the Shell command panel: the rows, and the dim "w shows the
    whole command (N rows)" row or None."""
    p = pnl(i, "Shell command")
    rows, hint = [], None
    for r in (p or {}).get("rows", []):
        if r.startswith("w shows the whole command"):
            hint = r.strip()
        else:
            rows.append(r)
    return rows, hint


FD_TYPES = ("file", "socket", "pipe", "kqueue", "other", "shm", "sem", "fsevt", "chan", "nexus", "netpol")


def file_rows(i):
    """(fd, mode, type, name) rows of the Descriptors panel (17-column lead)."""
    out, on = [], False
    for l in (pnl(i, "Descriptors") or {}).get("rows", []):
        if l.startswith(" FD  MODE TYPE"):
            on = True
            continue
        if not on:
            continue
        if l[:4].strip().isdigit() and l[10:17].strip() in FD_TYPES:
            out.append([int(l[:4]), l[5:9].strip(), l[10:17].strip(), l[17:].rstrip()])
        elif out and l.startswith(" " * 17) and l.strip():
            out[-1][3] += l[17:].rstrip()
    return [tuple(r) for r in out]


NET_GROUPS = ("Listening", "Connections", "UDP", "Other IP")


def net_rows(i):
    """{fd: (proto, state, local, far)} from the socket panels, in screen order. One row
    per socket ("tcp4  fd5   ESTABLISHED  127.0.0.1:1 → 127.0.0.1:2"), or two below 61
    inner columns ("tcp4  fd5  ESTABLISHED", then "127.0.0.1:1 → 127.0.0.1:2")."""
    out = {}
    for g in NET_GROUPS:
        rows = [r for r in (pnl(i, g) or {}).get("rows", []) if not r.startswith("PROTO")]
        k = 0
        while k < len(rows):
            m = re.match(r"^(\S+) +fd(\d+) +(\S+)(?: +(\S+)(?: +(?:→ )?(.*?))?)?\s*$", rows[k])
            if not m:
                k += 1
                continue
            if m.group(4) is not None:
                out[int(m.group(2))] = (m.group(1), m.group(3), m.group(4), (m.group(5) or "").strip())
                k += 1
            else:
                e = re.match(r"^(\S+)(?: +(?:→ )?(.*?))?\s*$", rows[k + 1] if k + 1 < len(rows) else "")
                out[int(m.group(2))] = (m.group(1), m.group(3), e.group(1) if e else "", (e.group(2) or "").strip() if e else "")
                k += 2
    return out


def net_group(i, fd):
    return next((g for g in NET_GROUPS if any(re.match(rf"^\S+ +fd{fd} ", r) for r in (pnl(i, g) or {}).get("rows", []))), None)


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
        s = wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == normal and "snapshot" in i["right"] and d_args(i) and kv(i, "Usage", "cpu") not in (None, "-"), timeout=4)
        save("insp-details-104", s)
        i = insp(s)
        record("insp: i opens Details: name, PID, snapshot age, tabs", i is not None and i["view"] == "details" and i["name"] == "zqx-insp" and re.fullmatch(r"snapshot \d+s ago", i["right"]) is not None, i and i["title"])
        a = dict(d_args(i))
        record("insp: arguments one per row, spaces kept", a.get(1) == "normal" and a.get(3) == "zqx two words", str(a.get(3)))
        record("insp: control characters shown as '?', not sent to the terminal", a.get(4) == "?[31mzqx-red", repr(a.get(4)))
        cmd = pnl(i, "Command")
        record("insp: Command panel: the program, then its 5 arguments", cmd is not None and cmd["title"] == "Command  zqx-insp" and cmd["right"] == "5 arguments" and not d_script(i)[0], cmd and f"{cmd['title']} | {cmd['right']}")
        record("insp: panels in order: Process and Usage side by side, Command, Binary", [(p["title"].split("  ")[0], p["y"]) for p in i["panels"]][:2] == [("Process", i["body_y"] + 1), ("Usage", i["body_y"] + 1)]
               and [p["title"].split("  ")[0] for p in i["panels"]] == ["Process", "Usage", "Command", "Binary"] and i["body"][0].strip() == "", str([p["title"] for p in i["panels"]]))
        five = next((r for r in cmd["rows"] if r.startswith(" 5  ")), "") if cmd else ""
        record("insp: a 1,504-character argument is cut to the row with its length at the right", re.fullmatch(r"zqx-L+… +1504 ch", a.get(5) or "") is not None and len(five) == 100 and five.endswith("1504 ch"), (a.get(5) or "")[-12:])
        inv, exe = kv(i, "Binary", "invoked as") or "", kv(i, "Binary", "executable") or ""
        record("insp: Invoked as is the path as run, Executable the resolved one or 'same path'", inv.endswith("/kids/zqx-insp") and os.path.realpath(inv) == os.path.realpath(fx)
               and (exe == "same path" if inv == os.path.realpath(fx) else exe == os.path.realpath(fx)), f"{inv} | {exe}")
        record("insp: Process cwd (cut in the middle, the folder kept)", (kv(i, "Process", "cwd") or "").endswith("/insp/zqx-cwd"), str(kv(i, "Process", "cwd")))
        record("insp: Usage threads: 3, 1 or 0 running", re.fullmatch(r"3 · [01] running", kv(i, "Usage", "threads") or "") is not None, kv(i, "Usage", "threads"))
        m = re.fullmatch(r"(\d+)\.(\d\d) s user [\d.]+ s · system [\d.]+ s", kv(i, "Usage", "cpu time") or "")
        ps_t = subprocess.run(["ps", "-o", "time=", "-p", str(normal)], capture_output=True, text=True).stdout.strip()
        pm = re.fullmatch(r"(\d+):(\d+)\.(\d+)", ps_t)
        shown = int(m.group(1)) + int(m.group(2)) / 100 if m else None
        want = int(pm.group(1)) * 60 + int(pm.group(2)) + int(pm.group(3)) / 100 if pm else None
        record("insp: CPU time = user + system, about 0.3 s, matches ps", shown is not None and want is not None and shown >= 0.25 and abs(shown - want) <= 0.06, f"{kv(i, 'Usage', 'cpu time')} vs ps {ps_t}")
        record("insp: Process: parent bash with its pid, user is you, up", kv(i, "Process", "parent") == f"bash  pid {runner}" and (kv(i, "Process", "user") or "").endswith("(you)")
               and re.fullmatch(r"\d+s|\d+m \d\ds", kv(i, "Process", "up") or "") is not None and kv(i, "Process", "app") is None, str(kv(i, "Process", "parent")))
        record("insp: Usage: live cpu and mem", re.fullmatch(r"[\d.]+%", kv(i, "Usage", "cpu") or "") is not None and re.fullmatch(r"\d+[KMG]", kv(i, "Usage", "mem") or "") is not None, str(kv(i, "Usage", "mem")))
        record("insp: Details title: no live values (they are in Usage)", i["live"] is None, i["title"])
        raw = tmux("capture-pane", "-e", "-p", "-t", "s")
        record("insp: no raw escape from the argument reaches the screen", "\x1b[31mzqx" not in raw)
        rows = styled(raw)
        up_ = pnl(i, "Usage")
        uy, ux = up_["y"] + 1, up_["x0"] + 2
        lab, val = attrs_at(rows, uy, ux, ux + 3), attrs_at(rows, uy, ux + 9, ux + 14)
        record("insp: panel labels dim; the cpu value bold in the CPU chart color", "dim" in (lab or set()) and val is not None and "bold" in val and val & {"fg31", "fg32", "fg33"}, f"{lab} {val}")
        mem_attrs = attrs_at(rows, uy + 1, ux + 9, ux + 14) or set()
        record("insp: mem value bold blue (the MEM chart color)", "bold" in mem_attrs and "fg34" in mem_attrs, str(mem_attrs))
        top = attrs_at(rows, up_["y"], up_["x0"], up_["x0"] + 2) or set()
        tt = attrs_at(rows, up_["y"], up_["x0"] + 3, up_["x0"] + 8) or set()
        record("insp: box lines faint gray (240), panel titles bold", "fg:240" in top and "bold" in tt, f"{top} {tt}")
        tabs = i["tabs"]
        x = tabs.index(" Details ")
        record("insp: the current tab is reverse video; the others' keys cyan", "rev" in (attrs_at(rows, i["tabs_y"], x, x + 9) or set())
               and "fg36" in (attrs_at(rows, i["tabs_y"], tabs.index(" f ") + 1, tabs.index(" f ") + 2) or set()), tabs[:40])
        record("insp: footer: esc, w, r, scroll (f and n are on the tabs)", i["footer"].startswith(" esc back  w wrap long values  r refresh  ↑/↓ scroll"), i["footer"])

        keys("w")
        s = wait_for(lambda s: (i := insp(s)) is not None and "w cut long values" in i["footer"], timeout=2)
        i = insp(s)
        a = dict(d_args(i))
        record("insp: w wraps long values in full, inside the panel", a.get(5) == "zqx-" + "L" * 1020 + "  [first 1024 bytes]" and all(len(l) <= 104 for l in i["body"]), f"{len(a.get(5) or '')} chars")
        seen = s
        keys("G")
        s = wait_for(lambda s: (i := insp(s)) is not None and pnl(i, "Binary") is not None, timeout=2)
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
        kp, iop = pnl(i, "Kinds"), pnl(i, "Disk I/O")
        record("insp: Kinds and Disk I/O side by side (104 cols), then Descriptors", kp is not None and iop is not None and kp["y"] == iop["y"] and kp["x0"] == 0 and iop["x0"] == kp["x1"] + 2
               and [p["title"] for p in i["panels"]] == ["Kinds", "Disk I/O", "Descriptors"], str([(p["title"], p["y"], p["x0"]) for p in i["panels"]]))
        record("insp: Kinds: the bar fills the panel, '5 open', a row per kind", kp is not None and kp["right"] == "5 open" and set(kp["rows"][0]) == {"█"} and len(kp["rows"][0]) == kp["x1"] - kp["x0"] - 3
               and re.fullmatch(r"▪ files +5", kp["rows"][1]) is not None, str(kp and kp["rows"][:2]))
        record("insp: first snapshot: Disk I/O says r again; whole process, open is not in use", iop is not None and iop["rows"][:3] == ["r again to measure", "whole process, not per file", "open is not in use"], str(iop and iop["rows"]))
        record("insp: title on Files: live cpu and mem", i["live"] is not None and re.fullmatch(r"[\d.]+%|-", i["live"][0]) is not None, i["title"])
        os.kill(normal, signal.SIGUSR1)
        os.kill(normal, signal.SIGUSR2)
        time.sleep(1.2)
        keys("r")
        s = wait_for(lambda s: any(r[3].endswith("/zqx-second.txt") for r in file_rows(insp(s))), timeout=3)
        save("insp-files-refreshed", s if s is not None else cap())
        rows_f = file_rows(insp(s))
        record("insp: r: the closed file is gone, the new one is open r", s is not None and not any(r[3].endswith("/zqx-known.txt") for r in rows_f)
               and [r[1] for r in rows_f if r[3].endswith("/zqx-second.txt")] == ["r"], "")
        io_ = kvs(pnl(insp(s), "Disk I/O"), 7)
        m = re.fullmatch(r"([\d.]+) (B|KiB|MiB|GiB)", (io_.get("wrote") or [""])[0])
        wrote = float(m.group(1)) * {"B": 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30}[m.group(2)] if m else 0
        record("insp: disk I/O since the last snapshot shows the 4 MiB write, and its window", wrote >= 4 * (1 << 20) * 0.95 and re.fullmatch(r"\d+ s", (io_.get("window") or [""])[0]) is not None, str(io_))

        keys("Escape")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "details", timeout=2)
        record("insp: esc in Files goes back to Details; the Files count stays on its tab", s is not None and insp(s)["files"] == 5)
        keys("Escape")
        s = wait_for(lambda s: insp(s) is None and detail(s) is not None, timeout=2)
        record("insp: esc again: the list, same selection", s is not None and detail(s)[0] == normal, str(detail(s) and detail(s)[0]))

        goto_pid(empty)
        keys("i", "f")
        s = wait_for(lambda s: (i := insp(s)) is not None and (p := pnl(i, "Descriptors")) is not None and p["rows"] == ["no open files"], timeout=2)
        record("insp: no open files: a Descriptors panel says so, Files 0", s is not None and insp(s)["files"] == 0, "")
        keys("q")
        goto_pid(many)
        t0 = time.monotonic()
        keys("i", "f")
        # The note sits above the list and the "↓ N more" mark at the bottom, so a capture
        # can come between them while tmux takes in the frame: wait for all three.
        s = wait_for(lambda s: "more are not listed" in s and (i := insp(s)) is not None and i["files"] == 1024 and i["more"] is not None, timeout=3)
        dt = time.monotonic() - t0
        i = insp(s or cap())
        record("insp: 1,100 open fds: first 1024 listed, the rest flagged", s is not None, f"{dt:.2f} s key to screen; Files {i and i['files']}, more {i and i['more'] and i['more'].group(0)}")
        keys("q")
        goto_pid(args)
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and (p := pnl(i, "Command")) is not None and p["right"] == "82 arguments", timeout=2)
        keys("G")
        s = wait_for(lambda s: "showing 64 of 83 arguments" in s, timeout=2)
        record("insp: 83 arguments: 64 shown, the count given", s is not None)
        keys("q")

        goto_pid(doomed)
        keys("i")
        wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == doomed and d_args(i), timeout=2)
        os.kill(doomed, 9)
        s = wait_for(lambda s: (i := insp(s)) is not None and i["exited"], timeout=3)
        record("insp: the process exits: the title says so, the snapshot stays, live values '-'", s is not None and dict(d_args(insp(s))).get(1) == "normal" and kv(insp(s), "Usage", "cpu") == "-" and kv(insp(s), "Process", "up") == "-")
        keys("r")
        s = wait_for(lambda s: (i := insp(s)) is not None and "it has exited; nothing read" in body_text(i), timeout=2)
        record("insp: r after the exit: nothing read", s is not None and not d_args(insp(s)))
        keys("f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and "it has exited; nothing read" in body_text(i), timeout=2)
        record("insp: f after the exit: nothing read", s is not None)
        keys("q")

        goto_pid(1)  # another user's process: only check the words; the screen is not saved
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == 1 and "snapshot" in i["right"], timeout=2)
        i = insp(s)
        record("insp: another user's process: Command and cwd denied", s is not None and not d_args(i) and (pnl(i, "Command") or {}).get("rows") == ["permission denied (another user's process)"]
               and (kv(i, "Process", "cwd") or "").startswith("permission denied") and kv(i, "Binary", "invoked as") == "-", "")
        record("insp: another user's process: threads unavailable (not 0), cpu time via ps with its age", (kv(i, "Usage", "threads") or "").startswith("unavailable: permission denied")
               and re.search(r" via ps, \d+s old · user \+ system", kv(i, "Usage", "cpu time") or "") is not None, str(kv(i, "Usage", "cpu time")))
        record("insp: another user's process: user not you", "(you)" not in (kv(i, "Process", "user") or "(you)"), "")
        keys("f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and "snapshot" in i["right"], timeout=2)
        record("insp: another user's open files: denied, not 'no open files'", s is not None and (pnl(insp(s), "Descriptors") or {}).get("rows") == ["permission denied (another user's process)"] and "no open files" not in s)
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


def boxes_ok(i, cols):
    """Every panel is whole: corners, both sides on each row, the bottom edge, and the
    panels side by side or full width fill the pane."""
    body, y0 = i["body"], i["body_y"]
    for p in i["panels"]:
        top, n = p["y"] - y0, len(p["rows"])
        if p["x1"] >= cols or top + n + 1 >= len(body):
            return False
        if any(len(body[top + 1 + k]) <= p["x1"] or body[top + 1 + k][p["x1"]] != "│" for k in range(n)):
            return False
        bot = body[top + n + 1]
        if bot[p["x0"]:p["x0"] + 1] != "╰" or bot[p["x1"]:p["x1"] + 1] != "╯":
            return False
    rows = {}
    for p in i["panels"]:
        rows.setdefault(p["y"], []).append(p)
    return all(ps[0]["x0"] == 0 and ps[-1]["x1"] == cols - 1 for ps in rows.values()) and all(len(l) <= cols for l in body)


def width_checks():
    """Layout A at 104, 80, 79, 52, and 44 columns on the same disposable process: whole
    panels, side by side from 80 columns, stacked below, and each view's content."""
    fx = build_insp()
    d = os.path.join(OUT, "insp-w")
    os.makedirs(os.path.join(d, "zqx-cwd"), exist_ok=True)
    pre = f"'{fx}' normal '{d}' --zqx-flag=one 'zqx two words' & echo $! > '{OUT}/inspw-fx.pid'\n"
    pfx = start(104, 50, "insp-w", pre=pre)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        pid = read(f"{OUT}/inspw-fx.pid")
        wait_file(os.path.join(d, "ready"))
        goto_pid(pid)
        keys("i")
        wait_for(lambda s: (i := insp(s)) is not None and d_args(i), timeout=2)

        def laid_out(s, cols, view="details"):
            """Drawn at this width (not old rows cut by the resize)."""
            i = insp(s)
            if i is None or i["view"] != view or not i["panels"] or max(p["x1"] for p in i["panels"]) != cols - 1:
                return False
            return i["right"].startswith("snapshot") if cols >= 72 else re.fullmatch(r"\d+s ago", i["right"]) is not None

        for cols in (104, 80, 79, 52, 44):
            wide = cols >= 80
            resize(cols, 50)
            s = wait_for(lambda s: laid_out(s, cols), timeout=3)
            save(f"insp-details-{cols}", s if s is not None else cap())
            i = insp(s)
            if i is None:
                record(f"insp {cols}: details drawn", False, "")
                continue
            pp, up = pnl(i, "Process"), pnl(i, "Usage")
            side_ok = pp is not None and up is not None and ((pp["y"] == up["y"] and up["x0"] == pp["x1"] + 2) if wide else (up["y"] > pp["y"] and up["x0"] == 0 and up["x1"] == cols - 1))
            record(f"insp {cols}: Process and Usage {'side by side' if wide else 'stacked'}; every panel whole", side_ok and boxes_ok(i, cols), str([(p["title"], p["y"], p["x0"], p["x1"]) for p in i["panels"]]))
            record(f"insp {cols}: title right side {'snapshot Ns ago' if cols >= 72 else 'Ns ago'}; tabs", re.match(r"^  Details   f Files( \d+)?  n Network( \d+)?$", i["tabs"].rstrip()) is not None, f"{i['right']} | {i['tabs']}")
            a = dict(d_args(i))
            record(f"insp {cols}: arguments fit, flags whole", a.get(3) == "--zqx-flag=one" and a.get(4) == "zqx two words", str(a))
            p = kv(i, "Binary", "invoked as")
            e = kv(i, "Binary", "executable")
            record(f"insp {cols}: Binary: invoked as and executable wrap soft, in full", p is not None and p.endswith("/kids/zqx-insp") and os.path.realpath(p) == os.path.realpath(fx)
                   and (e == "same path" or e == os.path.realpath(fx)), f"{p} | {e}")
            record(f"insp {cols}: Usage: cpu time split {'on one row' if cols >= 52 else 'as needed'}", re.fullmatch(r"[\d.]+ s user [\d.]+ s · system [\d.]+ s", kv(i, "Usage", "cpu time") or "") is not None, str(kv(i, "Usage", "cpu time")))
            record(f"insp {cols}: footer {'w wrap long values' if cols >= 72 else 'w wrap'}", i["footer"].startswith(" esc back  w wrap" + ("  r refresh" if cols < 72 else " long values  r refresh")), i["footer"])
            keys("f")
            s = wait_for(lambda s: laid_out(s, cols, "files") and file_rows(insp(s)), timeout=2)
            save(f"insp-files-{cols}", s if s is not None else cap())
            i = insp(s)
            if i is None:
                record(f"insp {cols}: files drawn", False, "")
                continue
            kp, iop, dp = pnl(i, "Kinds"), pnl(i, "Disk I/O"), pnl(i, "Descriptors")
            side_ok = kp is not None and iop is not None and ((kp["y"] == iop["y"]) if wide else (iop["y"] > kp["y"]))
            record(f"insp {cols}: files: Kinds and Disk I/O {'side by side' if wide else 'stacked'}; every panel whole", side_ok and boxes_ok(i, cols), "")
            bar = kp["rows"][0] if kp else ""
            legend_ok = kp is not None and (re.fullmatch(r"▪ files +5", kp["rows"][1]) if wide else kp["rows"][1] == "█ 5 files") is not None
            record(f"insp {cols}: files: the bar fills Kinds; legend {'rows' if wide else 'flowed'}", kp is not None and set(bar) == {"█"} and len(bar) == kp["x1"] - kp["x0"] - 3 and legend_ok, str(kp and kp["rows"][:2]))
            fr = file_rows(i)
            nw = dp["x1"] - dp["x0"] - 3 - 17 if dp else 0
            names_ok = bool(fr) and all(len(r[3]) <= nw for r in fr) and any(r[3].endswith("zqx-known.txt") for r in fr) and any(r[3].endswith("zqx-io.bin") for r in fr)
            record(f"insp {cols}: files: names cut in the middle to fit, file names kept", names_ok, str([r[3][-24:] for r in fr][3:5]))
            keys("n")
            s = wait_for(lambda s: laid_out(s, cols, "network"), timeout=2)
            save(f"insp-net-{cols}", s if s is not None else cap())
            i = insp(s)
            sp = pnl(i, "Sockets")
            record(f"insp {cols}: network: a Sockets panel says no sockets", sp is not None and sp["rows"] == ["no sockets"] and i["net"] == 0 and boxes_ok(i, cols), str(sp and sp["rows"]))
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


def details_body_checks():
    """The Details panels on disposable processes with synthetic arguments: a shell given
    a -c script (a Shell command panel, w for all of it, the exact arguments after), a
    program run under another argv[0] (exec -a), at 104, 52, and 36 columns and a short
    pane."""
    fx = build_insp()
    d = os.path.join(OUT, "insp-d")
    os.makedirs(os.path.join(d, "zqx-cwd"), exist_ok=True)
    script = "; ".join(f': zqx-step-{n} --zqx-flag=alpha "zqx quoted words" /zqx/dir/file-{n}.txt' for n in range(8)) + "; sleep 600; : zqx-end"
    pre = (f"(cd '{d}/zqx-cwd' && exec /bin/sh -c '{script}' zqx-name zqx-arg) & echo $! > '{OUT}/inspd-sh.pid'\n"
           f"bash -c 'exec -a zqx-alias \"$0\" normal \"$1\"' '{fx}' '{d}' & echo $! > '{OUT}/inspd-alias.pid'\n")
    pfx = start(104, 60, "insp-d", env="-u NO_COLOR LANG=en_US.UTF-8", pre=pre)
    pids = []
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        sh, alias = read(f"{OUT}/inspd-sh.pid"), read(f"{OUT}/inspd-alias.pid")
        pids = [sh, alias]
        wait_file(os.path.join(d, "ready"))

        def drawn(s, cols):
            i = insp(s)
            return i is not None and i["panels"] and max(p["x1"] for p in i["panels"]) == cols - 1 and kv(i, "Usage", "threads") is not None

        goto_pid(sh)
        keys("i")
        s = wait_for(lambda s: drawn(s, 104) and "snapshot" in insp(s)["right"] and pnl(insp(s), "Binary") is not None, timeout=4)
        save("insp-d-shell-104", s if s is not None else cap())
        i = insp(s)
        names = [p["title"] for p in i["panels"]]
        record("details shell 104: panels: Process, Usage, Shell command, Arguments, Binary", names == ["Process", "Usage", "Shell command  sh -c", "Arguments", "Binary"], str(names))
        sp = pnl(i, "Shell command")
        rows, hint = d_script(i)
        record("details shell 104: the script's length on the panel; the script in full when it fits", sp["right"] == f"{len(script)} ch" and " ".join(rows) == script and hint is None, f"{sp['right']}, {len(rows)} rows")
        exe = kv(i, "Binary", "executable") or ""
        record("details shell 104: invoked as /bin/sh, executable the shell it resolved to", kv(i, "Binary", "invoked as") == "/bin/sh" and exe not in ("/bin/sh", "same path")
               and os.path.basename(exe) in ("bash", "zsh", "dash") and os.path.exists(exe), exe)
        record("details shell 104: cwd, threads", (kv(i, "Process", "cwd") or "").endswith("/insp-d/zqx-cwd") and kv(i, "Usage", "threads") == "1 · 0 running", str(kv(i, "Usage", "threads")))
        ap = pnl(i, "Arguments")
        record("details shell 104: exact arguments; the script's row points up", ap["right"] == "4" and d_args(i) == [(1, "-c"), (2, "(the shell command above)"), (3, "zqx-name"), (4, "zqx-arg")], str(d_args(i)))
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        bp = pnl(i, "Binary")
        by, vx = bp["y"] + 1, bp["x0"] + 2 + 11
        hd, lab = attrs_at(st, sp["y"], 3, 16), attrs_at(st, by, bp["x0"] + 2, bp["x0"] + 12)
        folder, fname = attrs_at(st, by, vx, vx + 5), attrs_at(st, by, vx + 5, vx + 7)
        record("details 104: panel title bold; label dim; a path's folders dim, its file name bold", "bold" in (hd or set()) and "dim" in (lab or set()) and "dim" in (folder or set())
               and fname is not None and "bold" in fname and "dim" not in fname, f"{hd} {lab} {folder} {fname}")

        resize(52, 60)
        s = wait_for(lambda s: drawn(s, 52) and d_script(insp(s))[1] is not None, timeout=3)
        save("insp-d-shell-52", s if s is not None else cap())
        i = insp(s)
        rows, hint = d_script(i) if i else ([], None)
        m = re.fullmatch(r"w shows the whole command \((\d+) rows\)", hint or "")
        record("details shell 52: a cut preview: the last row ends with …, the hint gives the rows", m is not None and int(m.group(1)) > len(rows) and rows[-1].endswith("…")
               and script.startswith(" ".join(rows)[:-1]) and boxes_ok(i, 52), f"{len(rows)} rows, {hint}")
        keys("w")
        s = wait_for(lambda s: (i := insp(s)) is not None and "w cut" in i["footer"] and pnl(i, "Shell command") is not None and d_script(i)[1] is None, timeout=2)
        save("insp-d-shell-52-w", s if s is not None else cap())
        i = insp(s)
        rows, hint = d_script(i) if i else ([], None)
        record("details shell 52: w shows the whole script", s is not None and " ".join(rows) == script and m is not None and len(rows) == int(m.group(1)), f"{len(rows)} rows")
        keys("G")
        s = wait_for(lambda s: (i := insp(s)) is not None and d_args(i), timeout=2)
        record("details shell 52: w keeps the script's argument row pointing up", s is not None and dict(d_args(insp(s))).get(2) == "(the shell command above)", "")
        keys("w", "g")
        wait_for(lambda s: (i := insp(s)) is not None and "w wrap" in i["footer"], timeout=2)

        resize(36, 60)
        s = wait_for(lambda s: drawn(s, 36), timeout=3)
        save("insp-d-shell-36", s if s is not None else cap())
        i = insp(s)
        record("details shell 36: panels stacked and whole; values fit", i is not None and boxes_ok(i, 36) and kv(i, "Usage", "threads") == "1 · 0 running"
               and all(p["x0"] == 0 for p in i["panels"]), str(i and [p["title"] for p in i["panels"]]))

        resize(104, 16)
        s = wait_for(lambda s: (i := insp(s)) is not None and pnl(i, "Process") is not None and i["body"] and i["body"][0].startswith("╭"), timeout=3)
        save("insp-d-shell-104x16", s if s is not None else cap())
        record("details 104x16: a short pane: no spacer row, panels right under the tabs", s is not None, "")
        keys(*["j"] * 7)
        s = wait_for(lambda s: (i := insp(s)) is not None and d_script(i)[1] is not None, timeout=3)
        rows, hint = d_script(insp(s)) if s else ([], None)
        record("details shell 104x16: 2 preview rows and the hint", len(rows) == 2 and rows[-1].endswith("…") and hint is not None, f"{len(rows)} rows, {hint}")
        resize(104, 60)
        keys("g")
        wait_for(lambda s: drawn(s, 104), timeout=3)
        keys("q")

        goto_pid(alias)
        keys("i")
        s = wait_for(lambda s: drawn(s, 104) and (i := insp(s))["pid"] == alias and d_args(i), timeout=4)
        save("insp-d-alias-104", s if s is not None else cap())
        i = insp(s)
        cp = pnl(i, "Command")
        record("details exec -a: Command is the program and its exact arguments", cp is not None and cp["title"] == "Command  zqx-insp" and cp["right"] == "2 arguments"
               and d_args(i) == [(1, "normal"), (2, d)] and d_script(i) == ([], None), str(cp and cp["title"]))
        exe = kv(i, "Binary", "executable") or ""
        record("details exec -a: invoked as zqx-alias, executable the fixture's path", kv(i, "Binary", "invoked as") == "zqx-alias" and os.path.realpath(exe) == os.path.realpath(fx), exe)
        keys("q")
        keys("q")
        exited(pfx)
    finally:
        if pids:
            subprocess.run(["pkill", "-9", "-P", str(pids[0])], capture_output=True)  # the script's sleep
        for pid in pids:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass


def boundary_checks():
    """The inspector's edges on a disposable process: the title bar between the system
    band and the process (gray with 256 colors; a dim rule with NO_COLOR), in tiles and
    ticker, tall and short; the footer keys apart from their actions."""
    fx = build_insp()
    d = os.path.join(OUT, "insp-b")
    os.makedirs(os.path.join(d, "zqx-cwd"), exist_ok=True)
    pre = f"'{fx}' normal '{d}' & echo $! > '{OUT}/inspb.pid'\n"

    def title_ok(t, cols, bar):
        if bar:
            return t.startswith(" ● zqx-insp  pid ") and TITLE_RIGHT.search(t) is not None
        return len(t) == cols and t.startswith("─ ● zqx-insp  pid ") and t.endswith(" ─") and re.search(r" ─+ ", t) is not None and TITLE_RIGHT.search(t) is not None

    for label, env, args, size, short in (("tiles-color", "-u NO_COLOR LANG=en_US.UTF-8", (), (104, 40), 12),
                                          ("tiles-nocolor", "LANG=en_US.UTF-8 NO_COLOR=1", (), (104, 40), 12),
                                          ("ticker", "LANG=en_US.UTF-8 NO_COLOR=1", ("--layout", "ticker"), (72, 24), 9)):
        bar = label == "tiles-color"
        pfx = start(*size, f"insp-b-{label}", env=env, args=args, pre=pre)
        pid = None
        try:
            wait_for(lambda s: detail(s) is not None, timeout=4)
            pid = read(f"{OUT}/inspb.pid")
            wait_file(os.path.join(d, "ready"))
            goto_pid(pid)
            keys("i")
            cols = size[0]
            s = wait_for(lambda s: (i := insp(s)) is not None and "snapshot" in i["right"] and d_args(i), timeout=4)
            save(f"insp-b-{label}", s if s is not None else cap())
            i = insp(s)
            lines = s.splitlines()
            ty = i["title_y"]
            record(f"boundary {label}: the title {'bar' if bar else 'rule'} with the name, PID, and age", title_ok(i["title"], cols, bar) and i["pid"] == pid, i["title"])
            record(f"boundary {label}: the system band ends right above the title (no blank row)", ty > 0 and lines[ty - 1].strip() != "", lines[ty - 1][:40] if ty > 0 else "")
            record(f"boundary {label}: a spacer row, then the panels", i["body"][0].strip() == "" and i["body"][1].startswith("╭─ Process"), i["body"][1][:20])
            raw = tmux("capture-pane", "-e", "-p", "-t", "s")
            st = styled(raw)
            dot = attrs_at(st, ty, 1 if bar else 2, 3 if bar else 4) or set()
            nm = attrs_at(st, ty, 3 if bar else 4, 11 if bar else 12) or set()
            if bar:
                # tmux leaves out trailing blanks; the row ends by switching to the gray, so the
                # cells after the text are gray too.
                edge = "bg:237" in st[ty][0][1] and raw.splitlines()[ty].endswith("\x1b[48;5;237m")
                ok = "bg:237" in nm and "bold" in nm and "fg32" in dot and edge
            else:
                rl = attrs_at(st, ty, cols - 1, cols) or set()
                ok = "bold" in nm and not any(a.startswith(("fg", "bg")) for a in nm | dot) and "dim" in rl
            record(f"boundary {label}: the name bold; {'gray bar (237) to both edges, green dot' if bar else 'no color, the rule dim'}", ok, f"{dot} {nm}")
            fy = len(lines) - 1
            k, a = attrs_at(st, fy, 1, 4), attrs_at(st, fy, 5, 9)
            if bar:
                key_ok = k is not None and "fg36" in k and "bold" in k and "bg:237" in k and a is not None and "dim" in a and "bg:237" in a
            else:
                key_ok = k is not None and "bold" in k and not any(x.startswith(("fg", "bg")) for x in k) and a is not None and "dim" in a
            record(f"boundary {label}: footer keys bold{' cyan on the gray bar' if bar else ''}, actions dim", key_ok, f"{k} {a}")
            resize(cols, short)
            s = wait_for(lambda s: (i := insp(s)) is not None and i["body"] and i["body"][0].startswith("╭") and i["pid"] == pid, timeout=3)
            save(f"insp-b-{label}-short", s if s is not None else cap())
            i = insp(s) if s else None
            record(f"boundary {label} {cols}x{short}: short: the title right above the tabs, the panels right under them", i is not None and title_ok(i["title"], cols, bar)
                   and i["tabs_y"] == i["title_y"] + 1, i and i["title"])
            keys("q")
            keys("q")
            exited(pfx)
        finally:
            if pid:
                try:
                    os.kill(pid, 9)
                except ProcessLookupError:
                    pass


def df_k(path):
    """(total, used, avail) in bytes and the mount point, from df -k on path."""
    out = subprocess.run(["df", "-k", path], capture_output=True, text=True).stdout.splitlines()[-1].split()
    return int(out[1]) * 1024, int(out[2]) * 1024, int(out[3]) * 1024, out[-1]


def disk_fixture(name, wide=False):
    """A disposable root with synthetic folders: zqx-alpha (3 MiB in 2 files, one nested),
    zqx-beta (512 KiB and an unreadable folder), zqx-empty, a 100 KiB file at the top, and
    a symlink (not followed). wide: 300 more small files under zqx-many, for cancel."""
    root = os.path.join(OUT, name)
    def mk(p, n):
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(b"z" * n)
    mk(f"{root}/zqx-alpha/zqx-a1.bin", 2 << 20)
    mk(f"{root}/zqx-alpha/zqx-deep/zqx-a2.bin", 1 << 20)
    mk(f"{root}/zqx-beta/zqx-b1.bin", 512 << 10)
    mk(f"{root}/zqx-beta/zqx-locked/zqx-hidden.bin", 4096)
    os.chmod(f"{root}/zqx-beta/zqx-locked", 0)
    os.makedirs(f"{root}/zqx-empty", exist_ok=True)
    mk(f"{root}/zqx-top.txt", 100 << 10)
    if not os.path.lexists(f"{root}/zqx-link"):
        os.symlink("/usr", f"{root}/zqx-link")
    if wide:
        for k in range(300):
            mk(f"{root}/zqx-many/zqx-{k:03d}.bin", 1024)
    return root


def disk_unlock(root):
    p = f"{root}/zqx-beta/zqx-locked"
    if os.path.exists(p):
        os.chmod(p, 0o755)


def disk_screen(s):
    """The Disk view on a screen: rule row, the Volume and Counted panels, the compare line
    and the footer; or None."""
    lines = (s or "").splitlines()
    ri = next((n for n, l in enumerate(lines) if re.match(r"^[─-]+ 1 (processes|procs) [─-]+  [━=]+ 2 disk [━=]+$", l)), None)
    if ri is None:
        return None
    body = lines[ri + 1:-1]
    ps = panels(body, ri + 1)
    vp = next((p for p in ps if p["title"].startswith("Volume")), None)
    cp = next((p for p in ps if p["title"].startswith("Counted") or p["title"].startswith("Files  in ")), None)
    if vp is None or cp is None:
        return None
    last = max(p["y"] + len(p["rows"]) + 1 for p in ps) - (ri + 1)
    compare = next((l for l in body[last + 1:] if l.strip()), "")
    return {"rule_y": ri, "body": body, "body_y": ri + 1, "panels": ps, "vol": vp, "cnt": cp, "compare": compare, "footer": lines[-1]}


# A Counted row: mark, name, allocated, logical (from 50 columns inside), the bar or a
# word, file entries (from 60).
COUNT_ROW = re.compile(r"^(.)(.+?) +(≥?(?:\d+\.\d[KMGT]|\d+ B)|-)(?: +(?:≥?(?:\d+\.\d[KMGT]|\d+ B)|-))?(?: +[█▉▊▋▌▍▎▏#]*| +unreadable| +other volume)?(?: +([\d,]+) files?)? *$")


def counted_rows(d):
    """[(selected, name, size, files or None)] of the Counted panel's folder rows."""
    out = []
    for r in (d or {}).get("cnt", {}).get("rows", []):
        m = COUNT_ROW.match(r)
        if m:
            out.append((m.group(1) == "▌", m.group(2).strip(), m.group(3), int(m.group(4).replace(",", "")) if m.group(4) else None))
    return out


def gib(t):
    """"66.4G" -> bytes."""
    m = re.fullmatch(r"([\d.]+)([KMGT])", t or "")
    return None if m is None else float(m.group(1)) * {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}[m.group(2)]


def disk_checks():
    """The DISK tile and the Disk view (2) on disposable roots only: the volume against df
    on the same path, opening Disk without a scan, s and x, the per-folder totals, the
    selection, the views and the inspector kept, widths, NO_COLOR, and the ticker."""
    root = disk_fixture("disk-root")
    pfx = start(140, 44, "disk", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root], kid=True)
    try:
        # --scan-root keeps the SCAN line on row 0 of Processes; the band starts at row 1.
        band = lambda s: "\n".join((s or "").splitlines()[1:])
        s = wait_for(lambda s: s.startswith("SCAN ") and (t := tiles_at(band(s), 140)) is not None and t[3]["big"] not in (None, "-"), timeout=4)
        save("disk-procs-140", s if s is not None else cap())
        t = tiles_at(band(s), 140)
        total, used, avail, mount = df_k(root)
        big = t[3]["big"] if t else None
        record("disk tile: DISK free with the volume's size", t is not None and t[3]["label"].startswith("DISK free") and t[3]["label"].rstrip().endswith(f"of {round(total / (1 << 30))}G"), t and t[3]["label"])
        record("disk tile: free space within 1G of df -k on the same path", gib(big) is not None and abs(gib(big) - avail) <= (1 << 30) * 1.0, f"{big} vs df {avail / (1 << 30):.1f}G")
        lines = s.splitlines()
        record("disk tile: the list frame names the views; Processes is current", re.match(r"^╭─ 1 Processes   2 Disk ─", lines[7]) is not None, lines[7])
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        x3 = 3 * (140 // 5) + 3
        lab = attrs_at(st, 1, x3, x3 + 4) or set()
        key = attrs_at(st, 7, 3, 4) or set()
        cur = attrs_at(st, 7, 5, 14) or set()
        record("disk tile: DISK label bold in the volume color (109); the view keys cyan, Processes bold", "bold" in lab and "fg:109" in lab and "fg36" in key and "bold" in cur, f"{lab} {key} {cur}")
        resize(104, 44)
        wait_for(lambda s: len(s.splitlines()[0]) <= 104, timeout=2)
        kid = read(pfx + ".kid")
        goto_pid(kid)
        before = detail(cap())

        keys("2")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and d["vol"]["rows"] and d["cnt"]["rows"][:1] == ["Not counted yet."], timeout=3)
        save("disk-idle-104", s if s is not None else cap())
        d = disk_screen(s)
        time.sleep(0.6)
        record("disk: 2 opens Disk; nothing is counted and no scan thread starts", d is not None and threads(pfx) == 1 and scan_state_text(cap()) is None, str(threads(pfx)))
        vk = kvs(d["vol"], 10) if d else {}
        total, used, avail, mount = df_k(root)
        free_t = (vk.get("free") or [""])[0].split("  ")[0]
        record("disk: Volume free within 0.3G of df -k (same volume, read again)", gib(free_t) is not None and abs(gib(free_t) - avail) <= 0.3 * (1 << 30), f"{free_t} vs {avail / (1 << 30):.2f}G")
        record("disk: Volume size = df's total", (vk.get("free") or [""])[0].endswith(f"of {total / (1 << 30):.1f}G"), str(vk.get("free")))
        used_t = (vk.get("used") or [""])[0].split("  ")[0]
        record("disk: used by this volume within 0.5G of df -k Used (not summed with others)", gib(used_t) is not None and abs(gib(used_t) - used) <= 0.5 * (1 << 30)
               and (vk.get("used") or [""])[0].endswith("by this volume"), f"{used_t} vs {used / (1 << 30):.2f}G")
        record("disk: mount point = df's; purgeable labeled not read", (vk.get("mount") or [""])[0] == mount and (vk.get("purgeable") or [""])[0] == "not read", str(vk.get("mount")))
        record("disk: Volume and Counted side by side at 104; the rule marks disk", d is not None and d["vol"]["y"] == d["cnt"]["y"] and d["vol"]["x0"] == 0 and d["cnt"]["x1"] == 103
               and boxes_ok(d, 104) and re.match(r"^── 1 processes ─+  ━━ 2 disk ━+$", s.splitlines()[d["rule_y"]]) is not None, "")
        record("disk: idle footer: s, 1 processes, q", d is not None and d["footer"].startswith("s count sizes  1 processes  v layout  q quit"), d and d["footer"])
        keys("1")
        s = wait_for(lambda s: detail(s) is not None, timeout=2)
        keys("2")
        time.sleep(0.6)
        record("disk: 1 then 2: still no scan", threads(pfx) == 1 and (disk_screen(cap()) or {"cnt": {"rows": []}})["cnt"]["rows"][:1] == ["Not counted yet."], "")

        keys("s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and any(r.startswith("≥3.6M allocated · ≥3.6M logical · 4 files") for r in d["cnt"]["rows"]), timeout=5)
        save("disk-done-104", s if s is not None else cap())
        d = disk_screen(s)
        rows = counted_rows(d)
        want = [(True, "zqx-alpha/", "3.0M", 2), (False, "zqx-beta/", "≥512.0K", 1), (False, "files here", "100.0K", 1), (False, "zqx-empty/", "0 B", 0)]
        record("disk: s counts: one row per folder right under the root, largest first, files per row", rows == want, str(rows))
        record("disk: the symlink is not followed or listed", d is not None and "zqx-link" not in "\n".join(d["cnt"]["rows"]), "")
        summary = cnt_summary_a(d)
        record("disk: totals: allocated · logical · 4 files (≥: the locked folder); 1 unreadable; the symlink not followed", summary[0] == "≥3.6M allocated · ≥3.6M logical · 4 files"
               and re.match(r"^1 unreadable · [\d.]+ s · done \d+s ago$", summary[1] or "") is not None and summary[2] == "1 link or other entry not followed", str(summary))
        record("disk: compare line: used by this volume ≠ allocated under the root", d is not None and re.match(r"^ [\d.]+[KMGT] used by this volume  ≠  3\.6M allocated under the root   clones can share blocks", d["compare"]) is not None, d and d["compare"])
        record("disk: done: the scan threads are gone", (nt := threads_down_to(pfx, 1)) == 1, str(nt))
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        cy = d["cnt"]["y"]
        ct = attrs_at(st, cy, d["cnt"]["x0"] + 3, d["cnt"]["x0"] + 10) or set()
        record("disk: Counted title in the counted color (180)", "fg:180" in ct and "bold" in ct, str(ct))
        keys("j")
        s = wait_for(lambda s: [r[0] for r in counted_rows(disk_screen(s))][:2] == [False, True], timeout=2)
        record("disk: j moves the selection to the next folder", s is not None, "")
        keys("1")
        s = wait_for(lambda s: (x := detail(s)) is not None, timeout=2)
        record("disk: 1 goes back; the process selection is kept", s is not None and before is not None and detail(s)[0] == before[0], f"{before and before[0]} -> {detail(s) and detail(s)[0]}")
        keys("Tab")
        s = wait_for(lambda s: [r[0] for r in counted_rows(disk_screen(s))][:2] == [False, True], timeout=2)
        record("disk: tab goes to Disk again; its selection and totals are kept", s is not None, "")
        keys("Escape")
        s = wait_for(lambda s: detail(s) is not None, timeout=2)
        record("disk: esc goes back to Processes", s is not None, "")

        keys("i", "f")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and i["pid"] == kid, timeout=3)
        keys("2")
        s = wait_for(lambda s: disk_screen(s) is not None and insp(s) is None, timeout=2)
        record("disk: 2 from the inspector shows Disk", s is not None, "")
        keys("1")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "files" and i["pid"] == kid, timeout=2)
        record("disk: 1 goes back to the inspector, same process and tab", s is not None, "")
        record("disk: the rule stays above the inspector", s is not None and re.match(r"^━━ 1 processes", s.splitlines()[insp(s)["title_y"] - 1]) is not None, "")
        keys("Escape", "Escape")
        wait_for(lambda s: detail(s) is not None, timeout=2)

        keys("2")
        for cols in (80, 79, 60, 44):
            resize(cols, 44)
            # Drawn at this width: every panel whole and all four rows there (not old rows
            # left by the resize).
            s = wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["x1"] == cols - 1 and boxes_ok(d, cols) and len(counted_rows(d)) == 4, timeout=3)
            save(f"disk-done-{cols}", s if s is not None else cap())
            d = disk_screen(s)
            wide = cols >= 80
            lines = (s or "").splitlines()
            side = d is not None and ((d["vol"]["y"] == d["cnt"]["y"]) if wide else (d["cnt"]["y"] > d["vol"]["y"] and d["vol"]["x1"] == cols - 1))
            if cols >= 48:  # compact boxes, 3 per row
                band_ok = re.match(r"^╭─ CPU \S+ ─+╮╭─ MEM \S+ ─+╮╭─ swap \S+ ─+╮$", lines[0]) is not None and re.match(r"^╭─ DISK \S+ ─+╮╭─ DISK io \S+ ─+╮$", lines[4]) is not None
            else:  # 2 per row
                band_ok = re.match(r"^╭─ CPU \S+ ─+╮╭─ MEM ", lines[0]) is not None and re.match(r"^╭─ swap \S+ ─+╮╭─ DISK \S+", lines[4]) is not None and re.match(r"^╭─ DISK io ", lines[8]) is not None
            record(f"disk {cols}: {'compact boxes 3 per row' if cols >= 48 else 'compact boxes 2 per row'}; {'panels side by side' if wide else 'panels stacked'}; every panel whole", side and band_ok and boxes_ok(d, cols)
                   and [r[1] for r in counted_rows(d)] == ["zqx-alpha/", "zqx-beta/", "files here", "zqx-empty/"], lines[0][:60] if lines else "")
        resize(104, 44)
        keys("q")
        code, same = exited(pfx)
        record("disk: q in Disk exits 0, termios restored", code == "0" and same, f"exit={code}")
    finally:
        disk_unlock(root)
        if os.path.exists(pfx + ".kid"):
            try:
                os.kill(read(pfx + ".kid"), 15)
            except ProcessLookupError:
                pass

    # x cancels: a slow scan (ZMON_SCAN_DELAY_MS) on a root with 300 more files.
    root = disk_fixture("disk-slow", wide=True)
    pfx = start(72, 40, "disk-slow", env="LANG=en_US.UTF-8 NO_COLOR=1 ZMON_SCAN_DELAY_MS=30", args=["--scan-root", root])
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and any("counting" in r for r in d["cnt"]["rows"]), timeout=3)
        save("disk-running-72", s if s is not None else cap())
        d = disk_screen(s)
        record("disk cancel: running: totals 'so far', a counting line with x cancel", d is not None and any(re.match(r"^≥?(?:\d+ B|[\d.]+[KMGT]) allocated · ≥?(?:\d+ B|[\d.]+[KMGT]) logical · [\d,]+ files? so far$", r) for r in d["cnt"]["rows"])
               and any(re.search(r"counting · \d+ s · x cancel$", r) for r in d["cnt"]["rows"]) and d["footer"].startswith("x cancel"), str(d and d["cnt"]["rows"][-6:]))
        keys("x")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and any(r.startswith("cancelled after") for r in d["cnt"]["rows"]), timeout=5)
        save("disk-cancelled-72", s if s is not None else cap())
        d = disk_screen(s)
        part = [r for r in (d["cnt"]["rows"] if d else []) if r.endswith(" (partial)")]
        m = re.match(r"^\S+(?: B)? allocated · \S+(?: B)? logical · ([\d,]+) files? \(partial\)$", part[0]) if part else None
        record("disk cancel: x stops it: partial totals, fewer than all 304 files", m is not None and int(m.group(1).replace(",", "")) < 304, str(part))
        record("disk cancel: the scan threads are gone", (nt := threads_down_to(pfx, 1)) == 1, str(nt))
        record("disk cancel: NO_COLOR: no color codes in the Disk view", s is not None and not re.search(r"\x1b\[(3[0-7]|38;5|4[0-7]|48;5)", tmux("capture-pane", "-e", "-p", "-t", "s")), "")
        keys("q")
        exited(pfx)
    finally:
        disk_unlock(root)

    # The ticker keeps the disk segment, with the list frame (Processes) or the rule (Disk)
    # under it.
    pfx = start(100, 30, "disk-ticker", env="LANG=en_US.UTF-8", args=["--layout", "ticker", "--scan-root", root])
    try:
        s = wait_for(lambda s: len(s.splitlines()) > 2 and re.search(r"│ disk +\S+ free io (?:\d+%|-)$", s.splitlines()[1]) is not None, timeout=4)
        save("disk-ticker-100", s if s is not None else cap())
        m = re.search(r"│ disk +(\S+) free io (?:\d+%|-)$", (s or cap()).splitlines()[1])
        _, _, avail, _ = df_k(root)
        record("disk ticker: disk free within 1G of df, then the list frame", m is not None and gib(m.group(1)) is not None and abs(gib(m.group(1)) - avail) <= 1 << 30
               and (s or "").splitlines()[2].startswith("╭─ 1 Processes"), m and m.group(0))
        keys("2")
        s = wait_for(lambda s: disk_screen(s) is not None, timeout=2)
        record("disk ticker: 2 opens Disk under the ticker (no SCAN line there)", s is not None and re.search(r"│ disk ", s.splitlines()[0]) is not None and s.splitlines()[1].startswith("── 1 processes"), "")
        keys("q")
        exited(pfx)
    finally:
        pass


def scan_state_text(s):
    """The Counted panel's state words, or None when idle."""
    d = disk_screen(s)
    if d is None:
        return None
    t = "\n".join(d["cnt"]["rows"])
    for w in ("counting", "stopping", "cancelled", "unreadable"):
        if w in t:
            return w
    return None


def selected_checks():
    """P3 + Selected on the live process list: the boxed tiles, the list frame with the
    view tabs and the process count, the Selected panel following the highlighted row in
    the list and the tree, the short-pane fallback, search, the inspector, and NO_COLOR."""
    pfx = start(104, 40, "sel", env="-u NO_COLOR LANG=en_US.UTF-8", kid=True)
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        runner, kid = read(pfx + ".ppid"), read(pfx + ".kid")
        s = goto_pid(kid)
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and sp[1] == kid, timeout=3)
        save("sel-list-104", s if s is not None else cap())
        lines = (s or cap()).splitlines()
        fr = list_frame(s)
        n_ps = len(subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout.split())
        m = re.search(r" (\d+) processes ─╮$", fr[2]) if fr else None
        record("sel: list frame: views in the top border, the process count at the right (near ps -ax)", fr is not None and m is not None and abs(int(m.group(1)) - n_ps) <= max(20, n_ps // 20), fr and fr[2])
        record("sel: compact boxed tiles above the frame, no view rule", lines[0].startswith("╭─ CPU ") and lines[3].startswith("╰") and fr is not None and fr[0] == 4 and not any(re.match(r"^[━─]{2} 1 processes", l) for l in lines), "")
        sp = selected_panel(s)
        text = " · ".join(sp[2]) if sp else ""
        me = ps_user(kid)
        record("sel: the Selected panel names the highlighted process: sleep, its pid, i inspect", sp is not None and sp[0] == "sleep" and sp[1] == kid and "i inspect ─╮" in lines[fr[1] + 1], sp and sp[0])
        record("sel: cpu, wait, disk, mem, up, user (you), 0 children, ppid = the runner", re.search(r"^cpu (?:[\d.]+%|-)   wait (?:\d+ ms/s|-)   disk (?:R \S+ · W \S+ MB/s|-)   mem \S+   up \d+[smhd]", sp[2][0] if sp else "") is not None and f"user {me} (you)" in text and "0 children" in text and f"ppid {runner}" in text, sp and sp[2][0])
        record("sel: its parents, nearest first (in bash ‹ …)", sp is not None and re.search(r"(?:^|   )in (bash|sh) ‹ ", sp[2][1]) is not None, sp and sp[2][1])
        record("sel: the panel sits under the frame and above the footer; the list has no detail line", fr is not None and fr[1] + 1 + 4 == len(lines) - 1 and not any(l.startswith("pid ") for l in lines), "")
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        py = fr[1] + 1
        name_a, key_a = attrs_at(st, py, 3, 8) or set(), attrs_at(st, py, 104 - 12, 104 - 11) or set()
        mx = (lines[py + 1].index("mem ") + 4) if py + 1 < len(lines) and "mem " in lines[py + 1] else 0
        mem_a = attrs_at(st, py + 1, mx, mx + 3) or set()
        record("sel: name bold, i cyan, footprint mem bold blue", "bold" in name_a and "fg36" in key_a and "bold" in mem_a and "fg34" in mem_a, f"{name_a} {key_a} {mem_a}")

        keys("j")
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and sp[1] != kid, timeout=2)
        lines2, sel = cap_marked()
        _, rows = list_rows(lines2)
        marked = next((r for r in rows if norm(lines2[sel]).split()[0:1] and r[3] is not None and f" {r[3]} " in lines2[sel] + " "), None) if sel is not None else None
        sp = selected_panel(cap())
        record("sel: j: the panel follows the highlighted row", sp is not None and marked is not None and sp[1] == marked[3], f"panel {sp and sp[1]} row {marked and marked[3]}")
        keys("k")
        wait_for(lambda s: (sp := selected_panel(s)) is not None and sp[1] == kid, timeout=2)

        keys("t")
        s = wait_for(lambda s: "t list" in s and (sp := selected_panel(s)) is not None and sp[1] == kid and len(sp[2]) == 2 and "self " in sp[2][1], timeout=3)
        save("sel-tree-104", s if s is not None else cap())
        sp = selected_panel(s) if s else None
        record("sel: tree: same process; second row adds self · desc none · tree", sp is not None and re.search(r"self (\S+) · desc none · tree (\S+)$", sp[2][1]) is not None, sp and sp[2][1])
        record("sel: tree: header TREE MEM inside the frame", s is not None and re.search(r"^│ PROCESS +PID +USER +CPU% +(?:WAIT(?: ↓)? +DISK(?: ↓)? +)?TREE MEM ↓", s, re.M) is not None, "")
        keys("h")
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and sp[1] == runner, timeout=2)
        sp = selected_panel(s) if s else None
        record("sel: h to the parent (the runner shell): 2 children, desc and tree memory", sp is not None and "2 children" in " ".join(sp[2]) and re.search(r"desc \S+ · tree \S+", sp[2][1]) is not None and "desc none" not in sp[2][1], str(sp and sp[2]))
        keys("t")
        wait_for(lambda s: "t tree" in s, timeout=2)
        goto_pid(kid)

        resize(44, 34)
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and len(sp[2]) == 3 and s.splitlines()[0].startswith("╭─ CPU ") and len(s.splitlines()[0]) == 44, timeout=3)
        save("sel-list-44", s if s is not None else cap())
        sp = selected_panel(s) if s else None
        ls = (s or "").splitlines()
        record("sel 44: compact boxes 2 per row, the list frame, a 3-row panel: cpu mem up (wait, disk) / user · children · ppid / parents", s is not None and ls[4].startswith("╭─ swap ") and ls[8].startswith("╭─ DISK io ") and ls[12].startswith("╭─ 1 Processes")
               and re.match(r"^cpu \S+  mem \S+  up ", sp[2][0]) is not None and sp[2][1].startswith(f"user {me[:8]}") and re.match(r"^in (bash|sh) ", sp[2][2]) is not None, str(sp and sp[2]))
        record("sel 44: every row fits", s is not None and all(len(l) <= 44 for l in ls), "")
        keys("t")
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and len(sp[2]) == 4, timeout=3)
        save("sel-tree-44", s if s is not None else cap())
        sp = selected_panel(s) if s else None
        record("sel 44 tree: a 4th row: self · desc · tree", sp is not None and re.match(r"^self \S+ · desc \S+ · tree \S+", sp[2][3]) is not None, str(sp and sp[2]))
        keys("t")

        resize(104, 11)
        s = wait_for(lambda s: (fr := list_frame(s)) is not None and fr[1] is not None and s.splitlines()[fr[1]].startswith(f"╰─ pid {kid} · up "), timeout=3)
        save("sel-short-104x11", s if s is not None else cap())
        ls = (s or "").splitlines()
        record("sel 104x11: short: bare tiles, no panel; the detail in the frame's bottom border", s is not None and selected_panel(s) is None and ls[0].startswith("CPU ") and (d := detail(s)) is not None and d[0] == kid and d[1] == runner
               and len(list_rows(ls)[1]) >= 3, ls[list_frame(s)[1]][:60] if s else "")
        resize(104, 40)
        wait_for(lambda s: selected_panel(s) is not None, timeout=3)

        keys("/")
        s = wait_for(lambda s: prompt(s) is not None, timeout=2)
        ls = (s or "").splitlines()
        record("sel: search: the matches with the view rule, no frame", s is not None and list_frame(s) is None and any(re.match(r"^━━ 1 processes", l) for l in ls), "")
        keys("Escape")
        s = wait_for(lambda s: selected_panel(s) is not None and list_frame(s) is not None, timeout=2)
        record("sel: esc: the frame and panel again, same process", s is not None and selected_panel(s)[1] == kid, "")
        keys("i")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["pid"] == kid, timeout=3)
        record("sel: i inspects the panel's process; the view rule above it", s is not None and re.match(r"^━━ 1 processes", s.splitlines()[insp(s)["title_y"] - 1]) is not None, "")
        keys("Escape")
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and sp[1] == kid, timeout=2)
        record("sel: esc back: same selection", s is not None, "")
        keys("2")
        s = wait_for(lambda s: disk_screen(s) is not None, timeout=2)
        keys("1")
        s = wait_for(lambda s: (sp := selected_panel(s)) is not None and sp[1] == kid, timeout=2)
        record("sel: 2 then 1: Disk and back, same selection", s is not None, "")
        keys("q")
        exited(pfx)
    finally:
        try:
            os.kill(read(pfx + ".kid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass

    pfx = start(80, 30, "sel-nocolor", env="LANG=en_US.UTF-8 NO_COLOR=1", kid=True)
    try:
        s = wait_for(lambda s: selected_panel(s) is not None and list_frame(s) is not None and s.startswith("╭─ CPU "), timeout=5)
        save("sel-nocolor-80", s if s is not None else cap())
        raw = tmux("capture-pane", "-e", "-p", "-t", "s")
        record("sel NO_COLOR: boxes, frame, and panel; no color codes", s is not None and not re.search(r"\x1b\[(3[0-7]|38;5|4[0-7]|48;5)", raw), "")
        keys("q")
        exited(pfx)
    finally:
        try:
            os.kill(read(pfx + ".kid"), 15)
        except (ProcessLookupError, FileNotFoundError, ValueError):
            pass


def nav_fixture(name):
    """A disposable nested root for drill-down: zqx-alpha (2 MiB, zqx-deep with 1 MiB and
    zqx-deeper with 384 KiB, a symlink and a fifo), zqx-wide (40 folders of 1..40 KiB),
    zqx-beta (512 KiB and an unreadable folder), zqx-many (300 files of 1 KiB, slow to
    read with the delay hook), and a 100 KiB file at the top."""
    root = os.path.join(OUT, name)
    def mk(p, n):
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(b"z" * n)
    mk(f"{root}/zqx-alpha/zqx-a1.bin", 2 << 20)
    mk(f"{root}/zqx-alpha/zqx-deep/zqx-a2.bin", 1 << 20)
    mk(f"{root}/zqx-alpha/zqx-deep/zqx-deeper/zqx-a3.bin", 384 << 10)
    if not os.path.lexists(f"{root}/zqx-alpha/zqx-link2"):
        os.symlink("zqx-deep", f"{root}/zqx-alpha/zqx-link2")
    if not os.path.exists(f"{root}/zqx-alpha/zqx-fifo"):
        os.mkfifo(f"{root}/zqx-alpha/zqx-fifo")
    for k in range(40):
        mk(f"{root}/zqx-wide/zqx-w{k:02d}/zqx-f.bin", (k + 1) << 10)
    mk(f"{root}/zqx-beta/zqx-b1.bin", 512 << 10)
    mk(f"{root}/zqx-beta/zqx-locked/zqx-hidden.bin", 4096)
    os.chmod(f"{root}/zqx-beta/zqx-locked", 0)
    for k in range(300):
        mk(f"{root}/zqx-many/zqx-{k:03d}.bin", 1024)
    mk(f"{root}/zqx-top.txt", 100 << 10)
    return root


def cnt_title(d):
    m = re.match(r"^(?:Counted|Files)  in (.+)$", (d or {}).get("cnt", {}).get("title", ""))
    return m.group(1) if m else None


def pick_row(name):
    """Selects the Counted row named name: g, then j as many times as its index."""
    keys("g")
    s = wait_for(lambda s: (r := counted_rows(disk_screen(s))) and r[0][0], timeout=2)
    names = [r[1] for r in counted_rows(disk_screen(s))]
    keys(*(["j"] * names.index(name))) if name in names and names.index(name) else None
    wait_for(lambda s: (r := sel_row(disk_screen(s))) is not None and r[1] == name, timeout=2)


def sel_row(d):
    return next((r for r in counted_rows(d) if r[0]), None)


def nav_checks():
    """Enter and backspace in the Counted panel on a disposable nested root: the path,
    each level's rows from the totals already counted, what is not a folder, the parent's
    selection and scroll kept, during a scan, after x, a new s resetting to the root,
    and narrow and short panes."""
    root = nav_fixture("nav-root")
    pfx = start(104, 40, "nav", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and "done" in (cnt_summary_a(d)[1] or ""), timeout=6)
        save("nav-root-104", s if s is not None else cap())
        d = disk_screen(s)
        rows = counted_rows(d)
        exp = expected_alloc(os.path.realpath(root))
        order = sorted(exp, key=lambda k: (-exp[k]["alloc"], -exp[k]["bytes"], k == "files here", k))
        want = [(i == 0, k if k == "files here" else k + "/", ("≥" if k == "zqx-beta" else "") + fsize(exp[k]["alloc"]), exp[k]["files"]) for i, k in enumerate(order)]
        record("nav: root rows: folders end with /, files here, largest allocated first; the first selected", rows == want, f"{rows} want {want}")
        record("nav: root: no back key in the footer; enter open", d is not None and d["footer"].startswith("↵ open  f Finder  ↑/↓ select") and "⌫" not in d["footer"], d and d["footer"])
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-alpha"), timeout=2)
        save("nav-alpha-104", s if s is not None else cap())
        d = disk_screen(s)
        total, state, notes = cnt_summary_a(d)
        record("nav: enter opens zqx-alpha: its files and zqx-deep, from the totals already counted", counted_rows(d) == [(True, "files in zqx-alpha", "2.0M", 1), (False, "zqx-deep/", "1.4M", 2)]
               and total == "3.4M allocated · 3.4M logical · 3 files" and threads(pfx) == 1, str(counted_rows(d)))
        record("nav: the symlink and the fifo: not followed, not counted", notes == "2 links or other entries not followed", str(notes))
        record("nav: footer has ⌫ back", d is not None and "⌫ back" in d["footer"], d and d["footer"])
        keys("Enter")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["title"].startswith("Files  in ") and (cnt_title(d) or "").endswith("/zqx-alpha"), timeout=3)
        record("nav: enter on the files row lists the files there", s is not None, "")
        keys("BSpace")
        wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["title"].startswith("Counted"), timeout=2)
        keys("j", "Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-alpha/zqx-deep") and len(counted_rows(disk_screen(s))) == 2, timeout=2)
        d = disk_screen(s)
        record("nav: two levels down: zqx-alpha/zqx-deep", counted_rows(d) == [(True, "files in zqx-deep", "1.0M", 1), (False, "zqx-deeper/", "384.0K", 1)], str(counted_rows(d)))
        keys("BSpace")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-alpha"), timeout=2)
        record("nav: backspace: back in zqx-alpha, zqx-deep still selected", s is not None and (sel_row(disk_screen(s)) or ("",) * 2)[1] == "zqx-deep/", str(sel_row(disk_screen(s))))
        keys("BSpace")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and not (cnt_title(d) or "/zqx").endswith("/zqx-alpha"), timeout=2)
        record("nav: backspace again: the root, zqx-alpha still selected; no new scan", s is not None and (sel_row(disk_screen(s)) or ("",) * 2)[1] == "zqx-alpha/" and threads(pfx) == 1, str(sel_row(disk_screen(s))))
        keys("BSpace")
        s = wait_for(lambda s: "this is the scan root" in footer(s), timeout=2)
        record("nav: backspace at the root: says so", s is not None, footer(cap()))

        pick_row("zqx-beta/")
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-beta"), timeout=2)
        d = disk_screen(s)
        locked = next((r for r in (d["cnt"]["rows"] if d else []) if "zqx-locked/" in r), "")
        record("nav: an unreadable folder: '-' and 'unreadable', not 0 B", re.search(r"zqx-locked/ +- +- +unreadable", locked) is not None, locked)
        keys("BSpace")
        wait_for(lambda s: not (cnt_title(disk_screen(s)) or "/zqx-beta").endswith("/zqx-beta"), timeout=2)
        pick_row("zqx-wide/")
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-wide"), timeout=2)
        keys("G")
        s = wait_for(lambda s: (r := sel_row(disk_screen(s))) is not None and r[1] == "zqx-w00/", timeout=2)
        save("nav-wide-bottom", s if s is not None else cap())
        before = [l for l in (s or "").splitlines()]
        sel_y = next((n for n, l in enumerate(before) if "▌zqx-w00/" in l), None)
        first = next((r for r in counted_rows(disk_screen(s)) if True), None)
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-wide/zqx-w00"), timeout=2)
        record("nav: G then enter: the smallest folder, zqx-w00 (1 KiB logical, one 4 KiB block)", s is not None and counted_rows(disk_screen(s))[:1] == [(True, "files in zqx-w00", "4.0K", 1)], "")
        keys("BSpace")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-wide"), timeout=2)
        after = (s or "").splitlines()
        record("nav: back: the parent's scroll and selection kept (same row on screen, same first row)", sel_y is not None and len(after) > sel_y and "▌zqx-w00/" in after[sel_y]
               and counted_rows(disk_screen(s))[:1] == [first], f"row {sel_y}")
        keys("BSpace")

        for cols, rows_ in ((44, 34), (104, 16)):
            keys("g", "Enter", "j", "Enter")  # zqx-alpha, then zqx-deep
            resize(cols, rows_)
            s = wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["x1"] == cols - 1 and boxes_ok(d, cols) and sel_row(d) is not None
                         and (cnt_title(d) or "").endswith("zqx-deep"), timeout=3)
            save(f"nav-deep-{cols}x{rows_}", s if s is not None else cap())
            d = disk_screen(s)
            record(f"nav {cols}x{rows_}: in zqx-deep: the path's end kept, panels whole, the selection shown", s is not None and sel_row(d)[1] in ("files in zqx-deep", "files here") and all(len(l) <= cols for l in s.splitlines()), str(d and cnt_title(d)))
            keys("BSpace", "BSpace")
            resize(104, 40)
            wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["x1"] == 103, timeout=3)
        keys("q")
        exited(pfx)
    finally:
        disk_unlock(root)

    # During a scan (25 ms per entry: zqx-many takes about 8 s): open folders as they are
    # counted, cancel inside one, then a new s goes back to the root.
    pfx = start(104, 40, "nav-live", env="-u NO_COLOR LANG=en_US.UTF-8 ZMON_SCAN_DELAY_MS=25", args=["--scan-root", root])
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and any(r[1] == "zqx-alpha/" and r[2] == "3.4M" for r in counted_rows(d)) and "counting" in (cnt_summary_a(d)[1] or ""), timeout=8)
        rows = counted_rows(disk_screen(s))
        i = next((n for n, r in enumerate(rows) if r[1] == "zqx-alpha/"), 0)
        keys(*(["j"] * i), "Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-alpha"), timeout=2)
        save("nav-live-alpha", s if s is not None else cap())
        d = disk_screen(s)
        total, state, _ = cnt_summary_a(d)
        record("nav live: enter during the scan: zqx-alpha's rows, 'so far', still counting", s is not None and "counting" in (state or "") and (total or "").endswith(" so far")
               and [r[1] for r in counted_rows(d)] == ["files in zqx-alpha", "zqx-deep/"], f"{total} | {state}")
        keys("BSpace")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and "counting" in (cnt_summary_a(d)[1] or "") and (r := sel_row(d)) is not None and r[1] == "zqx-alpha/", timeout=2)
        record("nav live: back to the root while counting; zqx-alpha still selected as rows reorder", s is not None, str(sel_row(disk_screen(cap()))))
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-alpha"), timeout=2)
        keys("x")
        s = wait_for(lambda s: "cancelled after" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=5)
        d = disk_screen(s)
        record("nav live: x inside a folder: the view stays, totals marked (partial)", s is not None and (cnt_title(d) or "").endswith("/zqx-alpha") and (cnt_summary_a(d)[0] or "").endswith(" (partial)"), str(cnt_summary_a(d)))
        keys("s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and (cnt_title(d) or "").endswith("/zqx-alpha") and re.match(r"^(⣾|⣽|⣻|⢿|⡿|⣟|⣯|⣷) counting this folder|^counted ", cnt_summary_a(d)[1] or ""), timeout=3)
        record("nav live: after x, s inside zqx-alpha counts that folder and the view stays", s is not None, str(cnt_summary_a(disk_screen(cap()))))
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and (cnt_title(d) or "").endswith("/zqx-alpha") and re.match(r"^counted \d+s ago · 0 unreadable", cnt_summary_a(d)[1] or ""), timeout=10)
        d = disk_screen(s)
        record("nav live: the folder count done: zqx-alpha whole, not partial", s is not None and cnt_summary_a(d)[0] == "3.4M allocated · 3.4M logical · 3 files", str(cnt_summary_a(d)))
        keys("BSpace")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and (r := sel_row(d)) is not None and r[1] == "zqx-alpha/", timeout=2)
        d = disk_screen(s)
        record("nav live: the root is still partial; zqx-alpha counted apart", s is not None and (cnt_summary_a(d)[0] or "").endswith(" (partial)") and (cnt_summary_a(d)[1] or "").startswith("zqx-alpha/ counted ")
               and "(partial)" in d["compare"], str(cnt_summary_a(d)))
        keys("s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and not (cnt_title(d) or "x/zqx-alpha").endswith("/zqx-alpha") and "counting" in (cnt_summary_a(d)[1] or "") and "⌫" not in d["footer"], timeout=3)
        record("nav live: s at the root counts the whole root again", s is not None, str(cnt_title(disk_screen(cap()))))
        keys("x")
        wait_for(lambda s: "cancelled after" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=5)
        keys("q")
        exited(pfx)
    finally:
        disk_unlock(root)


def fsize(b):
    """disk.fmt_size in Python."""
    for unit, k in (("T", 40), ("G", 30), ("M", 20), ("K", 10)):
        if b >= 1 << k:
            return f"{b / (1 << k):.1f}{unit}"
    return f"{b} B"


def alloc_fixture(name):
    """A disposable root for allocated sizes and the cache: a 1 MiB file (zqx-a), a 2 MiB
    file hard-linked from two sibling folders (zqx-alt, zqx-big), a 256 MiB sparse file
    with 4 KiB written (zqx-sparse), an unreadable folder (zqx-locked), a 100 KiB file at
    the top, a symlink, and zqx-images/zqx-vol.sparseimage, a disk image mounted at
    zqx-mnt with a 1 MiB file inside (not this volume: not crossed)."""
    root = os.path.realpath(os.path.join(OUT, name))
    def mk(p, n):
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(b"z" * n)
    mk(f"{root}/zqx-a/zqx-plain.bin", 1 << 20)
    mk(f"{root}/zqx-big/zqx-shared.bin", 2 << 20)
    os.makedirs(f"{root}/zqx-alt", exist_ok=True)
    if not os.path.exists(f"{root}/zqx-alt/zqx-shared-link.bin"):
        os.link(f"{root}/zqx-big/zqx-shared.bin", f"{root}/zqx-alt/zqx-shared-link.bin")
    os.makedirs(f"{root}/zqx-sparse", exist_ok=True)
    with open(f"{root}/zqx-sparse/zqx-hole.img", "wb") as f:
        f.truncate(256 << 20)
        f.write(b"z" * 4096)
    mk(f"{root}/zqx-locked/zqx-hidden.bin", 4096)
    os.chmod(f"{root}/zqx-locked", 0)
    mk(f"{root}/zqx-top.txt", 100 << 10)
    if not os.path.lexists(f"{root}/zqx-link"):
        os.symlink("/usr", f"{root}/zqx-link")
    os.makedirs(f"{root}/zqx-images", exist_ok=True)
    os.makedirs(f"{root}/zqx-mnt", exist_ok=True)
    img = f"{root}/zqx-images/zqx-vol.sparseimage"
    mounted = False
    if not os.path.exists(img):
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "20m", "-type", "SPARSE", "-fs", "APFS", "-volname", "ZQXVOL", img], capture_output=True)
    r = subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", f"{root}/zqx-mnt", img], capture_output=True, text=True)
    if r.returncode == 0:
        mounted = True
        mk(f"{root}/zqx-mnt/zqx-inside.bin", 1 << 20)
    return root, mounted


def alloc_unfix(root, mounted):
    p = f"{root}/zqx-locked"
    if os.path.exists(p):
        os.chmod(p, 0o755)
    if mounted:
        subprocess.run(["hdiutil", "detach", "-quiet", f"{root}/zqx-mnt"], capture_output=True)


def expected_alloc(root):
    """Per top-level folder (and "files here"): allocated (st_blocks x 512, a hard-linked
    file once, in its alphabetically first path), logical, and file entries, computed
    with os.scandir: no symlinks followed, no other device, unreadable folders skipped."""
    dev = os.lstat(root).st_dev
    out, links = {}, {}
    def add(top, k, v):
        out.setdefault(top, {"alloc": 0, "bytes": 0, "files": 0})[k] += v
    def walk(d, top):
        try:
            if os.stat(d).st_dev != dev:
                return
            ents = list(os.scandir(d))
        except OSError:
            return
        for e in ents:
            t = top or (e.name if e.is_dir(follow_symlinks=False) else "files here")
            if e.is_dir(follow_symlinks=False):
                walk(e.path, t)
            elif e.is_file(follow_symlinks=False):
                st = e.stat(follow_symlinks=False)
                add(t, "bytes", st.st_size)
                add(t, "files", 1)
                if st.st_nlink > 1:
                    links.setdefault((st.st_dev, st.st_ino), []).append((e.path, t, st.st_blocks * 512))
                else:
                    add(t, "alloc", st.st_blocks * 512)
    walk(root, None)
    for lst in links.values():
        path, t, blocks = min(lst)
        add(t, "alloc", blocks)
    return out


ALLOC_ROW = re.compile(r"^(.)(.+?) +(≥?(?:\d+\.\d[KMGT]|\d+ B)|-) +(≥?(?:\d+\.\d[KMGT]|\d+ B)|-)(?: +[█▉▊▋▌▍▎▏#]*| +unreadable| +other volume)?(?: +([\d,]+) files?)? *$")


def alloc_rows(d):
    """[(name, allocated, logical, files)] of the Counted panel's rows (wide: with the
    logical column)."""
    out = []
    for r in (d or {}).get("cnt", {}).get("rows", []):
        m = ALLOC_ROW.match(r)
        if m and not r.strip().startswith("allocated"):
            out.append((m.group(2).strip(), m.group(3), m.group(4), int(m.group(5).replace(",", "")) if m.group(5) else None))
    return out


def cache_files():
    try:
        return sorted(f for f in os.listdir(CACHE) if f.startswith("zmon-") and f.endswith(".zsc"))
    except FileNotFoundError:
        return []


def cache_checks():
    """Allocated sizes and the scan cache, on a disposable root (never the home folder):
    each row's allocated, logical, and files against an independent os.scandir sum, a
    hard-linked file once across sibling folders, a sparse file, an unreadable folder, a
    mounted disk image not crossed; the cache file private and atomic; the saved count
    after a restart (and its drill-down) while the volume stays live; s again giving the
    same totals; x leaving the saved count as it was; a corrupt, other-version, or
    replaced root's cache not shown; at most 16 cache files; and 44 columns."""
    root, mounted = alloc_fixture("alloc-root")
    want = expected_alloc(root)
    name_of = lambda k: k if k == "files here" else k + "/"
    def check_rows(d, label):
        rows = alloc_rows(d)
        got = {r[0]: r for r in rows}
        bad = []
        for k, v in want.items():
            r = got.get(name_of(k))
            exp = (fsize(v["alloc"]), fsize(v["bytes"]), v["files"])
            if r is None or (r[1].lstrip("≥"), r[2].lstrip("≥"), r[3]) != exp:
                bad.append((k, r and r[1:], exp))
        allocs = [want[r[0].rstrip("/")]["alloc"] if r[0] != "files here" else want["files here"]["alloc"] for r in rows if r[0].rstrip("/") in want or r[0] == "files here"]
        record(f"cache {label}: every row's allocated, logical, and files = an os.scandir sum (hard link once, first path)", not bad, str(bad[:3]))
        record(f"cache {label}: rows ranked by allocated, not logical", allocs == sorted(allocs, reverse=True), str([r[:2] for r in rows]))
        return rows
    try:
        record("cache: hdiutil mounted a sparse disk image inside the root", mounted, "")
        pfx = start(104, 44, "cache1", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["rows"][:1] == ["Not counted yet."], timeout=3)
        others = set(cache_files())  # earlier checks' roots
        record("cache: first run: no saved count for this root, nothing counted until s", s is not None, str(sorted(others)))
        keys("s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and "done" in (cnt_summary_a(d)[1] or ""), timeout=8)
        save("cache-done-104", s if s is not None else cap())
        d = disk_screen(s)
        rows = check_rows(d, "complete")
        got = {r[0]: r for r in rows}
        record("cache: the hard-linked file: allocated in zqx-alt (first path), 0 B in zqx-big, logical in both",
               got.get("zqx-alt/", ("",) * 4)[1:3] == ("2.0M", "2.0M") and got.get("zqx-big/", ("",) * 4)[1:3] == ("0 B", "2.0M"), str((got.get("zqx-alt/"), got.get("zqx-big/"))))
        sp = got.get("zqx-sparse/", ("",) * 4)
        record("cache: the sparse file: 256.0M logical, a few KiB allocated", sp[2] == "256.0M" and (gib(sp[1]) or 1e12) < 1 << 20, str(sp))
        lk = next((r for r in d["cnt"]["rows"] if "zqx-locked/" in r), "")
        mt = next((r for r in d["cnt"]["rows"] if "zqx-mnt/" in r), "")
        total, state, notes = cnt_summary_a(d)
        record("cache: the unreadable folder '-' and 'unreadable'; the mount point '-' and 'another volume: not read'", re.search(r"zqx-locked/ +- +- +unreadable$", lk) is not None
               and re.search(r"zqx-mnt/ +- +- +other volume$", mt) is not None, f"{lk} | {mt}")
        record("cache: the folder's totals: allocated · logical · files; notes: mount point not crossed, link not followed", re.match(r"^≥\S+ allocated · ≥\S+ logical · [\d,]+ files$", total or "") is not None
               and "1 mount point not crossed" in (notes or "") and "1 link or other entry not followed" in (notes or ""), f"{total} | {notes}")
        record("cache: compare line: the volume's use ≠ allocated under the root; clones may share blocks", re.match(r"^ \S+ used by this volume  ≠  \S+ allocated under the root   clones can share blocks", d["compare"]) is not None, d["compare"])
        keys(*(["j"] * [r[0] for r in rows].index("zqx-big/")), "Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-big"), timeout=2)
        _, _, notes = cnt_summary_a(disk_screen(s))
        record("cache: in zqx-big: '1 hard-linked here (blocks once, first path)'", "1 hard-linked here (blocks once, first path)" in (notes or ""), str(notes))
        keys("BSpace", "g")
        files = sorted(set(cache_files()) - others)
        cpath = os.path.join(CACHE, files[0]) if files else ""
        record("cache: a complete count is saved: one file, folder 0700, file 0600", len(files) == 1 and oct(os.stat(CACHE).st_mode & 0o777) == "0o700" and oct(os.stat(cpath).st_mode & 0o777) == "0o600"
               and not [f for f in os.listdir(CACHE) if f.startswith(".zmon-")], str(files))
        blob = open(cpath, "rb").read() if cpath else b""
        record("cache: no file names in it (folders only)", blob and b"zqx-plain.bin" not in blob and b"zqx-shared" not in blob and b"zqx-alt" in blob, f"{len(blob)} bytes")
        keys("q")
        exited(pfx)

        # Restart: the saved count at once, live volume, drill-down; s again: the same.
        pfx = start(104, 44, "cache2", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and "saved" in (cnt_summary_a(d)[1] or ""), timeout=3)
        save("cache-restart-104", s if s is not None else cap())
        d = disk_screen(s)
        record("cache: restart: the saved count shows before any s, dated, no scan thread", s is not None and threads(pfx) == 1 and re.match(r"^saved \d+[smhd].* ago · 1 unreadable · s counts again$", cnt_summary_a(d)[1] or "") is not None
               and d["cnt"]["right"] == "saved", str(cnt_summary_a(d)[1]))
        check_rows(d, "saved")
        total, used, avail, _ = df_k(root)
        vf = (kvs(d["vol"], 10).get("free") or [""])[0].split("  ")[0]
        record("cache: the Volume panel stays live (free within 0.3G of df now)", gib(vf) is not None and abs(gib(vf) - avail) <= 0.3 * (1 << 30), f"{vf} vs {avail / (1 << 30):.2f}G")
        keys(*(["j"] * [r[0] for r in alloc_rows(d)].index("zqx-big/")), "Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-big"), timeout=2)
        record("cache: drill-down in the saved count", s is not None and [r[0] for r in alloc_rows(disk_screen(s))] == ["files in zqx-big"], "")
        keys("BSpace", "s")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and "done" in (cnt_summary_a(d)[1] or ""), timeout=8)
        rows2 = alloc_rows(disk_screen(s))
        record("cache: s again: the same totals (stable), saved again", rows2 == alloc_rows(d) and sorted(set(cache_files()) - others) == files, str(rows2[:3]))
        keys("q")
        exited(pfx)

        # x never replaces the saved count.
        before = open(cpath, "rb").read()
        mtime = os.stat(cpath).st_mtime_ns
        pfx = start(104, 44, "cache3", env="-u NO_COLOR LANG=en_US.UTF-8 ZMON_SCAN_DELAY_MS=200", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        wait_for(lambda s: "counting" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=3)
        keys("x")
        s = wait_for(lambda s: "cancelled after" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=5)
        record("cache: x: partial, and it says the saved count is kept", s is not None and "saved count kept" in (cnt_summary_a(disk_screen(s))[1] or ""), str(cnt_summary_a(disk_screen(cap()))[1]))
        keys("q")
        exited(pfx)
        record("cache: x left the saved file as it was", open(cpath, "rb").read() == before and os.stat(cpath).st_mtime_ns == mtime, "")
        pfx = start(44, 34, "cache4", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2")
        s = wait_for(lambda s: (d := disk_screen(s)) is not None and "saved" in (cnt_summary_a(d)[1] or "") and boxes_ok(d, 44), timeout=3)
        save("cache-restart-44", s if s is not None else cap())
        d = disk_screen(s)
        record("cache 44: the saved count: rows with allocated only, totals with logical, panels whole", s is not None and all(len(l) <= 44 for l in s.splitlines())
               and re.match(r"^≥\S+ allocated · ≥\S+ logical · ", cnt_summary_a(d)[0] or "") is not None and not any("allocated" in r and "logical" in r for r in d["cnt"]["rows"][:1]), str(cnt_summary_a(d)[0]))
        keys("q")
        exited(pfx)

        # A cache that is cut, from another version, or for a replaced root is not shown.
        def restart_note(label):
            pfx = start(104, 44, label, env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
            wait_for(lambda s: detail(s) is not None, timeout=4)
            keys("2")
            s = wait_for(lambda s: (d := disk_screen(s)) is not None and d["cnt"]["rows"][:1] == ["Not counted yet."], timeout=3)
            note = (disk_screen(s) or {"cnt": {"rows": []}})["cnt"]["rows"][3:4]
            keys("q")
            exited(pfx)
            return s is not None, note[0] if note else ""
        with open(cpath, "wb") as f:
            f.write(before[: len(before) // 2])
        ok, note = restart_note("cache5")
        record("cache: a cut file: not shown, 'could not be read'", ok and note == "saved count unreadable: s counts again", note)
        other = bytearray(before)
        other[6] ^= 0x7F  # the version
        with open(cpath, "wb") as f:
            f.write(bytes(other))
        ok, note = restart_note("cache6")
        record("cache: another version: not shown", ok and note == "saved count from another zmon version: s counts again", note)
        with open(cpath, "wb") as f:
            f.write(before)
        alloc_unfix(root, mounted)
        mounted = False
        moved = root + ".old"
        os.rename(root, moved)
        os.makedirs(root)
        ok, note = restart_note("cache7")
        record("cache: the root replaced (another inode at the path): not shown", ok and note == "saved count is for a replaced folder: s counts again", note)
        os.rmdir(root)
        os.rename(moved, root)

        # At most 16 files: the oldest go; other files stay.
        for k in range(18):
            fp = os.path.join(CACHE, f"zmon-{k:016x}.zsc")
            with open(fp, "wb") as f:
                f.write(b"ZMONSC")
            os.utime(fp, (1_000_000 + k, 1_000_000 + k))
        with open(os.path.join(CACHE, "zqx-keep.txt"), "w") as f:
            f.write("not a cache")
        pfx = start(104, 44, "cache8", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        wait_for(lambda s: "done" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=8)
        keys("q")
        exited(pfx)
        left = cache_files()
        record("cache: at most 16 files: the oldest removed, this root's kept, other files untouched", len(left) == 16 and files[0] in left and "zmon-0000000000000000.zsc" not in left
               and os.path.exists(os.path.join(CACHE, "zqx-keep.txt")), f"{len(left)} files")
    finally:
        alloc_unfix(root, mounted)


def cnt_summary_a(d):
    """The Counted panel's rows after the folder rows: (totals, state, notes)."""
    rows = (d or {}).get("cnt", {}).get("rows", [])
    i = next((n for n, r in enumerate(rows) if re.match(r"^≥?(?:\d+ B|\S+) allocated · ", r)), None)
    if i is None:
        return None, None, None
    return rows[i], rows[i + 1] if i + 1 < len(rows) else None, " · ".join(r for r in rows[i + 2:i + 4] if r)


FILE_ROW = re.compile(r"^(.)(.+?) +(\d+\.\d[KMGT]|\d+ B) +(\d+\.\d[KMGT]|\d+ B)(?: +[█▉▊▋▌▍▎▏#]*)?(?: +(cloud-only|sparse/cmp|\d+ links))? *$")


def file_rows_d(d):
    """[(selected, name, allocated, logical, tag)] of the Files panel."""
    out = []
    for r in (d or {}).get("cnt", {}).get("rows", []):
        m = FILE_ROW.match(r)
        if m and not r.strip().startswith("allocated"):
            out.append((m.group(1) == "▌", m.group(2).strip(), m.group(3), m.group(4), m.group(5)))
    return out


def files_summary(d):
    rows = (d or {}).get("cnt", {}).get("rows", [])
    i = next((n for n, r in enumerate(rows) if re.match(r"^\S+(?: B)? allocated · .* here$", r)), None)
    return (rows[i], rows[i + 1], " · ".join(r for r in rows[i + 2:i + 4] if r)) if i is not None else (None, None, None)


def expected_files(folder):
    """Regular files directly in folder, as the Files panel lists them: (name, allocated,
    logical, tag), largest allocated first."""
    out = []
    for e in os.scandir(folder):
        if e.is_file(follow_symlinks=False):
            st = e.stat(follow_symlinks=False)
            a = st.st_blocks * 512
            tag = "sparse/cmp" if a < st.st_size else (f"{st.st_nlink} links" if st.st_nlink > 1 else None)
            out.append((e.name, a, st.st_size, tag))
    out.sort(key=lambda x: (-x[1], -x[2], x[0]))
    return out


def files_checks():
    """Files in a folder and Show in Finder, on a disposable root with a mocked open (a
    script that only writes its arguments): the listing against os.scandir (allocated
    first, logical apart, sparse and hard-link tags, other entries counted not listed),
    the reveal's arguments for a file and a folder, a renamed, replaced, or gone entry
    refused, r, back keeping each parent's row, the 500-row limit on 1,200 files, a slow
    listing left at once, the saved count, and 44 columns."""
    root = os.path.realpath(os.path.join(OUT, "files-root"))
    def mk(p, n):
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(b"z" * n)
    d = f"{root}/zqx-d"
    mk(f"{d}/zqx-big.bin", 3 << 20)
    mk(f"{d}/zqx-small.txt", 10)
    mk(f"{d}/zqx-mid.bin", 512 << 10)
    with open(f"{d}/zqx-hole.img", "wb") as f:
        f.truncate(64 << 20)
        f.write(b"z" * 4096)
    if not os.path.exists(f"{d}/zqx-twin.bin"):
        os.link(f"{d}/zqx-mid.bin", f"{d}/zqx-twin.bin")
    os.makedirs(f"{d}/zqx-sub", exist_ok=True)
    if not os.path.lexists(f"{d}/zqx-sym"):
        os.symlink("zqx-big.bin", f"{d}/zqx-sym")
    for k in range(1200):
        mk(f"{root}/zqx-many/zqx-{k:04d}.bin", (k % 97 + 1) * 1000)
    mk(f"{root}/zqx-gone/zqx-f.bin", 4096)
    log = os.path.join(OUT, "reveal.log")
    mock = os.path.join(OUT, "mock-open.sh")
    with open(mock, "w") as f:
        f.write(f"#!/bin/sh\nprintf '%s\\n' \"$@\" >> '{log}'\n")
    os.chmod(mock, 0o755)
    revealed = lambda: open(log).read().splitlines() if os.path.exists(log) else []

    def wait_revealed(n):
        """The log once it has n lines (or after 5 s). zmon does not wait for open, and on a
        busy Mac the mock's shell can take over a second to start and write."""
        end = time.monotonic() + 5
        while len(revealed()) < n and time.monotonic() < end:
            time.sleep(0.05)
        time.sleep(0.2)  # a line more would be a wrong call
        return revealed()
    env = f"-u NO_COLOR LANG=en_US.UTF-8 ZMON_REVEAL_BIN={mock}"
    pfx = start(104, 44, "files", env=env, args=["--scan-root", root])
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        wait_for(lambda s: "done" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=8)
        shutil.rmtree(f"{root}/zqx-gone")  # gone after the count
        pick_row("zqx-gone/")
        keys("f")
        s = wait_for(lambda s: "it is gone: not revealed" in footer(s), timeout=2)
        record("files: f on a folder gone since the count: refused, nothing run", s is not None and revealed() == [], footer(cap()))
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-gone"), timeout=2)
        pick_row("files here" if "files here" in [r[1] for r in counted_rows(disk_screen(cap()))] else "files in zqx-gone")
        keys("Enter")
        s = wait_for(lambda s: any("could not list the files: this folder is gone" in r for r in (disk_screen(s) or {"cnt": {"rows": []}})["cnt"]["rows"]), timeout=3)
        record("files: listing a folder gone since the count: says so", s is not None, "")
        keys("BSpace", "BSpace")
        wait_for(lambda s: not (cnt_title(disk_screen(s)) or "/zqx-gone").endswith("/zqx-gone"), timeout=2)

        pick_row("zqx-d/")
        keys("f")
        s = wait_for(lambda s: "folder shown in Finder (selected, not opened)" in footer(s), timeout=2)
        record("files: f on a folder row: open -R with its path", s is not None and wait_revealed(2) == ["-R", d], str(revealed()))
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-d"), timeout=2)
        keys("g", "f")
        s = wait_for(lambda s: "pick a folder, or a file under files here" in footer(s), timeout=2)
        record("files: f on 'files in …' (a summary row): refused", s is not None and len(revealed()) == 2, footer(cap()))
        pick_row("files in zqx-d")
        keys("Enter")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and d_["cnt"]["title"].startswith("Files  in ") and file_rows_d(d_), timeout=3)
        save("files-d-104", s if s is not None else cap())
        dd = disk_screen(s)
        want = expected_files(d)
        got = file_rows_d(dd)
        record("files: the files here, largest allocated first, logical apart, tags (sparse, hard links)",
               [(g[1], g[2], g[3], g[4]) for g in got] == [(w[0], fsize(w[1]), fsize(w[2]), w[3]) for w in want], f"{got} want {want}")
        total, state, notes = files_summary(dd)
        record("files: totals of all the files (the hard-linked pair once); all shown; folders and links counted, not listed",
               total == f"{fsize(sum(w[1] for w in want) - (512 << 10))} allocated · {fsize(sum(w[2] for w in want))} logical · {len(want)} files here" and state.startswith("read ") and "all shown" in state
               and "2 hard-linked: blocks once in the total" in (notes or "") and "2 folders, links, or other entries not listed here" in (notes or ""), f"{total} | {state} | {notes}")
        s2 = wait_for(lambda s: footer(s).startswith("⌫ back  f show in Finder  r read again"), timeout=4)  # after the last note's 3 s
        record("files: footer: back, show in Finder, read again", s2 is not None, footer(cap()))
        keys("f")
        s = wait_for(lambda s: "file shown in Finder (selected, not opened)" in footer(s), timeout=2)
        record("files: f on the largest file: open -R with its exact path (mock: nothing opened)", wait_revealed(4)[2:] == ["-R", f"{d}/zqx-big.bin"], str(revealed()[2:]))
        keys("j")
        os.rename(f"{d}/{want[1][0]}", f"{d}/zqx-renamed.bin")
        keys("f")
        s = wait_for(lambda s: "it is gone: not revealed" in footer(s), timeout=2)
        record("files: a file renamed since it was listed: refused", s is not None and len(revealed()) == 4, footer(cap()))
        os.remove(f"{d}/zqx-small.txt")
        mk(f"{d}/zqx-small.txt", 10)
        keys("G", "f")
        s = wait_for(lambda s: "it was replaced since it was read: not revealed" in footer(s), timeout=2)
        record("files: a file replaced since it was listed (new inode): refused", s is not None and len(revealed()) == 4, footer(cap()))
        keys("r")
        s = wait_for(lambda s: any(r[1] == "zqx-renamed.bin" for r in file_rows_d(disk_screen(s))), timeout=3)
        record("files: r reads again: the new name listed", s is not None, "")
        keys("BSpace")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and d_["cnt"]["title"].startswith("Counted"), timeout=2)
        record("files: back: the folder, 'files in zqx-d' still selected", s is not None and (sel_row(disk_screen(s)) or ("",) * 2)[1] == "files in zqx-d", str(sel_row(disk_screen(s))))
        keys("BSpace")
        s = wait_for(lambda s: (r := sel_row(disk_screen(s))) is not None and r[1] == "zqx-d/", timeout=2)
        record("files: back again: the root, zqx-d still selected", s is not None, "")

        pick_row("zqx-many/")
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-many"), timeout=2)
        keys("Enter")
        s = wait_for(lambda s: "largest 500 of 1,200 shown" in (files_summary(disk_screen(s))[1] or ""), timeout=4)
        save("files-many-104", s if s is not None else cap())
        exp = expected_files(f"{root}/zqx-many")
        got = file_rows_d(disk_screen(s))
        record("files: 1,200 files: the largest 500 kept, the count of all said", s is not None and got[0][1:3] == (exp[0][0], fsize(exp[0][1])) and "1,200 files here" in (files_summary(disk_screen(s))[0] or ""), str(got[:1]))
        keys("G")
        s = wait_for(lambda s: (r := [x for x in file_rows_d(disk_screen(s)) if x[0]]) and r[0][1] == exp[499][0], timeout=2)
        record("files: G: the 500th largest", s is not None, str([x for x in file_rows_d(disk_screen(cap())) if x[0]]))
        keys("BSpace", "BSpace")
        resize(44, 34)
        pick_row("zqx-d/")
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-d"), timeout=2)
        pick_row("files here")
        keys("Enter")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and d_["cnt"]["title"].startswith("Files  in ") and boxes_ok(d_, 44) and any(r.startswith("▌") for r in d_["cnt"]["rows"]), timeout=3)
        save("files-d-44", s if s is not None else cap())
        record("files 44: the Files panel whole, rows fit, the selection shown", s is not None and all(len(l) <= 44 for l in s.splitlines()), "")
        keys("BSpace", "BSpace")
        resize(104, 44)
        keys("q")
        exited(pfx)

        # A slow listing is left at once; the saved count lists files the same way.
        pfx = start(104, 44, "files-slow", env=env + " ZMON_FILES_DELAY_MS=10", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2")
        s = wait_for(lambda s: "saved" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=3)
        record("files: restart: the saved count", s is not None, "")
        pick_row("zqx-many/")
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-many"), timeout=2)
        keys("Enter")
        s = wait_for(lambda s: any("reading the files here" in r for r in (disk_screen(s) or {"cnt": {"rows": []}})["cnt"]["rows"]), timeout=2)
        n_reading = threads(pfx)
        t0 = time.monotonic()
        keys("BSpace")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and d_["cnt"]["title"].startswith("Counted"), timeout=2)
        dt = time.monotonic() - t0
        # The listing takes about 12 s (1,200 files, 10 ms each); a busy Mac can add a few
        # hundred ms to any key's round trip through tmux.
        record("files: a slow read: 'reading', on its own thread; back at once", s is not None and n_reading == 2 and dt < 1.5, f"{n_reading} threads, back in {dt:.2f} s")
        record("files: the dropped read's thread is gone", (nt := threads_down_to(pfx, 1)) == 1, str(nt))
        keys("BSpace")
        pick_row("zqx-d/")
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-d"), timeout=2)
        pick_row("files in zqx-d")
        keys("Enter")
        s = wait_for(lambda s: any(r[1] == "zqx-renamed.bin" for r in file_rows_d(disk_screen(s))), timeout=4)
        record("files: from the saved count, the files are read live", s is not None, "")
        keys("BSpace")
        s = wait_for(lambda s: (r := sel_row(disk_screen(s))) is not None and r[1] == "files in zqx-d", timeout=2)
        record("files: back in the saved count: the row kept", s is not None, "")
        keys("q")
        exited(pfx)
        blob = b"".join(open(os.path.join(CACHE, f), "rb").read() for f in cache_files())
        record("files: no file names in the saved counts", b"zqx-big.bin" not in blob and b"zqx-renamed" not in blob and b"zqx-0001.bin" not in blob, "")
    finally:
        pass


def scope_fixture(name):
    """A disposable root for counting one folder again: zqx-proj (1 MiB kept, 2 MiB to
    delete from outside, zqx-sub with 512 KiB, and a hard link to zqx-alt's 1 MiB file),
    zqx-alt (the link's first path), zqx-sib (1 MiB; a 3 MiB file is added later that a
    count of zqx-proj must not see), and a 100 KiB file at the top. Made fresh each run."""
    root = os.path.realpath(os.path.join(OUT, name))
    if os.path.exists(root):
        shutil.rmtree(root)
    def mk(p, n):
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(b"z" * n)
    mk(f"{root}/zqx-alt/zqx-shared.bin", 1 << 20)
    mk(f"{root}/zqx-proj/zqx-keep.bin", 1 << 20)
    mk(f"{root}/zqx-proj/zqx-gone.bin", 2 << 20)
    mk(f"{root}/zqx-proj/zqx-sub/zqx-s.bin", 512 << 10)
    os.link(f"{root}/zqx-alt/zqx-shared.bin", f"{root}/zqx-proj/zqx-shared-link.bin")
    mk(f"{root}/zqx-sib/zqx-x.bin", 1 << 20)
    mk(f"{root}/zqx-top.txt", 100 << 10)
    return root


def blocks(p):
    return os.lstat(p).st_blocks * 512


def scope_checks():
    """s inside a folder counts that folder only, on a disposable root: a file deleted from
    outside leaves the folder's rows and the Files list; a sibling changed meanwhile keeps
    its last count (not read); the view, selections, and back stay; the folders above get
    the difference and say they were counted at different times; a hard link counted on
    both sides is flagged; the result is saved and shown after a restart; x and a gone
    folder change nothing; s at the root still counts everything."""
    root = scope_fixture("scope-root")
    exp0 = expected_alloc(root)
    total0 = sum(v["alloc"] for v in exp0.values())
    proj = f"{root}/zqx-proj"
    pfx = start(104, 44, "scope1", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
    try:
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2", "s")
        s = wait_for(lambda s: "done" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=8)
        d = disk_screen(s)
        got = {r[0]: r for r in alloc_rows(d)}
        record("scope: root count: zqx-proj 3.5M (the hard link's blocks in zqx-alt, its first path)", got.get("zqx-proj/", ("",) * 4)[1] == fsize(exp0["zqx-proj"]["alloc"]) == "3.5M"
               and got.get("zqx-alt/", ("",) * 4)[1] == "1.0M" and cnt_summary_a(d)[0].startswith(fsize(total0)), str(got.get("zqx-proj/")))
        record("scope: at the root, the footer names what s counts (the root)", d["footer"].endswith("s count scope-root/  1 processes  v layout  q quit"), d["footer"])
        pick_row("zqx-proj/")
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-proj"), timeout=2)
        record("scope: inside zqx-proj, the footer says s counts zqx-proj/", s is not None and "s count zqx-proj/" in disk_screen(s)["footer"], footer(s))
        pick_row("files in zqx-proj")
        keys("Enter")
        s = wait_for(lambda s: any(r[1] == "zqx-gone.bin" for r in file_rows_d(disk_screen(s))), timeout=3)
        record("scope: the Files list before: zqx-gone.bin listed", s is not None, "")
        gone_blocks = blocks(f"{proj}/zqx-gone.bin")
        os.remove(f"{proj}/zqx-gone.bin")  # deleted from outside, as in Finder
        with open(f"{root}/zqx-sib/zqx-new.bin", "wb") as f:  # a change the folder count must not see
            f.write(b"z" * (3 << 20))
        s = wait_for(lambda s: "s count zqx-proj/" in footer(s), timeout=4)
        record("scope: in the Files list, the footer says s counts zqx-proj/", s is not None, footer(cap()))
        keys("s")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and d_["cnt"]["title"].startswith("Files  in ") and (rows := file_rows_d(d_))
                     and not any(r[1] == "zqx-gone.bin" for r in rows), timeout=4)
        save("scope-files-after-s", s if s is not None else cap())
        record("scope: s in the Files list: the deleted file is gone from the list; the view stays", s is not None and (cnt_title(disk_screen(s)) or "").endswith("/zqx-proj")
               and [r[1] for r in file_rows_d(disk_screen(s))] == [e[0] for e in expected_files(proj)], str(file_rows_d(disk_screen(cap()))))
        time.sleep(0.5)
        keys("BSpace")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and d_["cnt"]["title"].startswith("Counted") and re.match(r"^counted \d+s ago · 0 unreadable · s counts again$", cnt_summary_a(d_)[1] or ""), timeout=6)
        save("scope-proj-after", s if s is not None else cap())
        d = disk_screen(s)
        rows = alloc_rows(d)
        want_files = blocks(f"{proj}/zqx-keep.bin") + blocks(f"{proj}/zqx-shared-link.bin")
        record("scope: zqx-proj counted again: the deleted file gone, the hard link's blocks now here", s is not None and [r[:2] for r in rows] == [("files in zqx-proj", fsize(want_files)), ("zqx-sub/", "512.0K")]
               and cnt_summary_a(d)[0] == f"{fsize(want_files + (512 << 10))} allocated · {fsize(want_files + (512 << 10))} logical · 3 files", f"{rows} | {cnt_summary_a(d)}")
        record("scope: back from Files: 'files in zqx-proj' still selected", (sel_row(d) or ("",) * 2)[1] == "files in zqx-proj", str(sel_row(d)))
        keys("BSpace")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and (r := sel_row(d_)) is not None and r[1] == "zqx-proj/", timeout=2)
        save("scope-root-after", s if s is not None else cap())
        d = disk_screen(s)
        got = {r[0]: r for r in alloc_rows(d)}
        total1 = total0 - gone_blocks + blocks(f"{root}/zqx-alt/zqx-shared.bin")
        record("scope: back at the root, zqx-proj still selected; zqx-proj new, zqx-sib not read (its new file not counted)", got.get("zqx-proj/", ("",) * 4)[1] == fsize(want_files + (512 << 10))
               and got.get("zqx-sib/", ("",) * 4)[1:4] == ("1.0M", "1.0M", 1) and got.get("zqx-alt/", ("",) * 4)[1] == "1.0M", str(got))
        total, state, notes = cnt_summary_a(d)
        record("scope: the root's totals get the difference; it says which folder was counted apart", (total or "").startswith(f"{fsize(total1)} allocated")
               and re.match(r"^zqx-proj/ counted \d+s ago · the rest \d+s ago$", state or "") is not None, f"{total} | {state}")
        record("scope: the hard link counted on both sides is flagged at the root", "up to 1 hard-linked file counted twice" in (notes or ""), str(notes))
        record("scope: compare line: counted at different times", "allocated under the root (counted at different times)" in d["compare"], d["compare"])
        pick_row("zqx-sib/")
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-sib"), timeout=2)
        record("scope: zqx-sib keeps its root count date, not marked new", s is not None and re.match(r"^counted \d+s ago · 0 unreadable", cnt_summary_a(disk_screen(s))[1] or "") is not None
               and [r[:2] for r in alloc_rows(disk_screen(s))] == [("files in zqx-sib", "1.0M")], str(cnt_summary_a(disk_screen(s))))
        keys("BSpace", "q")
        exited(pfx)

        # Restart: the saved count has zqx-proj's new numbers; a folder counted from the saved count.
        pfx = start(104, 44, "scope2", env="-u NO_COLOR LANG=en_US.UTF-8", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and "zqx-proj/ counted" in (cnt_summary_a(d_)[1] or ""), timeout=3)
        save("scope-restart", s if s is not None else cap())
        d = disk_screen(s)
        got = {r[0]: r for r in alloc_rows(d)}
        record("scope: restart: the saved count has zqx-proj's new count and zqx-sib's old one", s is not None and got.get("zqx-proj/", ("",) * 4)[1] == fsize(want_files + (512 << 10))
               and got.get("zqx-sib/", ("",) * 4)[1] == "1.0M" and re.match(r"^zqx-proj/ counted \d+s ago · the rest \d+s ago$", cnt_summary_a(d)[1] or "") is not None
               and d["cnt"]["right"] == "saved", str(cnt_summary_a(d)))
        pick_row("zqx-alt/")
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-alt"), timeout=2)
        keys("s")
        s = wait_for(lambda s: re.match(r"^counted \d+s ago", cnt_summary_a(disk_screen(s))[1] or ""), timeout=6)
        record("scope: a folder counted from the saved count: it says counted, not saved", s is not None and (cnt_title(disk_screen(s)) or "").endswith("/zqx-alt"), str(cnt_summary_a(disk_screen(cap()))))
        keys("BSpace")
        s = wait_for(lambda s: re.match(r"^2 folders newer, last \d+s ago · the rest \d+s ago$", cnt_summary_a(disk_screen(s))[1] or ""), timeout=3)
        record("scope: two folders counted apart: the root says so", s is not None, str(cnt_summary_a(disk_screen(cap()))))
        keys("s")
        s = wait_for(lambda s: "done" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=8)
        d = disk_screen(s)
        got = {r[0]: r for r in alloc_rows(d)}
        record("scope: s at the root counts everything: zqx-sib's new file now counted, no mixed note", got.get("zqx-sib/", ("",) * 4)[1] == "4.0M" and "different times" not in d["compare"]
               and "counted twice" not in (cnt_summary_a(d)[2] or ""), str(got.get("zqx-sib/")))
        keys("q")
        exited(pfx)

        # x and a gone folder: nothing changes, the saved file stays as it was.
        cpath = os.path.join(CACHE, next(f for f in cache_files() if open(os.path.join(CACHE, f), "rb").read().find(root.encode()) >= 0))
        pfx = start(104, 44, "scope3", env="-u NO_COLOR LANG=en_US.UTF-8 ZMON_SCAN_DELAY_MS=400", args=["--scan-root", root])
        wait_for(lambda s: detail(s) is not None, timeout=4)
        keys("2")
        wait_for(lambda s: "saved" in (cnt_summary_a(disk_screen(s))[1] or ""), timeout=3)
        pick_row("zqx-proj/")
        keys("Enter")
        s = wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-proj"), timeout=2)
        rows_before = alloc_rows(disk_screen(s))
        blob, mtime = open(cpath, "rb").read(), os.stat(cpath).st_mtime_ns
        n0 = threads(pfx)
        keys("s")
        s = wait_for(lambda s: (d_ := disk_screen(s)) is not None and "counting this folder" in (cnt_summary_a(d_)[1] or "") and d_["footer"].startswith("x cancel"), timeout=3)
        save("scope-counting", s if s is not None else cap())
        d = disk_screen(s)
        record("scope: while counting: the last count shown, '(last count)', x cancel in the footer, workers running", s is not None and alloc_rows(d) == rows_before
               and (cnt_summary_a(d)[0] or "").endswith(" (last count)") and "s count" not in d["footer"] and threads(pfx) > n0, str(cnt_summary_a(d)))
        keys("BSpace")
        s = wait_for(lambda s: (cnt_summary_a(disk_screen(s))[1] or "").find("counting zqx-proj/") >= 0, timeout=2)
        record("scope: back up while it counts: the root says which folder is counting", s is not None, str(cnt_summary_a(disk_screen(cap()))))
        keys("Enter", "x")
        s = wait_for(lambda s: "folder count cancelled: the last count kept" in footer(s), timeout=4)
        d = disk_screen(s)
        record("scope: x: cancelled, the last count kept as it was", s is not None and alloc_rows(d) == rows_before and (cnt_title(d) or "").endswith("/zqx-proj"), footer(cap()))
        time.sleep(0.3)
        record("scope: x left the saved file as it was", open(cpath, "rb").read() == blob and os.stat(cpath).st_mtime_ns == mtime, "")
        pick_row("zqx-sub/")
        keys("Enter")
        wait_for(lambda s: (cnt_title(disk_screen(s)) or "").endswith("/zqx-sub"), timeout=2)
        os.rename(f"{proj}/zqx-sub", f"{proj}/zqx-sub-moved")
        try:
            keys("s")
            s = wait_for(lambda s: "this folder is gone: the last count kept" in footer(s), timeout=4)
            d = disk_screen(s)
            record("scope: s in a folder gone since the count: says so, the last count kept", s is not None and [r[:2] for r in alloc_rows(d)] == [("files in zqx-sub", "512.0K")], footer(cap()))
        finally:
            os.rename(f"{proj}/zqx-sub-moved", f"{proj}/zqx-sub")
        os.rename(proj, proj + "-real")
        os.symlink("zqx-proj-real", proj)
        try:
            keys("s")
            s = wait_for(lambda s: "a folder on its path is a symlink now: not counted" in footer(s), timeout=4)
            record("scope: a folder on the path replaced by a symlink: not followed, nothing counted", s is not None and threads(pfx) == 1, footer(cap()))
        finally:
            os.remove(proj)
            os.rename(proj + "-real", proj)
        time.sleep(0.3)
        record("scope: a failed folder count left the saved file as it was", open(cpath, "rb").read() == blob, "")
        keys("q")
        exited(pfx)
    finally:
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
        sp = pnl(i, "Sockets")
        record("net: Sockets panel: 6 listed; 2 listening, 2 connected, 2 UDP, 2 unix not listed", sp is not None and sp["right"] == "6 listed" and sp["rows"] == ["2 listening   2 connected   2 UDP   2 unix, not listed"], str(sp))
        record("net: panels: Sockets, Listening 2, Connections 2, UDP 2", [(p["title"], p["right"]) for p in i["panels"]] == [("Sockets", "6 listed"), ("Listening", "2"), ("Connections", "2"), ("UDP", "2")]
               and all((pnl(i, g) or {"rows": [""]})["rows"][0].startswith("PROTO FD    STATE        LOCAL") for g in ("Listening", "Connections", "UDP")), str([(p["title"], p["right"]) for p in i["panels"]]))
        record("net: title: live cpu and mem", i["live"] is not None, i["title"])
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
        record("net: each socket in its group's panel", [net_group(i, P[k]) for k in ("fd_l4", "fd_cl", "fd_ub", "fd_uc")] == ["Listening", "Connections", "UDP", "UDP"], "")
        conn = next((r for r in pnl(i, "Connections")["rows"] if re.match(rf"^tcp4 +fd{P['fd_cl']} ", r)), "")
        record("net: an arrow joins local and remote", re.search(rf"127\.0\.0\.1:{P['cl']} +→ 127\.0\.0\.1:{P['l4']}$", conn) is not None, conn)
        st = styled(tmux("capture-pane", "-e", "-p", "-t", "s"))
        y = next(n for n, l in enumerate(s.splitlines()) if re.match(rf"^│ tcp4 +fd{P['fd_cl']} ", l))
        lyn = next(n for n, l in enumerate(s.splitlines()) if re.match(rf"^│ tcp4 +fd{P['fd_l4']} ", l))
        record("net: ESTABLISHED green, LISTEN cyan", "fg32" in (attrs_at(st, y, 14, 25) or set()) and "fg36" in (attrs_at(st, lyn, 14, 20) or set()), "")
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
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and (p := pnl(i, "Sockets")) is not None and p["rows"][:1] in (["no sockets"], ["no TCP or UDP sockets"]) and len(i["panels"]) == 1, timeout=3)
        record("net: a process without IP sockets says so", s is not None)
        keys("q")
        goto_pid(1)  # only the words are checked; this screen is not saved
        keys("i", "n")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and "snapshot" in i["right"], timeout=3)
        record("net: another user's process: permission denied, not 'no sockets'", s is not None and (pnl(insp(s), "Sockets") or {}).get("rows") == ["permission denied (another user's process)"])
        keys("q")
        resize(52, 30)
        goto_pid(pid)
        keys("i", "n")
        s = wait_for(lambda s: (i := insp(s)) is not None and i["view"] == "network" and net_rows(i), timeout=3)
        save("net-52x30", s if s is not None else cap())
        i = insp(s)
        rows = list(net_rows(i).values())
        record("net: 52 cols: two rows per socket (state, then the ends), no header, listeners first", rows[:2] == [("tcp4", "LISTEN", lo4, "loopback only"), ("tcp6", "LISTEN", f"[::1]:{P['l6']}", "loopback only")]
               and not any(r.startswith("PROTO") for r in pnl(i, "Listening")["rows"]) and len(pnl(i, "Listening")["rows"]) == 4 and boxes_ok(i, 52), str(rows[:2]))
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
        s = wait_for(lambda s: insp(s) is None and detail(s) is not None, timeout=1.25)
        # "At once" is judged against the 2.5 s read: a blocked key would wait for it,
        # while a busy Mac can add a few hundred ms to any key's round trip through tmux.
        record("slow: esc during the read returns to the list at once (under half the read)", s is not None and time.monotonic() - t0 < 1.25, f"{time.monotonic() - t0:.2f} s")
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
        record("slow: the worker is gone when idle", (nt := threads_down_to(pfx, 1)) == 1, str(nt))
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
        record("slow: q, q during a read exits 0 at once (under half the read; the read is left)", code == "0" and same and dt < 1.25, f"exit={code} in {dt:.2f} s")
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
    pfx = start(140, 30, "tiles-live", args=["--layout", "tiles"], kid=True)
    try:
        s = wait_for(lambda s: (t := tiles_at(s, 140)) is not None and t[0]["big"] not in (None, "-"), timeout=4)
        save("tiles-live", s if s is not None else cap())
        rows = (s or cap()).splitlines()
        nums = [t["big"] for t in (tiles_at(s, 140) or [{"big": None}] * 3)[:3]]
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
        record("tiles live: v -> ticker (1 row at 140 cols, disk at the end), then the list frame", s is not None and re.search(r"│ disk +\S+ free io (?:\d+%|-)$", s.splitlines()[0]) is not None
               and s.splitlines()[1].startswith("╭─ 1 Processes") and unframe(s.splitlines()[2]).startswith(" PROCESS"), (s or cap()).splitlines()[0])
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
        record("tiles live: 10 rows: tiles fall back to the bare small tiles (2 rows), then the list frame", s is not None and "│MEM " in s.splitlines()[0] and s.splitlines()[2].startswith("╭─ 1 Processes") and unframe(s.splitlines()[3]).startswith(" PROCESS"), (s or cap()).splitlines()[0][:60])
        resize(100, 8)
        s = wait_for(lambda s: re.match(r"^CPU +\d+% ", s.splitlines()[0]) is not None and s.splitlines()[1].startswith("╭─ 1 Processes"), timeout=3)
        record("tiles live: 8 rows: the ticker, then the list frame", s is not None and unframe(s.splitlines()[2]).startswith(" PROCESS"), (s or cap()).splitlines()[0][:60])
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
    """Column starts of a list header with a gutter: name at 1, then PID, USER, CPU,
    WAIT and DISK, MEM, the bar, UP (the widths zmon uses)."""
    wide = cols >= 40
    cpu_w, mem_w, up_w = (6, 7, 6) if wide else (5, 7, 0)
    if "TREE" in header:
        mem_w = 11 if wide else 8
    name_w = cols - 1 - cpu_w - mem_w - up_w
    pid_w = 6 if name_w - 6 >= 12 else 0
    io_w = 14 if pid_w and name_w - 6 - 14 >= 14 else 0
    user_w = 9 if io_w and name_w - 6 - io_w - 9 >= 14 else 0
    name_w -= pid_w + io_w + user_w
    want = 13 if cols >= 90 else 9
    bar_w = want if name_w - want >= 14 else 0
    name_w -= bar_w
    x_mem = 1 + name_w + pid_w + user_w + cpu_w + io_w
    return {"cpu": x_mem - io_w - cpu_w, "cpu_w": cpu_w, "io": x_mem - io_w, "io_w": io_w, "mem": x_mem, "mem_w": mem_w, "bar": x_mem + mem_w + 1, "bar_w": bar_w - 1 if bar_w else 0}


def polish_checks():
    """The process list: the selection band and cursor, faint idle CPU, and memory bars."""
    pfx = start(104, 30, "polish", env="-u NO_COLOR LANG=en_US.UTF-8", kid=True)
    # The list is framed: its rows are read without the frame sides (col 0: the gutter),
    # and the columns inside are the pane's less 3.
    ul = lambda s: [unframe(l) for l in (s or "").splitlines()]
    ust = lambda raw: [unframe_st(r) for r in styled(raw)]
    rows_end = lambda lines, h: next((i for i in range(h + 1, len(lines)) if lines[i].startswith("╰")), len(lines))
    try:
        wait_for(lambda s: detail(s) is not None and re.search(r"^.{60,}\d+\.\d ", s, re.M) is not None, timeout=5)
        time.sleep(1.2)
        lines, sel = cap_marked()
        save("polish-list-104", "\n".join(lines))
        st = ust(tmux("capture-pane", "-e", "-p", "-t", "s"))
        h = next(i for i, l in enumerate(lines) if l.startswith(" PROCESS "))
        L = list_layout(lines[h], 101)
        body = [i for i in range(h + 1, rows_end(lines, h)) if lines[i].strip()][:20]
        record("polish: one row has the cursor mark ▌ in the gutter", sel == h + 1 and sum(lines[i].startswith(CURSOR) for i in body) == 1, f"row {sel}")
        sel_cells_st = [a for ch, a in st[sel][1:]]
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
            st = ust(tmux("capture-pane", "-e", "-p", "-t", "s"))
            ba = attrs_at(st, wsel, L["bar"], L["bar"] + L["bar_w"]) or set()
            record("polish: an RSS row's bar is dim gray, not blue", s is not None and bar_of(lines[wsel], L["bar"], L["bar_w"]) > 0 and "dim" in ba and not ba & {"fg34", "fg:67"}, str(ba))
            keys("g")
            wait_for(lambda s: next((i for i, l in enumerate(ul(s)) if l.startswith(CURSOR)), None) == sel, timeout=2)
        # Navigation moves the cursor mark by one row; the band follows.
        keys("j")
        s = wait_for(lambda s: (x := next((i for i, l in enumerate(ul(s)) if l.startswith(CURSOR)), None)) == sel + 1, timeout=2)
        record("polish: j moves the cursor mark down one row", s is not None)
        keys("k")
        wait_for(lambda s: next((i for i, l in enumerate(ul(s)) if l.startswith(CURSOR)), None) == sel, timeout=2)
        # Tree: tree memory bars; kernel_task and launchd get none.
        keys("t", "g")
        s = wait_for(lambda s: (x := tree_line(s, "kernel_task")) is not None, timeout=2)
        lines = ul(s)
        save("polish-tree-104", s)
        h = next(i for i, l in enumerate(lines) if l.startswith(" PROCESS "))
        L = list_layout(lines[h], 101)
        rows_t = [(i, norm(lines[i])) for i in range(h + 1, rows_end(lines, h)) if lines[i].strip()]
        top2 = [i for i, l in rows_t if re.match(r"^ *[▾▸ ] (kernel_task|launchd) ", l)]
        record("polish: tree: no bar for kernel_task and launchd", len(top2) == 2 and all(bar_of(lines[i], L["bar"], L["bar_w"]) == 0 for i in top2), "")
        deep = [i for i, l in rows_t if i not in top2 and to_bytes(lines[i][L["mem"]:L["mem"] + L["mem_w"]].strip().lstrip("≥").replace("R ", "")) or 0]
        record("polish: tree: deeper rows have bars on the tree memory scale", deep and any(bar_of(lines[i], L["bar"], L["bar_w"]) == 96 for i in deep), str(len(deep)))
        st = ust(tmux("capture-pane", "-e", "-p", "-t", "s"))
        kt = top2[0]
        record("polish: unknown CPU ('-') is dim, not the faint idle gray", lines[kt][L["cpu"]:L["cpu"] + L["cpu_w"]].strip() == "-" and "fg:240" not in (attrs_at(st, kt, L["cpu"], L["cpu"] + L["cpu_w"]) or {"fg:240"})
               and "dim" in (attrs_at(st, kt, L["cpu"], L["cpu"] + L["cpu_w"]) or set()), "")
        keys("t")
        # Widths: bars only while the numbers keep room.
        for wd, bar_w, pid in ((76, 8, True), (40, 0, True), (30, 0, False)):
            resize(wd, 30)
            s = wait_for(lambda s: (hl := next((l for l in ul(s) if l.startswith(" PROCESS")), None)) is not None and len(hl) <= wd and (" PID" in hl) == pid
                         and "MEM ↓" in hl and (" USER" in hl) == (wd >= 66), timeout=3)
            lines = ul(s or cap())
            save(f"polish-list-{wd}", "\n".join(lines))
            hi = next((i for i, l in enumerate(lines) if l.startswith(" PROCESS")), None)
            L = list_layout(lines[hi], wd - 3 if wd >= 30 else wd) if hi is not None else {"bar_w": -1}
            got = max((bar_of(lines[i], L["bar"], L["bar_w"]) for i in range(hi + 1, hi + 6)), default=0) if hi is not None and L["bar_w"] else 0
            record(f"polish: {wd} cols: bars {bar_w} cells{' (max full)' if bar_w else ' (none)'}, PID {'kept' if pid else 'dropped'}, numbers kept",
                   s is not None and L["bar_w"] == bar_w and (got == bar_w * 8 if bar_w else not any(ch in BAR_CHARS for l in lines[hi + 1:hi + 6] for ch in l[1:])) and re.search(r"MEM ↓", lines[hi]) is not None, lines[hi] if hi is not None else "")
        keys("q")
        exited(pfx)

        # Without color: the cursor mark and bold carry the selection.
        pfx = start(104, 30, "polish-nocolor", env="LANG=en_US.UTF-8 NO_COLOR=1")
        wait_for(lambda s: detail(s) is not None, timeout=5)
        raw = tmux("capture-pane", "-e", "-p", "-t", "s")
        st = ust(raw)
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


def demo_checks():
    """The --demo fixture: layout, keys, exits, the C locale, and the curses library."""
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


GROUPS = (
    "demo_checks",
    "live_checks",
    "sort_checks",
    "tree_checks",
    "tree_mem_checks",
    "ps_fake_checks",
    "ps_real_checks",
    "search_checks",
    "end_checks",
    "demo_end_check",
    "column_checks",
    "long_name_checks",
    "e_color_checks",
    "pe_checks",
    "mem_disk_color_checks",
    "inspector_checks",
    "width_checks",
    "details_body_checks",
    "boundary_checks",
    "disk_checks",
    "nav_checks",
    "cache_checks",
    "files_checks",
    "scope_checks",
    "selected_checks",
    "net_checks",
    "slow_checks",
    "layout_checks",
    "polish_checks",
)


def main():
    """Every group in order, or only the groups named as arguments:
    uv run tests/pty_zmon.py sort_checks pe_checks"""
    names = sys.argv[1:] or list(GROUPS)
    unknown = [n for n in names if n not in GROUPS]
    if unknown:
        sys.exit(f"unknown group {' '.join(unknown)}; groups: {' '.join(GROUPS)}")
    setup()
    for n in names:
        print(f"== {n}", flush=True)
        globals()[n]()

    tmux("kill-server", check=False)
    failed = [n for n, ok in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed; screens in {OUT}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    try:
        main()
    finally:
        subprocess.run(["tmux", "-L", SOCK, "kill-server"], capture_output=True)
