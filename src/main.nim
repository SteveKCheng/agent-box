## Replacement for `bwrap`, scoped to sandboxing AI agents.
##
## Functionalities from the old shell-script wrapper that are not covered:
## --tunnel-net (pasta), --filter-file, port forwarding (wrap
## this program in specchio instead), --openssh, and seccomp filters other
## than the one against TIOCSTI. bwrap's --new-session isn't needed: wrap
## agent-box in setsid(1).
##
## Process structure, by default:
##
##   agent-box (monitor, outside the sandbox: forwards signals, exits
##   │         with the command's status)
##   └─ agent-box (init: PID 1 of the sandbox's PID namespace)
##      └─ command
##
## The monitor can't be avoided with a PID namespace: a process can never
## enter a new PID namespace itself, only its children can, so the process
## that the caller started stays outside.
##
## So the monitor exists only when agent-box creates the PID namespace.
## Otherwise agent-box sets up the other namespaces in its own process and
## `exec`s, keeping its PID:
##
##  - When agent-box is already PID 1, e.g. in a systemd service with
##    PrivatePIDs=yes, it doesn't create another PID namespace, and
##    becomes the init itself:
##
##      agent-box (init: PID 1 of systemd's PID namespace)
##      └─ command
##
##    systemd has mounted a /proc showing only that namespace, which
##    agent-box bind-mounts into the sandbox, and tears down the whole
##    namespace when the init exits, as the kernel does.
##
##  - With --no-pid-ns, agent-box `exec`s the command directly. Processes
##    it leaves behind aren't killed when it exits, and the sandbox sees
##    the host's /proc: it can list your other processes and their command
##    lines (but not their environment).
##
## In all cases, Landlock keeps the sandbox from signalling or tracing
## processes outside it, and a seccomp filter keeps it from injecting input
## into the terminal (TIOCSTI), while it keeps the terminal for job control.
## The monitor is in the Landlock domain too, so that the sandbox can stop
## it along with itself, as on Ctrl-Z (see confineScope in process.nim).
##
## Before running the command, the sandbox is set up in two user namespaces:
##
##  1. ns1, created by `clone()` together with the mount, PID, IPC, UTS,
##     cgroup and network namespaces. We are root in it (UID 0 maps to the
##     user running agent-box), so we can configure everything those
##     namespaces own: mounts, host name, the loopback interface.
##  2. ns2, created by `unshare()` at the end, together with a new mount
##     namespace. It maps the target UID (yours, or 0 with --root) to root
##     of ns1. Copying the mount namespace into a less privileged user
##     namespace makes the kernel lock all the mounts: read-only binds stay
##     read-only, and nothing can be unmounted to reveal what's beneath,
##     even by root in the sandbox. Root in the sandbox has no capabilities
##     over the network namespace, which ns1 owns, so it can't change
##     firewall rules or interfaces.
##
## This replaces the `unshare -Urn` / pasta outer namespace, which
## agent-box needs because `bwrap` can't configure the network namespace
## for a non-root sandbox user.

import std/[cmdline, os, posix, sequtils, sets, strutils, sugar]
import ./linux
import ./process
import ./environment
import ./failure
import ./mount
import ./manifest
import ./fs_utils

## The version in Git, reported in --version command-line option
const GitVersion {.strdefine.} = "(unknown version)"

## Internal configuration of agent-box.
## 
## Some members are duplicated from [Config], and get their values copied.
## The internal configuration is semantically separate from the front-end options.
type
  ## A program to run in the sandbox, as root of ns1, before it is locked
  ## (`exec` in a manifest; see runSetupCommands)
  SetupCommand = object
    argv: seq[string]
    location: string              # where it was specified, for messages

  Config = object
    progName: string
    ops: seq[Op]
    setupCommands: seq[SetupCommand]
    env: seq[EnvSetting]
    finalDir: string              # working directory for sandboxed program
    command: seq[string]          # arguments vector to program to exec
    hostName: string
    shareNet: bool
    pidNs: bool                   # create a PID namespace (and a monitor)
    targetUid, targetGid: Uid     # UID, GID inside the sandbox
    outerUid, outerGid: Uid       # UID, GID from outside, where agent-box runs
    useInit: bool                 # run our init as PID 1 (see runInit)
    stopTimeout: float            # init: seconds to wait for leftover processes
    pidEnv: seq[string]           # variables to set to the command's PID

