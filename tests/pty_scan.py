# /// script
# requires-python = ">=3.9"
# dependencies = []
# ///
"""PTY tests for the zmon folder-size scan, driven through a private tmux server.

    ./build.sh
    taskpolicy -a uv run tests/pty_scan.py

The scan runs only on a disposable fixture under $TMPDIR, built here. Python computes
the expected totals independently (os.scandir, no symlinks followed). Cancel and
navigation checks use ZMON_SCAN_DELAY_MS so the scan is slow enough to interrupt; run
under `taskpolicy -a`, or a background QoS class stretches every sleep about 50x.
"""

import os
import re
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pty_zmon as t  # noqa: E402

WIDE_DIRS = 1200  # more than QUEUE_MAX (1024), so workers also walk subtrees inline
LINE = re.compile(r"SCAN (complete|running|cancelling|cancelled \(partial\)) +([\d,]+) files .*?\(([\d,]+) B\)")


def build_fixture():
    base = tempfile.mkdtemp(prefix="zmon-scan-fixture.")
    root = os.path.join(base, "root")
    outside = os.path.join(base, "outside")
    os.makedirs(os.path.join(root, "sub", "deep", "d", "e"))
    os.makedirs(outside)

    def write(path, n):
        with open(path, "wb") as f:
            f.write(b"x" * n)

    write(os.path.join(outside, "big.bin"), 1 << 20)  # only reachable through a symlink
    write(os.path.join(root, "a.txt"), 100)
    write(os.path.join(root, "b.bin"), 4096)
    write(os.path.join(root, "empty"), 0)
    write(os.path.join(root, "space name ü.txt"), 10)
    write(os.path.join(root, "sub", "c.txt"), 1000)
    write(os.path.join(root, "sub", "deep", "d", "e", "f.txt"), 12345)
    os.link(os.path.join(root, "a.txt"), os.path.join(root, "hardlink"))  # second entry, same inode
    os.symlink(outside, os.path.join(root, "link_dir"))
    os.symlink("a.txt", os.path.join(root, "link_file"))
    os.mkfifo(os.path.join(root, "fifo"))
    locked = os.path.join(root, "locked")
    os.mkdir(locked)
    write(os.path.join(locked, "hidden.txt"), 777)
    os.chmod(locked, 0)
    for i in range(WIDE_DIRS):
        d = os.path.join(root, "wide", f"d{i:04d}")
        os.makedirs(d)
        write(os.path.join(d, "f"), i % 7)
    return base, root


def expected(root):
    files = size = errors = 0
    stack = [root]
    while stack:
        try:
            it = list(os.scandir(stack.pop()))
        except OSError:
            errors += 1
            continue
        for e in it:
            st = e.stat(follow_symlinks=False)
            if e.is_dir(follow_symlinks=False):
                stack.append(e.path)
            elif e.is_file(follow_symlinks=False):
                files += 1
                size += st.st_size
    return files, size, errors


def parse(screen):
    m = LINE.search(screen or "")
    if not m:
        return None
    return m.group(1), int(m.group(2).replace(",", "")), int(m.group(3).replace(",", ""))


def state_is(*states):
    return lambda s: (p := parse(s)) is not None and p[0] in states


def threads(pfx):
    with open(pfx + ".pid") as f:
        pid = f.read().strip()
    out = subprocess.run(["ps", "-M", "-p", pid], capture_output=True, text=True).stdout
    return len(out.strip().splitlines()) - 1


def finish(pfx, name, quit_key="q"):
    t.keys(quit_key)
    start = time.monotonic()
    code, same = t.exited(pfx)
    return code, same, time.monotonic() - start


