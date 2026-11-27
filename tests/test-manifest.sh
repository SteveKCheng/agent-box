#!/bin/bash
set -u
# Operations in manifests (-m): binds, symlinks, children, tmpfs, dir,
# and the reporting of faulty entries. Prints ok/FAIL for each check,
# and exits with status 1 if any check failed.
cd "$(dirname -- "$0")"
ws=$PWD/workspace
mkdir -p "$ws"

# Fixtures, which the manifests in manifests/ refer to by relative paths
rm -rf scratch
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

failures=0

# Usage: run MANIFEST COMMAND
# Runs the shell command in a sandbox with the manifest, after base.paths.
run() {
  ../agent-box --workspace "$ws" -m base.paths -m "manifests/$1" -- /bin/sh -c "$2" 2>&1
}

# Usage: check DESCRIPTION EXPECTED ACTUAL
check() {
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "       expected: ${2//$'\n'/$'\n'                 }"
    echo "       actual:   ${3//$'\n'/$'\n'                 }"
    failures=$((failures + 1))
  fi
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
  ../agent-box --workspace "$1" -m base.paths -m manifests/submounts.paths -- /bin/sh -c "
    echo \$(cat /t/whole/m/inner) \$(cat /t/c/m/inner) \$(cat /t/c/outer)
    touch /t/c/m/new 2>/dev/null && echo written || echo denied
  " 2>&1' sh "$ws" 2>&1)
check "submounts included, recursively read-only" $'inner inner outer\ndenied' "$sub_out"

echo "=== tmpfs-dir.paths"
m=tmpfs-dir.paths
check "tmpfs: is a tmpfs" "tmpfs" "$(run $m 'stat -f -c %T /t/tmp')"
check "tmpfs: writable" "x" "$(run $m 'echo x > /t/tmp/f && cat /t/tmp/f')"
check "dir: created" "yes" "$(run $m '[ -d /t/dir ] && echo yes')"
check "bind inside an earlier tmpfs" "$tree_ls" "$(run $m '/bin/ls /t/tmp/inner')"

echo "=== errors.paths"
m=errors.paths
err_out=$(run $m 'echo ran; [ -d /t/valid ] && echo valid bound')
check "faulty entries reported" \
"error parsing row 2: source path must be specified and non-empty
error parsing row 3: manifest entry does not specify any operation
error parsing row 4: rw conflicts with other flags
error parsing row 5: ro specified more than once
error parsing row 6: manifest entry has unrecognized extra fields
error parsing row 7: end of line encountered in the middle of a quoted string
error parsing row 8: try conflicts with other flags
error parsing row 9: unknown flag chidren" \
      "$(grep '^error' <<< "$err_out")"
check "valid entries still applied" $'ran\nvalid bound' "$(grep -v '^error' <<< "$err_out")"

echo
if [ $failures -eq 0 ]; then echo "all passed"; else echo "$failures failed"; exit 1; fi