proc addBasicDev(self: var seq[Op]): bool =
  ## Add mount/filesystem operations to create a minimal /dev that is 
  ## required to run basic programs in Linux.
  ##
  ## Works similarly to bwrap's --dev option, except that:
  ## 
  ##   - /dev/core (symlink to /proc/kcore) is not present;
  ##     non-root programs cannot read kernel memory anyway
  ##   - /dev is materialized as subdirectory of / rather than as a tmpfs mount,
  ##     so that when / gets sealed to read-only at the end of setting up 
  ##     the sandbox, /dev also becomes read-only then.
  ##   - /dev/mqueue is mounted unconditionally. 
  ##     Few programs use POSIX message queues, but there is no security reason
  ##     to disable them, as long as the sandbox gets its own IPC namespace.
  ##     Unconditionally mounting (and creating the IPC namespace) avoids adding
  ##     extra command-line parameters to agent-box.
  ##     It is silently skipped if the kernel lacks POSIX message queues
  ##     (CONFIG_POSIX_MQUEUE=n).
  ##   - /dev/tty{-input,-output} may be present if stdin/stdout are TTY
  ##     devices (from the host) different from stderr.
  ## 
  ## For reference, POSIX requires only the following devices in /dev:
  ##   - /dev/console
  ##   - /dev/null
  ##   - /dev/tty
  ## See: https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap10.html
  ## 
  ## This proc returns whether at least one of stdin/stdout/stderr is 
  ## a terminal, detected as part of binding their device nodes.  
  ## That information is needed later on to decide whether terminal-related
  ## environment variables should be propagated to the sandbox.

  proc symlink(self: var seq[Op], target, dest: string) =
    self.add Op(kind: opSymlink, target: target, dest: dest)

  # Create top-level directory
  self.add Op(kind: opDir, dest: "/dev", dirPerm: UnixPermDefaultDir)

  for path in ["/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty"]:
    self.add Op(kind: opBind, src: path, dest: path, devices: true, optional: false)

  self.add Op(kind: opMqueue, dest: "/dev/mqueue")

  # Enable sandboxed programs to create pseudo-terminals
  self.add Op(kind: opDevpts, dest: "/dev/pts")
  self.symlink("pts/ptmx", "/dev/ptmx")

  # Conventional symlinks for the standard file descriptors
  self.symlink("/proc/self/fd", "/dev/fd")
  let stdFdPaths = ["/dev/stdin", "/dev/stdout", "/dev/stderr"]
  for fd, path in stdFdPaths:
    self.symlink("/proc/self/fd/" & $fd, path)

  # /dev/console is not the host's /dev/console.  It just points to the initial TTY,
  # if the sandbox is being started from an interactive terminal.  
  #
  # This device has two main purposes in a sandbox:
  #
  #  - ‘init’ (PID 1) processes might write status output to /dev/console 
  #    instead of polluting their child processes' stdout and stderr.
  #  - The C library function ttyname(3), which returns the path to a TTY device, 
  #    typically needs it.  Here is what goes on in the GNU C library:
  #    - The C library reads /proc/self/fd/N where N is the file descriptor being queried.
  #    - The initial TTY was created outside the sandbox, so its dev_t / ino_t does not 
  #      match anything inside the sandbox's /dev/pts.
  #    - The C library falls back to scanning /dev for a matching device node.
  #    - /dev/console has exactly the device node that matches.
  #    - Note that /dev/tty will not match since it is a separate device node
  #      from the kernel.
  # 
  # The above has been paraphrased from what Google Gemini said about this issue.
  # For more details:
  #
  #  - https://sourceware.org/pipermail/glibc-bugs/2017-October/039178.html
  #  - https://codebrowser.dev/glibc/glibc/sysdeps/posix/ttyname_r.c.html
  #  - https://github.com/containers/bubblewrap/blob/10041dc38b56305317862a0f69d61f8f2113f774/bubblewrap.c#L1488
  #
  # bwrap only maps stdout as the terminal device.  But stdin, stdout, stderr
  # can all be redirected, so we map the others too.

  # Cache results of isatty to avoid duplicate system calls
  var fdIsTty = default(array[0..2, bool])
  for fd in 0..2: fdIsTty[fd] = (posix.isatty(fd.cint) != 0)

  if any(fdIsTty, b => b):
    # Gather (dev_t, ino_t) for stdin/stdout/stderr
    var nodeInfo = default(array[0..2, (Dev, Ino)])
    for fd in 0..2:
      nodeInfo[fd] = if fdIsTty[fd]:
                       var st: Stat
                       check(fstat(fd.cint, st), "fstat", path=stdFdPaths[fd])
                       (st.st_dev, st.st_ino)
                     else:
                       (Dev(0), Ino(0))

    # If stdin/stdout/stderr is a TTY, bind /dev/console to it.
    #
    # If the TTYs behind the FDs are distinct, bind them under different names.
    # Since it is more common to redirect stdout away from the terminal but leave
    # stderr pointing to the terminal, than the other way around, we prefer stderr
    # for the title of /dev/console.  stdin, if distinct, is not bound as 
    # /dev/console since Linux applications conventionally only write to, and
    # not read from, the latter.
    #
    # Note also that we do not label the TTYs as /dev/ttyN since, conventionally, 
    # under Linux, /dev/ttyN means the Nth virtual console.

    let fd = if fdIsTty[2]: 2 elif fdIsTty[1]: 1 else: 0
    if fd != 0:
      self.add Op(kind: opBind, src: $posix.ttyname(fd.cint), dest: "/dev/console", devices: true)

    if fdIsTty[1] and fdIsTty[2] and nodeInfo[1] != nodeInfo[2]:
      self.add Op(kind: opBind, src: $posix.ttyname(1), dest: "/dev/tty-stdout", devices: true)
    
    if fdIsTty[0] and (fd == 0 or nodeInfo[0] != nodeInfo[fd]):
      self.add Op(kind: opBind, src: $posix.ttyname(0), dest: "/dev/tty-stdin", devices: true)

    return true

  return false

# ------------------------------------------------------------- Input files

proc parseBindSpec(s: string): (string, string) =
  ## "SRC=DEST", or just "PATH" for the same path inside and outside.
  let eq = s.find('=')
  if eq < 0: (s, s) else: (s[0 ..< eq], s[eq + 1 .. ^1])

# ------------------------------------------------------------- Command line

const usage = """
Usage: agent-box [OPTIONS] [--] [program args...]

  -E, --env-file PATH        File with settings for env. variables, one per
                             line, in the same forms as --env
  -r, --root                 Become root (UID=0) inside the sandbox
  -e, --env NAME[=VALUE]     Set another env. variable; just NAME passes
                             through agent-box's own value, if it has one
      --pid-env NAME         Set env. variable NAME to the program's PID, as
                             seen in the sandbox, e.g. LISTEN_PID or
                             SYSTEMD_EXEC_PID for systemd's socket activation
      --no-term-env          Do not pass on the env. var. TERM and COLORTERM 
                             even if running on a terminal or PTY.
  -m, --manifest PATH        File listing paths to mount
      --ro SRC[:DEST[:OPT]]  Bind-mount a path read-only
      --rw SRC[:DEST[:OPT]]  Bind-mount a path read/write
      --dev SRC[:DEST[:OPT]] Bind-mount a path for a device node
      --tmpfs DEST[:OPT]     Mount a new tmpfs
      --dir DEST[:OPT]       Create a directory
      --symlink TARGET:DEST[:OPT] Create a symbolic link
      --generate FILE        Generate FILE for the sandbox: /etc/passwd,
                             /etc/group, /etc/hosts or /etc/machine-id
      --chdir PATH           Change to the directory PATH before starting program
  -h, --host-name NAME       Set the host name in the sandbox.
  -N, --share-net            Share the network with the host, or outer sandbox.
      --no-init              Run the program itself as PID 1
      --stop-timeout SECONDS When the program exits, how long to wait for
                             other processes in the sandbox to exit after
                             SIGTERM, before they're killed (default: 5)
      --no-pid-ns            No PID namespace: agent-box sets up the sandbox in
                             its own process and becomes the program, without
                             a monitor or init process. Other processes
                             remain visible in /proc, but can't be signalled.
  -d, --dry-run              Show the sandbox plan instead of running it
      --version              Display the version of this software
      --help                 Display this help

When agent-box is PID 1 already (e.g. systemd's PrivatePIDs=yes), it uses
that PID namespace instead of creating one: no monitor, and it becomes
the init itself.
"""

