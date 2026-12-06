agent-box(1) -- sandboxes a program with Linux namespaces
==========================================================

## SYNOPSIS

`agent-box` \[options\] \[--\] \[program \[args...\]\]

## DESCRIPTION

Agent-box creates a sandbox using the Linux kernel's namespaces, and runs a program
inside it.

## OPTIONS

  * `--version`:
    Display the version of agent-box.

  * `--help`:
    Display brief usage information on agent-box.

### Setting up the filesystem / mount namespace

  * `-m`, `--manifest` PATH:
    Specify a file listing paths to mount or create inside the sandbox.
    The format of this file is described under the section [MANIFESTS].

The following options specify filesystem / mount operations on the command line.  They behave
equivalently to the keyword of the same name in a manifest.  The sub-argument OPTS may 
include any extra clauses that would go in the first field (along with the main operation keyword)
in a manifest file.

  * `--ro`, `--ro-bind` SRC[`:`DEST[`:`OPTS]]:
    Bind-mount a host path into the sandbox as read-only.
  * `--rw`, `--rw-bind` SRC[`:`DEST[`:`OPTS]]:
    Bind-mount a host path into the sandbox as read-write.
  * `--dev`, `--dev-bind` SRC[`:`DEST[`:`OPTS]]:
    Bind-mount a host path into the sandbox as a device node.
  * `--tmpfs` DEST[`:`OPTS]:
    Create a tmpfs mount in the sandbox.
  * `--dir` DEST[`:`OPTS]:
    Create a directory in the sandbox.
  * `--symlink` TARGET`:`DEST:
    Create a symbolic link in the sandbox.
  * `--generate` FILE:
    Generate one of the files `/etc/passwd`, `/etc/group`, `/etc/hosts` or
    `/etc/machine-id` in the sandbox.

See [MANIFESTS] below for details on each operation available.

### Setting up the environment for the program

  * `-e`, `--env` NAME[`=`VALUE]:
    Set an environment variable NAME in the sandbox, to VALUE.

    If only the NAME is specified, without `=` (and VALUE after it), the value of the environment
    variable is what agent-box inherited from its environment.  In the case that the environment
    variable does not exist, it stays unset in the sandbox.  

    (Note that with `=`, it is possible to set the environment variable to an empty string.)

    A few environment variables are interpreted by agent-box in setting up the sandbox;
    see the section [ENVIRONMENT] for more details.

  * `-E`, `--env-file` PATH:
    File with settings for environment variables, one per line, in the same format as 
    what the `--env` option takes.

  * `--chdir` PATH:
    Changes to the given directory (current working directory) before starting the
    target program inside the sandbox.

    If not specified, agent-box will first try to change the working directory
    to what it was started with, as a path (string).  Note that the same path
    might not exist in the sandbox's filesystem or refer to a different directory.
    If that directory does not exist, agent-box tries switching to what is referred
    to by the `HOME` environment variable.  The sandbox will fail to start if even
    the `HOME` directory does not exist.

  * `--no-term-env`:
    Do not implicitly pass through terminal-related environment variables `TERM`
    and `COLORTERM`, when agent-box runs on a terminal.  See [ENVIRONMENT] for details.

### Setting up the network

  * `-N`, `--share-net`:
    If set, the sandbox shares its network namespace with the host.

  * `--host-name` NAME:
    Sets the host name of the sandbox.

    Setting the host name requires the ‘UTS namespace’ to be unshared.  Agent-box will
    automatically do so, unless `--share-net` has been specified *and* `--host-name` has
    not been explicitly specified.  

    If `--host-name` is not specified, and neither is `--share-net`, then agent-box
    sets a default host name for the sandbox, different from the host.

### Setting up the user identity in the sandbox

  * `-r`, `--root`:
    Become ‘fake’ root, i.e. UID=0, GID=0, inside the sandbox.

    If not specified, the sandbox's UID/GID becomes the same as the Unix user executing
    agent-box on the host.  With this default, normal applications would see the ownership
    of your personal files inside the sandbox no differently than if they are running
    outside the sandbox, which is important for sharing them between sandboxes and the
    host.

