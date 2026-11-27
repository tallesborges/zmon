// Minimal bindings to Homebrew ncurses 6.6, wide-character build (libncursesw).
// Only the calls zmon uses. Constants match /opt/homebrew/opt/ncurses/include/ncursesw/curses.h.
package curses

import "core:c"

// Homebrew's ncurses is keg-only: build.sh passes -L$(brew --prefix ncurses)/lib.
// The macOS SDK has no libncursesw, so a build without that flag fails to link
// instead of silently using the system ncurses 5.7.
foreign import lib "system:ncursesw"

Window :: distinct rawptr

ERR :: -1

KEY_DOWN   :: 0o402
KEY_UP     :: 0o403
KEY_LEFT   :: 0o404
KEY_RIGHT  :: 0o405
KEY_HOME   :: 0o406
KEY_BACKSPACE :: 0o407
KEY_NPAGE  :: 0o522
KEY_PPAGE  :: 0o523
KEY_ENTER  :: 0o527
KEY_END    :: 0o550
KEY_RESIZE :: 0o632

A_REVERSE :: c.int(1 << 18)
A_DIM     :: c.int(1 << 20)
A_BOLD    :: c.int(1 << 21)

COLOR_RED     :: 1
COLOR_GREEN   :: 2
COLOR_YELLOW  :: 3
COLOR_BLUE    :: 4
COLOR_MAGENTA :: 5
COLOR_CYAN    :: 6

color_pair :: proc "contextless" (n: c.short) -> c.int {
	return c.int(n) << 8
}

@(default_calling_convention = "c")
foreign lib {
	initscr :: proc() -> Window ---
	endwin :: proc() -> c.int ---
	cbreak :: proc() -> c.int ---
	noecho :: proc() -> c.int ---
	keypad :: proc(win: Window, on: c.bool) -> c.int ---
	nodelay :: proc(win: Window, on: c.bool) -> c.int ---
	curs_set :: proc(visibility: c.int) -> c.int ---
	set_escdelay :: proc(ms: c.int) -> c.int ---
	has_colors :: proc() -> c.bool ---
	start_color :: proc() -> c.int ---
	use_default_colors :: proc() -> c.int ---
	init_pair :: proc(pair, fg, bg: c.short) -> c.int ---
	getmaxy :: proc(win: Window) -> c.int ---
	getmaxx :: proc(win: Window) -> c.int ---
	wgetch :: proc(win: Window) -> c.int ---
	werase :: proc(win: Window) -> c.int ---
	wrefresh :: proc(win: Window) -> c.int ---
	mvwaddstr :: proc(win: Window, y, x: c.int, s: cstring) -> c.int ---
	wattron :: proc(win: Window, attrs: c.int) -> c.int ---
	wattroff :: proc(win: Window, attrs: c.int) -> c.int ---
	curses_version :: proc() -> cstring ---
	@(link_name = "COLORS")
	COLORS: c.int // set by start_color
}
