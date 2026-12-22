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
---
--- A file outside a tree is checked alone, for its types and its layout
--- and not its links, and no tree is built: where no build of the working directory has
--- passed, and each path is a Teal file that requires only `cosmic.*`
--- modules and is no test and no `cmd/<name>/main.tl`.
---
--- `--standalone` checks each file alone wherever it is, for its types
--- only: it takes what `cosmic --standalone` runs, and refuses an unused
--- name too.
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
  },
  spec = {
    ["--changed"] = { about = "in cosmic's own tree, check the layout of only the paths named, which " ..
        "changed since the whole tree passed; what spans files still covers it all" },
    ["--standalone"] = { about = "check the types of each file alone, against the standard library, with no tree" },
  },
}

return command
