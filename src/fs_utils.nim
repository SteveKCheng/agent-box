# ------------------------------------------------------------- Filesystem utilities
#
# Replacements for procedures in Nim's `os` module whose behavior is not what
# agent-box wants.  See notes/paths.md.
#
# `os.createDir` has these problems:
#
#   - When a path step exists but is not a directory, it raises `IOError`
#     without an errno; other failures raise `OSError`.  Neither says which
#     operation failed.
#   - The mode is always 0o777 minus the umask.
#   - It works on path strings, checking with `stat` after `mkdir` fails with
#     EEXIST, so concurrent changes to the filesystem (e.g. by the host, inside
#     a read-write bind mount) can make it act on something else.
#
# `ensureDir` walks the path one step at a time with `openat`, holding a file
# descriptor to the directory reached so far, and creates missing steps with
# `mkdirat` relative to that descriptor.  Each step is resolved by the kernel,
# exactly as `open` would resolve the whole path: symbolic links are followed,
# and `..` goes to the parent of the directory actually reached.  Nothing is
# normalized lexically.
#
# A consequence (accepted) is that `x/../y` creates `x` if it does not exist,
# since the kernel needs `x` to exist to resolve `x/..`.

import std/posix
import ./failure
import ./linux

const
  DefaultDirMode* = Mode(0o755)

  ## Maximum number of times to retry a step that keeps disappearing between
  ## `mkdirat` reporting EEXIST and `openat` reporting ENOENT
  maxStepRetries = 8

proc raiseErrno(code: cint, operation: string, note: string, path: string) {.noreturn.} =
  errno = code
  raiseSandboxError(operation, note, path)

proc closeKeepErrno(fd: cint) =
  ## Close an FD without clobbering errno, for use on error paths
  if fd >= 0:
    let saved = errno
    discard posix.close(fd)
    errno = saved

func makeAbsolute*(baseDir: string, path: string): string = 
  ## Ensure a path is absolute.
  ## 
  ## `baseDir` is assumed to be an absolute path.
  ## 
  ## The built-in `/` operator in Nim for paths calls [joinPath], which 
  ## lexically reduces any path steps of `..`.  That is incorrect if a
  ## step involves a symlink.  Therefore this function always does straight 
  ## concatenation of `baseDir` and `path`, whenever `path` is relative.  
  ## 
  ## When the returned path is later opened by the Linux kernel, 
  ## it will be properly resolved according to the standard and conventional
  ## algorithm.
  ## 
  ## If `path` is already absolute, this function passes it out unchanged.
  ## 
  ## Here, by “absolute path” we mean only a path that is rooted, i.e. begins
  ## with `/`.  There may be intermediate path steps of `..` which have
  ## not been reduced.
  if path.len != 0 and path[0] == '/':
    path
  else:
    baseDir & "/" & path

proc splitLast*(path: string): tuple[dir, name: string] =
  ## Split `path` into the directory containing the last step, and the name of
  ## the last step, without interpreting `..` or symbolic links.
  ##
  ## Unlike `os.parentDir`, this does not normalize; `dir` is a prefix of
  ## `path` that the kernel resolves the same way as it would within the
  ## whole path.  `os.splitPath` does not normalize either, but this differs
  ## from it in that trailing slashes are ignored, `dir` is "." when there is
  ## no slash, and "/" for a step at the root.
  ##
  ## The last step must be a name: raises SandboxError (EINVAL) if it is
  ## empty, "." or "..", because those do not name an entry that could be
  ## created in `dir`.
  var last = path.len
  while last > 1 and path[last - 1] == '/': dec last
  var sep = last - 1
  while sep >= 0 and path[sep] != '/': dec sep
  let name = path.substr(sep + 1, last - 1)
  if name.len == 0 or name == "." or name == "..":
    raiseErrno(EINVAL, "splitLast", "path does not end in a name", path)

  var dirEnd = sep
  while dirEnd > 0 and path[dirEnd - 1] == '/': dec dirEnd
  let dir = if sep < 0: "." elif dirEnd == 0: "/" else: path.substr(0, dirEnd - 1)
  return (dir, name)

