// Checks what can be done through a detached copy of the whole mount tree
// ("hostRoot"), taken with open_tree before pivot_root.  See notes/open-tree.md.
//
// Build: gcc -O2 -o detached-tree detached-tree.c
// Run:   unshare -Urm ./detached-tree SYMLINK
//
//   SYMLINK = a path (on the host) to a symbolic link with an absolute target,
//             e.g. /etc/alternatives/apropos on Fedora.  It is used to show that
//             a lookup through the snapshot resolves absolute symlinks against
//             the process's current root, unless RESOLVE_IN_ROOT or chroot is used.
//
// Each step prints "ok" or the error.  On kernel 7.3 all steps succeed except
// the two marked "(expected to fail)".
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/syscall.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <linux/openat2.h>
#include <linux/mount.h>

static int ot(int dfd, const char *p, unsigned f) { return syscall(SYS_open_tree, dfd, p, f); }
#define R(label, expr) do { long r_ = (expr); printf("%-66s %s\n", label, r_ < 0 ? strerror(errno) : "ok"); } while (0)
#define CLONE (OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC)

int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: %s SYMLINK\n", argv[0]); return 2; }
  const char *link = argv[1];                     // absolute, as on the host
  const char *relLink = link + (link[0] == '/');  // relative to the snapshot

  // Snapshot of the host's whole mount tree, as one detached fd
  int root = ot(AT_FDCWD, "/", CLONE | AT_RECURSIVE);
  R("open_tree(/, CLONE|RECURSIVE)", root);

  // New root on a tmpfs, pivot, and detach the old root entirely
  R("mount tmpfs on /tmp", mount("tmpfs", "/tmp", "tmpfs", 0, NULL));
  chdir("/tmp"); mkdir(".old", 0755);
  R("pivot_root", syscall(SYS_pivot_root, ".", ".old"));
  chdir("/");
  R("umount2(/.old, MNT_DETACH)", umount2("/.old", MNT_DETACH));
  struct stat st;
  R("stat /usr in the new root (expected to fail)", stat("/usr", &st));

  // Lookups through the snapshot
  R("openat(root, usr/bin, O_PATH)", openat(root, "usr/bin", O_PATH));
  R("openat(root, SYMLINK, O_PATH) (expected to fail)", openat(root, relLink, O_PATH));
  struct open_how how = { .flags = O_PATH | O_CLOEXEC, .resolve = RESOLVE_IN_ROOT };
  R("openat2(root, SYMLINK, RESOLVE_IN_ROOT)", syscall(SYS_openat2, root, link, &how, sizeof how));

  // Clones of subtrees of the snapshot
  R("open_tree(root, usr/bin, CLONE|RECURSIVE)", ot(root, "usr/bin", CLONE | AT_RECURSIVE));
  R("open_tree(root, usr/bin, CLONE), non-recursive", ot(root, "usr/bin", CLONE));
  int p = syscall(SYS_openat2, root, "/usr/bin", &how, sizeof how);
  int sub = ot(p, "", CLONE | AT_EMPTY_PATH | AT_RECURSIVE);
  R("open_tree(openat2 fd, \"\", CLONE|EMPTY_PATH|RECURSIVE)", sub);
  mkdir("/b", 0755);
  R("move_mount(that clone -> /b)",
    syscall(SYS_move_mount, sub, "", AT_FDCWD, "/b", MOVE_MOUNT_F_EMPTY_PATH));
  R("access /b/ls", access("/b/ls", X_OK));

  // Absolute symlinks resolved against the snapshot, by chroot'ing into it
  int newRoot = open("/", O_PATH | O_DIRECTORY);
  R("fchdir(root) + chroot(.)", fchdir(root) || chroot("."));
  R("open_tree(SYMLINK, CLONE|RECURSIVE) while chrooted", ot(AT_FDCWD, link, CLONE | AT_RECURSIVE));
  R("fchdir(newRoot) + chroot(.)", fchdir(newRoot) || chroot("."));
  R("stat /b/ls after returning", stat("/b/ls", &st));
  return 0;
}
