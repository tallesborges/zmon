# zmon development

## Test

```sh
odin test ptree -vet -strict-style       # tree model, synthetic snapshots
odin test fallback -vet -strict-style    # ps fallback: parse, CPU delta, staleness
odin test endproc -vet -strict-style     # end-process checks
odin test inspect -vet -strict-style     # inspector: args parsing, text cleaning, caps
odin test disk -vet -strict-style        # disk: statfs checks, sizes, free level, volume attrs, folder order
odin test level -vet -strict-style       # color thresholds: CPU, E-cores, pressure, busy, I/O, wait
taskpolicy -a uv run tests/pty_zmon.py   # screen, default groups; private tmux server, never touches your sessions
taskpolicy -a uv run tests/pty_zmon.py ps_fake_checks ps_real_checks end_checks slow_checks pe_checks  # area groups
taskpolicy -a uv run tests/pty_zmon.py --all  # both
taskpolicy -a uv run tests/pty_scan.py   # scan, on a disposable fixture under $TMPDIR
```

`pty_zmon.py` runs its default groups with no arguments, every group with `--all`, or
only the groups named as arguments. Each group's checks follow its `== <group>` line.
The area groups wait on zmon's own timers (a ps query every 5 s, the 6.5 s wait that
shows no force quit follows a SIGTERM, a 2.5 s read hook) or on the CPU load (P/E), so
they are not in the default run: run them when a change touches their area. Set
`ZMON_BIN` to test another build. Test hooks: `ZMON_PS_BIN=/abs/path` runs that program
instead of `/bin/ps`; `ZMON_INSPECT_DELAY_MS=N` makes each inspector read wait N ms.
`taskpolicy -a` matters: in a background QoS class each 2 ms sleep takes about 50 ms.

## Unit tests

`fallback` tests: `time` parsing (minutes past 59, hours, days, a comma decimal
rejected), whole-output parsing (a header or a bad line fails it), which PIDs are asked
for (denied only, not PID 0), CPU from two samples over the real interval (a measured 0,
over 100%, a lower counter as unknown), PID reuse and exits, and fill only while fresh
(a failed query keeping values until 12 s, then unknown; another process on the PID
never getting them).

`ptree` tests: tree shape, unknown versus measured-zero CPU, the P-core share of the CPU
time in an interval (unknown at the first reading, with no CPU time, without access, and
when the P time goes down; capped at 1), selection kept when rows
are inserted above it, exit of the selection and of its parent, PID reuse (of any
process and of the selected one), reparenting, navigation, state bounded over 1,000
refreshes with churning PIDs, broken parent links (cycles, self-parent, missing
parent), and name cleanup. Search: a match under a collapsed branch and `enter`
revealing it, case, grouping by exact name, group totals (partial and all unknown, a
measured 0 counted as known), group navigation (`right`, `left`, `enter` on a group and
on a member), rank order, PID versus digits in a name, an exact PID opening its group
on that PID, no match and empty query, refresh when a member appears, exits, has its
PID reused, the group shrinking to one process and growing back, the name disappearing,
and all matches exiting, and query limits. Tree memory: nested totals independent of
what is expanded, descendants without the process, mixed footprint and RSS kept apart
(the shown value the footprint part), all unknown as unknown, RSS only, an exit with
the orphan reparented, PID reuse counted as the new process only, sibling order by tree
memory against list order by process memory, `t` reranking at once in MEM but not in
CPU, the 5 s hold on tree values, and a 100,000-process chain summed in one pass (timed
against a 10,000-process chain in the same run, best of 3 each: under 30 times as long;
linear is about 10, quadratic about 100). Sort
and view: the flat list by MEM and by
CPU (unknowns last, ties by PID, every process listed), the first row selected at
start, the selection following its process when its rank changes, a gone selection in
the list taking the same row number, the tree keys doing nothing in the list, `t`
keeping the process and expanding its ancestors, and the tree sorting siblings only
(also when CPU readings arrive). Cadence (synthetic clock): the order holding for 4
refreshes while a value passes others and reranking at 5 s, no averaging (a rerank uses
that update's values), exits leaving and new processes showing at once (placed by their
first value, then held), PID reuse as a new process, navigation holding the rerank until
5 s after the last navigation with the selection kept by identity, `m` on the same key
reranking at once and dropping the hold, a switch to CPU reranking at once, and tree
siblings holding until the rerank.

