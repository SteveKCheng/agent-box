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

### Setting environment variables

  * `-E`, `--env-file` PATH:
    File with settings for environment variables, one per line.

  * `-e`, `--env` NAME[=VALUE]:
    Set an environment variable.  

  * `-r`, `--root`:
    Become root (UID=0) inside the sandbox

### Setting up the filesystem / mount namespace

  * `-m`, `--manifest` PATH:
    Specify a file listing paths to mount or create inside the sandbox.

### Setting up the network namespace

  * `-N`, `--share-net`:
    If set, the sandbox shares its network namespace with the host.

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

## ENVIRONMENT

Agent-box does not pass environment variables to the sandbox unless explicitly requested.

The following environment variables, if set or passed through, have special meanings:

  * `HOME`:
    Sets the home directory of the sandbox user.  This directory will appear in the
    automatically-generated user database, `/etc/passwd`.

  * `TMPDIR`:
    Sets the global temporary directory.  Agent-box creates a temporary directory at
    this location, or `/tmp` if unspecified, as a `tmpfs` mount.

  * `LOGNAME`:
    The Unix name of the sandbox user.  This name will appear in the automatically-generated
    user database, `/etc/passwd`.

## AUTHOR

Steve Cheng \<coder@gold-saucer.org\>

