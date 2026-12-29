--- `cosmic compile [--errors] [--root dir] [-o dir] file.tl...` compiles each `.tl` file to Lua source, one output
--- per file. It uses this binary's own checker for the tree's Lua, in the same way it writes the tree's own modules.
--- It reads only the named files and the `cosmic.*` modules the binary carries, never the surrounding tree, so any
--- release runs it in any directory. The output is raw Lua, with no wrapper and nothing joining files.
---
--- A single file writes its Lua to standard output. Multiple files require `-o dir`, which writes `<name>.lua` for
--- each. Two files with the same name are refused. Compile them in separate runs. Each file is checked as the module
--- named by its path under `--root` (by default, the working directory), such as [`lang/flow.tl`] as [`lang.flow`]. A
--- path outside the root is refused. A `require` of another named file uses its source. `-` compiles standard input
--- as the module `stdin` at the root (`stdin.tl` in messages, `stdin.lua` under `-o`). A `.d.tl` file is skipped with
--- a note, and still types a `require` of it.
---
--- Type errors are reported, and the Lua is still written. Standard error shows an error count per file, and
--- `--errors` prints each error as `file:line:column: message`. Only a syntax error stops output. Each syntax error
--- is printed as `file:line:column: message`, no file is written, and the command exits 4.
---
--- Any `cosmic.*` module not supplied by a named file comes from the binary itself. If you name a `.d.tl` file, the
--- globals are those declared by the `.d.tl` files. If you name none, each file is checked as `cosmic --standalone`
--- checks it, using the binary's own globals and the standalone project refusals (`package`, `_G`). All of these are
--- listed and counted as type errors, and none stops Lua output. After a non-zero exit, do not use the `-o`
--- directory. It may still hold files from an earlier run.
---
--- `--pack` compiles whole programs in advance, so that their first run is fast. Each file is a program: it is compiled with
--- the modules that it requires as `cosmic <file.tl>` does, and an error exits 4. All go to one file. A run of
--- `cosmic <file.tl>` with `COSMIC_COMPILED` set to the path of that file takes the compiled programs from it, without another
--- check, so name only a file that you trust. Only the same cosmic can use the file. Another one compiles the programs itself,
--- with a warning. If a program or a module of it changed, cosmic compiles that too.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "compile Teal to Lua, even with type errors",
  usage = "[options] <file.tl|->...",
  examples = {
    { line = "file.tl", about = "print the Lua a Teal file compiles to" },
    { line = "-o out a.tl b.tl", about = "write out/a.lua and out/b.lua" },
    { line = "--pack programs app/main.tl", about = "write the program, compiled, to the file programs" },
  },
  spec = {
    ["-o"] = { value = "dir", about = "write <name>.lua for each file in this directory" },
    ["--pack"] = { value = "file", about = "write whole programs to this file, which COSMIC_COMPILED names for a run", dash = "output" },
    ["--errors"] = { about = "list each type error and refusal, not only the count" },
    ["--root"] = { value = "dir", about = "resolve module names relative to this directory (default: here)" },
  },
}

return command
