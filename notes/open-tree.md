# Bind sources: one fd per source, or one fd for the host's root

This note records an investigation into how agent-box gets at bind sources
after `pivot_root`, and whether it should change. Nothing has been changed
in the code yet. The test programs are in `bench/`.

## The current design

`prepare` (`src/mount.nim`) runs before `pivot_root`, while the host's
filesystem is still visible. For each bind operation it calls
`open_tree(AT_FDCWD, src, OPEN_TREE_CLONE | AT_RECURSIVE)` and keeps the
resulting fd, a detached copy of the source's mounts. `applyOp` runs after
the pivot, once the old root has been unmounted, and moves each copy into
place with `move_mount`.

Two consequences:

- **One open fd per bind, all at once.** With a soft `RLIMIT_NOFILE` of
  1024, which is the usual default in a Fedora user session, setup fails at
  about 1000 binds with `EMFILE` ("Too many open files").
  `bench/bind-strategies.c` in `held` mode reproduces this: it failed at
  bind 1020.
- **`children` cannot follow symlinks.** The children of a bind source are
  opened after the pivot, so an absolute symlink among them would be
  resolved in the sandbox's root, not the host's (see `createBindSource`).

What the current design does well is to report all missing or unreadable
sources together, before anything is mounted.

For comparison, bubblewrap has a hard limit of 9000 arguments
(`bwrap: Exceeded maximum number of arguments 9000`), which also applies to
`--args` files. Users have run into it with thousands of binds:
<https://github.com/containers/bubblewrap/issues/703>. agent-box has no
such limit, but it would run out of fds first.

## Alternative: a snapshot of the host's root (`hostRoot`)

Before the new root's tmpfs is mounted over `/tmp`, take one detached copy
of the host's whole mount tree:

    hostRoot = open_tree(AT_FDCWD, "/", OPEN_TREE_CLONE | AT_RECURSIVE)

After the pivot, and after the old root has been unmounted, each bind
source can be cloned out of `hostRoot` when its operation is applied, then
the fd closed. Only a few fds are open at any time, however many binds
there are.

`bench/detached-tree.c` checks each step. On kernel 7.3 these all work:

- `openat(hostRoot, "usr/bin", O_PATH)`
- `open_tree(hostRoot, "usr/bin", OPEN_TREE_CLONE [| AT_RECURSIVE])`
- `openat2(hostRoot, src, O_PATH, RESOLVE_IN_ROOT)` followed by
  `open_tree(fd, "", OPEN_TREE_CLONE | AT_EMPTY_PATH | AT_RECURSIVE)`
- `move_mount` of such a clone into the new root

### Pitfall: absolute symlinks

A lookup through `hostRoot` with plain `openat` or `open_tree` resolves an
absolute symlink against the process's *current* root, which by then is the
sandbox's root. For example, `etc/alternatives/apropos -> /usr/bin/apropos.man-db`
fails with `ENOENT`. There are two ways around this, and `detached-tree.c`
checks both:

1. **`openat2(hostRoot, src, O_PATH, RESOLVE_IN_ROOT)`, then `open_tree` on
   the resulting fd with `AT_EMPTY_PATH`.** `/` and `..` are resolved
   against `hostRoot`. `RESOLVE_IN_ROOT` implies `RESOLVE_NO_MAGICLINKS`,
   so a source like `/proc/self/fd/N` fails. That limitation is acceptable.
2. **`fchdir(hostRoot); chroot(".")`**, then path-based `open_tree`, then
   `chroot` back by way of an fd for the new root. This resolves exactly as
   on the host, magic links included, but it is less tidy.

With either one, `children` could follow symlinks correctly, which would
remove the restriction mentioned above.

### Other things to handle

- **Minimum kernel version.** Older kernels refuse to clone from a detached
  mount tree (`EINVAL`, from the `check_mnt` test in `__do_loopback`). I
  believe the relaxation came in 6.15 (`may_copy_tree`), but this has not
  been confirmed in the kernel source. `detached-tree.c` shows the
  behavior of any particular kernel.
- **Reporting errors up front.** To keep reporting all bad sources
  together, do a validation pass before mounting anything that opens each
  source and closes it straight away.
- **Relative sources.** Sources from manifests are already absolute. A
  relative source from the command line would also need an fd for the
  host's working directory, taken before the pivot.
- **When paths are resolved.** Sources would be resolved when each
  operation is applied rather than all up front. The snapshot holds the
  mount tree as it was when it was taken, but the files and directories in
  it are live, so the host can still rename things in between, as it can
  now.

## How `open_tree(OPEN_TREE_CLONE)` works in the kernel

This section was written from memory and has not been checked against the
kernel source yet.

