--- `cosmic fix [options] [path...]`: lays out every Teal source in the working directory as canonical text, in place.
--- Run it after editing, instead of formatting by hand. It finds the tree as `test` does.
---
--- What it does:
---
--- - It rewrites each Teal file from its parsed tree, then checks that a second rendering changes nothing further. It
---   refuses any file that fails this check.
--- - It builds the tree and fails with the compiler's reasons if the build fails.
--- - If the build refuses a file that you name, `cosmic fix` applies the checker's rewrites for errors that have one
---   fix, reports each one, and builds again. Examples by error code:
---     - `concat_type`: a number or boolean `x` in `..` becomes `tostring(x)`.
---     - `condition_type`: a `boolean?` condition `x` becomes `x == true`.
---     - `view_written`: the table written to is declared `mut`.
---     - `list_loop`: `for x in list do` becomes `for _, x in ipairs(list) do`.
---     - `and_ternary`: `c and x or y` becomes `if c then x else y end`.
---     - `mixed_operators`: parentheses show what binds first.
---     - `or_mix`: `a or x` in a condition becomes `a or x ~= nil`.
---     - `map_field`: `m.name` of a map becomes `m["name"]`.
---     - `nil_not_allowed`: `x` becomes `x!`, which raises when `x` is nil. Review these and check for nil where nil
---       can occur.
--- - If a file does not parse and every syntax error has a single spelling fix, it applies them (`!=` becomes `~=`,
---   and `T | nil` becomes `T?`) and reports each one.
--- - It puts parentheses around each `assert(...)` that the type checker says passes on more values than its place
---   can take. `(assert(...))` keeps only the first value.
--- - It fails on a link in a comment or Markdown file (`` [`x`] ``, `[text](target)` or `[text][label]`) that
---   resolves to nothing or to more than one target.
--- - It turns a plain `` `x` `` into a link if it names one top-level declaration in the same file, one file, or one
---   full symbol (`module.member`). In Markdown, it also appends the reference definitions GitHub needs to show the
---   link.
--- - For a tree, it prints about 8,000 bytes of findings, starting with the first of each kind. It counts the rest by
---   code and by file, and names the file that holds all of them.
---
--- `--rename Old=new` first renames a module's member, a field of a record a module declares, or a method of a class
--- (`Pot:open=lift`). It updates the declaration and every place that uses it: code through the module, an alias or a
--- typed value, a write to a field, a key of a table literal, and links. For an interface field, `--rename` also
--- renames the field in each type that lists the interface, but not in links to those types' own members. It refuses
--- a new name that such a type already has, and an old name that the type also has from another interface. The run
--- then lays out and builds the tree as usual, so any missed place in code fails the build at its line.
---
--- In cosmic's own tree, `--rename` changes no file that runs on the pinned release (`internal/ci/` and what
--- internal/ci/bootstrap-files.txt lists) unless that file declares the member, because that release has only the old
--- name. Instead, it lists each place there and exits 1. It changes no code block of a Markdown file. Instead, in
--- Markdown files that name the module or a type with the member, it lists each line of a Teal block that has `.Old`
--- or `:Old`. Search those files for other forms, such as a key of a table literal.
---
--- It writes only links and their definitions to a Markdown or Zig file. It never reflows or re-indents the file.
--- `cosmic check` is the dry run. It writes nothing and fails on what a run would change.
---
--- What it reads:
---
--- - It does not check, rewrite or link to a path that the tree's own .gitignore files ignore, or anything under a
---   `node_modules/`. The user's global excludes do not count. Where git cannot say (no git, no repository), it skips
---   only `node_modules/`.
--- - When you name a Teal file that the build does not read, or a directory containing it, the command type-checks
---   that file alone, as `cosmic --standalone` does. This covers files under `bin/`, in a hidden directory, or
---   outside the tree. cosmic's own tree is an exception.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "format source files and check the tree",
  usage = "[options] [path...]",
  examples = {
    { line = "tally.tl", about = "lay out a file and check the tree" },
    { line = "", about = "lay out and check the whole tree" },
    { line = "--rename Money.format=render", about = "rename a member where it is declared and used, then fix" },
  },
  spec = {
    ["--check"] = { moved = "`cosmic check` checks and writes nothing" },
    ["--changed"] = { about = "in cosmic's own tree, lay out only the paths named, which " ..
        "changed since the whole tree passed; what spans files still covers it all" },
    ["--rename"] = { value = "old=new", about = "first rename a module's member, a record's field or a class's " ..
        "method (Money.format=render) where it is declared and used; a place it does not see fails the build" },
  },
}

return command
