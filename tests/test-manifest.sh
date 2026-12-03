#!/bin/bash
set -u
# Operations in manifests (-m): binds, symlinks, children, tmpfs, dir,
# and the reporting of faulty entries. Prints ok/FAIL for each check,
# and exits with status 1 if any check failed.
cd "$(dirname -- "$0")"
rm -rf scratch
. ./lib.sh

# Fixtures, which the manifests in manifests/ refer to by relative paths
mkdir -p scratch/tree/sub scratch/rw scratch/rwc scratch/subm/m
echo alpha > scratch/tree/a.txt
echo beta > scratch/tree/sub/b.txt
echo gamma > "scratch/tree/with space.txt"
ln -s a.txt scratch/tree/rel-link
ln -s /usr/bin scratch/tree/abs-link
ln -s tree scratch/tree-link
echo old > scratch/rwc/f
echo outer > scratch/subm/outer
tree_ls=$'a.txt\nabs-link\nrel-link\nsub\nwith space.txt'

# Usage: run MANIFEST COMMAND
# Runs the shell command in a sandbox with the manifest, after base.paths.
run() {
  box -m "manifests/$1" -- /bin/sh -c "$2" 2>&1
}

# Is DEST a mount point inside the sandbox? Prints yes or no.
# ($1 is as in /proc/self/mountinfo, which writes a space as \040)
is_mount='P=$1 awk "\$5 == ENVIRON[\"P\"] { found = 1 } END { print found ? \"yes\" : \"no\" }" /proc/self/mountinfo'

echo "=== binds.paths"
m=binds.paths
check "ro bind: entries" "$tree_ls" "$(run $m '/bin/ls /t/ro')"
check "ro bind: subdirectory" "beta" "$(run $m 'cat /t/ro/sub/b.txt')"
check "ro bind: cannot write" "read-only" \
      "$(run $m 'touch /t/ro/new 2>&1 | grep -o "Read-only file system" | sed "s/.*/read-only/"')"
run $m 'echo written > /t/rw/out' >/dev/null
check "rw bind: written file seen on the host" "written" "$(cat scratch/rw/out 2>&1)"
check "quoted paths with spaces" "gamma" "$(run $m 'cat "/t/file with space"')"
check "try: missing source skipped" "absent" "$(run $m '[ -e /t/missing ] && echo present || echo absent')"
check "no destination: same path as source" "$(cat /etc/os-release)" "$(run $m 'cat /etc/os-release')"
check "ro: device nodes unusable (nodev)" "denied" \
      "$(run $m 'head -c1 /t/ro-zero >/dev/null 2>&1 && echo usable || echo denied')"
check "dev: device nodes usable" "usable" \
      "$(run $m 'head -c1 /t/dev-zero >/dev/null 2>&1 && echo usable || echo denied')"

echo "=== symlinks.paths"
m=symlinks.paths
check "ro,symlink on a symlink: kept as a symlink" "tree" "$(run $m 'readlink /t/kept-link')"
check "ro on a symlink: followed" "$tree_ls" "$(run $m '[ -L /t/followed-link ] || /bin/ls /t/followed-link')"
check "ro,symlink on a directory: bound" "$tree_ls" "$(run $m '[ -L /t/not-a-link ] || /bin/ls /t/not-a-link')"
check "symlink: absolute target" "/usr/bin" "$(run $m 'readlink /t/made-link')"
check "symlink: relative target taken literally" "../relative/target" \
      "$(run $m 'readlink /t/made-relative-link')"

echo "=== children.paths"
m=children.paths
check "children: entries" "$tree_ls" "$(run $m '/bin/ls /t/c')"
check "children: each entry is a mount" "yes yes yes" \
      "$(run $m 'set -- /t/c/a.txt; '"$is_mount"'; set -- /t/c/sub; '"$is_mount"';
                 set -- "/t/c/with\\040space.txt"; '"$is_mount" | paste -sd' ')"
check "children: the directory itself is not a mount" "no" "$(run $m 'set -- /t/c; '"$is_mount")"
check "children: relative symlink kept" "a.txt alpha" \
      "$(run $m 'echo $(readlink /t/c/rel-link) $(cat /t/c/rel-link)')"
check "children: absolute symlink kept" "/usr/bin yes" \
      "$(run $m 'echo $(readlink /t/c/abs-link) $([ -x /t/c/abs-link/ls ] && echo yes)')"
check "children: read-only" "denied" \
      "$(run $m 'touch /t/c/sub/new 2>/dev/null && echo written || echo denied')"
