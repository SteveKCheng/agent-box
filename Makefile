agent-box: src/main.nim src/linux.nim src/failure.nim src/process.nim src/mount.nim src/manifest.nim
	nim compile -d:release --opt:size -d:strip --mm:arc --hints:off --nimcache:./nim-cache -o:"$@" "$<"
.PHONY: clean test
test: agent-box
	tests/run.sh
clean:
	rm -rf agent-box nim-cache
