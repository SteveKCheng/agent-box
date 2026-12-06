#!/bin/bash
set -u
# Set-up programs (`exec` in a manifest): what they run with, their order,
# failures, and that nothing they start outlives them.
cd "$(dirname -- "$0")"
. ./lib.sh

# A marker for the processes that set-up programs leave behind, computed so
# that it doesn't appear in this script's own command line
n=$((9900 + 17))
leftovers() {   # count of such processes, as seen on the host
  for f in /proc/[0-9]*/cmdline; do tr '\0' ' ' < "$f" 2>/dev/null; echo; done | grep -c "^sleep $n \$"
}

echo "=== what set-up programs run with, and their order"
cat > scratch/exec-env.paths <<'END'
exec /bin/sh -c "echo first > /etc/setup-order; id -u > /etc/setup-uid; pwd > /etc/setup-cwd"
dir /etc/setup-dir
exec /bin/sh -c "echo second >> /etc/setup-order; readlink /proc/self/fd/0 > /etc/setup-dir/stdin"
exec /bin/sh -c "read -r a b c d e f rest < /proc/self/stat; [ \"$a\" = \"$f\" ] && echo yes > /etc/setup-dir/session"
END
for mode in "" --no-pid-ns; do
  out=$(box $mode -m scratch/exec-env.paths --chdir /usr -- /bin/sh -c \
          'cat /etc/setup-order /etc/setup-uid /etc/setup-cwd /etc/setup-dir/stdin /etc/setup-dir/session; pwd' 2>&1)
  check "${mode:-default}: order, UID 0, in /, stdin, own session; program in --chdir" \
        $'first\nsecond\n0\n/\n/dev/null\nyes\n/usr' "$out"
done
out=$(box -m scratch/exec-env.paths -- /bin/sh -c 'touch /etc/x 2>&1 | grep -c "Read-only"')
check "root read-only afterwards" 1 "$out"
check "set-up programs' output is shown" "hello" \
      "$(printf 'exec /bin/echo hello\n' > scratch/exec-echo.paths; box -m scratch/exec-echo.paths -- /bin/true 2>&1)"

echo "=== failures stop everything"
printf 'exec /bin/false\nexec /bin/echo second-ran\n' > scratch/exec-fail.paths
out=$(box -m scratch/exec-fail.paths -- /bin/echo command-ran 2>&1) && rc=0 || rc=$?
check "exit status" 7 "$rc"
check_match "message" "scratch/exec-fail.paths\\(1\\) /bin/false: exited with status 1" "$out"
check "nothing else ran" "" "$(grep -E 'second-ran|command-ran' <<< "$out")"
printf 'exec /nonexistent\n' > scratch/exec-missing.paths
out=$(box -m scratch/exec-missing.paths -- /bin/true 2>&1) && rc=0 || rc=$?
check "missing program: exit status" 7 "$rc"

echo "=== the path must be absolute"
printf 'exec bin/true\nexec\n' > scratch/exec-rel.paths
out=$(box -m scratch/exec-rel.paths -- /bin/true 2>&1) && rc=0 || rc=$?
check "exit status" 2 "$rc"
check "both lines reported" 2 "$(grep -c 'exec requires the absolute path' <<< "$out")"

echo "=== nothing outlives a set-up program"
printf 'exec /bin/sh -c "sleep %s & setsid sleep %s &"\n' $n $n > scratch/exec-left.paths
printf 'exec /bin/sh -c "setsid sleep %s & sleep %s"\n' $n $n > scratch/exec-hang.paths
for mode in "" --no-pid-ns --no-init; do
  m=${mode:-default}
  box $mode -m scratch/exec-left.paths -- /bin/true
  check "$m: left behind, even by setsid: killed" 0 "$(leftovers)"

  # Not through `box`: a function in the background is a subshell, whose PID
  # $! would be, not agent-box's
  ../agent-box $mode -m base.paths -m scratch/exec-hang.paths -- /bin/echo command-ran \
    > scratch/exec-hang.out 2>&1 & pid=$!
  sleep 0.5
  check "$m: still running before SIGTERM" 2 "$(leftovers)"
  kill -TERM $pid; wait $pid && rc=0 || rc=$?
  # Without a PID namespace, agent-box has no init and dies of the signal;
  # its PDEATHSIG kills the set-up program
  check "$m: SIGTERM: exit status" "$([ "$mode" = --no-pid-ns ] && echo 143 || echo 7)" "$rc"
  check "$m: SIGTERM: all killed" 0 "$(leftovers)"
  check "$m: SIGTERM: program not run" 0 "$(grep -c command-ran scratch/exec-hang.out)"
done
pkill -f "^sleep $n\$" 2>/dev/null

finish
