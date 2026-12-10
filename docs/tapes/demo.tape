# Regenerate from the repo root after ./build.sh:  vhs docs/tapes/demo.tape
# ZMON_DEMO_BIN_DIR picks another folder with a zmon binary (default: build/).
# The Disk part counts a synthetic folder under /tmp; the live process list is never shown.

Output "docs/assets/demo.gif"
Output "docs/assets/demo.mp4"

Set Shell bash
Set FontSize 20
Set Width 1600
Set Height 800
Set Padding 24
Set Theme "Dracula"
Set WindowBar Colorful
Set Margin 60
Set MarginFill "#5B4B8A"
Set BorderRadius 12
Set TypingSpeed 45ms

Hide
Type "unset NO_COLOR; export PS1='$ ' PATH=${ZMON_DEMO_BIN_DIR:-$PWD/build}:$PATH ZMON_CACHE_DIR=/tmp/zmon-demo-cache"
Enter
Type "rm -rf /tmp/zmon-demo /tmp/zmon-demo-cache; r=/tmp/zmon-demo; mkdir -p $r/photos/2025 $r/photos/2026 $r/videos $r/music $r/projects/app $r/projects/site $r/archive"
Enter
Type "f() { dd if=/dev/zero of=$1 bs=1m count=$2 2>/dev/null; }; f $r/videos/trip.mov 120; f $r/videos/talk.mp4 60; f $r/photos/2025/beach.jpg 24; f $r/photos/2026/park.jpg 18; f $r/music/album.flac 40"
Enter
Type "f $r/projects/app/build.bin 20; f $r/projects/site/assets.zip 12; f $r/archive/backup.tar 36; f $r/notes.txt 1; clear"
Enter
Sleep 2s
Show

Type "zmon --demo"
Sleep 500ms
Enter
Sleep 2.5s
Type "j"
Sleep 600ms
Type "j"
Sleep 1s
Type "v"
Sleep 2s
Type "v"
Sleep 1.5s
Type "q"
Sleep 300ms

Hide
Type "clear; zmon --scan-root /tmp/zmon-demo"
Enter
Sleep 2.5s
Type "2"
Sleep 1s
Show

Sleep 1.5s
Type "s"
Sleep 2.5s
Down
Sleep 800ms
Enter
Sleep 2.5s
Backspace
Sleep 1s
Up
Sleep 600ms
Enter
Sleep 1.5s
Enter
Sleep 3s

Hide
Type "q"
Sleep 300ms
