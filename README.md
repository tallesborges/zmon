# zmon

A one-screen system monitor for a terminal pane (made for a zmux split). Odin + Homebrew
ncurses (wide-character `libncursesw`). macOS only.

By default it shows live macOS system CPU and memory charts and a live, read-only
process tree. `--demo` shows a fixed, labeled fixture with a flat process table, used by
the screen tests. Both modes have a read-only, cancellable folder-size scan.

## Build and run

Needs Odin (tested with dev-2026-09) and Homebrew `ncurses` (6.6, keg-only).

```sh
./build.sh                          # -> build/zmon, linked to $(brew --prefix ncurses)/lib/libncursesw
./build/zmon                       # live; scan root = current directory
./build/zmon --scan-root ~/Downloads   # also --scan-root=PATH
./build/zmon --demo                # deterministic fixture, labeled DEMO DATA
./build/zmon -version              # "zmon 0.1.0 (ncurses 6.6.20251230)"
```

Keys, both modes: `s` start or restart the scan (ignored while one runs), `c` cancel
it, `q` quit (also mid-scan). `NO_COLOR` disables colors.

Process tree (live):

| Key | Action |
|-----|--------|
| `up`/`down`, `k`/`j` | select |
| `pgup`/`pgdn` | one page |
| `home`/`end`, `g`/`G` | first/last row |
| `right`, `l` | expand; on an expanded process, go to its first child |
| `left`, `h` | collapse; on a collapsed process or a leaf, go to its parent |
| `enter`, `space` | expand or collapse |

`--demo` table: `up`/`down` (or `k`/`j`) select, `home`/`end` (or `g`/`G`) first/last.

## What is live

| Part | Live mode (default) | `--demo` |
|------|---------------------|----------|
| CPU chart and readout | live: whole-system busy share, 1 s samples, 60 s window | fixture |
| MEM chart and readout | live: "Memory Used", total from `hw.memsize` | fixture |
| Process tree | live, refreshed every 1 s | not shown (flat fixture table instead) |
| Folder scan | live, read-only | live, read-only |

- CPU: `host_statistics(HOST_CPU_LOAD_INFO)`. The share of non-idle ticks between two
  readings, so the first value appears after 1 s.
- Memory used, as Activity Monitor counts it: (anonymous - purgeable + wired +
  compressor pages) x page size, from `host_statistics64(HOST_VM_INFO64)`. File cache
  does not count.
- Colors: CPU bars and readout are green, yellow at 50% or more, red at 75% or more.
  MEM is blue. Tree CPU cells use the same colors.

## Process tree

- zmon starts with itself selected and its ancestors expanded (in tmux, for example:
  `kernel_task` > `launchd` > `tmux` > shell > `zmon`). Everything else starts collapsed. Siblings are
  in PID order. `▸` marks a collapsed process with children, `▾` an expanded one.
