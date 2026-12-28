--- `cosmic uses [options] <symbol> [path...]`: lists every place that refers to a symbol as file:line. When paths are
--- given, only places under those paths are listed. Each link to the symbol in a comment or a Markdown file is marked
--- `link`.
---
--- A place is a read or call of a member through its module, an alias of the module, or a value the checker gave its
--- type. A reference through `any`, a union, or a value whose type failed is not seen. A member that a record takes
--- from an interface counts as a use of the interface's member, and of the record's own member where the record
--- declares it again. Code the build writes for a call ([`Shape.record_of`]) reads at the call's line. An assignment
--- to a member and a key of a table literal are not places.
---
--- The symbol may be a module: [`cosmic.fs`] finds each `require` of the module and each link to it, not uses of its
--- members. Its last name alone (`fs`) finds those for every module ending in `fs`, and every member called `fs`. A
--- template requires what its compiled code requires, usually cosmic.html. The symbol may be a file's path instead
--- (doc/writing.md, or doc/writing.md#heading for one heading), which only links refer to.
---
--- `cosmic uses` builds the tree first, as `docs` does, and its summary says when it reads the last build instead.
--- With `--unused`, it lists each exported function that no code outside its own file uses. A use by a test does not
--- count. The list leaves out the functions of tests, any `main`, and any function whose doc has a line
--- `@entry <who calls it>` (called from outside the tree's typed code). Each listed function is marked with where it
--- is used. `(used nowhere)` is dead code, which `cosmic check` refuses.
---
--- With `--json`, each line printed on standard output is one JSON object (`path`, `line`, and the place's fields)
--- instead of text. The summary stays on standard error. If nothing refers to the symbol, `cosmic uses` prints no
--- line and exits 1, with or without `--json`. The tree is found as `test` finds it.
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
