#!/bin/bash
set -eu
# Does a signal that the command sends to its own process group, with
# kill(0, ...), reach it once? The monitor and the init get it too, and
# must not forward it to the command again. With and without the init,
# and with agent-box as PID 1 of a PID namespace (as in test-pid1.sh).
cd "$(dirname -- "$0")"
. ./lib.sh

# The command counts its SIGUSR1s. A duplicate that arrives while the
# first is still pending merges with it, so try a few times.
cmd='n=0; trap "n=\$((n+1))" USR1; kill -USR1 0
     for i in 1 2 3 4 5; do sleep 0.1; done; echo $n'
counts() {   # agent-box command line, up to the program
  for i in 1 2 3 4 5 6 7 8; do
    # Its own session, so that kill(0) reaches nothing of ours
    setsid -w "$@" --workspace "$ws" -m base.paths -- /bin/bash -c "$cmd"
  done | sort | uniq -c | sed 's/^ *\([0-9]*\) \(.*\)/\2 time(s): \1 run(s)/' | paste -sd,
}
check "with the init: received once"    "1 time(s): 8 run(s)" "$(counts ../agent-box)"
check "without the init: received once" "1 time(s): 8 run(s)" "$(counts ../agent-box --no-init)"
check "as PID 1: received once"         "1 time(s): 8 run(s)" \
      "$(counts unshare -Urpf --mount-proc ../agent-box)"
finish
