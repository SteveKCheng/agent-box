#!/bin/bash
set -u
# Usage: run.sh [CASE...]
#
# Runs the test cases one after another, printing PASS or FAIL for each.
# A CASE is a test script with its arguments, as listed below, e.g.
# "test-signals.sh kill"; a script name alone selects all its cases.
# The output of each case is saved in tests/logs/; the failed checks
# are also shown here. Exits with status 1 if any case failed.
cd "$(dirname -- "$0")"

all_cases=(
  "test-cmdline.sh"
  "test-manifest.sh"
  "test-user-db.sh"
  "test-exec.sh"
  "test-escape.sh"
  "test-fds.sh"
  "test-seccomp.sh"
  "test-init.sh"
  "test-dispositions.sh"
  "test-signals.sh top"
  "test-signals.sh group"
  "test-signals.sh kill"
  "test-group-signal.sh"
  "test-pid1.sh mixed"
  "test-pid1.sh control-group"
  "test-tty.sh"
)
case_timeout=120

cases=()
if [ $# -eq 0 ]; then
  cases=("${all_cases[@]}")
else
  for want in "$@"; do
    found=no
    for c in "${all_cases[@]}"; do
      if [ "$c" = "$want" ] || [ "${c%% *}" = "$want" ]; then cases+=("$c"); found=yes; fi
    done
    [ $found = yes ] || { echo >&2 "$0: unknown test case: $want"; exit 2; }
  done
fi

[ -x ../agent-box ] || { echo >&2 "$0: ../agent-box is not built"; exit 2; }
rm -rf logs; mkdir -p logs
passed=0; failed=()
for c in "${cases[@]}"; do
  read -ra argv <<< "$c"
  log="logs/${c// /_}.log"
  cmd=("./${argv[0]}" "${argv[@]:1}")
  printf '%-30s ' "$c"
  start=$(date +%s.%N)
  timeout --kill-after=5 $case_timeout "${cmd[@]}" > "$log" 2>&1 < /dev/null
  rc=$?
  took=$(printf '%.1f' "$(echo "$(date +%s.%N) - $start" | bc)")
  if [ $rc -eq 0 ]; then
    echo "PASS  (${took} s)"
    passed=$((passed + 1))
  else
    [ $rc -eq 124 ] && why="timed out after $case_timeout s" || why="exit status $rc"
    echo "FAIL  (${took} s, $why)"
    failed+=("$c")
    # The failed checks, with their expected/actual lines; or, if the
    # script failed without any (e.g. it crashed), the end of its output
    details=$(awk '/^FAIL / { show = 1; print; next } /^(ok |===|$)/ { show = 0 } show' "$log")
    [ -n "$details" ] || details=$(tail -n 10 "$log")
    sed 's/^/    /' <<< "$details"
  fi
done

echo
echo "${passed} passed, ${#failed[@]} failed"
if [ ${#failed[@]} -gt 0 ]; then
  printf '  failed: %s\n' "${failed[@]}"
  echo "  (logs in tests/logs/)"
  exit 1
fi
