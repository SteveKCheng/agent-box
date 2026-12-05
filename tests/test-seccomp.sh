#!/bin/bash
set -eu
# Can the sandbox inject input into its terminal, with the TIOCSTI or
# TIOCLINUX ioctls? Runs in a new pseudo-terminal, from script(1), so that
# the ioctls have a terminal to act on; ioctl_check (built from
# ioctl_check.nim by `make test`) makes the calls.
cd "$(dirname -- "$0")"
. ./lib.sh

check_prog=$PWD/ioctl_check
[ -x "$check_prog" ] || { echo >&2 "$0: $check_prog is not built"; exit 2; }

on_tty() { TERM=dumb script -q -c "$1" /dev/null < /dev/null | tr -d '\r'; }

# TIOCSTI, TIOCLINUX, the same with high bits set (which the kernel
# ignores), and TIOCGWINSZ, which should still work
requests="0x5412 0x541c 0xffffffff00005412 0x10000541c 0x5413"
out=$(on_tty "../agent-box -m base.paths --ro-bind $check_prog -- \
              $check_prog $requests")
echo "$out"; echo
check_match "TIOCSTI: refused" '^0x5412: Operation not permitted$' "$out"
check_match "TIOCLINUX: refused" '^0x541c: Operation not permitted$' "$out"
check_match "TIOCSTI with high bits set: refused" \
            '^0xffffffff00005412: Operation not permitted$' "$out"
check_match "TIOCLINUX with high bits set: refused" \
            '^0x10000541c: Operation not permitted$' "$out"
check_match "other ioctls on the terminal: allowed" '^0x5413: ok$' "$out"

# Control: outside the sandbox, the kernel refuses TIOCLINUX on a
# pseudo-terminal with another error, ENOTTY, so the one above is the
# filter's. But when the tests themselves run in an agent-box sandbox,
# its filter refuses the call first with the same EPERM, so either error
# is accepted here; the ioctl must not work, in any case.
#
# The cost: run in a sandbox, this control no longer shows that the EPERM
# in the checks above comes from the inner sandbox's filter, as the outer
# one would give the same error. To verify that, run the tests outside
# any sandbox, where this check should get ENOTTY.
#
# (Not TIOCSTI: outside, it may well work, and type into this terminal.)
out=$(on_tty "$check_prog 0x541c")
check_match "TIOCLINUX outside the sandbox: refused" \
            '^0x541c: (Inappropriate ioctl for device|Operation not permitted)$' "$out"
finish
