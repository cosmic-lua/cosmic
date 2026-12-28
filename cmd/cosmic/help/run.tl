--- `cosmic <file.tl> [args...]` builds the file's tree into the tree's build directory, then runs the file. The tree
--- is the working directory when the file is under it, so a file of a project reaches the rest of the project.
--- Otherwise, and in `/`, the tree is the file's own directory. `cosmic -` runs Teal from standard input, as
--- `cosmic -e` runs a chunk.
---
--- A folder that holds a `main.tl` runs that file: `cosmic cmd/tally words.txt` is
--- `cosmic cmd/tally/main.tl words.txt`, and `cosmic build cmd/tally` builds the same program. If a folder has the
--- name of a verb, the verb runs, and `cosmic ./<folder>` runs the folder.
---
--- Running the file loads it as a module. If the file returns a function, cosmic calls that function with the words
--- after the file's path (`argv[1]` on, with the file's own path in `argv[0]`). Cosmic exits with the status the
--- function returns:
---
--- - nothing: 0;
--- - a whole number from 0 to 255, or text that holds one: that number;
--- - anything else: an error, and exit 2.
---
--- An uncaught error exits 1. Cosmic prints its message, then the line of the program that raised it, if one did.
---
--- The file's top level receives the same words in `...` (each a `string?`) and in the global `arg`. A module the
--- file requires receives its own name in `...`, as `require` gives it. The main module of a program built with
--- `cosmic build` also receives its words in `...`, and has no `arg`. In both, the returned function takes the words
--- too. Every word after the file belongs to the file, including "--". No option of cosmic comes after the file.
--- [`Flags.parse`] from `argv[1]` reads "--" as the end of the options, so `cosmic f.tl -- --help` gives the file the
--- word "--help" and no option.
---
---     return function(argv: {string}): integer
---       print("from " .. argv[1] .. " to " .. argv[2])
---       return 0
---     end
---
--- A file that requires only `cosmic.*` modules, each by a literal name, needs no tree. It runs as
--- `cosmic --standalone` does: cosmic builds no tree and writes nothing except the compile cache. A program's
--- `cmd/<name>/main.tl`, a `_test.tl` file, and a file in cosmic's own checkout build the tree whatever they require.
--- COSMIC_STANDALONE=0 makes any file build the tree.
---
--- A file in the tree that fails to parse or type-check stops the run only if the entry file requires it, directly or
--- through another module. Cosmic skips an unrequired broken file with a warning that names the file and the reason,
--- and runs the entry file. A whole-tree check (a global, a cycle of imports) stops every run. `cosmic test` and
--- `cosmic fix` build the whole tree and refuse a broken file anywhere.
---
--- A tree's build directory is outside the tree and belongs to this user: `$XDG_CACHE_HOME/cosmic/trees/<key>`
--- (`~/.cache/cosmic/trees/<key>`), where `<key>` is the SHA-256 of the tree's canonical path. When COSMIC_BUILD_HOME
--- is set, it replaces that base, so the build directory is `$COSMIC_BUILD_HOME/<key>`. A path that is not absolute
--- is an error. So a tree that this user cannot write, such as another user's checkout, builds like any other.
---
--- With COSMIC_STANDALONE=1, cosmic runs the file as `--standalone`
--- does: it builds nothing and writes no build directory. A program that
--- `cosmic sandbox` runs has COSMIC_STANDALONE=1 unless
--- `--set-env` says otherwise.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "build the tree around a file and run it",
  usage = "<file.tl|folder|-> [args]",
  examples = {
    { line = "hello.tl", about = "build the tree around hello.tl and run it" },
    { line = "cmd/tally words.txt", about = "run a program from its source with arguments" },
  },
}

return command
