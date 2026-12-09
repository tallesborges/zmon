package inspect

import "core:testing"

@(test)
test_cut_mid :: proc(tt: ^testing.T) {
	testing.expect_value(tt, cut("abcdef", 6), "abcdef")
	testing.expect_value(tt, cut("abcdef", 4), "abc…")
	testing.expect_value(tt, cut("éééé", 3), "éé…") // runes, not bytes
	testing.expect_value(tt, cut("abc", 1), "…")
	testing.expect_value(tt, cut("abc", 0), "")
	testing.expect_value(tt, mid("/a/b/c/file.txt", 9), "/a/b….txt")
	testing.expect_value(tt, mid("/short", 10), "/short")
	testing.expect_value(tt, runes(mid("0123456789", 5)), 5)
}

@(test)
test_paths :: proc(tt: ^testing.T) {
	home := "/Users/someone"
	testing.expect_value(tt, tilde("/Users/someone/projects/x", home), "~/projects/x")
	testing.expect_value(tt, tilde("/Users/someone", home), "~")
	testing.expect_value(tt, tilde("/Users/someone2/x", home), "/Users/someone2/x") // a prefix, not the folder
	testing.expect_value(tt, tilde("/tmp/x", ""), "/tmp/x")
	app := "/Applications/Example.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
	testing.expect_value(tt, app_of(app), "Example.app") // the outermost
	testing.expect_value(tt, from_app(app), "Example.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper")
	testing.expect_value(tt, app_of("/opt/bin/tool"), "")
	testing.expect_value(tt, base_name("/opt/bin/tool"), "tool")
	testing.expect_value(tt, base_name("tool"), "tool")
}

@(test)
test_wrap_soft :: proc(tt: ^testing.T) {
	out := make([dynamic]string, context.temp_allocator)
	wrap_soft("/Applications/Example Browser.app/Contents/MacOS/x", 20, &out)
	testing.expect_value(tt, len(out), 3)
	testing.expect_value(tt, out[0], "/Applications/") // breaks after "/"
	testing.expect_value(tt, out[1], "Example Browser.app/")
	clear(&out)
	wrap_soft("AAAAAAAAAAAAAAAAAAAAAAAAA", 10, &out) // no break point: hard
	testing.expect_value(tt, len(out), 3)
	testing.expect_value(tt, out[0], "AAAAAAAAAA")
	for l in out {
		testing.expect(tt, runes(l) <= 10)
	}
	clear(&out)
	wrap_soft(": zqx-abcdef /zqx/dir/file.txt", 18, &out, " ") // spaces only: a path stays whole
	testing.expect_value(tt, len(out), 2)
	testing.expect_value(tt, out[0], ": zqx-abcdef ")
	testing.expect_value(tt, out[1], "/zqx/dir/file.txt")
}

@(test)
test_shell_script :: proc(tt: ^testing.T) {
	Case :: struct {
		args:          []string,
		exe:           string,
		flag, script:  int,
		ok:            bool,
	}
	cases := []Case {
		{{"/bin/sh", "-c", ": zqx-a; : zqx-b"}, "/bin/bash", 1, 2, true},
		{{"bash", "-lc", ": zqx-a", "zqx-name", "zqx-arg"}, "", 1, 2, true},
		{{"-zsh", "-c", ": zqx-a"}, "", 1, 2, true}, // a login shell's argv[0]
		{{"bash", "--norc", "-o", "pipefail", "-c", ": zqx-a"}, "", 4, 5, true},
		{{"sh", "-c", "--", ": zqx-a"}, "", 1, 3, true},
		{{"zqx-alias", "-c", ": zqx-a"}, "/bin/zsh", 1, 2, true}, // renamed: the executable says shell
		{{"sh", "zqx-script.sh"}, "", 0, 0, false}, // a script file
		{{"sh", "-e"}, "", 0, 0, false},
		{{"sh", "-c"}, "", 0, 0, false}, // no script
		{{"zqx-tool", "-c", ": zqx-a"}, "/opt/zqx-tool", 0, 0, false}, // not a shell
		{{}, "/bin/sh", 0, 0, false},
	}
	for c, n in cases {
		flag, script, ok := shell_script(c.args, c.exe)
		testing.expectf(tt, ok == c.ok && (!ok || (flag == c.flag && script == c.script)), "case %d: %v %d %d", n, ok, flag, script)
	}
}

@(test)
test_kind_cells :: proc(tt: ^testing.T) {
	fds := [?]Fd_Row{{kind = 1}, {kind = 1}, {kind = 1}, {kind = 2}, {kind = 6}, {kind = 5}}
	k := kind_counts(fds[:])
	testing.expect_value(tt, k, [File_Kind]int{.File = 3, .Socket = 1, .Pipe = 1, .Other = 1})
	cells := kind_cells(k, 40)
	sum := 0
	for n in cells {
		sum += n
	}
	testing.expect_value(tt, sum, 40)
	testing.expect_value(tt, cells[.File], 40 - 3 * 7) // 3/6 of 40 = 20, plus the rounding
	tiny := kind_cells(k, 4)
	testing.expect(tt, tiny[.Socket] >= 1 && tiny[.Pipe] >= 1 && tiny[.Other] >= 1)
	testing.expect_value(tt, kind_cells({}, 10), [File_Kind]int{})
}
