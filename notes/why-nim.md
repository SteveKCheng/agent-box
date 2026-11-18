# Why is agent-box written in Nim?

Nim is off the beaten path for sure.  The following alternatives were considered:

- GNU Bash
  - Can't make system calls directly so could only continue wrapping `bwrap`
  - `bwrap` does not forward signals correctly so the Bash script would have to do so
  - But signal traps don't work when the wrapped program is running in the foreground
  - Putting `bwrap` in the background breaks terminal-using programs (PTYs)
- Python
  - Bad at making self-contained programs
  - Making system calls requires `ctypes`: not ergonomic and does not magically make the code safe
- Rust
  - Rust code can be the most efficient because it requires no garbage collection (tracing or reference-counting)
  - But agent-box does not need that kind of maximal efficiency — even the old shell-script implementation had been fast enough — at the expense of ergonomics
  - Single-file executables carry a 200KB library inside `libstd` for symbolic stack traces which cannot be disabled in stable versions of Rust.  200KB is double the size of `agent-box`'s executable in Nim!
  - Pointer manipulation is not memory-safe in Nim, but when binding to the needed system calls ourselves in Rust, `unsafe` code cannot be avoided either
- C# (.NET)
  - Can compile to AOT but the run-time is too heavy, e.g. concurrent tracing garbage collector
  - Can call out to `libc` through P/Invoke, but the rest of platform APIs either have a slight Windows bent, or abstract out platform-specific behaviors too much, which is not desirable and not ergonomic for a system tool
- Go
  - Probably the closest match to Nim amongst the candidates here, but is a more popular language
  - Go also uses tracing garbage collection like .NET
  - But also brings in a ‘green threads’ run-time.  As a consequence of ‘goroutines’ not being compatible with the conventional C ABI, Go-lang on Linux does not link to `libc` but executes system calls directly, as effectively completely statically-linked.  The author does not find this desirable.


What's good about Nim for this project:

- The executable compiles to about 100KB, only slightly larger than `bwrap` which is written in C. 
- Code looks like a Python script, which is what this project calls for
  - This project was originally a shell script after all
  - The code is easy to read and modify
- agent-box does not require intricate systems code where Rust is called for
  - Much of the work is parsing textual specifications of how the sandbox should be set up
  - And then translating them to a batch of Linux system calls
  - Afterwards, the target process is executed while agent-box only sticks around to forward signals