- Columns: CPU% (percent of one core, like `top`; can pass 100), MEM (physical
  footprint, as Activity Monitor's Memory column), UP (time since start). Below 40
  columns UP is dropped; the detail line still has it.
- The bottom line shows the selection: `pid · up · children · ppid`, plus
  `metrics: no access` when CPU and memory cannot be read.
- `-` means unknown, never zero. CPU is `-` until a process has two readings (about
  1 s), and stays `-` (with MEM) for processes of other users, such as root daemons.
  A measured idle process shows `0.0`.
- A process is its PID plus its start time. A reused PID is a new process: no CPU delta
  against the old one, and its expanded state does not carry over.
- Across refreshes the selection follows its process and keeps its screen row. If the
  process exits (or its PID is reused), the selection moves to the nearest ancestor
  that is still alive. If it was reparented, its new ancestors expand.
- State is rebuilt from each snapshot: the previous CPU times and the expanded set only
  hold live processes. There is no per-process history.
- Sources: `sysctl(KERN_PROC_ALL)` for every process (PID, PPID, start time, 16-byte
  name). For the user's own processes, `proc_pidinfo(PROC_PIDTBSDINFO)` gives the
  32-byte name, and `proc_pid_rusage` the CPU time and footprint, only when its start
  time matches. Zombies are left out. Model: `ptree/` (no OS calls); collector:
  `src/procs.odin`.
- Cost: about 0.6% of one core and 3.5 MB RSS on a Mac with about 840 processes.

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
- Test hook: `ZMON_SCAN_DELAY_MS=N` sleeps N ms per entry, so a scan can be interrupted.

## Layout

- 80 columns or more: CPU and MEM charts side by side. Below 80: stacked.
- Charts are at most 8 rows. Live: they get at most a third of the body; the tree gets
  the rest. Demo: they get the rows left after the full process table.
- With room for one line each, the charts collapse to the readout line only
  (`CPU 22%  peak 81%`).
- A plot narrower than 60 columns shows the max of each bucket, so a spike stays visible.
- Below 40 columns the tree drops UP. Below 60 it indents 1 column per level, not 2.
- Below 34 columns the demo table uses short headers (`MiB`, `1h Δ`) and drops units.
- Below 20x3 the screen shows `WxH: too small`.

## Test

```sh
odin test ptree -vet -strict-style       # tree model, synthetic snapshots
taskpolicy -a uv run tests/pty_zmon.py   # screen; private tmux server, never touches your sessions
taskpolicy -a uv run tests/pty_scan.py    # scan, on a disposable fixture under $TMPDIR
```

`ptree` tests: tree shape, unknown versus measured-zero CPU, selection kept when rows
are inserted above it, exit of the selection and of its parent, PID reuse (of any
process and of the selected one), reparenting, navigation, state bounded over 1,000
refreshes with churning PIDs, broken parent links (cycles, self-parent, missing
parent), and name cleanup.

`pty_zmon.py` checks, on `--demo`: the fixture values, selection, resize (100x30 to
18x5 and back), `q` and `ctrl-c` exit with the termios restored, the C-locale fallback,
and that the curses symbols bind to Homebrew `libncursesw` 6.6. On the live screen: the
LIVE label and no demo data, CPU in 0..100, MEM total equal to `hw.memsize`, MEM used
within 1 GiB of an independent `vm_stat` reading, one new sample per second, and the
stacked layout. On the live tree, with a known pair (the test's shell and a
`/bin/sleep` child it starts): zmon starts selected with the right PPID, `h`/`l`/`j`
reach the parent and the child, the idle child shows `0.0` CPU and a known size, the
child's uptime, selection kept over two refreshes, the selection moving to the parent
when the child is killed, collapse and expand, `-` and `metrics: no access` on
`kernel_task`, and the 34-column layout.

`pty_scan.py` builds a fixture (1,200+ dirs, a hard link, symlinks to a file and to an
outside dir, a fifo, an unreadable dir) and compares the totals with an independent
Python walk. It checks progress, 4 workers, navigation during a scan (on `--demo`),
cancel with frozen partial counts, restart, and `q`/`ctrl-c` mid-scan. `taskpolicy -a`
matters: in a background QoS class each 2 ms sleep takes about 50 ms. Set `ZMON_BIN`
to test another build.

## Notes

- Scan limits: hard links count once per entry (like the Python check, unlike `du`).
  The scan crosses mount points. A hung network filesystem can block a worker inside
  `readdir`/`fstatat`, which delays cancel and quit.
- The macOS SDK has no `libncursesw`, so a build without the `-L` flag in `build.sh`
  fails to link. It cannot silently use the system ncurses 5.7.
- `DYLD_PRINT_LIBRARIES` also lists `/usr/lib/libncurses.5.4.dylib`. dyld lists it for an
  empty C program too ("move loaded to delayed"); zmon's curses symbols bind to
  `libncursesw` (`nm -m build/zmon`).
- On Darwin, `endwin` leaves `PENDIN` set in the termios. zmon clears it with `FIONREAD`.
- SIGINT/SIGTERM/SIGHUP set a flag; the blocked `poll` returns, and the normal exit path
  restores the terminal. Exit code is `128 + signal`.
- Homebrew ncurses reads terminfo from `~/.terminfo` and its own share dir, not
  `/usr/share/terminfo`.

- Tree limits: names are 16 bytes for other users' processes (a sysctl limit). Names
  wider than one column per rune (for example CJK) can misalign the row. No sorting,
  search, or kill. A process that starts and exits between two refreshes is never
  shown.

## Later ideas

Sort and search in the tree, Git integration, cleanup actions. Not started.
