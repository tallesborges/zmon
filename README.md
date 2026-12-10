# zmon

A one-screen system monitor for a terminal pane (made for a zmux split). Odin + Homebrew
ncurses (wide-character `libncursesw`). macOS only.

By default it shows live macOS CPU, memory, swap, and free disk space as tiles and a
live, read-only, searchable process list (sorted by memory, highest first) that `t`
turns into a process tree, with no title line. `2` switches to the Disk view: the
volume's free space and a read-only, cancellable folder-size scan that runs only when
you press `s`. `--demo` shows a fixed fixture with a flat process table and a `DEMO
DATA` label, used by the screen tests.

## Build and run

Needs Odin (tested with dev-2026-09) and Homebrew `ncurses` (6.6, keg-only).

Install or update, so `zmon` runs from any folder:

```sh
~/Documents/projects/personal/zmon/install.sh   # -> ~/.local/bin/zmon
```

It builds first and replaces the installed copy only after the build and a `-version`
run succeed, by an atomic rename (a running zmon keeps working; restart it to get the
new build). No sudo, no shell config changes; it says so if the folder is not on
`PATH`. `ZMON_INSTALL_DIR=/other/bin` installs elsewhere. The installed binary links
Homebrew `ncurses`, so keep that installed.

```sh
./build.sh                          # -> build/zmon, linked to $(brew --prefix ncurses)/lib/libncursesw
./build/zmon                       # live CPU, memory, and process list
./build/zmon --demo                # deterministic fixture, labeled DEMO DATA
./build/zmon --layout ticker       # top band on one line (tiles is the default)
./build/zmon --scan                # Disk root = current directory, and the SCAN line on Processes
./build/zmon --scan-root ~/Downloads   # Disk root = that folder (also --scan-root=PATH)
./build/zmon -version              # "zmon 0.1.0 (ncurses 6.6.20251230)"
```

Keys, both modes: `q` quit. Live: `1` Processes, `2` Disk, `tab` the other view (see
Disk). In Disk, `s` counts the folder shown (the root at the top; ignored while a count
runs) and `x` cancels it. With `--scan`/`--scan-root`, `s` and `x` also work on
Processes, under the `SCAN` line (`s` there counts the root); without them, they do
nothing there. `NO_COLOR` disables colors.

Processes (live):

| Key | Action |
|-----|--------|
| `up`/`down`, `k`/`j` | select |
| `pgup`/`pgdn` | one page |
| `home`/`end`, `g`/`G` | first/last row |
| `m` | sort by memory, highest first (the default) |
| `c` | sort by CPU, highest first |
| `w` | sort by WAIT (ready to run, no free core), highest first |
| `d` | sort by DISK (read + write per second), highest first |
| `t` | switch between the list (the default) and the tree |
| `right`, `l` | tree: expand; on an expanded process, go to its first child |
| `left`, `h` | tree: collapse; on a collapsed process or a leaf, go to its parent |
| `enter`, `space` | tree: expand or collapse |
| `/` | search |
| `K` | end the selected process (see End a process) |
| `i` | inspect the selected process (see Inspector) |
| `v` | switch the top band between tiles and ticker (see Layouts) |
| `1`, `2`, `tab` | Processes, Disk, the other one (also from the inspector) |

Search (`/`): the footer becomes the prompt and the tree area lists the matches. While
it is open, every printable key is query text, so `q`, `s`, `c`, `j`, and `k` never
act as commands.

| Key | Action |
|-----|--------|
| text | name (case-insensitive) or PID |
| `up`/`down`, `ctrl-p`/`ctrl-n`, `pgup`/`pgdn` | choose a row |
| `right` | expand a group; on an expanded group, go to its first process |
| `left` | collapse a group; on a process in a group, go to the group |
| `enter` | on a process: select it in the tree and expand its ancestors; on a group: expand or collapse; with no match, nothing |
| `esc` | back to the tree, unchanged |
| `backspace`, `ctrl-u` | delete a character, clear |

`--demo` table: `up`/`down` (or `k`/`j`) select, `home`/`end` (or `g`/`G`) first/last.

## What is live

| Part | Live mode (default) | `--demo` |
|------|---------------------|----------|
| CPU | live: whole-system busy share and the E-core and P-core shares, 1 s samples, 60 s window | fixture |
| MEM and swap | live: "Memory Used" as % of `hw.memsize`, GiB, memory pressure (color), swap history | fixture, % of a 16 GiB total |
| Process tree | live, refreshed every 1 s | not shown (flat fixture table instead) |
| Disk | free space: statfs on the scan root's volume, every 5 s; folder sizes on `s`; the internal disk's activity, every 1 s | not shown |
| Wait and disk per process | live, from the same per-process read as CPU time, every 1 s | not shown |
| Folder scan | Disk view, on `s`; `--scan` also shows the `SCAN` line | hidden; `--scan` shows it |

- CPU: `host_statistics(HOST_CPU_LOAD_INFO)`. The share of non-idle ticks between two
  readings, so the first value appears after 1 s.
- E and P: the same share per core cluster, from the per-core ticks
  (`host_processor_info(PROCESSOR_CPU_LOAD_INFO)`), grouped by each CPU's
  `cluster-type` (`E` or `P`) and `logical-cpu-id` in `IODeviceTree:/cpus`, read once
  at start. Background-priority work runs only on E-cores, so `E 100%` can show while
  the total is low. Not shown when the map cannot be read or a Mac has one cluster type.
- Disk activity (`DISK io`): the `Statistics` of `disk0`'s `IOBlockStorageDriver`
  (IOKit, no privileges), the internal SSD: read and write MB/s (10^6 bytes), the
  average time per read in the last second (`read 0.15 ms`; `no reads` when there were
  none), and busy: the read and write time of the operations in the second, as a share
  of the second. Operations overlap, so busy can pass 100%. It is the whole disk; it
  does not say which process caused it, and it cannot see throttled I/O.
- Memory pressure: `kern.memorystatus_vm_pressure_level`, the level the kernel gives
  apps (1 normal, 2 warn, 4 critical), every 1 s with the memory sample (one sysctl,
  about 1 µs). The kernel goes to warn when the compressor holds about as much memory as
  is left uncompressed, and to critical when it runs out of room to compress or swap.
- Wait and disk per process: `proc_pid_rusage(RUSAGE_INFO_V4)`, the same call that
  gives CPU time and memory. `WAIT` is the time per second the process was ready to
  run but had no core: the change in `ri_runnable_time` (which includes the time on a
  core) less the change in CPU time. Several threads can wait at once, so it can pass
  1 s. `DISK` is `ri_diskio_bytesread` plus `ri_diskio_byteswritten` per second, in MB
  (10^6 bytes); the Selected panel shows read and write apart. Each rate uses that process's own two reading times.
  macOS only answers for your own processes: another user's or root's (`mds_stores`,
  `WindowServer`, `kernel_task`) show `·`, and the ps fallback has no such values.
- Memory used, as Activity Monitor counts it: (anonymous - purgeable + wired +
  compressor pages) x page size, from `host_statistics64(HOST_VM_INFO64)`. File cache
  does not count. Shown as a percent of `hw.memsize` and as GiB used of total.