### Process control

  * `--no-pid-ns`:
    Create no PID namespace for the sandbox.

    Beware that, without a PID namespace, processes on the host (executing
    under the same user) are not protected from being looked at by the
    sandboxed program.  In particular, the command-line arguments used
    to invoke a process are exposed.  The sandboxed program can also send
    signals to the host's processes.

  * `--no-init`:
    The target program is run as PID 1.

  * `--stop-timeout` SECONDS:
    Specifies the grace period for processes supervised by agent-box to
    exit, once agent-box is told to exit, e.g. from being sent the signal 
    `SIGTERM`.

    When this timeout is exceeded, the supervised processes get killed via 
    `SIGKILL`.

    The default value is 5 (seconds).

## MANIFESTS

A manifest, as specified by the `--manifest` option, is a text file that lists the paths
to mount from the host, or to create, inside the sandbox's mount namespace.

### Overall format

Each line in a manifest may be:

  * blank, after collapsing whitespace
  * a comment, consisting of any amount of whitespace followed by the `#` character, then any amount of text to the end of the line
  * an entry consisting of one or more *fields*.

Whitespace means spaces or horizontal tabs (in ASCII).

Fields are separated by whitespace.  The first field specifies the operation; subsequent fields
specify arguments for that operation, typically file/directory paths.

### Specifying the operation

The first field consists of one or more clauses, separated by a comma.  A clause
is either a lone keyword, or of the form keyword=value.  The following keywords name
an operation, listed with what arguments they take in the other fields:

  * `ro` SRC [DEST]:
    Bind-mount a file/directory from the host as read-only
  * `rw` SRC [DEST]:
    Bind-mount a file/directory from the host as read-write
  * `dev` SRC [DEST]:
    Bound-mount a file/directory from the host, allow device nodes
  * `tmpfs` DEST:
    Create a mount with the tmpfs filesystem
  * `dir` DEST:
    Create a directory
  * `symlink` TARGET DEST:
    Create a symbolic link
  * `generate` FILE:
    Generate a file with contents appropriate for the sandbox.  FILE cannot be an
    arbitrary path, but must name one of the following files, which is generated at
    that path:

    • `/etc/passwd`: the user database, with entries for the sandbox user, `root` and `nobody`; see [ENVIRONMENT]

    • `/etc/group`: the group database, with entries for the sandbox user's primary group, `root` and `nobody`

    • `/etc/hosts`: maps `localhost` and the sandbox's host name to the loopback addresses

    • `/etc/machine-id`: a new, random machine ID

    Each file may be generated only once, across all manifests and the command line.  The file must not
    already exist when the operation is applied (e.g. from a bind-mount of the host's
    `/etc`); agent-box does not overwrite it.
  * `exec` PROGRAM [ARGS...]:
    Run a set-up program in the sandbox, after all the other operations, but before
    the sandbox is locked and the program to sandbox starts.  PROGRAM must be an
    absolute path in the sandbox; PROGRAM and ARGS, which are taken literally (not as
    paths), make up the argument vector to the set-up program.  Set-up programs run 
    one after another, in the order of their `exec` entries, across all manifests.

    A set-up program runs as ‘fake root’ (UID 0), with full authority over the sandbox:
    the root directory is still writable, and mounts are not yet locked.  So the
    set-up program could, e.g. re-mount a read-only bind-mount as read/write.  Specify 
    only programs that you trust, and be wary of them reading files that the sandboxed
    program could have written.  This operation is meant for preparing the sandbox, 
    e.g. calling ldconfig(8) to generate `/etc/ld.so.cache`.

    The set-up program runs in `/`, with the sandbox's environment, and standard 
    input from `/dev/null`, but in its own session, holding no controlling terminal.
    Its stdout and stderr are those of agent-box.

    Each set-up program runs in an isolated PID namespace (as PID 1), so that when 
    it exits, any processes it started and left behind are killed.  Allowing set-up
    programs to leave behind background processes would complicate agent-box's 
    process lifetime management, and could open a security hole whereby the program
    to be sandboxed does `ptrace(2)` on a remnant of a set-up program re-gains 
    the privilege of ‘fake root’.

    If a set-up program fails, i.e. exits with a non-zero status, or is killed by a
    signal, agent-box stops with exit status 7, without running the remaining
    set-up programs nor the program to sandbox.  So does a signal, such as
    `SIGTERM`, that agent-box receives while a set-up program runs.