## Command-line options as parsed by `parseCommandLine`.
type Options = object
  hostName: string
  root, shareNet, dryRun, noInit, noPidNs: bool
  noTermEnv: bool
  envFiles, manifests: seq[string]
  envSettings: seq[EnvSetting]
  finalDir: string
  ops: seq[Op]
  pidEnv: seq[string]
  stopTimeout: float
  command: seq[string]
  showVersion, showHelp: bool

proc parseCommandLine(progName: string, args: seq[string]): Options =
  ## Parse command-line arguments into a new instance `Options`.
  result.stopTimeout = 5

  var errorCount = 0
  var i = 0

  proc reportError(msg, arg: string) =
    inc errorCount
    reportCommandLineError(progName, i - 1, msg, arg)

  while i < args.len:
    var arg = args[i]
    inc i

    # Explicit separator between agent_box's options and the command
    if arg == "--":
      result.command = args[i .. ^1]
      break

    # First non-option starts the command; 
    # subsequent arguments, even if they start with '-', are not considered as 
    # options to agent-box but to the target command
    if not arg.startsWith('-') or arg == "-":
      result.command = args[i - 1 .. ^1]
      break

    # Separate name and value in "--name=value" form of option
    var inlineValue = ""
    var hasInlineValue = false
    var hasConsumedValue = false
    if arg.startsWith("--") and '=' in arg:
      let eq = arg.find('=')
      inlineValue = arg[eq + 1 .. ^1]
      hasInlineValue = true
      arg = arg[0 ..< eq]

    # Read the value associated to an option, if it takes one.  
    # May only be called at most once.
    #
    # When the required argument is missing, which can only
    # happen if there is a bare option at the end of all command-line
    # parameters, an error is reported to the user and this procedure
    # returns the empty string.  Check hasConsumedValue to distinguish
    # this condition from an actual empty string supplied by the user.
    # An explicit check is only required if parsing an empty string
    # would report further errors to the user, since the entire
    # parseCommandLine procedure would fail anyway.
    proc value(): string =
      assert not hasConsumedValue
      if hasInlineValue: 
        hasConsumedValue = true
        return inlineValue
      elif i >= args.len: 
        reportError("option requires an argument, but is missing", arg)
        return ""
      else:
        hasConsumedValue = true
        inc i
        return args[i - 1]

    case arg
    of "-E", "--env-file": result.envFiles.add value()
    of "-r", "--root": result.root = true
    of "-e", "--env": 
      let v = value()
      if not hasConsumedValue: break
      if not result.envSettings.tryAddEnvSetting(v):
        reportError("invalid environment variable setting", v)
    of "--pid-env":
      let v = value()
      if not hasConsumedValue: break
      if isValidEnvName(v): result.pidEnv.add(v)
      else: reportError("invalid environment variable name", v)

    of "--no-term-env": result.noTermEnv = true

    of "-m", "--manifest": result.manifests.add value()

    of "--chdir":
      result.finalDir = value()
      if not hasConsumedValue and result.finalDir == "":
        reportError("argument to --chdir may not be empty", arg)

    of "--ro", "--rw", "--dev", "--ro-bind", "--rw-bind", "--dev-bind", "--tmpfs", "--dir", "--symlink",
       "--generate":
      let v = value()
      if not hasConsumedValue: break
      var op: Op
      proc onError(_: int, _: int, msg: string) = reportError(msg, v)
      if tryParseCommandLineMountOp(arg, v, op, onError):
        # Position of the argument, as reportCommandLineError numbers them
        op.sourceLine = i
        result.ops.add(op)

    of "-h", "--host-name": result.hostName = value()
    of "-N", "--share-net": result.shareNet = true
    of "--stop-timeout":
      let v = value()
      if not hasConsumedValue: break
      try: result.stopTimeout = parseFloat(v)
      except ValueError: reportError("invalid number for --stop-timeout", v)
    of "--no-init": result.noInit = true
    of "--no-pid-ns": result.noPidNs = true
    of "-d", "--dry-run": result.dryRun = true
    of "--version": result.showVersion = true
    of "--help": result.showHelp = true
    else: 
      reportError("unknown option", arg)

    if hasInlineValue and not hasConsumedValue:
      reportError("option does not accept an argument", arg)

  # Stop the program if there are any problems with the arguments.
  # Note that --help (result.showHelp) is ignored if it is mixed with bad
  # options.  Linux programs are not consistent, but at least many
  # GNU tools like /bin/ls behaves the same as agent-box currently,
  # in this respect.
  if errorCount > 0:
    raiseProgramError(ExitCode.wrongCommandLine, "not proceeding because of errors on command line; see --help")

# ------------------------------------------------------------- Building the plan
#
# This part follows the old shell script closely, in the same order.

