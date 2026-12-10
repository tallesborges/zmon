# How zmon works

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
- Wait and disk per process: `proc_pid_rusage(RUSAGE_INFO_V6)`, the same call that
  gives CPU time and memory. `WAIT` is the time per second the process was ready to
  run but had no core: the change in `ri_runnable_time` (which includes the time on a
  core) less the change in CPU time. Several threads can wait at once, so it can pass
  1 s. `DISK` is `ri_diskio_bytesread` plus `ri_diskio_byteswritten` per second, in MB
  (10^6 bytes); the Selected panel shows read and write apart. Each rate uses that process's own two reading times.
  macOS only answers for your own processes: another user's or root's (`mds_stores`,
  `WindowServer`, `kernel_task`) show `·`, and the ps fallback has no such values.
- P and E per process (Selected panel only): from the same `RUSAGE_INFO_V6` call,
  `ri_user_ptime + ri_system_ptime` is the part of the CPU time on P cores (mach time
  units, like `ri_user_time`); E is the rest. The panel shows the change since the last
  reading as a share of the process's CPU %. Same limits as wait and disk. Cost: v6
  replaced v4 at the same price (about 1.1 µs per call, ~1 ms per sweep of ~990
  processes, both versions, measured on an M2 Max, macOS 26.5) and adds one number per
  process. Checked with a busy loop: 99.6% on P at normal priority, 0% on P with
  `taskpolicy -b`.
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
  Count one folder in [Disk](usage.md#disk)), and its pages are touched only as nodes are used. The Counted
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

## Notes

- Scan limits: file counts and logical sizes count each hard link (like the Python
  check); allocated counts a hard-linked file once, like `du` (see Folder scan). The
  scan stays on the root's device and does not cross mount points, like `du -x`. A
  hung network filesystem can block a worker inside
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
- Tree limits: names are 16 bytes for other users' processes (a sysctl limit) unless
  the executable's file name starts with the cut name (see Sources in
  [Processes](usage.md#processes)); search sees only the name shown. Case folding is
  ASCII only. Names wider than one column per rune (for example CJK) can misalign the
  row. `K` ends one process at a time (see [End a process](usage.md#end-a-process)). A process
  that starts and exits between two refreshes is never shown. `ctrl-c` quits zmon, also
  in the search prompt.
