# zmon

A one-screen system monitor for a terminal pane (made for a zmux split). Odin + Homebrew
ncurses (wide-character `libncursesw`). macOS only.

By default it shows live macOS CPU and memory charts and a live, read-only, searchable
process list (sorted by memory, highest first) that `t` turns into a process tree, with
no title line. `--demo` shows a fixed fixture with a flat process
table and a `DEMO DATA` label, used by the screen tests. A read-only, cancellable
folder-size scan is kept for later; it is hidden unless `--scan` or `--scan-root` is
given.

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
./build/zmon --layout tiles        # prototype top band: big numbers (also ticker, charts)
./build/zmon --scan                # also show the folder scan, root = current directory
./build/zmon --scan-root ~/Downloads   # scan another root (also --scan-root=PATH)
./build/zmon -version              # "zmon 0.1.0 (ncurses 6.6.20251230)"
```

Keys, both modes: `q` quit. With `--scan`/`--scan-root` only: `s` start or restart
the scan (ignored while one runs), `x` cancel it. Without them, `s` and `x` do nothing.
`NO_COLOR` disables colors.

Processes (live):

| Key | Action |
|-----|--------|
| `up`/`down`, `k`/`j` | select |
| `pgup`/`pgdn` | one page |
| `home`/`end`, `g`/`G` | first/last row |
| `m` | sort by memory, highest first (the default) |
| `c` | sort by CPU, highest first |
| `t` | switch between the list (the default) and the tree |
| `right`, `l` | tree: expand; on an expanded process, go to its first child |
| `left`, `h` | tree: collapse; on a collapsed process or a leaf, go to its parent |
| `enter`, `space` | tree: expand or collapse |
| `/` | search |
| `K` | end the selected process (see End a process) |
| `i` | inspect the selected process (see Inspector) |
| `v` | next top-band layout: charts, tiles, ticker (see Layouts) |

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
| CPU chart and readout | live: whole-system busy share, 1 s samples, 60 s window | fixture |
| MEM chart and readout | live: "Memory Used" as % of `hw.memsize`, GiB, swap history | fixture, % of a 16 GiB total |
| Process tree | live, refreshed every 1 s | not shown (flat fixture table instead) |
| Folder scan | hidden; `--scan` shows it | hidden; `--scan` shows it |

- CPU: `host_statistics(HOST_CPU_LOAD_INFO)`. The share of non-idle ticks between two
  readings, so the first value appears after 1 s.
- Memory used, as Activity Monitor counts it: (anonymous - purgeable + wired +
  compressor pages) x page size, from `host_statistics64(HOST_VM_INFO64)`. File cache
  does not count. The readout is `MEM 71%  22.6 of 32 GiB  +0.1 GiB in window`; the
  chart plots the percent on a fixed 0-100% scale, like CPU.
- Swap: system-wide swap in use from `sysctl vm.swapusage`, read in process with each
  RAM sample (no child command). `swap 0` means none in use, `swap -` that it could not
  be read. Swap is disk, so it is not part of the RAM percent and has no percent of its
  own. `peak` is the highest swap in the 60 s window.
- Plots are braille dots. A cell is 2 dot columns by 4 dot rows, so a plot w cells
  wide and h rows tall has 2*w dot columns over the 60 s window and h*4 levels. The
  window always spans the full width (a sample covers 1 or more dot columns; in a plot
  narrower than 30 cells a dot column is the max of its samples, so a spike stays
  visible). The newest sample is at the right edge; before 60 s of history, the left
  part is empty. Values fill from the bottom; a value above 0 shows at least one dot.
  A cell with a sample that could not be read shows a dim `?`.
- 100% rule: CPU and MEM have a dim `──── 100%` line above the plot, over the whole
  width, also before the history fills it. The dots use the rows below it, so a value at
  100% fills the top dot row and the rule stays visible. Shown when a chart has at least
  3 rows. When the plot has an even number of rows (4 or more), a dim `┈┈┈` in the
  empty cells of the row just above the middle marks 50%.
- Swap lane: under the RAM dots, a label row `swap 1.0 GiB  peak 1.0 GiB ┈┈┈ 2G` and 1
  row of swap dots (2 when the chart has 7 rows or more), in the same dot columns as
  the RAM samples of the same second. The scale is 0 to the right label, in whole GiB:
  the size of the swap files now (`vm.swapusage` total), or the window peak if higher,
  at least 1 GiB. It is a scale for the dots, not a percent. No swap in use leaves the
  lane empty, with `swap 0` in the label. Shown when the MEM chart is at least 30
  columns wide and 5 rows tall; otherwise swap is in the MEM readout.
- Narrow panes: the MEM readout parts come in this order, each one whole or not at
  all: percent, GiB used of total, swap with its peak (else swap alone; only when there
  is no swap lane), change in the window.
- Colors: CPU dots and readout are green, yellow at 50% or more, red at 75% or more
  (each cell by its higher value). RAM is blue, swap magenta. List CPU cells use the
  same colors.
- Without a UTF-8 locale (rare: zmon tries `C.UTF-8` and `en_US.UTF-8` first), a cell
  prints `.`, `:`, or `#` by how many of its dots are set.

