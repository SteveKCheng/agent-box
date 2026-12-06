import std/[os, strformat]

proc cExit*(code: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}
  ## Nim's quit() saturates exit codes to 0..127 on POSIX (130 becomes 127)

proc reportInputFileError*(progName: string, path: string, line, column: int, msg: string) =
  ## Report an error, to stderr, in an input file in the style of a compiler error message.
  ## 
  ## ‹progName›: ‹path›(‹line›,‹column›): malformed input: ‹msg›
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

  s.add(": malformed input: ")
  s.add(msg)

  stderr.writeLine(s)

## agent-box's own exception for OS-level errors, to attach contextual information
## to report to the user.
type SandboxError* = object of CatchableError
  errorCode*: OSErrorCode     ## error code reported from kernel / libc
  operation: string           ## name of the function that failed
  note*: string               ## any additional information about the operation
  path: string                ## the relevant path that the operation failed on

## Raises SandboxError, with the last POSIX error code, plus contextual
## information supplied as arguments.
proc raiseSandboxError*(operation: string, note = "", path = "") {.noreturn.} =
  let errorCode = os.osLastError()
  raise (ref SandboxError)(errorCode: errorCode,
                           msg: os.osErrorMsg(errorCode),
                           operation: operation,
                           note: note,
                           path: path)

proc reportSandboxError*(progName: string, error: SandboxError) =
  var s = progName
  s.add(": -: error: ")
  s.add(error.msg)
  if error.note.len != 0:
    s.add(':')
    s.add(' ')
    s.add(error.note)
  if error.path.len != 0:
    s.add(':')
    s.add(' ')
    s.add(error.path)

  stderr.writeLine(s)

## Report an error to the user, in parsing command-line arguments
proc reportCommandLineError*(progName: string, argIndex: int, msg, arg: string) =
  var s = fmt"{progName}: <cmd-line>({argIndex+1}): {msg}"
  if arg.len != 0:
    s.add(':')
    s.add(' ')
    s.add(arg)
  stderr.writeLine(s)

proc check*[T: SomeInteger](r: T, operation: string, note = "", path = ""): T {.discardable.} =
  ## Raise SandboxError if a system call failed.
  if r < 0:
    raiseSandboxError(operation, note, path)
  return r

## Enumerates the exit codes of agent-box.
## 
## The exit code of agent-box is a public contract with the user, so we should list
## them formally.
type ExitCode* = enum 
  wrongCommandLine = 1,       ## Something wrong with the command-line arguments
  manifestError = 2,          ## Problem with parsing manifest files
  mountError = 3,             ## Problem with setting up the mount/filesystem namespace
  invalidHome = 4,            ## Home directory is invalid
  invalidTmpDir = 5,          ## Temporary directory is invalid
  invalidUserDb = 6,          ## User information cannot be written to /etc/passwd, /etc/group
  setupError = 7,             ## A set-up program (`exec` in a manifest) failed
  unspecifiedError = 10       ## Some error that has not been categorized

## Generic error to quit the agent-box program after other errors have been
## detected (and handled).
type ProgramError* = object of CatchableError
  exitCode: ExitCode

## Raises ProgramError with the specified ExitCode.
proc raiseProgramError*(exitCode: ExitCode, msg: string) {.noreturn.} =
  raise (ref ProgramError)(exitCode: exitCode, msg: msg)

## Final exception handler that prints the error message and exits the process.
proc exitOnCatchableError*(progName: string, exception: ref CatchableError) {.noreturn.} =
  var exitCode = ExitCode.unspecifiedError

  if exception of SandboxError:
    reportSandboxError(progName, (ref SandboxError)(exception)[])

  else:
    var s = progName
    s.add(':')
    s.add(' ')
    s.add(exception.msg)
    stderr.writeLine(s)

    if exception of ProgramError:
      exitCode = (ref ProgramError)(exception).exitCode

  cExit(exitCode.int.cint)
