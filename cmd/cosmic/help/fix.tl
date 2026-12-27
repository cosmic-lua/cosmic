--- `cosmic fix [options] [path...]`: lays out every Teal source in the
--- working directory as canonical text, in place. Run it after editing,
--- instead of formatting by hand. The tree is found as `test` finds it.
---
--- What it does:
---
--- - It rewrites each Teal file from its parsed tree, then checks that a
---   second rendering would change nothing further. It refuses a file
---   that fails this check.
--- - It builds the tree, and fails where the build refuses it, with the
---   compiler's reasons.
--- - Where the build refuses a file it is named, it writes the checker's
---   rewrites of the errors that have one fix, tells each one, and builds
---   again. By the code of the error, among others:
---     - `concat_type`: a number or boolean `x` in `..` becomes `tostring(x)`.
---     - `condition_type`: a `boolean?` condition `x` becomes `x == true`.
---     - `view_written`: the table written to is declared `mut`.
---     - `list_loop`: `for x in list do` becomes
---       `for _, x in ipairs(list) do`.
---     - `and_ternary`: `c and x or y` becomes `if c then x else y end`.
---     - `mixed_operators`: parentheses show what binds first.
---     - `or_mix`: `a or x` in a condition becomes `a or x ~= nil`.
---     - `map_field`: `m.name` of a map becomes `m["name"]`.
---     - `nil_not_allowed`: `x` becomes `x!`, which raises where `x` is
---       nil. Read these: write a test for nil where nil can come.
--- - Where a file does not parse, and each of its syntax errors has one
---   fix that only respells the text, it writes them:
---   `!=` becomes `~=`, and `T | nil` becomes `T?`. It tells each one.
--- - It puts parentheses around each `assert(...)` that the type checker
---   says passes on more values than its place can take.
---   `(assert(...))` keeps only the first value.
--- - It fails a link in a comment or a Markdown file (`` [`x`] ``,
---   `[text](target)` or `[text][label]`) that names nothing, or more
---   than one thing.
--- - It makes a link of a plain `` `x` `` that names one top-level
---   declaration of its own file, one file, or, written in full
---   (`module.member`), one symbol. In Markdown it also writes, at the
---   file's end, the definitions GitHub needs to show the link.
--- - Of a tree, it prints about 8,000 bytes of what it found, the first of
---   each kind. It counts the rest by code and by file, and names the file that
---   holds all of it.
---
--- `--rename Old=new` first renames a module's member, a field of a
--- record a module declares, or a method of a class (`Pot:open=lift`),
--- where it is declared and at each place that names it: code through
--- the module, an alias or a typed value, a write to a field, a key of
--- a table literal, and links. A field of an interface is renamed in
--- each type that lists the interface too, but not in links to those
--- types' own members. It refuses a new name that such a type has, and
--- an old one that it has from another interface too. The run then lays
--- out and builds the tree as ever, so a place it missed in code fails
--- the build at its line. In cosmic's own tree it changes no file that
--- runs on the pinned release (`internal/ci/` and what internal/ci/bootstrap-files.txt
--- lists) unless one declares the member, since that release has only
--- the old name: it names each place there and exits 1. It changes no
--- code block of a Markdown file: it names each line of a Teal one that
--- has `.Old` or `:Old`, in the files that name the module or a type
--- that has the member. Search those for its other forms, such as a key
--- of a table literal.
---
--- Links and their definitions are all that it writes to a Markdown or
--- Zig file: it never reflows or re-indents one. `cosmic check` is the
--- dry run: it writes nothing and fails on what a run would change.
---
--- What it reads:
---
--- - A path that the tree's own .gitignore files ignore, and anything
---   under a `node_modules/`, is not checked, rewritten or linked to. The
---   user's global excludes do not count. Where git cannot say (no git,
---   no repository), only `node_modules/` is left alone.
--- - A Teal file that the build does not read (under `bin/` or a hidden
---   directory, or outside the tree), named or under a named directory,
---   is type-checked alone, as `cosmic --standalone` checks a file.
---   cosmic's own tree is an exception.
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
