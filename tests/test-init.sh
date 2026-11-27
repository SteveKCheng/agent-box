#!/bin/bash
set -eu
# Tests of the init's own duties.
cd "$(dirname -- "$0")"
. ./lib.sh
rm -f "$ws"/log

echo "=== orphans are reaped (no zombies)"
zombies=$(box -- /bin/sh -c '
  # Orphans, which become children of PID 1. (Compare with --no-init and
  # a command that, unlike sh, never reaps children it did not start, e.g.
  # Python: they stay zombies.)
  for i in 1 2 3; do (sleep 0.2 &); done
  sleep 1
  ps -eo stat | grep -c ^Z || true')
check "no zombies" 0 "$zombies"

echo "=== leftovers when the command exits: graceful one, and one ignoring SIGTERM"
start=$(now)
box --stop-timeout 3 -- /bin/sh -c '
  sh -c "trap \"sleep 1; echo graceful leftover done >> ~/log; exit\" TERM; while :; do sleep 0.1; done" &
  sh -c "trap \"echo stubborn leftover ignored TERM >> ~/log\" TERM; while :; do sleep 0.1; done" &
  sleep 0.3; exit 7' && rc=0 || rc=$?
took=$(elapsed $start)
check "exit status of the command" 7 "$rc"
check_between "waits for the stop timeout (0.3 + 3 s)" 3.2 4.0 "$took"
check "leftovers got SIGTERM" $'stubborn leftover ignored TERM\ngraceful leftover done' \
      "$(cat "$ws"/log 2>&1)"
rm -f "$ws"/log

echo "=== leftovers that all exit quickly don't make us wait"
start=$(now)
box --stop-timeout 3 -- /bin/sh -c 'sleep 100 & sleep 0.3'
check_between "doesn't wait for the stop timeout (0.3 s)" 0.2 1.0 "$(elapsed $start)"
check "leftover sandbox processes" 0 "$(leftovers 'sleep 100|../agent-box')"
finish
