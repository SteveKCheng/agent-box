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

import std/[cmdline, os, posix, sequtils, strutils, sugar]
import ./linux
import ./process
import ./failure
import ./mount
import ./manifest

type EnvSetting = tuple[name: string, value: string]

## Internal configuration of agent-box.
## 
## Some members are duplicated from [Config], and get their values copied.
## The internal configuration is semantically separate from the front-end options.
type Config = object
    progName: string
    ops: seq[Op]
    env: seq[EnvSetting]
    command: seq[string]          # arguments vector to program to exec
    hostName: string
    shareNet: bool
    pidNs: bool                   # create a PID namespace (and a monitor)
    targetUid, targetGid: Uid     # UID, GID inside the sandbox
    outerUid, outerGid: Uid       # UID, GID from outside, where agent-box runs
    useInit: bool                 # run our init as PID 1 (see runInit)
    stopTimeout: float            # init: seconds to wait for leftover processes
    pidEnv: seq[string]           # variables to set to the command's PID

proc roBind(c: var Config, src: string, dest = "", optional = true) =
  c.ops.add Op(kind: opBind, src: src, dest: (if dest == "": src else: dest),
               readOnly: true, optional: optional)
proc rwBind(c: var Config, src: string, dest = "", optional = true) =
  c.ops.add Op(kind: opBind, src: src, dest: (if dest == "": src else: dest),
               optional: optional)
proc devBind(c: var Config, path: string, optional = true) =
  c.ops.add Op(kind: opBind, src: path, dest: path, devices: true, optional: optional)
proc tmpfs(c: var Config, dest: string, mode = UnixPermDefaultDir) =
  c.ops.add Op(kind: opTmpfs, dest: dest, tmpFsPerm: mode, size: -1)
proc dir(c: var Config, dest: string, mode = UnixPermDefaultDir) =
  c.ops.add Op(kind: opDir, dest: dest, dirPerm: mode)
proc symlink(c: var Config, target, dest: string) =
  c.ops.add Op(kind: opSymlink, target: target, dest: dest)
proc file(c: var Config, dest, content: string, mode = 0o444) =
  c.ops.add Op(kind: opFile, dest: dest, content: content, fileMode: mode)

proc addBasicDev(c: var Config) =
  ## A minimal /dev that's required to run basic programs in Linux.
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
  ##   - /dev/ttyN (for N=0,2) may be present if stdin/stderr are TTY
  ##     devices (from the host) different from stdout.
  ## 
  ## For reference, POSIX requires only the following devices in /dev:
  ##   - /dev/console
  ##   - /dev/null
  ##   - /dev/tty
  ## See: https://pubs.opengroup.org/onlinepubs/9799919799/basedefs/V1_chap10.html

  c.dir("/dev")
  
  for node in ["/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty"]:
    c.devBind(node, optional = false)

  # Enable sandboxed programs to create pseudo-terminals
  c.ops.add Op(kind: opDevpts, dest: "/dev/pts")
  c.symlink("pts/ptmx", "/dev/ptmx")

  # Conventional symlinks for the standard file descriptors
  c.symlink("/proc/self/fd", "/dev/fd")
  let stdFdPaths = ["/dev/stdin", "/dev/stdout", "/dev/stderr"]
  for fd, path in stdFdPaths:
    c.symlink("/proc/self/fd/" & $fd, path)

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
      c.ops.add Op(kind: opBind, src: $posix.ttyname(fd.cint), dest: "/dev/console", devices: true)

    if fdIsTty[1] and fdIsTty[2] and nodeInfo[1] != nodeInfo[2]:
      c.ops.add Op(kind: opBind, src: $posix.ttyname(1), dest: "/dev/tty-stdout", devices: true)
    
    if fdIsTty[0] and (fd == 0 or nodeInfo[0] != nodeInfo[fd]):
      c.ops.add Op(kind: opBind, src: $posix.ttyname(0), dest: "/dev/tty-stdin", devices: true)

  c.ops.add Op(kind: opMqueue, dest: "/dev/mqueue")

# ------------------------------------------------------------- Input files

proc isValidEnvName(s: string): bool =
  s.len > 0 and s[0] in IdentStartChars and s.allCharsInSet(IdentChars)

