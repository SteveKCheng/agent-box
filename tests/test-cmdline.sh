#!/bin/bash
set -u
# Parsing of agent-box's own command line: errors in options stop agent-box,
# however the program to run is introduced.
cd "$(dirname -- "$0")"
. ./lib.sh

for form in "-- /bin/touch" "/bin/touch"; do
  echo "=== bad option, then the program introduced by: ${form% *}"
  rm -f "$ws/cmdline-ran"
  # The workspace is the home directory in the sandbox (see base.paths)
  out=$(box --bogus $form "$HOME/cmdline-ran" 2>&1) && rc=0 || rc=$?
  check "exit status" 1 "$rc"
  check_match "message" "unknown option: --bogus" "$out"
  check "program not run" "absent" "$([ -e "$ws/cmdline-ran" ] && echo present || echo absent)"
done

echo "=== good options, then the program"
out=$(box --chdir / -- /bin/true 2>&1) && rc=0 || rc=$?
check "with --: exit status" 0 "$rc"
out=$(box --chdir / /bin/true 2>&1) && rc=0 || rc=$?
check "without --: exit status" 0 "$rc"

finish
