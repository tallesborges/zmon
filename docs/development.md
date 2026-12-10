# zmon development

## Test

```sh
odin test ptree -vet -strict-style       # tree model, synthetic snapshots
odin test fallback -vet -strict-style    # ps fallback: parse, CPU delta, staleness
odin test endproc -vet -strict-style     # end-process checks
odin test inspect -vet -strict-style     # inspector: args parsing, text cleaning, caps
odin test disk -vet -strict-style        # disk: statfs checks, sizes, free level, volume attrs, folder order
taskpolicy -a uv run tests/pty_zmon.py   # screen; private tmux server, never touches your sessions
taskpolicy -a uv run tests/pty_scan.py    # scan, on a disposable fixture under $TMPDIR
```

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

`pty_zmon.py` checks, on `--demo`: the fixture values, selection, resize (100x30 to
18x5 and back), `q` and `ctrl-c` exit with the termios restored, the C-locale fallback,
and that the curses symbols bind to Homebrew `libncursesw` 6.6; plain `--demo` showing
the tiles (`22%`, `59%`, `600M`) and the ticker fallback at 40x12. On the live screen
(plain `zmon`, 140 columns): the five boxed tiles on row 0 (no title line) and the list
frame under them with the views and the process count, no demo data, no scan row, `s`
starting no hidden scan thread, CPU and its peak in 0..100, the E and P shares in
0..100 that, weighted by `hw.perflevelN.logicalcpu`, give the total within 3 points,
`DISK io` with a busy percent, `read N.NN ms` or `no reads`, and R and W MB/s, the
`WAIT DISK` header between CPU and MEM with empty cells (never `0`) for calm rows, MEM
total equal to
`hw.memsize`, MEM used within 1 GiB of an independent `vm_stat` reading, MEM % equal to
used / total and within 3 points of `vm_stat`, the meter filled to the percent, swap
equal to `sysctl vm.swapusage`, its scale equal to the swap file size in whole GiB, the
CPU line growing from the right, the 5 compact boxes with `E N% · P N%` at 90 columns,
the compact boxes 3 per row at 60 and 2 per row at 44x34, the bare band 2 per row and
the list frame at 40x14, the bare list under the rule at 22 columns, and the 3-row
ticker with its disk part and the list frame at 40x10. Sort and view, with
the test shell's `/bin/sleep` child: the start screen is a flat list with `MEM ↓`, its
MEM column non-increasing with `-` last right after `m`, the top row selected (checked
by its gutter mark), `c` giving `CPU ↓` with a non-increasing CPU column at once (once 5 rows have a CPU
value) and no scan, and with a CPU burner (`yes`) started then (new, so placed by its first value
at the bottom): the order held over 2 refreshes with the burner off screen, `j` every
1.2 s holding the rerank past 5 s, the selection kept through the rerank, the burner
up on screen (by `g`, found by PID; other busy processes can rank above it) 6.5 s after
the last `j`, `c` again
reranking at once (the in-order checks capture before the next refresh, retried up to 5
times), `w` and `d` giving `WAIT ↓` and `DISK ↓` with that column non-increasing and
`·` last, and with a disposable writer (fsync'd writes to a file under the test's
folder) `d` putting it on screen (found by PID), `/PID enter`
selecting the child in the list, the selection kept over two refreshes as CPU ranks
move, `t` showing the same child in the tree with its ancestors expanded, `m` ordering
the tree siblings by memory (`zmon` before `sleep`), and `t` back to the list. Tree
memory, with a controlled family built from a tiny C program that holds touched memory
(`40[10[60],30]`: root 40 MiB with A 10 MiB, A's child G 60 MiB, and B 30 MiB): the root
detail `self`/`desc`/`tree`, tree = self + desc, desc = the sum of the 3 descendants'
own values (the grandchild counted once), at least 140 MiB, the root's cell equal to the
detail, A (70 MiB tree) above B (30 MiB) though A's own memory is smaller, the same cell
when the root is collapsed, A exiting with G reparented to `launchd` (root tree = self +
B), and at 140 columns `kernel_task` with `self -`, a `≥` tree, `RSS … via ps, not
added`, and `unread`. On the
live tree, with a known pair (the test's shell and a `/bin/sleep` child it starts):
`t` and `/PID enter` select zmon with the right PPID, `h`/`l`/`j`
reach the parent and the child, the idle child shows `0.0` CPU and a known size, the
child's uptime, selection kept over two refreshes, the selection moving to the parent
when the child is killed, collapse and expand, `-` and `metrics: no access` on
`kernel_task`, and the 34-column layout. Search, with test processes built from a tiny C
program (`zqx-parent` with a `zqx-leaf` child, two `zqx-dup`, and one `zqx-dup-go`):
the leaf hidden under its collapsed parent, found by `ZQX-LEAF` (the `Q` does not
quit), `enter` selecting it and expanding the parent, `zqx-dup ×2` grouped apart from
`zqx-dup-go`, its totals and detail line, a third `zqx-dup` started mid-search showing
`≥` CPU and `read CPU 2/3 MEM 3/3` until its second reading, `right`/`down` over the
members in PID order, the highlight kept over two refreshes and moving to the group
when its member is killed, `left` and `enter` on the group, `esc` leaving the selection
unchanged, a group of another user's processes showing `-` and `no access` (skipped
when the machine has none), no matches (`q`/`s`/`c` typed as text, `enter` keeping the
prompt), exact PID first and a duplicate's PID as one row, every match exiting, and the
30x12 layout with the group count kept. The other users' group gets CPU and an `R` MEM
total via ps.

ps fallback, with a fake ps (`ZMON_PS_BIN`: a small C program that notes the time at its
exec and runs a shell script that logs each call; run once before zmon, since the first
run of a new binary takes about 0.3 s more): the
query arguments and `LC_ALL=C`, denied PIDs only (1 in; 0 and zmon out), RSS at the
first query and CPU `-` until the second, the second query about 5 s later, CPU equal
to the CPU time change over the real interval, bad output keeping values and then `-`
with `ps failed` after 12 s, a slow ps killed after 4 s while the UI answers keys, no
two queries at once, `q` during a query exiting and killing it, exit 2 as a failure,
and an unreadable group as `-`. With the real `/bin/ps`: launchd (root) getting CPU and
RSS within 2 queries, its RSS within 10% of `/bin/ps` plus the half MiB of rounding, WindowServer via ps, zmon itself
staying native, and PID 0 staying `-` and `no access`.

`inspect` tests also cover addresses (IPv4, IPv6 short forms, v4-mapped, loopback and
wildcard scopes), TCP state names, socket order and counts, the snapshot's caps and
zeroing, and the layout text helpers (cut, middle cut, `~`, app names, soft wrap and wrap at spaces
only, the kind bar's cells), and which arguments are a shell's `-c` script (`-lc`,
options with values, `--`, a login shell's `-`, a renamed shell, a script file, other
programs).

`inspect` tests: arguments parsed without the environment that follows them, 64-argument
and short-buffer cases, bad buffers, text cleaning (escape sequences, C1, bidirectional
controls, invalid UTF-8, never splitting a character), line and byte caps, zeroed text
on reset, reuse after destroy, the identity check (same, exited, zombie, reused), wrapping,
modes, fd types, and the CPU time format.

Inspector and columns, in `pty_zmon.py`, only on disposable processes for the details
and files (a tiny C program run with synthetic arguments, a secret environment variable,
a known working directory, 2 idle threads, about 0.3 s of CPU, a file open `rw` and one
open `w`; one with no open files; one with 1,100; one with 83 arguments). The screen
tests read the panels by their corners and titles. Details: the title (name, PID,
snapshot age, no live values), the panels in order (Process and Usage side by side,
Command, Binary), each argument (spaces kept, an escape sequence shown as `?` and not
reaching the terminal, a 1,504-character one cut with `1504 ch` at the right edge, and
in full inside the panel with `w`), the argument count, `invoked as` and `executable`,
`cwd`, `parent`, `user (you)`, `up`, live `cpu` and `mem`, `threads` 3, `cpu time`
matching `ps`, and in an ANSI capture: dim labels, the CPU value bold in a CPU color,
memory bold blue, box lines faint gray (240), bold panel titles, the current tab in
reverse video, the other tabs' keys cyan, and the footer; the environment not shown,
the list keys doing nothing. Files: the known file `rw`, the tab count, Kinds and Disk
I/O side by side, the bar filling Kinds and a row per kind, `r again to measure`, `r`
after the fixture closes a file and opens another, the 4 MiB write and its window, the
title's live values, `esc` back to Details and to the list with the same selection,
`no open files`, the 1,024 cap with `↓ N more`, the argument cap, an exit while open
(`exited`, live values `-`) and `r`/`f` after it, another user's process (denied
Command, cwd, files, threads; cpu time via ps with its age; its screens are not saved),
and `i` as search text. Widths: at 104, 80, 79, 52, and 44 columns (each checked only
once the screen is drawn at that width), every panel whole (corners, both sides, the
bottom edge, the pane filled), pairs side by side from 80 and stacked below, the title's
age form, the tab row, the arguments, both paths in full, the cpu time split, the
footer's short form, the Kinds bar and legend, middle-cut file names that keep the file
name, and an empty network view. Columns: PID and USER on every visible row matching
`ps`, `root` for launchd (`user root` in the panel) with `·` in WAIT and DISK and
`wait, disk: no access (root)` in the panel, the WindowServer user, and
which columns remain at 100, 80, 60, 40, 33, 30, and 24 columns (the frame takes 3
from 30) and in the tree at 90. Names: an ad hoc signed copy of `/bin/sleep` under a
39-character name shown in full in the Selected panel title and its list row at 104
columns. E colors, at 140 columns in an ANSI capture: the E share green below 80%, yellow
below 95%, red from 95%, and P by the CPU colors, now and with six background-priority
`yes` processes (E at least 95%, red). P/E split in the Selected panel, at 104x51: a
background-priority `yes` (`taskpolicy -b`) with E at least 98% of its CPU, a
normal-priority one with some P and a larger P share (only that, since a loaded Mac moves
it to E cores too), P + E within 2 points of `cpu` and `up` still on
the first row; at 79 columns, on the normal one, the split ending the first row after
`disk`; an idle
`/bin/sleep` with no split; WindowServer with `P/E ·` from 5% CPU (no split below);
nothing on a Mac with one kind of core. MEM and DISK free colors, in ANSI captures at 140
(wide boxes), 104 (compact boxes), and in the ticker: the MEM number and meter in the
color of `kern.memorystatus_vm_pressure_level` read around the capture, the DISK free
number and meter by the free-space rule against `df -k ~`, and the labels still blue and
109.

Details panels, on disposable processes with synthetic arguments: `/bin/sh -c` with a
580-character script and two more arguments, and the fixture started with `exec -a` under
another argument 0. At 104 columns: the panels Process, Usage, `Shell command  sh -c`
with the length, Arguments, Binary; the script in full when it fits, `invoked as
/bin/sh` and `executable` the shell it resolved to, `cwd`, `threads`, the arguments with
the script's row pointing up; the title bold, labels dim, a path's folders dim and its
file name bold. At 52: a cut preview ending with `…` and the row count, `w` showing the
whole script, the arguments kept. At 36: whole stacked panels. At 104x16: no spacer row,
then 2 preview rows after scrolling. For `exec -a`: `Command  zqx-insp` with the exact
arguments, `invoked as zqx-alias`, `executable` the fixture.

Inspector edges, on a disposable process, in tiles with color, tiles with `NO_COLOR`,
and the ticker: the title right under the band (a gray bar to both edges with a green
dot, or a dim rule without color), the name bold, a spacer row and then the panels, the
footer keys bold (cyan on the gray bar with color) and their actions dim, and in a short
pane the title right above the tabs and the panels right under them.

Allocated sizes and the cache, in `pty_zmon.py`, on a disposable root (never your home
folder; zmon saves to a test folder through `$ZMON_CACHE_DIR`): a 1 MiB file, a 2 MiB
file hard-linked from two sibling folders, a 256 MiB sparse file with 4 KiB written, an
unreadable folder, a file at the top, a symlink, and a sparse disk image mounted inside
the root with `hdiutil`. Each row's allocated, logical, and file count equal an
independent `os.scandir` sum (no symlinks, no other device, the hard-linked file's
blocks once, in its alphabetically first path), rows ranked by allocated; the hard link
allocated in `zqx-alt` and `0 B` in `zqx-big` (logical in both), with the note there; the
sparse file `256.0M` logical and under 1 MiB allocated; the unreadable folder and the
mount point as `-`; the totals, notes, and compare line. The cache: none before the
first complete scan, then one file (folder 0700, file 0600, no temporary left, no file
names inside); after a restart, the saved count before any `s`, dated, with the same
rows, a live Volume panel (free within 0.3 GiB of `df`), and drill-down; `s` again with
the same totals; `x` (with `ZMON_SCAN_DELAY_MS`) leaving the file byte for byte and
saying so; at 44 columns the saved count with panels whole; a cut file, another
version, and a replaced root (a new inode at the path) each not shown, with their note;
and 18 old cache files trimmed to 16 with this root's kept and another file untouched.
`disk` unit tests: allocated ranking, which folders a cache keeps (the tree connected,
ties by order, the path shown first), the cache round trip (with each folder's date,
mixed flag, and hard links counted twice), a version 2 file still read, and a cut file,
a wrong magic, trailing bytes, other semantics, a bad parent, and a negative counter
refused; a folder count merged into a tree (the folder's subtree replaced, the folders
above given the difference and marked mixed, the others untouched) and a tree trimmed
with the folders it left out counted; a saved folder name that is not one path part
(`/`, `.`, `..`, empty) refused.

Files and Show in Finder, in `pty_zmon.py`, on a disposable root with `open` replaced by
a script that only writes its arguments (`$ZMON_REVEAL_BIN`): a folder gone since the
count refused for Finder and its listing saying so; `f` on a folder row passing `-R`
and its path; `f` on `files in …` refused; the files of a folder (a 3 MiB file, a
hard-linked pair, a 64 MiB sparse file, a small file, a subfolder, a symlink) against
`os.scandir`, largest allocated first with logical and tags; the totals (the pair once),
`all shown`, and the notes; the footer; `f` on a file passing its exact path; a renamed
file and a replaced one (new inode) refused with nothing run; `r` listing the new name;
`backspace` twice keeping each parent's row; 1,200 files with the largest 500 kept, the
count of all said, and `G` on the 500th; 44 columns. With `ZMON_FILES_DELAY_MS`: the
saved count after a restart, a slow listing on its own thread left at once with
`backspace` and its thread gone, files read live under the saved count, and the row
kept on the way back; no file names in any saved count.

Drill-down, in `pty_zmon.py`, on a disposable nested root (`zqx-alpha` with 2 MiB,
`zqx-deep` 1 MiB, `zqx-deeper` 384 KiB, a symlink and a fifo; `zqx-wide` with 40 folders;
`zqx-beta` with an unreadable folder; `zqx-many` with 300 files; a file at the top):
after `s`, the root's rows with `/` on folders and their sizes and file counts, largest
first, no back key at the root; `enter` into `zqx-alpha` (its files and `zqx-deep`,
`3.4M of file sizes in 3 files`, no new scan thread), the symlink and fifo `not
followed`, `⌫ back` in the footer; `enter` on the files row saying it is not a folder;
two levels down; `backspace` twice back to the root with each parent's row selected;
`backspace` at the root saying so; an unreadable folder as `-` and `unreadable`; in
`zqx-wide`, `G`, `enter`, and `backspace` keeping the selected row on the same screen
row and the same first row; at 44x34 and 104x16, two levels down, the path's end kept,
the panels whole, the selection shown. With `ZMON_SCAN_DELAY_MS=25`: `enter` while
counting (`so far`), back to the root with the folder still selected as rows reorder,
`x` inside a folder keeping the view with `(partial)` totals, then `s` there counting
only that folder (the view stays, the folder whole, the root still `(partial)` and
naming the folder counted apart), and `s` at the root counting the whole root again.

Count one folder, in `pty_zmon.py`, on a disposable root (`zqx-proj` with a file to
delete, a subfolder, and a hard link to a file in `zqx-alt`; `zqx-sib`; a file at the
top): after a root count, the footer naming what `s` counts at the root, in a folder,
and in its Files list; a file deleted from outside, and a 3 MiB file added to
`zqx-sib`; `s` in the Files list dropping the deleted file from the list at once; then
`zqx-proj`'s rows and totals without it (the hard link's blocks now there), `back`
keeping each row; at the root `zqx-proj` new, `zqx-sib` still `1.0M` (not read), the
root's total changed by the difference, `zqx-proj/ counted … · the rest …`, the hard
link flagged, the compare line, and `zqx-sib` keeping its date. After a restart the
saved count has the folder's count; a folder counted from the saved count says
`counted`; two folders counted apart; `s` at the root counting the new file and
clearing the notes. With `ZMON_SCAN_DELAY_MS`: while counting, the last count with
`(last count)`, `x cancel` first in the footer, `counting zqx-proj/` from the root; `x`
leaving the rows and the saved file byte for byte; a folder renamed away before `s`
saying `this folder is gone` with nothing changed; a folder on the path replaced by a
symlink refused with no count started.

