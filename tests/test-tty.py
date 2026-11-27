#!/usr/bin/env python3
"""Terminal tests: types into an interactive bash in a new pseudo-terminal,
as a user would, prints what appears on the terminal, and checks it.

Run: python3 -I test-tty.py"""
import os, pty, re, select, sys, time

here = os.path.dirname(os.path.abspath(__file__))
box = f"{here}/../agent-box --workspace {here}/workspace -m {here}/base.paths"

script = [
    # Ctrl-C reaches the command, which dies of it, as without a sandbox
    (f"{box} -- sleep 5; echo exit status $?\n", 1.0),
    ("\x03", 0.5),
    # Ctrl-Z stops the sandbox like any job; fg resumes it
    (f"{box} -- sh -c 'sleep 1; echo slept'\n", 0.5),
    ("\x1a", 0.5),
    ("jobs; ps -o stat=,args= -C sleep\n", 0.5),
    ("fg\n", 1.5),
    # Job control in a shell inside the sandbox
    (f"{box} -- bash --norc -i\n", 1.0),
    ("sleep 30 &\n", 0.3),
    ("jobs; kill %1; exit\n", 1.0),
    ("exit\n", 0.5),
]

pid, fd = pty.fork()
if pid == 0:
    os.environ["PS1"] = "$ "
    os.execvp("bash", ["bash", "--norc", "-i"])
out = b""
def drain(seconds):
    global out
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try: out += os.read(fd, 4096)
            except OSError: return
drain(0.5)
for text, wait in script:
    os.write(fd, text.encode())
    drain(wait)
os.waitpid(pid, 0)
transcript = out.decode(errors="replace").replace("\r", "")
sys.stdout.write(transcript + "\n")

checks = [
    ("Ctrl-C kills the command with SIGINT", r"^\^?C?exit status 130$"),
    ("Ctrl-Z stops the sandbox as a job", r"^\[1\]\+\s+Stopped\s+.*agent-box .*sleep 1; echo slept"),
    ("the command is stopped too", r"^T\s+sleep 1$"),
    ("fg resumes it", r"^slept$"),
    ("job control in a shell in the sandbox", r"^\[1\]\+\s+Running\s+sleep 30 &$"),
]
failures = 0
for desc, regex in checks:
    if re.search(regex, transcript, re.MULTILINE):
        print(f"ok   {desc}")
    else:
        print(f"FAIL {desc}\n       expected: a line matching /{regex}/")
        failures += 1
print()
print("all passed" if failures == 0 else f"{failures} failed")
sys.exit(1 if failures else 0)
