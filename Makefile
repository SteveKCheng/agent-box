agent-box: src/main.nim src/linux_calls.nim src/failure.nim src/process.nim src/mount.nim src/manifest.nim
	nim compile -d:release --opt:size -d:strip --mm:arc --hints:off --nimcache:./nim-cache -o:"$@" "$<"
.PHONY: clean
clean:
	rm -rf agent-box nim-cache
