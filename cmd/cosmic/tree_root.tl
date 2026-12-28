--- Chooses which directory a tree verb runs in when started below the project's root. For example, `cosmic test` in
--- `greet/` of a project already built at its root runs at that root, not in a new tree of `greet/`'s own where
--- `require("greet")` finds nothing.
---
--- [`internal.build.project_root`] determines which root that is.
---
--- A word on a `test` or `todos` command line that names an existing path is taken as that path, resolved from where
--- the verb was started, not as a module name or search words.
---
--- `cosmic <file.tl>` (cmd.cosmic.dispatch's `run`) does not choose this way. Run in a subdirectory, it builds that
--- directory as a project, which makes that directory a root of its own.

local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local narrow = require("internal.build.narrow")
local project_root = require("internal.build.project_root")
local verb_list = require("cmd.cosmic.verb_list")

local record tree_root
  --- Where a verb was started and the tree it runs in instead.
  record Move
    --- The tree's root, absolute.
    root: string
    --- The command line, its path arguments read from where the verb
    --- was started and now relative to `root`.
    argv: {string}
  end

  --- What `move` decides.
  record Answer
    --- The move, or nil when the verb runs where it was started.
    move?: Move
    --- Why the command line is refused (`COSMIC_TREE` names no
    --- directory), or empty.
    refused: string
    --- Why a tree found was not used, or empty.
    note: string
  end
end

local paths <const> = verb_list.tree_paths

--- Returns `word` read from the directory `from`, unnormalized.
local function joined_to(from: string, word: string): string
  if word:sub(1, 1) == "/" then return word end
  return (if from == "/" then "" else from end) .. "/" .. word
end

--- Returns `word`, read from `from`, as a path relative to `root`, or absolute when the path is outside `root`.
local function from_root(word: string, from: string, root: string): string
  local absolute = narrow.lexical(joined_to(from, word))
  local relative, _ = Fs.relative(absolute, root)
  return relative or absolute
end

--- Returns `path` in a form that no command line reads as an option, with `./` before a leading `-`. For example,
--- `../--help` names a file that is `--help` from the root.
local function unread_as_option(path: string): string
  return if path:sub(1, 1) == "-" then "./" .. path else path end
end

--- Decides the tree a verb runs in and its rewritten command line, or leaves `move` nil when the verb runs where it
--- was started. `argv` is the command line, with the verb at slot 1. `options` is the verb's options, as
--- [`cmd.cosmic.cli`] lists them in `verbs`. `home` is the home directory where the climb ends, or nil for none.
--- `named` is `COSMIC_TREE` (the root, or `.` for the working directory), or nil.
function tree_root.move(argv: {string},
                        options: {string:boolean | Flags.Option}, home: string?,
                        named?: string): tree_root.Answer
  local verb = argv[1]
  if verb == nil then return { refused = "", note = "" } end
  local kind = paths[verb]
  if kind == nil then return { refused = "", note = "" } end
  local from, _ = Fs.absolute(".")
  if from == nil then return { refused = "", note = "" } end
  local found = project_root.of(from, home, named)
  local root = found.root
  if root == nil then return { refused = found.refused, note = found.note } end

  local rewrites: mut {integer: string} = {}
  local seen = 0
  local slot = 2
  local literal = false
  while argv[slot] ~= nil do
    local word = argv[slot]
    if not literal and word == "--" then
      literal = true
    elseif not literal and word:sub(1, 1) == "-" and word ~= "-" then
      local option = options[word]
      for _, entry in pairs(options) do
        if option == nil and entry is Flags.Option then
          for _, alias in ipairs(entry.aliases or {}) do
            if alias == word then option = entry end
          end
        end
      end
      if argv[1] == "todos" and word:sub(1, 10) == "--overlay=" and #word > 10 then
        -- The overlay folder is a path from where the command was run.
        rewrites[slot] = "--overlay=" .. unread_as_option(from_root(word:sub(11), from, root))
      elseif option is Flags.Option and option.value ~= nil and word:find("=", 1, true) == nil then
        slot = slot + 1
        if argv[1] == "todos" and word == "--overlay" and argv[slot] ~= nil and argv[slot] ~= "" then
          rewrites[slot] = unread_as_option(from_root(argv[slot], from, root))
        end
      end
    else
      seen = seen + 1
      local name = word
      if argv[1] == "test" then name = word:match("^(.-):[^:/]*$") or word end
      local takes = kind == "all" or (kind == "rest" and seen > 1)
      -- The first word of `todos` names its command, not a path. A line that names no command takes no word.
      if not takes and kind == "named" and not (argv[1] == "todos" and seen == 1) then
        local there_status, _ = Fs.status(name)
        local there = there_status ~= nil and there_status.exists
        takes = there == true
      end
      if takes then
        local rewritten = if literal then from_root(name, from, root) else unread_as_option(from_root(name, from, root)) end
        rewrites[slot] = rewritten .. word:sub(#name + 1)
      end
    end
    slot = slot + 1
  end
  local line: mut {string} = {}
  for at, word in ipairs(argv) do
    line[#line + 1] = rewrites[at] or word
  end
  return { move = { root = root, argv = line }, refused = "", note = "" }
end

return tree_root
