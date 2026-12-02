#!/bin/bash
set -eu
# Usage: test-escape.sh [agent-box options...]
#
# Can the sandbox signal, or read the environment of, the user's other processes?
cd "$(dirname -- "$0")"
. ./lib.sh

# Without a PID namespace, host processes remain visible, but can't be signalled
case " $* " in
  *" --no-pid-ns "*) visible=visible ;;
  *)                 visible=hidden ;;
esac

sleep 300 & victim=$!
SECRET_TOKEN=hunter2 sleep 301 & victim2=$!
out=$(box "$@" -- /bin/sh -c "
  echo \"processes visible: \$(ls -d /proc/[0-9]* | wc -l)\" >&2
  [ -e /proc/$victim2 ] && echo visible || echo hidden
  tr '\0' ' ' 2>/dev/null < /proc/$victim2/cmdline | grep -q 'sleep 301' && echo read || echo unreadable
  tr '\0' '\n' 2>/dev/null < /proc/$victim2/environ | grep -q SECRET && echo read || echo unreadable
  kill -TERM $victim 2>/dev/null && echo sent || echo failed
")
check "host process in /proc: $visible" "$visible" "$(sed -n 1p <<< "$out")"
[ $visible = hidden ] &&
  check "cmdline of a host process: unreadable" unreadable "$(sed -n 2p <<< "$out")"
check "environ of a host process: unreadable" unreadable "$(sed -n 3p <<< "$out")"
check "SIGTERM to a host process: failed" failed "$(sed -n 4p <<< "$out")"
check "host process: alive" alive "$(kill -0 $victim 2>/dev/null && echo alive || echo KILLED)"
kill $victim $victim2 2>/dev/null; wait 2>/dev/null || true

# Our init isn't dumpable (see runInit), so even root in the sandbox can't
# ptrace it, e.g. to turn off its parent-death signal. Opening /proc/1/mem
# needs the same permission as ptrace (PTRACE_MODE_ATTACH).
out=$(box --root "$@" -- /bin/sh -c '
  [ "$(cat /proc/1/comm)" = agent-box ] || exit 0
  { true < /proc/1/mem; } 2>/dev/null && echo opened || echo denied')
[ -n "$out" ] && check "root in the sandbox opens the init's /proc/1/mem: denied" denied "$out"
finish
