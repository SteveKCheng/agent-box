// Checks building the sandbox's new root as a detached mount, while the host's
// root stays in place, and then switching to it.  See notes/open-tree.md.
//
// Build: gcc -O2 -o detached-root detached-root.c
// Run:   unshare -Urmpf ./detached-root pivot|namespace
//
//   pivot:     at the end, attach the new root over /tmp, pivot_root into it,
//              and unmount the old root (what agent-box does now).
//   namespace: at the end, make a new mount namespace from the new root with
//              open_tree(OPEN_TREE_NAMESPACE) (Linux 7.0) and setns() into it.
//
// The PID namespace (-pf) is needed for mounting proc.  Each step prints "ok"
// or the error.  On kernel 7.3 all steps succeed, and the two marked [host!]
// show that lookups relative to the new root's fd can still reach the host.
#define _GNU_SOURCE
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/syscall.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <linux/mount.h>
#include <linux/openat2.h>
#ifndef OPEN_TREE_NAMESPACE
#define OPEN_TREE_NAMESPACE (1 << 1)
#endif

#define R(label, expr) do { long r_ = (expr); printf("%-62s %s\n", label, r_ < 0 ? strerror(errno) : "ok"); } while (0)
#define CLONE (OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC)
#define EMPTY (MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH)

static int newFs(const char *type) {
  int fs = syscall(SYS_fsopen, type, FSOPEN_CLOEXEC);
  if (fs < 0 || syscall(SYS_fsconfig, fs, FSCONFIG_CMD_CREATE, NULL, NULL, 0) < 0) return -1;
  int m = syscall(SYS_fsmount, fs, FSMOUNT_CLOEXEC, 0);
  close(fs);
  return m;
}

int main(int argc, char **argv) {
  if (argc < 2 || (strcmp(argv[1], "pivot") && strcmp(argv[1], "namespace"))) {
    fprintf(stderr, "usage: %s pivot|namespace\n", argv[0]);
    return 2;
  }
  R("mount --make-rslave /", mount(NULL, "/", NULL, MS_SLAVE | MS_REC, NULL));

  // The new root: a tmpfs that is not attached anywhere.  Closing the last fd
  // to it would dissolve it, with everything mounted on it.
  int nr = newFs("tmpfs");
  R("fsmount tmpfs (detached new root)", nr);
  R("mkdirat(newroot, usr)", mkdirat(nr, "usr", 0755));
  R("mkdirat(newroot, proc)", mkdirat(nr, "proc", 0755));
  R("symlinkat(/usr/lib, newroot, lib)", symlinkat("/usr/lib", nr, "lib"));

  // A bind source, opened by path on the host, moved onto the detached root
  int b = syscall(SYS_open_tree, AT_FDCWD, "/usr/bin", CLONE | AT_RECURSIVE);
  R("open_tree(/usr/bin, CLONE|RECURSIVE) from the host", b);
  int t = openat(nr, "usr", O_PATH | O_DIRECTORY | O_CLOEXEC);
  R("move_mount(that clone -> newroot/usr)", syscall(SYS_move_mount, b, "", t, "", EMPTY));
  R("faccessat(newroot, usr/ls)", faccessat(nr, "usr/ls", X_OK, 0));

  // proc, mounted while the host's /proc is still visible (mount_too_revealing)
  int pm = newFs("proc");
  R("fsmount proc", pm);
  int tp = openat(nr, "proc", O_PATH | O_DIRECTORY | O_CLOEXEC);
  R("move_mount(proc -> newroot/proc)", syscall(SYS_move_mount, pm, "", tp, "", EMPTY));

  // Destination lookups relative to the new root
  R("openat(newroot, lib/os-release)  [host!]", openat(nr, "lib/os-release", O_PATH));
  R("openat(newroot, ../../usr/ls)  (.. stays at a detached root)", openat(nr, "../../usr/ls", O_PATH));
  struct open_how how = { .flags = O_PATH, .resolve = RESOLVE_IN_ROOT };
  R("openat2(newroot, lib/os-release, IN_ROOT)  (expected to fail)",
    syscall(SYS_openat2, nr, "lib/os-release", &how, sizeof how));
  R("openat2(newroot, /usr/ls, IN_ROOT)", syscall(SYS_openat2, nr, "/usr/ls", &how, sizeof how));

  if (!strcmp(argv[1], "pivot")) {
    R("move_mount(newroot -> /tmp)", syscall(SYS_move_mount, nr, "", AT_FDCWD, "/tmp", MOVE_MOUNT_F_EMPTY_PATH));
    R("chdir /tmp", chdir("/tmp"));
    R("mkdir .old", mkdir(".old", 0755));
    R("pivot_root(., .old)", syscall(SYS_pivot_root, ".", ".old"));
    R("chdir /", chdir("/"));
    R("umount2(/.old, MNT_DETACH)", umount2("/.old", MNT_DETACH));
  } else {
    int ns = syscall(SYS_open_tree, nr, "", OPEN_TREE_NAMESPACE | AT_RECURSIVE | AT_EMPTY_PATH | OPEN_TREE_CLOEXEC);
    R("open_tree(newroot, OPEN_TREE_NAMESPACE|RECURSIVE|EMPTY_PATH)", ns);
    R("setns(ns, CLONE_NEWNS)", setns(ns, CLONE_NEWNS));
  }

  struct stat st;
  R("access /usr/ls", access("/usr/ls", X_OK));
  R("stat /home  (host; expected to fail)", stat("/home", &st));
  FILE *f = fopen("/proc/self/mountinfo", "r");
  char line[512]; int n = 0;
  while (f && fgets(line, sizeof line, f)) { n++; printf("    %s", line); }
  printf("mounts visible: %d\n", n);
  return 0;
}
