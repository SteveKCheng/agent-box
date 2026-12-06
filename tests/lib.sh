# Helpers for the test scripts, to be sourced after cd'ing to tests/.
#
# Each check prints "ok   DESCRIPTION" or "FAIL DESCRIPTION" with the
# expected and actual values. Call `finish` at the end, which exits with
# status 1 if any check failed.

failures=0

# This workspace must be consistent with the setting in base.paths
ws="$PWD/workspace"
mkdir -p "$ws" scratch

# Usage: box [agent-box options...] -- COMMAND...
# Runs agent-box with the workspace and the host's programs (base.paths).
box() {
  ../agent-box -m base.paths -m generate.paths "$@"
}

_report() {   # DESCRIPTION OK? EXPECTED ACTUAL
  if [ "$2" = yes ]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "       expected: ${3//$'\n'/$'\n'                 }"
    echo "       actual:   ${4//$'\n'/$'\n'                 }"
    failures=$((failures + 1))
  fi
}

# Usage: check DESCRIPTION EXPECTED ACTUAL
check() {
  _report "$1" "$([ "$2" = "$3" ] && echo yes)" "$2" "$3"
}

# Usage: check_match DESCRIPTION EXTENDED-REGEX ACTUAL
# Passes if any line of ACTUAL matches.
check_match() {
  _report "$1" "$(grep -qE -- "$2" <<< "$3" && echo yes)" "a line matching /$2/" "$3"
}

# Usage: check_between DESCRIPTION MIN MAX ACTUAL   (decimal numbers)
check_between() {
  _report "$1" "$([ "$(echo "$2 <= $4 && $4 <= $3" | bc)" = 1 ] && echo yes)" \
          "between $2 and $3" "$4"
}

# Usage: start=$(now); ...; elapsed $start
# Prints seconds since start, to two decimal places.
now() { date +%s.%N; }
elapsed() { printf '%.2f' "$(echo "$(now) - $1" | bc)"; }

# Prints how many processes are left over whose command lines match the
# extended regex (anchored at the start).
leftovers() { ps -eo args | grep -cE "^($1)" || true; }

finish() {
  echo
  if [ $failures -eq 0 ]; then echo "all passed"; else echo "$failures failed"; exit 1; fi
}