`inspect` tests: arguments parsed without the environment that follows them, 64-argument
and short-buffer cases, bad buffers, text cleaning (escape sequences, C1, bidirectional
controls, invalid UTF-8, never splitting a character), line and byte caps, zeroed text
on reset, reuse after destroy, the identity check (same, exited, zombie, reused), wrapping,
modes, fd types, and the CPU time format.

`inspect` tests also cover addresses (IPv4, IPv6 short forms, v4-mapped, loopback and
wildcard scopes), TCP state names, socket order and counts, the snapshot's caps and
zeroing, and the layout text helpers (cut, middle cut, `~`, app names, soft wrap and wrap at spaces
only, the kind bar's cells), and which arguments are a shell's `-c` script (`-lc`,
options with values, `--`, a login shell's `-`, a renamed shell, a script file, other
programs).

`endproc` tests: each check (gone, zombie, PID reused, PID 0 and 1, zmon, its ancestors,
each of the three UIDs, unreadable path, system path) and the system path list.

`disk` tests: statfs numbers checked (no block size, no blocks, more free than total,
overflow), the size formats, the device name, the volume name and space-used buffers
(short, out of range, negative), the folder order, the free level, allocated ranking,
which folders a cache keeps (the tree connected, ties by order, the path shown first),
the cache round trip (with each folder's date, mixed flag, and hard links counted
twice), a version 2 file still read, and a cut file, a wrong magic, trailing bytes,
other semantics, a bad parent, and a negative counter refused; a folder count merged
into a tree (the folder's subtree replaced, the folders above given the difference and
marked mixed, the others untouched) and a tree trimmed with the folders it left out
counted; a saved folder name that is not one path part (`/`, `.`, `..`, empty) refused.

`level` tests: each color threshold at its boundary (CPU and the P share 50/75%, E-cores
80/95%, memory pressure levels 1/2/4 and unknown, disk busy 60/100%, throughput 10/100
MB/s, wait 100/500 ms).

## Screen tests

A screen check stays when it protects behavior seen in daily use and no cheaper test
covers it: what zmon refuses or never does, that its numbers match the system, the keys,
and the smallest size of each view. Logic with a unit test, the same layout at many
widths, and exact colors and styles are left to the unit tests or to the eye.

Default groups, on `--demo`: the fixture rows, the keys, the list at 24x5 (the smallest
size that draws it), the 18x5 message, `q` and `ctrl-c` exits with the termios
restored, the C locale, and Homebrew `libncursesw` 6.6 (`demo_checks`); the tiles' big
numbers, CPU and swap lines and MEM meter against a reference renderer, MEM's 60 s
change, `v` between the two layouts, 40-column tiles, the 40-column ticker, and bad
`--layout` values (`layout_checks`).

Live, against the system: the band against `vm_stat`, `sysctl`, and `hw.perflevelN`
(MEM used and percent, swap and its scale, CPU and its E and P shares), `DISK io`, empty
WAIT and DISK cells when calm, no hidden scan, and the smallest compact boxes, bare band,
and ticker (`live_checks`); `m`, `c`, `w`, and `d` sorting at once with unknowns last, a
disposable writer on screen by DISK, and `/PID enter` in the list (`sort_checks`); the
tree's parent and child, measured-zero CPU, uptime, collapse and expand, `kernel_task` as
unknown, and 34x14 (`tree_checks`); tree memory of a controlled family against each
member's reading (`tree_mem_checks`); search: a hidden leaf found and revealed, grouping
and its totals, the keys on a group, `esc`, another user's group via ps, query text that
is not a command, and 30x12 (`search_checks`); `K` doing nothing in `--demo`
(`demo_end_check`); USER against `ps`, launchd as root with `·` for WAIT and DISK, and PID
kept at 34 columns and dropped at 33 and 24 (`column_checks`); a long executable name
(`long_name_checks`); the E, P, MEM, and DISK free values in their level's color
(`e_color_checks`, `mem_disk_color_checks`).

Inspector, on disposable processes: arguments (an escape sequence shown as `?` and never
reaching the terminal, a long one cut and `w` in full, the 64-argument cap), paths, cwd,
threads, CPU time against `ps`, the environment not shown, list keys doing nothing, open
files (the 1,024 cap), disk I/O of a 4 MiB write, `r` after changes, an exit while open,
and another user's process denied (`inspector_checks`); 44 columns (`width_checks`); a
`sh -c` script and `exec -a` (`details_body_checks`); the title in tiles and the ticker
and their shortest panes (`boundary_checks`); loopback sockets against the fixture's
ports, `r` after closing, no IP sockets, another user denied, and 52 columns
(`net_checks`).

Disk, on disposable roots only (never your home folder; zmon saves to a test folder
through `$ZMON_CACHE_DIR`): the DISK tile and Volume panel against `df`, no scan until
`s`, the counted rows and totals, symlinks not followed, scan threads gone, view keys
keeping selections, 44 columns, cancel with partial totals, `NO_COLOR`, and the ticker
(`disk_checks`); drill-down, back, unreadable folders, scroll kept, small panes, and
moving while counting (`nav_checks`); allocated sizes against `os.scandir` (hard links,
a sparse file, a mounted image), the saved count (permissions, no file names, restart,
`x` leaving it as it was, another version and a replaced root not shown, 16 files kept)
(`cache_checks`); files of a folder against `os.scandir`, Show in Finder with `open`
replaced by a script that only logs its arguments (refusals for gone, renamed, and
replaced entries), the 500-file cap, a slow listing left at once, and no file names saved
(`files_checks`); counting one folder (`scope_checks`).

Process list: the frame's process count against `ps -ax`, the Selected panel's values,
parents, tree memory, 44 columns and a short pane, `i` from the panel, and `NO_COLOR`
(`selected_checks`); the cursor mark, memory bars against MEM, tree bars, 30 columns, and
`NO_COLOR` (`polish_checks`).

Area groups: the ps fallback with a fake ps (`ZMON_PS_BIN`: a small C program that notes
the time at its exec and runs a shell script that logs each call; run once before zmon,
since the first run of a new binary takes about 0.3 s more): the query, denied PIDs only,
RSS then CPU, the 5 s interval, CPU over the real interval, a slow ps killed while the UI
answers keys, no two queries at once, `q` during a query, and exit 2 as a failure
(`ps_fake_checks`); the real `/bin/ps` for launchd (RSS within 10% plus the rounding),
WindowServer, zmon itself, and PID 0 (`ps_real_checks`); ending a process, only on
processes and an app the test starts: the prompts, `n`/`enter`/`q` cancelling, SIGTERM,
no force quit after 6.5 s, force quit only on its own confirmation, children left
running, the app's quit request, the refusals (PID 0 and 1, zmon and its shell, another
user, `/usr/sbin`), `K` as search text, and no helper left (`end_checks`); slow reads
with `ZMON_INSPECT_DELAY_MS=2500`: `esc`, navigation, and `q` at once (under half the
read), one worker thread, a new read waiting, refreshes adding no thread, a stale read
dropped, and the worker gone when idle (`slow_checks`); the P/E split of a normal and a
background-priority `yes`, 79 columns, an idle process, and another user's
(`pe_checks`).