run $m 'echo new > /t/rwc/f' >/dev/null
check "rw,children: written file seen on the host" "new" "$(cat scratch/rwc/f 2>&1)"
check "children,try: missing source skipped" "absent" \
      "$(run $m '[ -e /t/missing ] && echo present || echo absent')"

echo "=== submounts.paths (host mounts are locked in the sandbox's user namespace)"
# A mount made in an outer user and mount namespace, so that it's locked
# in the sandbox's (nested) user namespace, as the host's mounts are
sub_out=$(unshare -Urm /bin/sh -c '
  mount -t tmpfs none scratch/subm/m && echo inner > scratch/subm/m/inner &&
  ../agent-box -m base.paths -m manifests/submounts.paths -- /bin/sh -c "
    echo \$(cat /t/whole/m/inner) \$(cat /t/c/m/inner) \$(cat /t/c/outer)
    touch /t/c/m/new 2>/dev/null && echo written || echo denied
  " 2>&1' 2>&1)
check "submounts included, recursively read-only" $'inner inner outer\ndenied' "$sub_out"

echo "=== tmpfs-dir.paths"
m=tmpfs-dir.paths
check "tmpfs: is a tmpfs" "tmpfs" "$(run $m 'stat -f -c %T /t/tmp')"
check "tmpfs: writable" "x" "$(run $m 'echo x > /t/tmp/f && cat /t/tmp/f')"
check "dir: created" "yes" "$(run $m '[ -d /t/dir ] && echo yes')"
check "dir: perm applied, and 755 for parents" "755 750" "$(run $m 'stat -c %a /t/dir-perm /t/dir-perm/sub' | paste -sd' ')"
check "bind inside an earlier tmpfs" "$tree_ls" "$(run $m '/bin/ls /t/tmp/inner')"

echo "=== dest-paths.paths"
m=dest-paths.paths
check "..: after following a symlink, for dir" "yes no" \
      "$(run $m 'echo $([ -d /t/a/made ] && echo yes || echo no) $([ -e /t/made ] && echo yes || echo no)')"
check "..: after following a symlink, for a bind" "alpha" "$(run $m 'cat /t/a/new/a.txt')"

echo "=== dest-escape.paths"
m=dest-escape.paths
rm -rf /tmp/agent-box-escape-test-dir /tmp/agent-box-escape-test-file
check "absolute symlink in a destination: resolved in the sandbox" "yes alpha" \
      "$(run $m 'echo $([ -d /tmp/agent-box-escape-test-dir ] && echo yes) $(cat /tmp/agent-box-escape-test-file)')"
check "absolute symlink in a destination: nothing created on the host" "" \
      "$(ls -d /tmp/agent-box-escape-test-* 2>/dev/null)"
rm -rf /tmp/agent-box-escape-test-dir /tmp/agent-box-escape-test-file

echo "=== dest-errors.paths"
m=dest-errors.paths
err_out=$(run $m 'echo ran') && rc=0 || rc=$?
check "path step not a directory: reported" \
"../agent-box: -: error: Not a directory: opening directory: /t/file
../agent-box: stopping after encountering errors in setting up filesystem" "$err_out"
check "path step not a directory: exit status" 3 "$rc"

echo "=== source-errors.paths"
m=source-errors.paths
err_out=$(run $m 'echo ran') && rc=0 || rc=$?
check "missing bind source: reported" \
"../agent-box: -: error: No such file or directory: $PWD/manifests/../scratch/does-not-exist
../agent-box: stopping after encountering errors in setting up filesystem" "$err_out"
check "missing bind source: exit status" 3 "$rc"

echo "=== errors.paths"
m=errors.paths
err_out=$(run $m 'echo ran') && rc=0 || rc=$?
m=manifests/$m
check "faulty entries reported, and the sandbox not started" \
"../agent-box: $m(2): malformed input: source path must be specified and non-empty
../agent-box: $m(3): malformed input: unrecognized flag or operation 'bogus'
../agent-box: $m(4): malformed input: rw conflicts with other flags
../agent-box: $m(5): malformed input: ro specified more than once
../agent-box: $m(6): malformed input: manifest entry has unrecognized extra fields
../agent-box: $m(7,27): malformed input: end of line encountered in the middle of a quoted string
../agent-box: $m(8): malformed input: try conflicts with other flags
../agent-box: $m(9): malformed input: unrecognized flag or operation 'chidren'
../agent-box: stopping after above errors in inputs" \
      "$err_out"
check "exit status" 2 "$rc"

finish
