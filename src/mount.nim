import std/[os, posix, strformat, strutils]
import ./failure
import ./linux

# ------------------------------------------------------------- Sandbox plan
#
# The command line and config files are translated into a list of
# operations, applied in order inside the new root, like bwrap's arguments.

type
  BindSource = object
    ## FD opened to the source path, unless the source is a symlink and Op.noFollowSymlink is true.
    fd: cint = -1
    ## Whether FD refers to a directory
    isDir: bool
    ## Target of the symlink, when the source is a symlink and Op.noFollowSymlink is true
    symlinkTarget: string

  OpKind* = enum
    opBind, opDir, opTmpfs, opSymlink, opFile, opProc, opDevpts, opMqueue

  Op* = object
    dest*: string
    case kind*: OpKind
    of opBind:
      src*: string
      readOnly*, optional*, devices*, children*, noFollowSymlink*: bool
      bindSource: ref BindSource      ## from openBindSource
    of opDir, opTmpfs:
      mode*: int
    of opSymlink:
      target*: string
    of opFile:
      content*: string
      fileMode*: int
    of opProc, opDevpts, opMqueue:
      discard

proc `=destroy`(self: var BindSource) =
  if self.fd >= 0:
    discard posix.close(self.fd)
    self.fd = -1

proc `=wasMoved`(self: var BindSource) =
  self.fd = -1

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

proc setMountAttr(fd: cint, readOnly, devices: bool, srcPath: string) =
  var attr = MountAttr(attrSet: MOUNT_ATTR_NOSUID)
  if readOnly: attr.attrSet = attr.attrSet or MOUNT_ATTR_RDONLY
  if not devices: attr.attrSet = attr.attrSet or MOUNT_ATTR_NODEV
  check(syscall(SYS_mount_setattr, fd, "".cstring, AT_EMPTY_PATH or AT_RECURSIVE,
                addr attr, sizeof(attr)), "mount_setattr " & srcPath)

proc createBindSource(op: Op): BindSource =
  ## Clone the source tree into a detached mount, while the host's file
  ## system is still visible. Read-only is applied to the whole tree at
  ## once with mount_setattr(), unlike bwrap, which remounts each submount.

  var flags = OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or AT_RECURSIVE
  if op.children:
    if not op.noFollowSymlink: die("cannot follow symlinks when binding children")
    # When binding children individually, the source path is not mounted
    flags = OPEN_TREE_CLOEXEC
  elif op.noFollowSymlink:
    flags = flags or AT_SYMLINK_NOFOLLOW

  var fd = cint(syscall(SYS_open_tree, AT_FDCWD, op.src.cstring, flags))
  if fd < 0:
    if op.optional and errno == ENOENT: 
      return BindSource(fd: -1)
    raiseOSError(osLastError(), "open_tree " & op.src)
  defer: discard posix.close(fd)

  proc transferFd(): cint =
    let fdToTransfer = fd;
    fd = -1
    return fdToTransfer

  var st: Stat
  check(fstat(fd, st), "fstat " & op.src)
  if not op.children and op.noFollowSymlink and posix.S_ISLNK(st.st_mode):
    let symlinkTarget = readlinkat(fd, "")
    return BindSource(fd: transferFd(), symlinkTarget: symlinkTarget)

  let isDir = posix.S_ISDIR(st.st_mode)

  if not op.children:
    setMountAttr(fd, op.readOnly, op.devices, op.src)
  elif not isDir:
    die(fmt"the source path {op.src} must be a directory when binding its children individually")

  return BindSource(fd: transferFd(), isDir: isDir)

proc openBindSource*(op: var Op) =
  let b = createBindSource(op)
  op.bindSource = new BindSource
  op.bindSource[] = b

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

proc applyOp*(op: var Op) =
  case op.kind
  of opBind:
    let bindSource = move(op.bindSource)
    assert bindSource != nil                 # from openBindSource
    if bindSource.fd < 0: return             # optional, and not found

    if op.noFollowSymlink and bindSource.symlinkTarget != "":
      # Create the symlink instead of bind-mounting the source
      createDir(op.dest.parentDir)
      createSymlink(bindSource.symlinkTarget, op.dest)

    else:
      createMountPoint(op.dest, bindSource.isDir)

      # Bind-mount individual entries directly under the source path
      if op.children:
        # Re-open the O_PATH fd to the source path with O_DIRECTORY,
        # so entries can be read with readdir
        let dirFd = check(openat(bindSource.fd, ".".cstring, O_RDONLY or O_DIRECTORY or O_CLOEXEC), 
                          fmt"openat {op.src}")
        defer: discard posix.close(dirFd)
        let dir = fdopendir(dirFd)
        if dir == nil: die(fmt"could not open directory {op.src} for reading")
        defer: discard posix.closedir(dir)

        # Loop over immediate directory entries
        while true:
          var dirEntry = readdir(dir)
          if dirEntry == nil: break

          var fileName = cast[cstring](addr dirEntry.d_name)
          if fileName == "." or fileName == "..": continue
          let srcPath = op.src / $fileName
          let destPath = op.dest / $fileName

          # Open the actual file or subdirectory to mount it
          var fileFd = cint(syscall(SYS_open_tree, bindSource.fd, fileName, OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC))
          if fileFd < 0: raiseOSError(osLastError(), fmt"open_tree {srcPath}")
          defer: discard posix.close(fileFd)
          setMountAttr(fileFd, op.readOnly, op.devices, srcPath)

          var st: Stat
          check(fstat(fileFd, st), fmt"fstat {srcPath}")

          createMountPoint(destPath, isDir = posix.S_ISDIR(st.st_mode))

          check(syscall(SYS_move_mount, fileFd, "".cstring, AT_FDCWD, destPath.cstring,
                        MOVE_MOUNT_F_EMPTY_PATH), "move_mount " & destPath)
        
      # Bind-mount the source path itself
      else:
        check(syscall(SYS_move_mount, bindSource.fd, "".cstring, AT_FDCWD, op.dest.cstring,
                      MOVE_MOUNT_F_EMPTY_PATH), "move_mount " & op.dest)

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
