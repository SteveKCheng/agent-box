# Bind sources, the new root, and detached mounts

This note records an investigation into how agent-box gets at bind sources
and builds the sandbox's new root. Nothing has been changed in the code
yet. The test programs are in `bench/`. Kernel details were checked against
the Linux source at v7.4-rc5 (`fs/namespace.c` unless stated otherwise), and
the tests were run on Linux 7.3.

The direction chosen is the third design below: build the new root as a
detached mount while the host's root stays in place, with destinations
resolved under `RESOLVE_IN_ROOT`.

## Design 1 (current): one fd per bind source

`prepare` (`src/mount.nim`) runs before `pivot_root`, while the host's
filesystem is still visible. For each bind operation it calls
`open_tree(AT_FDCWD, src, OPEN_TREE_CLONE | AT_RECURSIVE)` and keeps the
resulting fd, a detached copy of the source's mounts. `applyOp` runs after
the pivot, once the old root has been unmounted, and moves each copy into
place with `move_mount`.

Consequences:

- **One open fd per bind, all at once.** With a soft `RLIMIT_NOFILE` of
  1024, the usual default in a Fedora user session, setup fails at about
  1000 binds with `EMFILE` ("Too many open files").
  `bench/bind-strategies.c` in `held` mode reproduces this: it failed at
  bind 1020.
- **`children` cannot follow symlinks.** The children of a bind source are
  opened after the pivot, so an absolute symlink among them would be
  resolved in the sandbox's root, not the host's (see `createBindSource`).
- **`/proc` has to be mounted before the old root is unmounted**, so that
  the kernel's `mount_too_revealing` check finds a fully visible `proc` in
  the mount namespace.

The one advantage is that all missing or unreadable sources are reported
together, before anything is mounted.

For comparison, bubblewrap has a hard limit of 9000 arguments
(`bwrap: Exceeded maximum number of arguments 9000`), which also applies to
`--args` files. Users have run into it with thousands of binds:
<https://github.com/containers/bubblewrap/issues/703>. agent-box has no
such limit, but it would run out of fds first.

## Design 2: a snapshot of the host's root (`hostRoot`)

Before the new root's tmpfs is mounted over `/tmp`, take one detached copy
of the host's whole mount tree:

    hostRoot = open_tree(AT_FDCWD, "/", OPEN_TREE_CLONE | AT_RECURSIVE)

After the pivot, and after the old root has been unmounted, each bind
source can be cloned out of `hostRoot` when its operation is applied, then
the fd closed. Only a few fds are open at any time.

`bench/detached-tree.c` checks each step:

- `openat(hostRoot, "usr/bin", O_PATH)`
- `open_tree(hostRoot, "usr/bin", OPEN_TREE_CLONE [| AT_RECURSIVE])`
- `openat2(hostRoot, src, O_PATH, RESOLVE_IN_ROOT)` followed by
  `open_tree(fd, "", OPEN_TREE_CLONE | AT_EMPTY_PATH | AT_RECURSIVE)`
- `move_mount` of such a clone into the new root

**Pitfall: absolute symlinks.** A lookup through `hostRoot` with plain
`openat` or `open_tree` resolves an absolute symlink against the process's
*current* root, which by then is the sandbox's root. For example,
`etc/alternatives/apropos -> /usr/bin/apropos.man-db` fails with `ENOENT`.
There are two ways around this, and `detached-tree.c` checks both:

1. **`openat2(hostRoot, src, O_PATH, RESOLVE_IN_ROOT)`, then `open_tree` on
   the resulting fd with `AT_EMPTY_PATH`.** `RESOLVE_IN_ROOT` implies
   `RESOLVE_NO_MAGICLINKS`, so a source like `/proc/self/fd/N` fails.
2. **`fchdir(hostRoot); chroot(".")`**, then path-based `open_tree`, then
   `chroot` back by way of an fd for the new root. This resolves exactly as
   on the host, magic links included, but it is less tidy.

**Requires Linux 6.15** (see "Detached mounts" below). Older kernels refuse
to clone from a detached tree with `EINVAL`.

Design 3 makes this one unnecessary.

