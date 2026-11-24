agent-box: agent_box.nim syscalls.nim
	nim compile -d:release --opt:size -d:strip --mm:arc --hints:off --nimcache:./nim-cache -o:"$@" "$<"
.PHONY: clean
clean:
	rm -rf agent-box nim-cache
