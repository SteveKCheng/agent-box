#!/bin/bash
set -eu
# Can the sandbox inject input into its terminal, with the TIOCSTI or
# TIOCLINUX ioctls? Runs in a new pseudo-terminal, from script(1), so that
# the ioctls have a terminal to act on; uses perl(1) to make the calls.
cd "$(dirname -- "$0")"
. ./lib.sh

case "$(uname -m)" in
  x86_64)  sys_ioctl=16 ;;
  aarch64) sys_ioctl=29 ;;
  *)       echo >&2 "$0: unknown system call number for ioctl"; exit 2 ;;
esac

# For each request: the error from ioctl() on standard input, or "ok".
# The request goes in with syscall(), so that high bits set stay set
# (Perl's ioctl() truncates the request to 32 bits).
# The workspace is the home directory in the sandbox
cat > "$ws/ioctls.pl" <<EOF
for my \$req (0x5412, 0x541C, (0xffffffff << 32) | 0x5412, (1 << 32) | 0x541C) {
  my \$arg = "\\0";
  \$! = 0;
  my \$r = syscall($sys_ioctl, 0, \$req, \$arg);
  printf "%#x: %s\\n", \$req, \$r < 0 ? \$! : "ok";
}
EOF

on_tty() { TERM=dumb script -q -c "$1" /dev/null < /dev/null | tr -d '\r'; }
perl=$(command -v perl)

out=$(on_tty "../agent-box --workspace $ws -m base.paths -- $perl $HOME/ioctls.pl")
echo "$out"; echo
check_match "TIOCSTI: refused" '^0x5412: Operation not permitted$' "$out"
check_match "TIOCLINUX: refused" '^0x541c: Operation not permitted$' "$out"
check_match "TIOCSTI with high bits set: refused" \
            '^0xffffffff00005412: Operation not permitted$' "$out"
check_match "TIOCLINUX with high bits set: refused" \
            '^0x10000541c: Operation not permitted$' "$out"

# Control: outside the sandbox, the kernel refuses TIOCLINUX on a
# pseudo-terminal with another error, so the one above is the filter's
out=$(on_tty "$perl $ws/ioctls.pl")
check_match "TIOCLINUX outside the sandbox: not the filter's error" \
            '^0x541c: Inappropriate ioctl for device$' "$out"

# Other ioctls on the terminal still work: stty uses TCGETS
out=$(on_tty "../agent-box --workspace $ws -m base.paths -- stty -g >/dev/null && echo stty ok")
check_match "other ioctls on the terminal: allowed" '^stty ok$' "$out"
finish
