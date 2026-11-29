## Test helper: suspend_group
##
## Suspends itself as vim does on Ctrl-Z, which it reads as a key in raw
## mode: by sending SIGTSTP to its whole process group, with kill(0, ...),
## so that the terminal sends no signal of its own. Prints "resumed" once
## continued, e.g. by the shell's `fg`.

import std/posix

discard kill(0, SIGTSTP)
echo "resumed"
