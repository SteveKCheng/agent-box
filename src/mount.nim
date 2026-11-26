import std/strutils

# ------------------------------------------------------------- Sandbox plan
#
# The command line and config files are translated into a list of
# operations, applied in order inside the new root, like bwrap's arguments.

type
  OpKind* = enum
    opBind, opDir, opTmpfs, opSymlink, opFile, opProc, opDevpts, opMqueue
  Op* = object
    dest*: string
    case kind*: OpKind
    of opBind:
      src*: string
      readOnly*, optional*, devices*: bool
      fd*: cint                   # detached mount, from open_tree()
      isDir*: bool
    of opDir, opTmpfs:
      mode*: int
    of opSymlink:
      target*: string
    of opFile:
      content*: string
      fileMode*: int
    of opProc, opDevpts, opMqueue:
      discard

proc `$*`(op: Op): string =
  case op.kind
  of opBind:
    (if op.devices: "dev-bind" elif op.readOnly: "ro-bind" else: "bind") &
      (if op.optional: "-try " else: " ") & op.src & " " & op.dest
  of opDir: "dir " & op.dest
  of opTmpfs: "tmpfs (mode " & op.mode.toOct(4) & ") " & op.dest
  of opSymlink: "symlink " & op.target & " " & op.dest
  of opFile: "file " & op.dest & " <<" & op.content.strip.replace("\n", "\\n") & ">>"
  of opProc: "proc " & op.dest
  of opDevpts: "devpts " & op.dest
  of opMqueue: "mqueue " & op.dest

