--- `cosmic --standalone <file.tl> [args...]`: runs one file against this binary's own standard library, with no tree
--- around it. Nothing is staged or built, no build directory is written, and no staleness check runs, so the working
--- directory's state does not affect it.
---
--- A folder that holds a `main.tl` stands for that file. The file may require `cosmic.*` modules only. It is checked and compiled in memory, and a clean compile is cached
--- under $XDG_CACHE_HOME/cosmic/standalone. It is then called the same way `run` calls a file, with its arguments in
--- `...`, `arg` and the returned function's `argv`. A returned record's `main` field stands for a returned function.
--- A run allows unused names.
---
--- If the file does not compile, it prints the checker's errors and exits 4. If the file requires a module of its
--- project, it prints only that error and exits 4. If it cannot read the file, it exits 5.
---
--- `cosmic check --standalone <file.tl>` checks the file without running it. COSMIC_STANDALONE=1 makes
--- `cosmic <file.tl>` run in standalone mode.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run one file with no tree around it",
  usage = "<file.tl|folder> [args]",
  examples = {
    { line = "script.tl", about = "run a file alone, against the standard library" },
  },
}

return command
