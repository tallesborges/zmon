package level

import "core:testing"

@(test)
test_cpu :: proc(tt: ^testing.T) {
	testing.expect_value(tt, cpu(0), Level.Ok)
	testing.expect_value(tt, cpu(49.9), Level.Ok)
	testing.expect_value(tt, cpu(50), Level.Warn)
	testing.expect_value(tt, cpu(74.9), Level.Warn)
	testing.expect_value(tt, cpu(75), Level.Hot)
	testing.expect_value(tt, cpu(100), Level.Hot)
}

@(test)
test_e_cores :: proc(tt: ^testing.T) {
	testing.expect_value(tt, e_cores(79.9), Level.Ok) // the CPU thresholds do not apply
	testing.expect_value(tt, e_cores(80), Level.Warn)
	testing.expect_value(tt, e_cores(94.9), Level.Warn)
	testing.expect_value(tt, e_cores(95), Level.Hot)
}

@(test)
test_pressure :: proc(tt: ^testing.T) {
	testing.expect_value(tt, pressure(1), Level.Ok)
	testing.expect_value(tt, pressure(2), Level.Warn)
	testing.expect_value(tt, pressure(4), Level.Hot)
	testing.expect_value(tt, pressure(0), Level.None) // not read
	testing.expect_value(tt, pressure(3), Level.None) // not a kernel level
}

@(test)
test_busy :: proc(tt: ^testing.T) {
	testing.expect_value(tt, busy(59.9), Level.Ok)
	testing.expect_value(tt, busy(60), Level.Warn)
	testing.expect_value(tt, busy(99.9), Level.Warn)
	testing.expect_value(tt, busy(100), Level.Hot)
	testing.expect_value(tt, busy(250), Level.Hot)
}

@(test)
test_io :: proc(tt: ^testing.T) {
	testing.expect_value(tt, io(0), Level.None)
	testing.expect_value(tt, io(9.9), Level.None)
	testing.expect_value(tt, io(10), Level.Warn)
	testing.expect_value(tt, io(99.9), Level.Warn)
	testing.expect_value(tt, io(100), Level.Hot)
}

@(test)
test_wait :: proc(tt: ^testing.T) {
	testing.expect_value(tt, wait(99), Level.None)
	testing.expect_value(tt, wait(100), Level.Warn)
	testing.expect_value(tt, wait(499), Level.Warn)
	testing.expect_value(tt, wait(500), Level.Hot)
}
