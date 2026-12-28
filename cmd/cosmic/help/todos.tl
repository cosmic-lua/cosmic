--- `cosmic todos [--overlay DIR] [[--oldest] [--json] | <command> ...]`: the TODOs of the tree, and optionally a
--- folder of JSON items beside them. `list [path | words...]` lists every `TODO:` comment in the tree as file:line,
--- with the date and commit that git blames its first line on. In a git repository, results are indexed in build.db
--- so only a changed file is blamed again. Outside a git repository, git is not started and each TODO is listed with
--- no date or commit.
---
--- A TODO is a comment on its own line whose text starts with `TODO:`, plus the lines that continue its paragraph. A
--- comment after code on the same line is not a TODO. In Markdown, a line starting with `#`, `##` or `*` counts as
--- such a comment, while a line of prose or an HTML comment does not. A comment starting with a near miss
--- (`TODO(tag):`, `FIXME:`, a `TODO` with no colon, or a `TODO:` after code) is not listed. The summary counts those
--- and shows the spelling that is listed.
---
--- An argument that names a path narrows the list to that path. The remaining arguments search the TODOs' text, best
--- match first, using FTS5 syntax ("a phrase", OR, prefix*) when they parse as FTS5. `^perf` finds TODOs whose text
--- starts with `perf`, the tag of a `TODO: perf: ...`, and `data:` searches for a word that also names a path.
--- Listing no TODOs is not a failure, but a search that matches nothing exits 1 unless an overlay is shown too.
--- `list --oldest` puts the oldest first.
---
--- With an overlay (`--overlay DIR`, or `$TODO_DIR`; an empty value turns it off), `list` also shows the items in
--- that folder (not with `--json`). Each item is a JSON file for an idea, a friction or a flaky test. The other
--- commands (`add`, `search`, `show`, `done`, `promote` for a TODO) read and write those items. Run
--- `cosmic todos <command> --help` for each command. `cosmic todos` alone runs `cosmic todos list` and takes its
--- `--oldest` and `--json` options (`--json` prints one JSON object per line for each TODO). The tree is found as
--- `test` finds it.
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
