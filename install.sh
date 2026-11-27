#!/bin/sh
# Build zmon and install it as $ZMON_INSTALL_DIR/zmon (default ~/.local/bin/zmon).
# No sudo, no shell config changes. The build runs first; the installed copy is replaced
# only after it succeeds, by an atomic rename, so a running zmon keeps working.
set -eu
cd "$(dirname "$0")"
dir="${ZMON_INSTALL_DIR:-$HOME/.local/bin}"
dest="$dir/zmon"

./build.sh
build/zmon -version >/dev/null

mkdir -p "$dir"
tmp="$(mktemp "$dir/.zmon.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cp build/zmon "$tmp"
chmod 755 "$tmp"
mv -f "$tmp" "$dest"
trap - EXIT

echo "installed $dest: $("$dest" -version)"
case ":$PATH:" in
*":$dir:"*) ;;
*) echo "note: $dir is not on PATH; add it to run zmon by name" ;;
esac