proc realId(id: uint32, mapFile: string): uint32 =
  ## The user (or group) we really are. When we are root of a user namespace
  ## that maps only one ID, e.g. under `unshare -r`, pasta, or specchio
  ## --root (or systemd's PrivatePIDs= in a user service), that's the
  ## ID outside, from the map: "0 1000 1" means we're really 1000.
  if id != 0: return id
  let fields = readFile(mapFile).splitWhitespace
  if fields.len == 3 and fields[0] == "0" and fields[2] == "1":
    return uint32(parseUInt(fields[1]))
  id

proc readProcFile(path: string, bufSize = 128): string =
  let fd = check(posix.open(path.cstring, O_RDONLY), "open", path=path)
  defer: discard posix.close(fd)
  var buffer = newString(bufSize)
  var pos = 0
  while true:
    if pos >= bufSize:
      raiseProgramError(ExitCode.unspecifiedError, "the file " & path & " is unexpectedly large")
    let count = posix.read(fd, buffer.beginStore(buffer.len, start=pos), buffer.len - pos)
    buffer.endStore()
    if count < 0: raiseSandboxError("read", path=path)
    if count == 0:
      buffer.setLen(pos)
      return buffer
    pos += count

proc checkUserDbFields(schema: GenerationSchema, fields: openArray[(string, string)]) =
  ## The file formats of /etc/passwd and /etc/group have no escaping: fields are
  ## separated by ':', and entries by newlines.  Anything else goes, as with
  ## names from NSS.  Fail, naming all the offending fields at once, if any
  ## of the (description, value) pairs cannot be represented.
  var bad: seq[string]
  for (what, value) in fields:
    if ':' in value or '\n' in value: bad.add(what)
  if bad.len > 0:
    raiseProgramError(ExitCode.invalidUserDb,
      bad.join(", ") & ": contains ':' or a newline, which " & $schema &
      " cannot represent; remove 'generate " & $schema & "' from the manifest " &
      "to not generate it")

proc generatePasswd(targetUid: Uid, targetGid: Gid, userInfo: UnixUserInfo): string =
  ## Contents of /etc/passwd for the target UID/GID for the sandbox.
  ## The user's name, home directory and shell are obtained from userInfo.
  assert userInfo.home.len != 0
  assert userInfo.shell.len != 0
  assert userInfo.userName.len != 0

  checkUserDbFields(genPasswd, [("user name (LOGNAME)", userInfo.userName),
                                ("home directory (HOME)", userInfo.home),
                                ("shell (SHELL)", userInfo.shell)])

  # Add entry for the root UID for compatibility with applications that assume
  # UID=0 is mapped to "root", even though the "root" user does not exist
  # in the final sandbox.  We omit this entry in the perverse case where a non-zero
  # UID is called "root".
  if targetUid != 0 and userInfo.userName != "root":
    result.add("root:x:0:0:Super User:/:/bin/sh\n")

  # Add the main entry for the sandbox user.
  let userDescription = if targetUid == 0: "Super User" else: "Normal User"
  result.add(userInfo.userName & ":x:" & $targetUid & ":" & $targetGid & ":" &
             userDescription & ":" & userInfo.home & ":" & userInfo.shell & "\n")

  # Add the entry for a foreign user from a filesystem bind-mount.
  if userInfo.userName != "nobody":
    let overflowUid = readProcFile("/proc/sys/kernel/overflowuid").strip()
    result.add("nobody:x:" & overflowUid & ":" & overflowUid & ":Unmapped User:/:/sbin/nologin\n")

proc generateGroup(targetUid: Uid, targetGid: Gid, userInfo: UnixUserInfo): string =
  ## Contents of /etc/group for the target GID for the sandbox.
  ## The group's name is obtained from userInfo.
  assert userInfo.groupName.len != 0

  checkUserDbFields(genGroup, [("group name", userInfo.groupName)])

  # As in generatePasswd.  (Keyed on the UID, as before the split: under --root,
  # the target UID and GID are both 0.)
  if targetUid != 0 and userInfo.groupName != "root":
    result.add("root:x:0:\n")
  result.add(userInfo.groupName & ":x:" & $targetGid & ":\n")

  if userInfo.groupName != "nobody":
    let overflowGid = readProcFile("/proc/sys/kernel/overflowgid").strip()
    result.add("nobody:x:" & overflowGid & ":\n")

