--- `cosmic check [options] [path...]`: checks the format, the links and the types of the tree in the working
--- directory, and writes nothing in it but the build. In a tree it fails on all that `cosmic fix` would change or
--- refuse, and names each. The tree is found as `test` finds it.
---
--- What it does:
---
--- - It fails a Teal file that is not laid out, with the difference, and one that the formatter refuses.
--- - It builds the tree, and fails where the build refuses it, with the compiler's reasons.
--- - It fails a link in a comment or a Markdown file that names nothing, or more than one thing, and a plain code
---   span that `cosmic fix` would make a link.
--- - Of a tree, it prints about 8,000 bytes of what it found, the first of each kind. It counts the rest by code and
---   by file, and names the file that holds all of it.
---
--- A file outside a tree is checked alone, with no tree built. `cosmic check` checks its types, its layout and the
--- build's rules for how a function fails, not its links. This applies when all of these hold:
---
--- - no build of the working directory has passed
--- - each path is a Teal file that requires only `cosmic.*` modules
--- - no path is a test or `cmd/<name>/main.tl`
---
--- `--standalone` checks each file alone wherever it is, for its types and those rules only. It accepts what
--- `cosmic --standalone` runs and also refuses unused names.
---
--- `--trusted` runs no checks. It lists what the checker takes on trust in the named files and in each module they
--- require. These are C function declarations, with how many lines use each, and findings a marker holds in place
--- (`-- checked: any_use`, or `cast_refused` for a cast). The summary lists the declarations of Lua's own library,
--- which every file trusts. `--trusted` builds the tree first, as `uses` does. A module of declarations is listed in
--- whole when a file requires it with no recorded use of a member. This covers a file that takes only a type from the
--- module, and most of the standard library as seen by a tree other than cosmic's own.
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
