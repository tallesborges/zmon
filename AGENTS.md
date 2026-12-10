# zmon

Terminal system monitor for a zmux pane on macOS, in Odin with Homebrew ncurses. See `README.md`, `docs/usage.md`, `docs/design.md`, and `docs/development.md`.

## Build and install

- `./build.sh` builds `build/zmon`. `./install.sh` builds and installs `~/.local/bin/zmon`.
- The user runs the installed zmon. Never stop or restart it. To stop test processes, use their PIDs, not `pkill zmon`.

## Verify a change

1. `odin test <package> -vet -strict-style` for each package you touched (`ptree`, `fallback`, `endproc`, `inspect`, `disk`, `level`).
2. `taskpolicy -a uv run tests/pty_zmon.py` once: the default groups, about 1.5 minutes. Add the area groups that match your change by name: `ps_fake_checks ps_real_checks` (ps fallback), `end_checks` (ending a process), `slow_checks` (slow inspector reads), `pe_checks` (P/E split). `--all` runs everything. Run `tests/pty_scan.py` when you change the scan.
3. If a check fails, rerun only its group: the run prints `== <group>` before each group, and `uv run tests/pty_zmon.py <group> ...` runs only those groups. Run it on your build and on `main` (`ZMON_BIN=<path>` tests another build). Never rerun the whole suite to prove that a failure is random.

The user's Mac is often busy (load average 20 to 40). What the screen tests check, and how to write checks that hold under that load: `docs/development.md`.

## Limits

- The repo is public (`tallesborges/zmon`): no real names, paths, or process names in tests, fixtures, or images.
- The README stays under 400 words; detail goes to `docs/` (see the `readme-writing` skill).
- No sudo, in zmon and in its tests.
