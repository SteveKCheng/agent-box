import std/[os, strutils, strformat]
import ./mount

type
  ParseError* = object of CatchableError
    column: int

proc splitWhitespaceSeparatedFields(line: string): seq[string] =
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

  while i < line.len:
    let c = line[i]
    inc i

    if not isQuoted:
      case c:
        of ' ', '\t': commitField()
        of '"': 
          if currentString != "": 
            reportError("quote cannot appear in the middle of a field without being quoted")
          isQuoted = true
        else: currentString.add(c)

    else:
      let hasNextChar = (i < line.len)
      let d = if hasNextChar: line[i] else: '\0'
      case c:
        of '"': 
          inc i
          if d == ' ' or d == '\t' or not hasNextChar:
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
            of '\\': '\\'
            of '\'': '\''
            of '"': '"'
            else: '\0'
          if e != '\0': 
            currentString.add(e)
          else:
            reportError("invalid character escape")
        else:
          currentString.add(c)

  if isQuoted: 
    reportError("end of line encountered in the middle of a quoted string")

  commitField()
  return fields

iterator configLines2(path: string): tuple[row: int, line: string] =
  ## Non-empty lines, with whitespace trimmed, that aren't comments.
  var row = 0
  for rawLine in lines(path):
    inc row
    let line = rawLine.strip(chars = { ' ', '\t' })
    if line.len > 0 and not line.startsWith('#'):
      yield (row, line)

func makeAbsolute(baseDir: string, path: string): string = 
  if os.isAbsolute(path): path else: baseDir / path

proc parseManifestEntry(baseDir: string, fields: seq[string]): Op =
  proc reportError(msg: string) {.noreturn.} =
    raise (ref ParseError)(msg: msg)

  # Keywords in the manifest that are either present or not present, 
  # and do not take values
  type FlagName = enum 
    dev, ro, rw, tmpfs, dir, symlink, children, `try`
  var flags: array[low(FlagName)..high(FlagName), bool]

  var consumedFields = newSeq[bool](fields.len)

  # Shouldn't happen since configLines2 skips empty lines
  if fields.len < 1: reportError("manifest entry must specify the operation")

  let opField = fields[0]
  consumedFields[0] = true

  for rawItem in opField.split(sep=','):
    let item = rawItem.strip(chars={ ' ', '\t' })
    for flagName in FlagName:
      if item == $flagName: 
        if flags[flagName]:
          reportError(fmt"{$flagName} specified more than once")
        flags[flagName] = true
        break

  proc consumeFlag(which: FlagName): bool =
    ## Take the value of a flag, and then reset the flag to false 
    ## to mark it as having taken effect.  Naturally, this procedure can only
    ## be called up to once for each flag.
    let oldValue = flags[which]
    flags[which] = false
    return oldValue

  # 
  # Parsing fields that are paths
  # 

  var srcPath: string ## cache for return value of consumeSrc
  proc consumeSrc(): string =
    ## Interpret the second field as a source path, and mark it as consumed.
    ## If the path is relative, it shall be relative to baseDir.
    if srcPath == "":
      if fields.len < 2 or fields[1] == "": reportError("source path must be specified and non-empty")
      srcPath = makeAbsolute(baseDir, fields[1])
      consumedFields[1] = true
    return srcPath
  proc consumeDest(): string = 
    ## Interpret the third field as a destination path, and mark it as consumed, 
    ## if it exists.  If it does not exist, assume it is the same as the source path.
    ## If the path is relative, it shall be relative to baseDir.
    if fields.len > 2: 
      if fields[2] == "": reportError("destination path cannot be empty")
      let destPath = makeAbsolute(baseDir, fields[2]) 
      consumedFields[2] = true
      return destPath
    else:
      return consumeSrc()

  let op =
    if consumeFlag(FlagName.dev):
      let children = consumeFlag(FlagName.children)
      Op(kind: opBind, src: consumeSrc(), dest: consumeDest(), 
         devices: true, 
         optional: consumeFlag(FlagName.`try`), 
         children: children,
         noFollowSymlink: consumeFlag(FlagName.symlink) or children)
    elif consumeFlag(FlagName.ro): 
      let children = consumeFlag(FlagName.children)
      Op(kind: opBind, src: consumeSrc(), dest: consumeDest(),
         readOnly: true, 
         optional: consumeFlag(FlagName.`try`), 
         children: children,
         noFollowSymlink: consumeFlag(FlagName.symlink) or children)
    elif consumeFlag(FlagName.rw): 
      let children = consumeFlag(FlagName.children)
      Op(kind: opBind, src: consumeSrc(), dest: consumeDest(),
         readOnly: false, 
         optional: consumeFlag(FlagName.`try`), 
         children: children,
         noFollowSymlink: consumeFlag(FlagName.symlink) or children)
    elif consumeFlag(FlagName.tmpfs): 
      Op(kind: opTmpfs, dest: consumeSrc())
    elif consumeFlag(FlagName.dir): 
      Op(kind: opDir, dest: consumeSrc())
    elif consumeFlag(FlagName.symlink): 
      if fields.len < 3 or fields[1] == "": 
        reportError("symlink target and destination must be specified and non-empty")
      consumedFields[1] = true
      Op(kind: opSymlink, target: fields[1], dest: consumeDest())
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

proc parseManifestEntries*(manifestPath: string): seq[Op] =
  proc reportError(msg: string) {.noreturn.} =
    raise (ref ParseError)(msg: msg)

  var items: seq[Op]

  for (row, line) in configLines2(manifestPath):
    try:
      let fields = splitWhitespaceSeparatedFields(line)
      let baseDir = os.absolutePath(manifestPath).parentDir
      let op = parseManifestEntry(baseDir, fields)
      items.add op

    except ParseError as e:
      stderr.writeLine(fmt"error parsing row {row}: {e.msg}")

  return items
