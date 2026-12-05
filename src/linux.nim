# ------------------------------------------------------------- Linux FFI
#
# Most of these are in glibc's headers, but Nim's posix module only covers
# POSIX. Declaring them is one line each; constants are from the Linux ABI.

import std/posix

const
  CLONE_NEWNS* = 0x00020000
  CLONE_NEWCGROUP* = 0x02000000
  CLONE_NEWUTS* = 0x04000000
  CLONE_NEWIPC* = 0x08000000
  CLONE_NEWUSER* = 0x10000000
  CLONE_NEWPID* = 0x20000000
  CLONE_NEWNET* = 0x40000000

  MS_RDONLY* = 1
  MS_NOSUID* = 2
  MS_NODEV* = 4
  MS_NOEXEC* = 8
  MS_REMOUNT* = 32
  MS_BIND* = 4096
  MS_REC* = 16384
  MS_SLAVE* = 1 shl 19
  MNT_DETACH* = 2

  AT_FDCWD* = -100
  AT_SYMLINK_NOFOLLOW* = 0x100
  AT_REMOVEDIR* = 0x200
  AT_EMPTY_PATH* = 0x1000
  AT_RECURSIVE* = 0x8000
  OPEN_TREE_CLONE* = 1
  OPEN_TREE_CLOEXEC* = 0o2000000
  MOVE_MOUNT_F_EMPTY_PATH* = 4
  MOVE_MOUNT_T_EMPTY_PATH* = 0x40
  MOUNT_ATTR_RDONLY* = 1'u64
  MOUNT_ATTR_NOSUID* = 2'u64
  MOUNT_ATTR_NODEV* = 4'u64
  MOUNT_ATTR_NOEXEC* = 8'u64
  FSOPEN_CLOEXEC* = 1'u32
  FSCONFIG_SET_FLAG* = 0'u32
  FSCONFIG_SET_STRING* = 1'u32
  FSCONFIG_CMD_CREATE* = 6'u32
  FSMOUNT_CLOEXEC* = 1'u32

  PR_SET_PDEATHSIG* = 1
  PR_SET_DUMPABLE* = 4
  PR_SET_NO_NEW_PRIVS* = 38
  PR_SET_SECCOMP* = 22
  SECCOMP_MODE_FILTER* = 2
  SECCOMP_RET_ALLOW* = 0x7fff0000'u32
  SECCOMP_RET_ERRNO* = 0x00050000'u32   # | errno in the low 16 bits

  # Classic BPF opcodes, from <linux/bpf_common.h>
  BPF_LD* = 0x00'u16
  BPF_ALU* = 0x04'u16
  BPF_JMP* = 0x05'u16
  BPF_RET* = 0x06'u16
  BPF_W* = 0x00'u16
  BPF_ABS* = 0x20'u16
  BPF_AND* = 0x50'u16
  BPF_JEQ* = 0x10'u16
  BPF_K* = 0x00'u16

  # struct seccomp_data: int nr; __u32 arch; __u64 instruction_pointer;
  # __u64 args[6]
  SECCOMP_DATA_NR* = 0'u32
  SECCOMP_DATA_ARCH* = 4'u32
  SECCOMP_DATA_ARGS* = 16'u32

  # From <linux/audit.h>
  AUDIT_ARCH_X86_64* = 0xC000003E'u32
  AUDIT_ARCH_I386* = 0x40000003'u32
  AUDIT_ARCH_AARCH64* = 0xC00000B7'u32
  AUDIT_ARCH_ARM* = 0x40000028'u32

  PIDFD_GET_PID_NAMESPACE* = 0xFF05'u32        # <linux/pidfd.h>
  NS_GET_PID_IN_PIDNS* = 0x8004B708'u32        # <linux/nsfs.h>

  TIOCSTI* = 0x5412'u32
  TIOCLINUX* = 0x541C'u32

  LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET* = 1'u64
  LANDLOCK_SCOPE_SIGNAL* = 2'u64

  SIOCGIFFLAGS* = 0x8913
  SIOCSIFFLAGS* = 0x8914
  IFF_UP* = 1

  O_DIRECTORY* = cint(0o200000)
  O_NOFOLLOW* = cint(0o400000)
  RESOLVE_IN_ROOT* = 0x10'u64

  STATX_MNT_ID* = 0x1000'u32               # mount ID (Linux 5.8)
  STATX_MNT_ID_UNIQUE* = 0x4000'u32        # mount ID never reused (Linux 6.8)
  STATX_ATTR_MOUNT_ROOT* = 0x2000'u64      # root of a mount (Linux 5.8)

var
  SYS_clone* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_pivot_root* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_open_tree* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_move_mount* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_mount_setattr* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_openat2* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_fsopen* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_fsconfig* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_fsmount* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_landlock_create_ruleset* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_landlock_restrict_self* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_close_range* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_pidfd_open* {.importc, header: "<sys/syscall.h>".}: clong
  SYS_statx* {.importc, header: "<sys/syscall.h>".}: clong