proc tryAddEnvSetting(env: var seq[EnvSetting], s: string): bool =
  ## Parse an environment setting specified by the user.
  ## 
  ## The user input is of the form "NAME=VALUE", or just "NAME" to pass 
  ## through the value inherited by the agent-box process.  If no value
  ## exists, the variable stays unset in the sandbox (rather than
  ## set but empty), as with `docker run -e NAME`.
  ## 
  ## Returns true on success, false on parsing failure.
  let eq = s.find('=')
  let name = if eq < 0: s else: s[0 ..< eq]
  if not isValidEnvName(name):
    return false
  if eq >= 0: env.add (name, s[eq + 1 .. ^1])
  elif existsEnv(name): env.add (name, getEnv(name))
  return true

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
  -m, --manifest PATH        File listing paths to mount
      --ro-bind SRC[=DEST]   Bind-mount a path read-only
      --rw-bind SRC[=DEST]   Bind-mount a path read/write
  -h, --host-name NAME       Set the host name in the sandbox.
  -N, --share-net            Share the network with the host, or outer sandbox.
  -H, --generate-etc-hosts   Generate the file /etc/hosts with the configured
                             host name of the sandbox.
      --workspace DIR        Directory mounted as the home directory
                             (default: /var/sandboxes/default-workspace)
      --no-init              Run the program itself as PID 1
      --stop-timeout SECONDS When the program exits, how long to wait for
                             other processes in the sandbox to exit after
                             SIGTERM, before they're killed (default: 5)
      --no-pid-ns            No PID namespace: agent-box sets up the sandbox in
                             its own process and becomes the program, without
                             a monitor or init process. Other processes
                             remain visible in /proc, but can't be signalled.
  -d, --dry-run              Show the sandbox plan instead of running it
      --help                 Show this help

