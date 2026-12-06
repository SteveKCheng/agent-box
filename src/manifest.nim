import std/[os, sequtils, strutils, strformat, parseutils]
import ./environment
import ./mount
import ./fs_utils

type
  ParseError = object of CatchableError
    column: int

const Whitespace = { ' ', '\t' }

proc splitManifestFields(line: string, subst: ParamSubst): seq[string] =
  var fields: seq[string] 
  var currentString: string
  var isQuoted = false

  proc commitField() =
    if isQuoted or currentString != "":
      fields.add(currentString)
      isQuoted = false
    currentString = ""

  var i = 0

  proc reportError(msg: string) {.noreturn.} =
    raise (ref ParseError)(msg: msg, column: i)

  proc expand(subst: ParamSubst, c: char): string =
    case c:
    of 'h': subst.home
    of 'T': subst.tmpDir
    of 'U': $subst.userId
    of 'u': subst.userName
    of '%': "%"
    else: reportError("invalid %-parameter")

  while i < line.len:
    let c = line[i]
    inc i

    let hasNextChar = (i < line.len)
    let d = if hasNextChar: line[i] else: '\0'

    if not isQuoted:
      if c in Whitespace:
        commitField()
      elif c == '"':
        if currentString != "": 
          reportError("quote cannot appear in the middle of a field without being quoted")
        isQuoted = true
      elif c == '%':
        currentString.add(subst.expand(d))
        inc i
      else:
        currentString.add(c)

    else:
      case c:
        of '"': 
          inc i
          if d in Whitespace or not hasNextChar:
            commitField()
          elif d == '"':
            currentString.add('"')
          else:
            reportError("non-whitespace characters cannot appear immediately after quoted string")
        of '\\':
          inc i
          let e = case d
            of 'r': '\r'
            of 'n': '\n'
            of 't': '\t'
            of '\\', '\'', '"', '$', '`': d
            else: '\0'
          if e != '\0': currentString.add(e)
          else: reportError("invalid character escape")
        of '%':
          currentString.add(subst.expand(d))
          inc i
        else:
          currentString.add(c)

  if isQuoted: 
    reportError("end of line encountered in the middle of a quoted string")

  commitField()
  return fields

proc tryParseEnum[T: enum](input: string, value: out T): bool =
  ## Compare the input string to the string representation of the values of
  ## enum T, reporting whether a value matched and which one.
  ## 
  ## The string is compared lexicographically without any case folding
  ## or normalization.
  for v in T:
    if input == $v:
      value = v
      return true
  value = default(T)
  return false

func parseUnixPerm(input: string): UnixPerm = 
  var value = 0o10000'u16   # Sentinel for when ValueError is raised below
  try: value = strutils.fromOct[uint16](input)
  except ValueError: discard

  # Linux has 3 special bits.  
  # They are not useful in sandboxes, but we parse them anyway.
  if value >= 0o10000'u16 or input.len > 4:
    raise (ref ParseError)(msg: fmt"invalid setting for permissions: '{input}'")

  return UnixPerm(value)

func parseStorageSize(input: string): int64 =
  ## Parse a storage size measured in bytes.
  ## 
  ## Suffixes are accepted as in parseUtils.parseSize. 
  ## 
  ## The size is restricted to 2^63-1 (largest value for int64), instead
  ## of 2^64-1, to avoid bugs in code other than our own, e.g. libc APIs
  ## might use ssize_t instead of size_t to represent file lengths.  
  var value: int64
  if input.len == 0 or parseUtils.parseSize(input, value, alwaysBin=true) != input.len:
    raise (ref ParseError)(msg: fmt"invalid specification for a storage size: '{input}'")
  return value

type 
  ## Keywords in the manifest that are either present or not present, 
  ## and do not take values
  FlagName = enum 
    dev, ro, rw, tmpfs, dir, symlink, children, `try`, override, generate, exec

  ## Keywords in the manifest that take an argument
  SettingName = enum 
    perm, size