type
  LandlockRulesetAttr* = object
    handledAccessFs*, handledAccessNet*, scoped*: uint64
  MountAttr* = object
    attrSet*, attrClr*, propagation*, usernsFd*: uint64
  OpenHow* = object        # struct open_how, for openat2
    flags*, mode*, resolve*: uint64
  IfReq* = object          # struct ifreq, only the part we use
    name*: array[16, char]
    flags*: cshort
    pad*: array[22, byte]
  SockFilter* = object     # struct sock_filter: one classic BPF instruction
    code*: uint16
    jt*, jf*: uint8
    k*: uint32
  SockFprog* = object      # struct sock_fprog
    len*: cushort
    filter*: ptr SockFilter
  Statx* = object          # struct statx, only the parts we use; 256 bytes
    mask*: uint32                # STATX_* bits for the fields filled in
    blksize: uint32
    attributes*: uint64          # STATX_ATTR_* bits
    unused1: array[40, byte]     # nlink .. blocks
    attributesMask*: uint64      # STATX_ATTR_* bits the filesystem supports
    unused2: array[80, byte]     # timestamps, device numbers
    mntId*: uint64
    unused3: array[104, byte]

static: doAssert sizeof(Statx) == 256

proc syscall*(number: clong): clong {.importc, header: "<unistd.h>", varargs.}
proc mount*(src, target, fstype: cstring, flags: culong, data: cstring): cint
  {.importc, header: "<sys/mount.h>".}
proc umount2*(target: cstring, flags: cint): cint {.importc, header: "<sys/mount.h>".}
proc unshare*(flags: cint): cint {.importc, header: "<sched.h>".}
proc sethostname*(name: cstring, len: csize_t): cint {.importc, header: "<unistd.h>".}
proc prctl*(option: cint): cint {.importc, header: "<sys/prctl.h>", varargs.}
proc clearenv*(): cint {.importc, header: "<stdlib.h>".}
proc pipe2*(fds: var array[2, cint], flags: cint): cint {.importc, header: "<unistd.h>".}
proc ioctl*(fd: cint, req: culong): cint {.importc, header: "<sys/ioctl.h>", varargs.}
proc getSigaction*(sig: cint, act: ptr Sigaction, old: var Sigaction): cint
  {.importc: "sigaction", header: "<signal.h>".}   # posix.sigaction won't take nil

proc readlinkat_raw(dirfd: cint, pathname, buf: cstring, bufsiz: int): cint {.importc: "readlinkat", header: "<unistd.h>".}

const maxSymlinkLen = 1024
proc readlinkat*(dirfd: cint, pathname: string, target: out string): cint =
  target = newString(maxSymlinkLen)
  var len = readlinkat_raw(dirfd, pathname.cstring, cast[cstring](target.beginStore(target.len)), target.len)
  target.endStore()

  # readlinkat silently truncates a target that is too long.  It does not
  # null-terminate the string, which Nim 2, requires of its `string`'s
  # contents, but, fortunately, string.setLen will do that for us.  See:
  # https://github.com/nim-lang/Nim/blob/ba8bda074a9383e6c5f60b93f787765b035d36e7/lib/system/sysstr.nim#L246
  #
  # We do not bother resizing the buffer and retrying on truncation, since 
  # maxSymlinkLen is already pretty large.
  if len == 0 or len >= maxSymlinkLen:
    # ENAMETOOLONG is the error from symlink(2) if the target is too long.
    # Also, symlink(2) fails with ENOENT if the target is empty,
    # but it is unclear if readlinkat does the same thing.  Be defensive.
    errno = (if len == 0: ENOENT else: ENAMETOOLONG)
    len = -1

  target.setLen(if len < 0: 0 else: len)
  return len

proc openat*(dirfd: cint, pathname: cstring, flags: cint): cint {.importc, header: "<fcntl.h>".}
proc openat*(dirfd: cint, pathname: cstring, flags: cint, mode: Mode): cint {.importc, header: "<fcntl.h>".}
proc symlinkat*(target: cstring, newdirfd: cint, linkpath: cstring): cint {.importc, header: "<unistd.h>".}
proc unlinkat*(dirfd: cint, pathname: cstring, flags: cint): cint {.importc, header: "<unistd.h>".}
proc mkdirat*(dirfd: cint, pathname: cstring, mode: Mode): cint {.importc, header: "<sys/stat.h>".}
proc fstatat*(dirfd: cint, pathname: cstring, buf: var Stat, flags: cint): cint {.importc, header: "<sys/stat.h>".}
proc fdopendir*(dirfd: cint): ptr posix.DIR {.importc, header: "<dirent.h>", sideEffect.}

export Sigaction

# errno is a thread-local variable in C libraries.  Some library calls like readdir
# return NULL both to indicate completion and error.  Completion can only be distinguished from
# error by the library not overwriting errno.  But the library function is mis-designed so that 
# it does not reset errno by itself on success, so the caller has to do so.
proc resetErrno*() =
  errno = 0
