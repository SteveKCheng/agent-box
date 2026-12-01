import std/[os, posix, strutils]
import ./failure

iterator configLines2*(path: string): tuple[row: int, line: string] =
  ## Non-empty lines, with whitespace trimmed, that aren't comments.
  var row = 0
  for rawLine in lines(path):
    inc row
    let line = rawLine.strip(chars=Whitespace)
    if line.len > 0 and not line.startsWith('#'):
      yield (row, line)

type EnvSetting* = tuple[name: string, value: string]

proc isValidEnvName*(s: string): bool =
  s.len > 0 and s[0] in IdentStartChars and s.allCharsInSet(IdentChars)

proc tryAddEnvSetting*(env: var seq[EnvSetting], s: string): bool =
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

  # Take any explicit value from the user
  if eq >= 0:
    env.add (name, s[eq + 1 .. ^1])

  # Pass through the variable's inherited value.
  elif existsEnv(name):
    env.add (name, getEnv(name))

  return true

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
## Some members are not "user information" but are present in this object
## since they may be extracted from environment variables at the same time
## as the other user-info-related variables.

type UnixUserInfo* = object
  home*: string         ## home directory
  shell*: string        ## preferred log-in shell
  userName*: string     ## Unix name of the user
  groupName*: string    ## Name of the Unix group the user belongs to
  tmpDir*: string       ## temporary dir (can be overriden as TMPDIR by the user)

proc buildEnvironmentConfig*(progName: string, 
                             envFiles: seq[string],
                             envOverrides: seq[EnvSetting],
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

  for inputPath in envFiles:
    for (row, line) in configLines2(inputPath): 
      if not env.tryAddEnvSetting(line):
        inc errorCount
        reportInputFileError(progName, inputPath, row, 0, "invalid environment variable setting")

  # Environment settings from command-line options override those in files
  env.add(envOverrides)

  # Scan all environment variable settings for the user's desired values 
  # for certain members of UnixUserInfo.
  userInfo = default(UnixUserInfo)
  for entry in env:
    case entry.name:
      of "HOME": userInfo.home = entry.value
      of "SHELL": userInfo.shell = entry.value
      of "LOGNAME": userInfo.userName = entry.value
      of "TMPDIR": userInfo.tmpDir = entry.value

  return env

proc finalizeUnixUserInfo*(realUid: Uid,
                           realGid: Gid,
                           userInfo: var UnixUserInfo,
                           env: var seq[EnvSetting]) =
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

  var resolvedUserName =
    if userInfo.userName != "": userInfo.userName
    elif pw != nil: $pw.pw_name
    else: getEnv("LOGNAME")
  if resolvedUserName == "": resolvedUserName = "user"

  # Unlike user names, there is no standard environment variable for the
  # primary group name, so either the group name exists in the host's group database,
  # or we use a hard-coded one.  In practice, applications may take the Unix user
  # name to be the default name for application-specific identities, or to name
  # user-specific file/directory paths.  But the Unix group name is hardly used
  # in those ways, so getting it "wrong" is less of a problem.
  if userInfo.groupName == "":
    let gr = getgrgid(realGid)
    userInfo.groupName = if gr != nil: $gr.gr_name else: "user"

  var resolvedShell = 
    if userInfo.shell != "": userInfo.shell
    elif pw != nil: $pw.pw_shell
    else: getEnv("SHELL")
  if resolvedShell == "": resolvedShell = "/bin/sh" # POSIX default; assume it has been mounted

  if userInfo.tmpDir == "":
    userInfo.tmpDir = "/tmp"
  elif not isAbsolute(userInfo.tmpDir):
    raiseProgramError(ExitCode.invalidTmpDir, "TMPDIR directory must be an absolute path")

  # Set HOME, SHELL, LOGNAME unless the user explicitly specified them
  proc finalize(env: var seq[EnvSetting], envName: string, resolved: string, output: var string) =
    if output == "":
      output = resolved
      env.add (envName, resolved)
  finalize(env, "HOME", resolvedHome, userInfo.home)
  finalize(env, "SHELL", resolvedShell, userInfo.shell)
  finalize(env, "LOGNAME", resolvedUserName, userInfo.userName)

## Data to support parameter substitution in the style of `systemd.unit(5)`
type ParamSubst* = object
    home*: string     ## %h: resolved home directory
    userName*: string ## %u: Unix user name
    userId*: Uid      ## %U: target UID of sandbox
    tmpDir*: string   ## %T: directory for temporary files, same as TMPDIR
