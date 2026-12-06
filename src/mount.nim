import std/[hashes, os, posix, sets, strformat, strutils]
import ./failure
import ./fs_utils
import ./linux

# ------------------------------------------------------------- Sandbox plan
#
# The command line and config files are translated into a list of
# operations, applied in order inside the new root, like bwrap's arguments.

type
  OpKind* = enum
    opBind, opDir, opTmpfs, opSymlink, opFile, opProc, opDevpts, opMqueue,
    opGenerate   ## pseudo-operation, resolved into opFile before applying
    opExec       ## pseudo-operation, taken out to run as a set-up program

  ## The files that agent-box knows how to generate, with the manifest
  ## (`generate PATH`) naming them by their conventional paths.
  GenerationSchema* = enum
    genPasswd = "/etc/passwd"
    genGroup = "/etc/group"
    genHosts = "/etc/hosts"
    genMachineId = "/etc/machine-id"

  UnixPerm* = distinct uint16

  Op* = object
    dest*: string

    ## Ignore the request if dest exists.  
    ##
    ## This flag is internally for implicitly-added operations that are
    ## automatically suppressed when the user specifies something else
    ## to do with the destination.
    ignoreIfDestExists*: bool

    ## Allow mounting over a mount that an earlier operation put at dest.
    ##
    ## Without this flag, that is an error, as it is probably a mistake in
    ## a manifest.  With it, the earlier mount remains, hidden beneath.
    ## Only meaningful for the operations that mount something.
    override*: bool

    ## The operation was added by agent-box itself, not by the user.
    ##
    ## A mount made by such an operation, e.g. the tmpfs for TMPDIR,
    ## can be mounted over without `override`.
    implicit*: bool

    ## For error messages: the line in the manifest, or the position of
    ## the argument on the command line; 0 if unknown
    sourceLine*: int

    case kind*: OpKind
    of opBind:
      src*: string
      readOnly*, optional*, devices*, children*, noFollowSymlink*: bool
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
    of opGenerate:
      schema*: GenerationSchema
    of opExec:
      argv*: seq[string]  ## argv[0] is the absolute path of the program
    of opProc, opDevpts, opMqueue:
      discard

