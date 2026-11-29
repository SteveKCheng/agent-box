# Signals, the monitor and the init

This note pieces together why agent-box handles signals as it does. The
code involved is spread out: `confineScope`, `forwardable`,
`openPidNamespace` and `supervise` in `src/process.nim`, and `main` in
`src/main.nim`. Each rule looks arbitrary on its own; the reasons came
from two bugs found one after the other.

The bugs are fixed now, with the caveat that the race condition discussed
at the end cannot be avoided with the kernel's current API to userspace.

## Background

By default agent-box runs three processes:

    agent-box (monitor: outside the sandbox, in the caller's PID namespace)
    └─ agent-box (init: PID 1 of the sandbox's PID namespace)
       └─ command

With `--no-init`, the command is PID 1 and the monitor's direct child.
When agent-box is already PID 1 (systemd's `PrivatePIDs=yes`), there is
no monitor and agent-box becomes the init. With `--no-pid-ns`, there is
neither: agent-box becomes the command.

All three processes stay in the caller's session and process group, so
that the command can use the terminal and the shell's job control works.

The monitor and the init forward `SIGTERM`, `SIGHUP`, `SIGINT`,
`SIGQUIT`, `SIGUSR1` and `SIGUSR2` to their child. They block these
signals and read them with `sigwaitinfo`, which gives each signal's
`siginfo`. `SIGTSTP` is not among them: it stops the monitor by its
default action, and the init ignores it, as PID 1 does with any signal
it has no handler for.

Landlock's signal scoping (`LANDLOCK_SCOPE_SIGNAL`) stops the sandbox
from signalling processes outside its Landlock domain.

## Bug 1: Ctrl-Z in vim needed pressing twice

In vim, the first Ctrl-Z took vim out of its full screen, but the shell
got its prompt back only after a second Ctrl-Z.

### Cause

- vim reads the terminal in raw mode, so Ctrl-Z reaches it as a key, and
  the terminal sends no signal. vim then suspends itself with
  `kill(0, SIGTSTP)`, that is, to its whole process group (seen with
  `strace`). Other programs that use raw mode do the same.
- The process group holds the monitor, the init and vim:
  - **vim** stopped.
  - **The init** ignored the signal, being PID 1 without a handler.
  - **The monitor** never got it. Before this bug was fixed, Landlock was 
    applied inside the sandbox only, so the monitor was outside the domain, 
    and the signal was blocked.
- The shell waits for the monitor, which kept running.
- The second Ctrl-Z found the terminal back in normal mode, so the
  terminal itself sent `SIGTSTP` to the group. A signal from the kernel
  isn't subject to Landlock, so the monitor stopped then.

A build without Landlock suspended on the first Ctrl-Z. Programs that
leave the terminal's signals on (`sleep`, `less`, readline) were never
affected.

### Options considered

1. **Pass the stop back from the init to the monitor, through a pipe.**
   The init would block `SIGTSTP`, notice it came from inside, and tell
   the monitor, which would stop itself. Rejected as too complex.
2. **Drop Landlock when there is a PID namespace**, as it had seemed to
   be only a second line of defence there. Rejected, because a PID
   namespace doesn't cover what Landlock does:
   - **Process groups.** A process in the sandbox can't name outside
     processes by PID, but `kill(0, …)` reaches its whole process group,
     which can hold host processes. Examples: the shell script that runs
     agent-box (scripts have no job control, so it's all one group), the
     other commands of a pipeline (`foo | agent-box …`), cron jobs, and
     systemd services. In a test without Landlock, the sandbox's
     `kill -TERM 0` killed the calling script, and also the shell of the
     tool running the test, which was in the same group.
   - **Abstract Unix sockets.** These belong to the *network* namespace,
     not the IPC namespace, which only covers System V IPC and POSIX
     message queues. With `--share-net`, the sandbox could reach the
     host's abstract sockets, e.g. X11's `@/tmp/.X11-unix/X0`, which
     lets a client read and inject keystrokes. Tested: without Landlock
     the connection succeeded; with it, `EPERM`.
3. **Put the monitor in the Landlock domain (chosen).** Landlock lets a
   process signal others in its own domain, or in domains nested inside
   it. `confineScope()` sets `no_new_privs` and applies the scope-only
   ruleset in `main()`, before the sandbox is created, so the monitor
   and everything it starts share one domain:
   - vim's `kill(0, SIGTSTP)` reaches the monitor;
   - host processes in the group are still out of reach;
   - the abstract-socket scoping is unchanged.

   The monitor itself never signals or connects outside the domain. The
   ruleset restricts no file accesses, so mounting still works.

### Limitations

- **`--no-init`:** the command is PID 1, so vim ignores its own
  `SIGTSTP` and can't suspend at all. Nothing outside can fix that.
- **`SIGSTOP` sent to the group:** it can't be blocked, caught or read
  by the init, and PID 1 ignores it from inside its namespace. Handling
  it would mean tracking the command's stops with `waitpid(WUNTRACED)`,
  which is hard to do without races.
- **`--no-pid-ns`** and **the PID 1 mode** have no monitor, and were
  never affected.

## Bug 2: signals to the group were delivered twice or thrice

With the monitor in the domain, a question came up: does the monitor
forward vim's `SIGTSTP` too? It doesn't, because `SIGTSTP` isn't
forwarded at all. But the forwarded signals turned out to be duplicated.

### What `si_code` and `si_pid` mean

These are documented in `sigaction(2)`, not `signal(7)`:

- `kill()` gives `si_code = SI_USER` (0), and `raise()`/`tgkill()` give
  `SI_TKILL` (−6). The kernel's own signals, including the terminal's
  on Ctrl-C and Ctrl-Z, give `SI_KERNEL` (0x80). The old check,
  forwarding only if `si_code <= 0`, skipped the terminal's signals, but
  let *any* `kill()` through, including `kill(0, …)` from inside.
- The kernel reports the sender's PID as numbered in the **receiver's**
  PID namespace, or 0 if the sender isn't visible there. PID namespaces
  nest, and a parent namespace sees all the processes of its children.
  So:
  - **the init** sees `si_pid == 0` for every sender outside the sandbox
    (the monitor, the host, systemd), and a nonzero PID for senders
    inside;
  - **the monitor** sees a nonzero PID for senders inside the sandbox,
    as for host processes. It would see 0 only for a sender in an
    ancestor or unrelated namespace, e.g. if agent-box itself runs
    inside another container.

### Measurements

The command trapped `SIGUSR1`, ran `kill -USR1 0`, and counted how many
times the trap ran, 20 runs per case. The counts vary because ordinary
signals don't queue: a copy that arrives while one is still pending is
merged into it.

| code | default (monitor + init) | `--no-init` (monitor only) | PID 1 mode (init only) |
|---|---|---|---|
| before the monitor entered the domain | 1× 8 runs, 2× 12 | 1× 20 | — |
| after (commit `467e618`) | 1× 3, 2× 14, **3× 3** | 1× 2, **2× 18** | 1× 11, 2× 9 |
| with both fixes below | 1× 20 | 1× 20 | 1× 20 |

Two forwarders duplicated the signal:

- **The init** got the group's copy, with `si_pid` = the command's PID
  inside, and forwarded it. This was already happening before the
  monitor entered the domain.
- **The monitor**, now reachable, forwarded its copy to the init, which
  forwarded it again. This is the third copy.

### Rule: forward only signals sent from outside the sandbox

A signal from inside the sandbox can only reach the init or the monitor
in two ways:

- **Through the process group**, in which case the command got it too;
- **Directly to the init, by PID 1.** We decided to accept losing this:
  `kill 1` from inside no longer reaches the command. A process that
  wants the sandbox to stop can signal the command, or itself; when the
  command exits, the init exits too.

So the monitor and the init forward a signal only if its sender is
outside the sandbox (as decided by `forwardable`). Signals from the 
kernel are never forwarded, as before.

- **The init (commit `f859dca`):** forward only if `si_pid == 0`. This
  is exact, because the kernel decides visibility as it sends the
  signal.
- **The monitor (commit `dec5315`):** `si_pid == 0` doesn't work, as
  explained above; an early proposal for it would not have removed the
  duplicate. Instead, the monitor looks the sender up in the sandbox's
  PID namespace:
  - At startup (after `dropInherited`, which would close the
    descriptor), `openPidNamespace()` gets the namespace from a pidfd of
    the monitor's child, with `ioctl(PIDFD_GET_PID_NAMESPACE)`. The
    monitor is the child's parent, so the PID can't be reused under it.
  - As each signal is received, `ioctl(nsfd, NS_GET_PID_IN_PIDNS, si_pid)`
    translates the PID into the sandbox's numbering. It succeeds if the
    sender is in the sandbox (or in a namespace nested inside it), and
    fails with `ESRCH` otherwise. One system call, with no reads of
    `/proc`.

### The race, and why failed lookups forward

The kernel gives only a PID in `siginfo`, never a pidfd, so any check of
the sender after the fact can race:

- **PID reuse** before the check would need the PID counter to wrap
  within microseconds. Negligible chance.
- **The sender exiting and being reaped** before the check is more
  realistic, e.g. `/bin/kill -INT 0` run from a shell in the sandbox.
  (A zombie is still found.) Then the monitor can't tell a vanished
  sandbox process from a vanished host one, since `kill` run from a host
  shell exits just as fast.

We decided that a failed lookup **forwards** the signal. A process that
signals its whole group wants all of it to act on the signal right away,
so a second copy rarely harms; losing a signal from the host is much
worse. A failed lookup also forwards on kernels without these ioctls,
which brings back the old behaviour.

### Alternatives considered for the monitor's check

- **Compare `/proc/<si_pid>/ns/pid` with the child's.** It works, but
  needs path lookups for each signal.
- **`pidfd_open(si_pid)` + `PIDFD_GET_PID_NAMESPACE`, then compare.**
  Once the pidfd is open, PID reuse can't fool the comparison, but the
  race before `pidfd_open` remains, and it costs two calls and an fd per
  signal.
- **`si_uid`.** It's translated through user namespaces, but the sandbox
  maps to the user's own UID, so it looks like any host process.
- **Tag the monitor's copies with `sigqueue()`, so the init could drop
  duplicates.** Ordinary signals merge, so the init couldn't pair the
  copies, and it can't interpret host PIDs anyway.
- **Give the sandbox its own process group.** Then `kill(0, …)` would
  never reach the monitor, and bug 1 would come back.

## Tests

- **`tests/test-tty.sh`** runs `tests/suspend_group` (built from
  `suspend_group.nim`), which suspends itself with `kill(0, SIGTSTP)` as
  vim does, and checks that the shell reports the job as stopped and
  that `fg` resumes it. Without the fix the shell never gets its prompt
  back, and the test fails at its timeout.
- **`tests/test-group-signal.sh`** counts the deliveries of a
  `kill -USR1 0`, 8 runs each, with the init, with `--no-init`, and as
  PID 1. Several runs are needed because duplicates can merge, so one
  run could pass by luck. The test fails on the code from before each
  of the two forwarding fixes, in the modes that version gets wrong.
- **`tests/test-signals.sh`** and **`tests/test-pid1.sh`** check that
  signals from outside are still forwarded.
- `make test` builds the test helpers, which `tests/run.sh` doesn't.

To watch what the monitor and the init actually receive, trace
`rt_sigtimedwait`, which shows each signal's `siginfo`:

    setsid -w strace -f -qq -e trace=kill,rt_sigtimedwait -e signal=none \
        ./agent-box -m tests/base.paths --workspace tests/workspace -- \
        bash -c 'trap : USR1; kill -USR1 0; sleep 0.5'