proc buildConfig(progName: string, o: Options): Config =
  var c: Config
  c.progName = progName

  c.outerUid = geteuid()
  c.outerGid = getegid()
  c.shareNet = o.shareNet

  # Already PID 1 of a PID namespace, e.g. from systemd's PrivatePIDs=yes?
  # Then that namespace will do, and we can't mount a new /proc in it
  # anyway (it isn't owned by our user namespace)
  let isPid1 = getpid() == 1
  c.pidNs = not o.noPidNs and not isPid1
  let realUid = Uid(realId(uint32(getuid()), "/proc/self/uid_map"))
  let realGid = Gid(realId(uint32(getgid()), "/proc/self/gid_map"))
  if o.root:
    c.targetUid = 0; c.targetGid = 0
  else:
    c.targetUid = realUid; c.targetGid = realGid

  var errorCount = 0
  var userInfo: UnixUserInfo
  c.env = buildEnvironmentConfig(progName, o.envFiles, o.envSettings, userInfo, errorCount)

  # "fake root" gets different defaults for the Unix user and group name.
  # The user can still override LOGNAME.
  if o.root: 
    if userInfo.userName == "": userInfo.userName = "root"
    userInfo.groupName = "root"

  finalizeUnixUserInfo(realUid, realGid, userInfo, c.env)

  # Default host name if not set by the user
  # etcHostName is used for creating /etc/hosts below
  # c.hostName is used for setting the name in a new UTS namespace later;
  #   if c.hostName is empty then the UTS namespace will not be unshared
  var etcHostName: string
  if o.hostName == "":
    let origHostName = readFile("/proc/sys/kernel/hostname").strip()
    etcHostName = if o.shareNet: origHostName else: origHostName & "-agent-box"
    c.hostName = if o.shareNet: "" else: etcHostName
  else:
    etcHostName = o.hostName
    c.hostName = etcHostName

  # /proc needs special treatment: when not creating a PID namespace, the sandbox
  # cannot mount a new /proc but must bind the host's /proc.  (Actually, even
  # when creating a PID namespace, the host's /proc must be visible at the time
  # of creating the sandbox's /proc, because of the kernel's deliberate security 
  # check: the sandbox is not allowed to have a new /proc that the host did not 
  # already expose.)
  let procOp = if c.pidNs: Op(kind: opProc, dest: "/proc")
               else:       Op(kind: opBind, src: "/proc", dest: "/proc",
                              readOnly: false, optional: false)
  c.ops.add(procOp)

  let hasTerminal = c.ops.addBasicDev()

  # Implicitly pass on environment variables for terminal
  if hasTerminal and not o.noTermEnv and not userInfo.hasTerminal:
    for envName in ["TERM", "COLORTERM" ]:
      if existsEnv(envName): c.env.add (envName, getEnv(envName))


  # The user may mount over what agent-box has mounted so far, without `override`
  for op in c.ops.mitems: op.implicit = true

  # Populate parameters for systemd-style parameter expansion when parsing manifests
  let paramSubst = ParamSubst(home: "/" & userInfo.home.strip(chars={'/'}), 
                              userName: userInfo.userName,
                              userId: c.targetUid,
                              tmpDir: "/" & userInfo.tmpDir.strip(chars={'/'}))

  # Which files the manifests and command line asked to generate, and where,
  # to reject duplicates
  var generated: array[low(GenerationSchema)..high(GenerationSchema), bool]
  var generatedAt: array[low(GenerationSchema)..high(GenerationSchema), string]

  proc checkGenerate(op: Op, location: string): string =
    ## Record that `op` (opGenerate), at `location`, asks to generate its file.
    ## Returns an error message if the file was asked for already, else "".
    if generated[op.schema]:
      return "generate " & $op.schema & " specified more than once; first at " &
             generatedAt[op.schema]
    generated[op.schema] = true
    generatedAt[op.schema] = location

  for inputFileId in low(o.manifests)..high(o.manifests):
    let manifestPath = o.manifests[inputFileId]

    proc onError(line: int, column: int, msg: string) =
      inc errorCount
      reportInputFileError(progName, manifestPath, line, column, msg)

    let items = parseManifest(manifestPath, paramSubst, onError)
    for op in items:
      let location = manifestPath & "(" & $op.sourceLine & ")"
      if op.kind == opExec:
        c.setupCommands.add SetupCommand(argv: op.argv, location: location)
        continue
      if op.kind == opGenerate:
        let msg = checkGenerate(op, location)
        if msg != "":
          onError(op.sourceLine, 0, msg)
          continue
      c.ops.add(op)

  for op in o.ops:
    if op.kind == opGenerate:
      let msg = checkGenerate(op, "<cmd-line>(" & $op.sourceLine & ")")
      if msg != "":
        inc errorCount
        reportCommandLineError(progName, op.sourceLine - 1, msg, "")
        continue
    c.ops.add(op)

  if errorCount > 0:
    raiseProgramError(ExitCode.manifestError, "stopping after above errors in inputs")

  # Resolve the pseudo-operation `generate` into the files' contents, in place,
  # so that the files are created in the order that the manifests (and then the
  # command line) put them.
  # This happens here, before anything is set up, so that problems (e.g. a user
  # name that /etc/passwd cannot represent) are reported up front.
  for op in c.ops.mitems:
    if op.kind != opGenerate: continue
    let content = case op.schema
      of genPasswd: generatePasswd(c.targetUid, c.targetGid, userInfo)
      of genGroup: generateGroup(c.targetUid, c.targetGid, userInfo)
      of genHosts: "127.0.0.1   localhost " & etcHostName & "\n" &
                   "::1         localhost " & etcHostName & "\n"
      of genMachineId: readFile("/proc/sys/kernel/random/uuid").strip.replace("-", "") & "\n"
    op = Op(kind: opFile, dest: $op.schema, content: content, fileMode: UnixPermDefaultFile)

  c.command = o.command
  if c.command.len == 0: c.command = @[userInfo.shell, "-l"]

  c.useInit = not o.noInit and (c.pidNs or isPid1)
  c.stopTimeout = o.stopTimeout
  c.pidEnv = o.pidEnv
  c.finalDir = o.finalDir

  return c

# ------------------------------------------------------------- Inside the sandbox

proc writeProcFile(path, data: string) =
  ## One write(2), as /proc/PID/uid_map etc. require.
  let fd = check(posix.open(path.cstring, O_WRONLY), "open", path=path)
  defer: discard posix.close(fd)
  check(posix.write(fd, data.cstring, data.len), "write", path=path)

proc mapIds(insideUid, outsideUid: Uid, insideGid, outsideGid: Gid) =
  writeProcFile("/proc/self/setgroups", "deny")
  writeProcFile("/proc/self/uid_map", $insideUid & " " & $outsideUid & " 1")
  writeProcFile("/proc/self/gid_map", $insideGid & " " & $outsideGid & " 1")

# ------------------------------------------------------------- Explaining namespace failures
#
# The kernel says why creating namespaces failed only through errno, which is
# ambiguous (EINVAL is also for invalid combinations of flags), so after a
# failure, look in /proc for the likely cause, to tell the user.

const namespaceKinds = [(CLONE_NEWUSER, "user", "CONFIG_USER_NS"),
                        (CLONE_NEWNS, "mnt", ""), (CLONE_NEWIPC, "ipc", "CONFIG_IPC_NS"),
                        (CLONE_NEWCGROUP, "cgroup", "CONFIG_CGROUPS"),
                        (CLONE_NEWNET, "net", "CONFIG_NET_NS"),
                        (CLONE_NEWUTS, "uts", "CONFIG_UTS_NS"), (CLONE_NEWPID, "pid", "CONFIG_PID_NS")]

proc readSysctl(path: string): string =
  try: readFile(path).strip() except IOError: ""

