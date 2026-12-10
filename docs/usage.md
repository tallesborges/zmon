# zmon usage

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

Install or update, so `zmon` runs from any folder (from the root of a clone):

```sh
./install.sh   # -> ~/.local/bin/zmon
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
- Counted, from the scan (see [Folder scan](design.md#folder-scan)) or the saved count: the folder shown (the
  root at first; its path in the title, cut at the start so the current folder stays),
  one row per folder in it, with everything under it, ranked by allocated bytes, then:
  - allocated: `st_blocks` x 512 of each regular file, a file with several hard links
    once (see [Folder scan](design.md#folder-scan)). The bar is against the largest row's allocated.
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
  (in the CPU colors; `-` unknown) with its split between core types (`cpu 74% · P 53%
  E 21%`, each value in the CPU colors), `wait` (`704 ms/s`) and `disk` (`R 8.2 · W 0.2
  MB/s`), `·` for a process macOS does not let you read (`P/E ·` for the split) and `-` before its second
  reading, `mem` (bold blue footprint, `R 230M` RSS from the ps fallback with a dim R,
  `-` unknown), `up`, `user` (`(you)`), children, `ppid`; then a note when there is one
  (`via ps: MEM is RSS, CPU over 5 s`, `metrics: no access`, `stale: read failed`, and
  `wait, disk: no access (_mds_stores)` with the owner's name), its parents nearest
  first (`in zsh ‹ login ‹ …`, up to 4), and in the tree `self · desc · tree` with the
  same notes as the detail line. From 80 columns it takes 2 rows inside (when the first
  row does not fit, `user`, children, and `ppid` start the second, and the tree memory
  comes before the parents); narrower, 3 (4 in the tree): `cpu mem up wait disk`, `user
  · children · ppid`, the note and the parents, then the tree memory. A row too long is
  cut with `…`; narrower than 80, the P/E split ends the first row, so it is cut first.
  The P/E split shows only on a Mac with both core types and from 5% CPU (below that, a
  second holds a few scheduler slices and the split swings from 0 to 100%). It is the
  one value only the panel shows; the rest replaces the detail line.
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
  about 66 columns in the list), then WAIT and DISK (below about 57), then PID (below 34
  columns, so the bare list under 30 columns has none). Both are in the Selected panel (or the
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

## Layout

- The top band: see Layouts.
- Below 40 columns the list and the tree drop UP. Below 60 it indents 1 column per level, not 2.
- Memory bars from about 76 columns (12 cells from 90); see Processes.
- Below 34 columns the demo table uses short headers (`MiB`, `1h Δ`) and drops units.
- Below 20x3 the screen shows `WxH: too small`.