proc parseManifestEntry(baseDir: string, opField: string, fields: seq[string]): Op =
  proc reportError(msg: string) {.noreturn.} =
    raise (ref ParseError)(msg: msg)

  var flags: array[low(FlagName)..high(FlagName), bool]
  var settings: array[low(SettingName)..high(SettingName), string]
  var consumedFields = newSeq[bool](fields.len)

  # Parse flags and settings, in the following format:
  #   The specification field consists of one or more clauses, separated by comma.
  #   Then each clause is of the form of a word (FlagName), or 
  #   of the form "key=value" (with key being SettingName).
  #   Whitespace around the word/key/value will be stripped.
  #   None of word/key/value can be empty strings.
  for clause in opField.split(sep=','):
    let eqIndex = clause.find('=')
    let key = if eqIndex > 0: clause[0..(eqIndex-1)].strip(chars=Whitespace)
              else: clause.strip(chars=Whitespace)
    let arg = if eqIndex > 0: clause[(eqIndex+1)..^1].strip(chars=Whitespace)
              else: ""
    if eqIndex == 0 or key.len == 0: reportError(fmt"invalid syntax in specification: '{clause}'")
    if eqIndex < 0:
      var flagName: FlagName
      if tryParseEnum(key, flagName):
        if not flags[flagName]: flags[flagName] = true
        else: reportError(fmt"{$flagName} specified more than once")
      else:
        reportError(fmt"unrecognized flag or operation '{key}'")
    else:
      var settingName: SettingName
      if tryParseEnum(key, settingNAme):
        if arg.len == 0: reportError($"argument for '{$settingName}=' may not be empty" )
        if settings[settingName].len == 0: settings[settingName] = arg
        else: reportError(fmt"'{$settingName}=' specified more than once")
      else:
        reportError(fmt"unrecognized setting key '{key}='")

  proc consumeFlag(which: FlagName): bool =
    ## Take the value of a flag, and then reset the flag to false 
    ## to mark it as having taken effect.  Naturally, this procedure can only
    ## be called up to once for each flag.
    let oldValue = flags[which]
    flags[which] = false
    return oldValue

  proc consumeSetting[T](which: SettingName, default: T, parser: proc (input: string): T): T =
    ## Query a setting that may have been specified by the user.
    ## The user's input is converted from a string to a value of type T via
    ## the supplied parser.  Afterwards, the setting is cleared (to the empty string)
    ## so that unused settings can be checked at the end of parsing. 
    ## Naturally, this procedure can only be called up to once for each flag.
    let input = settings[which]
    if input == "": return default
    let value = parser(input)
    settings[which] = ""
    return value

  # Parsing fields that are paths
  var srcPath: string ## cache for return value of consumeSrc
  proc consumeSrc(): string =
    ## Interpret the second field as a source path, and mark it as consumed.
    ## If the path is relative, it shall be relative to baseDir.
    if srcPath == "":
      if fields.len < 1 or fields[0] == "": reportError("source path must be specified and non-empty")
      srcPath = makeAbsolute(baseDir, fields[0])
      consumedFields[0] = true
    return srcPath
  proc consumeDest(): string = 
    ## Interpret the third field as a destination path, and mark it as consumed, 
    ## if it exists.  If it does not exist, assume it is the same as the source path.
    ## If the path is relative, it shall be relative to baseDir.
    if fields.len > 1: 
      if fields[1] == "": reportError("destination path cannot be empty")
      let destPath = makeAbsolute(baseDir, fields[1]) 
      consumedFields[1] = true
      return destPath
    else:
      return consumeSrc()

  let op =
    if consumeFlag(FlagName.dev):
      Op(kind: opBind, src: consumeSrc(), dest: consumeDest(), 
         devices: true, 
         optional: consumeFlag(FlagName.`try`), 
         children: consumeFlag(FlagName.children),
         noFollowSymlink: consumeFlag(FlagName.symlink),
         override: consumeFlag(FlagName.override))
    elif consumeFlag(FlagName.ro): 
      Op(kind: opBind, src: consumeSrc(), dest: consumeDest(),
         readOnly: true, 
         optional: consumeFlag(FlagName.`try`), 
         children: consumeFlag(FlagName.children),
         noFollowSymlink: consumeFlag(FlagName.symlink),
         override: consumeFlag(FlagName.override))
    elif consumeFlag(FlagName.rw): 
      Op(kind: opBind, src: consumeSrc(), dest: consumeDest(),
         readOnly: false, 
         optional: consumeFlag(FlagName.`try`), 
         children: consumeFlag(FlagName.children),
         noFollowSymlink: consumeFlag(FlagName.symlink),
         override: consumeFlag(FlagName.override))
    elif consumeFlag(FlagName.tmpfs): 
      Op(kind: opTmpfs, dest: consumeSrc(), 
         tmpfsPerm: consumeSetting(SettingName.perm, UnixPermDefaultDir, parseUnixPerm),
         size: consumeSetting(SettingName.size, -1'i64, parseStorageSize),
         override: consumeFlag(FlagName.override))
    elif consumeFlag(FlagName.dir): 
      Op(kind: opDir, dest: consumeSrc(),
         dirPerm: consumeSetting(SettingName.perm, UnixPermDefaultDir, parseUnixPerm))
    elif consumeFlag(FlagName.generate):
      # The path is a key into a fixed menu, not a path to resolve:
      # it is matched literally, and not made absolute against baseDir.
      if fields.len < 1 or fields[0] == "":
        reportError("generate requires the path of the file to generate")
      consumedFields[0] = true
      var schema: GenerationSchema
      if not tryParseEnum(fields[0], schema):
        reportError(fmt"cannot generate '{fields[0]}'; supported files: " &
                    GenerationSchema.toSeq.mapIt($it).join(", "))
      Op(kind: opGenerate, dest: $schema, schema: schema)
    elif consumeFlag(FlagName.exec):
      # All the fields are the argument vector, taken literally: the program
      # runs in the sandbox, so its path is not resolved against baseDir
      if fields.len < 1 or not fields[0].startsWith('/'):
        reportError("exec requires the absolute path of the program to execute")
      for i in 0 ..< fields.len: consumedFields[i] = true
      Op(kind: opExec, dest: fields[0], argv: fields)
    elif consumeFlag(FlagName.symlink): 
      if fields.len < 2 or fields[0] == "": 
        reportError("symlink target and destination must be specified and non-empty")
      consumedFields[0] = true
      Op(kind: opSymlink, target: fields[0], dest: consumeDest())
    else:
      reportError("manifest entry does not specify any operation")

  # Fail if there are unconsumed flags or fields
  for flagName in low(FlagName)..high(FlagName):
    if flags[flagName]:
      reportError(fmt"{$(flagName)} conflicts with other flags")
  for i in low(fields)..high(fields):
    if not consumedFields[i]:
      reportError("manifest entry has unrecognized extra fields")

  return op

## A procedure that is invoked on errors encountered while parsing a manifest
type ManifestErrorProc* = proc (line: int, column: int, msg: string)

proc parseManifest*(manifestPath: string, subst: ParamSubst, onError: ManifestErrorProc): seq[Op] =
  ## Parse a file in the manifest format of agent-box, into a sequence of
  ## filesystem/mount operations for setting up the sandbox.

  # Take the ‘real path’ (as in POSIX `realpath(3)`) of the *parent directory* 
  # that the manifest lives in.  os.absolutePath reduces path steps of ".."
  # purely lexically, so it is wrong when a step involves a symlink. 
  #
  # One could argue for taking the ‘real path’ of the manifest file path itself, 
  # but traditionally, similar facilities in other programs like `#include` directives
  # in C compilers are resolved based on the path of the parent directory,
  # not that of the current file.
  #
  # We could use os.splitPath instead of fs_utils.splitLast here, as both operate
  # purely lexically.  We choose the latter for consistency with the rest of the code.  
  # One minor issue with os.splitPath: if there is no directory component it 
  # returns "" for origBaseDir instead of ".".
  let (origBaseDir, _) = fs_utils.splitLast(manifestPath)
  let baseDir = os.expandFilename(origBaseDir)
  
  var items = newSeq[Op]()

  for (row, line) in configLines2(manifestPath):
    try:
      var fields = splitManifestFields(line, subst)
      if fields.len == 0: continue
      let opField = fields[0]
      fields.delete(0..0)
      var op = parseManifestEntry(baseDir, opField, fields)
      op.sourceLine = row
      items.add(op)

    except ParseError as e:
      onError(row, e.column, e.msg)

  return items

proc tryParseCommandLineMountOp*(cmd: string, 
                                 arg: string, 
                                 op: out Op,
                                 onError: ManifestErrorProc): bool =
  ## Parse a command-line option for a mount/filesystem operation.
  ## 
  ## The syntax for the command-line option/argument is similar to that of
  ## the manifest files but not exactly the same:
  ## 
  ## - Arguments are split on ':' instead of whitespace.
  ## - Quoting, escapes and parameter expansion are not supported.
  ## - The flags/settings are put at the end (last field) instead 
  ##   of the first field.
  ## - The base directory is always the current directory.
  ## 
  ## The code to parse the flags/settings is complicated enough that this
  ## proc just translates the command-line options to their equivalents
  ## in the manifest file and then delegates to parseManifestEntry.

  op = default(Op)

  proc fail(msg: string) =
    raise (ref ParseError)(msg: msg)

  var opField: string
  var maxArity: int

  # Translate command-line option name to FlagName. 
  # Because the other flags/settings come in the last field, this 
  # proc needs to determine the arity of the selected operation
  # in order to move the flags/settings into the first field
  # (to pass to parseManifestEntry).
  case cmd:
  of "--ro", "--ro-bind": opField = $FlagName.ro; maxArity = 2
  of "--rw", "--rw-bind": opField = $FlagName.rw; maxArity = 2
  of "--dev", "--dev-bind": opField = $FlagName.dev; maxArity = 2
  of "--tmpfs": opField = $FlagName.tmpfs; maxArity = 1
  of "--dir": opField = $FlagName.dir; maxArity = 1
  of "--symlink": opField = $FlagName.symlink; maxArity = 2
  of "--generate": opField = $FlagName.generate; maxArity = 1
  else: fail("unrecognized option for mount/filesystem operation")

  var fields = arg.split(':')
  let baseDir = getCurrentDir()

  try:
    if fields.len > maxArity + 1:
      fail(fmt"too many arguments for {cmd}")

    if fields.len == maxArity + 1:
      opField = opField & "," & fields[maxArity]
      fields.delete(maxArity..maxArity)

    op = parseManifestEntry(baseDir, opField, fields)

    # Special case: "--symlink" gets interpreted as a bind operation
    # when "ro", "rw", "dev" are present in the options field,
    # which we do not want. 
    if cmd == "--symlink" and op.kind != OpKind.opSymlink:
      fail("ro, rw, dev are not allowed flags")

    return true

  except ParseError as e:
    onError(0, e.column, e.msg)
    return false
