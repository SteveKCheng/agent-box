import std/[os, posix, strutils]
import ./failure
import ./linux_calls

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
      readOnly*, optional*, devices*, noFollowSymlink*: bool
      fd*: cint                   # detached mount, from open_tree()
      isDir*: bool
      symlinkTarget: string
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

proc openBindSource*(op: var Op) =
  ## Clone the source tree into a detached mount, while the host's file
  ## system is still visible. Read-only is applied to the whole tree at
  ## once with mount_setattr(), unlike bwrap, which remounts each submount.

  var flags = OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or AT_RECURSIVE
  if op.noFollowSymlink:
    flags = flags or AT_SYMLINK_NOFOLLOW

  op.fd = cint(syscall(SYS_open_tree, AT_FDCWD, op.src.cstring, flags))
  if op.fd < 0:
    if op.optional and errno == ENOENT: return
    raiseOSError(osLastError(), "open_tree " & op.src)

  var st: Stat
  check(fstat(op.fd, st), "fstat " & op.src)
  if op.noFollowSymlink and posix.S_ISLNK(st.st_mode):
    op.symlinkTarget = readlinkat(op.fd, "")
    return

  op.isDir = posix.S_ISDIR(st.st_mode)

  var attr = MountAttr(attrSet: MOUNT_ATTR_NOSUID)
  if op.readOnly: attr.attrSet = attr.attrSet or MOUNT_ATTR_RDONLY
  if not op.devices: attr.attrSet = attr.attrSet or MOUNT_ATTR_NODEV
  check(syscall(SYS_mount_setattr, op.fd, "".cstring, AT_EMPTY_PATH or AT_RECURSIVE,
                addr attr, sizeof(attr)), "mount_setattr " & op.src)

proc createMountPoint(path: string, isDir: bool) =
  createDir(path.parentDir)
  if isDir:
    createDir(path)
  elif not fileExists(path):
    let fd = check(posix.open(path.cstring, O_WRONLY or O_CREAT or O_CLOEXEC, 0o644),
                   "create " & path)
    discard posix.close(fd)

proc mountFs*(fstype, dest: string, flags: int, data = "") =
  createDir(dest)
  check(mount(fstype.cstring, dest.cstring, fstype.cstring, culong(flags),
              if data == "": nil else: data.cstring),
        "mount " & fstype & " on " & dest)

proc applyOp*(op: Op) =
  case op.kind
  of opBind:
    if op.fd < 0: return             # optional, and not found
    if op.noFollowSymlink and op.symlinkTarget != "":
      createDir(op.dest.parentDir)
      createSymlink(op.symlinkTarget, op.dest)
    else:
      createMountPoint(op.dest, op.isDir)
      check(syscall(SYS_move_mount, op.fd, "".cstring, AT_FDCWD, op.dest.cstring,
                    MOVE_MOUNT_F_EMPTY_PATH), "move_mount " & op.dest)
    discard posix.close(op.fd)       # otherwise the init would keep it open
  of opDir:
    createDir(op.dest)
  of opTmpfs:
    mountFs("tmpfs", op.dest, MS_NOSUID or MS_NODEV, "mode=0" & op.mode.toOct(4))
  of opSymlink:
    createDir(op.dest.parentDir)
    createSymlink(op.target, op.dest)
  of opFile:
    createDir(op.dest.parentDir)
    writeFile(op.dest, op.content)
    check(chmod(op.dest.cstring, Mode(op.fileMode)), "chmod " & op.dest)
  of opProc:
    mountFs("proc", op.dest, MS_NOSUID or MS_NODEV or MS_NOEXEC)
  of opDevpts:
    mountFs("devpts", op.dest, MS_NOSUID or MS_NOEXEC, "newinstance,ptmxmode=0666,mode=620")
  of opMqueue:
    mountFs("mqueue", op.dest, MS_NOSUID or MS_NODEV or MS_NOEXEC)
