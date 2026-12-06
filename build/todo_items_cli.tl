local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Log = require("cosmic.log")
local Sqlite = require("cosmic.sqlite")
local plural = require("build.plural")
local Code = require("build.todo_code")
local Todos = require("build.todo_items")

local log = Log.new("todos")

--- How the command reads the tree's TODOs: its rows, or nil and why.
local type Reader = function(): ({Code.Row}) | (nil, string)

--- Set by the entry point for the run; nil where no tree is at hand.
local held: mut {string: Reader} = {}

--- The tree's TODO rows, or nil after saying why.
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

--- The title of the item that tracks each code TODO, by key.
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
    print(Todos.format(todo))
  end
end

local function print_line(todo: Todos.Todo)
  print(todo.title .. "  [" .. todo.kind .. ", " .. Todos.state(todo) .. "]  " .. todo.what)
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
  if db == nil then return Flags.FAILED end
  local count, why = act(db, title)
  local _, _ = db:close()
  if count == nil then
    log:complain(tostring(why))
    return Flags.FAILED
  end
  if count == 0 then
    log:complain(title .. " is missing, or already " .. did)
    return Flags.UNDONE
  end
  print(did .. " " .. title)
  return 0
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
such as "cosmic fix --check . prints one line". Flakes need none.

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
  cosmic todos show <title>        one item in full, with the state of its code TODO
  cosmic todos code [words]        TODO comments of the tree, read live (--unlogged, --oldest, --pin, --check)
  cosmic todos promote <key>       log an item that tracks a code TODO
  cosmic todos relink <title>      follow a TODO that moved or changed (or: code --check --relink)
  cosmic todos index <file>        write the index as SQLite; then
                           cosmic sql --db <file> 'select title, state from todo_state'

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

local KINDS = { "idea", "friction", "flake" }