proc joinForErrors(base, path: string): string =
  ## The path to show in error messages, for `path` relative to a directory `base`
  if base.len == 0 or (path.len > 0 and path[0] == '/'): path
  elif path.len == 0: base
  else: base & "/" & path

proc openOrCreateDirAt*(atFd: cint, path: string, mode = DefaultDirMode,
                        parentMode = DefaultDirMode, basePath = ""): cint =
  ## Open the directory `path`, creating it and any missing ancestors.
  ##
  ## A relative `path` is resolved from the directory `atFd`, which may be
  ## AT_FDCWD.  `basePath` is the path of that directory, used only in error
  ## messages.
  ##
  ## Returns a file descriptor (O_CLOEXEC) to the directory, which the caller must
  ## close.  It is suitable as the `dirfd` of the `*at` system calls.  It may
  ## be an O_PATH descriptor, so it cannot be used for reading the directory.
  ##
  ## A directory created for the last step gets exactly `mode`, and one created
  ## for an earlier step gets exactly `parentMode`; the umask does not apply.
  ## Existing directories are left alone.
  ##
  ## Raises SandboxError, with the errno, the failed system call and the path
  ## up to and including the step that failed.  In particular, a step that
  ## exists but is not a directory (after following symbolic links) gives
  ## ENOTDIR, and a dangling symbolic link gives ENOENT.
  if path.len == 0:
    raiseErrno(ENOENT, "openat", "empty path for directory", basePath)

  var dirFd = check(openat(if path[0] == '/': cint(AT_FDCWD) else: atFd,
                           (if path[0] == '/': "/" else: ".").cstring,
                           O_PATH or O_DIRECTORY or O_CLOEXEC),
                    "openat", "opening start of path", path=joinForErrors(basePath, path))

  # Locate the next step in `path`, from position `i`
  var i = 0
  while true:
    while i < path.len and path[i] == '/': inc i
    if i >= path.len: break
    var j = i
    while j < path.len and path[j] != '/': inc j
    let name = path.substr(i, j - 1)
    let prefix = joinForErrors(basePath, path.substr(0, j - 1))
    var k = j
    while k < path.len and path[k] == '/': inc k
    let isLast = k >= path.len
    i = j

    if name == ".": continue

    var retries = 0
    while true:
      # Try to open an existing directory (following symlinks)
      let nextFd = openat(dirFd, name.cstring, O_PATH or O_DIRECTORY or O_CLOEXEC)
      if nextFd >= 0:
        discard posix.close(dirFd)
        dirFd = nextFd
        break
      if errno != ENOENT:
        closeKeepErrno(dirFd)
        raiseSandboxError("openat", "opening directory", prefix)

      # Not found: try to create it.  The initial mode lets us open it to fchmod.
      if mkdirat(dirFd, name.cstring, Mode(0o700)) == 0:
        # Open what we just created, without following a symlink that might
        # have replaced it in the meantime.  O_RDONLY (not O_PATH) for fchmod.
        let newFd = openat(dirFd, name.cstring,
                           O_RDONLY or O_DIRECTORY or O_NOFOLLOW or O_CLOEXEC)
        if newFd < 0:
          closeKeepErrno(dirFd)
          raiseSandboxError("openat", "opening directory just created", prefix)
        discard posix.close(dirFd)
        dirFd = newFd
        if fchmod(dirFd, if isLast: mode else: parentMode) < 0:
          closeKeepErrno(dirFd)
          raiseSandboxError("fchmod", "setting mode of directory just created", prefix)
        break

      if errno != EEXIST:
        closeKeepErrno(dirFd)
        raiseSandboxError("mkdirat", "creating directory", prefix)

      # EEXIST after ENOENT: either a dangling symlink, or something raced us.
      var st: Stat
      if fstatat(dirFd, name.cstring, st, AT_SYMLINK_NOFOLLOW) == 0 and S_ISLNK(st.st_mode):
        closeKeepErrno(dirFd)
        raiseErrno(ENOENT, "openat", "dangling symbolic link in path of directory", prefix)
      inc retries
      if retries >= maxStepRetries:
        closeKeepErrno(dirFd)
        raiseErrno(EAGAIN, "mkdirat", "directory keeps changing while being created", prefix)

  return dirFd