- Swap: system-wide swap in use from `sysctl vm.swapusage`, read in process with each
  RAM sample (no child command). `0` means none in use, `-` that it could not be read.
  Swap is disk, so it is not part of the RAM percent and has no percent of its own; its
  line uses a scale in whole GiB: the size of the swap files now (`vm.swapusage`
  total), or the window peak if higher, at least 1 GiB (`of 2G`).
- Lines are braille dots: a cell is 2 dot columns by 4 dot rows, so a line w cells wide
  has 2*w dot columns over the 60 s window. The newest sample is at the right edge;
  before 60 s of history, the left part is empty. A value above 0 shows at least one
  dot; a sample that could not be read shows a dim `?`.
- Colors: CPU is green, yellow at 50% or more, red at 75% or more (each cell by its
  higher value); P uses the same. E is green, yellow from 80%, red from 95%, so red
  means the E-cores are full and background work waits. The MEM value and meter follow
  memory pressure: green normal, yellow warn, red critical (blue when not read, as in
  `--demo`). The number stays "Memory Used", which counts compressed memory, so 80% can
  be green or yellow; the color says whether macOS is short. The DISK free value and
  meter are green, yellow below 10% free or 35G, red below 5% or 15G (the floors are
  roughly what a major and a minor macOS update need to stage). The MEM and DISK labels
  keep their blue and slate colors; swap is magenta. List CPU cells use the same colors. Disk busy: green, yellow from 60%, red from 100%. `WAIT`: yellow
  from 100 ms, red from 500 ms. MB/s (list and `DISK io`): yellow from 10, red from 100.
- Without a UTF-8 locale (rare: zmon tries `C.UTF-8` and `en_US.UTF-8` first), a cell
  prints `.`, `:`, or `#` by how many of its dots are set.

## Layouts

The top band has two layouts: `tiles` (the default) and `ticker`. `--layout ticker` (or
`--layout=ticker`) starts with the ticker; `v` switches between the two at any time in
the list, tree, or `--demo`, and the footer says which one for 3 s. Nothing else
changes: the histories, selection, sort, search, the inspector, and `K` stay as they
are. `v` is query text in search and does nothing in the inspector. The choice is not
saved.

- Live tiles are boxed: each tile a titled frame (`╭─ CPU ───── peak 44% ─╮`), the label
  in the top border and the context at its right (left out when it does not fit), the
  number, the second context, and the line inside: 6 rows from 135 columns, 5 boxes side
  by side. From 90 columns, 5 compact boxes of 4 rows titled `CPU 38%`, with a short
  context (`E 100% · P 6%`, `24.2/32G`, `free/926G`, `R 4.4 W 2.1M/s`) and the line;
  below, the compact boxes 3 per row (8 rows; 2 per row, 12 rows, below 48 columns). The
  boxes are used only when the view below keeps 4 rows more than its minimum; a shorter
  pane gets the bare tiles below, then the ticker.
- tiles: CPU, MEM, swap, and (live) DISK free and DISK io, each with a large number (a
  3x5 dot font in half blocks, 3 rows), its context (`peak 81%`, `9.4 of 16G` and
  `+1.4G/60s`, `peak 1.2G` and `of 2G`, or `none in 60 s`; `DISK free` and `of 926G`;
  `DISK io` and `read 0.15 ms`), and one row under it: the CPU history as a braille line
  (0-100%), the MEM share as a meter whose end is 100%, the swap history on its GiB
  scale, the share of the volume that is not free as a meter, and the disk busy history
  (0-200%). Beside the CPU number, `E 100%` and `P 6%` (with a small bar per core when
  the tile is wide enough); beside the busy number, `R` and `W` MB/s. 5 rows. A context
  that does not fit its tile is left out.
  - Live, below 135 columns the five tiles are small, 2 rows each: `CPU 38%  E100 P6
    │MEM 68%  21.8/32G`, then the line or meter; 5 across from 90 columns, else 3 (from
    48) or 2 per row.
  - `--demo` has no DISK tile; below 54 columns its three tiles stack, 3 rows each, with
    the number on the left.
- ticker: everything on one line, like a status bar: `CPU 22% ⣀⣄⣶ pk 81% │ MEM 59%
  ███··· 9.4/16G │ swap 600M ⣀⣤`, live with `E100 P6` before the peak when it fits and
  `│ disk 65G free io 6%` at the end. Two rows
  below 96 columns, three below 50; the disk part ends the last row.
- Live, on Disk, the inspector, search, and a bare list, the view rule follows the band:
  `━━ 1 processes ━━━━  ── 2 disk ──`. The current view is heavy and bold, the other
  light and faint, the keys cyan. With 5 tiles across the processes part spans the CPU,
  MEM, and swap tiles and the disk part the two DISK tiles; otherwise they split the
  width.
  On the framed process list the views are in the frame's top border instead.
- The lines and meters sit on a gray track (xterm-256 color 236) when the terminal has
  256 colors; otherwise the meter's empty part is dim dots. Unknown values are `-`.
- If the pane is too short for tiles (live, the list keeps at least 5 rows; demo, the
  whole table), the ticker is used; if it is too short for the ticker, the band is left
  out (live, the view rule alone stays when it fits).

## Disk

`2` (or `tab`) shows the Disk view in place of the list; `1`, `tab`, or `esc` goes back.
The process selection, sort, tree, and an open inspector (with its tab) are kept, so `1`
returns to them as they were. Opening Disk reads the volume again (one `statfs` call)
and starts no scan.

```
── 1 processes ──────────────────────────────────────────────  ━━ 2 disk ━━━━━━━━━━━━━━━━

╭─ Volume  Macintosh HD - Data ──────╮ ╭─ Counted  in ~/zqx-root ──────────── allocated ─╮
│ free      65.9G  of 926.4G         │ │                        allocated  logical       │
│ ███████████████████████████████▋   │ │ ▌zqx-alt/                   2.0M     2.0M  ███  │
│ used      825.7G  by this volume   │ │  zqx-a/                     1.0M     1.0M  █▌   │
│ purgeable not read                 │ │  zqx-sparse/               16.0K   256.0M       │
│                                    │ │  zqx-big/                    0 B     2.0M       │
│ mount     /System/Volumes/Data     │ │                                                 │
│ device    disk3s1 · apfs           │ │                                                 │
╰────────────────────────────────────╯ │ ≥3.2M allocated · ≥261.1M logical · 5 files     │
                                       │ 1 unreadable · 0.1 s · done 3s ago              │
                                       │ 1 mount point not crossed · 1 link or other …   │
                                       ╰─────────────────────────────────────────────────╯
 825.7G used by this volume  ≠  3.2M allocated under the root   clones can share blocks…
↵ open  ⌫ back  ↑/↓ select  s count zqx-root/  1 processes  v layout  q quit
```

- Root: `--scan-root PATH`, `.` with `--scan`, else your home folder (`/` if `HOME`
  cannot be resolved). The volume is the one that holds the root.
- Volume, from `statfs` on the root: `free` is `f_bavail` (what you may use; df's
  Available) of the size `f_blocks`, both times the block size, and the meter is the
  share not free. `used by this volume` is `getattrlist(ATTR_VOL_SPACEUSED)` on the
  mount point, the same as df's Used. On APFS the volumes of a container share its size
  and free space, so `f_blocks - f_bfree` is what all of them use; zmon does not show it
  as this volume's use, and does not add volumes up. The name comes from
  `getattrlist(ATTR_VOL_NAME)`, then the mount point, the device, and the file system;
  `not local` marks a network volume. Read again every 5 s and when Disk opens, also
  while a saved count is shown. Numbers that do not add up (no blocks, more free than
  total) show `could not be read`.
