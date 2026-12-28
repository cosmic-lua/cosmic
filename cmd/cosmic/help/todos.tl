--- `cosmic todos [--overlay DIR] [[--oldest] [--json] | <command> ...]`: the TODOs of the tree, and
--- optionally a folder of JSON items beside them. `list [path | words...]`
--- shows every `TODO:` comment in the tree, as file:line, with the date and commit git blames its
--- first line on -- in a git repository only: elsewhere git is not
--- started, and each is listed with none -- indexed into its build.db so
--- only a file that moved is blamed again. A TODO is a comment on a line
--- of its own whose text opens with `TODO:`, and the lines that carry on
--- its paragraph: not one after code on its line. In Markdown a line
--- opening with `#`, `##` or `*` is read as such a comment, and a line of
--- prose or an HTML comment is none. A
--- comment that opens with a near miss (`TODO(tag):`, `FIXME:`, a `TODO`
--- with no colon, a `TODO:` after code) is not listed, and the summary counts those, naming
--- the spelling that is. An argument that names a path narrows it to that
--- path; the rest are words to search the TODOs' text for, best match
--- first, in FTS5's own syntax ("a phrase", OR, prefix*) when they
--- parse as that: `^perf` finds those whose text opens with `perf`, the tag
--- of a `TODO: perf: ...`, and `data:` searches for a word that also names
--- a path. Listing nothing is no failure, but a search that matches
--- nothing exits 1, unless an overlay is shown too; `list --oldest` puts the oldest first. With an overlay
--- (`--overlay DIR`, or `$TODO_DIR`; an empty value turns it off) `list`
--- also shows the items there (not with `--json`), one JSON file each for an idea, a
--- friction or a flaky test, and the other commands read and write them
--- (`add`, `search`, `show`, `done`, `promote` for a TODO ... : `cosmic
--- todos <command> --help`). `cosmic todos` alone is `cosmic todos list`,
--- and takes its `--oldest` and `--json` (a JSON object a line for each TODO).
--- The tree is found as `test` finds it.
--- @public

local Flags = require("cosmic.flags")
local TodoItems = require("internal.build.todo_items_cli")

local command: Flags.Command = {
  about = "list TODOs, or manage a folder of items",
  usage = "[--overlay DIR] [--oldest] [--json] | [--overlay DIR] <command> [words...]",
  examples = {
    { line = "", about = "list every TODO in the tree" },
    { line = "--overlay ideas list perf", about = "list TODOs and items about perf" },
    { line = "--overlay ideas show agent-sort-lines", about = "show one item in full" },
  },
  spec = {
    ["--overlay"] = {
      value = "dir",
      about = "a folder of JSON items to show and change beside the TODOs (default: $TODO_DIR; \"\" for none)",
    },
  },
  subcommands = TodoItems.commands,
}

return command