Process list frame and Selected panel, in `pty_zmon.py`, on the test shell's `/bin/sleep`
child: the frame's views and process count (within 5% or 20 of `ps -ax`), the compact
boxed tiles above it with no view rule, the panel's name, PID, and `i inspect`, `cpu`,
`wait`, `disk`, `mem`,
`up`, `user … (you)`, `0 children`, `ppid` = the runner shell, its parents (`in bash ‹`),
no bare detail line; in an ANSI capture the name bold, `i` cyan, and footprint memory
bold blue; `j` moving the panel to the highlighted row's PID; the tree adding `self ·
desc none · tree`, `h` to the parent with `2 children` and its desc and tree memory; at
44x34 the compact boxes 2 per row and a 3-row panel (4 in the tree) with every row
fitting; at 104x11
no panel and the detail in the frame's bottom border; search with the rule and no frame;
`i` from the panel's process with the rule above the inspector; `esc`, `2`, and `1`
keeping the selection; and with `NO_COLOR` at 80 columns the boxes, frame, and panel
with no color codes.

Disk, in `pty_zmon.py`, on disposable roots only (`zqx-alpha` with 3 MiB in 2 files, one
nested; `zqx-beta` with 512 KiB and an unreadable folder; an empty folder; a 100 KiB
file at the top; a symlink to `/usr`), started with `--scan-root`: the DISK tile's free
space within 1 GiB of `df -k` on the same root and its size equal to df's total, the
DISK label bold in color 109 and the rule's keys cyan; `2` opening Disk with no scan
thread and `Not counted yet.`, also after `1` and `2` again; the Volume panel's free
within 0.3 GiB of a fresh `df -k`, its size equal to df's, `used by this volume` within
0.5 GiB of df's Used, the mount point equal to df's, purgeable `not read`; the panels
side by side at 104 and whole, the rule marking disk, the idle footer; after `s`, the
rows `zqx-alpha/ 3.0M 2 files`, `zqx-beta/ ≥512.0K 1 file`, `files here 100.0K`,
`zqx-empty/ 0 B` in that order, the symlink not listed, `3.6M of file sizes in 4 files`,
`1 unreadable`, `1 link or other entry not followed`, the compare line, the scan threads gone, the Counted title in color 180;
`j` moving the selection; `1` keeping the selected process; `tab` back with the Disk
selection kept; `esc`; `2` from the inspector's Files tab and `1` back to it with the
rule above; at 80 columns compact boxes 3 per row and side-by-side panels, at 79 and 60
the same boxes and stacked panels, at 44 the boxes 2 per row, every panel whole once
drawn at that width; `q` from Disk.
With `ZMON_SCAN_DELAY_MS=30` and 300 more files, at 72 columns with `NO_COLOR`: `so
far` totals and the counting line, `x` leaving partial totals under all 304 files, the
threads gone, and no color codes. With `--layout ticker`: the disk part within 1 GiB
of df, the rule under it, and Disk under the ticker. `disk` unit tests: statfs numbers
checked (no block size, no blocks, more free than total, overflow), the size formats,
the device name, the volume name and space-used buffers (short, out of range,
negative), and the folder order.

Network, on a disposable process with loopback sockets only (TCP listeners on 127.0.0.1
and `[::1]`, a client connected to the first and the accepted side, a UDP socket bound
with no peer, a UDP socket connected to it, and a unix socket pair): the tab count and
summary in the Sockets panel, the Listening, Connections, and UDP panels with their
counts and headers, each row against the ports the fixture reports, the order, each
socket in its group, the arrow from local to remote, ESTABLISHED green and LISTEN cyan,
the title's live values, `r` after the fixture closes its connections (they and the
connected UDP gone, listeners kept), `esc` to Details, a process with no IP sockets,
another user's process denied (not `no sockets`), and at 52 columns two rows per socket
with no header
column. Slow reads, with
`ZMON_INSPECT_DELAY_MS=2500` (a test hook that makes each read wait): `reading` at once,
`esc` and navigation during the read, one worker thread, a new read waiting, refreshes
not adding threads, the stale first read dropped and the second process shown, the
worker gone when idle, `esc` from a files read, and `q` during a read exiting at once
(`esc` and `q` in under half the read).

Layouts, in `pty_zmon.py`: on `--demo` at 100 columns, the 3 tiles and separators,
titles and context, the big numbers decoded with a copy of the font (`22%`, `59%`,
`600M`), the second context, every CPU and swap line cell against the reference
renderer and the MEM meter; `v` to the ticker and back to the tiles (two layouts only)
with the footer note and the selection kept, and the note ending after 3 s; the stacked
tiles at 40 columns; the ticker at 100, 70, and 40 columns (1, 2, 3 rows); the CPU line's
cells green, yellow, and red by value in an ANSI capture. Live: the tile numbers against
`vm_stat` and `vm.swapusage`, `v` to the ticker with the disk part at its end and the
rule under it, `v` keeping the selected process, the `v layout` hint, `v` as search
text, `v` doing nothing in the inspector, the bare small tiles at 100x10 and the ticker
at 100x8,
`--layout nope` and `--layout charts` exiting 2, and the usage naming `tiles|ticker`.

Process list polish, in `pty_zmon.py`, live at 104 columns: one row with the `▌` mark,
the selected row a gray-237 band with bold text and no reverse video, no band on the
other rows, the header aligned with the names; idle `0.0` CPU faint gray (240) and busy
values colored; every bar equal to MEM over the largest MEM on screen (within 5% plus
one eighth) and the largest one full; footprint bars muted blue (67), an RSS row
(WindowServer, read by ps) dim gray with a dim `R`; `j` and `k` moving the mark; in the
tree, no bar for `kernel_task` and `launchd`, bars on the tree memory scale, and the
unknown `-` dim, not faint; at 64 columns 8-cell bars with PID and USER, at 40 PID and
no bars, at 30 neither; with `NO_COLOR`, the mark and bold with no color or reverse
anywhere. The other checks read rows without the gutter and the bar.

`endproc` tests: each check (gone, zombie, PID reused, PID 0 and 1, zmon, its ancestors,
each of the three UIDs, unreadable path, system path) and the system path list.

End a process, in `pty_zmon.py`, only on processes the test starts: two copies of a
tiny C program (one exits on SIGTERM, one ignores it; both log it), a parent with 2
children, and a disposable app built in the test folder (`ZqxQuit.app`, opened with
`open -g -n`, unregistered from LaunchServices afterwards; its Dock icon shows while it
runs). Checks: the SIGTERM prompt with name and PID, `n`, `enter`, and `q` cancelling with
nothing sent, `y` sending SIGTERM and the exit reported; the stubborn copy still running
6.5 s after its SIGTERM (no auto force), `K` again offering force quit, `x` cancelling,
`r` asking again, `f` asking a separate confirmation with the data warning, `n` there
cancelling, `f` `y` force quitting; a target exiting while the prompt is open; on a tree
parent the "not its 2 children" note, and the children still running after it ends; the
app prompt (`Quit app`, not SIGTERM), its quit request reaching the app with no SIGTERM;
an app that declines staying up, then force quit; refusals (never confirmed) for PID 1,
PID 0, zmon, zmon's shell, WindowServer (another user), and our own `cfprefsd`
(`/usr/sbin`); `K` as search text; `K` doing nothing in `--demo`; no helper left
running.

`pty_scan.py` builds a fixture (1,200+ dirs, a hard link, symlinks to a file and to an
outside dir, a fifo, an unreadable dir) and compares the totals with an independent
Python walk. It checks progress, 4 workers, navigation during a scan (on `--demo`),
the `x cancel` hint, `c` not cancelling, `x` cancelling with frozen partial counts,
restart, and `q`/`ctrl-c` mid-scan. `taskpolicy -a`
matters: in a background QoS class each 2 ms sleep takes about 50 ms. Set `ZMON_BIN`
to test another build. Group names as arguments run only those groups
(`uv run tests/pty_zmon.py sort_checks pe_checks`); each group's checks follow its
`== <group>` line. Test hooks: `ZMON_PS_BIN=/abs/path` runs that program instead of
`/bin/ps`; `ZMON_INSPECT_DELAY_MS=N` makes each inspector read wait N ms.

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
