agent-box: src/main.nim src/startup_signals.c src/linux.nim src/environment.nim src/failure.nim src/process.nim src/mount.nim src/manifest.nim src/fs_utils.nim
	nim compile -d:release --opt:size -d:strip --mm:arc --hints:off --nimcache:./nim-cache -d:GitVersion:"$$(git describe --tags)" -o:"$@" "$<"
.PHONY: clean test
test_helpers = tests/ioctl_check tests/suspend_group
test: agent-box $(test_helpers)
	tests/run.sh
$(test_helpers): tests/%: tests/%.nim src/linux.nim
	nim compile -d:release --hints:off --nimcache:./nim-cache/$* -o:"$@" "$<"
clean:
	rm -rf agent-box $(test_helpers) nim-cache