- **Without `OPEN_TREE_CLONE`**, `open_tree` only takes references on the
  existing mount and dentry, like an `O_PATH` fd. Nothing is copied.
- **With `OPEN_TREE_CLONE`**, it calls `__do_loopback()`, the same code as
  `mount --bind`. That calls `clone_mnt()` for one mount, or with
  `AT_RECURSIVE`, `copy_tree()`, which calls `clone_mnt()` on every mount in
  the subtree. On recent kernels the result is placed in a new anonymous
  mount namespace.
- **`clone_mnt()` allocates a new `struct mount`** (a few hundred bytes)
  and takes references on the superblock and root dentry it shares with
  the original. No files, inodes or dentries are copied, so the cost is
  proportional to the number of *mounts* in the subtree, not the number of
  files.

The kernel copies instead of sharing a reference-counted object, because
each mount has its own state: parent and mountpoint, flags (`ro`,
`nosuid`, ...), propagation peer group, namespace, and `MNT_LOCKED`.
agent-box changes some of these on the copy (`mount_setattr`,
`move_mount`). Mount trees are small enough that copying them is cheap.

`unshare(CLONE_NEWNS)` copies the whole mount tree with the same
`copy_tree()`, in `copy_mnt_ns()`. So taking `hostRoot` costs about the same
as something agent-box already does once.

## Benchmark results

`bench/bind-strategies.c` was run once for each case in `unshare -Urm`, on
24 cores with kernel 7.3, starting from a namespace with 107 mounts. The
sources were on a tmpfs, and the destination was a fresh tmpfs standing in
for the new root. The modes are:

- `held`: the current design, with all source fds held open.
- `root`: the `hostRoot` design, with `openat2` + `open_tree` per bind.
- `rootnr`: like `root`, without `AT_RECURSIVE` on the per-bind clone.

"Process" is the wall-clock time of the whole process, measured from
outside. It includes creating the source files and tearing down the
namespace at exit.

### File binds (no submounts)

| N binds | held    | root    | rootnr  | process |
|---------|---------|---------|---------|---------|
| 100     | 0.8 ms  | 1.1 ms  | 0.9 ms  | 6 ms    |
| 1,000   | 7.2 ms  | 5.9 ms  | 6.2 ms  | 18 ms   |
| 3,000   | 18 ms   | 18 ms   | 18 ms   | 42 ms   |
| 10,000  | 57 ms   | 57 ms   | 55 ms   | 127 ms  |

Every strategy costs about 6 µs per bind, and the cost grows linearly up to
10,000 binds. The snapshot of `/` (107 mounts) takes about 0.1 ms.

### Sources with K submounts (`AT_RECURSIVE` copies them)

| N × K       | mounts made | held   | root   | rootnr |
|-------------|-------------|--------|--------|--------|
| 100 × 10    | 1.1k        | 3.2 ms | 1.8 ms | 0.9 ms |
| 1000 × 10   | 11k         | 18 ms  | 14 ms  | 5.2 ms |
| 100 × 100   | 10k         | 7.2 ms | 8.2 ms | 0.7 ms |
| 500 × 100   | 51k         | 47 ms  | 42 ms  | 3.5 ms |
| 10 × 1000   | 11k         | 8.9 ms | 8.3 ms | 1.3 ms |
| 10 × 5000   | 55k         | 48 ms  | 42 ms  | 5.8 ms |

The cost follows the total number of mounts created, at about 0.8 µs per
mount copied. The snapshot grows the same way, at about 1 µs per mount in
the namespace (5 ms with 5,000 mounts). The largest case (55k mounts) took
211 ms for the whole process, including teardown. The default
`fs.mount-max` is 100,000.

These are single runs of a synthetic test, so differences of a millisecond
or so are noise. Real agent-box adds a few µs per bind to walk and create
the destination path.

## Conclusions

- **Performance does not decide this.** Both designs cost the same per
  bind, and the snapshot costs less than the `unshare(CLONE_NEWNS)` that
  agent-box already does.
- **Recursive binds are only expensive when the source has many submounts
  under it.** That cost belongs to binding a whole subtree, and is the
  same with or without `hostRoot`. It cannot be avoided in a user
  namespace anyway: the kernel refuses a non-recursive clone of a mount
  with locked children.
- **The fd limit is the real constraint**, at about 1000 binds. There are
  two fixes:
  - Raise the soft `RLIMIT_NOFILE` to the hard limit at startup. This is
    cheap, and on Fedora it allows about 500,000 binds.
  - Switch to `hostRoot`. This removes the limit altogether, and lets
    `children` follow symlinks. In exchange it needs a recent kernel (to be
    confirmed), and magic links such as `/proc/self/fd/N` cannot be used as
    sources.
