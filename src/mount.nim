import std/[os, posix, strformat, strutils]
import ./failure
import ./linux

# ------------------------------------------------------------- Sandbox plan
#
# The command line and config files are translated into a list of
# operations, applied in order inside the new root, like bwrap's arguments.

type
  ## Captured handle to the source of a filesystem mount, required
  ## to access it after the original root filesystem has been pivoted away
  ## in the sandbox.
  BindSource = object
    ## File descriptor opened to the source path.
    ## This FD is a detached bind-mount (from open_tree), unless Op.children is true.
    fd: cint = -1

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

# Resource management for BindSource
proc `=destroy`(self: var BindSource) =
  if self.fd >= 0:
    discard posix.close(self.fd)
    self.fd = -1
proc `=wasMoved`(self: var BindSource) =
  self.fd = -1
proc `=copy`(self: var BindSource, src: BindSource) {.error.}
proc `=dup`(src: BindSource): BindSource {.error.}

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

  if not op.children:
    setMountAttr(fd, op.readOnly, op.devices, op.src)

  proc transferFd(): cint =
    let fdToTransfer = fd;
    fd = -1
    return fdToTransfer
  return BindSource(fd: transferFd())

proc openBindSource*(op: var Op) =
  let b = createBindSource(op)
  op.bindSource = new BindSource
  op.bindSource[] = b

proc mountFs*(fstype, dest: string, flags: int, data = "") =
  createDir(dest)
  check(mount(fstype.cstring, dest.cstring, fstype.cstring, culong(flags),
              if data == "": nil else: data.cstring),
        "mount " & fstype & " on " & dest)

proc bindSingleSourceToPath(srcFd: cint, srcPath: string, destPath: string) =
  ## Bind one source to the given destination path (in the current mount namespace).
  ## 
  ## The source must have been opened with open_tree.  What open_tree returned
  ## must be passed into srcFd.  The string srcPath is used only for error reporting.
  ## (The original path is from the original mount namespace, and is not accessible
  ## by name, when this procedure gets called.)

  var st: Stat
  check(fstat(srcFd, st), fmt"fstat {srcPath}")

  # Ensure parent directories created
  createDir(destPath.parentDir)

  # This procedure only reads a symbolic link if it had not been followed earlier
  # from createBindSource, i.e. when op.noFollowSymlinks is true.
  if posix.S_ISLNK(st.st_mode):
    let symlinkTarget = readlinkat(srcFd, "")
    createSymlink(symlinkTarget, destPath)
    return

  # Create the mount point for the directory/file to mount
  if posix.S_ISDIR(st.st_mode):
    createDir(destPath)
  elif not fileExists(destPath):
    let emptyFileFd = check(posix.open(destPath.cstring, O_WRONLY or O_CREAT or O_CLOEXEC, 0o644),
                            fmt"create {destPath}")
    discard posix.close(emptyFileFd)

  # Move what was already opened by open_tree into the desired destination
  check(syscall(SYS_move_mount, srcFd, "".cstring, AT_FDCWD, destPath.cstring,
                MOVE_MOUNT_F_EMPTY_PATH), "move_mount " & destPath)

proc applyOp*(op: var Op) =
  case op.kind
  of opBind:
    let bindSource = move(op.bindSource)     # implicitly close after this code finishes
    assert bindSource != nil                 # from openBindSource
    if bindSource.fd < 0: return             # optional, and not found

    # Bind-mount individual entries directly under the source directory
    if op.children:
      # Re-open the O_PATH fd to the source path with O_DIRECTORY,
      # so entries can be read with readdir
      let dirFd = check(openat(bindSource.fd, ".".cstring, O_RDONLY or O_DIRECTORY or O_CLOEXEC), 
                        fmt"openat {op.src}")
      let dir = fdopendir(dirFd)
      if dir == nil: 
        let error = osLastError()
        discard posix.close(dirFd)
        raiseOSError(error, fmt"could not open directory {op.src} for reading")
      defer: discard posix.closedir(dir)     # successful fdopendir takes ownership of dirFd

      # Loop over immediate directory entries except "." and ".."
      while true:
        resetErrno()
        var dirEntry = readdir(dir)
        if dirEntry == nil: 
          let error = osLastError()
          if error == OSErrorCode(0): break
          raiseOSError(error, fmt"failed to read an entry in the open directory {op.src}")

        let fileName = cast[cstring](addr dirEntry.d_name)
        if fileName == "." or fileName == "..": continue
        let srcPath = op.src / $fileName
        let destPath = op.dest / $fileName

        # Open the actual file or subdirectory to mount it.
        #
        # Note on why we need AT_RECURSIVE here:
        #   Typically the user would direct us to mount individual children in
        #   in a directory with bind mounts.  But in a user namespace, mounts 
        #   inherited from the host are locked, and the Linux kernel rejects a 
        #   non-recursive clone of a mount with locked children.  We would rather 
        #   that setting up the sandbox not fail in such cases.
        let fileFd = cint(syscall(SYS_open_tree, dirFd, fileName, 
                                  OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or 
                                  AT_RECURSIVE or AT_SYMLINK_NOFOLLOW))
        if fileFd < 0: raiseOSError(osLastError(), fmt"open_tree {srcPath}")
        defer: discard posix.close(fileFd)

        setMountAttr(fileFd, op.readOnly, op.devices, srcPath)
        bindSingleSourceToPath(fileFd, srcPath, destPath)

    # Bind the source directory/file/symlink itself
    else:
      bindSingleSourceToPath(bindSource.fd, op.src, op.dest)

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
