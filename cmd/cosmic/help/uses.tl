--- `cosmic uses [options] <symbol> [path...]`: every place that refers to a
--- symbol, as file:line -- only those under the paths, when given --
--- each link to it, in a comment or a Markdown file, marked `link`.
--- A place is a read or a call of a member, through its module, an
--- alias of it, or a value the checker gave its type; one through `any`,
--- a union or a value whose type failed is not seen. A member a record
--- takes from an interface is a use of the interface's, and of the
--- record's own too where the record declares it again. The code the
--- build writes for a call ([`Shape.record_of`]) reads at the call's
--- line. An assignment to a member and a key of a table literal are not
--- places.
--- The symbol may be a module: [`cosmic.fs`] finds each `require` of it
--- and each link to it, not the uses of its members. Its last name alone
--- (`fs`) finds those of every module that ends in it, and every member
--- called `fs`. A template
--- requires what the code it compiles to does, cosmic.html as a rule.
--- The symbol may be a file's path instead (doc/writing.md, or
--- doc/writing.md#heading for one heading), which only links name. It
--- builds the tree first, as `docs` does, and its summary says where it
--- reads the last build instead. With `--unused` it lists each exported
--- function no code outside its own file uses, tests left out, a
--- `main` too, and any whose doc has a line `@entry <who calls it>`
--- (called from outside the tree's typed code), each marked with where it
--- is used: `(used nowhere)` is dead code, which `cosmic check` refuses. With `--json` each line it
--- prints on standard output is one JSON object (`path`, `line`, and
--- the place's fields) rather than text; the summary stays on standard
--- error, and where nothing refers to the symbol it prints no line and
--- exits 1, as without it. The tree is found as
--- `test` finds it.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "list every place that refers to a symbol",
  usage = "[options] <symbol> [path...] | --unused [path...]",
  examples = {
    { line = "Fs.read", about = "list every place that refers to Fs.read" },
    { line = "cosmic.fs", about = "list every file that requires cosmic.fs and each link to it" },
    { line = "--unused", about = "list each exported function no other file uses, excluding tests and main" },
  },
  spec = {
    ["--unused"] = { about = "list each exported function that no code outside its own file uses, tests left " ..
        "out, with where it is used: what could be local or dropped" },
    ["--json"] = { about = "print one JSON object per place found (ndjson): path, line and what it refers to, or for " ..
        "--unused path, line, module, symbol, own_file and tests" },
  },
}

return command