Other keywords specify additional options on the operation:

  * `try`:
    If the SRC path from the host does not exist, skip the operation and do not report an error.

  * `symlink`:
    If specified together with `ro`, `rw`, or `dev`, if the SRC path refers to a symbolic link, 
    then the symbolic link itself is copied into (created in) the sandbox at DEST, pointing to
    the same target.

    If this flag is not specified, and the last component of the SRC path is a symbolic link,
    the symbolic link will be followed, in the host filesystem, *before* the result is 
    bind-mounted.  Note that symbolic links in intermediate components of SRC necessarily
    have to be followed regardless of this flag.

    For example, if the host has `/bin` as a symbolic link pointing to `/usr/bin`, then
    the manifest entry `ro,symlink /bin` has the same effect as `symlink /usr/bin /bin`, 
    re-creating the symbolic link inside the sandbox.  On the other hand, a manifest entry
    of `ro /bin` would bind-mount `/usr/bin` from the host, as `/bin` in the sandbox.

  * `children`:
    Only applicable to `ro`, `rw`, and `dev`.  When `children` is specified, SRC must refer
    to a directory on the host, and then the bind-mounts are executed against each of
    the immediate children (files/directories) under SRC. 

    This flag allows a directory like `/etc` to be populated with files/subdirectories from a
    template without bind-mounting the entire parent directory.  If the parent directory
    were bind-mounted, then other files could not be added to it inside the sandbox without
    modifying that same directory on the host.

    For example, if you have a directory `my-etc/` containing files such as `host.conf`, 
    `bashrc`, you can stage them in the sandbox's `/etc` directory with this manifest
    entry: `ro,children,symlink my-etc /etc`.

    The `symlink` flag, if present at the same time, applies to the *children*, not
    the parent directory.

  * `override`:
    Only applicable to `ro`, `rw`, `dev`, and `tmpfs`.  Allows mounting at DEST when an
    earlier operation, in any manifest or on the command line, has already mounted
    something there.  Without this flag, that is reported as an error, since it usually
    indicates a mistake in authoring the manifests.

    The new mount is put over any earlier one; the earlier one remains hidden beneath.
    Anything mounted inside DEST in the meantime gets hidden too.

    The error for mounting over something existing (when `override` is not specified)
    only occurs when the destination specified by DEST is the same, after resolving 
    symbolic links.  Mounts brought along from the host inside a bind-mounted directory,
    i.e. recursive mounts, may be mounted over without the `override` flag.  The flag 
    is also accepted with no error when nothing has been mounted at DEST so far.

    For example, a base manifest might have `ro %h/project`, and a manifest appearing
    afterwards, for a role that edits the project, might add `rw,override %h/project`.

  * `size=`SIZE:
    Only applies to the `tmpfs` operation.  Specifies the size of the tmpfs filesystem.

    SIZE may be specified as a positive number of bytes, in decimal.  The suffixes
    `K`, `M`, `G`, `T` meaning ‘kilobytes’, ‘megabytes’, ‘gigabytes’, ‘terabytes’
    are accepted.  These suffixes are interpreted in the base-2 convention, but the 
    suffixes `Ki`, `Mi`, `Gi`, `Ti` are accepted with the same meanings.  The suffixes
    may optionally be spelled with a trailing `B` (meaning ‘bytes’).

  * `perm=`PERM:
    Specifies the Unix permissions for the created file or directory, in octal notation.
    For instance, `perm=644` means readable and writable by the sandbox user, and
    readable only for others.  

    Since an unprivileged sandbox has only one user, permissions for the group and others 
    are not all that meaningful, but sandboxed applications might rely on Unix permissions 
    being set in the traditional way.

### Quoting of fields

Fields may be enclosed in double-quotes (`"`).  Inside double-quotes, whitespace can
be included as part of a field.  Inside double-quotes, the following character escapes
are accepted:

  * `\r`, `\n`: stands for the ASCII carriage-return, ASCII newline respectively
  * `\"`, `\'`, `\\`, `\$`, `` \` ``: the character after the `\` character is included literally

Also, a double-quote character that is doubled (`""`) inside a quoted string is treated 
as one literal double-quote character (`"`).

### Parameter expansion

A small selection of parameters can be expanded in fields, whether the
field is quoted or not.  Parameter expansion follows the syntax of systemd.unit(5),
specified by a prefix of `%`.

The following parameters are available:

  * `%h`:
    the `HOME` directory in the sandbox
  * `%T`:
    the `TMPDIR` directory in the sandbox, or `/tmp` is `TMPDIR` is unset
  * `%U`:
    the target Unix user ID (UID) in the sandbox
  * `%u`:
    the name of the target Unix user in the sandbox
  * `%%`:
    includes a literal `%` character

