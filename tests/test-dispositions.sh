#!/bin/bash
set -eu
# Signal dispositions: the command gets those agent-box started with,
# not those of Nim's runtime, which ignores SIGPIPE and catches SIGINT.
cd "$(dirname -- "$0")"
. ./lib.sh

sigign() { grep SigIgn /proc/self/status; }
for mode in "" --no-pid-ns --no-init; do
  echo "=== ${mode:-default}"
  # Compared with the same command without agent-box, as this script's
  # own caller may ignore some signals
  check "dispositions inherited ${mode}" "$(bash -c 'grep SigIgn /proc/self/status')" \
        "$(box $mode -- grep SigIgn /proc/self/status)"
  check "ignored SIGINT, SIGPIPE stay ignored ${mode}" \
        "$(bash -c "trap '' INT PIPE; exec grep SigIgn /proc/self/status")" \
        "$(bash -c "trap '' INT PIPE; exec ../agent-box -m base.paths $mode -- grep SigIgn /proc/self/status")"
  check "writer to a closed pipe dies of SIGPIPE ${mode}" PIPE \
        "$(box $mode -- bash -c 'yes | head -1 > /dev/null; kill -l $((PIPESTATUS[0] - 128))')"
done

echo "=== agent-box keeps ignoring a SIGINT its caller ignored"
bash -c "trap '' INT; exec ../agent-box -m base.paths -- sleep 1" &
pid=$!
sleep 0.4
kill -INT "$pid"
wait "$pid" && rc=0 || rc=$?
check "exit status after SIGINT" 0 "$rc"
finish
