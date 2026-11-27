#!/bin/bash
set -eu
# Usage: test-fds.sh [agent-box options...]
#
# Do agent-box's own processes (the monitor, the init) keep inherited file
# descriptors open, prolonging their lifetime?
cd "$(dirname -- "$0")"
. ./lib.sh
# Not the box function from lib.sh: in a pipeline or in the background, a
# function runs in a subshell, which would itself keep the descriptors open
box=(../agent-box --workspace "$ws" -m base.paths "$@")

echo "=== a reader sees EOF when the command closes its output"
start=$(now)
eof_after=$("${box[@]}" -- sh -c 'echo hello; exec >&- ; sleep 2' | { cat >/dev/null; elapsed $start; })
check_between "EOF before the command exits (after 2 s)" 0 1 "$eof_after"

echo "=== descriptors of the monitor and the init, with fd 7 inherited"
exec 7</dev/zero
"${box[@]}" -- sh -c '
  echo "command: $(ls /proc/$$/fd | tr "\n" " ")"
  # Our init, if there is one (the sandbox can list its descriptors, not see where they lead)
  [ "$$" != 1 ] && [ "$(cat /proc/1/comm)" = agent-box ] && echo "init: $(ls /proc/1/fd | tr "\n" " ")"
  sleep 1' > scratch/fds.out &
monitor=$!
sleep 0.5
monitor_fds=$([ "$(cat /proc/$monitor/comm)" = agent-box ] &&
              cd /proc/$monitor/fd && for f in *; do echo -n "$f->$(readlink $f) "; done || true)
wait
exec 7<&-
out=$(cat scratch/fds.out); rm -f scratch/fds.out
echo "  $out"
echo "  monitor: $monitor_fds"
check_match "command inherits fd 7" '^command: .*\b7\b' "$out"
grep -q '^init:' <<< "$out" &&
  check "init keeps only 0 1 2" "init: 0 1 2 " "$(grep '^init:' <<< "$out")"
[ -n "$monitor_fds" ] &&
  check "monitor does not keep fd 7" "" "$(grep -o '\b7->[^ ]*' <<< "$monitor_fds" || true)"
finish
