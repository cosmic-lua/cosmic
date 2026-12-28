local Checks = require("internal.build.todo_checks")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Log = require("cosmic.log")
local Sqlite = require("cosmic.sqlite")
local logger = require("internal.build.logger")
local plural = require("lang.plural")
local Code = require("internal.build.todo_code")
local Todos = require("internal.build.todo_items")
local TerminalText = require("cosmic.terminal_text")

--- Writes `line` to stdout with characters a terminal would act on escaped, because it quotes a TODO from the tree or
--- an item.
local function say(line: string)
  logger.log:say(TerminalText.lines(line))
end

local raw <const> = Log.new("todos")

--- Logger for `cosmic todos` whose `complain` escapes lines the same way [`say`] does.
local log: Log.Logger = {
  name = raw.name,
  say = raw.say,
  complain = function(self: Log.Logger, line: string): Failure?
    return raw.complain(self, TerminalText.lines(line))
  end,
}

--- Reads the tree's TODOs. Returns the rows, or nil and an error message if reading fails.
local type Reader = function(): ({Code.Row}) | (nil, string)

--- Set by the entry point for the run; nil if no tree is available.
local held: mut {string: Reader} = {}

--- Root of the current tree under "root"; absent if no tree is available.
local tree: mut {string: string} = {}

--- Returns the tree's TODO rows. Logs the error and returns nil on failure.
local function code_rows(): {Code.Row}?
  local reader = held["read"]
  if reader == nil then
    log:complain("no tree to read TODOs from")
    return nil
  end
  local rows, why = reader()
  if rows == nil then
    log:complain(tostring(why))
    return nil
  end
  return rows
end

--- Returns a table mapping each code TODO key to the title of the item that tracks it, or nil and a failure.
local function logged_by_key(db: Sqlite.Handle): ({string: string}) | (nil, Failure)
  local out: mut {string: string} = {}
  local rows, why = db:rows("SELECT code_ref, title FROM todo_state WHERE code_ref IS NOT NULL AND code_ref != '' " ..
      "AND state IN ('open', 'picked')", {})
  if rows == nil then return nil, why end
  for _, row in ipairs(rows) do
    out[row:text(1)] = row:text(2)
  end
  return out
end

local DIR: Flags.Option = {
  value = "dir",
  about = "the overlay folder of JSON items (default: $TODO_DIR)",
}

local function dir_of(got: Flags.Parsed): string
  return got.values["--overlay"] or Env.get("TODO_DIR") or ""
end

local function open(got: Flags.Parsed): Sqlite.Handle?
  if dir_of(got) == "" then
    log:complain("give the log's folder: --overlay <folder>, or set $TODO_DIR")
    return nil
  end
  local db, why = Todos.open(dir_of(got))
  if db == nil then
    log:complain(tostring(why))
    return nil
  end
  return db
end

local function show_all(found: {Todos.Todo})
  for _, todo in ipairs(found) do
    say(Todos.format(todo))
  end
end

local function print_line(todo: Todos.Todo)
  say(todo.title .. "  [" .. todo.kind .. ", " .. Todos.state(todo) .. "]  " .. todo.what)
end

local function title_arg(got: Flags.Parsed, what: string): string?
  local title = got.words[1]
  if title == nil or got.words[2] ~= nil then
    log:complain("give one title: cosmic todos " .. what .. " <title>")
    return nil
  end
  return title
end

--- Runs a command on one titled item through `act`, which returns how many it changed.
local function on_title(got: Flags.Parsed, name: string, did: string, act: function(Sqlite.Handle, string): (integer) | (nil, Failure)): integer
  local title = title_arg(got, name)
  if title == nil then return Flags.REFUSED end
  local db = open(got)
  if db == nil then return Flags.UNDONE end
  local count, why = act(db, title)
  local _, _ = db:close()
  if count == nil then
    log:complain(tostring(why))
    return Flags.UNDONE
  end
  if count == 0 then
    log:complain(title .. " is missing, or already " .. did)
    return Flags.FAILED
  end
  say(did .. " " .. title)
  return 0
end

--- One item a run changes. Holds its `title`, the location of the row that names it (`line 3: `, or ""), a `refusal`
--- check returning a reason or nil, and `act`, which returns how many items it changed.
local record Work
  title: string
  at: string
  refusal: function(Todos.Todo): string?
  --- Message printed when the change finds nothing to change.
  none: string
  act: function(Sqlite.Handle): (integer) | (nil, Failure)
end

