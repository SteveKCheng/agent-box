// Benchmark of bind-mount strategies for agent-box.  See notes/open-tree.md.
//
// Build: gcc -O2 -o bind-strategies bind-strategies.c
// Run:   unshare -Urm ./bind-strategies MODE N [K]
//
//   MODE = held:   open_tree each source up front (all fds held open, as agent-box's
//                  prepare does), then mount_setattr + move_mount each
//          root:   snapshot "/" once with open_tree; per bind: openat2(RESOLVE_IN_ROOT)
//                  + open_tree + mount_setattr + move_mount + close
//          rootnr: as root, but without AT_RECURSIVE on the per-bind clone
//   N = number of binds
//   K = number of tmpfs submounts under the source (0: the sources are N plain files;
//       otherwise one directory with K submounts, bound N times)
//
// Sources are created on a tmpfs mounted over ./bench-src (created in the current
// directory; it is only mounted inside the namespace).  The destination is a tmpfs
// mounted over /tmp, standing in for the sandbox's new root.
//
// The run time printed excludes namespace teardown at exit; time the whole
// process from outside to include it.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <time.h>
#include <sys/syscall.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <linux/openat2.h>
#include <linux/mount.h>

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void die(const char *what, long i) { fprintf(stderr, "%s (%ld): %s\n", what, i, strerror(errno)); exit(1); }
#define OT(d, p, f) ((int)syscall(SYS_open_tree, (d), (p), (f)))
#define CLONE (OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC)

static void attachAt(int mnt, int destDir, long i, int isDir) {
  struct mount_attr a = { .attr_set = MOUNT_ATTR_RDONLY | MOUNT_ATTR_NOSUID | MOUNT_ATTR_NODEV };
  if (syscall(SYS_mount_setattr, mnt, "", AT_EMPTY_PATH | AT_RECURSIVE, &a, sizeof a) < 0) die("mount_setattr", i);
  char name[32]; snprintf(name, sizeof name, "%ld", i);
  int t = isDir ? (mkdirat(destDir, name, 0755), openat(destDir, name, O_PATH | O_DIRECTORY))
                : openat(destDir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
  if (t < 0) die("create mount point", i);
  if (syscall(SYS_move_mount, mnt, "", t, "", MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH) < 0) die("move_mount", i);
  close(t);
}

int main(int argc, char **argv) {
  const char *mode = argv[1]; long n = atol(argv[2]); long k = argc > 3 ? atol(argv[3]) : 0;
  if (mount(NULL, "/", NULL, MS_SLAVE | MS_REC, NULL) < 0) die("MS_SLAVE", 0);

  // Sources: N files, or one directory with K tmpfs submounts (bound N times)
  char base[4096];
  if (!getcwd(base, sizeof base - 16)) die("getcwd", 0);
  strcat(base, "/bench-src");
  mkdir(base, 0755);
  if (mount("tmpfs", base, "tmpfs", 0, NULL) < 0) die("tmpfs src", 0);
  char p[4200];
  if (k == 0) {
    for (long i = 0; i < n; i++) { snprintf(p, sizeof p, "%s/f%ld", base, i); close(open(p, O_CREAT | O_WRONLY, 0644)); }
  } else {
    snprintf(p, sizeof p, "%s/d", base); mkdir(p, 0755);
    for (long j = 0; j < k; j++) {
      snprintf(p, sizeof p, "%s/d/m%ld", base, j); mkdir(p, 0755);
      if (mount("tmpfs", p, "tmpfs", 0, NULL) < 0) die("tmpfs sub", j);
    }
  }
  // Destination: a fresh tmpfs, standing in for the sandbox's new root
  if (mount("tmpfs", "/tmp", "tmpfs", 0, NULL) < 0) die("tmpfs dest", 0);
  int destDir = open("/tmp", O_PATH | O_DIRECTORY);
  #define SRC(i) (k ? (snprintf(p, sizeof p, "%s/d", base), p) : (snprintf(p, sizeof p, "%s/f%ld", base, (i)), p))

  double t0 = now(), tSnap = 0, tOpen = 0;
  if (!strcmp(mode, "held")) {
    int *fds = malloc(n * sizeof *fds);
    for (long i = 0; i < n; i++) if ((fds[i] = OT(AT_FDCWD, SRC(i), CLONE | AT_RECURSIVE)) < 0) die("open_tree", i);
    tOpen = now() - t0;
    for (long i = 0; i < n; i++) { attachAt(fds[i], destDir, i, k > 0); close(fds[i]); }
  } else {
    int root = OT(AT_FDCWD, "/", CLONE | AT_RECURSIVE);
    if (root < 0) die("snapshot", 0);
    tSnap = now() - t0;
    int rec = strcmp(mode, "rootnr") ? AT_RECURSIVE : 0;
    struct open_how how = { .flags = O_PATH | O_CLOEXEC, .resolve = RESOLVE_IN_ROOT };
    for (long i = 0; i < n; i++) {
      int f = syscall(SYS_openat2, root, SRC(i), &how, sizeof how);
      if (f < 0) die("openat2", i);
      int m = OT(f, "", CLONE | AT_EMPTY_PATH | rec);
      if (m < 0) die("open_tree", i);
      close(f);
      attachAt(m, destDir, i, k > 0);
      close(m);
    }
  }
  double total = now() - t0;
  FILE *mi = fopen("/proc/self/mountinfo", "r"); long lines = 0; int c;
  while ((c = fgetc(mi)) != EOF) if (c == '\n') lines++;
  printf("%-6s N=%-6ld K=%-4ld total=%8.1f ms  snapshot=%6.2f ms  open-all=%7.1f ms  per-bind=%6.1f us  mounts=%ld\n",
         mode, n, k, total * 1e3, tSnap * 1e3, tOpen * 1e3, total / n * 1e6, lines);
  return 0;
}
