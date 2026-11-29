## Test helper: ioctl_check REQUEST...
##
## Makes each ioctl REQUEST (in hexadecimal, e.g. 0x5412) on standard input,
## with a zero byte as the argument, and prints "REQUEST: ok" or
## "REQUEST: <error>". The call goes through syscall(), so that high bits
## set in REQUEST reach the kernel (and the seccomp filter) as they are.

import std/[cmdline, posix, strutils]
import ../src/linux

var SYS_ioctl {.importc, header: "<sys/syscall.h>".}: clong

for arg in commandLineParams():
  let request = fromHex[uint64](arg)
  var byte = 0'u8
  let r = syscall(SYS_ioctl, 0.cint, request, addr byte)
  echo arg, ": ", (if r < 0: $strerror(errno) else: "ok")
