#!/bin/bash
set -eu
# Usage: test-signals.sh MODE [agent-box options...]   (MODE: top | group | kill)
#
# Runs a service that takes 2 s to shut down after SIGTERM, with a
# background grandchild, in its own session, and signals it.
cd "$(dirname -- "$0")"
[ -n "${1:-}" ] || { echo >&2 "$0: incorrect arguments" && exit 1; }
mode=$1; shift
. ./lib.sh
rm -f "$ws"/log
svc='trap "echo got TERM >> ~/log; sleep 2; echo shutdown done >> ~/log; exit 0" TERM
     sleep 1000 & echo started >> ~/log; while :; do sleep 0.1; done'
# Not a process group leader (no job control in scripts), so setsid doesn't fork
setsid ../agent-box --workspace "$ws" -m base.paths "$@" -- /bin/bash -c "$svc" &
pid=$!
sleep 0.5
echo "process tree: $(ps -o args= --ppid "$pid" -p "$pid" | cut -c1-40 | paste -sd'|')"
case $mode in
  top)   kill -TERM "$pid" ;;
  group) kill -TERM -- -"$pid" ;;
  kill)  kill -KILL "$pid" ;;
esac
wait "$pid" 2>/dev/null && rc=0 || rc=$?
sleep 0.3
case $mode in
  # The service shuts down gracefully, and its exit status is ours
  top|group) check "exit status" 0 "$rc"
             check "service shut down" $'started\ngot TERM\nshutdown done' "$(cat "$ws"/log 2>&1)" ;;
  # Killing agent-box takes the whole sandbox down with it
  kill)      check "exit status" 137 "$rc"
             check "service killed" started "$(cat "$ws"/log 2>&1)" ;;
esac
check "leftover sandbox processes" 0 "$(leftovers 'sleep 1000|../agent-box')"
pkill -x -f 'sleep 1000' || true
finish