## Design 3 (chosen): build the new root detached, pivot at the end

Keep the host's root as the process's root while the operations are
applied. Create the new root's tmpfs with `fsopen`/`fsmount` and leave it
**detached**, attached nowhere, and do everything on the sandbox's side
relative to its fd (`newRoot`). Bind sources are opened by plain path,
exactly as on the host, with `open_tree` only when each bind is applied,
and the fd closed straight after. At the end, switch to the new root.

`bench/detached-root.c` checks this on Linux 7.3 (run it as
`unshare -Urmpf ./detached-root pivot|namespace`):

| Step                                                                   | Result |
|------------------------------------------------------------------------|--------|
| `fsmount` a tmpfs; `mkdirat`, `symlinkat` in it                        | ok     |
| `open_tree` a host path; `move_mount` it onto a dir in the detached root | ok   |
| `fsmount` `proc`; `move_mount` it onto the detached root               | ok     |
| `openat(newRoot, "lib/os-release")`, where `lib -> /usr/lib` is a symlink created *in the new root* | **reaches the host's file** |
| `openat(newRoot, "../../usr/ls")`                                      | finds the new root's `usr/ls`: `..` at a detached mount's root stays there |
| `openat2(newRoot, "lib/os-release", RESOLVE_IN_ROOT)`                  | `ENOENT`, correctly confined |
| attach at `/tmp`, `pivot_root`, unmount the old root (`pivot`)         | ok; only the 3 mounts built remain |
| `open_tree(newRoot, "", OPEN_TREE_NAMESPACE \| AT_RECURSIVE \| AT_EMPTY_PATH)` and `setns` (`namespace`) | ok; only the 3 mounts built remain |

### Requirement 1: destinations must be resolved with `RESOLVE_IN_ROOT`

While the host's `/` is the process's root, the kernel resolves an absolute
symlink against it, even partway through a lookup that started from
`newRoot`. That is a real hazard. With a manifest containing
`symlink /home/steve/work /x`, then `dir /x/sub`, today's code creates
`sub` in the sandbox, but a plain `openat` walk would create it **in the
host's** `/home/steve/work`.

So every lookup of a destination must be done relative to `newRoot` with
`openat2(…, RESOLVE_IN_ROOT)`, which clamps both `/` and `..` to the new
root. Destinations don't need magic links.

The fd-per-step walk in `openOrCreateDirAt` (`src/fs_utils.nim`) has to
change for this. `RESOLVE_IN_ROOT` treats the dirfd as the root, so going
from one step's fd to the next would confine nothing. Instead, resolve
each prefix from `newRoot` with `openat2(newRoot, prefix, RESOLVE_IN_ROOT)`
and `mkdirat` in the result. That costs O(steps²) per path, which is
trivial.

The `lstat` for `ignoreIfDestExists` becomes
`openat2(newRoot, dest, O_PATH | O_NOFOLLOW, RESOLVE_IN_ROOT)`.

### Requirement 2: keep the new root detached until the end

If the new root were mounted over the host's `/tmp` while it is being built
(as now), it would hide sources under the host's `/tmp`, because sources
are now opened during the build. And `..` from its top would lead into the
host. Kept detached, neither problem arises.

Mounting onto a detached tree **requires Linux 6.15**. Keep the fd for
`newRoot` open until the tree has been attached: closing the last fd to the
root of a detached tree unmounts the whole tree (`dissolve_on_fput`).

### Switching to the new root at the end

There are two ways, and both worked in the test:

- **`pivot_root`** (any kernel): `move_mount` the new root onto `/tmp`,
  `chdir` there, `pivot_root(".", ".old-root")`, and unmount `/.old-root`.
  Hiding the host's `/tmp` no longer matters at this point.
- **`OPEN_TREE_NAMESPACE`** (Linux 7.0): `open_tree(newRoot, "",
  OPEN_TREE_NAMESPACE | AT_RECURSIVE | AT_EMPTY_PATH)` returns an fd for a
  *new* mount namespace whose root is a copy of the new root's tree, and
  `setns(fd, CLONE_NEWNS)` enters it. The host's mounts are never in that
  namespace, so there is nothing to unmount. The copy costs about 1 µs per
  mount in the sandbox (see the benchmarks). This would be tidier, but
  needs a much newer kernel than the rest of the design.