- Counted, from the scan (see Folder scan) or the saved count: the folder shown (the
  root at first; its path in the title, cut at the start so the current folder stays),
  one row per folder in it, with everything under it, ranked by allocated bytes, then:
  - allocated: `st_blocks` x 512 of each regular file, a file with several hard links
    once (see Folder scan). The bar is against the largest row's allocated.
  - logical: `st_size` of each file entry (each hard link in full), in its own column
    from 50 columns inside the panel, and in the totals.
  - file entries, from 60 columns.
  Folder names end with `/`. `files in zqx-alpha` (`files here` when the name does not
  fit) holds the files directly in the folder; `other folders` holds folders not listed
  one by one (past the limit, or not kept in the saved count). `≥` (yellow) marks a
  folder with unreadable entries: its sizes are lower bounds; a folder that could not be
  read at all shows `-` and `unreadable`, and a folder where another volume is mounted
  `-` and `other volume`, never `0 B`. While the scan runs or after `x`, sizes are dim
  and the totals say `so far` or `(partial)`.
- Files: `enter` on `files in …` lists the regular files directly in that folder, read
  then on a worker thread (one directory read, no recursion, nothing saved; symlinks not
  followed): name, allocated, logical, and a tag (`sparse/cmp` when it has fewer blocks
  than its size, `cloud-only`, `2 links`), largest allocated first. Then the totals of
  all the files there (a hard-linked file's blocks once in the total), `read 3s ago`,
  `all shown` or `largest 500 of 1,200 shown`, and what was left out: folders, symlinks,
  and other entries (counted, not listed), unreadable entries, `stopped after 500,000
  entries`, `this folder was replaced since the count`. While it reads: `reading the
  files here`; `backspace` leaves at once and the read stops. A folder that cannot be
  read says why (`this folder is gone`, `permission denied`). `r` reads again.
  It works the same on a saved count (the files are read live). File names are never
  saved.
- Show in Finder: `f` on a folder row, or on a file in a Files list, runs `open -R` on
  its path, so Finder shows it selected; nothing is opened, run, moved, or deleted.
  Just before, zmon checks the path with `lstat`: the same kind (a folder, or a regular
  file), not a symlink, and the same device and inode as when it was counted or listed.
  A renamed, replaced, or gone entry is refused with a note (`it is gone: not revealed`,
  `it was replaced since it was read`). Summary rows (`files in …`, `other folders`) are
  not targets. One `open` at a time, as a child process that never blocks the screen;
  killed after 10 s. `$ZMON_REVEAL_BIN` replaces `/usr/bin/open`, for tests.
- Drill-down: `enter` (or `right`, `l`) opens the selected folder; `backspace` (or
  `left`, `h`) goes back up, to the row and scroll you left. Both read the totals the
  scan (or the saved count) already holds: nothing is read from disk again, and they
  work while the scan runs (the open folder's numbers grow) and after `x`. Enter on
  `files in …` or `other folders` says why it does not open (in the footer, for 3 s), as
  does backspace at the root. The selection follows its folder while a running scan
  reorders the rows. A new `s` at the root counts the whole root again and goes back to
  it, so no view shows one scan's folder with another scan's numbers.
- Count one folder: `s` inside a folder (or in its Files list) counts only that folder,
  with everything under it, on its own worker threads and its own 200,000-folder
  limit; never the selected row, the folders beside it, or the rest of the root. The
  footer names what `s` counts: `s count zqx-proj/` inside a folder, `s count ~` (or the
  root's name) at the top. In a Files list the files are read again at once, so a file
  deleted in Finder leaves the list. While it counts, the view stays where it is and
  keeps the last count: the totals say `(last count)`, rows are dim, the state says
  `counting this folder · 1,234 files · 3 s · x cancel` (`counting zqx-proj/` from
  elsewhere), and you can move around. When it completes, its numbers replace that
  folder's, and the view stays (same folder, same selections, back works as before):
  - Folders outside it keep their numbers and dates; nothing there is read.
  - Each folder above it gets the difference in its totals and says so: `zqx-proj/
    counted 3s ago · the rest 2d 04h ago`, or `2 folders newer, last 3s ago · the rest
    …`; the compare line says `(counted at different times)`.
  - A hard-linked file in it with links outside it now has its blocks in it, and an
    earlier count may have put them in the other link's folder: the folders above show
    `up to N hard-linked files counted twice` (an upper bound: links outside the root
    count too). A new count of the root fixes it.
  - It is saved (see Scan cache). After a root count that was cancelled, the view keeps
    the partial numbers (`(partial)`, `from a cancelled count`) and the folder's count
    goes into the saved count instead, when that has the folder.
  - `x`, or a folder that is gone or unreadable, changes nothing; the footer says so for
    3 s (`folder count cancelled: the last count kept`, `this folder is gone: the last
    count kept`). Before it starts, each folder on the path is checked with `lstat`: a
    folder that became a symlink is not followed (`a folder on its path is a symlink
    now: not counted`), and a replaced root is not mixed with its old count (`the root
    was replaced: s at the top counts it again`). A new `s` waits until the last folder
    count is used.
- Summary of the folder shown: `3.2M allocated · 261.1M logical · 5 files` (`so far`,
  `(partial)`, `(last count)`), then the state: unreadable entries in all, the time, how
  long ago it ended, `cancelled after 1.2 s · saved count kept`, or for a saved or
  folder count the folder's date and its unreadable entries (`saved 2d 04h ago · … · s
  counts again`; `counted 3s ago` for a count made since zmon started), or the mixed
  dates above. Then up to 2 rows of what in this folder was measured apart
  or not at all: `N unreadable here`, `N mount points not crossed`, `N hard-linked here
  (blocks once, first path)`, `N sparse or compressed here` (fewer blocks than size),
  `N cloud-only here (not on this Mac)` (`SF_DATALESS`), `N links or other entries not
  followed` (symlinks, sockets, fifos, devices), `N folders past the 200,000 limit`,
  `N smaller folders not saved`; at the root, `N hard-linked past the limit: not in
  allocated`.
- The scan is not the volume's use. The line under the panels sets the volume's use
  (df's Used) next to the root's allocated and never on one bar. They differ: the scan
  covers only the files under the root on its volume; APFS clones share blocks, so two
  cloned files each show their full allocation (allocated is what files have, not what
  deleting them would free); snapshots, other folders, and metadata are in the volume's
  use only. Logical sizes can pass the volume's size (a sparse disk image).
- Before `s`: the saved count for this root, if there is one (see Scan cache), else
  `Not counted yet.` Nothing is read under the root until you press `s`.
- From 80 columns Volume and Counted sit side by side (Volume 38 columns); below, they
  stack and Volume packs its values on fewer rows. In a short pane the Volume panel
  gives up its last rows first; the Counted panel keeps 7.

| Key | Disk |
|-----|------|
| `s` | count the folder shown: every file under the root at the top, else under that folder only |
| `x` | cancel; a root count keeps its partial totals, a folder count changes nothing (the saved count stays) |
| `up`/`down`, `k`/`j`, `pgup`/`pgdn`, `g`/`G` | select a row |
| `enter`, `right`, `l` | open the selected folder, or list `files in …` |
| `backspace`, `left`, `h` | back up a level, to the row you left |
| `f` | show the selected folder or file in Finder (selected, not opened) |
| `r` | in a Files list: read it again |
| `1`, `esc`, `tab` | back to Processes |
| `v` | tiles or ticker |
| `q` | quit |

### Scan cache

- When a scan completes, zmon saves its folder totals for that root: the largest 20,000
  folders by allocated (each with its parent, so the tree stays whole; the rest of a
  folder's children as `N smaller folders not saved`), the root's device and inode, each
  folder's count date (and whether its totals mix dates), the time it took, and the
  unreadable and hard-link counts. No file names and no list of files. A completed
  folder count saves the tree with that folder replaced, the same way.
- Where: `~/Library/Caches/zmon/zmon-<hash of the root>.zsc` (`$ZMON_CACHE_DIR`
  instead, for tests). The folder is 0700, the files 0600. A file is written to a
  temporary name, synced, and renamed over the old one, so a crash leaves the old one.
  At most 16 files: the oldest by date goes. Each file is at most 16 MiB.
- Only a complete count writes it. `x`, a failed or crashed scan, or quitting mid-scan
  leave the last complete count as it was. In memory, a folder count keeps up to
  200,000 folders (the folders on the path shown first); the file keeps 20,000.
- On start (and when you come back to Disk before any `s`), the saved count shows at
  once with its age (`saved 2d 04h ago`), with drill-down, while the Volume panel stays
  live. `s` counts again (the root, or the folder shown); the new complete count
  replaces it.
- Not shown, with a note in the panel: a file that is cut or corrupt (`saved count
  unreadable`), from another version of the measurement (`from another zmon version`:
  the file names its semantics, for example how hard links and mount points count), or
  for a root that was replaced (`for a replaced folder`: another device or inode at the
  same path). Format version 3; a version 2 file is still read (one date for all its
  folders).

## Inspector

`i` in the live list or tree shows one process in place of the list. Layout A
(panels):

```
 ● zqx-insp  pid 64956                                               snapshot 3s ago
  Details   f Files 5  n Network 0

╭─ Process ──────────────────────────────╮ ╭─ Usage ───────────────────────────────╮
│ parent   bash  pid 64930               │ │ cpu      0.4%                         │
│ user     someone (you)                 │ │ mem      312M                         │
│ up       2d 04h                        │ │ threads  3 · 0 running                │
│ cwd      ~/projects/example            │ │ cpu time 0.30 s                       │
│                                        │ │          user 0.07 s · system 0.22 s  │
╰────────────────────────────────────────╯ ╰───────────────────────────────────────╯
╭─ Command  zqx-insp ──────────────────────────────────────────────── 2 arguments ─╮
│  1  normal                                                                       │
│  2  zqx two words                                                                │
╰──────────────────────────────────────────────────────────────────────────────────╯
╭─ Binary ─────────────────────────────────────────────────────────────────────────╮
│ invoked as ./zqx-insp                                                            │
│ executable /Users/someone/projects/example/zqx-insp                              │
╰──────────────────────────────────────────────────────────────────────────────────╯
 esc back  w wrap long values  r refresh  ↑/↓ scroll
```

- Title bar: the name (bold), its PID, a green `●` (yellow once the process has left
  the list, with `exited ·` before the age), and on the right the snapshot's age
  (`snapshot 3s ago`; `3s ago` below 72 columns), `reading 1s...`, or `waiting for an
  earlier read`. On Files and Network it also shows the live `cpu` and `mem` when they
  fit. It sits on a gray bar (xterm-256 color 237), so the system band above ends there.
  Without 256 colors or with `NO_COLOR` it is a dim rule instead: `─ ● zqx-insp  pid
  64956 ──── snapshot 3s ago ─`.
- Tab row, on every view: the current one in reverse video, the others with their key
  in cyan (`esc` for Details, left out below 44 columns; `f`, `n`), Files and Network
  with their counts once read. A blank row follows when the pane has 14 rows or more for
  the inspector.
- Panels: a rounded box per group (`╭─ Title ── note ─╮`, lines faint gray), the title
  bold, a dim note on the right (a count) when it fits. From 80 columns, pairs sit side
  by side (Process and Usage; Kinds and Disk I/O) at equal height; below, they stack. A
  row too long for its panel ends with `…`; `w` wraps it inside the panel. Labels are
  dim, values bright. A path is colored by part: folders dim, the outermost `.app` cyan,
  the file name bold; cut, it keeps its start and its whole file name, with `…` between.
- Details:
  - `Process`: `app` (only when the path is in an app bundle, the outermost `.app`),
    `parent` with its PID, `user` (`(you)` for yours), `up`, and `cwd` (cut in the
    middle, in full with `w`). `Usage`: `cpu` and `mem`, live from the process list each
    second (CPU in its band color, memory in the band's blue; `R` before RSS from the ps
    fallback, as in the list), then the snapshot's `threads` (`3 · 1 running`) and `cpu
    time` with user and system under it (`via ps, 3s old` when it comes from the ps
    fallback). `-` when a value is not known.
  - A shell given a script with `-c` (`sh -c`, `bash -lc`, `zsh -c`, ...): a `Shell
    command  sh -c` panel with the script's length, the script wrapped at spaces. A
    preview shows as many rows as the pane leaves room for (2 to 8), the last ending
    with `…`, and `w shows the whole command (N rows)`; `w` shows all of it, as captured
    (the first 1,024 bytes of a longer one). Then `Arguments`: every argument after
    argument 0, exactly, the script's row pointing up (`(the shell command above)`).
  - Anything else: `Command  <name>` with how many arguments follow, then one argument
    per row with its number (`argv` index), exactly as passed; zmon does not join them
    into a command line. A long argument is cut with `…` and its length at the right
    (`1504 ch`), or wraps with `w`.
  - `Binary`: `invoked as` (argument 0, as the process was started) and `executable` (the
    resolved path, or `same path`), wrapped at `/`, spaces, and commas, starting at the
    app's name for a path in a bundle; past 4 rows the middle is cut. `w` shows each
    path whole, from `/`. `~` stands for your home folder.
- Files: `Kinds` (`N open`): a bar of the descriptor kinds (files blue, sockets cyan,
  pipes magenta, other dim) and its legend (from 80 columns one `▪` row per kind beside
  `Disk I/O`). `Disk I/O`: `read`, `wrote`, and the `window` between two snapshots (on
  the first, `r again to measure`), then `whole process, not per file` and `open is not
  in use`. `Descriptors`: `FD MODE TYPE NAME` rows; a name too long for the row is cut in
  the middle (`w` shows it in full); a path in an app bundle starts at the app's name.
- Network: `Sockets` (`N listed`): counts (`2 listening   4 connected   1 UDP   2 unix,
  not listed`, the listening count cyan and the connected one green). Then one panel
  per group that has sockets: `Listening`, `Connections` (other TCP states), `UDP`, and
  `Other IP`, each with its count. A socket takes one row from 61 columns inside the
  panel (`PROTO FD STATE LOCAL REMOTE / SCOPE`, an arrow `→` from local to remote),
  else two: protocol, fd, and state, then its ends. `ESTABLISHED` green, `LISTEN` cyan,
  other TCP states yellow; `all interfaces` yellow, `loopback only` dim.
- `↓ N more` at the bottom right when the view goes on.
- Footer: `esc`, `w`, `r`, and scrolling (`f` and `n` are on the tab row), each key bold
  cyan and its action dim, on the same gray bar as the title (plain without 256 colors).
  Below 72 columns `w wrap` / `w cut`.

| Key | Details | Files / Network |
|-----|---------|-----------------|
| `f` | Files | Files |
| `n` | Network | Network |
| `r` | read again | read again |
| `w` | wrap long values in full, or cut them again | same |
| `up`/`down`, `j`/`k`, `pgup`/`pgdn`, `g`/`G` | scroll | scroll |
| `esc` | back to the list | back to Details |
| `q`, `i` | back to the list | back to the list |

- On demand, for that one process: read when you press `i`, `f`, `n`, or `r`, never for
  the whole list and never on a timer. The title says how old the snapshot is
  (`snapshot 12s ago`) or that it is being read (`reading 1s...`); `r` reads it again.
  Nothing is written to disk.
- The reads run on one worker thread, so a call that stalls (say, on a hung network
  volume) never blocks the UI: keys, `esc`, and `q` keep working. One read runs at a
  time; a request made meanwhile waits (`waiting for an earlier read`), one per view.
  A result is used only if it is still wanted (the inspector is open, on the same
  process, with no newer request for that view); otherwise it is zeroed and dropped. A
  read that never returns is left behind at quit; the process exit ends it.
- Each snapshot is checked against the process's PID and start time before and after
  it is read. If it exited or its PID is now another process, nothing is shown
  (`it has exited; nothing read`). If it exits while the inspector is open, the title
  says `exited`, the live values show `-`, and the old snapshot stays until `r`.
- Arguments: from `sysctl(KERN_PROCARGS2)`. The environment, which that call returns
  after the arguments, is never parsed or shown; the buffer is zeroed and freed. At most
  64 arguments (`showing 64 of 83 arguments`) and 1,024 bytes each (`[first 1024
  bytes]` with `w`).
- Text is cleaned for the terminal: control characters (including escape sequences),
  invalid UTF-8, and bidirectional controls show as `?`.
- Open files: `PROC_PIDLISTFDS`, then the path and mode (`r`, `w`, `rw`) of each file;
  sockets, pipes, and other kinds by type. At most 1,024 (`first 1024 shown; more are
  not listed`). `no open files` and `permission denied` are different results.
- Open is not in use: a file can be open and idle. `Disk I/O` is the whole
  process's disk reads and writes between two snapshots (`r` again to measure); macOS
  has no per-file counter.
- Network: the socket fds from the same fd list, then `PROC_PIDFDSOCKETINFO` for each:
  local OS state only. Nothing is sent, opened, scanned, or resolved (no DNS); addresses
  stay numeric. Listeners show their scope (`loopback only` or `all interfaces`), TCP
  connections their state and remote end, UDP sockets a `-` state and their peer only
  when connected (else `no peer`; never counted as listening or as a connection). IPv4
  and IPv6 (`tcp4`, `tcp6`, `tcp46` for an IPv6 socket that also takes IPv4;
  `[::1]:port`). Unix and other sockets are counted, not listed. `no sockets`, `no TCP
  or UDP sockets`, `permission denied`, `N could not be read`, and the 1,024-fd cap are
  told apart.
- Threads and CPU time: `PROC_PIDTASKINFO`. Another user's process refuses it: threads
  show `unavailable: permission denied (another user's process)`, never 0, and CPU time
  comes from the last ps fallback sample of that same process, with its age (`via ps,
  3s old`).
- Another user's process: its path is shown; arguments, working directory, and open
  files show `permission denied (another user's process)`. No sudo.
- Widths: checked at 104, 80, 79, 52, 44, and 36 columns. The title and tab row stay in
  any height; the panels scroll below them.
- `K`, `m`, `c`, `t`, and `/` do nothing while the inspector is open. `i` is query
  text in search and does nothing in `--demo`. Model: `inspect/` (no OS calls); reads:
  `src/inspector.odin`; layout: `src/inspector_view.odin`.

## End a process

`K` (capital; `k` moves up) in the live list or tree ends the one selected process.
Each step is its own key press, and only `y` confirms: `n`, `enter`, `esc`, `q`, and any
other key cancel, and nothing is sent.

| Step | Footer | Keys |
|------|--------|------|
| `K` on a macOS app | `Quit app "TextEdit" (pid 123)? It may ask to save. y/N` | `y` asks the app to quit, as its Quit menu does |
| `K` on any other process | `Send SIGTERM to "sleep" (pid 123)? y/N` | `y` sends SIGTERM |
| `K` again while it still runs | `… still running (SIGTERM sent 7s ago): f force quit · r ask again · other key cancels` | `f` goes on, `r` asks again |
| after `f` | `FORCE QUIT "sleep" (pid 123)? Unsaved data will be lost. y/N` | `y` sends SIGKILL |

- Nothing escalates by itself: force quit is offered only after a graceful request, and
  only when you press `K` again.
- An app is a process with an `NSRunningApplication` that is not background-only. Its
  Quit is `terminate`: the app can ask to save or decline. zmon does not load AppKit: it
  runs its own executable as a short helper (`zmon --app-helper`), off the UI thread,
  with stderr on `/dev/null`. If that check fails, nothing is sent (zmon never falls
  back to SIGTERM for a process that may be an app).
- Refused, with the reason in the footer: PID 0 and 1, zmon itself, zmon's ancestors
  (its shell, terminal, multiplexer: ending one ends zmon's own session), another user's
  process (real, effective, or saved UID not ours), a process whose path cannot be read,
  and macOS system processes (under `/System/`, `/usr/libexec/`, `/usr/sbin/`,
  `/usr/lib/`, `/sbin/`, `/Library/Apple/`; apps in `/System/Applications/` and the App
  cryptex, such as TextEdit and Safari, stay allowed). Finder, Dock, and loginwindow are
  refused. No sudo.
- One PID only: never a process group, never its children, also on a tree parent with a
  large `TREE MEM` (the prompt says `only this process, not its 2 children`).
- The target is its PID plus start time. Right before each signal or quit request, a
  fresh `sysctl` reading checks the start time, the UIDs, the path, and zmon's ancestors
  again (the helper checks again right before `terminate`). A target that exits while a
  prompt is open closes the prompt (`… has exited`); a reused PID is reported as exited,
  and nothing is sent. The footer reports each result (`SIGTERM sent …`, `quit requested
  …`, `… has exited`, `… was force quit`, or the error).
- Not in search (keys there are query text, so a group row cannot be ended) and not in
  `--demo`. Model: `endproc/` (the checks, no OS calls); UI: `src/endproc.odin`.

## Processes

Layout (P3 with a Selected panel), live:

```
╭─ CPU ───────── peak 44% ─╮╭─ MEM ────── 21.8 of 32G ─╮╭─ swap ──── none in 60 s ─╮╭─ DISK free ──── of 926G ─╮╭─ DISK io ─ read 0.15 ms ─╮
│ ▀▀█ █▀▀ ▀ █  E 100%      ││ █▀▀ █▀█ ▀ █              ││ █▀█                      ││ ▀▀█ █▀█ ▀▀█ █▀▀          ││ █▀▀ ▀ █ R   4.4          │
│ ▀▀█ ▀▀█ ▄▀   P   6%      ││ …                        ││ …                        ││ …                        ││ █▀█ ▄▀  W   2.1          │
  …
╰──────────────────────────╯╰──────────────────────────╯╰──────────────────────────╯╰──────────────────────────╯╰──────────────────────────╯
╭─ 1 Processes   2 Disk ─────────────────────────────────────────────────────────────────────────────────────────────────── 842 processes ─╮
│ PROCESS                                                                       PID USER     CPU ↓   WAIT   DISK    MEM                 UP │
│▌node                                                                        27831 someone    1.9  704ms   8.4M   147M █████████▎      2d │
│ mds_stores                                                                    512 _mds_sto   9.1      ·      · R 340M ██▏             2d │
  …
╰──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯
╭─ node  pid 27831 ──────────────────────────────────────────────────────────────────────────────────────────────────────────── i inspect ─╮
│ cpu 1.9%   wait 704 ms/s   disk R 8.2 · W 0.2 MB/s   mem 147M   up 2d 04h   user someone (you)   0 children   ppid 27790                 │
│ in zsh ‹ login ‹ zmux ‹ launchd                                                                                                          │
╰──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────╯
```

- The list or tree sits in a frame: the views (`1 Processes   2 Disk`, the current one
  bold, keys cyan) in its top border and the number of processes at its right (`842`
  below 60 columns). The view rule is not drawn above it.
- Selected panel, under the frame: the highlighted row's process, following every move
  in the list and the tree. Title: its name and PID, `i inspect` at the right. Rows: `cpu`
  (in the CPU colors; `-` unknown), `wait` (`704 ms/s`) and `disk` (`R 8.2 · W 0.2
  MB/s`), `·` for a process macOS does not let you read and `-` before its second
  reading, `mem` (bold blue footprint, `R 230M` RSS from the ps fallback with a dim R,
  `-` unknown), `up`, `user` (`(you)`), children, `ppid`; then a note when there is one
  (`via ps: MEM is RSS, CPU over 5 s`, `metrics: no access`, `stale: read failed`, and
  `wait, disk: no access (_mds_stores)` with the owner's name), its parents nearest
  first (`in zsh ‹ login ‹ …`, up to 4), and in the tree `self · desc · tree` with the
  same notes as the detail line. From 80 columns it takes 2 rows inside (when the first
  row does not fit, `user`, children, and `ppid` start the second, and the tree memory
  comes before the parents); narrower, 3 (4 in the tree): `cpu mem up wait disk`, `user
  · children · ppid`, the note and the parents, then the tree memory. A row too long is
  cut with `…`. Nothing in it is new data; it replaces the detail line.
- Short panes: the panel shows only when the frame keeps 6 rows (2 borders, the header,
  3 processes). Without it, the detail line moves into the frame's bottom border
  (`╰─ pid 27831 · up 2d04h · 0 children · ppid 27790 · user someone ─╯`). Below 30
  columns, or when the frame does not fit, the list is bare as before, with the view
  rule and the detail line.
- zmon starts with a flat list of every process, sorted by memory, highest first, with
  the top row selected. The header marks the sort column: `MEM ↓`, `CPU ↓`, `WAIT ↓`, or
  `DISK ↓`. Unknown values (`-`, and `·` for WAIT and DISK) sort last; equal values are in PID order, so rows do not swap at random.
- `t` switches to the tree and back. The selection stays on the same process: in the
  tree, its ancestors expand so it is visible. Everything else in the tree starts
  collapsed. `▸` marks a collapsed process with children, `▾` an expanded one.
- In the tree, the sort orders siblings only: a child always stays under its parent.
- Tree memory: in the tree, the MEM column is `TREE MEM` (`TREE` below 40 columns):
  the process plus all its live descendants by parentage, collapsed ones included,
  each process counted once. It is labeled like a group total: the footprint sum, `≥`
  before it when some members have no footprint (RSS-only or unread), `R 1.8G` (RSS sum)
  when no member has a footprint, `-` when none has a reading. RSS is never added to a
  footprint. The MEM sort orders siblings by this tree value, so a small parent with
  large helpers ranks by their total. `t` reranks at once in the MEM sort, since the
  list and the tree rank by different values; the 5 s cadence then continues. The list
  keeps memory per process; search groups stay by exact name.
- The tree detail line adds, after the uptime, `self 120M · desc 2.3G · tree 2.4G` (the
  process, its descendants, both; `desc none` for a leaf; `self -` when unknown), then
  `RSS 5.7G of 319 via ps, not added` when the tree mixes footprint and RSS, and
  `1 of 839 unread` when some members have no reading. A narrow pane cuts it from the
  right; the `TREE MEM` cell stays.
- Totals are rebuilt each second from the snapshot: one sort by start time and one pass
  (each process is added into its parent after its own subtree is complete), so the cost
  is linear in the number of processes. An exit, PID reuse, or reparent (an orphan
  moving to `launchd`) changes the totals at the next refresh.
- Values refresh every second; the order is reranked only every 5 s, so rows do not
  jump each second. No averaging: a rerank uses that second's values. Between reranks,
  each process keeps the place it was ranked at (a process that started since is placed
  by its value when first seen). Exited processes leave at once and new ones show at
  once. In the tree, the same applies to siblings.
- `w` and `d` also move the selection to the first row, so the process that waits or
  uses the disk most is in view; `m` and `c` keep the selection on its process.
- `m`, `c`, `w`, and `d` rerank at once, also when that sort is already active; the next
  automatic rerank is 5 s later.
- Row navigation (`up`/`down`, `j`/`k`, `pgup`/`pgdn`, `g`/`G`, `home`/`end`, and in
  the tree `h`/`l`, arrows, `enter`, `space`) holds the automatic rerank until 5 s after
  the last of these keys. Search `enter` counts as navigation too.
- Through every rerank the selection stays on its process, and keeps its screen row
  where it can.
- Search `enter` selects the process in the current view: in the list it moves to its
  row; in the tree its ancestors expand.
- Rows: a 1-column gutter, the name, PID and USER, CPU%, WAIT, DISK, MEM, a memory bar,
  UP:

  ```
   PROCESS                            PID USER      CPU%   WAIT   DISK  MEM ↓                 UP
  ▌Brave Origin Helper (Aperitif R   1005 someone     14    6ms          1.2G ████████████    3h
   OrbStack Helper                   1139 someone    0.4   28ms    37M   676M ██████▌         3h
   WindowServer                       408 _windows    47      ·      · R 230M ██▎             6d
  ```

- Selection: a quiet band (256-color gray 237) across the row, bold text, and a blue
  `▌` in the gutter (`>` without UTF-8). Without 256 colors there is no band; with
  `NO_COLOR` no color at all; the gutter mark and bold still show the row.
- CPU: colored only when a process works (green, yellow at 50%, red at 75%). A measured
  idle `0.0` is faint gray (256-color 240; dim without 256 colors); an unknown `-` is
  dim, so the two stay apart.
- Memory bar: the row's MEM over the largest MEM on screen, in eighths (12 cells from 90
  columns, else 8). Footprint in a muted blue (brighter on the selected row), RSS from
  the ps fallback in dim gray, so the two measures are not read as one; the `R` before
  an RSS value is dim. In the tree the bar is the tree memory (footprint, or RSS when no
  member has a footprint; a `≥` partial total still gets its bar), and `kernel_task`
  and `launchd` get none, so the scale stays useful. Bars come after the numbers: they
  are left out first when the pane narrows (below about 76 columns with WAIT and DISK,
  about 60 without), before PID and USER.
- PID and USER (the effective owner; names looked up once per UID with `getpwuid_r`,
  the number when there is no name; cut to 8 characters, other users dimmed) follow the
  name, and WAIT and DISK follow CPU%. As the pane narrows, USER goes first (below
  about 66 columns in the list), then WAIT and DISK (below about 57), then PID (below
  about 30, or 33 in the frame). Both are in the Selected panel (or the
  detail line: `pid 1 · … · user root`) and in the inspector. The frame takes 3 columns
  (2 borders and a blank one at the right), so each step comes 3 columns sooner.
- Columns: CPU% (percent of one core, like `top`; can pass 100), WAIT (`4ms`, `709ms`,
  `1.2s`: time ready to run with no free core, per second; yellow from 100 ms, red from
  500 ms), DISK (disk MB read and written per second, `0.4M`, `36M`, `1141M`; yellow
  from 10, red from 100), MEM (physical footprint, as Activity Monitor's Memory
  column), UP (time since start). WAIT and DISK are empty when calm (below 0.5 ms or
  0.05 MB/s), `·` when macOS does not let you read that process (another user's or
  root's), and `-` before its second reading. Below 40 columns UP is dropped; the
  Selected panel or detail line still has it.
- The bottom line shows the selection: `pid · up · children · ppid · user`, plus `via ps: MEM
  is RSS, CPU over 5 s` for a process read by the ps fallback, or `metrics: no access`
  when CPU and memory cannot be read (`no access (ps failed)` when the last ps query
  failed).
- `-` means unknown, never zero. CPU is `-` until a process has two readings (about
  1 s natively, 5 s via ps). A measured idle process shows `0.0`.
- ps fallback: processes of other users (root daemons and the like, about 320 of 840 on
  this Mac) refuse the native read with `EPERM`. For them, zmon runs
  `/bin/ps -o pid=,rss=,time= -p <their PIDs>` every 5 s (no sudo, no permission
  change; `/bin/ps` is setuid root on macOS). Only numeric fields; no names or
  arguments.
  - CPU % = change in `time` (cumulative CPU, 10 ms steps) between two queries over the
    real time between them, held until the next query. `pcpu` is not used (a decaying
    average).
  - MEM is RSS, not footprint: the cell reads `R 232M`, and the detail line says so. RSS
    counts shared pages and no compressed memory, so it can differ a lot from footprint
    (WindowServer: RSS 230M, footprint near 3G). In MEM sort, `R` rows rank by RSS.
  - A process is matched by PID plus start time; a reused PID gets no value or CPU delta
    from the old one. A process that exits leaves at once; ps not listing it drops its
    value. PID 0 (`kernel_task`) is never asked for (ps does not list it): `-`.
  - A failed query (spawn error, timeout after 4 s, exit status other than 0, or output
    that does not parse) keeps the last values only until they are 12 s old; then `-`
    and `no access (ps failed)`. Exit 1 with no output means every asked PID exited.
  - One query at a time, never blocking the UI: its output is read from a non-blocking
    pipe in the main `poll()`, and `q` or a signal kills and reaps it. The child gets
    its own process group, default signals, `LC_ALL=C`, stdin and stderr on `/dev/null`,
    and no other fds. Model: `fallback/` (no OS calls); runner: `src/psquery.odin`.
- A process is its PID plus its start time. A reused PID is a new process: no CPU delta
  against the old one, and its expanded state does not carry over.
- Across refreshes the selection follows its process and keeps its screen row. If the
  process exits (or its PID is reused), in the tree the selection moves to the nearest
  ancestor that is still alive; in the list, to the process now on the same row. If it
  was reparented, its new ancestors expand.
- State is rebuilt from each snapshot: the previous CPU times and the expanded set only
  hold live processes. There is no per-process history.
- Sources: `sysctl(KERN_PROC_ALL)` for every process (PID, PPID, start time, 16-byte
  name). For the user's own processes, `proc_pidinfo(PROC_PIDTBSDINFO)` gives the
  32-byte name, and `proc_pid_rusage` the CPU time and footprint, only when its start
  time matches. A name that fills either field (16 or 31 characters) may be cut, so it
  is replaced by the executable's file name (`proc_pidpath`, also readable for other
  users' processes) when that starts with it: `Brave Origin Helper (Aperitif R` becomes
  `Brave Origin Helper (Aperitif Renderer)`. Names keep up to 64 bytes. The path is read
  once per process (PID and start time) and kept while it runs; a process renamed by
  its own code keeps its name. Zombies are left out. Model: `ptree/` (no OS calls); collector:
  `src/procs.odin`.
- Search covers every process in the current snapshot, collapsed branches included.
  Matches are grouped by exact name (`zdx` and `zdx-go` are two groups). A name with
  one match is a plain process row; a name with more is a group row, `▸ zsh ×6`, with
  the summed CPU and MEM of its processes. It starts collapsed; its processes are in
  PID order. Groups only gather search results; they do not change the tree.
- Order: exact PID, name prefix, name substring, PID prefix; then lowest PID. Typing a
  PID gives that process first. If other processes of the same name also match (by
  digits in the name), its group opens on that PID, so `/PID enter` always reveals it.
- Group totals: `-` when no process in the group has a reading, `≥` before the sum
  when only some do (a new process has no CPU until its second reading). MEM is the
  footprint sum; RSS from ps is never added to it. With no footprint in the group, MEM
  is the RSS sum, `R 40M`; with both, the detail line adds `RSS 40M of 2 via ps`. The
  detail line says how many were read, for example
  `3 zsh · CPU ≥1.2 · MEM 15M · read CPU 2/3 MEM 3/3`, or `no access`.
- A process row shows the PID, CPU, MEM, and UP (as wide as the pane allows); its
  detail line shows the ancestors, nearest first (`in login ‹ zmux ‹ launchd`), so
  duplicates can be told apart.
- The list refreshes every second. The highlight follows its process. If that process
  exits (or its PID is reused), the highlight moves to its group's row, and when the
  name has no matches left, to the row now at the same position. A group keeps its
  expanded state while its name has matches. Searching never changes the tree until
  `enter` on a process.
- Cost, 60 s at 100x30 on a Mac with about 840 processes: zmon itself about 1.0% of one
  core (1.1% in the tree view) and 4.4 MB max RSS (same as without the fallback); the ps queries add about
  1.0% (about 50 ms per query for 320 PIDs, every 5 s).

Demo fixture (same values as the Bubble Tea playground):

- 60 samples, `i = 0..59`. CPU % = `12 + (7*i) % 31`, plus 40 at `i = 40..44`; 0 at
  `i = 0` and 100 at `i = 42` (the line's endpoints). RAM MiB = `8192 + 24*i` of 16 GiB.
  Swap files: 2 GiB.
  Swap MiB: 0 below `i = 20`, `48*(i-19)` up to the 1200 peak at `i = 44`, then down
  by 40 per sample to 600; not read at `i = 30`.
- Processes, in order: worker 780 MiB +240, editor 620 +12, terminal 140 +0, helper 96 -16.

## Folder scan

- Counts regular file entries and sums their logical size (`st_size`) and their
  allocated size (`st_blocks` x 512; macOS counts blocks in 512-byte units) under the
  root, in total and per folder. A file with more than one hard link (`st_nlink` > 1) is
  allocated once: its links are kept (at most 100,000; past that its blocks are counted
  nowhere and the root says how many) and, when the scan ends, the file's blocks go to
  the link with the alphabetically first path, so the same folder gets them every scan;
  until then the panel says `hard-linked files added at the end`. Logical sizes count
  every link. The scan stays on the root's device (`fstat` on each folder): a folder
  where another volume is mounted is counted as a mount point and not read, like `du
  -x`. Per folder: each folder read gets a node with its own totals and those
  of everything under it, up to 200,000 folders. A worker adds what it read in a folder
  to the folder and its ancestors when the folder ends (and every 4,096 entries in a
  large one), so the per-folder totals cost a few atomic adds per folder, not per file.
  Past the limit a folder has no node: its sizes go to its nearest listed ancestor and
  show as `folders past the limit`. A node takes 192 bytes plus its name: one block of
  about 38 MB is reserved at the first scan (and one more at the first folder count, see
  Count one folder), and its pages are touched only as nodes are used. The Counted
  panel, and with `--scan` the `SCAN` line on
  Processes, show the state: `running`, `cancelling`, `complete`, or `cancelled
  (partial)` with the counts reached so far, the time, and unreadable entries.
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
- Runs only on `s`. The `SCAN` line is shown only with `--scan` or `--scan-root`.
- The UI redraws on each live sample, every 100 ms while a scan runs, and at once when
  the scan ends.
- Test hook: `ZMON_SCAN_DELAY_MS=N` sleeps N ms per entry, so a scan can be interrupted.

## Layout

- The top band: see Layouts.
- Below 40 columns the list and the tree drop UP. Below 60 it indents 1 column per level, not 2.
- Memory bars from about 76 columns (12 cells from 90); see Processes.
- Below 34 columns the demo table uses short headers (`MiB`, `1h Δ`) and drops units.
- Below 20x3 the screen shows `WxH: too small`.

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

`ptree` tests: tree shape, unknown versus measured-zero CPU, selection kept when rows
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
CPU, the 5 s hold on tree values, and a 100,000-process chain summed in one pass. Sort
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
by its gutter mark), `c` giving `CPU ↓` with a non-increasing CPU column at once and
no scan, and with a CPU burner (`yes`) started then (new, so placed by its first value
at the bottom): the order held over 2 refreshes with the burner not on top, `j` every
1.2 s holding the rerank past 5 s, the selection kept through the rerank, the burner
first (by `g`) 6.5 s after the last `j`, `c` again
reranking at once (the in-order checks capture before the next refresh, retried up to 5
times), `w` and `d` giving `WAIT ↓` and `DISK ↓` with that column non-increasing and
`·` last, and with a disposable writer (fsync'd writes to a file under the test's
folder) `d` putting it on the first row, `/PID enter`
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

ps fallback, with a fake ps (`ZMON_PS_BIN`, a shell script that logs each call): the
query arguments and `LC_ALL=C`, denied PIDs only (1 in; 0 and zmon out), RSS at the
first query and CPU `-` until the second, the second query about 5 s later, CPU equal
to the CPU time change over the real interval, bad output keeping values and then `-`
with `ps failed` after 12 s, a slow ps killed after 4 s while the UI answers keys, no
two queries at once, `q` during a query exiting and killing it, exit 2 as a failure,
and an unreadable group as `-`. With the real `/bin/ps`: launchd (root) getting CPU and
RSS within 2 queries, its RSS within 10% of `/bin/ps`, WindowServer via ps, zmon itself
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
`yes` processes (E at least 95%, red). MEM and DISK free colors, in ANSI captures at 140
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
worker gone when idle, `esc` from a files read, and `q` during a read exiting at once.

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
to test another build. Test hooks: `ZMON_PS_BIN=/abs/path` runs that program instead of
`/bin/ps`; `ZMON_INSPECT_DELAY_MS=N` makes each inspector read wait N ms.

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

- Inspector limits: the live values (cpu, mem, up) and the snapshot values next to
  them have different ages; the title's age is the snapshot's. Wide characters
  (for example CJK) in a value can misalign a row. A read that stalls holds the one
  worker, so later reads wait behind
  it until it returns (the UI stays usable, and the title says it is waiting). Thread
  names, per-thread CPU, and the files and sockets of another user's processes are not
  shown. A socket's traffic is not shown: open is not in use there either. The
  wildcard (`all interfaces`) case is tested with synthetic data only, so the tests never
  listen beyond loopback.
- Disk limits: `statfs` and `getattrlist` run on the UI thread, at start, every 5 s, and
  when Disk opens; on a local volume they return at once, but a hung network mount
  would stall the screen. Purgeable space and the other APFS volumes' use are not read.
  Allocated is per file (`st_blocks`): APFS clones that share blocks each count in
  full, so a cloned tree can show far more than it uses, and allocated is not what
  deleting a folder would free; zmon does not estimate clone sharing. Hard links count
  once only within one scan (a link outside the root is not seen), and only up to
  100,000 hard-linked entries. A file whose `stat` fails counts as unreadable (its blocks
  are unknown, so its folder's sizes are lower bounds, `≥`), never as 0. Past 200,000
  folders in one count the rest are only counted in their nearest listed ancestor. A
  folder counted on its own updates only that folder: the folders beside it keep their
  older count (nothing tells whether they changed), the folders above mix the two dates
  (and say so), and the hard-link note there is an upper bound, since zmon keeps no file
  identities between counts. While a folder count runs, the view shows the last count
  (its rows do not grow live as a root count's do). The scan
  does not cross into other volumes mounted under the root (they are listed as mount
  points). The saved count is as old as it says; nothing checks whether the files
  changed since. A Files list keeps the largest 500 files and reads at most 500,000
  entries; it lists one folder's direct files only. A folder's identity is checked for
  Show in Finder only when the scan read it (or its parent's entry); an inode can be
  reused by a new entry, which the check cannot tell apart. Nothing is deleted or
  changed. The free-space checks compare with `df` taken a moment later, so they allow
  for other writers.
- End-process limits: macOS has no handle for a process, so a PID can be reused between
  the last check and the signal (a window of microseconds after a fresh `sysctl`
  reading). An app that is busy may take a while to answer its quit request; zmon waits
  up to 5 s for the helper and then offers force quit on the next `K`.
- Tree limits: names are 16 bytes for other users' processes (a sysctl limit), and
  search sees only those 16 bytes. Case folding is ASCII only. Names wider than one
  column per rune (for example CJK) can misalign the row. No kill. A process
  that starts and exits between two refreshes is never shown. `ctrl-c` quits zmon, also
  in the search prompt.

## Later ideas

Tabs (the scan can move to one), Git integration, cleanup actions. Not started.