--- Says what drifted between the items and the tree; returns the exit code:
--- 0 when nothing did, else [`Flags.UNDONE`].
local function reconcile(db: Sqlite.Handle, dir: string, rows: {Code.Row}, relink: boolean): integer
  local items, why = Todos.list(db, "all", "all", nil)
  if items == nil then
    log:complain(tostring(why))
    return Flags.FAILED
  end
  local drift = 0
  local tracked: mut {string: boolean} = {}
  -- Every key an item holds: a TODO another item holds is not the one this item means.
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
      -- A repeated TODO whose twins went keeps its item: it is the one the item means.
      tracked[if at.state == "present" and at_row ~= nil then at_row.key else key end] = true
      local followed = at.state == "moved" or at.state == "changed"
      if live and followed and relink and at_row ~= nil and tracked[at_row.key] ~= true and
          claimed[at_row.key] ~= true then
        local moved, moved_why = Todos.relink(db, dir, todo.title, at_row.key)
        if moved == nil then
          log:complain(tostring(moved_why))
          return Flags.FAILED
        end
        tracked[at_row.key] = true
        claimed[at_row.key] = true
        print(todo.title .. " [" .. state .. "]: relinked " .. key .. " to " .. at_row.key .. " at line " .. tostring(at_row.line))
      elseif live and at.state ~= "present" then
        drift = drift + 1
        local row = at.row
        print(todo.title .. " [" .. state .. "]: its TODO " .. key .. " is " .. at.state ..
            (if row ~= nil then "; the tree now has " .. row.key .. " at line " .. tostring(row.line) else "" end) ..
            "; `cosmic todos relink " .. todo.title .. "` follows it, or `done` the item")
      elseif state == "done" and at.state == "present" then
        drift = drift + 1
        print(todo.title .. " [done]: its TODO " .. key .. " is still in the tree")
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
    print("no item  " .. Code.line(row, nil, 120))
  end
  log:complain(plural.count(drift, "item") .. " drifted from the tree; " .. plural.count(#loose, "TODO") .. " with no item")
  if drift > 0 then return Flags.UNDONE end
  return 0
end

local commands: {string:Flags.Command} = {
  add = {
    about = "Log an idea, a friction or a flaky test (every field is checked).",
    usage = "--kind K --title T --area A --source S --what W [more, by kind]",
    spec = {
      ["--overlay"] = DIR,
      ["--kind"] = { value = "kind", choices = KINDS, default = "idea", about = "idea, friction or flake" },
      ["--title"] = { value = "area-words", required = true, about = "kebab words, starting with the area: agent-sort-lines" },
      ["--area"] = { value = "area", required = true, about = "see `cosmic todos areas`" },
      ["--source"] = { value = "thread", required = true, about = "the thread title, or \"project chat\"" },
      ["--what"] = { value = "text", required = true, about = "idea: what to do (20-400). friction: what wasted time (20-600). flake: the failure and its error text (20-1000)" },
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
      { line = "--kind friction --title build-slow-fix --area build --source \"My thread\" --what \"fix --check . takes 8 min.\" --evidence \"2026-11-26, PR #1\" --cost \"8 min per run\" --fix \"check only the changed files\" --check \"fix --check . runs under 2 min\"", about = "log friction" },
      { line = "--kind flake --title http-refused-timing --area http --source \"My thread\" --what \"test_x compared 'after 0 ms' with 'after 2 ms'.\" --evidence \"local run, 2026-11-22\"", about = "log a flaky test (for a repeat, use `cosmic todos seen`)" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.FAILED end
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
        return Flags.FAILED
      end
      if #added.problems > 0 then
        for _, line in ipairs(added.problems) do
          log:complain(line)
        end
        return Flags.REFUSED
      end
      if added.id == nil then
        log:complain("not logged: close to " .. tostring(#added.similar) .. " item(s) already there:")
        show_all(added.similar)
        log:complain("log nothing, `cosmic todos seen <title> --evidence ...` for a repeat sighting, or pass --distinct \"how yours differs\"")
        return Flags.UNDONE
      end
      print("logged " .. (got.values["--title"] or ""))
      local rows = (if held["read"] ~= nil then code_rows() else nil end)
      if rows ~= nil then
        for _, row in ipairs(rows) do
          if Todos.alike(got.values["--what"] or "", row.text) >= 0.5 then
            log:complain("note: a code TODO reads alike: " .. row.path .. ":" .. tostring(row.line) ..
                "; `cosmic todos promote " .. row.key .. "` tracks it")
            break
          end
        end
      end
      return 0
    end,
  },
  items = {
    about = "List items, oldest first.",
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
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local found, why = Todos.list(db, got.values["--kind"] or "all", got.values["--state"] or "open", got.values["--area"])
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.FAILED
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
      if got.set["--full"] == true then
        show_all(found)
      else
        for _, todo in ipairs(found) do
          print_line(todo)
          if got.set["--blocked"] == true then print("    blocked by " .. todo.blocked_by) end
        end
      end
      return 0
    end,
  },
  search = {
    about = "Find items, and code TODOs, by words (full-text search over items; the TODOs are read live).",
    usage = "[options] <words...>",
    spec = {
      ["--overlay"] = DIR,
      ["--no-code"] = { about = "leave out the code TODOs" },
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local found, why = Todos.search(db, table.concat(got.words, " "))
      local logged, lwhy = logged_by_key(db)
      local _, _ = db:close()
      if logged == nil then
        log:complain(tostring(lwhy))
        return Flags.FAILED
      end
      if found == nil then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      for _, todo in ipairs(found) do
        print_line(todo)
      end
      local rows = (if got.set["--no-code"] ~= true and held["read"] ~= nil then code_rows() else nil end)
      if rows ~= nil then
        local matched = Code.match(rows, got.words, nil)
        for index, row in ipairs(matched) do
          if index > 15 then break end
          print("code  " .. Code.line(row, logged[row.key], 140))
        end
        if #matched > 15 then
          log:complain(plural.count(#matched - 15, "more code TODO") .. ": `cosmic todos code <words>`")
        end
      end
      return 0
    end,
  },
  show = {
    about = "Show one item in full.",
    usage = "[options] <title>",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local title = title_arg(got, "show")
      if title == nil then return Flags.REFUSED end
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local found, why = Todos.find(db, title)
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      if #found == 0 then
        log:complain("no item " .. title)
        return Flags.UNDONE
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
            print("code TODO " .. key .. ": " .. at.state ..
                (if row ~= nil then " at " .. row.path .. ":" .. tostring(row.line) else "" end))
          end
        end
      end
      return 0
    end,
  },
  edit = {
    about = "Change fields of one item (checked as `add` checks them).",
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
      if db == nil then return Flags.FAILED end
      local edited, why = Todos.edit(db, dir_of(got), title, changes)
      local _, _ = db:close()
      if edited == nil then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      if #edited.problems > 0 then
        for _, line in ipairs(edited.problems) do
          log:complain(line)
        end
        return Flags.REFUSED
      end
      if edited.changed == 0 then
        log:complain("no item " .. title)
        return Flags.UNDONE
      end
      print("edited " .. title)
      return 0
    end,
  },
  seen = {
    about = "Add a sighting to an item: a flake that failed again, a friction met again.",
    usage = "--evidence <when and where> <title>",
    spec = { ["--overlay"] = DIR, ["--evidence"] = { value = "text", required = true, about = "when and where: thread, PR, branch or run link, with the error if it differs" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "seen", "noted", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.seen(db, dir_of(got), title, got.values["--evidence"] or "")
      end)
    end,
  },
  verify = {
    about = "Record what a check of the code found: fixed, open or obsolete.",
    usage = "--as fixed|open|obsolete --evidence <file:line, PR or command> <title>",
    spec = {
      ["--overlay"] = DIR,
      ["--as"] = { value = "verdict", required = true, choices = { "fixed", "open", "obsolete" }, about = "what the check found" },
      ["--evidence"] = { value = "text", required = true, about = "what shows it: file and line, PR or command (10-800)" },
    },
    examples = {
      { line = "--as fixed --evidence \"cosmic/json.tl:546 decodes a top-level null\" json-null-top-level", about = "record a check; then `cosmic todos done` if fixed" },
    },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "verify", "verified", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.verify(db, dir_of(got), title, got.values["--as"] or "", got.values["--evidence"] or "")
      end)
    end,
  },
  pick = {
    about = "Stamp an item as picked.",
    usage = "--by <thread or PR> <title>",
    spec = { ["--overlay"] = DIR, ["--by"] = { value = "who", required = true, about = "the thread or PR that took it" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "pick", "picked", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.stamp(db, dir_of(got), title, "picked", got.values["--by"])
      end)
    end,
  },
  unpick = {
    about = "Clear the pick of an item no thread works any more, so `rank` offers it again.",
    usage = "--why <reason> <title>",
    spec = { ["--overlay"] = DIR, ["--why"] = { value = "reason", required = true, about = "why the pick is let go (kept in notes, with who held it)" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "unpick", "unpicked", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.unpick(db, dir_of(got), title, got.values["--why"] or "")
      end)
    end,
  },
  done = {
    about = "Stamp an item as done, with the PR that fixed it.",
    usage = "[--ref <PR>] <title>",
    spec = { ["--overlay"] = DIR, ["--ref"] = { value = "pr", about = "the PR or commit that fixed it" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "done", "done", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.stamp(db, dir_of(got), title, "done", got.values["--ref"])
      end)
    end,
  },
  drop = {
    about = "Stamp an item as dropped, with the reason.",
    usage = "--why <reason> <title>",
    spec = { ["--overlay"] = DIR, ["--why"] = { value = "reason", required = true, about = "why it is dropped" } },
    run = function(got: Flags.Parsed): integer
      return on_title(got, "drop", "dropped", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        return Todos.stamp(db, dir_of(got), title, "dropped", got.values["--why"])
      end)
    end,
  },
  triage = {
    about = "Set an item's work group, impact and effort; `cosmic todos rank` orders by them.",
    usage = "--group G --impact 1-5 --effort S|M|L [--note T] [--part-of L] [--blocked-by X | --unblock] <title>; or --unblock <title>",
    spec = {
      ["--overlay"] = DIR,
      ["--group"] = { value = "group", about = "see `cosmic todos groups` (with --impact and --effort, unless only --unblock)" },
      ["--impact"] = { value = "1-5", about = "1 a nuisance to 5 blocks work for everyone" },
      ["--effort"] = { value = "size", choices = { "S", "M", "L" }, about = "S under an hour, M a PR, L several PRs" },
      ["--unblock"] = { about = "clear the item's blocker (its PR landed); alone, it changes nothing else" },
      ["--note"] = { value = "text", about = "why it ranks so (up to 400 bytes)" },
      ["--part-of"] = { value = "label", about = "a label shared by the items one change or PR series would fix (see `cosmic todos clusters`)" },
      ["--blocked-by"] = { value = "title-or-pr", about = "an item title or PR that must land first" },
    },
    examples = {
      { line = "--group boot-stale-and-locks --impact 4 --effort M --note \"every thread waits 3 min\" build-readonly-file-runs-take-tree-lock", about = "triage one item" },
      { line = "--unblock build-readonly-file-runs-take-tree-lock", about = "its blocker landed: clear it" },
    },
    run = function(got: Flags.Parsed): integer
      local impact = math.tointeger(tonumber(got.values["--impact"] or "") or 0) or 0
      local unblock = got.set["--unblock"] == true
      local given = (if got.values["--group"] ~= nil then 1 else 0 end) + (if got.values["--impact"] ~= nil then 1 else 0 end) +
        (if got.values["--effort"] ~= nil then 1 else 0 end)
      if unblock and got.values["--blocked-by"] ~= nil then
        log:complain("--unblock clears the blocker and --blocked-by sets one: give one of them")
        return Flags.REFUSED
      end
      if unblock and given == 0 and (got.values["--note"] ~= nil or got.values["--part-of"] ~= nil) then
        log:complain("--unblock alone changes nothing else: add --group, --impact and --effort to set --note or --part-of")
        return Flags.REFUSED
      end
      if given == 0 and not unblock then
        log:complain("give --group, --impact and --effort, or --unblock alone; see `cosmic todos triage --help`")
        return Flags.REFUSED
      end
      if given > 0 and given < 3 then
        log:complain("--group, --impact and --effort go together: give all three")
        return Flags.REFUSED
      end
      return on_title(got, "triage", "triaged", function(db: Sqlite.Handle, title: string): (integer) | (nil, Failure)
        local count = 0
        if given == 3 then
          local triaged, why = Todos.triage(db, dir_of(got), title, got.values["--group"] or "", impact,
            got.values["--effort"] or "", got.values["--note"] or "",
            got.values["--part-of"], got.values["--blocked-by"])
          if triaged == nil then return nil, why end
          count = triaged
        end
        if unblock then
          local cleared, why = Todos.unblock(db, dir_of(got), title)
          if cleared == nil then return nil, why end
          if given == 0 then
            count = cleared
          end
        end
        return count
      end)
    end,
  },
  merge = {
    about = "Fold a duplicate into another item: its text becomes a sighting there, and it is dropped.",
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
    about = "Write a thread brief (Markdown) for a cluster or group, from its open items.",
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
      if db == nil then return Flags.FAILED end
      local by, name = "cluster", cluster or ""
      if group ~= nil then by, name = "group", group end
      local items, why = Todos.members(db, by, name)
      local _, _ = db:close()
      if items == nil then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      if #items == 0 then
        log:complain("no open items in " .. by .. " " .. name)
        return Flags.UNDONE
      end
      print(Todos.brief(name, items))
      return 0
    end,
  },
  clusters = {
    about = "List the labels items share (--part-of): items one change or PR series would fix, best first.",
    usage = "[options]",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local found, why = Todos.clusters(db)
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      for _, each in ipairs(found) do
        print(string.format("%5.2f", each.score) .. "  " .. plural.count(each.count, "item") .. "  " .. each.label)
      end
      return 0
    end,
  },
  groups = {
    about = "List the work groups: weight, open items, and how many are triaged.",
    usage = "[options]",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local rows, why = db:rows("SELECT group_name, count(*), sum(impact > 0) FROM todo_state WHERE state = 'open' GROUP BY group_name", {})
      local _, _ = db:close()
      if rows == nil then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      local open_of: mut {string: string} = {}
      for _, row in ipairs(rows) do
        open_of[row:text(1)] = tostring(row:integer(2)) .. " open, " .. tostring(row:integer(3)) .. " triaged"
      end
      for _, group in ipairs(Todos.GROUPS) do
        print(group.name .. "  weight " .. tostring(group.weight) .. "  " .. (open_of[group.name] or "0 open") .. "  " .. group.about)
      end
      print("(no group)  " .. (open_of[""] or "0 open"))
      return 0
    end,
  },
  rank = {
    about = "Open triaged items, best first: impact x group weight / effort size.",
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
      if db == nil then return Flags.FAILED end
      local top = math.tointeger(tonumber(got.values["--top"] or "20") or 20) or 20
      local found, why = Todos.rank(db, got.values["--group"], 1000)
      local _, _ = db:close()
      if found == nil then
        log:complain(tostring(why))
        return Flags.FAILED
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
          print(string.format("%5.2f", Todos.score(todo)) .. "  " .. todo.group_name .. "  i" .. tostring(todo.impact) ..
              " " .. todo.effort .. "  " .. todo.title .. (if todo.blocked_by ~= "" then "  [blocked by " .. todo.blocked_by .. "]" else "" end) ..
              (if todo.part_of ~= "" then "  {" .. todo.part_of .. "}" else "" end))
        end
      end
      return 0
    end,
  },
  areas = {
    about = "List the areas an item may name.",
    usage = "",
    spec = {},
    run = function(_: Flags.Parsed): integer
      for _, area in ipairs(Todos.AREAS) do
        print(area.name .. "  " .. area.about)
      end
      return 0
    end,
  },
  code = {
    about = "List or search the TODO comments of the tree, read live, marked logged or not.",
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
    },
    run = function(got: Flags.Parsed): integer
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local all = code_rows()
      if all == nil then
        local _, _ = db:close()
        return Flags.FAILED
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
        return Flags.FAILED
      end
      local kept: mut {Code.Row} = {}
      for _, row in ipairs(Code.match(all, got.words, got.values["--path"])) do
        local tracked = logged[row.key] ~= nil
        if (got.set["--pin"] ~= true or Code.pinned(row)) and not (got.set["--unlogged"] == true and tracked) and
            not (got.set["--logged"] == true and not tracked) then
          kept[#kept + 1] = row
        end
      end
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
        print(Code.line(row, logged[row.key], most))
      end
      log:complain(tostring(math.min(top, #ordered)) .. " of " .. tostring(#ordered) .. " matching, " ..
          plural.count(#all, "TODO") .. " in the tree")
      return 0
    end,
  },
  promote = {
    about = "Log an item that tracks a code TODO (the item keeps its key, so `code --check` can follow it).",
    usage = "--title T --area A [--kind K] [--why W] <key>",
    spec = {
      ["--overlay"] = DIR,
      ["--kind"] = { value = "kind", choices = KINDS, default = "idea", about = "idea, friction or flake" },
      ["--title"] = { value = "area-words", required = true, about = "kebab words, starting with the area" },
      ["--area"] = { value = "area", required = true, about = "see `areas`" },
      ["--source"] = { value = "thread", default = "code TODO", about = "the thread title (default: code TODO)" },
      ["--why"] = { value = "text", about = "why it matters (default: the author left the TODO in the code)" },
      ["--distinct"] = { value = "text", about = "how this differs from the similar items shown, to log it anyway" },
    },
    examples = {
      { line = "--title build-pin-todo --area build 'build/x.tl#0123456789'", about = "track the TODO whose key `code` printed in braces" },
    },
    run = function(got: Flags.Parsed): integer
      local key = got.words[1]
      if key == nil or got.words[2] ~= nil then
        log:complain("give one key, as `cosmic todos code` prints it in braces")
        return Flags.REFUSED
      end
      local rows = code_rows()
      if rows == nil then return Flags.FAILED end
      local row = Code.find(rows, key)
      if row == nil then
        log:complain("no code TODO with key " .. key .. "; `cosmic todos code <words>` lists them")
        return Flags.UNDONE
      end
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local logged, lwhy = logged_by_key(db)
      if logged == nil then
        local _, _ = db:close()
        log:complain(tostring(lwhy))
        return Flags.FAILED
      end
      local tracked = logged[key]
      if tracked ~= nil then
        log:complain(key .. " is already tracked by " .. tracked)
        local _, _ = db:close()
        return Flags.UNDONE
      end
      local where = row.path .. ":" .. tostring(row.line)
      local added, why = Todos.add(db, dir_of(got), {
        kind = got.values["--kind"] or "idea", title = got.values["--title"] or "", area = got.values["--area"] or "",
        source_thread = got.values["--source"] or "code TODO", what = Code.what(row),
        why = got.values["--why"] or "The author left this TODO in the code, so it is work the code still owes.",
        cost = "see the TODO at " .. where,
        evidence = where .. (if row.date ~= "" then " " .. row.date .. " " .. row.commit else "" end) .. ", key " .. key,
        fix = "", check_how = "the TODO at " .. row.path .. " is gone from the tree (`cosmic todos code --check`)",
        notes = "", code_ref = key,
      }, got.values["--distinct"])
      local _, _ = db:close()
      if added == nil then
        log:complain(tostring(why))
        return Flags.FAILED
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
        return Flags.UNDONE
      end
      print("logged " .. (got.values["--title"] or "") .. " for " .. key)
      return 0
    end,
  },
  relink = {
    about = "Point an item at the code TODO it tracks now, after the TODO moved to another file or changed.",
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
      if rows == nil then return Flags.FAILED end
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local found, why = Todos.find(db, title)
      local logged, lwhy = logged_by_key(db)
      if found == nil or logged == nil then
        local _, _ = db:close()
        log:complain(tostring(why or lwhy))
        return Flags.FAILED
      end
      local item = found[1]
      if item == nil then
        local _, _ = db:close()
        log:complain("no item " .. title)
        return Flags.UNDONE
      end
      local old = item.code_ref
      if old == nil or old == "" then
        local _, _ = db:close()
        log:complain(title .. " tracks no code TODO; `cosmic todos promote` makes one that does")
        return Flags.UNDONE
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
          return Flags.UNDONE
        end
        if (at.state ~= "moved" and at.state ~= "changed") or row == nil then
          local _, _ = db:close()
          log:complain("no TODO reads like " .. title .. " any more; name the one it tracks with --to <key>, or `cosmic todos done` it")
          return Flags.UNDONE
        end
        target = row.key
      elseif Code.find(rows, target) == nil then
        local _, _ = db:close()
        log:complain("no code TODO with key " .. target .. "; `cosmic todos code <words>` lists them")
        return Flags.UNDONE
      end
      local other = logged[target]
      if other ~= nil and other ~= title then
        local _, _ = db:close()
        log:complain(target .. " is already tracked by " .. other)
        return Flags.UNDONE
      end
      local moved, moved_why = Todos.relink(db, dir_of(got), title, target)
      local _, _ = db:close()
      if moved == nil then
        log:complain(tostring(moved_why))
        return Flags.FAILED
      end
      if moved == 0 then
        log:complain(title .. " already follows " .. target)
        return Flags.UNDONE
      end
      print("relinked " .. title .. " from " .. old .. " to " .. target)
      return 0
    end,
  },
  index = {
    about = "Write the index as a SQLite file, to query with `cosmic sql --db`.",
    usage = "[options] <file>",
    spec = { ["--overlay"] = DIR },
    run = function(got: Flags.Parsed): integer
      local target = got.words[1]
      if target == nil then
        log:complain("give a file: cosmic todos index <file>")
        return Flags.REFUSED
      end
      local db = open(got)
      if db == nil then return Flags.FAILED end
      local ok, why = db:exec("VACUUM INTO " .. Sqlite.literal(target))
      local _, _ = db:close()
      if not ok then
        log:complain(tostring(why))
        return Flags.FAILED
      end
      print("wrote " .. target)
      return 0
    end,
  },
}

--- Runs `cosmic todos <command>`; `argv` starts at the command.
--- @param argv the command and its words
--- @param reader how to read the tree's TODOs; nil where there is no tree
return function(argv: {string}, reader?: Reader): integer
  held["read"] = nil
  if reader ~= nil then held["read"] = reader end
  local ran, why = Flags.dispatch(argv, 1, commands, "cosmic todos", { topics = TOPICS })
  if ran == nil then
    log:complain(why)
    return Flags.REFUSED
  end
  if ran.help ~= "" then print(ran.help) end
  return ran.code
end
