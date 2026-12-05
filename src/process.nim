import std/[os, posix, algorithm, monotimes, times, tables]
import ./failure
import ./linux

# ------------------------------------------------------------- Signal dispositions
#
# The command inherits the signal dispositions we started with: signals
# ignored by our caller stay ignored (as with nohup, or a background job
# of a non-interactive shell, which ignores SIGINT and SIGQUIT), and the
# others are at their default. Nim's runtime gets in the way: it ignores
# SIGPIPE, and ignored signals survive exec(), so a program writing to a
# closed pipe would get EPIPE instead of dying of SIGPIPE (`yes | head`);
# and it catches SIGINT, so a SIGINT our caller ignored would no longer
# be. startup_signals.c records the dispositions before Nim's runtime
# changes them.

{.compile: "startup_signals.c".}
proc agentBoxIgnoredAtStart(sig: cint): cint {.importc: "agent_box_ignored_at_start".}

proc ignoredAtStart(sig: cint): bool =
  ## Whether `sig` was ignored when agent-box started
  agentBoxIgnoredAtStart(sig) != 0

proc restoreSignalDispositions() =
  ## Back to the dispositions we started with, before exec(). (exec()
  ## resets caught signals to their default by itself, but not ignored
  ## ones.)
  for sig in 1.cint .. 64:
    if sig == SIGKILL or sig == SIGSTOP: continue
    # Fails, with EINVAL, for the signals the C library reserves
    discard signal(sig, if ignoredAtStart(sig): SIG_IGN else: SIG_DFL)

proc execCommand*(argv: seq[string], env: seq[string]) {.noreturn.} =
  # Only now do we know the PID: the init's fork() has happened, if any
  for name in env: 
    putEnv(name, $getpid())

  restoreSignalDispositions()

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
    # As we started: by now, Nim's runtime catches SIGINT whatever our
    # caller did (see restoreSignalDispositions). We ignore it again,
    # or Nim's handler would make us exit on it.
    if ignoredAtStart(sig): discard signal(sig, SIG_IGN)
    else: discard sigaddset(result, sig)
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