## Layouts (prototype)

The top band has three layouts. `charts` (the braille charts above) is the default;
`tiles` and `ticker` are prototypes to try on real data. `--layout tiles`,
`--layout ticker` (or `--layout=NAME`) start with one; `v` moves to the next (charts,
tiles, ticker, charts) at any time in the list, tree, or `--demo`, and the footer says
which one for 3 s. Nothing else changes: the histories, selection, sort, search, the
inspector, and `K` stay as they are. `v` is query text in search and does nothing in the
inspector. The choice is not saved; a new zmon starts with `charts` unless the flag says
otherwise.

- tiles: three tiles, CPU, MEM, swap, each with a large number (a 3x5 dot font in half
  blocks, 3 rows), its context (`peak 81%`, `9.4 of 16G` and `+1.4G/60s`, `peak 1.2G`
  and `of 2G`, or `none in 60 s`), and one row under it: the CPU history as a braille
  line (0-100%, colored like the CPU chart), the MEM share as a meter whose end is 100%,
  and the swap history on the same GiB scale as the swap lane. 5 rows. Below 54
  columns the tiles stack, 3 rows each (9 rows), with the number on the left.
- ticker: everything on one line, like a status bar: `CPU 22% ⣀⣄⣶ pk 81% │ MEM 59%
  ███··· 9.4/16G │ swap 600M ⣀⣤`. Two rows below 96 columns, three below 50.
- The lines and meters sit on a gray track (xterm-256 color 236) when the terminal has
  256 colors; otherwise the meter's empty part is dim dots. Unknown values are `-`.
- If the pane is too short for tiles (the list keeps at least 5 rows), the ticker is
  used; if it is too short for the ticker, the band is left out.

## Inspector

`i` in the live list or tree shows one process in place of the list. Layout (B1):

```
zqx-insp  pid 64956                                                       snapshot 3s ago
   cwd  ~/projects/example                 cpu  0.4%     threads  3  0 running
parent  bash  pid 64930                    mem  312M     cputime  0.30 s
  user  someone (you)                       up  2d 04h
── Details ─ f Files 5 ─ n Network 0 ──────────────────────────────────────────────────
COMMAND  6 args, as typed
  0 zqx-insp  (the path below)
  ...
```

