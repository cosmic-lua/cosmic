--- The `todos` verb: its command line, and the listing of what [`internal.build.todos`] indexes and blames. The other
--- commands (`items`, `add`, `search`, ...) are [`internal.build.todo_items_cli`]'s.

local Clock = require("cosmic.clock")
local Code = require("internal.build.todo_code")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Items = require("internal.build.todo_items_cli").run
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Verb = require("cmd.cosmic.help.todos")
local bare = require("internal.build.bare")
local clock = require("internal.build.clock")
local logger = require("internal.build.logger")
local narrow = require("internal.build.narrow")
local plural = require("internal.build.plural")
local reboot = require("internal.build.reboot")
local todos = require("internal.build.todos")
local todo_scan = require("internal.build.todo_scan")
local verb_spec = require("cmd.cosmic.verb_spec")
local TerminalText = require("internal.build.terminal_text")
local log = logger.log

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  run: function(argv: {string}, at?: string, seen?: reboot.Seen): integer
end

--- Whether `miss` is one `todos` names: not a bare `TODO` in Markdown ([`internal.build.todos`] reads them).
local function shown_miss(miss: todos.Miss): boolean
  return miss.spelling ~= "TODO" or miss.file:match("%.md$") == nil
end

--- What `todos` says of the near misses under `paths`, a line for each kind:
--- how many open with it, where the first is, and the spelling it is
--- indexed under. None where there are none.
local function misses_said(misses: {todos.Miss}, paths: {string}): {string}
  local kinds: {string} = { "tag", "bare", "fixme", "after" }
  local counted: mut {string:integer} = {}
  local first: mut {string:todos.Miss} = {}
  local alike: mut {string:boolean} = {}
  for _, miss in ipairs(misses) do
    if narrow.holds(paths, miss.file) and shown_miss(miss) then
      local kind = if miss.spelling:sub(1, 5) == "TODO(" then "tag"
        elseif miss.spelling == "TODO" then "bare"
        elseif miss.spelling == todo_scan.AFTER_CODE then "after" else "fixme" end
      counted[kind] = (counted[kind] or 0) + 1
      local earlier = first[kind]
      if earlier == nil then
        first[kind] = miss
        alike[kind] = true
      elseif earlier.spelling ~= miss.spelling then
        alike[kind] = false
      end
    end
  end
  local lines: mut {string} = {}
  for _, kind in ipairs(kinds) do
    local count, miss = counted[kind], first[kind]
    if count ~= nil and miss ~= nil then
      local where = miss.file .. ":" .. tostring(miss.line)
      local shown = "`" .. miss.spelling .. "`"
      local spelled = "`TODO: ...`"
      if kind == "tag" then
        local tag = miss.spelling:match("^TODO%(([^)]*)%)") or ""
        if alike[kind] ~= true then tag = "<tag>" end
        spelled = "`TODO: " .. (if tag ~= "" then tag .. ": " else "" end) .. "...`"
      elseif kind == "bare" then
        shown = "`TODO` with no colon"
      elseif kind == "after" then
        shown = "`TODO:` after code"
        spelled = "the TODO on a line of its own"
      end
      local opening = if count == 1 then plural.count(count, "comment") .. " opens with " .. shown .. " and is not indexed (" ..
          where .. ")"
        else plural.count(count, "comment") .. " open with " .. shown .. (if alike[kind] == true then "" else " or the like" end) ..
          " and are not indexed (" .. where .. " and " .. tostring(count - 1) .. " more)" end
      lines[#lines + 1] = opening .. ": write " .. spelled
    end
  end
  return lines
end

--- The TODOs of `all` as sources for [`Code.rows`]. Where several in a file
--- read alike, each is given the line after it, which tells them apart: the file is
--- read under `root` for that.
local function sources_of(root: string, all: {todos.Todo}): {Code.Source}
  local total: mut {string: integer} = {}
  for _, each in ipairs(all) do
    local key = Code.key(each.file, each.text)
    total[key] = (total[key] or 0) + 1
  end
  local spans: mut {string: mut {todos.Todo}} = {}
  for _, each in ipairs(all) do
    if (total[Code.key(each.file, each.text)] or 1) > 1 then
      if spans[each.file] == nil then spans[each.file] = {} end
      table.insert(assert(spans[each.file], "just made"), each)
    end
  end
  local after_of: mut {string: string} = {}
  for file, those in pairs(spans) do
    local text, _ = Fs.read(root .. "/" .. file)
    if text ~= nil then
      local lines: mut {string} = {}
      for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line
      end
      local inside: mut {integer: boolean} = {}
      for _, each in ipairs(all) do
        if each.file == file then
          for at = each.line, each.last do
            inside[at] = true
          end
        end
      end
      for _, each in ipairs(those) do
        local at = each.last + 1
        while at <= #lines and (inside[at] == true or assert(lines[at]):match("^%s*$") ~= nil) do
          at = at + 1
        end
        after_of[each.file .. ":" .. tostring(each.line)] = lines[at] or ""
      end
    end
  end
  local found: mut {Code.Source} = {}
  for _, each in ipairs(all) do
    local date, commit = "", ""
    if each.commit ~= "" then
      -- A line blamed on a shallow history's edge has no date known.
      if not each.boundary then date = todos.date(each.author_time) end
      commit = (if each.boundary then "^" else "" end) .. each.commit:sub(1, 8)
    end
    found[#found + 1] = { path = each.file, line = each.line, last = each.last, text = each.text, date = date, commit = commit,
      after = after_of[each.file .. ":" .. tostring(each.line)] }
  end
  return found
end

--- `todo` as a line of JSON: `path`, `line`, `last` (the comment's last line) and `text`, and the `date` and `commit`
--- git blames, left out where git has none or a shallow history hides them.
local function json_line(todo: todos.Todo): string
  local row: mut {string: Json.Value} = { path = String.as_utf8(todo.file), line = todo.line, last = todo.last,
    text = String.as_utf8(todo.text) }
  if todo.commit ~= "" and not todo.boundary then
    row["commit"], row["date"] = todo.commit, todos.date(todo.author_time)
  end
  return Json.encode(row)!
end

--- The overlay folder `argv` names (`--overlay DIR` or `--overlay=DIR`, anywhere), or else `$TODO_DIR`,
--- and `argv` without it. An empty `--overlay ""` or `$TODO_DIR` turns the overlay off.
--- @param argv the command line
--- @return the folder ("" for none), or nil where nothing names one
--- @return the command line with the option taken out
local function overlay_of(argv: {string}): string?, {string}
  local kept: mut {string} = {}
  local folder: string? = nil
  local slot = 1
  while argv[slot] ~= nil do
    local word = argv[slot]
    if word == "--overlay" and argv[slot + 1] ~= nil then
      folder = argv[slot + 1]
      slot = slot + 1
    elseif word:sub(1, 10) == "--overlay=" then
      folder = word:sub(11)
    else
      kept[#kept + 1] = word
    end
    slot = slot + 1
  end
  if folder == nil then folder = Env.get("TODO_DIR") end
  return folder, kept
end

--- `cosmic todos [list] [--oldest] [path...]`: stages the tree as a build
--- does, which indexes its TODOs, blames the ones not yet blamed, and
--- lists them one per line, in file order or, with `--oldest`, oldest
--- commit first, then its summary on stderr. Where another run holds
--- the working database's write lock, or the check of the tool went on
--- unchecked ([`reboot.unchecked`]), it lists what is committed there
--- (`read`), staging nothing and waiting for none.
--- @param argv the command line, re-entered if this binary embeds a
---   stale copy of [`cmd.cosmic.todos`] itself -- see [`internal.build.reboot.stale_exit`]
--- @param at the tree, the working directory by default
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
function verb.run(argv: {string}, at?: string, seen?: reboot.Seen): integer
  local started = Clock.monotonic_ns()
  local found_root, root_trouble = Fs.absolute(at or ".")
  if found_root == nil then
    log:complain("todos: " .. tostring(root_trouble))
    return 5
  end
  local root: string = found_root
  local overlay, rest = overlay_of(argv)
  local list_first = 3
  local command = rest[2]
  local refuse = Flags.refuser(Verb, "cosmic todos", function(line: string)
    log:complain("todos: " .. line)
  end)
  if command == nil or command:sub(1, 1) == "-" then
    -- A line that names no command is `list`'s, with its options alone: a word there may be a mistyped command.
    command, list_first = "list", 2
  end
  if command ~= "list" then
    local given: mut {string} = { command }
    if overlay ~= nil and command ~= "areas" and command ~= "help" and command ~= "docs" then -- "" turns the overlay off, even against $TODO_DIR
      given[#given + 1] = "--overlay"
      given[#given + 1] = overlay
    end
    for index = 3, #rest do
      given[#given + 1] = rest[index]
    end
    return Items(given, function(): ({Code.Row}) | (nil, string)
      local indexed, exit = todos.index(root, "", seen)
      if indexed == nil then
        return nil, "reading the tree's TODOs failed (exit " .. tostring(exit) .. ")"
      end
      return Code.rows(sources_of(root, indexed.all))
    end, root)
  end
  -- TODO: list TODOs when only the core is stale, since nothing here
  -- runs it: after a C edit internal.build.reboot's guard boots before any verb
  -- goes on (or refuses, under COSMIC_AUTO_BOOT=0). A read-only verb
  -- could go on once the Teal side is fresh, which internal.build.reboot's
  -- state_of would have to tell apart from both.
  local code = reboot.stale_exit(argv, true, root, seen)
  if code ~= nil then
    return code
  end
  local listing: mut {string} = { rest[1] or "todos" }
  for index = list_first, #rest do
    listing[#listing + 1] = rest[index]!
  end
  local parsed, parse_trouble = Flags.parse(listing, 2, assert(assert(Verb.subcommands)["list"]).spec or {})
  if parsed == nil then return refuse(parse_trouble, "list") end
  if list_first == 2 and parsed.words[1] ~= nil then
    return refuse("name the command first, as in `cosmic todos list <path>`, not " .. parsed.words[1])
  end
  local oldest = parsed.set["--oldest"] == true
  local as_json = parsed.set["--json"] == true
  local arguments = todos.arguments(root, parsed.words)
  local paths, words = arguments.paths, arguments.words
  local query = table.concat(words, " ")

  local indexed, exit = todos.index(root, query, seen)
  if indexed == nil then
    return exit
  end
  local all, blamed, misses, ranks = indexed.all, indexed.blamed, indexed.misses, indexed.ranks

  local listed: mut {todos.Todo} = {}
  for _, todo in ipairs(all) do
    if narrow.holds(paths, todo.file) and (ranks == nil or ranks[todo.id] ~= nil) then
      listed[#listed + 1] = todo
    end
  end
  if ranks ~= nil and not oldest then
    -- Best match first; a TODO in several files with the same bytes
    -- shares one rank, so those keep file order among themselves.
    local order = ranks
    table.sort(listed, function(a: todos.Todo, b: todos.Todo): boolean
      if a.id ~= b.id then
        return assert(order[a.id], "a listed TODO was ranked") < assert(order[b.id], "a listed TODO was ranked")
      end
      return a.file < b.file
    end)
  end
  -- What the listing may lack: a comment spelled so it is not indexed, and a word read as a path that holds none.
  local notes: mut {string} = {}
  for _, said in ipairs(misses_said(misses, paths)) do
    notes[#notes + 1] = said
  end
  if #listed == 0 then
    for _, word in ipairs(arguments.named) do
      if word:match("^[%w_]+$") ~= nil then
        notes[#notes + 1] = "'" .. word .. "' was read as a path, which holds no TODO: to search the TODOs for the word, " ..
          "write `" .. word .. ":`, or `^" .. word .. "` for those that open with it"
      end
    end
  end
  local noted = ""
  for _, note in ipairs(notes) do
    noted = noted .. "; " .. note
  end
  local undated = 0
  for _, todo in ipairs(listed) do
    if todo.boundary then undated = undated + 1 end
  end
  if undated > 0 then
    noted = noted .. "; " .. plural.count(undated, "TODO") .. " blamed on a shallow clone's edge (^) have no known date: " ..
      "`git fetch --unshallow` dates them"
  end
  if ranks ~= nil and #listed == 0 and (as_json or not (overlay ~= nil and overlay ~= "" and #paths == 0)) then
    local _, _ = logger.summary("todos", "no TODO matches '" .. query .. "', " ..
        clock.took(started) .. noted)
    return 1
  end
  if oldest then
    -- Unblamed rows last: a TODO not committed yet is the newest there is.
    table.sort(listed, function(a: todos.Todo, b: todos.Todo): boolean
      local a_known, b_known = a.commit ~= "" and not a.boundary, b.commit ~= "" and not b.boundary
      if a_known ~= b_known then
        return a_known
      end
      if a.author_time ~= b.author_time then
        return a.author_time < b.author_time
      end
      if a.file ~= b.file then
        return a.file < b.file
      end
      return a.line < b.line
    end)
  end
  local files: mut {string:boolean} = {}
  local file_count = 0
  for _, todo in ipairs(listed) do
    local said, why = log:say(if as_json then json_line(todo) else TerminalText.lines(todos.render(todo)) end)
    if not said then
      log:complain("todos: " .. bare.lost(why))
      return bare.undone
    end
    if files[todo.file] ~= true then
      files[todo.file] = true
      file_count = file_count + 1
    end
  end
  local _, _ = logger.summary("todos", plural.count(#listed, "todo") .. " in " .. plural.count(file_count, "file") ..
      ", " .. plural.count(blamed, "file") .. " blamed, " .. clock.took(started) .. noted)
  if overlay ~= nil and overlay ~= "" and #paths == 0 and not as_json then
    -- The overlay's items follow the TODOs: those that match the words, or all the open ones.
    local shown: mut {string} = (if #words > 0 then { "search", "--no-code" } else { "items" } end)
    shown[#shown + 1] = "--overlay"
    shown[#shown + 1] = overlay
    for _, word in ipairs(words) do
      shown[#shown + 1] = word
    end
    return Items(shown)
  end
  return 0
end

--- The slot of the command word in `argv` (`cosmic todos [--overlay DIR] <command> ...`): from it on, the
--- words are the command's own, so `cosmic todos promote --help` is `promote`'s help, which
--- [`internal.build.todo_items_cli`] prints, rather than the verb's. nil for `list`, which this
--- verb runs, and for a line that names no command.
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
  tests = { "cmd.cosmic.todos_test", "internal.build.todos_git_test", "internal.build.rebuild_lock_tool_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  program_slot = command_slot,
  bare = false,
  reads = true,
  recheck_on_refusal = false,
  own_line = true,
  takes = "a command with its options and words, or `list`'s options alone, which list every TODO",
}

return verb