## ENVIRONMENT

Agent-box does not pass environment variables to the sandbox unless explicitly requested,
with some exceptions below.

The following environment variables, if set or passed through, have special meanings:

  * `HOME`:
    Sets the home directory of the sandbox user.  This directory will appear in the
    user database, `/etc/passwd`, if it is generated.

    This directory is also the fallback for the current working directory if `--chdir`
    has not been specified, and the path of the current working directory of the host
    does not exist in the sandbox.

    The value of `HOME` must be an absolute path.

  * `LOGNAME`:
    The Unix name of the sandbox user.  This name will appear in the user database,
    `/etc/passwd`, if it is generated.

  * `SHELL`:
    Sets the path to the preferred shell of the sandbox user. This setting will be 
    reflected in the user database, `/etc/passwd`, if it is generated.

  * `TERM`, `COLORTERM`:
    These variables are automatically passed through to the sandbox when agent-box is 
    started from a terminal.  Precisely, this occurs when at least one of stdin, stdout, 
    or stderr is a terminal or PTY, and *none* of the 2 variables have been exported
    through the `--env` or related options.

    To suppress this behavior, set the `--no-term-env` option.

  * `TMPDIR`:
    The global temporary directory, used by many programs.  Any set value is reflected
    in the `%T` parameter in manifests, but agent-box does not create the target directory
    automatically; you must do so yourself in a manifest, with an entry like
    `tmpfs,size=1M %T`.

    Alternatively, if you want the contents of the temporary directory to persist between 
    restarts of the sandbox, you could also bind-mount (for read-write) `%T` as a 
    directory from the host.

    The value of `TMPDIR` must be an absolute path.

If `HOME`, `LOGNAME` or `SHELL` is not set for the sandbox, agent-box takes the
value from the host's user database, and failing that, from its own environment.

When a manifest asks to generate `/etc/passwd` and `/etc/group`, these values, and the
name of the user's primary group (from the host), are written into them without further
intepretation.  Agent-box does not restrict them to any character set or length: 
user names with spaces, `@`, or non-ASCII letters, such as those from Active Directory, 
work as well as any other.  The only exceptions are `:` and newlines, which these files 
use as delimiters and cannot represent; agent-box refuses to start if any of the values 
in a file to be generated contains them.  Without `generate`, the values are passed 
through without any restriction. 

## DIFFERENCES FROM BUBBLEWRAP