When agent-box is PID 1 already (e.g. systemd's PrivatePIDs=yes), it uses
that PID namespace instead of creating one: no monitor, and it becomes
the init itself.
"""

## Command-line options as parsed by `parseCommandLine`.
type Options = object
  hostName, workspace: string
  root, shareNet, generateEtcHosts, dryRun, noInit, noPidNs: bool
  envFiles, manifests: seq[string]
  envSettings: seq[EnvSetting]
  pidEnv: seq[string]
  stopTimeout: float
  roBinds, rwBinds: seq[(string, string)]
  command: seq[string]

proc parseCommandLine(progName: string, args: seq[string], showUsage: out bool): Options =
  ## Parse command-line arguments into a new instance `Options`.
  result.workspace = "/var/sandboxes/default-workspace"
  result.stopTimeout = 5

  showUsage = false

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
      return

    # First non-option starts the command; 
    # subsequent arguments, even if they start with '-', are not considered as 
    # options to agent-box but to the target command
    if not arg.startsWith('-') or arg == "-":
      result.command = args[i - 1 .. ^1]
      return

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
    of "-m", "--manifest": result.manifests.add value()
    of "--ro-bind": result.roBinds.add parseBindSpec(value())
    of "--rw-bind": result.rwBinds.add parseBindSpec(value())
    of "-h", "--host-name": result.hostName = value()
    of "-H", "--generate-etc-hosts": result.generateEtcHosts = true
    of "-N", "--share-net": result.shareNet = true
    of "--workspace": result.workspace = value()
    of "--stop-timeout":
      let v = value()
      if not hasConsumedValue: break
      try: result.stopTimeout = parseFloat(v)
      except ValueError: reportError("invalid number for --stop-timeout", v)
    of "--no-init": result.noInit = true
    of "--no-pid-ns": result.noPidNs = true
    of "-d", "--dry-run": result.dryRun = true
    of "--help": showUsage = true
    else: 
      reportError("unknown option", arg)

    if hasInlineValue and not hasConsumedValue:
      reportError("option does not accept an argument", arg)

  # Stop the program if there are any problems with the arguments.
  # Note that --help (showUsage) is ignored if it is mixed with bad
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

## Basic information about the Unix user to be constructed in the sandbox.
## 
## This information is initially extracted from the overrides of environment 
## variables HOME, SHELL, LOGNAME specified to agent-box: see 
## `buildEnvironmentConfig`.
## 
## For any one that is not overridden, the value from the host's user database 
## is read.  Typically, the user database is /etc/passwd.  But if the host is 
## also a sandbox, that file might not exist; and POSIX, strictly speaking,
## does not require its existence.
## 
## If the user database is not present, agent-box tries reading from its own
## environment.  (This choice is not preferred since the guiding principle
## of agent-box is that potentially-sensitive items like $HOME should be 
## explicitly whitelisted.  Of course, here, the real guard against leakage is
## to not mount the host's $HOME at all, but it is still surprising behavior
## for agent-box inherited a $HOME setting pointing to a non-existent 
## directory in the sandbox.)
## 
## If even agent-box's environment does not supply the necessary settings,
## some hard-coded defaults are used.
## 
## The real user's name from the host's user database is not read at all;
## putting it in the sandbox may violate the user's privacy.
## 
type UnixUserInfo = object
  home: string     ## home directory
  shell: string    ## preferred log-in shell
  name: string     ## Unix name of the user

proc buildEnvironmentConfig(progName: string, 
                            o: Options, 
                            userInfo: out UnixUserInfo,
                            errorCount: var int): seq[EnvSetting] =
  ## Parse environment settings from command line and files.
  ##
  ## Except for a few special environment variables, 
  ## none of them are inherited by default.
  ##
  ## POSIX (see https://pubs.opengroup.org/onlinepubs/9699919799/basedefs/V1_chap08.html)
  ## appears to say these variables are required for a working system:
  ##
  ##  - HOME, LOGNAME: "The system shall initialize this variable…"
  ##  - SHELL: "This variable shall represent a pathname of the user's preferred command language interpreter. "
  ##  - TERM: "This variable shall represent the terminal type for which output is to be prepared."
  ## 
  ## The env. variables HOME, SHELL, LOGNAME are specifically extracted out by this
  ## procedure, because they are needed for the other steps in constructing
  ## the sandbox.  This extraction is the first step as described in the documentation
  ## for UnixUserInfo.
  
  var env = newSeq[EnvSetting]()

  # Add first, so it may be overridden by user
  env.add ("TERM", getEnv("TERM"))

  for inputPath in o.envFiles:
    for (row, line) in configLines2(inputPath): 
      if not env.tryAddEnvSetting(line):
        inc errorCount
        reportInputFileError(progName, inputPath, row, 0, "invalid environment variable setting")

  # Environment settings from command-line options override those in files
  env.add o.envSettings

  userInfo = default(UnixUserInfo)
  for entry in env:
    case entry.name:
      of "HOME": userInfo.home = entry.value
      of "SHELL": userInfo.shell = entry.value
      of "LOGNAME": userInfo.name = entry.value

  return env

proc finalizeUnixUserInfo(realUid: Uid, userInfo: var UnixUserInfo, env: var seq[EnvSetting]) =
  ## Calculates and sets defaults for UnixUserInfo, if the user has not given
  ## explicit overrides to agent-box.  See the documentation for UnixUserInfo.

  let pw = getpwuid(realUid)

  let resolvedHome = 
    if userInfo.home != "": userInfo.home
    elif pw != nil: $pw.pw_dir
    else: getEnv("HOME")
  if resolvedHome == "":
    raiseProgramError(ExitCode.invalidHome, "cannot determine home directory for sandbox; set HOME manually")
  elif not isAbsolute(resolvedHome):
    raiseProgramError(ExitCode.invalidHome, "HOME directory is a relative path; it must be absolute")
  elif resolvedHome == "/":
    raiseProgramError(ExitCode.invalidHome, "HOME directory resolves to /; refusing to mount over the root")

  var resolvedName =
    if userInfo.name != "": userInfo.name
    elif pw != nil: $pw.pw_name
    else: getEnv("LOGNAME")
  if resolvedName == "": resolvedName = "user"

  var resolvedShell = 
    if userInfo.shell != "": userInfo.shell
    elif pw != nil: $pw.pw_shell
    else: getEnv("SHELL")
  if resolvedShell == "": resolvedShell = "/bin/sh" # POSIX default; assume it has been mounted

  # Set HOME, SHELL, LOGNAME unless the user explicitly specified them
  proc finalize(env: var seq[EnvSetting], envName: string, resolved: string, output: var string) =
    if output == "":
      output = resolved
      env.add (envName, resolved)
  finalize(env, "HOME", resolvedHome, userInfo.home)
  finalize(env, "SHELL", resolvedShell, userInfo.shell)
  finalize(env, "LOGNAME", resolvedName, userInfo.name)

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
  c.env = buildEnvironmentConfig(progName, o, userInfo, errorCount)
  finalizeUnixUserInfo(realUid, userInfo, c.env)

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

  if c.pidNs:
    c.ops.add Op(kind: opProc, dest: "/proc")
  else:
    # A new proc instance needs a new PID namespace: use the host's
    c.rwBind("/proc", optional = false)
  c.addBasicDev()

  c.tmpfs("/tmp", UnixPermTempDir)
  c.tmpfs("/run")
  c.dir("/run/lock")
  c.dir("/run/user/" & $c.targetUid)
  c.rwBind(o.workspace, userInfo.home, optional = false)

  for inputFileId in low(o.manifests)..high(o.manifests):
    let manifestPath = o.manifests[inputFileId]

    proc onError(line: int, column: int, msg: string) =
      inc errorCount
      reportInputFileError(progName, manifestPath, line, column, msg)

    let items = parseManifest(manifestPath, onError)
    c.ops.insert(items, pos = c.ops.len)
  
  if errorCount > 0:
    raiseProgramError(ExitCode.manifestError, "stopping after above errors in inputs")

  for (src, dest) in o.roBinds: c.roBind(src, dest, optional = false)
  for (src, dest) in o.rwBinds: c.rwBind(src, dest, optional = false)

  # /etc/passwd, /etc/group, /etc/machine-id
  if c.targetUid == 0:
    c.file("/etc/passwd", "root:x:0:0:Super User:" & userInfo.home & ":" & userInfo.shell & "\n" &
                          "nobody:x:65534:65534:Unmapped User:/:/usr/sbin/nologin\n")
    c.file("/etc/group", "root:x:0:\nnobody:x:65534:\n")
  else:
    let gr = getgrgid(realGid)
    let groupName = if gr != nil: $gr.gr_name else: "user"
    c.file("/etc/passwd",
      "root:x:0:0:Super User:/:/bin/sh\n" &
      userInfo.name & ":x:" & $c.targetUid & ":" & $c.targetGid & ":Normal User:" &
        userInfo.home & ":" & userInfo.shell & "\n" &
      "nobody:x:65534:65534:Unmapped User:/:/usr/sbin/nologin\n")
    c.file("/etc/group", "root:x:0:\n" & groupName & ":x:" & $c.targetGid & ":\n" &
                         "nobody:x:65534:\n")
  c.file("/etc/machine-id",
         readFile("/proc/sys/kernel/random/uuid").strip.replace("-", "") & "\n")

  if o.generateEtcHosts:
    c.file("/etc/hosts", "127.0.0.1   localhost " & etcHostName & "\n" &
                         "::1         localhost " & etcHostName & "\n")

  c.command = o.command
  if c.command.len == 0: c.command = @[userInfo.shell, "-l"]

  c.useInit = not o.noInit and (c.pidNs or isPid1)
  c.stopTimeout = o.stopTimeout
  c.pidEnv = o.pidEnv
  c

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

proc bringUpLoopback() =
  let s = check(cint(socket(AF_INET, SOCK_DGRAM, 0)), "socket")
  defer: discard posix.close(SocketHandle(s))
  var ifr: IfReq
  ifr.name[0] = 'l'; ifr.name[1] = 'o'
  check(linux.ioctl(s, SIOCGIFFLAGS, addr ifr), "ioctl", "SIOCGIFFLAGS lo")
  ifr.flags = ifr.flags or IFF_UP
  check(linux.ioctl(s, SIOCSIFFLAGS, addr ifr), "ioctl", "SIOCSIFFLAGS lo")

proc setUpSandbox(c: var Config) =
  # In ns1, become root
  mapIds(0, c.outerUid, 0, c.outerGid)

  if c.hostName != "":
    check(sethostname(c.hostName.cstring, csize_t(c.hostName.len)), "sethostname")

  # Bring up brand-new (unshared) network if requested
  if not c.shareNet:
    bringUpLoopback()
    writeProcFile("/proc/sys/net/ipv4/ip_unprivileged_port_start", "0")
    writeProcFile("/proc/sys/net/ipv4/ping_group_range", "0 0")

  # Don't propagate our mounts back to the host
  check(mount(nil, "/", nil, MS_SLAVE or MS_REC, nil), "mount", "turning / into a slave mount")

  var errorCount = 0
  for op in c.ops.mitems:
    try:
      if op.kind == opBind: op.openBindSource()
    except SandboxError as e:
      inc errorCount
      reportSandboxError(c.progName, e[])
  if errorCount > 0:
    raiseProgramError(ExitCode.mountError, "stopping after encountering errors in setting up filesystem")

  # New root on a tmpfs. We put it over /tmp, which hides the host's /tmp,
  # but bind sources have already been opened above.
  let origCwd = getCurrentDir()
  mountFs("tmpfs", "/tmp", MS_NOSUID or MS_NODEV, "mode=0755")
  setCurrentDir("/tmp")
  createDir(".oldroot")
  check(syscall(SYS_pivot_root, ".".cstring, ".oldroot".cstring), "pivot_root")
  setCurrentDir("/")

  for op in c.ops.mitems: op.applyOp()

  # proc can only be mounted while a fully visible proc is still there,
  # so the old root goes away only now
  check(umount2("/.oldroot", MNT_DETACH), "umount2", "unmount old root")
  removeDir("/.oldroot")
  check(mount(nil, "/", nil, MS_REMOUNT or MS_BIND or MS_RDONLY or MS_NOSUID or MS_NODEV,
              nil), "mount", "re-mounting / as read-only")

  # ns2: the target user, with all mounts locked (see the top of this file)
  check(unshare(CLONE_NEWUSER or CLONE_NEWNS), "unshare", "ns2")
  mapIds(c.targetUid, 0, c.targetGid, 0)
  # No typing into the user's terminal (see process.nim)
  blockTerminalInjection()

  discard clearenv()
  var home = ""
  for (name, value) in c.env: 
    putEnv(name, value)
    if name == "HOME": home = value

  # Current directory from the host might not exist in the sandbox.
  # If it does not, try what HOME points to.  If that does not work, 
  # report the error since it was supposed to be set properly.
  try: 
    setCurrentDir(origCwd)
  except OSError: 
    try: 
      setCurrentDir(home)
    except OSError:
      raiseProgramError(ExitCode.invalidHome, "HOME directory does not exist in the sandbox")

# ------------------------------------------------------------- Main

proc main(progName: string, args: seq[string]) =

  var showUsage: bool
  let o = parseCommandLine(progName, args, showUsage)
  if showUsage:
    stdout.write(usage)
    return

  var c = buildConfig(progName, o)

  if o.dryRun:
    echo "host name: ", c.hostName, ", uid/gid: ", c.targetUid, "/", c.targetGid
    for op in c.ops: echo op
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
      check(unshare(cint(flags)), "unshare")
      setUpSandbox(c)
      if c.useInit: runInit(c.command, c.pidEnv, c.stopTimeout, waitSet, origMask)
      execCommand(c.command, c.pidEnv)
    except CatchableError as e:
      exitOnCatchableError(progName, e)

  # The child finds out whether we died before its PDEATHSIG was set
  # by reading from this pipe: EOF means we're gone.
  var deathPipe: array[2, cint]
  check(pipe2(deathPipe, O_CLOEXEC or O_NONBLOCK), "pipe2")

  flags = flags or CLONE_NEWPID or SIGCHLD.int
  let pid = Pid(check(syscall(SYS_clone, clong(flags), nil, nil, nil, nil), "clone"))

  if pid == 0:
    # Child: becomes the sandbox, as PID 1 of the new PID namespace
    try:
      discard prctl(PR_SET_PDEATHSIG, SIGKILL)
      discard posix.close(deathPipe[1])
      var b: char
      if posix.read(deathPipe[0], addr b, 1) == 0: exitnow(1)
      discard posix.close(deathPipe[0])
      setUpSandbox(c)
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
