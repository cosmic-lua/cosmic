--- `cosmic repl [file]`: a prompt for Teal. Each entry is type checked against all that came before it, as if the
--- session were one file, and then runs; the values of an expression are printed.
---
--- - A `local` keeps its value and its type for the entries after it, and so does a type.
--- - A module of the standard library needs no `require`: `Json.encode({ 1 })` reads [`cosmic.json`]. A module of the
---   working directory is required by its name, as a file there requires it.
--- - An entry that is not whole (`for i = 1, 3 do`) goes on with the next line. An empty line that is typed gives it up;
---   one in a file or a paste does not.
--- - An entry the checker refuses does not run, and one that raises declares nothing, though what it stored in the names
---   before it stays. The session goes on.
--- - A name may be declared again, with another type, by an entry of its own: a function of an earlier entry keeps the old
---   one. A `<close>` belongs in a `do` block.
--- - `:names` lists what the session declared, `:help` says this, and `:quit` ends it, as the end of the input does.
---
--- `file` is a Teal file to begin with, one with no `return` at its end: what its top level declares is in scope at the
--- first prompt.
---
--- On a terminal the line is colored as it is typed, and so are the values. The arrows move in the line and bring back
--- the lines before it, and Ctrl-C gives an entry up. While an entry runs, Ctrl-C ends the session. Ctrl-Z does nothing at the prompt. `NO_COLOR=1` leaves the colors out.
---
--- The prompt is printed where the input is a terminal, or with `--prompt`. Without one, the entries are read
--- from a pipe and only the values are printed: `echo '1 + 1' | cosmic repl`.
---
--- It exits 0 at the end of the input, whatever its entries did. Exit 4 is a `file` the checker refused, 5 a file it
--- cannot read or that raised, or input it cannot read (a line over 1 MiB), 2 a command line it refused.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "a prompt for Teal, checked entry by entry",
  usage = "[--prompt] [file.tl]",
  spec = {
    ["--prompt"] = { about = "print the prompt, though the input is no terminal" },
  },
  examples = {
    { line = "", about = "a prompt with the standard library at hand" },
    { line = "setup.tl", about = "begin with what a file declares" },
  },
}

return command
