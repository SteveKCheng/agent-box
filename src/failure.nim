import std/os

proc cExit*(code: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}
  ## Nim's quit() saturates exit codes to 0..127 on POSIX (130 becomes 127)

proc check*[T: SomeInteger](r: T, what: string): T {.discardable.} =
  ## Raise OSError (with the errno message) if a system call failed.
  if r < 0: raiseOSError(osLastError(), what)
  r

proc die*(msg: string) {.noreturn.} =
  stderr.writeLine("agent-box: " & msg)
  quit(1)

