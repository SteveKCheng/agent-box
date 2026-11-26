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

  proc reportError(msg: string) =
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

proc parseManifestEntries*(manifestPath: string): seq[Op] =
  proc reportError(msg: string) {.noreturn.} =
    raise (ref ParseError)(msg: msg)

  let baseDir = os.absolutePath(manifestPath).parentDir
  func makeAbsolute(path: string): string = 
    if os.isAbsolute(path): path else: baseDir / path

  var items: seq[Op]

  for (row, line) in configLines2(manifestPath):
    try:
      let fields = splitWhitespaceSeparatedFields(line)

      if fields.len < 2:
        reportError("entry should specify operation and path fields")
      if fields.len > 3:
        reportError("entry has too many fields")

      let opStr = fields[0]
      let srcPath = makeAbsolute(fields[1])
      let destPath = if fields.len > 2: fields[2] else: srcPath

      let op = case opStr:
        of "ro": 
          Op(kind: OpKind.opBind, src: srcPath, dest: destPath,
             readOnly: true, optional: false)
        of "rw":
          Op(kind: OpKind.opBind, src: srcPath, dest: destPath,
             readOnly: false, optional: false)
        else:
          reportError("unrecognized operation")  

      items.add op

    except ParseError as e:
      stderr.writeLine(fmt"error parsing row {row}: {e.msg}")

  return items
