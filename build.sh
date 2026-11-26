#!/bin/sh
# Build zmon against Homebrew ncurses (wide-character libncursesw).
set -eu
cd "$(dirname "$0")"
NCURSES="$(brew --prefix ncurses)"
mkdir -p build
odin build src -out:build/zmon -o:speed -vet -strict-style \
	-extra-linker-flags:"-L$NCURSES/lib" "$@"
