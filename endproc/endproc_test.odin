package endproc

import "core:testing"

import "../ptree"

UID :: 501
SELF :: 900

mine :: proc(pid: i32, start: i64, path := "/private/tmp/zqx/bin/tool") -> Info {
	i := Info {
		found    = true,
		pid      = pid,
		ppid     = 1,
		start_us = start,
		ruid     = UID,
		euid     = UID,
		svuid    = UID,
	}
	set_path(&i, path)
	return i
}

@(test)
test_check_rules :: proc(tt: ^testing.T) {
	anc := []i32{800, 700, 1}
	k := ptree.Key{4242, 1000}
	run :: proc(i: Info, k: ptree.Key, anc: []i32) -> Verdict {
		i := i
		return check(&i, k, UID, SELF, anc)
	}
	testing.expect_value(tt, run(mine(4242, 1000), k, anc), Verdict.Ok)
	testing.expect_value(tt, run(Info{}, k, anc), Verdict.Gone)
	z := mine(4242, 1000)
	z.zombie = true
	testing.expect_value(tt, run(z, k, anc), Verdict.Gone)
	testing.expect_value(tt, run(mine(4243, 1000), k, anc), Verdict.Gone) // read the wrong PID
	testing.expect_value(tt, run(mine(4242, 1001), k, anc), Verdict.Reused) // new start time
	testing.expect_value(tt, run(mine(1, 5), {1, 5}, anc), Verdict.System_Pid)
	testing.expect_value(tt, run(mine(0, 5), {0, 5}, anc), Verdict.System_Pid)
	testing.expect_value(tt, run(mine(SELF, 5), {SELF, 5}, anc), Verdict.Self)
	testing.expect_value(tt, run(mine(800, 5), {800, 5}, anc), Verdict.Ancestor) // zmon's shell
	testing.expect_value(tt, run(mine(700, 5), {700, 5}, anc), Verdict.Ancestor) // its terminal
	for field in 0 ..< 3 {
		o := mine(4242, 1000)
		switch field {
		case 0:
			o.ruid = 0
		case 1:
			o.euid = 0 // setuid root, started by us
		case 2:
			o.svuid = 0
		}
		testing.expect_value(tt, run(o, k, anc), Verdict.Other_User)
	}
	np := mine(4242, 1000)
	np.path_n = 0
	testing.expect_value(tt, run(np, k, anc), Verdict.Unverified)
	testing.expect_value(tt, run(mine(4242, 1000, "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"), k, anc), Verdict.Protected)
	// Gone wins over everything: an exited PID 1 lookalike is just gone.
	testing.expect_value(tt, run(Info{}, {1, 5}, anc), Verdict.Gone)
}

@(test)
test_protected_paths :: proc(tt: ^testing.T) {
	yes := [?]string {
		"/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow",
		"/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
		"/usr/libexec/secd",
		"/usr/sbin/cfprefsd",
		"/usr/lib/dyld",
		"/sbin/launchd",
		"/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/MacOS/XProtect",
	}
	no := [?]string {
		"/System/Applications/TextEdit.app/Contents/MacOS/TextEdit",
		"/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
		"/Applications/Example.app/Contents/MacOS/Example",
		"/bin/sleep",
		"/usr/bin/python3",
		"/usr/local/bin/tool",
		"/opt/homebrew/bin/btm",
		"/Users/someone/bin/tool",
		"/Systemish/tool", // a prefix, not the folder
	}
	for p in yes {
		testing.expectf(tt, protected_path(p), "%s should be protected", p)
	}
	for p in no {
		testing.expectf(tt, !protected_path(p), "%s should be allowed", p)
	}
}
