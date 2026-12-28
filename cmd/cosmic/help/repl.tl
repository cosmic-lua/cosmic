--- `cosmic repl [file]` starts a prompt for Teal. Each entry is type-checked against all earlier entries, as if the
--- session were one file, and then runs. For an expression, cosmic prints its values.
---
--- - A `local` keeps its value and its type for later entries, and so does a type.
--- - A standard library module needs no `require`: `Json.encode({ 1 })` reads [`cosmic.json`]. Require a module in
---   the working directory by its name, as a file there does.
--- - An incomplete entry (`for i = 1, 3 do`) continues on the next line. Typing an empty line cancels the entry. An
---   empty line in a file or a paste does not.
--- - An entry the checker refuses does not run. An entry that raises declares nothing, though what it stored in names
---   declared before it stays. The session continues.
--- - You can declare a name again with another type. A function written earlier keeps the old variable. Put `<close>`
---   in a `do` block.
--- - `:names` lists what the session declared, `:help` prints this summary, and `exit()`, `:quit` or the end of input
---   ends the session.
---
--- `file` is a Teal file to load first, with no `return` at its end. What its top level declares is in scope at the
--- first prompt.
---
--- On a terminal, cosmic colors the line as you type and colors the printed values. The arrow keys move through the
--- line and recall earlier lines. Ctrl-C cancels the current entry. While an entry runs, Ctrl-C ends the session.
--- Ctrl-Z does nothing at the prompt. `NO_COLOR=1` leaves the colors out.
---
--- Cosmic prints the prompt when standard input is a terminal, or with `--prompt`. Without a terminal or `--prompt`,
--- cosmic reads entries from a pipe and prints only the values: `echo '1 + 1' | cosmic repl`.
---
--- `cosmic repl` exits with:
---
--- - 0 at the end of input, whatever its entries did.
--- - 2 if it refuses the command line.
--- - 4 if the checker refuses `file`.
--- - 5 if `file` cannot be read or raises, or if cosmic cannot read input (a line over 1 MiB).
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "start a Teal prompt, checked entry by entry",
  usage = "[--prompt] [file.tl]",
  spec = {
    ["--prompt"] = { about = "print the prompt even when input is not a terminal" },
  },
  examples = {
    { line = "", about = "start a prompt with the standard library at hand" },
    { line = "setup.tl", about = "begin with what a file declares" },
  },
}

return command
