--- `cosmic profile [options] <dir|file|->...`: reads the profiles that `cosmic --profile <dir>` wrote and prints
--- where their time went. It only reads. It runs nothing and writes no file.
---
--- `cosmic --profile <dir> <file.tl|verb> ...` records a run. After `<dir>` comes any command line of `cosmic`: a
--- file or `-`, a verb, `-e`, or `--standalone`, with its words. The option makes `<dir>` and its parents. Each
--- cosmic process of the run writes a profile, `<dir>/<pid>.prof`, as it ends. The exit code is the command's.
---
--- For tests, use `cosmic test --profile <dir>`. It runs each test it selects. `cosmic --profile <dir> test` runs
--- only the tests that have no verdict yet, so it can record no test. A sandboxed test's profile is
--- `<dir>/<pid>-relayed-*.prof`.
---
--- For a program that `cosmic build` made, set `COSMIC_PROFILE=<dir>` in its environment. The parent of `<dir>` must
--- exist. If the program cannot make `<dir>` or write there, it records nothing and prints no error.
---
---     cosmic --profile prof hello.tl
---     cosmic test --profile prof cosmic/fs_test.tl
---     cosmic profile prof
---     cosmic profile --by line --top 10 prof
---     cosmic profile --folded prof > stacks.txt
---
--- A directory stands for all `.prof` files in it, and `-` is standard input. Each process writes one file, and the
--- report sums them:
---
--- - With no `--by`, the report prints process totals, spans, functions with the most own time, and functions with
---   the most stack time. The process totals include the largest peak resident set across all processes. Each span
---   appears under its enclosing span with its count, wall time, CPU time, and the largest Lua heap size as one
---   closed (counting buffers and external strings). Each module a process loads is also a `[require:<module>]` span,
---   which this view leaves out.
--- - `--by function` prints functions by their own time: the innermost frame of each sample, including C functions.
--- - `--by stack` counts each function once per sample whose stack holds it, so recursion is not counted twice.
--- - `--by line` prints the innermost Lua lines.
--- - `--by span` prints only the spans, including module loads.
--- - `--by require` prints the loaded modules by the wall time each took, including what it required.
--- - `--by process` prints each process: its id, parent, CPU time, sampled time, peak resident set, and command line.
--- - `--top N` sets how many rows each list has (default 25).
--- - `--process PID` reads the profile of that process alone. A sandboxed process uses its sandbox pid, so every
---   sandboxed test worker is pid 2. Its command line tells it apart.
--- - `--per-process` adds a row under each span for each process that closed one, ordered by most CPU time first.
---   Each row shows the count, wall time, CPU time, file, and command, showing which workers in a fanned run spent a
---   phase's time.
--- - `--against OLD` compares spans against an older run's profiles (a directory, a file, or `-`). It prints each
---   span's wall and CPU time then, now, and the change. It works with `--by span` or no `--by`, and cannot be used
---   with `--per-process`. `--process` selects a process from the newer run only.
--- - `--folded` prints each stack and its microseconds on one line (`a;b;c 1234`), spans first, for a flame graph
---   tool.
---
--- Any file in a directory that is not a profile is skipped and reported.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "print where the time of a profiled run went",
  usage = "[options] <dir|file|->...",
  examples = {
    { line = "prof", about = "print the report for every profile in prof/" },
    { line = "--by line --top 10 prof", about = "print the ten lines with the most time" },
    { line = "--folded prof", about = "print folded stacks for a flame graph" },
    { line = "--against old-prof prof", about = "compare each span's time with an older run" },
  },
  spec = {
    ["--by"] = { value = "kind", about = "print one list: functions by own time, stacks, lines, spans, processes or modules loaded",
      choices = { "function", "stack", "line", "span", "process", "require" } },
    ["--top"] = { value = "n", about = "limit the rows in each list", integer = { min = 1, max = 100000 }, default = "25" },
    ["--process"] = { value = "pid", about = "read the profile of this process alone", integer = { min = 1 } },
    ["--folded"] = { about = "print each stack and its microseconds, for a flame graph tool" },
    ["--per-process"] = { about = "show a row under each span for each process that closed it" },
    ["--against"] = { value = "dir", about = "compare each span's time with an older run's profiles" },
  },
}

return command