const
  UnixPermDefaultDir* = UnixPerm(0o755'u16)  ## Standard permissions for a non-temporary directory
  UnixPermDefaultFile* = UnixPerm(0o644'u16) ## Standard permissions for a file

func `$`*(perm: UnixPerm): string = perm.uint16.int.toOct(4)


proc `$`*(op: Op): string =
  result = case op.kind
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
  of opGenerate: "generate " & $op.schema
  of opExec: "exec " & $op.argv
  if op.override: result.add(" override")

# ------------------------------------------------------------- Own mounts
#
# The mounts that operations have put at their destinations are remembered
# by their IDs, so that mounting over one of them, which is probably a mistake
# in a manifest, can be reported unless the operation has `override`.
# Identifying mounts, rather than comparing destination paths, catches any
# path that leads to the same place, e.g. through a symlink.  Mounts that come
# along with a recursive bind (e.g. the host's submounts) are not remembered,
# so they can be mounted over freely.

type
  MountId* = distinct uint64   ## Kernel's ID for a mount, from statx

proc `==`*(a, b: MountId): bool {.borrow.}
proc hash*(id: MountId): Hash {.borrow.}

proc statMount(fd: cint, pathForErrors: string): tuple[id: MountId, isMountRoot: bool] =
  ## The ID of the mount that the file descriptor `fd` is on, and whether
  ## `fd` refers to the root of that mount.
  ##
  ## The ID is the unique 64-bit one (Linux 6.8), or else the older one, which
  ## can be reused after a mount is freed.  But no mount is freed while the
  ## sandbox is set up, so either is good for comparing.
  var sx: Statx
  check(syscall(SYS_statx, fd, "".cstring, AT_EMPTY_PATH, STATX_MNT_ID_UNIQUE, addr sx),
        "statx", "getting the mount ID", path=pathForErrors)
  (MountId(sx.mntId), (sx.attributes and STATX_ATTR_MOUNT_ROOT) != 0)

proc checkMountTarget(targetFd: cint, ownMounts: HashSet[MountId], override: bool,
                      destPath: string) =
  ## Fail if an earlier operation already mounted something at the destination,
  ## opened as `targetFd`, unless `override` is set.
  if override: return
  let (id, isMountRoot) = statMount(targetFd, destPath)
  if isMountRoot and id in ownMounts:
    errno = EBUSY
    raiseSandboxError("move_mount", "an earlier operation already mounted here " &
                      "(specify 'override' to mount over it)", path=destPath)

proc attachMount(mntFd, targetFd: cint, ownMounts: var HashSet[MountId], implicit: bool,
                 destPath: string, note = "") =
  ## Move the detached mount `mntFd` onto the destination opened as `targetFd`,
  ## and remember it as our own mount, unless the operation is implicit.
  check(syscall(SYS_move_mount, mntFd, "".cstring, targetFd, "".cstring,
                MOVE_MOUNT_F_EMPTY_PATH or MOVE_MOUNT_T_EMPTY_PATH),
        "move_mount", note, path=destPath)
  # The mount keeps its ID when it is attached
  if not implicit: ownMounts.incl(statMount(mntFd, destPath).id)

proc openBindSource(op: Op): cint =
  ## Open the source of the bind-mount, by its path on the host.
  ##
  ## If op.children is false, the result is a detached
  ## bind-mount from open_tree, to be moved onto its destination.
  ##
  ## If op.children is true, the result is a file descriptor to the directory,
  ## from openat, which can be read from.  It is not to be bind-mounted
  ## but its children are.
  ##
  ## Returns the file descriptor, which the caller must close, or -1 if the
  ## source does not exist and the operation is optional.

  var fd: cint
  if op.children:
    # Note we must necessarily follow symlinks on the source path, 
    # since we need to read it as a directory.  The flag op.noFollowSymlink
    # is to be interpreted for the children only.
    fd = openat(AT_FDCWD, op.src.cstring, O_RDONLY or O_DIRECTORY or O_CLOEXEC)
    if fd < 0 and errno == ENOTDIR:
      raiseSandboxError("openat", "bind source must be a directory to mount its children", path=op.src)
  else:
    let flags = OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or AT_RECURSIVE or
                (if op.noFollowSymlink: AT_SYMLINK_NOFOLLOW else: cint(0))
    fd = cint(syscall(SYS_open_tree, AT_FDCWD, op.src.cstring, flags))
  
  if fd < 0:
    if op.optional and errno == ENOENT: return -1
    let operation = if op.children: "openat" else: "open_tree"
    raiseSandboxError(operation, path=op.src)

  return fd

proc fsContextMessage(fsFd: cint): string =
  ## The kernel's message, if any, explaining why an operation on the
  ## filesystem context `fsFd` (from fsopen) failed.  errno is preserved.
  let saved = errno
  var buf: array[512, char]
  let n = posix.read(fsFd, addr buf[0], buf.len)
  errno = saved
  # Each message is prefixed by its kind ("e ", "w ", "i ") and a space
  if n > 2: result = newString(n - 2); copyMem(addr result[0], addr buf[2], n - 2)

proc createFs*(fstype: string, attrs: uint64, options: string, dest: string,
               optional = false): cint =
  ## Create a new instance of the filesystem `fstype`, as a detached mount
  ## (attached nowhere).  `attrs` are MOUNT_ATTR_* flags; `options` is a
  ## comma-separated list of options (each "key=value", or "key" for a flag).
  ## `dest` is where it is to be mounted, used only in error messages.
  ##
  ## Returns the file descriptor for the mount (O_CLOEXEC), which the caller
  ## must close.  Closing it while the mount is still detached unmounts it.
  ##
  ## If `optional`, and the kernel does not support `fstype` at all (ENODEV,
  ## e.g. compiled out), returns -1 instead of raising an error.
  let fsFd = cint(syscall(SYS_fsopen, fstype.cstring, FSOPEN_CLOEXEC))
  if fsFd < 0:
    if optional and errno == ENODEV: return -1
    raiseSandboxError("fsopen", fstype, path=dest)
  defer: discard posix.close(fsFd)

  proc fail(operation, what: string) {.noreturn.} =
    var note = fstype
    if what != "": note.add(" " & what)
    let msg = fsContextMessage(fsFd)
    if msg != "": note.add(" (" & msg & ")")
    raiseSandboxError(operation, note, path=dest)

  # The source shown in /proc/self/mountinfo, as with mount(2) before
  if syscall(SYS_fsconfig, fsFd, FSCONFIG_SET_STRING, "source".cstring, fstype.cstring, cint(0)) < 0:
    fail("fsconfig", "setting source")

  for option in options.split(','):
    if option == "": continue
    let eq = option.find('=')
    let r = if eq < 0:
              syscall(SYS_fsconfig, fsFd, FSCONFIG_SET_FLAG, option.cstring, cstring(nil), cint(0))
            else:
              syscall(SYS_fsconfig, fsFd, FSCONFIG_SET_STRING, option[0 ..< eq].cstring,
                      option[eq + 1 .. ^1].cstring, cint(0))
    if r < 0: fail("fsconfig", "option " & option)

  if syscall(SYS_fsconfig, fsFd, FSCONFIG_CMD_CREATE, cstring(nil), cstring(nil), cint(0)) < 0:
    fail("fsconfig", "creating filesystem")

  let mntFd = cint(syscall(SYS_fsmount, fsFd, FSMOUNT_CLOEXEC, cuint(attrs)))
  if mntFd < 0: fail("fsmount", "")
  return mntFd

proc canMountOnDetached*(): bool =
  ## Whether the kernel allows mounting onto a detached mount (Linux 6.15).
  ## Tried with two small tmpfs instances.
  when defined(agentBoxForceStaging):
    return false    # for testing the fallback for older kernels
  let a = createFs("tmpfs", 0, "size=4k", "<probe>")
  defer: discard posix.close(a)
  let b = createFs("tmpfs", 0, "size=4k", "<probe>")
  defer: discard posix.close(b)
  if syscall(SYS_move_mount, b, "".cstring, a, "".cstring,
             MOVE_MOUNT_F_EMPTY_PATH or MOVE_MOUNT_T_EMPTY_PATH) == 0:
    return true
  if errno == EINVAL: return false
  raiseSandboxError("move_mount", "checking if mounting onto a detached mount is supported")

proc mountFs(op: Op, rootFd: cint, ownMounts: var HashSet[MountId],
             fstype: string, attrs: uint64, options = "", optional = false) =
  ## Mount a new instance of the filesystem `fstype` on `op.dest`, creating it
  ## as a directory if necessary.  `attrs`, `options` and `optional` are as for
  ## `createFs`; if `optional` and the kernel lacks `fstype`, nothing is done
  ## (not even creating the directory).
  ## `op.dest` is resolved within the directory `rootFd` (see fs_utils).
  let mntFd = createFs(fstype, attrs, options, op.dest, optional)
  if mntFd < 0: return
  defer: discard posix.close(mntFd)
  let targetFd = openOrCreateDirAt(rootFd, op.dest)
  defer: discard posix.close(targetFd)
  checkMountTarget(targetFd, ownMounts, op.override, op.dest)
  attachMount(mntFd, targetFd, ownMounts, op.implicit, op.dest, note=fstype)

proc writeAll(fd: cint, data: string, pathForErrors: string) =
  ## Write all of `data` to `fd`, continuing after short writes
  var written = 0
  while written < data.len:
    let n = posix.write(fd, unsafeAddr data[written], data.len - written)
    if n < 0:
      if errno == EINTR: continue
      raiseSandboxError("write", path=pathForErrors)
    written += n

proc bindSingleSource(op: Op, srcFd: cint, srcPath: string, rootFd: cint, destPath: string,
                      ownMounts: var HashSet[MountId]) =
  ## Bind one source to the given destination path (in the current mount namespace).
  ## 
  ## srcFd must have be a detached bind-mount as returned by open_tree with
  ## OPEN_TREE_CLONE. The string srcPath is used only for error reporting.
  ## (The original path is from the original mount namespace, and is not 
  ## accessible by name, when this procedure gets called.)
  ##
  ## destPath is resolved within the directory rootFd (see fs_utils).
  ## The other settings are taken from `op`.
  ##
  ## If the bind-mount is to be read-only, that attribute is applied to the whole 
  ## tree at once with mount_setattr(), unlike bwrap, which remounts each submount.

  var st: Stat
  check(fstat(srcFd, st), "fstat", path=srcPath)

  # This procedure only reads a symbolic link if it had not been followed by the
  # kernel, through the system call open_tree or openat, i.e. this branch can
  # only be activated when op.noFollowSymlinks is true.  In that case we are
  # specifically not to bind-mount the source: we re-create the symlink in the
  # sandbox's filesystem view and then abandon the detached bind-mount.
  if posix.S_ISLNK(st.st_mode):
    var symlinkTarget: string
    check(readlinkat(srcFd, "", symlinkTarget), "readlinkat", path=srcPath)
    let (parentFd, name) = ensureParentDirAt(rootFd, destPath)
    defer: discard posix.close(parentFd)
    check(symlinkat(symlinkTarget.cstring, parentFd, name.cstring), "symlinkat", path=destPath)
    return

  # Open (creating as necessary) the mount point, and its ancestor directories.
  # (For a directory, the last step is not split off, so that the destination
  # can be "/", which has no last step.)
  let targetFd = if posix.S_ISDIR(st.st_mode): openOrCreateDirAt(rootFd, destPath)
                 else: openOrCreateFileAt(rootFd, destPath, Mode(UnixPermDefaultFile.uint16))
  defer: discard posix.close(targetFd)
  checkMountTarget(targetFd, ownMounts, op.override, destPath)

  # Set attributes on bind-mount
  var attr = MountAttr(attrSet: MOUNT_ATTR_NOSUID)
  if op.readOnly: attr.attrSet = attr.attrSet or MOUNT_ATTR_RDONLY
  if not op.devices: attr.attrSet = attr.attrSet or MOUNT_ATTR_NODEV
  check(syscall(SYS_mount_setattr, srcFd, "".cstring, AT_EMPTY_PATH or AT_RECURSIVE,
                addr attr, sizeof(attr)), "mount_setattr", path=srcPath)

  # Move what was already opened by open_tree onto the mount point
  attachMount(srcFd, targetFd, ownMounts, op.implicit, destPath)

proc applyOp*(op: Op, rootFd: cint, ownMounts: var HashSet[MountId]) =
  ## Apply the operation, with destination paths resolved within the directory
  ## `rootFd`, the sandbox's new root (see fs_utils).  Sources are resolved
  ## normally, i.e. on the host.
  ##
  ## `ownMounts` has the mounts that earlier operations have put at their
  ## destinations (see checkMountTarget).  The caller starts with an empty set,
  ## and passes the same one for each operation in turn.
  if op.ignoreIfDestExists:
    # Roughly speaking, skip if the destination exists.  We use O_NOFOLLOW (like `lstat`
    # instead of `stat`) so that a broken symlink (in the final path step) counts as
    # existence, and we do not try to overwrite it.  If intermediate path steps are broken,
    # this fails with `ENOENT`, so that here we cannot distinguish that condition from when
    # only the final path component does not exist, but an error should come out as the
    # current operation gets applied.
    let fd = openInRoot(rootFd, op.dest, O_PATH or O_NOFOLLOW or O_CLOEXEC)
    if fd >= 0:
      discard posix.close(fd)
      return
    if errno != ENOENT:
      raiseSandboxError("openat", "checking if destination already exists", path=op.dest)

  case op.kind
  of opBind:
    let srcFd = openBindSource(op)
    if srcFd < 0: return                     # optional, and not found

    # Bind-mount individual entries directly under the source directory
    if op.children:
      let dir = fdopendir(srcFd)
      if dir == nil:
        defer: discard posix.close(srcFd)    # defer to ensure last error code is not polluted
        raiseSandboxError("fdopendir", "could not open bind source to list its children", path=op.src)
      defer: discard posix.closedir(dir)     # fdopendir takes ownership of srcFd on success

      # The destination directory, in which the children are mounted
      discard posix.close(openOrCreateDirAt(rootFd, op.dest))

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

        # Open the actual file or subdirectory to mount it.
        #
        # Note on why we need AT_RECURSIVE here:
        #   Typically the user would direct us to mount individual children in
        #   in a directory without bind mounts.  But in a user namespace, mounts 
        #   inherited from the host are locked, and the Linux kernel rejects a 
        #   non-recursive clone of a mount with locked children.  We would rather 
        #   that setting up the sandbox not fail in such cases.
        let fileFd = cint(syscall(SYS_open_tree, srcFd, fileName,
                                  OPEN_TREE_CLONE or OPEN_TREE_CLOEXEC or AT_RECURSIVE or
                                  (if op.noFollowSymlink: AT_SYMLINK_NOFOLLOW else: cint(0))))
        if fileFd < 0: 
          raiseSandboxError("open_tree", "opening a child entry as the bind source", path=srcPath)
        defer: discard posix.close(fileFd)

        bindSingleSource(op, fileFd, srcPath, rootFd, op.dest & "/" & $fileName, ownMounts)

    # Bind the source directory/file/symlink itself
    else:
      defer: discard posix.close(srcFd)
      bindSingleSource(op, srcFd, op.src, rootFd, op.dest, ownMounts)

  of opDir:
    discard posix.close(openOrCreateDirAt(rootFd, op.dest, Mode(op.dirPerm.uint16)))

  of opTmpfs:
    var mountStr = "mode=0" & $op.tmpFsPerm
    if op.size >= 0: mountStr.add(fmt",size={op.size}")
    op.mountFs(rootFd, ownMounts, "tmpfs", MOUNT_ATTR_NOSUID or MOUNT_ATTR_NODEV, mountStr)

  of opSymlink:
    let (parentFd, name) = ensureParentDirAt(rootFd, op.dest)
    defer: discard posix.close(parentFd)
    check(symlinkat(op.target.cstring, parentFd, name.cstring), "symlinkat", path=op.dest)

  of opFile:
    discard posix.close(ensureParentDirAt(rootFd, op.dest).dirFd)
    # Opened by the whole path, so that it is resolved within rootFd.  O_EXCL: the file
    # must not exist yet (not even as a symlink), so that nothing that an earlier
    # operation put there, e.g. a file in a read/write bind from the host, gets
    # overwritten.
    let mode = Mode(op.fileMode.uint16)
    let fd = check(openInRoot(rootFd, op.dest, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, mode),
                   "openat", "creating file", path=op.dest)
    defer: discard posix.close(fd)
    writeAll(fd, op.content, op.dest)
    check(fchmod(fd, mode), "fchmod", path=op.dest)

  of opProc:
    op.mountFs(rootFd, ownMounts, "proc", MOUNT_ATTR_NOSUID or MOUNT_ATTR_NODEV or MOUNT_ATTR_NOEXEC)

  of opDevpts:
    op.mountFs(rootFd, ownMounts, "devpts", MOUNT_ATTR_NOSUID or MOUNT_ATTR_NOEXEC, "newinstance,ptmxmode=0666,mode=620")

  of opGenerate, opExec:
    raiseAssert "pseudo-operation must be taken out before applying: " & $op

  of opMqueue:
    # Skipped if the kernel is built without POSIX message queues
    op.mountFs(rootFd, ownMounts, "mqueue", MOUNT_ATTR_NOSUID or MOUNT_ATTR_NODEV or MOUNT_ATTR_NOEXEC,
               optional=true)