The initial `unshare(CLONE_NEWNS)`, which copies the host's whole mount
tree, cannot be avoided by an unprivileged process. `fsopen` and
`open_tree(OPEN_TREE_CLONE)` both require `may_mount()`, i.e.
`CAP_SYS_ADMIN` over the user namespace that owns the *current* mount
namespace. The host's mount namespace is owned by the initial user
namespace, so agent-box has to be in a mount namespace of its own first.
`OPEN_TREE_NAMESPACE` and `FSMOUNT_NAMESPACE` (Linux 7.1, the same thing
for a freshly created filesystem) only require `CAP_SYS_ADMIN` over the
caller's user namespace. But building the tree before them still needs
`fsopen` or `open_tree`, so they can't replace the `unshare`. In any case
the copy is cheap: see the benchmarks.

### What this gains

- **No fds held per source**, so the fd limit stops mattering, with no
  snapshot and no cloning out of a detached tree.
- **Sources resolve exactly as on the host:** absolute symlinks, magic
  links like `/proc/self/fd/N`, and `children` that follow symlinks.
- **`/proc` can be mounted at any time.** `mount_too_revealing` checks the
  caller's *current* mount namespace, where the host's `/proc` is still
  visible while the new root is built.
- **A simpler structure:** `prepare` goes away; the pivot and the
  unmounting of the old root happen once, at the end.

What it costs: `newRoot` and `RESOLVE_IN_ROOT` have to be passed to every
destination lookup, and Linux 6.15 is required.

Errors in opening sources are no longer reported all together before
anything is mounted, but they are still reported before any process is
cloned or forked. Other operations (`dir`, `tmpfs`, ...) could fail at
that stage anyway, so a separate validation pass isn't worth having.

## Detached mounts in the kernel

**How `OPEN_TREE_CLONE` copies.** Without `OPEN_TREE_CLONE`, `open_tree`
just opens the path, like `O_PATH` (`vfs_open_tree`). With it,
`open_detached_copy` → `get_detached_copy` allocates a new *anonymous* mount
namespace and calls `__do_loopback`, the same code as `mount --bind`. That
calls `clone_mnt` for one mount, or with `AT_RECURSIVE`, `copy_tree`, which
calls `clone_mnt` for each mount in the subtree. `clone_mnt` allocates a new
`struct mount`, and `setup_mnt` only takes references on the superblock
(`s_active`) and the root dentry (`dget`). Files, inodes and dentries are
not copied, so the cost is proportional to the number of *mounts*, not the
number of files.

Mounts are copied rather than shared because each one has its own state
(parent and mountpoint, flags, propagation, namespace, `MNT_LOCKED`) that
can be changed on the copy, as agent-box does with `mount_setattr` and
`move_mount`. `unshare(CLONE_NEWNS)` copies the whole tree with the same
`copy_tree`, in `copy_mnt_ns`.

**Which detached trees may be used.** Two checks are relevant:

- `may_copy_tree`, applied by `__do_loopback` to the source of a clone:
  the mount must be in the caller's mount namespace (`check_mnt`), or it
  must still be mounted (`is_mounted`) and in an acceptable anonymous
  namespace (`check_anonymous_mnt`).
- `do_move_mount`, for a source that isn't in the caller's namespace: the
  source must be the root of an anonymous namespace (`anon_ns_root`), and
  the target must be in the caller's namespace or in an acceptable
  anonymous namespace (`may_use_mount`, which also uses
  `check_anonymous_mnt`).