proc openOrCreateDir*(path: string, mode = DefaultDirMode,
                      parentMode = DefaultDirMode): cint =
  ## `openOrCreateDirAt` relative to the current directory
  openOrCreateDirAt(AT_FDCWD, path, mode, parentMode)

proc ensureDir*(path: string, mode = DefaultDirMode, parentMode = DefaultDirMode) =
  ## Ensure `path` is a directory, creating it and any missing ancestors.
  ## See `openOrCreateDir` for details.
  discard posix.close(openOrCreateDir(path, mode, parentMode))

proc ensureParentDirAt*(atFd: cint, path: string, parentMode = DefaultDirMode,
                         basePath = ""): tuple[dirFd: cint, name: string] =
  ## Ensure the directory containing `path` exists, creating it and any missing ancestors,
  ## for creating `path` itself afterwards.
  ##
  ## Returns a descriptor to the containing directory, which the caller must close,
  ## and the name of `path`'s last step, to pass to `mkdirat`, `symlinkat`, `openat`,
  ## `move_mount`, etc.  This replaces `createDir(path.parentDir)`, which
  ## normalizes `..` lexically.
  ##
  ## A relative `path` is resolved from the directory `atFd`, which may be
  ## AT_FDCWD; `basePath` is as for `openOrCreateDirAt`.
  let (dir, name) = splitLast(path)
  return (openOrCreateDirAt(atFd, dir, parentMode, parentMode, basePath), name)

proc openOrCreateFileAt*(dirFd: cint, name: string, mode: Mode, pathForErrors: string): cint =
  ## Open the file `name` in the directory `dirFd`, creating it empty if it
  ## does not exist, e.g. as a mount point.  A symbolic link is followed.
  ##
  ## Returns an O_PATH descriptor (O_CLOEXEC), which the caller must close.
  ## The file gets exactly `mode` if it is created.  Raises SandboxError if
  ## the file is a directory (EISDIR), or a dangling symbolic link (ENOENT).
  var retries = 0
  while true:
    let fd = openat(dirFd, name.cstring, O_PATH or O_CLOEXEC)
    if fd >= 0:
      var st: Stat
      if fstat(fd, st) < 0:
        closeKeepErrno(fd)
        raiseSandboxError("fstat", "checking file", pathForErrors)
      if S_ISDIR(st.st_mode):
        discard posix.close(fd)
        raiseErrno(EISDIR, "openat", "expected a file, not a directory", pathForErrors)
      return fd
    if errno != ENOENT:
      raiseSandboxError("openat", "opening file", pathForErrors)

    # O_EXCL: do not follow a symlink, which might have been swapped in
    let newFd = openat(dirFd, name.cstring, O_WRONLY or O_CREAT or O_EXCL or O_CLOEXEC, mode)
    if newFd >= 0:
      if fchmod(newFd, mode) < 0:
        closeKeepErrno(newFd)
        raiseSandboxError("fchmod", "setting mode of file just created", pathForErrors)
      return newFd
    if errno != EEXIST:
      raiseSandboxError("openat", "creating file", pathForErrors)

    var st: Stat
    if fstatat(dirFd, name.cstring, st, AT_SYMLINK_NOFOLLOW) == 0 and S_ISLNK(st.st_mode):
      raiseErrno(ENOENT, "openat", "dangling symbolic link in place of file", pathForErrors)
    inc retries
    if retries >= maxStepRetries:
      raiseErrno(EAGAIN, "openat", "file keeps changing while being created", pathForErrors)