[Bubblewrap](https://github.com/containers/bubblewrap), which provides the `bwrap`
command, is the more well-known utility for sandboxing.

A non-exhaustive list of differences between agent-box and Bubblewrap follows.

  * The biggest difference between agent-box and `bwrap` is that all filesystem /
    mount operations in `bwrap` are specified by individual command-line arguments,
    while agent-box accepts a specification in the form of a manifest file.  
    `bwrap`'s interface gets very unwieldy beyond a handful of operations;
    the arguments would have to be generated by another program.  (In fact,
    agent-box was originally such a front-end program to `bwrap`.)

  * Agent-box forwards signals to the child process it supervises.  For example,
    if `SIGTERM` is sent to the agent-box's monitor process, it will be propagated
    to the init process (if any), and then to the target sandboxed program.

    Because agent-box manages the lifecycle of the child process, callers that
    want to be notified of its termination can just wait on agent-box's PID (or PID-FD), 
    without having to know the PID of the sandboxed process.  So agent-box does not 
    need `bwrap`'s options to report the PID or status of the sandboxed process; those 
    facilities are particularly hard to use from shell scripts.

    On the other hand, agent-box does not report the event that the child process 
    starts, and its PID becomes known.  Arguably, that information has no reliable 
    use: if the caller depends on some start-up work done, or some resource made 
    available, by the child process, e.g. a listening socket, that obviously will 
    not be guaranteed just when the child process has been started by the kernel.  In 
    general, the child process needs to notify its clients by some other means, 
    whether it be writing to a file shared with the host, or through systemd's 
    `sd_notify(3)`.

  * Agent-box does not pass on environment variables unless explicitly requested,
    as if `--clearenv` is always passed to `bwrap`.

  * The root directory `/` in the sandbox is always set up as a tmpfs filesystem.
    `bwrap` allows bind-mounting something from the host onto `/`.  

    Bind-mounting `/` is generally error-prone for sandboxing.  Each sandbox
    typically needs to get directories like `/proc`, `/dev` and `/tmp`, isolated
    from other sandboxes.  Agent-box would not be able to create these 
    directories reliably if `/` were to be a foreign mount.

  * Agent-box always populates `/dev` with a set of basic device nodes, which are
    required for basic operation of Linux programs.  (Some of the device nodes are
    mandated by POSIX.)  

    For `bwrap`, you must remember to pass in the `--dev` option to do the same,
    and also `--mqueue` for POSIX message queues (`/dev/mqueue`).

  * Agent-box always mounts `/proc`, for the same reason as it populates `/dev`.
    With `bwrap`, you must tell it do so with the `--proc` option.

  * Agent-box does most filesystem/mount manipulation using Linux system calls
    that take file descriptors for the source/target, rather than path strings.
    File-descriptor-based manipulation is more robust overall, including against
    races with a host filesystem during bind-mounting.

  * Agent-box is not intended to run as privileged.  It creates unprivileged
    namespaces (which may be nested).  So it does not offer to set up more than
    one user/group mapping in the created user namespace, which unprivileged
    programs cannot do.  `bwrap` allows more than one user/group mapping if it 
    has elevated privileges.

  * Agent-box can generate the files `/etc/passwd`, `/etc/group`, `/etc/hosts` and
    `/etc/machine-id` to suit the sandbox, with the `generate` operation in a
    manifest.  These files are not strictly required for a working system, but
    make the sandbox behave more nicely.  With `bwrap`, you would have to create
    them yourself.

  * Agent-box does not attach to namespaces created elsewhere, while `bwrap`
    can.  Not having this feature eliminates a lot of complexity from agent-box's
    implementation.

  * Except for the network and PID namespaces, there are no options to control
    sharing of namespaces with the host:

    User and mount namespaces: Agent-box's functionality clearly depend on
    these being unshared.
    
    Cgroups namespace: Unsharing hides cgroup information from the host, which may 
    have sensitive contents like the layout of sessions/scopes.  Unsharing does
    not affect resource limits, which still come from the cgroup that agent-box
    is started in.
    
    IPC namespace: The IPC mechanisms under this namespace are arguably legacy;
    see ipc_namespaces(7).  They are not accessed through ordinary filesystem paths 
    that can be selectively bind-mounted, or network addresses/ports that can be 
    tunneled or firewalled.  Filtering them is hard, so not sharing is the safe 
    decision.  Note that shared memory (except the SysV kind), Unix domain sockets 
    and TCP/IP networking are *not* under IPC namespaces.
    
    UTS namespace: sharing/unsharing is implied by the presence of the 
    options `--set-host-name` and `--share-net`.

  * Agent-box uses the Landlock feature from the Linux kernel (landlock(7)) to ban 
    the sandbox from connecting to the host's abstract Unix domain sockets, i.e. Unix 
    domain sockets not backed by a filesystem path that you can selectively mount.
    The kernel does not implement any access control on such sockets: see unix(7).
    Even if the server side implements authentication on its own (which is 
    generally expected), it might not work properly when the client 
    process resides in a different user and PID namespace.

    One might have expected abstract Unix domain sockets to live under the
    IPC namespace, but they actually belong to the network namespace, which
    often legitimately needs to be shared.  Like the other legacy IPC mechanisms, 
    filtering abstract Unix domain sockets is nearly impossible, so the only safe 
    choice is to block them outright.

  * Programs that use the terminal just work.  `bwrap` suggests running 
    terminal-using programs with `--new-session`, but that breaks job control
    in interactive shells.  New terminal sessions is one way to block the 
    security hole of a sandboxed program trying to inject input into your
    terminal, but there are less intrusive ways.  

    Agent-box installs a seccomp filter instead to block the `ioctl` commands 
    `TIOCSTI` and `TIOCLINUX`. (But even that may be unnecessary in modern Linux 
    installations: since Linux 6.2, the `sysctl` setting `dev.tty.legacy_tiocsti=0`
    already blocks `TIOCSTI`.)

The following features from `bwrap` are not present in agent-box but may be
implemented in the future:

  * Overlay filesystems
  * Installing custom seccomp filters
  * Adding SELinux labels
  * Reading arguments from file descriptors
  * Setting `argv[0]` for the target program

## AUTHOR

Steve Cheng \<coder@gold-saucer.org\>