`pty_scan.py` builds a fixture (1,200+ dirs, a hard link, symlinks to a file and to an
outside dir, a fifo, an unreadable dir) and compares the totals with an independent
Python walk. It checks progress, 4 workers, navigation during a scan (on `--demo`), `c`
not cancelling, `x` cancelling with frozen partial counts, a restart with exact totals,
`q` and `ctrl-c` mid-scan, 30x10, and the refused roots.

The screen tests must give the same result on a busy Mac (load average 20 to 40). Rules
for new checks:

- Judge only processes the test starts, found by PID. Another busy process can outrank
  a test's CPU burner or disk writer, so assert "on screen", not "first row".
- Time against something in the same run: a test hook's delay ("at once" is under half
  of it) or a smaller run of the same work. Not against a fixed limit.
- Wait for the whole state you assert, not for one marker: tmux can take in a large
  frame in parts, and a child process or thread can finish a moment after the screen
  says so.
- Compare two tools read seconds apart with a tolerance for the change in between and
  for zmon's rounding.
- Run a newly built helper binary once before you time it: macOS checks a new binary on
  its first run.
- A background-priority process gets almost no CPU when normal work fills the E cores.
  The P/E check then fails with "under 5% CPU for 10 s"; that is the load, not zmon.

## Later ideas

Tabs (the scan can move to one), Git integration, cleanup actions. Not started.
