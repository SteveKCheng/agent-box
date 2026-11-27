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

proc reportInputFileError*(progName: string, path: string, line, column: int, msg: string) =
  ## Report an error, to stderr, in an input file in the style of a compiler error message.
  ## 
  ## ‹progName›: ‹path›(‹line›,‹column›): error: ‹msg›
  var s = progName
  s.add(':')
  s.add(' ')
  s.add(path)
  if line > 0:
    s.add('(')
    s.add($line)
    if column > 0:
      s.add(',')
      s.add($column)
    s.add(')')

  s.add(": error: ")
  s.add(msg)

  stderr.writeLine(s)