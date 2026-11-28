import std/[os, posix, algorithm, monotimes, times]
import ./failure
import ./linux

proc execCommand*(argv: seq[string], env: seq[string]) {.noreturn.} =
  # Only now do we know the PID: the init's fork() has happened, if any
  for name in env: 
    putEnv(name, $getpid())

  let c_argv = allocCStringArray(argv)
  discard execvp(c_argv[0], c_argv)
  raiseSandboxError("exec", path=argv[0])

# ------------------------------------------------------------- Supervising children
#
# The same loop serves the monitor outside the sandbox and the init inside.

const forwardedSignals = [SIGTERM, SIGHUP, SIGINT, SIGQUIT, SIGUSR1, SIGUSR2]

proc blockSignals*(origMask: var Sigset): Sigset =
  ## Block SIGCHLD and the signals we forward, to read them synchronously
  ## with sigwaitinfo(): no signal handlers, and no signals lost in between.
  ## Signals ignored when we start stay ignored, as in specchio (children
  ## inherit that).
  discard sigemptyset(result)
  discard sigaddset(result, SIGCHLD)
  for sig in forwardedSignals:
    var current: Sigaction
    discard getSigaction(sig, nil, current)
    if current.sa_handler != SIG_IGN: discard sigaddset(result, sig)
  discard check(sigprocmask(SIG_BLOCK, result, origMask), "sigprocmask")

proc dropInherited*(keep: openArray[cint] = []) =
  ## Called by the monitor and the init once the child has its copies of
  ## the descriptors we inherited (e.g. sockets from systemd's socket
  ## activation): drop ours, so that we don't keep files, pipes or sockets
  ## open for longer than the command does. For example, a reader of the
  ## command's output should see EOF when the command closes it, not only
  ## once we exit. As in specchio: standard input and output go to
  ## /dev/null, standard error stays for messages, and everything above
  ## it is closed, except `keep`.
  let null = check(posix.open("/dev/null", O_RDWR or O_CLOEXEC), 
                   "open", "dropping stdin/stdout", path="/dev/null")
  for fd in [0.cint, 1]:
    check(dup2(null, fd), "dup2", path="/dev/null")
  if null > 2: discard posix.close(null)

  # close_range() over the gaps between the descriptors we keep
  var first = 3'u32
  for fd in sorted(@keep):
    if fd < 3: continue
    if uint32(fd) > first:
      check(syscall(SYS_close_range, first, uint32(fd) - 1, 0'u32), "close_range")
    first = max(first, uint32(fd) + 1)
  check(syscall(SYS_close_range, first, high(uint32), 0'u32), "close_range")

proc exitCode(status: cint): cint =
  ## As a shell reports it: 128 + N for death by signal N.
  if WIFEXITED(status): WEXITSTATUS(status) else: 128 + WTERMSIG(status)

proc supervise*(main: Pid, waitSet: var Sigset, asInit: bool,
                stopTimeout = 0.0): cint =
  ## Wait for `main` to exit, and return its exit code. Signals sent by
  ## other processes are forwarded to it; signals from the terminal aren't,
  ## because the terminal sends them to the whole foreground process
  ## group, `main` included.
  ##
  ## As init, also reap every other child: orphaned processes in the PID
  ## namespace become our children. Once `main` has exited, ask everything
  ## left to stop, and wait for it, up to `stopTimeout` seconds. When we
  ## exit, the kernel SIGKILLs whatever is left in the namespace.
  var mainExited = false
  var mainStatus: cint
  var deadline: MonoTime
  while true:
    # SIGCHLD doesn't queue: one may stand for several exited children
    while true:
      var status: cint
      let pid = waitpid(-1, status, WNOHANG)
      if pid == 0: break                    # none exited (yet)
      if pid < 0:
        if errno == EINTR: continue
        if errno == ECHILD and mainExited: return exitCode(mainStatus)
        raiseSandboxError("waitpid")
      if pid == main:
        mainExited = true
        mainStatus = status
        if not asInit: return exitCode(status)
        # kill(-1) reaches every process in our PID namespace except us,
        # so be sure we're PID 1 of one
        doAssert getpid() == 1
        discard kill(Pid(-1), SIGTERM)
        deadline = getMonoTime() + initDuration(milliseconds = int(stopTimeout * 1000))

    var info: SigInfo
    var sig: cint
    if mainExited:
      let left = deadline - getMonoTime()
      if left <= DurationZero: return exitCode(mainStatus)
      var timeout = Timespec(tv_sec: posix.Time(left.inSeconds),
                             tv_nsec: clong(left.inNanoseconds mod 1_000_000_000))
      sig = sigtimedwait(waitSet, info, timeout)
      if sig < 0 and errno == EAGAIN: return exitCode(mainStatus)
    else:
      sig = sigwaitinfo(waitSet, info)
    if sig < 0:
      if errno == EINTR: continue
      raiseSandboxError("sigwaitinfo")
    if sig != SIGCHLD and info.si_code <= 0:
      # After `main` has exited, pass signals on to whatever is left
      discard kill(if mainExited: Pid(-1) else: main, sig)

proc runInit*(argv: seq[string], 
              env: seq[string],
              stopTimeout: float,
              waitSet: var Sigset, 
              origMask: Sigset) {.noreturn.} =
  ## Be PID 1 of the sandbox, and run the command as our child.
  ##
  ## Why not let the command be PID 1? The kernel only delivers signals to
  ## PID 1 for which it has installed a handler (except SIGKILL and SIGSTOP
  ## from outside), so a program that relies on the default action of
  ## SIGTERM or SIGINT would ignore them. And orphaned processes become
  ## children of PID 1, which must reap them, or they stay zombies.
  ##
  ## Job control needs nothing from us: the command stays in our session
  ## and process group, so it can use the terminal (dumb-init's default
  ## mode, with setsid(), loses it). On Ctrl-Z, the terminal sends SIGTSTP
  ## to the group: the command stops, and so does the monitor, which the
  ## shell sees as a stopped job. We ignore it, as PID 1 does with signals
  ## it has no handler for. `fg` sends SIGCONT to the group.
  let pid = fork()
  if pid < 0: raiseSandboxError("fork")
  if pid == 0:
    var mask = origMask              # posix.sigprocmask wants a var
    var unused: Sigset
    check(sigprocmask(SIG_SETMASK, mask, unused), "sigprocmask")
    execCommand(argv, env)
  dropInherited()
  cExit(supervise(pid, waitSet, asInit = true, stopTimeout))
