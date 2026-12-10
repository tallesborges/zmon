# zmon

![zmon](docs/assets/hero.png)

A one-screen system monitor for a terminal pane on macOS. zmon shows CPU, memory, swap, and disk at a glance, a live process list, and where your disk space went. It is small and fast, made to sit in a split next to your work.

![zmon demo](docs/assets/demo.gif)

> Early stage: expect changes. zmon never uses sudo. It ends a process only after you confirm, and it never deletes your files.

## Quickstart

Needs macOS, [Odin](https://odin-lang.org), and Homebrew `ncurses`.

```sh
brew install ncurses
git clone https://github.com/tallesborges/zmon.git
cd zmon
./install.sh        # builds and installs ~/.local/bin/zmon
zmon                # live view
zmon --demo         # fixed sample data
```

## Features

- **System band**: CPU with E-core and P-core shares, memory colored by memory pressure, swap, free disk colored by free space, and disk activity, with 60 s history.
- **Processes**: sort by memory, CPU, wait, or disk I/O. Switch to a tree with total memory per branch. Search by name or PID.
- **Inspector**: one process's arguments, open files, and network sockets, read only when you ask.
- **Safe end**: quit an app or send SIGTERM, with force quit only as a second step. System processes and zmon's own session are refused.
- **Disk view**: count folder sizes on demand, drill down, show a folder or file in Finder. Counts are saved, so they show at once next time.

## Keys

| Key | Action |
| --- | --- |
| `1` / `2` | Processes / Disk |
| `m` `c` `w` `d` | Sort by memory, CPU, wait, disk |
| `t` | List or tree |
| `/` | Search |
| `i` | Inspect |
| `K` | End the selected process |

`q` quits. `NO_COLOR` turns colors off.

## Docs

- [Usage](docs/usage.md): install, flags, every view and key, and screen sizes.
- [How it works](docs/design.md): data sources, what each number means, and limits.
- [Development](docs/development.md): tests, screen checks, and later ideas.

## License

MIT. See [LICENSE](LICENSE).
