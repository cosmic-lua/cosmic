--- `cosmic --standalone <file.tl> [args...]`: runs one file against this
--- binary's own standard library, with no tree around it -- nothing
--- staged or built, no build directory written, and no staleness
--- check, so it runs the same whatever state the working directory
--- is in. The file may require `cosmic.*` modules only; it is
--- checked and compiled in memory (a clean compile is cached under
--- $XDG_CACHE_HOME/cosmic/standalone), then called as `run` calls
--- one -- its words in `...`, `arg` and the returned function's `argv` --
--- with a record's `main` field standing for a returned function. A run
--- lets a name the file never uses pass.
--- It prints the checker's refusals of a file that does not compile,
--- or, for one that requires a module of its project, that alone,
--- and exits 4, and 5 when it cannot read the file. `cosmic check
--- --standalone <file.tl>` checks the file and does not run it.
--- COSMIC_STANDALONE=1 makes `cosmic <file.tl>` run so.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run one file with no tree around it",
  usage = "<file.tl> [args]",
  examples = {
    { line = "script.tl", about = "run a file alone, against the standard library" },
  },
}

return command
