# `agent-box`

Agent-box is a small utility that creates sandboxes using Linux namespaces.

The author uses it to confine AI agents that write code and run build/debug tools, hence the name. But nothing
restricts its usage to AI agents.

Agent-box can configure the sandbox so that the target program/agent is not allowed to:

  - modify any host system-installed binaries
  - read or modify the host system configuration (so secrets are not leaked)
  - read or modify any of the user's files except white-listed ones
  - (optionally) access the network, with app-specific firewalling

No root privileges are needed.  

Agent-box is written in [Nim](https://nim-lang.org/).  Nim compiles agent-box into a small self-contained executable, 
with no dependencies other than on `libc` and `libm`, that can be dropped anywhere.

Typically, you mount your home directory's files, after filtering, with the same paths inside the sandbox.  So 
any absolute paths (e.g. `/home/user/subpath`) embedded inside your files and application data continue to work.
Anything that AI agents build inside the sandbox will be accessible and buildable outside, without you having
to manually synchronize files.

With this tool, you can easily switch "workspaces", giving each workspace its own sandboxing profile.

# How to use

Simple example:

```
$ agent-box -m base.paths
```

brings up a shell inside the sandbox, with the files/directories available specified by the file `base.paths`.

For details, see [agent-box's manual page](manual.md).

# Software requirements

To run:

  - Linux kernel 6.12 or later
    - The feature of unprivileged namespaces must be allowed

To build:

  - Nim 2 compiler
  - GNU Make
  - Header files for the C library
  - [Ronn-NG](https://github.com/apjanke/ronn-ng): builds manual pages from Markdown

# How to build

  1. [Download Nim](https://nim-lang.org/install_unix.html) and install it on your system.
  2. Install Ronn-NG and make sure its `ronn` command is accessible on your `PATH`.
  3. Type `make` in the top-level directory of a check-out of this repository.

# How is `agent-box` different from `bwrap`

Originally, earlier, the author had in fact used [Bubblewrap](https://github.com/containers/bubblewrap) (`bwrap`) 
for sandboxing.  On the other hand, `bwrap`'s manual page wryly states:

> `bwrap` is an unprivileged low-level sandboxing tool. You are unlikely to use it directly from the command line, 
> although that is possible.

`agent-box` is no different from `bwrap` in that you must explicitly list out all the paths to 
mount or create in the sandbox, but its syntax is nicer, in the author's opinion.  You can see an 
example in [tests/base.paths](tests/base.paths).

The author had wrapped `bwrap` in a GNU Bash shell script to make it easier to use.  But
working around `bwrap`'s deficiencies in a shell script eventually became too difficult.  At 
times, the author had resorted to running `unshare` and `mount` directly --- which then led 
to the following realization.

Most of the work is parsing the textual syntax for the plan to create the sandbox.
Executing the plan is a straightforward sequence of Linux system calls.  So what `bwrap` does
can be replicated in-process, in any programming language, whether it be compiled one or 
a ‘scripting language’, as it can easily make the necessary system calls.  And thus `agent-box`
was born.

`agent-box` also addresses some bugs and oversights in `bwrap`:

  - `agent-box` will forward signals like `SIGTERM` to the sandboxed process.  You can terminate
    the sandboxed program from an interactive shell or inside a shell script
    like any other non-sandboxed program.
    - [`bwrap` issue #369](https://github.com/containers/bubblewrap/issues/369)
  - The sandboxed program is guaranteed to terminate when the monitor/init process does.
    - [`bwrap` issue #633](https://github.com/containers/bubblewrap/issues/633)
    - [`bwrap` issue #700](https://github.com/containers/bubblewrap/issues/700)
  - `agent-box` blocks input injection when running in a terminal, so you do not need
    to run the sandboxed program under a new terminal session (`setsid`, or `bwrap`'s 
    `--new-session` option), which breaks interactive job control.
  - An isolated (unshared) network namespace is properly brought up instead of being
    left in an unworking state.
  - `agent-box` supports a large number of bindings (~10000)
    - [`bwrap` issue #703](https://github.com/containers/bubblewrap/issues/703)
  - `agent-box` uses file-descriptor-based system calls (not path-based ones)
    as much as possible for better robustness and avoidance of races
    - [`bwrap` issue #755](https://github.com/containers/bubblewrap/issues/755)

