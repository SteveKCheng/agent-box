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
box=(../agent-box -m base.paths "$@")

echo "=== a reader sees EOF when the command closes its output"
start=$(now)
eof_after=$("${box[@]}" -- sh -c 'echo hello; exec >&- ; sleep 2' | { cat >/dev/null; elapsed $start; })
check_between "EOF before the command exits (after 2 s)" 0 1 "$eof_after"

echo "=== descriptors of the monitor and the init, with fd 7 inherited"
# The init isn't dumpable (see runInit), so neither the sandbox nor we can
# list its descriptors: only a process with CAP_SYS_PTRACE in the user
# namespace that agent-box started in. So we start it in one of our own,
# where we're root, and list them from there.
exec 7</dev/zero
out=$(unshare -r bash -c '
  "$@" -- sh -c "echo \"command: \$(ls /proc/\$\$/fd | tr \"\\n\" \" \")\"; sleep 1" &
  monitor=$!
  sleep 0.5
  fds() { cd /proc/$1/fd && for f in *; do echo -n "$f->$(readlink $f) "; done; }
  if [ "$(cat /proc/$monitor/comm)" = agent-box ]; then
    echo "monitor: $(fds $monitor)"
    # Our init, if there is one: the monitor'"'"'s child, if it is agent-box
    init=$(cat /proc/$monitor/task/$monitor/children)
    [ "$(cat /proc/${init%% *}/comm)" = agent-box ] &&
      echo "init: $(ls /proc/${init%% *}/fd | tr "\n" " ")"
  fi
  wait' bash "${box[@]}")
exec 7<&-
monitor_fds=$(sed -n 's/^monitor: //p' <<< "$out")
echo "  $out"
check_match "command inherits fd 7" '^command: .*\b7\b' "$out"
grep -q '^init:' <<< "$out" &&
  check "init keeps only 0 1 2" "init: 0 1 2 " "$(grep '^init:' <<< "$out")"
[ -n "$monitor_fds" ] &&
  check "monitor does not keep fd 7" "" "$(grep -o '\b7->[^ ]*' <<< "$monitor_fds" || true)"
finish