proc openPidNamespace*(child: Pid): cint =
  ## For the monitor: a descriptor of the PID namespace of `child`, the
  ## sandbox's (see `forwardable`). -1 if the kernel can't give it (older
  ## kernels), and then the monitor forwards every signal, as it did
  ## before. `child` can't be reaped from under us: we're its parent.
  let pidfd = cint(syscall(SYS_pidfd_open, child, 0'u32))
  if pidfd < 0: return -1
  result = linux.ioctl(pidfd, PIDFD_GET_PID_NAMESPACE)
  discard posix.close(pidfd)

proc forwardable(info: SigInfo, asInit: bool, sandboxPidNs: cint): bool =
  ## Whether to forward a signal we got to `main`: only if a process sent
  ## it from outside the sandbox. The others reach `main` already:
  ##
  ##  - Signals from the kernel (si_code > 0), e.g. those of the terminal
  ##    on Ctrl-C, go to the whole foreground process group, `main`
  ##    included.
  ##  - Signals from inside the sandbox: a process there can't name us by
  ##    PID (outside its namespace, or PID 1), so we get its signal only
  ##    through the process group, with kill(0, ...), which `main` gets too
  ##    (if in the same group). Forwarding it would deliver it twice. Nor
  ##    do we forward signals sent to the init alone, e.g. `kill 1`: a
  ##    process that wants to stop the sandbox can stop `main`, or itself.
  ##
  ## The init tells the two apart reliably: the kernel gives the sender's
  ## PID in the receiver's namespace, 0 if it isn't there, so si_pid == 0
  ## means a sender outside, e.g. the monitor forwarding, or systemd when
  ## we're PID 1 of its PID namespace.
  ##
  ## The monitor can't: its PID namespace is the parent of the sandbox's,
  ## in which it sees every process, so si_pid is never 0 for them. It
  ## looks the sender up in the sandbox's namespace, `sandboxPidNs` (see
  ## `openPidNamespace`), after the fact: the sender may have exited, and
  ## been reaped, by then, e.g. `/bin/kill -INT 0` from a shell. Then we
  ## forward the signal: a process that signalled its whole group wants
  ## all of it to act on the signal, which a second copy rarely harms,
  ## unlike a lost signal from outside.
  if info.si_code > 0: return false
  if asInit: return info.si_pid == 0
  if sandboxPidNs >= 0 and info.si_pid > 0 and
     linux.ioctl(sandboxPidNs, NS_GET_PID_IN_PIDNS, culong(info.si_pid)) > 0:
    return false
  true

proc supervise*(main: Pid, waitSet: var Sigset, asInit: bool,
                stopTimeout = 0.0, sandboxPidNs: cint = -1): cint =
  ## Wait for `main` to exit, and return its exit code. Signals sent by
  ## processes outside the sandbox are forwarded to it (see `forwardable`).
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
    if sig != SIGCHLD and forwardable(info, asInit, sandboxPidNs):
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
  ## it has no handler for. `fg` sends SIGCONT to the group. A program that
  ## reads the terminal in raw mode, e.g. vim, gets Ctrl-Z as a key, and
  ## sends SIGTSTP to the group itself: that reaches the monitor only
  ## because the monitor is in the sandbox's Landlock domain (see
  ## confineScope).
  let pid = fork()
  if pid < 0: raiseSandboxError("fork")
  if pid == 0:
    var mask = origMask              # posix.sigprocmask wants a var
    var unused: Sigset
    check(sigprocmask(SIG_SETMASK, mask, unused), "sigprocmask")
    execCommand(argv, env)

  # Not dumpable: then only a process with CAP_SYS_PTRACE in the user
  # namespace agent-box started in can ptrace us, and the sandbox never has
  # that. Otherwise, with --root, the command has CAP_SYS_PTRACE in our
  # user namespace (ns2), and runs as the same user as us, so it could
  # ptrace us (or write /proc/1/mem) and make us do weird things, like
  # turning off our parent-death signal, so the sandbox would outlive the
  # monitor. Nothing inside the sandbox's PID namespace is a hard security
  # boundary, but an init that resists this is a useful layer of defence.
  # Only now: a non-dumpable process can't write its own /proc/self/uid_map
  # (mapIds), and the command, being exec'd, is dumpable again regardless.
  check(prctl(PR_SET_DUMPABLE, 0), "prctl", "PR_SET_DUMPABLE")

  dropInherited()
  cExit(supervise(pid, waitSet, asInit = true, stopTimeout))

# ------------------------------------------------------------- Landlock

proc confineScope*() =
  ## Landlock scoping (Linux 6.12+): this process and all it starts can't
  ## signal processes outside, or connect to their abstract Unix sockets.
  ## (ptrace outside is already denied to any Landlock domain.)
  ##
  ## Signals: without a PID namespace (--no-pid-ns), the sandbox could
  ## otherwise signal all your processes. With one, it can't name them by
  ## PID, but it can still signal its process group, with kill(0, ...),
  ## and other processes may be in it: those of the shell script that runs
  ## agent-box, or of the pipeline that agent-box is part of. The new PID
  ## namespace isn't enough.
  ##
  ## Abstract sockets: they belong to the network namespace, so with
  ## --share-net, the sandbox could connect to the host's otherwise, e.g.
  ## X11's @/tmp/.X11-unix/X0, which takes keyboard input.
  ##
  ## Called before the sandbox is created, so the monitor is in the domain
  ## too, and the sandbox can signal it, but no other process outside. vim
  ## and other programs that read the terminal in raw mode get Ctrl-Z as a
  ## key, and suspend themselves with kill(0, SIGTSTP): the monitor must
  ## stop too, or the shell, which waits for the monitor, doesn't see the
  ## job stop. The monitor itself never signals or connects outside the
  ## domain. This scope-only ruleset handles no file accesses, so it
  ## doesn't stop us from mounting.
  ##
  ## Landlock needs no_new_privs, which the sandbox should have anyway:
  ## no gaining privileges through setuid programs.
  check(prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0), "prctl", "PR_SET_NO_NEW_PRIVS")
  var ruleset = LandlockRulesetAttr(
    scoped: LANDLOCK_SCOPE_SIGNAL or LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET)
  let rulesetFd = check(syscall(SYS_landlock_create_ruleset, addr ruleset,
                                sizeof(ruleset), 0), "landlock_create_ruleset")
  check(syscall(SYS_landlock_restrict_self, rulesetFd, 0), "landlock_restrict_self")
  discard posix.close(cint(rulesetFd))

# ------------------------------------------------------------- Seccomp
#
# A program in the sandbox shares the user's terminal, for job control
# among others. The TIOCSTI ioctl pushes characters into a terminal's input
# queue, as if typed: whoever reads the terminal next, e.g. the user's
# shell once agent-box exits, runs them as commands, outside the sandbox.
# TIOCLINUX can do the same on a virtual console, by pasting its selection.
# Since Linux 6.2, the dev.tty.legacy_tiocsti sysctl can disable TIOCSTI
# (TIOCLINUX's paste needs CAP_SYS_ADMIN since 6.7), but not every kernel
# sets it so. bwrap closes the hole with --new-session, which, by moving
# the command out of the terminal's session, also takes away job control;
# wrap agent-box in setsid(1) for that. We filter the two ioctls with
# seccomp instead, which unprivileged processes may do once they have
# no_new_privs set.
#
# The filter is classic BPF over struct seccomp_data. It has to cover every
# system call ABI that a process can use, whatever it runs as: e.g. an
# x86-64 process can make i386 system calls with `int $0x80`, with other
# system call numbers. The kernel uses only the low 32 bits of the ioctl's
# request, so the filter compares only those: Flatpak's, comparing all 64,
# could be bypassed by setting high bits (CVE-2019-10063).

when cpuEndian != littleEndian:
  {.error: "seccomp filter: the request's low 32 bits are found for little-endian only".}

when defined(amd64):
  const
    nativeArch = AUDIT_ARCH_X86_64
    # The x32 ABI shares the arch value, with bit 30 set in the system call
    # number, and its own number for ioctl (514), besides x86-64's (16)
    nativeNrMask = not 0x40000000'u32
    nativeIoctls = [16'u32, 514]
    compatArch = AUDIT_ARCH_I386
    compatIoctl = 54'u32
elif defined(arm64):
  const
    nativeArch = AUDIT_ARCH_AARCH64
    nativeNrMask = not 0'u32
    nativeIoctls = [29'u32, 29]
    compatArch = AUDIT_ARCH_ARM          # AArch32 (EABI) processes
    compatIoctl = 54'u32
else:
  {.error: "seccomp filter: unsupported architecture".}

type BpfInsn = object
  label: string            # names this instruction, as a jump target
  code: uint16
  k: uint32
  jt, jf: string           # jump targets, if true and false; "" is the next

proc load(offset: uint32, label = ""): BpfInsn =
  BpfInsn(label: label, code: BPF_LD or BPF_W or BPF_ABS, k: offset)
proc andWith(k: uint32): BpfInsn = BpfInsn(code: BPF_ALU or BPF_AND or BPF_K, k: k)
proc jumpIfEq(k: uint32, jt: string, jf = "", label = ""): BpfInsn =
  BpfInsn(label: label, code: BPF_JMP or BPF_JEQ or BPF_K, k: k, jt: jt, jf: jf)
proc ret(k: uint32, label: string): BpfInsn =
  BpfInsn(label: label, code: BPF_RET or BPF_K, k: k)

proc assemble(insns: openArray[BpfInsn]): seq[SockFilter] =
  ## Resolve labels into the offsets of (forward-only) jumps.
  var labels: Table[string, int]
  for i, insn in insns:
    if insn.label != "": labels[insn.label] = i
  proc offset(labels: Table[string, int], target: string, at: int): uint8 =
    if target == "": return 0
    let i = labels[target]
    doAssert i > at and i - at - 1 <= int(high(uint8))
    uint8(i - at - 1)
  for i, insn in insns:
    result.add SockFilter(code: insn.code, k: insn.k,
                          jt: offset(labels, insn.jt, i),
                          jf: offset(labels, insn.jf, i))

proc blockTerminalInjection*() =
  ## Make the TIOCSTI and TIOCLINUX ioctls fail with EPERM (as in Flatpak),
  ## in this process and all it starts. Requires no_new_privs.
  let program = assemble([
    load(SECCOMP_DATA_ARCH),
    jumpIfEq(nativeArch, "", "compat"),
    load(SECCOMP_DATA_NR),
    andWith(nativeNrMask),
    jumpIfEq(nativeIoctls[0], "ioctl"),
    jumpIfEq(nativeIoctls[1], "ioctl", "allow"),
    jumpIfEq(compatArch, "", "unknown", label = "compat"),
    load(SECCOMP_DATA_NR),
    jumpIfEq(compatIoctl, "ioctl", "allow"),
    load(SECCOMP_DATA_ARGS + 8, label = "ioctl"),   # args[1], its low half
    jumpIfEq(TIOCSTI, "deny"),
    jumpIfEq(TIOCLINUX, "deny", "allow"),
    ret(SECCOMP_RET_ALLOW, "allow"),
    ret(SECCOMP_RET_ERRNO or uint32(EPERM), "deny"),
    # An ABI we don't know of (none, on Linux as of 7.x): fail closed
    ret(SECCOMP_RET_ERRNO or uint32(ENOSYS), "unknown"),
  ])
  var prog = SockFprog(len: cushort(program.len), filter: addr program[0])
  check(prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, addr prog, 0, 0),
        "prctl", "PR_SET_SECCOMP")
