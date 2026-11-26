# zimon

A one-screen system monitor for a terminal pane (made for a zmux split). Odin + Homebrew
ncurses (wide-character `libncursesw`). macOS only.

By default it shows live macOS system CPU and memory. `--demo` shows a fixed,
labeled fixture with a process table, used by the screen tests. Both modes have a
read-only, cancellable folder-size scan.

## Build and run

Needs Odin (tested with dev-2026-09) and Homebrew `ncurses` (6.6, keg-only).

```sh
./build.sh                          # -> build/zimon, linked to $(brew --prefix ncurses)/lib/libncursesw
./build/zimon                       # live; scan root = current directory
./build/zimon --scan-root ~/Downloads   # also --scan-root=PATH
./build/zimon --demo                # deterministic fixture, labeled DEMO DATA
./build/zimon -version              # "zimon 0.1.0 (ncurses 6.6.20251230)"
```

Keys: `s` start or restart the scan (ignored while one runs), `c` cancel it, `q` quit
(also mid-scan). In `--demo`: `up`/`down` (or `k`/`j`) select, `home`/`end` (or
`g`/`G`) first/last. `NO_COLOR` disables colors.

## What is live

| Part | Live mode (default) | `--demo` |
|------|---------------------|----------|
| CPU chart and readout | live: whole-system busy share, 1 s samples, 60 s window | fixture |
| MEM chart and readout | live: "Memory Used", total from `hw.memsize` | fixture |
| Process table | not shown (no live process data yet) | fixture |
| Folder scan | live, read-only | live, read-only |

- CPU: `host_statistics(HOST_CPU_LOAD_INFO)`. The share of non-idle ticks between two
  readings, so the first value appears after 1 s.
- Memory used, as Activity Monitor counts it: (anonymous - purgeable + wired +
  compressor pages) x page size, from `host_statistics64(HOST_VM_INFO64)`. File cache
  does not count.
- Colors: CPU bars and readout are green, yellow at 50% or more, red at 75% or more.
  MEM is blue.

Demo fixture (same values as the Bubble Tea playground):

- 60 samples, `i = 0..59`. CPU % = `12 + (7*i) % 31`, plus 40 at `i = 40..44`.
  RAM MiB = `8192 + 24*i`.
- Processes, in order: worker 780 MiB +240, editor 620 +12, terminal 140 +0, helper 96 -16.

## Folder scan

- Counts regular file entries and sums their logical size (`st_size`) under the root.
  The `SCAN` line shows the state: `running`, `cancelling`, `complete`, or
  `cancelled (partial)` with the counts reached so far, the time, and unreadable entries.
- Never follows symlinks: `d_type` LNK is skipped, stats use `AT_SYMLINK_NOFOLLOW`,
  directories open with `O_NOFOLLOW`.
- A `--scan-root` that is itself a symlink (also with a trailing `/`) is refused with
  exit 2 (`lstat` on the given path). Symlinks earlier in the path, such as macOS
  `/var -> private/var`, are allowed; the root is then resolved with `realpath`, and the
  screen shows the resolved path.
- 4 worker threads share a queue of at most 1024 directory paths. When the queue is full,
  a worker walks the subdirectory itself, so memory stays bounded.
- Workers check the cancel flag before every entry. `q` and signals cancel, then join
  the workers before the terminal is restored.
- The UI redraws on each live sample, every 100 ms while a scan runs, and at once when
  the scan ends.
- Test hook: `ZIMON_SCAN_DELAY_MS=N` sleeps N ms per entry, so a scan can be interrupted.

## Layout

- 80 columns or more: CPU and MEM charts side by side. Below 80: stacked.
- Live: the charts fill the pane. Demo: charts are at most 8 rows and get the rows left
  after the full process table.
- With room for one line each, the charts collapse to the readout line only
  (`CPU 22%  peak 81%`).
- A plot narrower than 60 columns shows the max of each bucket, so a spike stays visible.
- Below 34 columns the demo table uses short headers (`MiB`, `1h Δ`) and drops units.
- Below 20x3 the screen shows `WxH: too small`.

## Test

```sh
taskpolicy -a uv run tests/pty_zimon.py   # screen; private tmux server, never touches your sessions
taskpolicy -a uv run tests/pty_scan.py    # scan, on a disposable fixture under $TMPDIR
```

`pty_zimon.py` checks, on `--demo`: the fixture values, selection, resize (100x30 to
18x5 and back), `q` and `ctrl-c` exit with the termios restored, the C-locale fallback,
and that the curses symbols bind to Homebrew `libncursesw` 6.6. On the live screen: the
LIVE label and no demo data, CPU in 0..100, MEM total equal to `hw.memsize`, MEM used
within 1 GiB of an independent `vm_stat` reading, one new sample per second, and the
stacked layout.

`pty_scan.py` builds a fixture (1,200+ dirs, a hard link, symlinks to a file and to an
outside dir, a fifo, an unreadable dir) and compares the totals with an independent
Python walk. It checks progress, 4 workers, navigation during a scan (on `--demo`),
cancel with frozen partial counts, restart, and `q`/`ctrl-c` mid-scan. `taskpolicy -a`
matters: in a background QoS class each 2 ms sleep takes about 50 ms. Set `ZIMON_BIN`
to test another build.

## Notes

- Scan limits: hard links count once per entry (like the Python check, unlike `du`).
  The scan crosses mount points. A hung network filesystem can block a worker inside
  `readdir`/`fstatat`, which delays cancel and quit.
- The macOS SDK has no `libncursesw`, so a build without the `-L` flag in `build.sh`
  fails to link. It cannot silently use the system ncurses 5.7.
- `DYLD_PRINT_LIBRARIES` also lists `/usr/lib/libncurses.5.4.dylib`. dyld lists it for an
  empty C program too ("move loaded to delayed"); zimon's curses symbols bind to
  `libncursesw` (`nm -m build/zimon`).
- On Darwin, `endwin` leaves `PENDIN` set in the termios. zimon clears it with `FIONREAD`.
- SIGINT/SIGTERM/SIGHUP set a flag; the blocked `poll` returns, and the normal exit path
  restores the terminal. Exit code is `128 + signal`.
- Homebrew ncurses reads terminfo from `~/.terminfo` and its own share dir, not
  `/usr/share/terminfo`.

## Later ideas

Live process list and process trees, Git integration, cleanup actions. Not started.