proc userNamespacePolicyNote(): string =
  ## Why the system might not let us create (usable) user namespaces
  if readSysctl("/proc/sys/kernel/unprivileged_userns_clone") == "0":
    "unprivileged user namespaces are disabled (sysctl kernel.unprivileged_userns_clone)"
  elif readSysctl("/proc/sys/kernel/apparmor_restrict_unprivileged_userns") == "1":
    "unprivileged user namespaces are restricted by AppArmor " &
      "(sysctl kernel.apparmor_restrict_unprivileged_userns); " &
      "agent-box needs an AppArmor profile that allows userns"
  else:
    "creating user namespaces might be blocked by a security policy, " &
      "or by a seccomp filter (as in many containers)"

proc namespaceFailureNote(flags: int): string =
  ## Explanation for unshare/clone with `flags` failing.  errno is preserved.
  let err = errno
  defer: errno = err
  var missing, disabled: seq[string]
  for (flag, name, config) in namespaceKinds:
    if (flags and flag) == 0: continue
    if config != "" and not symlinkExists("/proc/self/ns/" & name):
      missing.add(name & " (" & config & ")")
    if readSysctl("/proc/sys/user/max_" & name & "_namespaces") == "0":
      disabled.add("user.max_" & name & "_namespaces")
  if err == EINVAL and missing.len > 0:
    "the kernel does not support these namespaces: " & missing.join(", ")
  elif err == ENOSPC and disabled.len > 0:
    "namespaces disabled by sysctl " & disabled.join(", ")
  elif err == ENOSPC:
    "limit on the number of namespaces reached (see sysctls user.max_*_namespaces)"
  elif err == EPERM or err == EACCES:
    userNamespacePolicyNote()
  else: ""

proc bringUpLoopback() =
  let s = check(cint(socket(AF_INET, SOCK_DGRAM, 0)), "socket")
  defer: discard posix.close(SocketHandle(s))
  var ifr: IfReq
  ifr.name[0] = 'l'; ifr.name[1] = 'o'
  check(linux.ioctl(s, SIOCGIFFLAGS, addr ifr), "ioctl", "SIOCGIFFLAGS lo")
  ifr.flags = ifr.flags or IFF_UP
  check(linux.ioctl(s, SIOCSIFFLAGS, addr ifr), "ioctl", "SIOCSIFFLAGS lo")

proc setUpSandbox(c: var Config): string =
  ## Set up the sandbox, as root of ns1, up to switching to its new root.
  ## Returns the directory that the program is to start in (see enterSandbox),
  ## which must be found out before the host's filesystem goes away.
  ##
  ## Afterwards, the set-up programs run (runSetupCommands), and then
  ## enterSandbox finishes.

  # In ns1, become root
  try:
    mapIds(0, c.outerUid, 0, c.outerGid)
  except SandboxError as e:
    # AppArmor on Ubuntu lets the user namespace be created, but without
    # the capabilities to set it up
    if e.errorCode.cint in [EPERM, EACCES]: e.note = userNamespacePolicyNote()
    raise

  if c.hostName != "":
    check(sethostname(c.hostName.cstring, csize_t(c.hostName.len)), "sethostname")

  # Bring up brand-new (unshared) network if requested
  if not c.shareNet:
    bringUpLoopback()
    writeProcFile("/proc/sys/net/ipv4/ip_unprivileged_port_start", "0")
    writeProcFile("/proc/sys/net/ipv4/ping_group_range", "0 0")

  # Don't propagate our mounts back to the host
  check(mount(nil, "/", nil, MS_SLAVE or MS_REC, nil), "mount", "setting as slave mount", path="/")

  # The new root, on a tmpfs, is built while the host's filesystem is still the
  # process's root, so that bind sources can be opened by their paths on the host.
  # It is referred to by `newRoot`, and destination paths are resolved within it
  # (see fs_utils.nim), so that nothing on the host can interfere with them.
  # (See notes/open-tree.md.)
  #
  # The new root is a detached mount (attached nowhere) while it is built.
  # Mounting onto a detached mount requires Linux 6.15.  On older kernels, the
  # new root is attached to a temporary directory in TMPDIR (or /tmp) instead, in
  # this process's mount namespace only, and the directory is removed afterwards.
  let origCwd = if c.finalDir != "": c.finalDir else: getCurrentDir()
  result = origCwd
  let newRoot = createFs("tmpfs", MOUNT_ATTR_NOSUID or MOUNT_ATTR_NODEV, "mode=0755", "/")
  defer: discard posix.close(newRoot)

  var stagingParentFd: cint = -1          # directory containing the temporary directory
  var stagingName, stagingParent: string
  if not canMountOnDetached():
    stagingParent = getEnv("TMPDIR")
    if stagingParent == "": stagingParent = "/tmp"
    stagingParentFd = check(posix.open(stagingParent.cstring, O_PATH or O_DIRECTORY or O_CLOEXEC),
                            "open", "opening directory for staging the new root", path=stagingParent)
    stagingName = createUniqueDirAt(stagingParentFd, "agent-box.", pathForErrors=stagingParent)
    check(syscall(SYS_move_mount, newRoot, "".cstring, stagingParentFd, stagingName.cstring,
                  MOVE_MOUNT_F_EMPTY_PATH), "move_mount", "staging new root",
          path=stagingParent & "/" & stagingName)
  defer:
    if stagingParentFd >= 0: discard posix.close(stagingParentFd)

  # Apply the mount/filesystem operations in the new root.
  try:
    try:
      var ownMounts: HashSet[MountId]
      for op in c.ops: op.applyOp(newRoot, ownMounts)
    except SandboxError as e:
      reportSandboxError(c.progName, e[])
      raiseProgramError(ExitCode.mountError, "stopping after encountering errors in setting up filesystem")
  except CatchableError:
    # Don't leave the temporary directory behind on the host.  It is still the
    # mount point of the new root, so that has to be unmounted first.
    if stagingParentFd >= 0:
      discard umount2((stagingParent & "/" & stagingName).cstring, MNT_DETACH)
      discard unlinkat(stagingParentFd, stagingName.cstring, AT_REMOVEDIR)
    raise

  # Switch to the new root.
  #
  # If the new root is detached (Linux 6.15+), it is attached over the host's root
  # first.
  #
  # Next, note the kernel *can* distinguish between a given directory — in
  # particular, "/" — and some attached mount over it, even though they are named
  # with the same apparent path string.  (The kernel can be precise with various
  # LOOKUP_* flags.)  With fchdir(newRoot), the kernel understands that a subsequent
  # "." refers to the attached mount and not the original "/".
  # 
  # So then, pivot_root(".", ".") swaps the roles of the two roots, i.e. the
  # sandbox's root becomes "/", while the host's original root becomes the attached
  # mount which is unmounted right afterwards.
  #
  # This code pattern is documented in the manual page pivot_root(2); it obviates
  # having to use another temporary directory to stage the new root.
  if stagingParentFd < 0:
    check(syscall(SYS_move_mount, newRoot, "".cstring, AT_FDCWD, "/".cstring,
                  MOVE_MOUNT_F_EMPTY_PATH), "move_mount", "attaching new root", path="/")
  check(fchdir(newRoot), "fchdir", "changing to new root")
  check(syscall(SYS_pivot_root, ".".cstring, ".".cstring), "pivot_root")
  check(umount2(".", MNT_DETACH), "umount2", "unmounting old root")
  check(chdir("/"), "chdir", path="/")

  # The temporary directory is no longer a mount point, so it can be removed
  # (through the descriptor, as the host's filesystem is no longer visible)
  if stagingParentFd >= 0:
    check(unlinkat(stagingParentFd, stagingName.cstring, AT_REMOVEDIR), "unlinkat",
          "removing temporary directory for staging the new root",
          path=stagingParent & "/" & stagingName)

  # No typing into the user's terminal (see process.nim).  Done here, rather
  # than in enterSandbox, so that it covers the set-up programs too.
  blockTerminalInjection()

