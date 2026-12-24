--- `cosmic check [options] [path...]`: checks the format, the links and
--- the types of the tree in the working directory, and writes nothing in
--- it but the build. In a tree it fails on all that `cosmic fix` would
--- change or refuse, and names each. The tree is found as `test` finds it.
---
--- What it does:
---
--- - It fails a Teal file that is not laid out, with the difference, and
---   one that the formatter refuses.
--- - It builds the tree, and fails where the build refuses it, with the
---   compiler's reasons.
--- - It fails a link in a comment or a Markdown file that names nothing,
---   or more than one thing, and a plain code span that `cosmic fix`
---   would make a link.
--- - Of a tree, it prints about 8,000 bytes of what it found, the first of
---   each kind. It counts the rest by code and by file, and names the file that
---   holds all of it.
---
--- A file outside a tree is checked alone, for its types, its layout and
--- the build's rules for how a function fails, and not its links, and no
--- tree is built: where no build of the working directory has
--- passed, and each path is a Teal file that requires only `cosmic.*`
--- modules and is no test and no `cmd/<name>/main.tl`.
---
--- `--standalone` checks each file alone wherever it is, for its types
--- and those rules only: it takes what `cosmic --standalone` runs, and
--- refuses an unused name too.
---
--- `--trusted` checks nothing: it lists what the checker takes on trust in
--- the files named and in each module they require. These are the
--- declarations of C functions, with how many lines use each, and the
--- findings that a marker holds in place (`-- checked: any_use`),
--- `cast_refused` for a cast. The summary names the declarations of Lua's
--- own library, which every file trusts. It builds the tree first, as
--- `uses` does. A module of declarations is listed in whole where a file
--- that requires it has no use of a member recorded: one that takes only
--- a type from it, and most of the standard library as a tree that is
--- not cosmic's own sees it.
---
--- `cosmic help fix` says which files a tree's check reads.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "check format, links and types; write nothing",
  usage = "[options] [path...]",
  examples = {
    { line = "", about = "check the tree" },
    { line = "tally.tl", about = "check one file, in its tree where it has one" },
    { line = "--standalone script.tl", about = "check a file's types alone, with no tree" },
    { line = "--trusted tally.tl", about = "list what the check of a file takes on trust" },
  },
  spec = {
    ["--changed"] = { about = "in cosmic's own tree, check the layout of only the paths named, which " ..
        "changed since the whole tree passed; what spans files still covers it all" },
    ["--standalone"] = { about = "check the types of each file alone, against the standard library, with no tree" },
    ["--trusted"] = { about = "check nothing: list the declarations of C functions, the markers and the casts that the " ..
        "files, and all they require, rest on" },
  },
}

return command
