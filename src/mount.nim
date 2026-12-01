import std/[os, posix, strformat, strutils]
import ./failure
import ./fs_utils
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

  UnixPerm* = distinct uint16

  Op* = object
    dest*: string

    ## Ignore the request if dest exists.  
    ##
    ## This flag is internally for implicitly-added operations that are
    ## automatically suppressed when the user specifies something else
    ## to do with the destination.
    ignoreIfDestExists*: bool

    case kind*: OpKind
    of opBind:
      src*: string
      readOnly*, optional*, devices*, children*, noFollowSymlink*: bool
      bindSource: ref BindSource      ## from openBindSource
    of opDir:
      dirPerm*: UnixPerm
    of opTmpfs:
      tmpfsPerm*: UnixPerm
      size*: int64      ## limit on size tmpfs enforced by mount option; -1 means not limited
    of opSymlink:
      target*: string
    of opFile:
      content*: string
      fileMode*: UnixPerm
    of opProc, opDevpts, opMqueue:
      discard

const
  UnixPermDefaultDir* = UnixPerm(0o755'u16)  ## Standard permissions for a non-temporary directory
  UnixPermDefaultFile* = UnixPerm(0o644'u16) ## Standard permissions for a file
  UnixPermTempDir* = UnixPerm(0o1777'u16)    ## Standard permissions for a temporary directory

func `$`*(perm: UnixPerm): string = perm.uint16.int.toOct(4)


# Resource management for BindSource
proc `=destroy`(self: var BindSource) =
  if self.fd >= 0:
    discard posix.close(self.fd)
    self.fd = -1
proc `=wasMoved`(self: var BindSource) =
  self.fd = -1
proc `=copy`(self: var BindSource, src: BindSource) {.error.}
proc `=dup`(src: BindSource): BindSource {.error.}

proc `$`*(op: Op): string =
  case op.kind
  of opBind:
    (if op.devices: "dev-bind" elif op.readOnly: "ro-bind" else: "bind") &
      (if op.optional: "-try " else: " ") & op.src & " " & op.dest &
      (if op.children: " children" else: "") & 
      (if op.noFollowSymlink: " symlink" else: "")
  of opDir: "dir " & op.dest
  of opTmpfs: "tmpfs (mode " & $op.tmpfsPerm & ") " & op.dest
  of opSymlink: "symlink " & op.target & " " & op.dest
  of opFile: "file " & op.dest & " <<" & op.content.strip.replace("\n", "\\n") & ">>"
  of opProc: "proc " & op.dest
  of opDevpts: "devpts " & op.dest
  of opMqueue: "mqueue " & op.dest

proc createBindSource(op: Op): BindSource =
  ## Open the source of the bind-mount, while the host's filesystem is still
  ## visible.  The file descriptor is retained for mounting into the sandbox's
  ## filesystem view.
  ##
  ## Technically, the returned BindSource encapsulates the source as a detached 
  ## bind-mount as returned by the system call open_tree.  It and its contents 
  ## can still be accessed after umount2(…., MNT_DETACH) on the host's root.

  var fd: cint

  if op.children:
    # Children cannot follow symlinks because they get opened after the original
    # root filesystem has been pivoted away, so they might not resolve to their
    # correct targets.  To follow symlinks properly, we could open all of the 
    # children before pivoting, but BindSource would need to keep a list of
    # all the children, and if there are many files in the directory, we may
    # run afoul of limits on the number of open file descriptors.
    #
    # Note that we must follow symlinks on the the parent path (below), since it
    # be an actual directory, for us to read the children's entries from it.
    assert op.noFollowSymlink
    
  let flags = OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or AT_RECURSIVE or
              (if op.noFollowSymlink and not op.children: AT_SYMLINK_NOFOLLOW else: cint(0))
  fd = cint(syscall(SYS_open_tree, AT_FDCWD, op.src.cstring, flags))
  
  if fd < 0:
    if op.optional and errno == ENOENT: return BindSource(fd: -1)
    let operation = if op.children: "openat" else: "open_tree"
    raiseSandboxError(operation, path=op.src)

  return BindSource(fd: fd)

proc prepare*(op: var Op) =
  ## Prepare to execute operations for the mount namespace, when the original root
  ## filesystem is still available. 
  ## 
  ## In particular, for [OpKind.opBind], file descriptors to the source paths need
  ## to be opened, before pivoting the root filesystem.  [applyOp], which is executed
  ## after pivoting, requires this procedure to be called first so that it can still
  ## access the source paths from the original root filesystem.

  if op.kind == OpKind.opBind:
    let b = createBindSource(op)
    op.bindSource = new BindSource
    op.bindSource[] = b

proc mountFs*(fstype, dest: string, flags: int, data = "") =
  ensureDir(dest)
  check(mount(fstype.cstring, dest.cstring, fstype.cstring, culong(flags),
              if data == "": nil else: data.cstring),
        "mount", fstype, path=dest)

proc bindSingleSourceToPath(srcFd: cint, srcPath, destPath: string, readOnly, devices: bool) =
  ## Bind one source to the given destination path (in the current mount namespace).
  ## 
  ## srcFd must have be a detached bind-mount as returned by open_tree with
  ## OPEN_TREE_CLONE. The string srcPath is used only for error reporting.
  ## (The original path is from the original mount namespace, and is not 
  ## accessible by name, when this procedure gets called.)
  ## 
  ## If the bind-mount is to be read-only, that attribute is applied to the whole 
  ## tree at once with mount_setattr(), unlike bwrap, which remounts each submount.

  var st: Stat
  check(fstat(srcFd, st), "fstat", path=srcPath)

  # Ensure ancestor directories created, and the destination itself if it is a
  # directory.  (Splitting off the last step is not done for a directory, so that
  # the destination can be "/", which has no last step.)
  if posix.S_ISDIR(st.st_mode):
    ensureDir(destPath)
  else:
    ensureDir(splitLast(destPath).dir)

  # This procedure only reads a symbolic link if it had not been followed by the
  # kernel, through the system call open_tree or openat, i.e. this branch can
  # only be activated when op.noFollowSymlinks is true.  In that case we are
  # specifically not to bind-mount the source: we re-create the symlink in the
  # sandbox's filesystem view and then abandon the detached bind-mount.
  if posix.S_ISLNK(st.st_mode):
    var symlinkTarget: string
    check(readlinkat(srcFd, "", symlinkTarget), "readlinkat", path=destPath)
    createSymlink(symlinkTarget, destPath)
    return

  # Create the mount point for a file to mount
  if not posix.S_ISDIR(st.st_mode) and not fileExists(destPath):
    let emptyFileFd = check(posix.open(destPath.cstring, O_WRONLY or O_CREAT or O_CLOEXEC, 0o644),
                            "open", "creating mount point", path=destPath)
    discard posix.close(emptyFileFd)

  # Set attributes on bind-mount
  var attr = MountAttr(attrSet: MOUNT_ATTR_NOSUID)
  if readOnly: attr.attrSet = attr.attrSet or MOUNT_ATTR_RDONLY
  if not devices: attr.attrSet = attr.attrSet or MOUNT_ATTR_NODEV
  check(syscall(SYS_mount_setattr, srcFd, "".cstring, AT_EMPTY_PATH or AT_RECURSIVE,
                addr attr, sizeof(attr)), "mount_setattr", path=srcPath)

  # Move what was already opened by open_tree into the desired destination
  check(syscall(SYS_move_mount, srcFd, "".cstring, AT_FDCWD, destPath.cstring,
                MOVE_MOUNT_F_EMPTY_PATH), "move_mount", path=destPath)

proc applyOp*(op: var Op) =
  if op.ignoreIfDestExists:
    # Roughly speaking, skip if the destination exists.  We use `lstat` instead of `stat`
    # so that a broken symlink (in the final path step) counts as existence, and we do
    # not try to overwrite it.  If intermediate path steps are broken, `lstat` returns
    # `ENOENT`, so that here we cannot distinguish that condition from when only the final 
    # path component does not exist, but an error should come out as the current operation 
    # gets applied.
    var st: Stat
    let status = posix.lstat(op.dest.cstring, st)
    if status == 0: return
    if errno != ENOENT:
      check(status, "stat", "checking if destination already exists", path=op.dest)

  case op.kind
  of opBind:
    let bindSource = move(op.bindSource)     # implicitly close after this code finishes
    assert bindSource != nil                 # from openBindSource
    if bindSource.fd < 0: return             # optional, and not found

    # Bind-mount individual entries directly under the source directory
    if op.children:
      # Re-open the FD to the source directory, so that we can apply the flag 
      # O_DIRECTORY, and also because fdopendir below must own the FD we pass it.
      let dirFd = check(openat(bindSource.fd, ".".cstring, O_RDONLY or O_DIRECTORY or O_CLOEXEC), 
                        "openat", path=op.src)
      if dirFd < 0 and errno == ENOTDIR:
        raiseSandboxError("openat", "bind source must be a directory to mount its children", path=op.src)
      let dir = fdopendir(dirFd)
      if dir == nil:
        defer: discard posix.close(dirFd)    # defer to ensure last error code is not polluted
        raiseSandboxError("fdopendir", "could not open bind source to list its children", path=op.src)
      defer: discard posix.closedir(dir)

      # Loop over immediate directory entries except "." and ".."
      while true:
        resetErrno()
        var dirEntry = readdir(dir)
        if dirEntry == nil: 
          if errno == 0: break
          raiseSandboxError("readdir", "could not read the next child entry of the bind source", path=op.src)

        let fileName = cast[cstring](addr dirEntry.d_name)
        if fileName == "." or fileName == "..": continue
        let srcPath = op.src / $fileName
        let destPath = op.dest & "/" & $fileName   # not `/`, which normalizes lexically

        # Open the actual file or subdirectory to mount it.
        #
        # Note on why we need AT_RECURSIVE here:
        #   Typically the user would direct us to mount individual children in
        #   in a directory without bind mounts.  But in a user namespace, mounts 
        #   inherited from the host are locked, and the Linux kernel rejects a 
        #   non-recursive clone of a mount with locked children.  We would rather 
        #   that setting up the sandbox not fail in such cases.
        let fileFd = cint(syscall(SYS_open_tree, dirFd, fileName, 
                                  OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or 
                                  AT_RECURSIVE or AT_SYMLINK_NOFOLLOW))
        if fileFd < 0: 
          raiseSandboxError("open_tree", "opening a child entry as the bind source", path=srcPath)
        defer: discard posix.close(fileFd)

        bindSingleSourceToPath(fileFd, srcPath, destPath, op.readOnly, op.devices)

    # Bind the source directory/file/symlink itself
    else:
      bindSingleSourceToPath(bindSource.fd, op.src, op.dest, op.readOnly, op.devices)

  of opDir:
    ensureDir(op.dest, Mode(op.dirPerm.uint16))

  of opTmpfs:
    var mountStr = "mode=0" & $op.tmpFsPerm
    if op.size >= 0: mountStr.add(fmt",size={op.size}")
    mountFs("tmpfs", op.dest, MS_NOSUID or MS_NODEV, mountStr)

  of opSymlink:
    ensureDir(splitLast(op.dest).dir)
    createSymlink(op.target, op.dest)

  of opFile:
    ensureDir(splitLast(op.dest).dir)
    writeFile(op.dest, op.content)
    check(chmod(op.dest.cstring, Mode(op.fileMode.uint16.int)), "chmod", path=op.dest)

  of opProc:
    mountFs("proc", op.dest, MS_NOSUID or MS_NODEV or MS_NOEXEC)

  of opDevpts:
    mountFs("devpts", op.dest, MS_NOSUID or MS_NOEXEC, "newinstance,ptmxmode=0666,mode=620")

  of opMqueue:
    mountFs("mqueue", op.dest, MS_NOSUID or MS_NODEV or MS_NOEXEC)