--- Runs each item in `work`, with `did` naming the change. Checks every item before changing any: a missing or
--- refused item stops the run. An item whose change fails does not stop the rest. Prints each title, or only the
--- count if `counted` is true.
local function do_all(got: Flags.Parsed, work: {Work}, did: string, counted: boolean): integer
  local db = open(got)
  if db == nil then return Flags.UNDONE end
  local _closing <close> = db
  local code = 0
  local seen: mut {string: boolean} = {}
  for _, each in ipairs(work) do
    if seen[each.title] == true then
      log:complain(each.at .. each.title .. " is named twice; give each item once")
      code = Flags.REFUSED
    end
    seen[each.title] = true
    local found, why = Todos.find(db, each.title)
    if found == nil then
      log:complain(tostring(why))
      return Flags.UNDONE
    end
    local todo = found[1]
    if todo == nil then
      log:complain(each.at .. "no item " .. each.title)
      if code == 0 then code = Flags.FAILED end
    else
      local refused = each.refusal(todo)
      if refused ~= nil then
        log:complain(each.at .. refused)
        code = Flags.REFUSED
      end
    end
  end
  if code ~= 0 then
    if #work > 1 then log:complain("nothing was changed") end
    return code
  end
  local done = 0
  for _, each in ipairs(work) do
    local count, why = each.act(db)
    if count == nil or count == 0 then
      log:complain(each.at .. (if count == nil then tostring(why) else each.title .. " " .. each.none end))
      code = if count == nil then Flags.UNDONE elseif code == 0 then Flags.FAILED else code end
    else
      done = done + 1
      if not counted then say(did .. " " .. each.title) end
    end
  end
  if counted then say(did .. " " .. tostring(done) .. " of " .. plural.count(#work, "item")) end
  return code
end

--- One line of a `--from` file: where it is, and its fields as text.
local record Line
  at: string
  fields: {string: string}
end

--- Reads JSON lines from the `--from` file `file` (`-` for standard input), skipping blank lines. Each line holds a
--- `title` and some of `names`. Returns the lines, or nil and an exit code after logging every invalid line.
local function lines_of(file: string, names: {string}): ({Line}) | (nil, integer)
  local text, why = Fs.read(if file == "-" then "/dev/stdin" else file end)
  if text == nil then
    log:complain("--from " .. file .. ": " .. tostring(why))
    return nil, Flags.UNDONE
  end
  local known: mut {string: boolean} = { title = true }
  for _, name in ipairs(names) do
    known[name] = true
  end
  local out: mut {Line} = {}
  local bad = false
  local number = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    number = number + 1
    if line:match("%S") ~= nil then
      local at = "line " .. tostring(number) .. ": "
      local object, trouble = Json.decode_object(line, { null_value = Json.null })
      local problem = if object == nil then tostring(trouble) else "" end
      local fields: mut {string: string} = {}
      for name, value in pairs(object or {}) do
        if known[name] ~= true then
          problem = "no field " .. name .. "; use title, " .. table.concat(names, ", ")
        elseif type(value) == "string" then
          fields[name] = value
        elseif type(value) == "number" and math.type(value) == "integer" then
          fields[name] = tostring(value)
        else
          problem = name .. " is neither text nor a whole number (\"\" clears a field)"
        end
      end
      if problem == "" and (fields["title"] or "") == "" then problem = "it has no title" end
      if problem ~= "" then
        log:complain(at .. problem)
        bad = true
      end
      out[#out + 1] = { at = at, fields = fields }
    end
  end
  if bad then return nil, Flags.REFUSED end
  if #out == 0 then
    log:complain("--from " .. file .. " holds no rows")
    return nil, Flags.REFUSED
  end
  return out
end

--- Returns the triage change requested by `fields`. Returns nil and an error message if `fields` sets nothing or
--- `impact` is not a whole number.
local function change_of(fields: {string: string}): (Todos.Change) | (nil, string)
  local sets = false
  for name in pairs(fields) do
    sets = sets or name ~= "title"
  end
  if not sets then
    return nil, "it sets nothing: give group, impact, effort, note, part_of or blocked_by"
  end
  local impact: integer? = nil
  local said = fields["impact"]
  if said ~= nil then
    impact = math.tointeger(tonumber(said))
    if impact == nil then
      return nil, "--impact " .. said .. " is not a whole number from 1 to 5"
    end
  end
  return { group = fields["group"], impact = impact, effort = fields["effort"], note = fields["note"],
    part_of = fields["part_of"], blocked_by = fields["blocked_by"] }
end

local TOPICS: {string:Flags.Topic} = {
  kinds = {
    about = "what each kind of item needs",
    text = [[
idea      --what (20-400 bytes: what to do), --why (10-400: why it matters) and
          --check (10-400: how to tell it is fixed). --cost holds cost or
          risk; keep it out of --why.
friction  --what (20-600: what wasted time or tokens), --evidence (10-800:
          when and where: thread, PR or run link), --cost (5-400: clock time
          or tokens), --fix (10-400: a fix idea) and --check (10-400: how to
          tell it is fixed).
flake     --what (20-1000: how the test failed, with the error text) and
          --evidence (10-1500: the test, the time, and the branch or run
          link). --why may hold a guess at the cause.

Every item also needs --title (lowercase kebab words, at most 80 bytes,
starting with its area and a dash), --area (see `cosmic todos areas`) and --source
(your thread's title, or "project chat").

--check names a file, PR, run link or command that shows the item is fixed,
such as "cosmic check . prints one line". Flakes need none.

Log a problem that will return, not one event. A friction or flake that
reads as a one-off ("one-off", "this once") is refused: use `cosmic todos seen` on
the item it belongs to.

A problem is refused with what to change. An item close to one of the same
kind already logged is refused too: log nothing, `cosmic todos seen` for a repeat
sighting, or --distinct "how yours differs".]],
    see = { "add", "areas", "seen" },
  },
  states = {
    about = "how an item moves: picked, done, dropped",
    text = [[
An item is open until stamped. A stamp is a time, kept in the item's file:
picked_at (with picked_by), done_at (with done_ref, the PR or commit) and
dropped_at (with dropped_why). The state shown is the heaviest stamp set:
dropped, then done, then picked, else open.

  cosmic todos pick --by "<thread or PR>" <title>
  cosmic todos done --ref "#1234" <title>
  cosmic todos drop --why "<reason>" <title>
  cosmic todos unpick --why "<reason>" <title>   a pick no thread works any more

When your PR fixes an item, run `cosmic todos done --ref "#1234" <title>` in the
same session. Find items with `cosmic todos search <words>`.

A check of the code is not a stamp of work: `cosmic todos verify --as
fixed|open|obsolete --evidence "..." <title>` records the verdict and when,
and replaces an earlier one. For a fixed item, also run `cosmic todos done`.

A stamp is set once; a second try says so. The one stamp that comes off is
a pick: a thread that ends without finishing an item runs `unpick`. To change what an item says, use
`cosmic todos edit`; to add a sighting of a flake or friction, `cosmic todos seen`.]],
    see = { "pick", "unpick", "done", "drop", "verify", "edit", "seen" },
  },
  finding = {
    about = "find and read items",
    text = [[
  cosmic todos items [--kind K] [--state S] [--area A] [--full]   open items, oldest first
  cosmic todos search <words>      full-text search over title, what, why, evidence, fix, notes
  cosmic todos items --stale-check  items whose --check names a file the tree does not have
  cosmic todos show <title>        one item in full, with the state of its code TODO
  cosmic todos code [words]        TODO comments of the tree, read live (path:line, --unlogged, --oldest, --pin, --check)
  cosmic todos promote <key>       log an item that tracks a code TODO
  cosmic todos relink <title>      follow a TODO that moved or changed (or: code --check --relink)
  cosmic todos index <file>        write the index as SQLite; then
                           cosmic sql 'select title, state from todo_state' <file>

Tables in the index: todo, todo_state (a view with `state`), area, todo_fts.

The TODO comments of the tree are a second set. `code`, `search` and `show`
read them live from the checkout the command runs in, so there is no
snapshot to forget. A TODO's key (`path#hash`, printed in braces) survives
line moves. `promote <key>` logs an item with code_ref set; `code --check`
lists items whose TODO is gone, moved or changed, done items whose TODO
remains, and the oldest TODOs with no item. Identical TODOs in one file are
told apart by the line after each, so deleting one keeps the keys of the
others. Where a TODO moved to another file (the same text) or changed (text
that reads alike), `relink <title>` (or `code --check --relink`, for every
item) points its item at it; `relink --to <key> <title>` names the TODO.]],
    see = { "items", "search", "show", "index", "code", "promote", "relink" },
  },
  ranking = {
    about = "how items are grouped and ranked",
    text = [[
Each open item may carry a work group (`cosmic todos groups`), an impact from 1 to 5,
and an effort of S, M or L (`cosmic todos triage --help`). The score is
impact x the group's weight / effort size (S 1, M 2, L 4). Weights follow the
project's priorities: 4 security, 3 repo failures and the queue, 2 agent work
and the local loop, 1 the rest.

  cosmic todos groups                      the groups, with open and triaged counts
  cosmic todos rank [--group G] [--top N]  triaged open items, best score first
  cosmic todos triage --group G --impact N --effort E [--note T] [--part-of L] [--blocked-by X] <title>
  cosmic todos triage --part-of L <title...>   change one field of one or more items: the others stay
  cosmic todos triage --from rows.jsonl    triage many, a JSON line each (`verify --from` checks many)
  cosmic todos rank --quick                items of effort S and impact 3 or more
  cosmic todos rank --unblocked            leave out items that name a blocker
  cosmic todos items --blocked             items that name a blocker: has it landed?
  cosmic todos triage --unblock <title>    clear a blocker that landed
  cosmic todos brief --cluster L           a thread brief (Markdown) for one cluster, or --group G
  cosmic todos clusters                    labels (--part-of) that group items one change would fix
  cosmic todos items --untriaged            items still to triage
  cosmic todos items --stale                triaged items that got a sighting since: triage them again
  cosmic todos merge --into KEEP DROP      fold a duplicate: its text becomes a sighting on KEEP

A thread that works an item should `cosmic todos pick` it first: picked items leave `rank`,
so no second thread takes it.

Impact 5 blocks everyone, 4 costs every thread minutes, 3 costs some threads,
2 is a rough edge, 1 a nuisance. Triage again to change a score.]],
    see = { "groups", "rank", "triage" },
  },
  files = {
    about = "where items live, and how to run this program",
    text = [[
Each item is one JSON file in <dir>/items/ (the folder is --overlay or $TODO_DIR). Every run loads the files into an in-memory
SQLite database, so there is no shared database file to lock; two threads
add different files. Write only through this program, on the shared folder
itself: never copy the items elsewhere and back, since a copy-back rewrites
every file and loses what other threads wrote in between. `<dir>/items.cache.json`
caches the files (size, time and body), so a run on a network mount reads the
cache and the items changed in the last 5 minutes, not every item; any run may
rewrite it, and deleting it costs only speed.]],
    see = { "add", "index" },
  },
}

--- Fields a triage can set, as named in a `--from` line; the CLI options use `-` instead of `_`.
local TRIAGED: {string} = { "group", "impact", "effort", "note", "part_of", "blocked_by" }

local KINDS = { "idea", "friction", "flake" }

--- Reports drift between the items and the tree. Returns 0 if there is no drift, or [`Flags.FAILED`] otherwise.
local function reconcile(db: Sqlite.Handle, dir: string, rows: {Code.Row}, relink: boolean): integer
  local items, why = Todos.list(db, "all", "all", nil)
  if items == nil then
    log:complain(tostring(why))
    return Flags.UNDONE
  end
  local drift = 0
  local tracked: mut {string: boolean} = {}
  -- Every key already claimed by an item, so a TODO claimed by another item is not matched.
  local claimed: mut {string: boolean} = {}
  for _, todo in ipairs(items) do
    local ref = todo.code_ref
    if ref ~= nil and ref ~= "" then claimed[ref] = true end
  end
  for _, todo in ipairs(items) do
    local key = todo.code_ref
    if key ~= nil and key ~= "" then
      local state = Todos.state(todo)
      local at = Code.state(rows, key, Todos.alike, todo.what, claimed)
      local live = state == "open" or state == "picked"
      local at_row = at.row
      if at.state == "present" and at_row ~= nil and at_row.key ~= key and claimed[at_row.key] == true then
        at = { state = "gone", row = nil }
        at_row = nil
      end
      -- A repeated TODO whose duplicates are gone keeps its item: it is the TODO the item tracks.
      tracked[if at.state == "present" and at_row ~= nil then at_row.key else key end] = true
      local followed = at.state == "moved" or at.state == "changed"
      if live and followed and relink and at_row ~= nil and tracked[at_row.key] ~= true and
          claimed[at_row.key] ~= true then
        local moved, moved_why = Todos.relink(db, dir, todo.title, key, at_row.key)
        if moved == nil then
          log:complain(tostring(moved_why))
          return Flags.UNDONE
        end
        -- When moved is 0, another run closed the item or assigned it another TODO, so no item claims this TODO.
        if moved > 0 then
          tracked[at_row.key] = true
          claimed[at_row.key] = true
          say(todo.title .. " [" .. state .. "]: relinked " .. key .. " to " .. at_row.key .. " at line " .. tostring(at_row.line))
        end
      elseif live and at.state ~= "present" then
        drift = drift + 1
        local row = at.row
        say(todo.title .. " [" .. state .. "]: its TODO " .. key .. " is " .. at.state ..
            (if row ~= nil then "; the tree now has " .. row.key .. " at line " .. tostring(row.line) else "" end) ..
            "; `cosmic todos relink " .. todo.title .. "` follows it, or `done` the item")
      elseif state == "done" and at.state == "present" then
        drift = drift + 1
        say(todo.title .. " [done]: its TODO " .. key .. " is still in the tree")
      end
    end
  end
  local loose: mut {Code.Row} = {}
  for _, row in ipairs(rows) do
    if tracked[row.key] ~= true then loose[#loose + 1] = row end
  end
  local oldest = Code.oldest(loose)
  for index, row in ipairs(oldest) do
    if index > 10 then break end
    say("no item  " .. Code.line(row, nil, 120))
  end
  log:complain(plural.count(drift, "item") .. " drifted from the tree; " .. plural.count(#loose, "TODO") .. " with no item")
  if drift > 0 then return Flags.FAILED end
  return 0
end

--- Holds `line` once the commands are built, to run a command line as the entry point does for a `promote --file`
--- row.
local again: mut {string: function(argv: {string}): integer} = {}

local function run_line(argv: {string}): integer
  local run = again["line"]
  if run == nil then error("todos: the commands are not made yet") end
  return run(argv)
end

--- One row of a `promote --file` file: a TODO's key, the item's title, and either triage fields or the item to merge
--- into.
local record Row
  key: string
  title: string
  group: string
  impact: string
  effort: string
  cluster: string
  into: string
end

--- Returns true if `name` is one of the areas.
local function an_area(name: string): boolean
  for _, each in ipairs(Todos.AREAS) do
    if each.name == name then return true end
  end
  return false
end

--- Returns a description of what is wrong with `row`, or "" if it is valid. Rejects a title that does not start with
--- an area, a triage with only some of group, impact and effort, or an impact or effort out of range. Also rejects a
--- cluster without a triage, and a merge that also triages or merges into itself.
local function row_problem(row: Row): string
  local area = row.title:match("^([^-]+)%-") or ""
  if not an_area(area) then
    local names: mut {string} = {}
    for _, each in ipairs(Todos.AREAS) do
      names[#names + 1] = each.name
    end
    return "its title " .. row.title .. " does not start with an area and a dash; use one of: " .. table.concat(names, ", ")
  end
  local triaged = row.group ~= "" or row.impact ~= "" or row.effort ~= "" or row.cluster ~= ""
  if row.into ~= "" then
    if triaged then
      return "a row that merges (into) triages nothing: leave group, impact, effort and cluster empty"
    end
    if row.into == row.title then return "it merges into itself" end
    return ""
  end
  if not triaged then return "" end
  if row.group == "" or row.impact == "" or row.effort == "" then
    return "a triage needs group, impact and effort together"
  end
  local impact = math.tointeger(tonumber(row.impact))
  if impact == nil or impact < 1 or impact > 5 then
    return "impact " .. row.impact .. " is not 1 to 5"
  end
  if row.effort ~= "S" and row.effort ~= "M" and row.effort ~= "L" then
    return "effort " .. row.effort .. " is not S, M or L"
  end
  return ""
end

--- Parses the tab-separated rows of a `promote --file` file's `text`. Each row has fields key, title, group, impact,
--- effort, cluster and into (the last five may be empty). Skips blank lines, `#` lines, and a first line starting
--- with `key`. Validates each row with [`row_problem`] and checks that each `into` names an item already logged
--- (`exists`) or an earlier row's title. Returns the rows, or nil and an error for the first invalid line.
local function rows_of(text: string, exists: function(string): boolean): {Row}?, string
  local out: mut {Row} = {}
  local titles: mut {string: boolean} = {}
  local number = 0
  for each in (text .. "\n"):gmatch("([^\n]*)\n") do
    number = number + 1
    local line = each:gsub("\r$", "")
    if line:match("^%s*$") == nil and line:match("^%s*#") == nil then
      local fields: mut {string} = {}
      for field in (line .. "\t"):gmatch("([^\t]*)\t") do
        fields[#fields + 1] = (field:gsub("^%s+", ""):gsub("%s+$", ""))
      end
      local key, title = fields[1] or "", fields[2] or ""
      if not (number == 1 and key == "key") then
        local at = "line " .. tostring(number) .. ": "
        if key == "" or title == "" or #fields > 7 then
          return nil, at .. "want key, title, then group, impact, effort, cluster and into, tab-separated (the last " ..
            "five may be empty): " .. line
        end
        local row: Row = { key = key, title = title, group = fields[3] or "", impact = fields[4] or "",
          effort = fields[5] or "", cluster = fields[6] or "", into = fields[7] or "" }
        local problem = row_problem(row)
        if problem ~= "" then return nil, at .. problem end
        if row.into ~= "" and titles[row.into] ~= true and not exists(row.into) then
          return nil, at .. "it merges into " .. row.into .. ", which is not an existing item or an earlier row's title"
        end
        titles[title] = true
        out[#out + 1] = row
      end
    end
  end
  return out, ""
end

--- Promotes, then triages or merges, each row of `text` into the overlay of `got`, continuing past failing rows.
--- Returns 0 if every row succeeds, or the first failing row's exit code otherwise. If a row's title already tracks
--- its TODO (from a run that stopped after promoting), it proceeds to its triage, or to its merge unless that merge
--- is already done. The tree is read once for every row.
local function promote_rows(got: Flags.Parsed, text: string): integer
  local overlay = dir_of(got)
  local db = open(got)
  if db == nil then return Flags.UNDONE end
  local logged, lwhy = logged_by_key(db)
  local items, iwhy = db:rows("SELECT title, coalesce(code_ref, ''), state FROM todo_state", {})
  local _, _ = db:close()
  if logged == nil then
    log:complain(tostring(lwhy))
    return Flags.UNDONE
  end
  if items == nil then
    log:complain(tostring(iwhy))
    return Flags.UNDONE
  end
  local titled: mut {string: boolean} = {}
  -- Maps each title to the key it tracks and whether an earlier run dropped (merged) it.
  local tracks: mut {string: string} = {}
  local dropped: mut {string: boolean} = {}
  for _, item in ipairs(items) do
    titled[item:text(1)] = true
    tracks[item:text(1)] = item:text(2)
    dropped[item:text(1)] = item:text(3) == "dropped"
  end
  local rows, why = rows_of(text, function(title: string): boolean return titled[title] == true end)
  if rows == nil then
    log:complain(why)
    return Flags.REFUSED
  end
  local reader = held["read"]
  if reader ~= nil then
    local read, read_why = reader()
    held["read"] = function(): ({Code.Row}) | (nil, string)
      if read == nil then return nil, read_why end
      return read
    end
  end
  local worst = 0
  local done = 0
  for _, row in ipairs(rows) do
    local code = 0
    if logged[row.key] ~= row.title and tracks[row.title] ~= row.key then
      local promote: mut {string} = { "promote", "--overlay=" .. overlay, "--title=" .. row.title,
        "--area=" .. (row.title:match("^([^-]+)%-") or "") }
      for _, flag in ipairs({ "--kind", "--source", "--why" }) do
        local value = got.values[flag]
        if value ~= nil then promote[#promote + 1] = flag .. "=" .. value end
      end
      local distinct = got.values["--distinct"]
      if row.into ~= "" then
        promote[#promote + 1] = "--distinct=a duplicate of " .. row.into .. ", merged into it"
      elseif distinct ~= nil then
        promote[#promote + 1] = "--distinct=" .. distinct
      end
      promote[#promote + 1] = "--"
      promote[#promote + 1] = row.key
      code = run_line(promote)
    end
    if code == 0 and row.into ~= "" and dropped[row.title] ~= true then
      code = run_line({ "merge", "--overlay=" .. overlay, "--into=" .. row.into, "--", row.title })
    elseif code == 0 and row.group ~= "" then
      local triage: mut {string} = { "triage", "--overlay=" .. overlay, "--group=" .. row.group,
        "--impact=" .. row.impact, "--effort=" .. row.effort }
      if row.cluster ~= "" then triage[#triage + 1] = "--part-of=" .. row.cluster end
      triage[#triage + 1] = "--"
      triage[#triage + 1] = row.title
      code = run_line(triage)
    end
    if code == 0 then
      done = done + 1
    else
      if worst == 0 then worst = code end
      log:complain("row " .. row.title .. " (" .. row.key .. ") failed; run the file again once it is fixed: " ..
          "a promoted row goes on to its triage or merge")
    end
  end
  if reader ~= nil then held["read"] = reader end
  log:complain(plural.count(done, "row") .. " of " .. tostring(#rows) .. " done")
  return worst
end

local commands: {string:Flags.Command} = {
  -- `cosmic todos` runs `list` itself (cmd/cosmic/todos.tl) and does not pass it here.
  list = {
    about = "list the tree's TODOs, then the overlay's items (what `cosmic todos` alone prints)",
    usage = "[options] [path | words...]",
    spec = {
      ["--overlay"] = DIR,
      ["--oldest"] = { about = "list the oldest first, even when searching" },
      ["--json"] = { about = "print one JSON object per line for each tree TODO, skipping overlay items, " ..
          "which are already JSON files" },
    },
    examples = {
      { line = "", about = "every TODO of the tree" },
      { line = "cmd perf", about = "the TODOs under cmd/ about perf" },
    },
  },
  add = {
    about = "log an idea, a friction or a flaky test (every field is checked)",
    usage = "--kind K --title T --area A --source S --what W [more, by kind]",
    spec = {
      ["--overlay"] = DIR,
      ["--kind"] = { value = "kind", choices = KINDS, default = "idea", about = "idea, friction or flake" },
      ["--title"] = { value = "area-words", about = "kebab words, starting with the area: agent-sort-lines (required)" },
      ["--area"] = { value = "area", about = "see `cosmic todos areas` (required)" },
      ["--source"] = { value = "thread", about = "the thread title, or \"project chat\" (required)" },
      ["--what"] = { value = "text", about = "idea: what to do (20-400). friction: what wasted time (20-600). flake: the failure and its error text (20-1000) (required)" },
      ["--why"] = { value = "text", about = "idea: why it matters (10-400, required). flake: a guess at the cause" },
      ["--cost"] = { value = "text", about = "idea: cost or risk. friction: clock time or tokens wasted (required)" },
      ["--evidence"] = { value = "text", about = "friction and flake: when and where, as a thread, PR, branch or run link (required)" },
      ["--fix"] = { value = "text", about = "friction: a fix idea (required)" },
      ["--check"] = { value = "text", about = "idea and friction: how to tell it is fixed: a file, PR, run link or command (10-400, required)" },
      ["--notes"] = { value = "text", about = "PRs, measurements, anything else" },
      ["--distinct"] = { value = "text", about = "how this differs from the similar items shown, to log it anyway" },
    },
    examples = {
      { line = "--title json-skip-bom --area json --source \"Review JSON\" --what \"Decode skips a UTF-8 BOM.\" --why \"Files from Windows tools start with one.\" --check \"cosmic/json_test.tl decodes a BOM file\"", about = "log an idea" },
      { line = "--kind friction --title build-slow-fix --area build --source \"My thread\" --what \"cosmic check . takes 8 min.\" --evidence \"2026-11-26, PR #1\" --cost \"8 min per run\" --fix \"check only the changed files\" --check \"cosmic check . runs under 2 min\"", about = "log friction" },
      { line = "--kind flake --title http-refused-timing --area http --source \"My thread\" --what \"test_x compared 'after 0 ms' with 'after 2 ms'.\" --evidence \"local run, 2026-11-22\"", about = "log a flaky test (for a repeat, use `cosmic todos seen`)" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local added, why = Todos.add(db, dir_of(got), {
        kind = got.values["--kind"] or "idea", title = got.values["--title"] or "",
        area = got.values["--area"] or "", source_thread = got.values["--source"] or "",
        what = got.values["--what"] or "", why = got.values["--why"] or "", cost = got.values["--cost"] or "",
        evidence = got.values["--evidence"] or "", fix = got.values["--fix"] or "",
        check_how = got.values["--check"] or "", notes = got.values["--notes"] or "",
      }, got.values["--distinct"])
      local _, _ = db:close()
      if added == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      if #added.problems > 0 then
        for _, line in ipairs(added.problems) do
          log:complain(line)
        end
        return Flags.REFUSED
      end
      if added.id == nil then
        log:complain("not logged: close to " .. plural.count(#added.similar, "item") .. " already there:")
        show_all(added.similar)
        log:complain("log nothing, `cosmic todos seen <title> --evidence ...` for a repeat sighting, or pass --distinct \"how yours differs\"")
        return Flags.FAILED
      end
      say("logged " .. (got.values["--title"] or ""))
      local rows = (if held["read"] ~= nil then code_rows() else nil end)
      if rows ~= nil then
        for _, row in ipairs(rows) do
          if Todos.alike(got.values["--what"] or "", row.text) >= 0.5 then
            log:complain("note: a similar code TODO exists: " .. row.path .. ":" .. tostring(row.line) ..
                "; `cosmic todos promote " .. row.key .. "` tracks it")
            break
          end
        end
      end
      return 0
    end,
  },
  items = {
    about = "list items, oldest first",
    usage = "[options]",
    spec = {
      ["--overlay"] = DIR,
      ["--kind"] = { value = "kind", choices = { "idea", "friction", "flake", "all" }, default = "all", about = "which kind" },
      ["--state"] = { value = "state", choices = { "open", "picked", "done", "dropped", "all" }, default = "open", about = "which state" },
      ["--area"] = { value = "area", about = "only this area" },
      ["--full"] = { about = "show every field" },
      ["--untriaged"] = { about = "only items with no group, impact and effort yet" },
      ["--stale"] = { about = "only triaged items that got a sighting after their triage" },
      ["--blocked"] = { about = "only items that name a blocker: check whether it landed, then `triage --unblock`" },
      ["--stale-check"] = { about = "only items whose --check names a file the tree does not have, and where it is " ..
          "now: the fix landed, or the check needs an `edit --check`" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local found, why = Todos.list(db, got.values["--kind"] or "all", got.values["--state"] or "open", got.values["--area"])
      local every, every_why = Todos.list(db, "all", "all", nil)
      local _, _ = db:close()
      if every == nil then
        log:complain(tostring(every_why))
        return Flags.UNDONE
      end
      if found == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      if got.set["--untriaged"] == true then
        local rest: mut {Todos.Todo} = {}
        for _, todo in ipairs(found) do
          if todo.impact == 0 then rest[#rest + 1] = todo end
        end
        found = rest
      end
      if got.set["--blocked"] == true then
        local rest: mut {Todos.Todo} = {}
        for _, todo in ipairs(found) do
          if todo.blocked_by ~= "" then rest[#rest + 1] = todo end
        end
        found = rest
      end
      if got.set["--stale"] == true then
        local rest: mut {Todos.Todo} = {}
        for _, todo in ipairs(found) do
          if Todos.fresh_sightings(todo) > 0 then rest[#rest + 1] = todo end
        end
        found = rest
      end
      local gone: mut {string: {Checks.Gone}} = {}
      if got.set["--stale-check"] == true then
        local root = tree["root"]
        if root == nil then
          log:complain("no tree to look for files in")
          return Flags.UNDONE
        end
        local looked: Checks.Tree = { root = root }
        local rest: mut {Todos.Todo} = {}
        for _, todo in ipairs(found) do
          local missing, look_why = Checks.gone(looked, todo.check_how)
          if missing == nil then
            log:complain(tostring(look_why))
            return Flags.UNDONE
          end
          if #missing > 0 then
            rest[#rest + 1] = todo
            gone[todo.title] = missing
          end
        end
        -- The requested items may all name deleted files, so check every item to tell whether this is their tree.
        for _, item in ipairs(every) do
          if looked.found == true then break end
          local _, look_why = Checks.gone(looked, item.check_how)
          if look_why ~= nil then
            log:complain(tostring(look_why))
            return Flags.UNDONE
          end
        end
        if looked.named == true and looked.found ~= true then
          log:complain("no check names a file that " .. root .. " has: run it in the checkout the items are about")
          return Flags.UNDONE
        end
        log:complain(tostring(#rest) .. " of " .. plural.count(#found, "check") .. " name a file that " .. root .. " does not have")
        found = rest
      end
      if got.set["--full"] == true then
        show_all(found)
      else
        for _, todo in ipairs(found) do
          print_line(todo)
          if got.set["--blocked"] == true then say("    blocked by " .. todo.blocked_by) end
          for _, each in ipairs(gone[todo.title] or {}) do
            say("    check names " .. each.path .. (if each.now ~= nil then "; the tree has " .. each.now else "" end))
          end
        end
      end
      return 0
    end,
  },
  search = {
    about = "find items and code TODOs by words (full-text search over items; TODOs are read live)",
    usage = "[options] <words...>",
    spec = {
      ["--overlay"] = DIR,
      ["--no-code"] = { about = "leave out the code TODOs" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local found, why = Todos.search(db, table.concat(got.words, " "))
      local logged, lwhy = logged_by_key(db)
      local _, _ = db:close()
      if logged == nil then
        log:complain(tostring(lwhy))
        return Flags.UNDONE
      end
      if found == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      for _, todo in ipairs(found) do
        print_line(todo)
      end
      local rows = (if got.set["--no-code"] ~= true and held["read"] ~= nil then code_rows() else nil end)
      if rows ~= nil then
        local matched = Code.match(rows, got.words, nil)
        for index, row in ipairs(matched) do
          if index > 15 then break end
          say("code  " .. Code.line(row, logged[row.key], 140))
        end
        if #matched > 15 then
          log:complain(plural.count(#matched - 15, "more code TODO") .. ": `cosmic todos code <words>`")
        end
      end
      return 0
    end,
  },
  show = {
    about = "show one item in full",
    usage = "[options] <title>",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local title = title_arg(got, "show")
      if title == nil then return Flags.REFUSED end
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local found, why = Todos.find(db, title)
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      if #found == 0 then
        log:complain("no item " .. title)
        return Flags.FAILED
      end
      show_all(found)
      local rows: {Code.Row}? = nil
      for _, todo in ipairs(found) do
        local key = todo.code_ref
        if key ~= nil and key ~= "" then
          if rows == nil then rows = code_rows() end
          if rows ~= nil then
            local at = Code.state(rows, key, Todos.alike, todo.what)
            local row = at.row
            say("code TODO " .. key .. ": " .. at.state ..
                (if row ~= nil then " at " .. row.path .. ":" .. tostring(row.line) else "" end))
          end
        end
      end
      return 0
    end,
  },
  edit = {
    about = "change fields of one item (checked as `add` checks them)",
    usage = "[--what T] [--why T] [--cost T] [--evidence T] [--fix T] [--check T] [--notes T] [--area A] [--source S] <title>",
    spec = {
      ["--overlay"] = DIR,
      ["--what"] = { value = "text", about = "replace what" },
      ["--why"] = { value = "text", about = "replace why" },
      ["--cost"] = { value = "text", about = "replace cost" },
      ["--evidence"] = { value = "text", about = "replace evidence (to add a sighting, use `cosmic todos seen`)" },
      ["--fix"] = { value = "text", about = "replace the fix idea" },
      ["--check"] = { value = "text", about = "replace how to tell it is fixed" },
      ["--notes"] = { value = "text", about = "replace notes" },
      ["--area"] = { value = "area", about = "move to another area (the title must start with the area, so this is refused unless it fits)" },
      ["--source"] = { value = "thread", about = "replace who logged it" },
    },
    examples = {
      { line = "--cost \"about 5 min per run\" build-slow-fix", about = "fill in a field" },
    },
    run = function(got: Flags.Parsed): integer
      local title = title_arg(got, "edit")
      if title == nil then return Flags.REFUSED end
      local changes: mut {string:string} = {}
      for flag, field in pairs({
          ["--what"] = "what", ["--why"] = "why", ["--cost"] = "cost", ["--evidence"] = "evidence",
          ["--fix"] = "fix", ["--check"] = "check_how", ["--notes"] = "notes", ["--area"] = "area", ["--source"] = "source_thread",
      }) do
        local value = got.values[flag]
        if value ~= nil then changes[field] = value end
      end
      if next(changes) == nil then
        log:complain("give a field to change, like --why \"...\"; see `cosmic todos edit --help`")
        return Flags.REFUSED
      end
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local edited, why = Todos.edit(db, dir_of(got), title, changes)
      local _, _ = db:close()
      if edited == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      if #edited.problems > 0 then
        for _, line in ipairs(edited.problems) do
          log:complain(line)
        end
        return Flags.REFUSED
      end
      if edited.changed == 0 then
        log:complain("no item " .. title)
        return Flags.FAILED
      end
      say("edited " .. title)
      return 0
    end,
  },
  seen = {
    about = "add a sighting to an item: a flake that failed again, a friction met again",
    usage = "--evidence <when and where> <title>",
    spec = { ["--overlay"] = DIR, ["--evidence"] = { value = "text", required = true, about = "when and where: thread, PR, branch or run link, with the error if it differs" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "seen", "noted", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.seen(db, dir_of(got), title, got.values["--evidence"] or "")
      end)
    end,
  },
  verify = {
    about = "record what a check of the code found: fixed, open or obsolete",
    usage = "--as fixed|open|obsolete --evidence <file:line, PR or command> <title> | --from <file>",
    spec = {
      ["--overlay"] = DIR,
      ["--as"] = { value = "verdict", choices = { "fixed", "open", "obsolete" }, about = "what the check found (required without --from)" },
      ["--evidence"] = { value = "text", about = "what shows it: file and line, PR or command (10-800, required without --from)" },
      ["--from"] = { value = "file", dash = "input", about = "check many: JSON lines with title, as and evidence; " ..
          "every line is checked before any item is changed" },
    },
    examples = {
      { line = "--as fixed --evidence \"cosmic/json.tl:546 decodes a top-level null\" json-null-top-level", about = "record a check; then `cosmic todos done` if fixed" },
    },
    run = function(got: Flags.Parsed): integer
      local file = got.values["--from"]
      local lines: {Line}
      if file ~= nil then
        if got.words[1] ~= nil or got.values["--as"] ~= nil or got.values["--evidence"] ~= nil then
          log:complain("--from gives each line's title, as and evidence; give no title, --as or --evidence with it")
          return Flags.REFUSED
        end
        local read, exit = lines_of(file, { "as", "evidence" })
        if read == nil then return exit end
        lines = read
      else
        local title = title_arg(got, "verify")
        if title == nil then return Flags.REFUSED end
        local verdict, evidence = got.values["--as"], got.values["--evidence"]
        if verdict == nil or evidence == nil then
          log:complain("give --as and --evidence, or --from with a line for each item")
          return Flags.REFUSED
        end
        lines = { { at = "", fields = { title = title, as = verdict, evidence = evidence } } }
      end
      local work: mut {Work} = {}
      for _, line in ipairs(lines) do
        local title, verdict, evidence = line.fields["title"] or "", line.fields["as"] or "", line.fields["evidence"] or ""
        work[#work + 1] = { title = title, at = line.at,
          none = "is missing",
          refusal = function(_: Todos.Todo): string?
            if verdict == "" or evidence == "" then return "give both as and evidence" end
            return Todos.verify_refusal(verdict, evidence)
          end,
          act = function(db: Sqlite.Handle): (integer) | (nil, Failure)
            return Todos.verify(db, dir_of(got), title, verdict, evidence)
          end }
      end
      return do_all(got, work, "verified", file ~= nil)
    end,
  },
  pick = {
    about = "stamp an item as picked",
    usage = "--by <thread or PR> <title>",
    spec = { ["--overlay"] = DIR, ["--by"] = { value = "who", required = true, about = "the thread or PR that took it" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "pick", "picked", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.stamp(db, dir_of(got), title, "picked", got.values["--by"])
      end)
    end,
  },
  unpick = {
    about = "clear the pick of an item no thread works on, so `rank` offers it again",
    usage = "--why <reason> <title>",
    spec = { ["--overlay"] = DIR, ["--why"] = { value = "reason", required = true, about = "why the pick is let go (kept in notes, with who held it)" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "unpick", "unpicked", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.unpick(db, dir_of(got), title, got.values["--why"] or "")
      end)
    end,
  },
  done = {
    about = "stamp an item as done, with the PR that fixed it",
    usage = "[--ref <PR>] <title>",
    spec = { ["--overlay"] = DIR, ["--ref"] = { value = "pr", about = "the PR or commit that fixed it" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "done", "done", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.stamp(db, dir_of(got), title, "done", got.values["--ref"])
      end)
    end,
  },
  drop = {
    about = "stamp an item as dropped, with the reason",
    usage = "--why <reason> <title>",
    spec = { ["--overlay"] = DIR, ["--why"] = { value = "reason", required = true, about = "why it is dropped" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "drop", "dropped", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.stamp(db, dir_of(got), title, "dropped", got.values["--why"])
      end)
    end,
  },
  triage = {
    about = "set an item's work group, impact and effort (`cosmic todos rank` orders by them), note, label or blocker; what is not given is kept",
    usage = "[--group G] [--impact 1-5] [--effort S|M|L] [--note T] [--part-of L] [--blocked-by X | --unblock] <title...> | --from <file>",
    spec = {
      ["--overlay"] = DIR,
      ["--group"] = { value = "group", about = "see `cosmic todos groups` (a first triage needs --impact and --effort too)" },
      ["--impact"] = { value = "1-5", about = "1 a nuisance to 5 blocks work for everyone" },
      ["--effort"] = { value = "size", choices = { "S", "M", "L" }, about = "S under an hour, M a PR, L several PRs" },
      ["--unblock"] = { about = "clear the item's blocker (its PR landed)" },
      ["--note"] = { value = "text", about = "why it ranks so (up to 400 bytes; \"\" clears it)" },
      ["--part-of"] = { value = "label", about = "a label shared by the items one change or PR series would fix (see `cosmic todos clusters`; \"\" clears it)" },
      ["--blocked-by"] = { value = "title-or-pr", about = "an item title or PR that must land first" },
      ["--from"] = { value = "file", dash = "input", about = "triage many: JSON lines with title and any of group, impact, effort, " ..
          "note, part_of and blocked_by; every line is checked before any item is changed" },
    },
    examples = {
      { line = "--group boot-stale-and-locks --impact 4 --effort M --note \"every thread waits 3 min\" build-readonly-file-runs-take-tree-lock", about = "triage one item" },
      { line = "--unblock build-readonly-file-runs-take-tree-lock", about = "clear a blocker that landed" },
      { line = "--part-of boot-locks build-one-item build-another-item", about = "label several items; their triage stays" },
      { line = "--from rows.jsonl", about = "one line an item: {\"title\": \"json-skip-bom\", \"part_of\": \"json-bom\", \"impact\": 3}" },
    },
    run = function(got: Flags.Parsed): integer
      local file = got.values["--from"]
      local unblock = got.set["--unblock"] == true
      local fields: mut {string: string} = {}
      for _, name in ipairs(TRIAGED) do
        local value = got.values["--" .. name:gsub("_", "-")]
        if value ~= nil then fields[name] = value end
      end
      local lines: {Line}
      if file ~= nil then
        if got.words[1] ~= nil or unblock or next(fields) ~= nil then
          log:complain("--from gives each line's title and fields; give no title or other option with it")
          return Flags.REFUSED
        end
        local read, exit = lines_of(file, TRIAGED)
        if read == nil then return exit end
        lines = read
      else
        if unblock and fields["blocked_by"] ~= nil then
          log:complain("--unblock clears the blocker and --blocked-by sets one: give one of them")
          return Flags.REFUSED
        end
        if got.words[1] == nil or (next(fields) == nil and not unblock) then
          log:complain("give a title and what to set, or --from; see `cosmic todos triage --help`")
          return Flags.REFUSED
        end
        local given: mut {Line} = {}
        for _, title in ipairs(got.words) do
          local own: mut {string: string} = { title = title }
          for name, value in pairs(fields) do
            own[name] = value
          end
          given[#given + 1] = { at = "", fields = own }
        end
        lines = given
      end
      -- When nothing else is set, an item with no blocker reports that it has no blocker.
      local only_unblock = unblock and next(fields) == nil
      local work: mut {Work} = {}
      for _, line in ipairs(lines) do
        local title = line.fields["title"] or ""
        local change: Todos.Change? = nil
        local problem: string? = nil
        if not only_unblock then
          local asked: mut {string: string} = {}
          for name, value in pairs(line.fields) do
            asked[name] = value
          end
          if unblock then asked["blocked_by"] = "" end
          change, problem = change_of(asked)
        end
        work[#work + 1] = { title = title, at = line.at,
          none = if only_unblock then "names no blocker" else "is missing" end,
          refusal = function(todo: Todos.Todo): string?
            if change == nil then return problem end
            return Todos.triage_refusal(todo, change)
          end,
          act = function(db: Sqlite.Handle): (integer) | (nil, Failure)
            if change == nil then return Todos.unblock(db, dir_of(got), title) end
            return Todos.triage(db, dir_of(got), title, change)
          end }
      end
      return do_all(got, work, "triaged", file ~= nil)
    end,
  },
  merge = {
    about = "fold a duplicate into another item: its text becomes a sighting there, and it is dropped",
    usage = "--into <keep-title> <drop-title>",
    spec = { ["--overlay"] = DIR, ["--into"] = { value = "title", required = true, about = "the item that stays" } },
    run = function(got: Flags.Parsed): integer
      local keep = got.values["--into"] or ""
      return on_title(got, "merge", "merged", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.merge(db, dir_of(got), title, keep)
      end)
    end,
  },
  brief = {
    about = "write a thread brief (Markdown) for a cluster or group from its open items",
    usage = "--cluster L | --group G",
    spec = {
      ["--overlay"] = DIR,
      ["--cluster"] = { value = "label", about = "a --part-of label (see `cosmic todos clusters`)" },
      ["--group"] = { value = "group", about = "a work group (see `cosmic todos groups`)" },
    },
    run = function(got: Flags.Parsed): integer
      local cluster, group = got.values["--cluster"], got.values["--group"]
      if (cluster == nil) == (group == nil) then
        log:complain("give one of --cluster <label> or --group <group>")
        return Flags.REFUSED
      end
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local by, name = "cluster", cluster or ""
      if group ~= nil then by, name = "group", group end
      local items, why = Todos.members(db, by, name)
      local _, _ = db:close()
      if items == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      if #items == 0 then
        log:complain("no open items in " .. by .. " " .. name)
        return Flags.FAILED
      end
      say(Todos.brief(name, items))
      return 0
    end,
  },
  clusters = {
    about = "list the labels items share (--part-of): items one change or PR series would fix, best first",
    usage = "[options]",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local found, why = Todos.clusters(db)
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      for _, each in ipairs(found) do
        say(string.format("%5.2f", each.score) .. "  " .. plural.count(each.count, "item") .. "  " .. each.label)
      end
      return 0
    end,
  },
  groups = {
    about = "list the work groups: weight, open items, and how many are triaged",
    usage = "[options]",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local rows, why = db:rows("SELECT group_name, count(*), sum(impact > 0) FROM todo_state WHERE state = 'open' GROUP BY group_name", {})
      local _, _ = db:close()
      if rows == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      local open_of: mut {string: string} = {}
      for _, row in ipairs(rows) do
        open_of[row:text(1)] = tostring(row:integer(2)) .. " open, " .. tostring(row:integer(3)) .. " triaged"
      end
      for _, group in ipairs(Todos.GROUPS) do
        say(group.name .. "  weight " .. tostring(group.weight) .. "  " .. (open_of[group.name] or "0 open") .. "  " .. group.about)
      end
      say("(no group)  " .. (open_of[""] or "0 open"))
      return 0
    end,
  },
  rank = {
    about = "list open triaged items, best first: impact x group weight / effort size",
    usage = "[--group G] [--top N]",
    spec = {
      ["--overlay"] = DIR,
      ["--group"] = { value = "group", about = "only this group" },
      ["--top"] = { value = "n", default = "20", about = "how many to show" },
      ["--quick"] = { about = "only quick wins: effort S and impact 3 or more" },
      ["--unblocked"] = { about = "leave out items that name a blocker" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local top = math.tointeger(tonumber(got.values["--top"] or "20") or 20) or 20
      local found, why = Todos.rank(db, got.values["--group"], 1000)
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      local shown = 0
      for _, todo in ipairs(found) do
        local keep = shown < top
        if got.set["--quick"] == true and not (todo.effort == "S" and todo.impact >= 3) then
          keep = false
        end
        if got.set["--unblocked"] == true and todo.blocked_by ~= "" then keep = false end
        if keep then
          shown = shown + 1
          say(string.format("%5.2f", Todos.score(todo)) .. "  " .. todo.group_name .. "  i" .. tostring(todo.impact) ..
              " " .. todo.effort .. "  " .. todo.title .. (if todo.blocked_by ~= "" then "  [blocked by " .. todo.blocked_by .. "]" else "" end) ..
              (if todo.part_of ~= "" then "  {" .. todo.part_of .. "}" else "" end))
        end
      end
      return 0
    end,
  },
  areas = {
    about = "list the areas an item may name",
    usage = "",
    spec = {},
    run = function(_: Flags.Parsed): integer
      for _, area in ipairs(Todos.AREAS) do
        say(area.name .. "  " .. area.about)
      end
      return 0
    end,
  },
  code = {
    about = "list or search the TODO comments in the tree, read live, marked logged or not",
    usage = "[options] [words...]",
    spec = {
      ["--overlay"] = DIR,
      ["--oldest"] = { about = "oldest first, by the date of the last commit on the line" },
      ["--unlogged"] = { about = "only TODOs no item tracks (see `promote`)" },
      ["--logged"] = { about = "only TODOs an item tracks" },
      ["--pin"] = { about = "only TODOs that mention the pin, a prerelease or a release" },
      ["--path"] = { value = "pattern", about = "only files whose path contains this text" },
      ["--top"] = { value = "n", default = "40", about = "how many to show" },
      ["--check"] = { about = "reconcile: items whose TODO is gone, moved or changed, done items whose TODO remains, and the oldest unlogged TODOs" },
      ["--relink"] = { about = "with --check: point each item whose TODO moved or changed at the TODO it is now (see `relink`)" },
      ["--full"] = { about = "show the whole text of each TODO" },
    },
    examples = {
      { line = "--unlogged --oldest --top 20", about = "the oldest TODOs nobody tracks" },
      { line = "--pin", about = "TODOs that wait on a pin move or a release" },
      { line = "--check --relink", about = "follow TODOs that moved to another file or changed" },
      { line = "cmd/cosmic/dispatch.tl:1347", about = "the TODO covering a line, with its key" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local all = code_rows()
      if all == nil then
        local _, _ = db:close()
        return Flags.UNDONE
      end
      if got.set["--relink"] == true and got.set["--check"] ~= true then
        local _, _ = db:close()
        log:complain("--relink goes with --check: `cosmic todos code --check --relink`")
        return Flags.REFUSED
      end
      if got.set["--check"] == true then
        local status = reconcile(db, dir_of(got), all, got.set["--relink"] == true)
        local _, _ = db:close()
        return status
      end
      local logged, lwhy = logged_by_key(db)
      local _, _ = db:close()
      if logged == nil then
        log:complain(tostring(lwhy))
        return Flags.UNDONE
      end
      local kept = Code.only(Code.match(all, got.words, got.values["--path"]), logged, {
        logged = got.set["--logged"] == true, unlogged = got.set["--unlogged"] == true, pin = got.set["--pin"] == true,
      })
      local ordered: {Code.Row} = kept
      if got.set["--oldest"] == true then ordered = Code.oldest(kept) end
      local top = math.tointeger(tonumber(got.values["--top"] or "40") or 40) or 40
      if top < 1 then
        log:complain("--top must be a whole number of 1 or more")
        return Flags.REFUSED
      end
      local most = (if got.set["--full"] == true then 100000 else 140 end)
      for index, row in ipairs(ordered) do
        if index > top then break end
        say(Code.line(row, logged[row.key], most))
      end
      log:complain(tostring(math.min(top, #ordered)) .. " of " .. tostring(#ordered) .. " matching, " ..
          plural.count(#all, "TODO") .. " in the tree")
      return 0
    end,
  },
  promote = {
    about = "log an item that tracks a code TODO (the item keeps its key, so `code --check` can follow it)",
    usage = "--title T --area A [--kind K] [--why W] <key> | --file F [--kind K] [--source S] [--why W] [--distinct D]",
    spec = {
      ["--overlay"] = DIR,
      ["--kind"] = { value = "kind", choices = KINDS, default = "idea", about = "idea, friction or flake" },
      ["--title"] = { value = "area-words", about = "kebab words, starting with the area (required without --file)" },
      ["--area"] = { value = "area", about = "see `areas` (required without --file)" },
      ["--file"] = { value = "file", dash = "input", about = "rows to promote, one a line, tab-separated: key, title, then group, " ..
          "impact, effort and cluster to triage it, or the title of an item or earlier row to merge it into; " ..
          "`#` lines and a first line starting `key` are skipped, and the area is the " ..
          "title's first word. Every row is checked before any is logged, and a rerun finishes a row whose " ..
          "promote went through" },
      ["--source"] = { value = "thread", default = "code TODO", about = "the thread title (default: code TODO)" },
      ["--why"] = { value = "text", about = "why it matters (default: the author left the TODO in the code)" },
      ["--distinct"] = { value = "text", about = "how this differs from the similar items shown, to log it anyway" },
    },
    examples = {
      { line = "--title build-pin-todo --area build 'build/x.tl#0123456789'", about = "track the TODO whose key `code` printed in braces" },
      { line = "--file rows.tsv", about = "promote many, triaging or merging each as its row says" },
    },
    run = function(got: Flags.Parsed): integer
      local file = got.values["--file"]
      if file ~= nil then
        if got.words[1] ~= nil or got.values["--title"] ~= nil or got.values["--area"] ~= nil then
          log:complain("--file gives each row's key, title and area; give no key, --title or --area with it")
          return Flags.REFUSED
        end
        local text, why = Fs.read(if file == "-" then "/dev/stdin" else file end)
        if text == nil then
          log:complain("--file " .. file .. ": " .. tostring(why))
          return Flags.UNDONE
        end
        return promote_rows(got, text)
      end
      if got.values["--title"] == nil or got.values["--area"] == nil then
        log:complain("give --title and --area, or --file with a row for each TODO")
        return Flags.REFUSED
      end
      local key = got.words[1]
      if key == nil or got.words[2] ~= nil then
        log:complain("give one key, as `cosmic todos code` prints it in braces")
        return Flags.REFUSED
      end
      local rows = code_rows()
      if rows == nil then return Flags.UNDONE end
      local row = Code.find(rows, key)
      if row == nil then
        log:complain("no code TODO with key " .. key .. "; `cosmic todos code <words>` lists them")
        return Flags.FAILED
      end
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local logged, lwhy = logged_by_key(db)
      if logged == nil then
        local _, _ = db:close()
        log:complain(tostring(lwhy))
        return Flags.UNDONE
      end
      local tracked = logged[key]
      if tracked ~= nil then
        log:complain(key .. " is already tracked by " .. tracked)
        local _, _ = db:close()
        return Flags.FAILED
      end
      local where = row.path .. ":" .. tostring(row.line)
      local added, why = Todos.add(db, dir_of(got), {
        kind = got.values["--kind"] or "idea", title = got.values["--title"] or "", area = got.values["--area"] or "",
        source_thread = got.values["--source"] or "code TODO", what = Code.what(row),
        why = got.values["--why"] or "The author left this TODO in the code, so it is work the code still owes.",
        cost = "see the TODO at " .. where,
        evidence = where .. (if row.date ~= "" then " " .. row.date .. " " .. row.commit else "" end) .. ", key " .. key,
        fix = "", check_how = Todos.promoted_check(row.path),
        notes = "", code_ref = key,
      }, got.values["--distinct"])
      local _, _ = db:close()
      if added == nil then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      if #added.problems > 0 then
        for _, line in ipairs(added.problems) do
          log:complain(line)
        end
        return Flags.REFUSED
      end
      if added.id == nil then
        log:complain("not logged: close to " .. plural.count(#added.similar, "item") .. " already there:")
        show_all(added.similar)
        log:complain("pass --distinct \"how yours differs\" to log it anyway")
        return Flags.FAILED
      end
      say("logged " .. (got.values["--title"] or "") .. " for " .. key)
      return 0
    end,
  },
  relink = {
    about = "point an item at the code TODO it tracks now, after the TODO moved to another file or changed",
    usage = "[--to <key>] <title>",
    spec = {
      ["--overlay"] = DIR,
      ["--to"] = { value = "key", about = "the TODO's key, as `code` prints it in braces (default: the same TODO in another file, else the one that reads like the item's)" },
    },
    examples = {
      { line = "build-split-boot", about = "follow the TODO to where it reads alike now" },
      { line = "--to 'build/y.tl#0123456789' build-split-boot", about = "name the TODO" },
    },
    run = function(got: Flags.Parsed): integer
      local title = title_arg(got, "relink")
      if title == nil then return Flags.REFUSED end
      local rows = code_rows()
      if rows == nil then return Flags.UNDONE end
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local found, why = Todos.find(db, title)
      local logged, lwhy = logged_by_key(db)
      if found == nil or logged == nil then
        local _, _ = db:close()
        log:complain(tostring(why or lwhy))
        return Flags.UNDONE
      end
      local item = found[1]
      if item == nil then
        local _, _ = db:close()
        log:complain("no item " .. title)
        return Flags.FAILED
      end
      local old = item.code_ref
      if old == nil or old == "" then
        local _, _ = db:close()
        log:complain(title .. " tracks no code TODO; `cosmic todos promote` makes one that does")
        return Flags.FAILED
      end
      local target = got.values["--to"]
      if target == nil then
        local taken: mut {string: boolean} = {}
        for other_key, other_title in pairs(logged) do
          if other_title ~= title then taken[other_key] = true end
        end
        local at = Code.state(rows, old, Todos.alike, item.what, taken)
        local row = at.row
        if at.state == "present" then
          local _, _ = db:close()
          log:complain(title .. " already follows " .. old .. ", which is in the tree")
          return Flags.FAILED
        end
        if (at.state ~= "moved" and at.state ~= "changed") or row == nil then
          local _, _ = db:close()
          log:complain("no TODO reads like " .. title .. " any more; name the one it tracks with --to <key>, or `cosmic todos done` it")
          return Flags.FAILED
        end
        target = row.key
      elseif Code.find(rows, target) == nil then
        local _, _ = db:close()
        log:complain("no code TODO with key " .. target .. "; `cosmic todos code <words>` lists them")
        return Flags.FAILED
      end
      local other = logged[target]
      if other ~= nil and other ~= title then
        local _, _ = db:close()
        log:complain(target .. " is already tracked by " .. other)
        return Flags.FAILED
      end
      local moved, moved_why = Todos.relink(db, dir_of(got), title, old, target)
      local _, _ = db:close()
      if moved == nil then
        log:complain(tostring(moved_why))
        return Flags.UNDONE
      end
      if moved == 0 then
        log:complain(title .. " already follows " .. target .. ", is closed, or was relinked meanwhile")
        return Flags.FAILED
      end
      say("relinked " .. title .. " from " .. old .. " to " .. target)
      return 0
    end,
  },
  index = {
    about = "write the index as a SQLite file, to query with `cosmic sql`",
    usage = "[options] <file>",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local target = got.words[1]
      if target == nil then
        log:complain("give a file: cosmic todos index <file>")
        return Flags.REFUSED
      end
      local db = open(got)
      if db == nil then return Flags.UNDONE end
      local ok, why = db:exec("VACUUM INTO " .. Sqlite.literal(target))
      local _, _ = db:close()
      if not ok then
        log:complain(tostring(why))
        return Flags.UNDONE
      end
      say("wrote " .. target)
      return 0
    end,
  },
}

again["line"] = function(argv: {string}): integer
  local ran, why = Flags.dispatch(argv, 1, commands, "cosmic todos", { topics = TOPICS })
  if ran == nil then
    log:complain(tostring(why))
    return Flags.REFUSED
  end
  if ran.help ~= "" then say(ran.help) end
  return ran.code
end

local record TodoItems
  --- Each command of `cosmic todos`, as its help describes it.
  commands: {string:Flags.Command}
  run: function(argv: {string}, reader?: Reader, root?: string): integer
end

TodoItems.commands = commands

--- Runs `cosmic todos <command>`, with `argv` starting at the command. `reader` reads the tree's TODOs, or is nil if
--- there is no tree. `root` is the tree's root, or nil if there is no tree.
function TodoItems.run(argv: {string}, reader?: Reader, root?: string): integer
  tree["root"] = nil
  if root ~= nil then tree["root"] = root end
  held["read"] = nil
  if reader ~= nil then held["read"] = reader end
  return run_line(argv)
end

return TodoItems
