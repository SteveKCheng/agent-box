agent-box: src/main.nim src/linux.nim src/failure.nim src/process.nim src/mount.nim src/manifest.nim
	nim compile -d:release --opt:size -d:strip --mm:arc --hints:off --nimcache:./nim-cache -o:"$@" "$<"
.PHONY: clean test
test: agent-box tests/ioctl_check
	tests/run.sh
tests/ioctl_check: tests/ioctl_check.nim src/linux.nim
	nim compile -d:release --hints:off --nimcache:./nim-cache/tests -o:"$@" "$<"
clean:
	rm -rf agent-box tests/ioctl_check nim-cache
