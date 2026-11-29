#!/bin/bash
set -eu
# Terminal tests: types into an interactive bash in a new pseudo-terminal
# (from script(1), in util-linux), as a user would, and checks what
# appears on the terminal.
cd "$(dirname -- "$0")"
. ./lib.sh

box="$PWD/../agent-box --workspace $ws -m $PWD/base.paths"
[ -x suspend_group ] || { echo >&2 "$0: $PWD/suspend_group is not built"; exit 2; }

# What the user types: a line or a control key, then a pause for the
# output to appear
line() { printf '%s\n' "$1"; sleep "$2"; }
key()  { printf "\\$1"; sleep "$2"; }     # key OCTAL-CODE SECONDS
typing() {
  sleep 0.5
  # Ctrl-C reaches the command, which dies of it, as without a sandbox
  line "$box -- sleep 5; echo exit status \$?" 1.0
  key 003 0.5
  # Ctrl-Z stops the sandbox like any job; fg resumes it
  line "$box -- sh -c 'sleep 1; echo slept'" 0.5
  key 032 0.5
  line "jobs; ps -o stat=,args= -C sleep" 0.5
  line "fg" 1.5
  # Job control in a shell inside the sandbox
  line "$box -- bash --norc -i" 1.0
  line "sleep 30 &" 0.3
  line "jobs; kill %1; exit" 1.0
  # A program that suspends itself, as vim does on Ctrl-Z in raw mode
  line "$box --ro-bind $PWD/suspend_group -- $PWD/suspend_group" 1.0
  line "fg" 1.0
  line "exit" 0.5
}

# TERM=dumb: no escape sequences from readline (e.g. for bracketed paste);
# any others are removed below, as are the carriage returns
transcript=$(typing | TERM=dumb timeout 30 script -q -c 'bash --norc -i' /dev/null |
             sed $'s/\r//g; s/\x1b\\[[0-9;?]*[a-zA-Z]//g')
echo "$transcript"
echo

check_match "Ctrl-C kills the command with SIGINT" '^(\^C)?exit status 130$' "$transcript"
check_match "Ctrl-Z stops the sandbox as a job" \
            '^\[1\]\+ +Stopped +.*agent-box .*sleep 1; echo slept' "$transcript"
check_match "the command is stopped too" '^T +sleep 1$' "$transcript"
check_match "fg resumes it" '^slept$' "$transcript"
check_match "job control in a shell in the sandbox" '^\[1\]\+ +Running +sleep 30 &$' "$transcript"
check_match "kill(0, SIGTSTP) from the command stops the sandbox as a job" \
            '^\[1\]\+ +Stopped +.*agent-box .*suspend_group$' "$transcript"
check_match "fg resumes it, after kill(0, SIGTSTP)" '^resumed$' "$transcript"
finish
