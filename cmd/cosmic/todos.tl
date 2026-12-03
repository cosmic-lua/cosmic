--- The `todos` verb's registration: the command line and listing are [`build.todos`]'s `run`, which its tests call.

local todos = require("build.todos")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- The slot of the command word in `argv` (`cosmic todos [--overlay DIR] <command> ...`): from it on, the
--- words are the command's own, so `cosmic todos promote --help` is `promote`'s help, which
--- [`build.todo_items_cli`] prints, rather than the verb's. nil for `list`, which the verb's help
--- describes, and for a line that names no command.
--- @param argv the command line, the verb first
local function command_slot(argv: {string}): integer?
  local slot = 2
  while argv[slot] ~= nil do
    local word = argv[slot]
    if word == "--overlay" then
      slot = slot + 2
    elseif word:sub(1, 10) == "--overlay=" then
      slot = slot + 1
    else
      if word == "list" or word:sub(1, 1) == "-" then return nil end
      return slot
    end
  end
  return nil
end

--- The `todos` verb as [`cmd/cosmic/verb_list.tl`] lists it.
verb.spec = {
  name = "todos",
  summarizes_failure = true,
  guide = "none: lists the tree's TODO comments for its maintainers, described by `cosmic help todos`",
  tests = { "cmd.cosmic.todos_test", "build.todos_git_test" },
  run = function(argv: {string}): integer return todos.run(argv) end,
  program_slot = command_slot,
  bare = false,
  reads = true,
  recheck_on_refusal = false,
  own_line = true,
  takes = "the files or directories to act on",
}

return verb