- Title: the name (bold), its PID, and on the right the snapshot's age (`snapshot 3s
  ago`; `3s ago` below 72 columns), `reading 1s...`, or `waiting for an earlier read`;
  `exited ·` first when the process has left the list.
- Header, 3 rows in fixed columns, labels dim and right-aligned, values bright: `cwd`
  (or `app` when the path is in an app bundle, the outermost `.app`), `parent` with its
  PID, `user` (`(you)` for yours); `cpu`, `mem`, `up`, which are live from the process
  list each second (CPU in the CPU chart's color, memory in the MEM chart's blue; `R`
  before RSS from the ps fallback, as in the list); and from 80 columns the snapshot's
  `threads` and `cputime` (`via ps` when it comes from the ps fallback). A value too long
  for its column ends with `…`. Below 80 columns threads and CPU time are only in
  Details.
- Tab row, on every view: the current one in reverse video, the others with their key
  in cyan (`esc` for Details, `f`, `n`), Files and Network with their counts once read.
- Details: `COMMAND` with the argument count, one argument per row (argument 0 as the
  executable's name when it is the path), a long argument cut with `…` and its length
  (`1504 ch`); `PATH`, wrapped at `/`, spaces, and commas; `CWD`; `THREADS` and how many
  are running; `CPU TIME` with user and system. `~` stands for your home folder.
- Files: a bar of the descriptor kinds (files blue, sockets cyan, pipes magenta, other
  dim) and its legend, the `disk I/O` line, then `FD MODE TYPE NAME` rows; a name too
  long for the row keeps its start and end with `…` between (`w` shows it in full); a
  path in an app bundle starts at the app's name.
- Network: counts (`2 listening   4 connected   1 UDP   2 unix, not listed`), then a
  table `PROTO FD STATE LOCAL REMOTE / SCOPE` (no FD column below 72 columns):
  listeners first, then TCP connections, then UDP. `ESTABLISHED` green, `LISTEN` cyan,
  other TCP states yellow; `all interfaces` yellow, `loopback only` dim.
- `↓ N more` at the bottom right when the view goes on.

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
- Open is not in use: a file can be open and idle. The `disk I/O` line is the whole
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
- Widths: checked at 104, 72, and 52 columns. Below 9 rows the header is left out; the
  title and tab row stay.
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

- zmon starts with a flat list of every process, sorted by memory, highest first, with
  the top row selected. The header marks the sort column: `MEM ↓` or `CPU ↓`. Unknown
  values (`-`) sort last; equal values are in PID order, so rows do not swap at random.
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
- `m` and `c` rerank at once, also when that sort is already active; the next
  automatic rerank is 5 s later.
- Row navigation (`up`/`down`, `j`/`k`, `pgup`/`pgdn`, `g`/`G`, `home`/`end`, and in
  the tree `h`/`l`, arrows, `enter`, `space`) holds the automatic rerank until 5 s after
  the last of these keys. Search `enter` counts as navigation too.
- Through every rerank the selection stays on its process, and keeps its screen row
  where it can.
- Search `enter` selects the process in the current view: in the list it moves to its
  row; in the tree its ancestors expand.
- PID and USER (the effective owner; names looked up once per UID with `getpwuid_r`,
  the number when there is no name; cut to 8 characters, other users dimmed) follow the
  name. As the pane narrows, USER goes first (below about 60 columns in the list), then
  PID (below about 30). Both are on the detail line (`pid 1 · … · user root`) and in the
  inspector.
- Columns: CPU% (percent of one core, like `top`; can pass 100), MEM (physical
  footprint, as Activity Monitor's Memory column), UP (time since start). Below 40
  columns UP is dropped; the detail line still has it.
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
  time matches. Zombies are left out. Model: `ptree/` (no OS calls); collector:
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
  `i = 0` and 100 at `i = 42` (the chart endpoints). RAM MiB = `8192 + 24*i` of 16 GiB.
  Swap files: 2 GiB.
  Swap MiB: 0 below `i = 20`, `48*(i-19)` up to the 1200 peak at `i = 44`, then down
  by 40 per sample to 600; not read at `i = 30`.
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
- Shown only with `--scan` or `--scan-root`; otherwise the root is not even resolved.
- The UI redraws on each live sample, every 100 ms while a scan runs, and at once when
  the scan ends.
- Test hook: `ZMON_SCAN_DELAY_MS=N` sleeps N ms per entry, so a scan can be interrupted.

## Layout

- 80 columns or more: CPU and MEM charts side by side. Below 80: stacked.
- With `--layout tiles` or `ticker`, see Layouts; the rest of this list is about charts.
- Charts are at most 8 rows. Live: they get at most a third of the body; the tree gets
  the rest. Demo: they get the rows left after the full process table.
- With room for one line each, the charts collapse to the readout line only
  (`CPU 22%  peak 81%`).
- Below 40 columns the list and the tree drop UP. Below 60 it indents 1 column per level, not 2.
- Below 34 columns the demo table uses short headers (`MiB`, `1h Δ`) and drops units.
- Below 20x3 the screen shows `WxH: too small`.

## Test

```sh
odin test ptree -vet -strict-style       # tree model, synthetic snapshots
odin test fallback -vet -strict-style    # ps fallback: parse, CPU delta, staleness
odin test endproc -vet -strict-style     # end-process checks
odin test inspect -vet -strict-style     # inspector: args parsing, text cleaning, caps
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
and that the curses symbols bind to Homebrew `libncursesw` 6.6. On the live screen: CPU
on row 0 (no title line), no demo data, no scan row, `s` starts no hidden scan thread,
CPU in 0..100, MEM total equal to `hw.memsize`, MEM used within 1 GiB of an independent
`vm_stat` reading, MEM % equal to used / total and within 3 points of `vm_stat`, the
MEM chart's fixed 100% scale and its newest dot column height for that percent, braille
and no block bars, swap in the lane label equal to `sysctl vm.swapusage` and not in the
readout, the lane scale equal to the swap file size in whole GiB, the swap dots in the
same columns as the RAM dots, the plot growing from the right, the stacked layout, and
the narrow MEM readout (swap kept at 40 columns, dropped whole at 30, percent only at
22), and the 100% rule over both plots at full width with only a few samples. Chart
cells, on `--demo` at 79 columns (158 dot columns over 60 samples), against a reference
renderer in the test: every CPU, RAM, and swap cell (including the 50% guide, a zero
swap as empty, and the missing swap sample as `?`), 100% filling the top dot row right
under the rule and only there, 0% as empty dot columns, the swap label (`600 MiB`, peak
`1.2 GiB`, scale `2G` from the fixture's 2 GiB swap files), the readout without swap, the
100% cells red and the low cells green in an ANSI capture, and resize to 60x22 (every
RAM and swap cell), 26x40 (rule, no lane, every RAM cell), 40x12 (one dot row per
chart, no rule, swap in the readout), and 100x30. Sort and view, with
the test shell's `/bin/sleep` child: the start screen is a flat list with `MEM ↓`, its
MEM column non-increasing with `-` last right after `m`, the top row selected (checked
by its reverse video), `c` giving `CPU ↓` with a non-increasing CPU column at once and
no scan, and with a CPU burner (`yes`) started then (new, so placed by its first value
at the bottom): the order held over 2 refreshes with the burner not on top, `j` every
1.2 s holding the rerank past 5 s, the selection kept through the rerank, the burner
first (by `g`) 6.5 s after the last `j`, `c` again
reranking at once (the in-order checks capture before the next refresh, retried up to 5
times), `/PID enter`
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
zeroing, and the layout text helpers (cut, middle cut, `~`, app names, soft wrap, the
kind bar's cells).

`inspect` tests: arguments parsed without the environment that follows them, 64-argument
and short-buffer cases, bad buffers, text cleaning (escape sequences, C1, bidirectional
controls, invalid UTF-8, never splitting a character), line and byte caps, zeroed text
on reset, reuse after destroy, the identity check (same, exited, zombie, reused), wrapping,
modes, fd types, and the CPU time format.

Inspector and columns, in `pty_zmon.py`, only on disposable processes for the details
and files (a tiny C program run with synthetic arguments, a secret environment variable,
a known working directory, 2 idle threads, about 0.3 s of CPU, a file open `rw` and one
open `w`; one with no open files; one with 1,100; one with 83 arguments). Details: the
title (name, PID, snapshot age), each argument (spaces kept, an escape sequence shown as
`?` and not reaching the terminal, a 1,504-character one cut with `1504 ch`, and in full
with `w`), the argument count, PATH, CWD, THREADS 3, CPU TIME matching `ps`, the
header's identity, live, and snapshot columns, and in an ANSI capture: dim labels,
bright values, the CPU value bold in a chart color, memory bold blue, the current tab in
reverse video, and the other tabs' keys cyan; the environment not shown, the list keys
doing nothing. Files: the known file `rw`, the tab count, the kind bar and legend, the
disk I/O line, `r` after the fixture closes a file and opens another, the 4 MiB write,
`esc` back to Details and to the list with the same selection, `no open files`, the
1,024 cap with `↓ N more`, the argument cap, an exit while open (`exited`, live values
`-`) and `r`/`f` after it, another user's process (denied COMMAND, CWD, files, threads;
CPU time via ps; header `threads -` and `cputime … via ps`; its screens are not saved),
and `i` as search text. Widths: at 104, 72, and 52 columns (each checked only once the
screen is drawn at that width), the header columns (identity at 0, live at 42 or 38,
snapshot at 56 only from 80), values 2 after their labels and cut with `…`, the title's
age form, the tab row, the arguments, PATH in full, the bar and middle-cut file names,
and an empty network view. Columns: PID and USER on every visible row matching `ps`,
`root` for launchd, the WindowServer user, and which columns remain at 100, 60, 40, 30,
and 24 columns and in the tree at 60.

Network, on a disposable process with loopback sockets only (TCP listeners on 127.0.0.1
and `[::1]`, a client connected to the first and the accepted side, a UDP socket bound
with no peer, a UDP socket connected to it, and a unix socket pair): the tab count and
summary, each row against the ports the fixture reports, the order, ESTABLISHED green
and LISTEN cyan, `r` after the fixture closes its connections (they and the connected
UDP gone, listeners kept), `esc` to Details, a process with no IP sockets, another
user's process denied (not `no sockets`), and the 52-column table without the FD
column. Slow reads, with
`ZMON_INSPECT_DELAY_MS=2500` (a test hook that makes each read wait): `reading` at once,
`esc` and navigation during the read, one worker thread, a new read waiting, refreshes
not adding threads, the stale first read dropped and the second process shown, the
worker gone when idle, `esc` from a files read, and `q` during a read exiting at once.

Layouts, in `pty_zmon.py`: on `--demo` at 100 columns, the 3 tiles and separators,
titles and context, the big numbers decoded with a copy of the font (`22%`, `59%`,
`600M`), the second context, every CPU and swap line cell against the reference
renderer and the MEM meter; `v` through ticker, charts, and tiles with the footer note
and the selection kept, and the note ending after 3 s; the stacked tiles at 40 columns;
the ticker at 100, 70, and 40 columns (1, 2, 3 rows). Live: the tile numbers against
`vm_stat` and `vm.swapusage`, `v` keeping the selected process, the `v layout` hint, `v`
as search text, `v` doing nothing in the inspector, the ticker fallback at 10 rows, and
an unknown `--layout` exiting 2.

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

- Inspector limits: the header's live values (cpu, mem, up) and the snapshot values
  below them have different ages; the title's age is the snapshot's. Wide characters
  (for example CJK) in a value can misalign a row. A read that stalls holds the one
  worker, so later reads wait behind
  it until it returns (the UI stays usable, and the title says it is waiting). Thread
  names, per-thread CPU, and the files and sockets of another user's processes are not
  shown. A socket's traffic is not shown: open is not in use there either. The
  wildcard (`all interfaces`) case is tested with synthetic data only, so the tests never
  listen beyond loopback.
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