def main():
    t.setup()
    base, root = build_fixture()
    want_files, want_bytes, want_errors = expected(root)
    print(f"fixture {root}: {want_files} files, {want_bytes} B, {want_errors} unreadable dir(s)")
    rec = t.record

    # 1. Full-speed scan on the live screen, explicit --scan-root PATH.
    pfx = t.start(120, 30, "scan-fast", args=["--scan-root", root])
    s = t.wait_for("press s to scan")
    rec("idle before s", s is not None and root.split("/")[-1] in s)
    rec("one thread while idle", threads(pfx) == 1, str(threads(pfx)))
    t.keys("s")
    s = t.wait_for(state_is("complete"), timeout=10)
    t.save("scan-complete", s)
    p = parse(s)
    rec("complete: files match", p is not None and p[1] == want_files, f"{p} want {want_files}")
    rec("complete: bytes match", p is not None and p[2] == want_bytes, f"{p} want {want_bytes}")
    rec("complete: unreadable dir reported", s is not None and f"{want_errors} unreadable" in s)
    time.sleep(0.2)
    rec("workers joined after complete", threads(pfx) == 1, str(threads(pfx)))
    code, same, _ = finish(pfx, "scan-fast")
    rec("q after complete exits 0, termios restored", code == "0" and same, f"exit={code}")

    # 2. Slow scan on the demo screen (the table makes navigation checkable): progress,
    # navigation, cancel, restart, quit mid-scan. --scan with the default root = cwd.
    pfx = t.start(120, 30, "scan-slow", env="LANG=en_US.UTF-8 ZMON_SCAN_DELAY_MS=2", args=[*t.DEMO, "--scan"], cwd=root)
    t.wait_for("press s to scan")
    t.keys("s")
    s = t.wait_for(lambda s: (p := parse(s)) is not None and p[0] == "running" and p[1] >= 20, timeout=10)
    rec("running shows progress", s is not None, str(parse(s)))
    n = threads(pfx)
    rec("bounded workers: 1 + 4 threads while running", n == 5, str(n))
    p1 = parse(s)
    t.keys("Down", "Down")
    s = t.wait_for("3/4 terminal")
    rec("down/down selects terminal during scan", s is not None and t.selected(s) == "terminal")
    s = t.wait_for(lambda s: (p := parse(s)) is not None and p[0] == "running" and p[1] > p1[1], timeout=5)
    rec("progress keeps updating without keys", s is not None, f"{p1} -> {parse(s)}")
    t.keys("s")  # ignored while running
    rec("footer shows the scan keys", "s scan  x cancel" in t.cap())
    t.keys("c")  # c is a sort key, not cancel
    time.sleep(0.3)
    rec("c does not cancel the scan", state_is("running")(t.cap()))
    t.keys("x")
    s = t.wait_for(state_is("cancelled (partial)"), timeout=5)
    t.save("scan-cancelled", s)
    p = parse(s)
    rec("x cancels: partial counts", p is not None and 0 < p[1] < want_files and p[2] < want_bytes, f"{p}")
    time.sleep(0.5)
    p_later = parse(t.cap())
    rec("cancelled counts stay frozen", p_later == p, f"{p} -> {p_later}")
    rec("workers joined after cancel", threads(pfx) == 1, str(threads(pfx)))
    rec("selection kept after cancel", t.selected(t.cap()) == "terminal")

    t.keys("s")
    s = t.wait_for(state_is("running"), timeout=5)
    rec("s restarts after cancel", s is not None)
    s = t.wait_for(state_is("complete"), timeout=30)
    t.save("scan-restart-complete", s)
    p = parse(s)
    rec("restart completes with exact totals", p is not None and p[1:] == (want_files, want_bytes), f"{p}")

    t.keys("s")
    s = t.wait_for(lambda s: (p := parse(s)) is not None and p[0] == "running" and p[1] >= 20, timeout=10)
    rec("s restarts after complete", s is not None)
    code, same, dt = finish(pfx, "scan-slow")
    rec("q mid-scan exits 0, termios restored", code == "0" and same, f"exit={code} in {dt:.2f}s")

    # 3. ctrl-c mid-scan, --scan-root=PATH form.
    pfx = t.start(100, 24, "scan-ctrlc", env="LANG=en_US.UTF-8 ZMON_SCAN_DELAY_MS=2", args=[f"--scan-root={root}"])
    t.wait_for("press s to scan")
    t.keys("s")
    t.wait_for(state_is("running"), timeout=5)
    code, same, dt = finish(pfx, "scan-ctrlc", quit_key="C-c")
    rec("ctrl-c mid-scan exits 130, termios restored", code == "130" and same, f"exit={code} in {dt:.2f}s")

    # 4. Narrow pane while scanning.
    pfx = t.start(30, 10, "scan-narrow", env="LANG=en_US.UTF-8 ZMON_SCAN_DELAY_MS=2", args=[*t.DEMO, "--scan-root", root])
    t.wait_for("SCAN")
    t.keys("s")
    s = t.wait_for(lambda s: re.search(r"SCAN run [\d,]+f", s or ""), timeout=5)
    t.save("scan-narrow-30x10", s)
    rec("30x10 shows short scan line and table", s is not None and "terminal" in s)
    finish(pfx, "scan-narrow")

    # 5. Root checks, without a TTY: zmon exits before initscr when the root is refused.
    r = subprocess.run([t.BIN, "--scan-root", os.path.join(base, "missing")], capture_output=True, text=True)
    rec("missing root: exit 2 with message", r.returncode == 2 and "not a readable directory" in r.stderr, r.stderr.strip())
    link_root = os.path.join(base, "root_link")
    os.symlink(root, link_root)
    for arg in (link_root, link_root + "/", link_root + "//", f"--scan-root={link_root}"):
        argv = [t.BIN, arg] if arg.startswith("--") else [t.BIN, "--scan-root", arg]
        r = subprocess.run(argv, capture_output=True, text=True)
        rec(f"symlink root refused: {arg.replace(base + '/', '')!r}", r.returncode == 2 and "is a symlink" in r.stderr, r.stderr.strip())
    r = subprocess.run([t.BIN, "--scan-root", os.path.join(root, "a.txt")], capture_output=True, text=True)
    rec("file root refused", r.returncode == 2 and "is not a directory" in r.stderr, r.stderr.strip())
    r = subprocess.run([t.BIN, "--scan-root", os.path.join(root, "link_file")], capture_output=True, text=True)
    rec("symlink-to-file root refused", r.returncode == 2 and "is a symlink" in r.stderr, r.stderr.strip())
    rec("fixture path has an intermediate symlink", os.path.realpath(root) != root, f"{root} -> {os.path.realpath(root)}")

    # 6. Intermediate symlinks still work: root reached through root_link/sub, and the
    # $TMPDIR path itself (/var -> private/var).
    sub_via_link = os.path.join(link_root, "sub")
    pfx = t.start(120, 24, "scan-via-link", args=["--scan-root", sub_via_link])
    t.wait_for("press s to scan")
    t.keys("s")
    s = t.wait_for(state_is("complete"), timeout=10)
    t.save("scan-via-link", s)
    p = parse(s)
    rec("root under a symlinked parent scans", p is not None and p[1:] == (2, 13345), f"{p}")
    rec("shown root is the resolved path", s is not None and "/private/var/" in s and "root_link" not in s)
    finish(pfx, "scan-via-link")

    os.chmod(os.path.join(root, "locked"), 0o700)  # let the OS purge the fixture later
    t.tmux("kill-server", check=False)
    failed = [n for n, ok in t.RESULTS if not ok]
    print(f"\n{len(t.RESULTS) - len(failed)}/{len(t.RESULTS)} passed; screens in {t.OUT}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    try:
        main()
    finally:
        subprocess.run(["tmux", "-L", t.SOCK, "kill-server"], capture_output=True)