`check_anonymous_mnt` accepts an anonymous namespace whose `seq_origin` is
0, or is the id of the caller's mount namespace. `get_detached_copy`
records as `seq_origin` the id of the namespace that the copied mounts came
from. `fsmount` leaves it at 0, so a detached tree created by `fsmount`
(like Design 3's new root) is acceptable to any caller that has the
privileges to mount. So a clone taken in one mount namespace can only be
cloned from, or mounted onto, from that same namespace. That is fine for
agent-box, which builds everything in one namespace.

Also, `__do_loopback` refuses an `AT_RECURSIVE` clone of a mount that is in
no namespace any more (`recurse && !old->mnt_ns`). So an `O_PATH` fd for
the old root, opened before the old root is unmounted, cannot be used to
clone sources afterwards. That is why Design 2 needs its own snapshot.

**`move_mount`** requires the source and target to both be directories, or
both non-directories (`EINVAL` otherwise). `openOrCreateFileAt` already
reports a directory in place of a file with a clearer `EISDIR`.

**When each feature arrived:**

| Feature                                             | Commit         | Release |
|-----------------------------------------------------|----------------|---------|
| Clone from detached mounts (`may_copy_tree`, `seq_origin`): "fs: create detached mounts from detached mounts" | `c5c12f871a30` | 6.15 |
| Mount onto detached mounts (`may_use_mount`): "fs: mount detached mounts onto detached mounts" | `21107723831e` | 6.15 |
| `do_move_mount` checks reorganized                  | `290da20e3339` | 6.16    |
| `OPEN_TREE_NAMESPACE`                               | `9b8a0ba68246` | 7.0     |
| `FSMOUNT_NAMESPACE`                                 | `5e8969bd1927` | 7.1     |
| `OPEN_TREE_DROP_MNTNS_MOUNTS`                       | `73b40395c71c` | 7.4     |

The commit message of `21107723831e` describes Design 3's use case: "This
limitation makes it impossible to assemble a new private rootfs and move it
into place." The commit message of `9b8a0ba68246` says
`OPEN_TREE_NAMESPACE` is meant as "a combined unshare(CLONE_NEWNS) and
pivot_root()", to avoid copying mounts only to unmount them afterwards.

## Benchmark results

`bench/bind-strategies.c` was run once for each case in `unshare -Urm`, on
24 cores with kernel 7.3, starting from a namespace with 107 mounts. The
sources were on a tmpfs, and the destination was a fresh tmpfs standing in
for the new root. The modes are:

- `held`: Design 1, with all source fds held open.
- `root`: Design 2, with `openat2` + `open_tree` per bind out of a snapshot.
- `rootnr`: like `root`, without `AT_RECURSIVE` on the per-bind clone.

Design 3 opens each source by path with `open_tree`, as `held` does, but
one at a time, so its cost per bind is the same as the others.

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
or so are noise.

## Conclusions

- **Performance doesn't decide between the designs.** They all cost the
  same per bind. Copying the host's mount tree (by `unshare(CLONE_NEWNS)`,
  or Design 2's snapshot) costs about 1 µs per host mount.
- **Recursive binds are only expensive when the source has many submounts
  under it.** That cost belongs to binding a whole subtree, in every
  design. It can't be avoided in a user namespace anyway: the kernel
  refuses a non-recursive clone of a mount with locked children.
- **The fd limit is Design 1's real constraint**, at about 1000 binds.
  Raising the soft `RLIMIT_NOFILE` to the hard limit at startup would be a
  cheap stopgap.
- **Design 3 removes the fd limit and the other problems of Design 1**,
  with a simpler structure, at the cost of passing `newRoot` and
  `RESOLVE_IN_ROOT` to every destination lookup, and of requiring Linux
  6.15. Switching with `OPEN_TREE_NAMESPACE` instead of `pivot_root` would
  be tidier, but needs Linux 7.0.

## Nested mounts move with the new root

Filesystems mounted onto the new root by dirfd (a tmpfs at `/tmp`,
`proc`, `mqueue`, ...) behave like any other mount, at any depth: a bind
inside a tmpfs that is itself mounted on the new root works too. A mount
is attached to a (parent mount, dentry) pair, not to a path, so moving the
new root, `pivot_root`, and copying it with `OPEN_TREE_NAMESPACE` all carry
the whole subtree along. This was checked on Linux 7.3 for all three ways
of switching: attached at `/tmp` and then `pivot_root`, staged under a
`mkdtemp` directory and then `pivot_root`, and `OPEN_TREE_NAMESPACE`.

Creating `proc` and `mqueue` still requires a PID and an IPC namespace
owned by the sandbox's user namespace, as with `mount(2)`.