proc enterSandbox(c: Config, origCwd: string) =
  ## Lock the sandbox set up by setUpSandbox, and enter it as the target user,
  ## ready to start the program in `origCwd`.

  # Lock the new root filesystem to read-only
  check(mount(nil, "/", nil, MS_REMOUNT or MS_BIND or MS_RDONLY or MS_NOSUID or MS_NODEV,
              nil), "mount", "re-mounting as read-only", path="/")

  # ns2: the target user, with all mounts locked (see the top of this file)
  check(unshare(CLONE_NEWUSER or CLONE_NEWNS), "unshare", "ns2")
  mapIds(c.targetUid, 0, c.targetGid, 0)

  discard clearenv()
  var home = ""
  for (name, value) in c.env: 
    putEnv(name, value)
    if name == "HOME": home = value

  # Current directory from the host might not exist in the sandbox.
  # If it does not, try what HOME points to, unless the user explicitly
  # specified --chdir.  If that does not work, report the error since
  # HOME was supposed to be set properly.
  if chdir(origCwd.cstring) < 0:
    if errno != ENOENT or c.finalDir != "":
      raiseSandboxError("chdir", "changing current directory to start sandbox", origCwd)
    if chdir(home.cstring) < 0:
      if errno != ENOENT: 
        raiseSandboxError("chdir", "changing current directory to start sandbox", home)
      raiseProgramError(ExitCode.invalidHome, "HOME directory does not exist in the sandbox")

# ------------------------------------------------------------- Set-up programs

proc runSetupCommand(c: Config, cmd: SetupCommand, signalsBlocked: bool,
                     waitSet: var Sigset, origMask: Sigset) =
  ## Run one set-up program, and wait for it to exit.  Fail if it does not
  ## exit successfully.
  ##
  ## It runs as root of ns1, so it can still change anything about the
  ## sandbox: the mounts are not locked yet, and the root is still writable.
  ## Hence nothing it starts may outlive it, or the sandboxed program, whose
  ## UID is the same as far as the kernel is concerned, could take over such
  ## a process.  So it runs as PID 1 of a new PID namespace: when it exits,
  ## the kernel kills everything left in that namespace, and no process can
  ## leave a PID namespace.  (Process groups and sessions can be left.)
  ##
  ## It also runs in a new session, without a controlling terminal, with
  ## standard input from /dev/null, in "/", with the sandbox's environment.
  ## Standard output and error are left alone, for its messages.
  ##
  ## If `signalsBlocked`, signals that we would forward (see process.nim)
  ## wait in `waitSet`; one arriving means the user wants to stop, so the
  ## set-up program is killed, and setting up fails.

  # The child finds out whether we died before its PDEATHSIG was set
  # by reading from this pipe: EOF means we're gone.  (As in main.)
  var alivePipe: array[2, cint]
  check(pipe2(alivePipe, O_CLOEXEC or O_NONBLOCK), "pipe2")

  let envStrings = c.env.mapIt(it[0] & "=" & it[1])
  let pid = Pid(syscall(SYS_clone, clong(CLONE_NEWPID or SIGCHLD), nil, nil, nil, nil))
  if pid < 0:
    raiseSandboxError("clone", "starting set-up program " & cmd.location, path=cmd.argv[0])

  if pid == 0:
    try:
      discard prctl(PR_SET_PDEATHSIG, SIGKILL)
      discard posix.close(alivePipe[1])
      var b: char
      if posix.read(alivePipe[0], addr b, 1) == 0: exitnow(1)
      discard posix.close(alivePipe[0])
      check(setsid(), "setsid")
      let null = check(posix.open("/dev/null", O_RDONLY or O_CLOEXEC), "open", path="/dev/null")
      check(dup2(null, 0), "dup2", path="/dev/null")
      check(chdir("/"), "chdir", path="/")
      var mask = origMask
      var unused: Sigset
      check(sigprocmask(SIG_SETMASK, mask, unused), "sigprocmask")
      let argv = allocCStringArray(cmd.argv)
      let envp = allocCStringArray(envStrings)
      discard execve(argv[0], argv, envp)
      raiseSandboxError("execve", "set-up program " & cmd.location, path=cmd.argv[0])
    except CatchableError as e:
      exitOnCatchableError(c.progName, e)

  discard posix.close(alivePipe[0])
  defer: discard posix.close(alivePipe[1])

  var status: cint
  var interruptedBy: cint = 0
  if signalsBlocked:
    while true:
      let r = waitpid(pid, status, WNOHANG)
      if r == pid: break
      if r < 0 and errno != EINTR: raiseSandboxError("waitpid")
      var info: SigInfo
      let sig = sigwaitinfo(waitSet, info)
      if sig < 0:
        if errno == EINTR: continue
        raiseSandboxError("sigwaitinfo")
      if sig != SIGCHLD and interruptedBy == 0:
        # PID 1 of its namespace: only SIGKILL is sure to reach it from here
        interruptedBy = sig
        discard kill(pid, SIGKILL)
  else:
    while waitpid(pid, status, 0) < 0:
      if errno != EINTR: raiseSandboxError("waitpid")

  let what = "set-up program " & cmd.location & " " & cmd.argv[0]
  if interruptedBy != 0:
    raiseProgramError(ExitCode.setupError, what & ": killed after receiving signal " & $interruptedBy)
  if WIFSIGNALED(status):
    raiseProgramError(ExitCode.setupError, what & ": terminated by signal " & $WTERMSIG(status))
  if WEXITSTATUS(status) != 0:
    raiseProgramError(ExitCode.setupError, what & ": exited with status " & $WEXITSTATUS(status))

