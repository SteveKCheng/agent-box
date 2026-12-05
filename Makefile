manual_page = agent-box.1
all: agent-box $(manual_page)
agent-box: src/main.nim nim.cfg src/linux.nim src/environment.nim src/failure.nim src/process.nim src/mount.nim src/manifest.nim src/fs_utils.nim
	nim compile -d:release --opt:size -d:strip --mm:arc --hints:off --nimcache:./nim-cache -d:GitVersion:"$$(git describe --tags)" -o:"$@" "$<"
.PHONY: clean test all
test_helpers = tests/ioctl_check tests/suspend_group
test: agent-box $(test_helpers)
	tests/run.sh
$(test_helpers): tests/%: tests/%.nim nim.cfg src/linux.nim
	nim compile -d:release --hints:off --nimcache:./nim-cache/$* -o:"$@" "$<"
$(manual_page): manual.md
	ronn --pipe --roff "$<" >"$@" || rm -f "$@"
clean:
	rm -rf agent-box $(test_helpers) $(manual_page) nim-cache
