# Paths, `..` and symlinks in Nim's standard library

This note records how Nim's path procedures treat `..` and symbolic links,
and what agent-box does about it in `parseManifest` (`src/manifest.nim`).
Most of it applies to any Nim program, not just agent-box. The line numbers
below refer to the Nim installation in `/opt/nim`.

## The problem: lexical `..`

When the kernel resolves `a/link/../x`, it follows `link` first, then goes
to the parent of wherever `link` points. If `link -> ../real/sub`, the
result is `real/x`, not `a/x`. Removing `link/..` from the string is only
correct when `link` is not a symlink.

Several procedures in Nim's `os` module remove it from the string anyway.
None of them look at the filesystem:

- `joinPath` and its operator `/` (`lib/std/private/ospaths2.nim:90`)
  normalize their result with `pathnorm.addNormalizePath`
  (`lib/pure/pathnorm.nim:85-98`). That function handles `..` by deleting
  the previous component.
- `absolutePath(path, root = getCurrentDir())`
  (`lib/std/private/ospaths2.nim:892`) returns `path` unchanged if it is
  absolute. Otherwise it returns `joinPath(root, path)`, which normalizes
  as above. So whether `..` is collapsed depends on whether the input was
  relative.
- `parentDir` (`lib/std/private/ospaths2.nim:400`) calls
  `pathnorm.normalizePath` first, so `parentDir("/a/link/../m")` is `/a`.
- `normalizedPath` and `normalizePath` do the same.

Tested with `a/link -> ../real/sub`, run from the directory holding `a`
and `real`:

| Expression                            | Nim result | Kernel's resolution |
|---------------------------------------|------------|---------------------|
| `absolutePath("a/link/../x")`         | `$PWD/a/x` | `$PWD/real/x`       |
| `parentDir("$PWD/a/link/../m.txt")`   | `$PWD/a`   | `$PWD/real`         |
| `"/base/link" / "../x"`               | `/base/x`  | depends on `link`   |
| `expandFilename("a/link/..")`         | `$PWD/real`| `$PWD/real`         |

`getCurrentDir()` itself is safe: it calls `getcwd(3)`, which returns a
canonical path.

## Canonicalizing like the kernel: `realpath(3)`

You don't need to write a binding. Nim already has two:

- `posix.realpath(name, resolved: cstring): cstring`
  (`lib/posix/posix.nim:1119`), the raw binding.
- `os.expandFilename(filename)` (`lib/pure/os.nim:391`). On POSIX it calls
  `realpath(filename, nil)`, copies the result, frees the buffer, and
  raises `OSError` on failure. Use this one.

Two properties of `realpath` decide where it can be used:

1. The path must exist. You can't use it on a path you are about to create.
2. It follows a symlink in the last component too, unlike `open` with
   `O_NOFOLLOW` or `lstat`.

## Resolving paths relative to a file

A manifest's relative paths are relative to the directory the manifest is
in. They are opened later, with a different working directory, so they
have to be turned into absolute paths when the manifest is parsed. The
goal is to name the same file the kernel would open if it resolved the
path from the manifest's directory.

**Canonicalize the file's directory, not the file.** Running
`expandFilename` on the manifest would follow the manifest itself if it is
a symlink. Relative paths would then be resolved from the target file's
directory instead of the directory it was reached through. That isn't what
opening a path does, and it's not the usual convention either: a C
compiler, for example, resolves `#include "x"` relative to the including
file as named. So split off only the last component, then canonicalize
the rest:

```nim
let (dir, _) = splitPath(manifestPath)   # cuts at the last '/', doesn't touch '..'
let baseDir = expandFilename(if dir == "": "." else: dir)
```

The last component is a file name, so it can't be `.` or `..`, and
splitting it off lexically is safe.

**Join the entry without normalizing it.** `baseDir / entry` collapses `..`
in the entry, so concatenate the strings instead:

```nim
func makeAbsolute(baseDir: string, path: string): string =
  if os.isAbsolute(path): path else: baseDir & "/" & path
```

Because `baseDir` is canonical and absolute, and the entry is appended
verbatim, the kernel resolves the result exactly as it would have resolved
the entry from the manifest's directory.

**Don't run `realpath` on the entries.**

- Destination paths, and sources that don't exist yet, would make it fail.
- It follows a final symlink, which defeats options that must not follow
  it, such as `noFollowSymlink`.
- Destinations are meant to be resolved in the new root, not the host's.

## Remaining limitation

All this works on strings. If the base directory is renamed, or a symlink
along its path is changed, between parsing and use, the string names
something else. If that matters, keep an `O_PATH` descriptor for the
directory and resolve entries with `openat(dirfd, entry, ...)` or
`open_tree(dirfd, entry, ...)`.