proc runSetupCommands(c: Config, signalsBlocked: bool, waitSet: var Sigset, origMask: Sigset) =
  ## Run the set-up programs one after another, in the order given.
  for cmd in c.setupCommands:
    runSetupCommand(c, cmd, signalsBlocked, waitSet, origMask)

# ------------------------------------------------------------- Main

proc main(progName: string, args: seq[string]) =

  let o = parseCommandLine(progName, args)
  if o.showHelp or o.showVersion:
    if o.showVersion:
      echo "agent-box " & $GitVersion
    if o.showHelp:
      stdout.write(usage)
    return

  var c = buildConfig(progName, o)

  if o.dryRun:
    echo "host name: ", c.hostName, ", uid/gid: ", c.targetUid, "/", c.targetGid
    for op in c.ops: echo op
    for cmd in c.setupCommands: echo "exec ", cmd.argv, " (", cmd.location, ")"
    for (n, v) in c.env: echo "env ", n, "=", v
    for name in c.pidEnv: echo "env ", name, "=<PID of the program>"
    echo "exec: ", c.command, (if c.useInit: ", under our init" else: "")
    return

  var flags = CLONE_NEWUSER or CLONE_NEWNS or CLONE_NEWIPC or CLONE_NEWCGROUP
  if not c.shareNet: flags = flags or CLONE_NEWNET
  if c.hostName != "": flags = flags or CLONE_NEWUTS

  # Before the sandbox exists, so that the monitor, if any, is inside the
  # domain too (see confineScope in process.nim)
  confineScope()

  # Signals that arrive now wait until we're ready to forward them
  var origMask: Sigset
  var waitSet: Sigset
  if c.useInit or c.pidNs: waitSet = blockSignals(origMask)

  if not c.pidNs:
    # Become the sandbox: whoever started us keeps our PID, and their
    # signals, Ctrl-C, and wait() go straight to the init or the program.
    try:
      if unshare(cint(flags)) < 0: raiseSandboxError("unshare", namespaceFailureNote(flags))
      let origCwd = setUpSandbox(c)
      runSetupCommands(c, c.useInit, waitSet, origMask)
      enterSandbox(c, origCwd)
      if c.useInit: runInit(c.command, c.pidEnv, c.stopTimeout, waitSet, origMask)
      execCommand(c.command, c.pidEnv)
    except CatchableError as e:
      exitOnCatchableError(progName, e)

  # The child finds out whether we died before its PDEATHSIG was set
  # by reading from this pipe: EOF means we're gone.
  var deathPipe: array[2, cint]
  check(pipe2(deathPipe, O_CLOEXEC or O_NONBLOCK), "pipe2")

  flags = flags or CLONE_NEWPID or SIGCHLD.int
  let pid = Pid(syscall(SYS_clone, clong(flags), nil, nil, nil, nil))
  if pid < 0: raiseSandboxError("clone", namespaceFailureNote(flags))

  if pid == 0:
    # Child: becomes the sandbox, as PID 1 of the new PID namespace
    try:
      discard prctl(PR_SET_PDEATHSIG, SIGKILL)
      discard posix.close(deathPipe[1])
      var b: char
      if posix.read(deathPipe[0], addr b, 1) == 0: exitnow(1)
      discard posix.close(deathPipe[0])
      let origCwd = setUpSandbox(c)
      runSetupCommands(c, true, waitSet, origMask)
      enterSandbox(c, origCwd)
      if c.useInit: runInit(c.command, c.pidEnv, c.stopTimeout, waitSet, origMask)
      var unused: Sigset
      check(sigprocmask(SIG_SETMASK, origMask, unused), "sigprocmask")
      execCommand(c.command, c.pidEnv)
    except CatchableError as e:
      exitOnCatchableError(progName, e)

  # Parent: the monitor. It keeps the pipe's write end open: the child
  # sees EOF on the read end only once we're gone.
  dropInherited([deathPipe[1]])
  cExit(supervise(pid, waitSet, asInit = false,
                  sandboxPidNs = openPidNamespace(pid)))

# nim's cmdline.getAppFilename resolves symbolic links etc. which we do not want.
# We just want argv[0] from C, to report the name of the command as the user
# executed it.
let progName = cmdline.paramStr(0)

try:
  main(progName, cmdline.commandLineParams())
except CatchableError as e:
  exitOnCatchableError(progName, e)
