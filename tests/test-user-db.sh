#!/bin/bash
set -u
# The generated user database (/etc/passwd, /etc/group): values from the
# environment go in as they are, except that ':' and newlines, which the
# file formats cannot represent, are rejected if the manifest asks to
# generate the files.  Also, the `generate` manifest operation itself.
cd "$(dirname -- "$0")"
. ./lib.sh

# The sandbox user's line in /etc/passwd, with fields separated by '|'
own_entry='awk -F: -v u="$(id -u)" "\$3 == u { OFS=\"|\"; \$1 = \$1; print }" /etc/passwd'

echo "=== unusual but representable values are written as they are"
out=$(box --chdir / -e "LOGNAME=José Q. Public@corp.example" -e "HOME=/home/with space" \
          -e "SHELL=/bin/sh" -- /bin/sh -c "$own_entry" 2>&1)
check "passwd entry" "José Q. Public@corp.example|x|$(id -u)|$(id -g)|Normal User|/home/with space|/bin/sh" "$out"

echo "=== ':' or a newline is rejected"
for setting in "LOGNAME=a:b" $'LOGNAME=a\nb' "HOME=/home/a:b" $'HOME=/home/a\nb' "SHELL=/bin/a:sh"; do
  name=${setting%%=*}
  desc="${setting//$'\n'/\\n}"
  out=$(box --chdir / -e "$setting" -- /bin/true 2>&1) && rc=0 || rc=$?
  check "$desc: exit status" 6 "$rc"
  check_match "$desc: message names the variable" "\\($name\\): contains ':' or a newline" "$out"
done

echo "=== several bad values are reported together"
out=$(box --chdir / -e "LOGNAME=a:b" -e "SHELL=/bin/a:sh" -- /bin/true 2>&1)
check_match "both reported" "user name \\(LOGNAME\\), shell \\(SHELL\\): contains" "$out"

echo "=== without 'generate', the values are passed through as they are"
out=$(../agent-box -m base.paths --chdir / -e "LOGNAME=a:b" -e $'HOME=/home/a\nb' -- \
          /bin/sh -c 'printf "%s|%s" "$LOGNAME" "$HOME"' 2>&1) && rc=0 || rc=$?
check "exit status" 0 "$rc"
check "values" $'a:b|/home/a\nb' "$out"

echo "=== without 'generate', the files do not exist"
out=$(../agent-box -m base.paths --chdir / -- /bin/sh -c \
        'for f in /etc/passwd /etc/group /etc/hosts /etc/machine-id; do [ -e $f ] && echo $f; done' 2>&1)
check "no generated files" "" "$out"

echo "=== each file can be generated on its own, in manifest order"
printf 'generate /etc/group\n' > scratch/gen-group.paths
out=$(../agent-box -m base.paths -m scratch/gen-group.paths --chdir / -- /bin/sh -c \
        'for f in /etc/passwd /etc/group /etc/hosts /etc/machine-id; do [ -e $f ] && echo $f; done' 2>&1)
check "only /etc/group" "/etc/group" "$out"
out=$(../agent-box -m base.paths -m scratch/gen-group.paths --chdir / -e "LOGNAME=a:b" -- /bin/true 2>&1) \
  && rc=0 || rc=$?
check "LOGNAME not checked when only /etc/group is generated" 0 "$rc"

echo "=== generated files are not written over existing ones"
mkdir -p scratch/etc && echo host-hosts > scratch/etc/hosts
printf 'ro ../scratch/etc/hosts /etc/hosts\ngenerate /etc/hosts\n' > scratch/gen-exists.paths
out=$(../agent-box -m base.paths -m scratch/gen-exists.paths --chdir / -- /bin/true 2>&1) && rc=0 || rc=$?
check "exit status" 3 "$rc"
check_match "message" "File exists.*/etc/hosts" "$out"
check "host file untouched" "host-hosts" "$(cat scratch/etc/hosts)"

echo "=== a file can be generated only once, across manifests"
out=$(box -m generate.paths --chdir / -- /bin/true 2>&1) && rc=0 || rc=$?
check "exit status" 2 "$rc"
check_match "message" "generate /etc/passwd specified more than once; first at generate.paths\\(1\\)" "$out"

echo "=== --generate on the command line"
out=$(../agent-box -m base.paths --generate /etc/hosts --chdir / -- /bin/sh -c \
        'for f in /etc/passwd /etc/group /etc/hosts /etc/machine-id; do [ -e $f ] && echo $f; done' 2>&1)
check "only /etc/hosts" "/etc/hosts" "$out"
out=$(box --generate /etc/hosts --chdir / -- /bin/true 2>&1) && rc=0 || rc=$?
check "duplicate of a manifest's: exit status" 2 "$rc"
check_match "duplicate of a manifest's: message" \
  "generate /etc/hosts specified more than once; first at generate.paths\\(3\\)" "$out"
out=$(../agent-box -m base.paths --generate /etc/shadow --chdir / -- /bin/true 2>&1) && rc=0 || rc=$?
check "unsupported file: exit status" 1 "$rc"

echo "=== unsupported files are rejected"
printf 'generate /etc/shadow\n' > scratch/gen-bad.paths
out=$(box -m scratch/gen-bad.paths --chdir / -- /bin/true 2>&1) && rc=0 || rc=$?
check "exit status" 2 "$rc"
check_match "message" "cannot generate '/etc/shadow'" "$out"

finish
