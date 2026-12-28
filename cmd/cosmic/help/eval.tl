--- `cosmic -e '<chunk>' [args...]`: runs the chunk as the body of a Teal file against this binary's own standard
--- library, with no tree around it. Nothing is staged or built, no build directory is written, and no staleness check
--- runs.
---
--- Checking and modules:
---
--- - The chunk is Teal, not Lua (`cosmic -e 'print(1 + "x")'` is refused).
--- - The checker checks it as strictly as a file run with `--standalone`, except that unused names and `c and x or y`
---   (which a file is refused for) are allowed.
--- - A chunk the checker refuses does not run. Its messages are printed and it exits 4, as a file that does not
---   compile does.
--- - No module is bound for the chunk. It loads the standard library by literal name (`require("cosmic.json")`), and
---   the tool's own modules the same way, except for its raw tables and loaders, which it keeps to itself.
--- - It loads a module from the working directory's tree as a file at the tree's root does: `require("util")` reads
---   `util.tl` (or `util/init.tl`). Each such module it reaches is checked with the chunk.
---
--- Arguments and return value:
---
--- - The words after the chunk are its `...` (each a `string?`) and `arg` as in a file run, with `arg[0]` set to `-e`
---   (`stdin` for `cosmic -`).
--- - It prints only what the chunk prints.
--- - Its return value sets the exit code, as in a built program:
---   - Nothing exits 0.
---   - A whole number from 0 to 255, or text naming one, exits with that number.
---   - A table (or Json.null) is printed as JSON and exits 0, or exits 5 if it cannot be written.
---   - Anything else prints an error and exits 2.
---
--- `cosmic - [args...]` runs a chunk from standard input the same way, named `stdin` in messages:
--- `echo 'print(1)' | cosmic -`. If standard input is a terminal, it refuses and exits 5.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run a chunk of Teal, checked",
  usage = "'<chunk>' [args]",
  examples = {
    { line = "'print(1 + 2)'", about = "run a line of Teal" },
    { line = "'print(...)' a b", about = "pass arguments to it" },
    { line = "'return { n = 1 }'", about = "print what it returns as JSON" },
  },
}

return command
