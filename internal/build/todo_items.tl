--- The todo log: ideas, friction and flaky tests, one JSON file each in
--- `<dir>/items/`, written only through `add` and the stamp functions, so
--- every item has the fields a reader needs. Each run loads the files into
--- an in-memory SQLite database, which gives it queries, full-text search
--- and the check for repeats.
---
--- A state is a stamp, not a flag: `picked_at`, `done_at` and `dropped_at`
--- are NULL until it happens. `state` reads them in this order of weight:
--- dropped, done, picked, open.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Time = require("cosmic.time")
local plural = require("internal.build.plural")

local record Todos
  --- One item as the table holds it. A stamp is RFC 3339 text in UTC, or nil.
  record Todo
    id?: integer
    --- "idea", "friction" or "flake".
    kind: string
    title: string
    area: string
    source_thread: string
    --- The idea; what happened; or the failure.
    what: string
    --- Why it matters; for a flake, the guess at the cause.
    why: string
    cost: string
    --- Where and when it was seen: a thread, PR or run link.
    evidence: string
    --- The fix idea.
    fix: string
    --- How to tell whether it is fixed: a file, PR, run or command.
    check_how: string
    mut notes: string
    created_at: string
    mut verified_at: string?
    mut verified_as: string?
    mut verified_evidence: string?
    mut picked_at: string?
    mut picked_by: string?
    mut done_at: string?
    mut done_ref: string?
    mut dropped_at: string?
    mut dropped_why: string?
    --- The work group, from [`Todos.GROUPS`]; "" until triaged.
    mut group_name: string
    --- How much it matters, 1 to 5; 0 until triaged.
    mut impact: integer
    --- How big the fix is: "S", "M" or "L"; "" until triaged.
    mut effort: string
    mut triage_note: string
    mut triaged_at: string?
    --- A label shared by the items one change or PR series would fix; "" for none.
    mut part_of: string
    --- A title or PR that must land first; "" for none.
    mut blocked_by: string
    --- The key of the code TODO this item tracks (see `code.tl`); nil for none.
    code_ref?: string
  end

  --- What a thread gives to log an item: a [`Todo`] without its stamps.
  record Draft
    kind: string
    title: string
    area: string
    source_thread: string
    what: string
    why: string
    cost: string
    evidence: string
    fix: string
    check_how: string
    notes: string
    --- The key of the code TODO the item tracks; nil for none.
    code_ref?: string
  end

  --- What `add` found.
  record Added
    mut id?: integer
    mut similar: {Todo}
    mut problems: {string}
  end

  --- What `edit` did.
  record Edited
    problems: {string}
    changed: integer
  end

  --- What a triage sets; a field left out keeps its value, and "" clears a note, a label or a blocker.
  record Change
    --- A name from [`Todos.GROUPS`].
    group?: string
    --- 1 to 5.
    impact?: integer
    --- "S", "M" or "L".
    effort?: string
    --- Why it ranks so, up to 400 bytes.
    note?: string
    --- A label shared by items one change would fix.
    part_of?: string
    --- A title or PR that must land first.
    blocked_by?: string
  end

  --- A group of items that one thread can work through, and how much its work weighs.
  record Group
    name: string
    about: string
    --- 1 to 4, from the project's priorities: 4 security, 3 repo failures and the queue, 2 agent work and the local loop, 1 the rest.
    weight: integer
  end

  --- One area an item may name.
  record Area
    name: string
    about: string
  end

  AREAS: {Area}
  GROUPS: {Group}
  KINDS: {string}
  SAME: number
end

Todos.KINDS = { "idea", "friction", "flake" }

Todos.AREAS = {
  { name = "agent", about = "the coding agent, its prompt, host functions and evals" },
  { name = "check", about = "the type checker, fix, and lint rules" },
  { name = "ci", about = "CI, trains, prerelease and test speed" },
  { name = "codec", about = "base64, hex, UTF-8 and other encodings" },
  { name = "fake", about = "cosmic.fake and test helpers" },
  { name = "http", about = "HTTP client and server, TLS, MIME" },
  { name = "json", about = "JSON decode, encode, paths and printers" },
  { name = "sandbox", about = "grants, confinement and the kernel layers" },
  { name = "sqlite", about = "cosmic.sqlite and the build databases" },
  { name = "build", about = "the build, test runner, docs and CLI verbs" },
  { name = "lang", about = "the language, lexer, codegen and Lua patches" },
  { name = "tooling", about = "scripts, friction logs and this log" },
}

Todos.GROUPS = {
  { name = "security", about = "hardening: sandbox escapes and grants that leak, parser and decoder strictness, path and symlink checks, TLS and secrets", weight = 4 },
  { name = "queue-and-ci-failures", about = "trains, CI legs that fail or starve, main going red", weight = 3 },
  { name = "flaky-tests", about = "tests that fail without a code change", weight = 3 },
  { name = "agent-prompt-and-host", about = "the agent's prompt, Host helpers, evals and their reports", weight = 2 },
  { name = "agent-run-and-sandbox", about = "how the agent runs: sessions, nested children, grants, kernel layers", weight = 2 },
  { name = "boot-stale-and-locks", about = "cold boot, stale tools, double rebuilds, tree locks, seed and pin edits", weight = 2 },
  { name = "check-speed", about = "cosmic check and the whole-tree checks: time, memos, one-run reports", weight = 2 },
  { name = "local-ci-parity", about = "run-local, local suite failures, root and macOS legs, pre-queue checks", weight = 2 },
  { name = "checker-ergonomics", about = "checker refusals, hints, rewrites, dialect findings, narrowing", weight = 1 },
  { name = "messages-and-diagnostics", about = "misleading or missing messages, line numbers, doctests, stripped core", weight = 1 },
  { name = "test-tooling", about = "test verbs, skip lines, quiet mode, fake helpers, test layout", weight = 1 },
  { name = "perf-json-codec", about = "JSON, codec and base64 speed, simdutf, vector scans", weight = 1 },
  { name = "sqlite-seed-and-pin", about = "SEED_DIFFERS, pin moves, seed files, sqlite typed rows", weight = 1 },
  { name = "cli-and-docs", about = "cosmic -e, x.lua, help text, rename verbs, guide examples", weight = 1 },
  { name = "stdlib-features", about = "mime, acme, tls, timeouts and other library gaps", weight = 1 },
  { name = "tooling-meta", about = "todo, batch tools, thread cost, friction logging", weight = 1 },
}

local SCHEMA <const> = [[
CREATE TABLE area (name TEXT PRIMARY KEY, about TEXT NOT NULL);
CREATE TABLE todo (
  id INTEGER PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN ('idea', 'friction', 'flake')),
  title TEXT NOT NULL UNIQUE,
  area TEXT NOT NULL REFERENCES area (name),
  source_thread TEXT NOT NULL,
  what TEXT NOT NULL,
  why TEXT NOT NULL DEFAULT '',
  cost TEXT NOT NULL DEFAULT '',
  evidence TEXT NOT NULL DEFAULT '',
  fix TEXT NOT NULL DEFAULT '',
  notes TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  picked_at TEXT,
  picked_by TEXT,
  done_at TEXT,
  done_ref TEXT,
  dropped_at TEXT,
  dropped_why TEXT,
  verified_at TEXT,
  verified_as TEXT CHECK (verified_as IN ('fixed', 'open', 'obsolete')),
  verified_evidence TEXT,
  check_how TEXT NOT NULL DEFAULT '',
  group_name TEXT NOT NULL DEFAULT '',
  impact INTEGER NOT NULL DEFAULT 0 CHECK (impact BETWEEN 0 AND 5),
  effort TEXT NOT NULL DEFAULT '' CHECK (effort IN ('', 'S', 'M', 'L')),
  triage_note TEXT NOT NULL DEFAULT '',
  triaged_at TEXT,
  part_of TEXT NOT NULL DEFAULT '',
  blocked_by TEXT NOT NULL DEFAULT '',
  code_ref TEXT
);
CREATE VIRTUAL TABLE todo_fts USING fts5(title, what, why, evidence, fix, notes, content = todo, content_rowid = id);
CREATE TRIGGER todo_ai AFTER INSERT ON todo BEGIN
  INSERT INTO todo_fts (rowid, title, what, why, evidence, fix, notes)
    VALUES (new.id, new.title, new.what, new.why, new.evidence, new.fix, new.notes);
END;
CREATE TRIGGER todo_ad AFTER DELETE ON todo BEGIN
  INSERT INTO todo_fts (todo_fts, rowid, title, what, why, evidence, fix, notes)
    VALUES ('delete', old.id, old.title, old.what, old.why, old.evidence, old.fix, old.notes);
END;
CREATE TRIGGER todo_au AFTER UPDATE ON todo BEGIN
  INSERT INTO todo_fts (todo_fts, rowid, title, what, why, evidence, fix, notes)
    VALUES ('delete', old.id, old.title, old.what, old.why, old.evidence, old.fix, old.notes);
  INSERT INTO todo_fts (rowid, title, what, why, evidence, fix, notes)
    VALUES (new.id, new.title, new.what, new.why, new.evidence, new.fix, new.notes);
END;
CREATE VIEW todo_state AS SELECT *,
  CASE WHEN dropped_at IS NOT NULL THEN 'dropped' WHEN done_at IS NOT NULL THEN 'done'
       WHEN picked_at IS NOT NULL THEN 'picked' ELSE 'open' END AS state FROM todo;
]]

local COLUMNS <const> = "kind, title, area, source_thread, what, why, cost, evidence, fix, notes, created_at, " ..
  "picked_at, picked_by, done_at, done_ref, dropped_at, dropped_why, verified_at, verified_as, verified_evidence, check_how, " ..
  "group_name, impact, effort, triage_note, triaged_at, part_of, blocked_by, code_ref"
local SELECT <const> = "SELECT id, " .. COLUMNS .. " FROM todo"

--- The current time as a stamp.
--- @return the time, as RFC 3339 text in UTC
function Todos.now(): string
  return Time.format_rfc3339(Clock.now_ns(), nil, { digits = 0 })
end

local function nullable(value: string?): Sqlite.Param
  if value == nil then return Sqlite.NULL end
  return value
end

local function optional(row: Sqlite.Row, at: integer): string?
  if row:is_null(at) then return nil end
  return row:text(at)
end

local function todo_of(row: Sqlite.Row): Todos.Todo
  return {
    id = row:integer(1), kind = row:text(2), title = row:text(3), area = row:text(4),
    source_thread = row:text(5), what = row:text(6), why = row:text(7), cost = row:text(8),
    evidence = row:text(9), fix = row:text(10), notes = row:text(11), created_at = row:text(12),
    picked_at = optional(row, 13), picked_by = optional(row, 14), done_at = optional(row, 15),
    done_ref = optional(row, 16), dropped_at = optional(row, 17), dropped_why = optional(row, 18),
    verified_at = optional(row, 19), verified_as = optional(row, 20), verified_evidence = optional(row, 21),
    check_how = row:text(22), group_name = row:text(23), impact = row:integer(24), effort = row:text(25),
    triage_note = row:text(26), triaged_at = optional(row, 27), part_of = row:text(28), blocked_by = row:text(29), code_ref = optional(row, 30),
  }
end

--- The state an item is in: "dropped", "done", "picked" or "open".
--- @param todo the item
function Todos.state(todo: Todos.Todo): string
  if todo.dropped_at ~= nil then return "dropped" end
  if todo.done_at ~= nil then return "done" end
  if todo.picked_at ~= nil then return "picked" end
  return "open"
end

--- Writes `todo` into the database, with no checks beyond the table's own.
--- @param db the database
--- @param todo the item
function Todos.insert(db: Sqlite.Handle, todo: Todos.Todo): (true) | (nil, Failure)
  local ok, why = db:run("INSERT INTO todo (" .. COLUMNS .. ") VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, " ..
      "?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29)", {
        todo.kind, todo.title, todo.area, todo.source_thread, todo.what, todo.why, todo.cost, todo.evidence,
        todo.fix, todo.notes, todo.created_at, nullable(todo.picked_at), nullable(todo.picked_by),
        nullable(todo.done_at), nullable(todo.done_ref), nullable(todo.dropped_at), nullable(todo.dropped_why),
        nullable(todo.verified_at), nullable(todo.verified_as), nullable(todo.verified_evidence), todo.check_how,
        todo.group_name, todo.impact, todo.effort, todo.triage_note, nullable(todo.triaged_at),
        todo.part_of, todo.blocked_by, nullable(todo.code_ref) })
  if not ok then return nil, Failure.new(tostring(why)) end
  return true
end

local function text_of(object: {string: Json.Value}, key: string): string
  local value = object[key]
  if type(value) == "string" then return value end
  return ""
end

local function integer_of(object: {string: Json.Value}, key: string): integer
  local value = object[key]
  if type(value) == "number" and math.type(value) == "integer" then
    return math.tointeger(value) or 0
  end
  return 0
end

local function stamp_of(object: {string: Json.Value}, key: string): string?
  local value = object[key]
  if type(value) == "string" then return value end
  return nil
end

--- Where the item files are.
--- @param dir the log's folder
function Todos.items(dir: string): string
  return dir .. "/items"
end

--- The cache's file name. A run given `<dir>/items` as the log's folder once wrote its cache among the items, so
--- a file of this name there is no item.
local CACHE_NAME <const> = "items.cache.json"

--- The cache of the item files: `<dir>/items.cache.json`.
--- @param dir the log's folder
function Todos.cache(dir: string): string
  return dir .. "/" .. CACHE_NAME
end

local CACHE_VERSION = 1

--- A file younger than this many seconds is read every time and kept out
--- of the cache, so a rewrite with the same size within the clock's step is
--- never missed. The file's time is the writer's clock and the cutoff the
--- reader's, so the margin also covers clocks that disagree by minutes.
local CACHE_SETTLE = 300

--- One item file as the cache holds it.
local record Held
  size: integer
  mtime: integer
  mtime_ns: integer
  body: string
end

--- The cached item files by name; empty where there is no cache, or it is
--- unreadable or of another version.
local function read_cache(dir: string): {string: Held}
  local out: mut {string: Held} = {}
  local body, _ = Fs.read(Todos.cache(dir))
  if body == nil then return out end
  local object, _ = Json.decode_object(body)
  if object == nil or object["version"] ~= CACHE_VERSION then return out end
  local files = Json.object_of(object["files"])
  if files == nil then return out end
  for name, value in pairs(files) do
    local held = Json.object_of(value)
    if held ~= nil then
      local size, mtime = Json.integer_of(held["size"]), Json.integer_of(held["mtime"])
      local mtime_ns, text = Json.integer_of(held["mtime_ns"]), Json.string_of(held["body"])
      if size ~= nil and mtime ~= nil and mtime_ns ~= nil and text ~= nil then
        out[name] = { size = size, mtime = mtime, mtime_ns = mtime_ns, body = text }
      end
    end
  end
  return out
end

--- The bodies of the item files `names`, in order. A file whose size and
--- modification time match the cache's entry is not read: on a network
--- mount each first read of a file costs a round trip, and one read of the
--- cache replaces about a thousand. The cache is written again when any
--- file was read; a failure to write it costs only speed.
--- @param dir the log's folder
--- @param names the item files' names
local function read_items(dir: string, names: {string}): ({string}) | (nil, Failure)
  local held = read_cache(dir)
  local now = Clock.now_ns() // 1000000000
  local bodies: mut {string} = {}
  local keep: mut {string: Json.Value} = {}
  local stale = false
  local kept = 0
  for _, name in ipairs(names) do
    local path = Todos.items(dir) .. "/" .. name
    local st, _ = Fs.stat(path)
    local entry = held[name]
    local body: string? = nil
    if st ~= nil and entry ~= nil and entry.size == st.size and entry.mtime == st.mtime and
        entry.mtime_ns == st.mtime_ns then
      body = entry.body
    else
      local read, read_why = Fs.read(path)
      if read == nil then return nil, read_why end
      body = read
      stale = true
    end
    bodies[#bodies + 1] = body
    if st ~= nil and st.mtime < now - CACHE_SETTLE then
      keep[name] = { size = st.size, mtime = st.mtime, mtime_ns = st.mtime_ns, body = body }
      kept = kept + 1
    end
  end
  local cached = 0
  for _ in pairs(held) do
    cached = cached + 1
  end
  if stale or kept ~= cached then
    local whole: {string: Json.Value} = { version = CACHE_VERSION, files = keep }
    local encoded, _ = Json.encode(whole)
    if encoded ~= nil then
      local _, _ = Fs.write(Todos.cache(dir), encoded .. "\n")
    end
  end
  return bodies
end

--- The item that the file `name` holds as `body`.
local function item_of(name: string, body: string): (Todos.Todo) | (nil, Failure)
  local object, bad_json = Json.decode_object(body)
  if object == nil then return nil, Failure.new(name .. ": " .. tostring(bad_json)) end
  return {
    kind = text_of(object, "kind"), title = text_of(object, "title"), area = text_of(object, "area"),
    source_thread = text_of(object, "source_thread"), what = text_of(object, "what"), why = text_of(object, "why"),
    cost = text_of(object, "cost"), evidence = text_of(object, "evidence"), fix = text_of(object, "fix"),
    notes = text_of(object, "notes"), created_at = text_of(object, "created_at"),
    picked_at = stamp_of(object, "picked_at"), picked_by = stamp_of(object, "picked_by"),
    done_at = stamp_of(object, "done_at"), done_ref = stamp_of(object, "done_ref"),
    dropped_at = stamp_of(object, "dropped_at"), dropped_why = stamp_of(object, "dropped_why"),
    verified_at = stamp_of(object, "verified_at"), verified_as = stamp_of(object, "verified_as"),
    verified_evidence = stamp_of(object, "verified_evidence"), check_how = text_of(object, "check_how"),
    group_name = text_of(object, "group_name"), impact = integer_of(object, "impact"),
    effort = text_of(object, "effort"), triage_note = text_of(object, "triage_note"),
    triaged_at = stamp_of(object, "triaged_at"), part_of = text_of(object, "part_of"),
    blocked_by = text_of(object, "blocked_by"), code_ref = stamp_of(object, "code_ref"),
  }
end

--- Why `dir` is no log's folder, or nil: it is the `items` folder of one, where a run would read no item and
--- write its own in `items/items/`.
local function misplaced(dir: string): Failure?
  local whole, _ = Fs.absolute(dir)
  if whole == nil or Fs.basename(whole) ~= "items" then return nil end
  local names, _ = Fs.list(whole)
  for _, name in ipairs(names or {}) do
    if name:sub(-5) == ".json" and name ~= CACHE_NAME then
      return Failure.new(dir .. " is a log's folder of items, not the log's: give " .. Fs.dirname(whole))
    end
  end
  return nil
end

--- An in-memory database of the items in `<dir>/items/*.json`, read
--- through the cache ([`Todos.cache`]).
--- @param dir the log's folder
function Todos.open(dir: string): (Sqlite.Handle) | (nil, Failure)
  local wrong = misplaced(dir)
  if wrong ~= nil then return nil, wrong end
  local db, why = Sqlite.memory()
  if db == nil then return nil, why end
  local ready, trouble = db:exec(SCHEMA)
  if not ready then return nil, Failure.new(tostring(trouble)) end
  for _, area in ipairs(Todos.AREAS) do
    local ok, bad = db:run("INSERT INTO area (name, about) VALUES (?1, ?2)", { area.name, area.about })
    if not ok then return nil, Failure.new(tostring(bad)) end
  end
  local names, _ = Fs.list(Todos.items(dir))
  if names == nil then return db end
  local sorted: mut {string} = {}
  for _, name in ipairs(names) do
    if name:sub(-5) == ".json" and name ~= CACHE_NAME then sorted[#sorted + 1] = name end
  end
  table.sort(sorted, function(a: string, b: string): boolean return a < b end)
  local bodies, read_why = read_items(dir, sorted)
  if bodies == nil then return nil, read_why end
  for index, name in ipairs(sorted) do
    local body = assert(bodies[index], "every item file has a body")
    local todo, bad_json = item_of(name, body)
    if todo == nil then return nil, bad_json end
    local ok, bad = Todos.insert(db, todo)
    if not ok then return nil, Failure.new(name .. ": " .. tostring(bad)) end
  end
  return db
end

--- Reads the item with `title` from its file again, in place of its row; false when the database has none.
--- [`Todos.save`] writes the whole item, so each change calls this first: a row as old as the run would undo what
--- another thread wrote to the file since. A write in the moment between this and the save is still lost.
local function current(db: Sqlite.Handle, dir: string, title: string): (boolean) | (nil, Failure)
  local rows, trouble = db:rows("SELECT 1 FROM todo WHERE title = ?1", { title })
  if rows == nil then return nil, trouble end
  if rows[1] == nil then return false end
  local name = title .. ".json"
  local body, why = Fs.read(Todos.items(dir) .. "/" .. name)
  if body == nil then return nil, why end
  local todo, bad = item_of(name, body)
  if todo == nil then return nil, bad end
  if todo.title ~= title then
    return nil, Failure.new(name .. ": it holds the item " .. todo.title)
  end
  local ok, not_kept = db:transact(function(): (true) | (nil, Failure)
    local gone, not_gone = db:run("DELETE FROM todo WHERE title = ?1", { title })
    if not gone then return nil, not_gone end
    return Todos.insert(db, todo)
  end)
  if not ok then return nil, not_kept end
  return true
end

--- Writes the item with `title` to its file in `<dir>/items/`, replacing the old one.
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
function Todos.save(db: Sqlite.Handle, dir: string, title: string): (true) | (nil, Failure)
  local rows, why = db:rows(SELECT .. " WHERE title = ?1", { title })
  if rows == nil then return nil, Failure.new(tostring(why)) end
  local row = rows[1]
  if row == nil then return nil, Failure.new("no item " .. title) end
  local todo = todo_of(row)
  local object: mut {string: Json.Value} = {
    kind = todo.kind, title = todo.title, area = todo.area, source_thread = todo.source_thread,
    what = todo.what, why = todo.why, cost = todo.cost, evidence = todo.evidence, fix = todo.fix,
    notes = todo.notes, created_at = todo.created_at,
  }
  local picked_at = todo.picked_at
  if picked_at ~= nil then object["picked_at"] = picked_at end
  local picked_by = todo.picked_by
  if picked_by ~= nil then object["picked_by"] = picked_by end
  local done_at = todo.done_at
  if done_at ~= nil then object["done_at"] = done_at end
  local done_ref = todo.done_ref
  if done_ref ~= nil then object["done_ref"] = done_ref end
  local dropped_at = todo.dropped_at
  if dropped_at ~= nil then object["dropped_at"] = dropped_at end
  local dropped_why = todo.dropped_why
  if dropped_why ~= nil then object["dropped_why"] = dropped_why end
  local verified_at = todo.verified_at
  if verified_at ~= nil then object["verified_at"] = verified_at end
  local verified_as = todo.verified_as
  if verified_as ~= nil then object["verified_as"] = verified_as end
  local verified_evidence = todo.verified_evidence
  if verified_evidence ~= nil then object["verified_evidence"] = verified_evidence end
  if todo.check_how ~= "" then object["check_how"] = todo.check_how end
  if todo.group_name ~= "" then object["group_name"] = todo.group_name end
  if todo.impact > 0 then object["impact"] = todo.impact end
  if todo.effort ~= "" then object["effort"] = todo.effort end
  if todo.triage_note ~= "" then object["triage_note"] = todo.triage_note end
  local triaged_at = todo.triaged_at
  if triaged_at ~= nil then object["triaged_at"] = triaged_at end
  if todo.part_of ~= "" then object["part_of"] = todo.part_of end
  if todo.blocked_by ~= "" then object["blocked_by"] = todo.blocked_by end
  local code_ref = todo.code_ref
  if code_ref ~= nil then object["code_ref"] = code_ref end
  local encoded, bad = Json.encode(object, { layout = "expanded" })
  if encoded == nil then return nil, Failure.new(tostring(bad)) end
  local made, mk = Fs.mkdirs(Todos.items(dir))
  if not made then return nil, mk end
  return Fs.write(Todos.items(dir) .. "/" .. title .. ".json", encoded .. "\n")
end

local function area_names(): string
  local names: mut {string} = {}
  for _, area in ipairs(Todos.AREAS) do
    names[#names + 1] = area.name
  end
  return table.concat(names, ", ")
end

local function kebab(text: string): boolean
  return text:match("^[a-z0-9]+%-[a-z0-9%-]*[a-z0-9]$") ~= nil and text:find("%-%-") == nil
end

--- What is wrong with `todo`, one line per problem, each saying how to fix it.
--- @param todo the item to log
function Todos.problems(todo: Todos.Todo): {string}
  local out: mut {string} = {}
  local function bad(line: string) out[#out + 1] = line end
  local function size(flag: string, value: string, least: integer, most: integer, what: string)
    if #value < least or #value > most then
      bad(flag .. " is " .. plural.count(#value, "byte") .. "; " .. what .. " in " .. tostring(least) .. " to " ..
          plural.count(most, "byte"))
    end
  end
  local kind_known = false
  for _, kind in ipairs(Todos.KINDS) do
    if kind == todo.kind then kind_known = true end
  end
  if not kind_known then
    bad("--kind " .. todo.kind .. " is not a kind; use idea, friction or flake")
  end
  local known = false
  for _, area in ipairs(Todos.AREAS) do
    if area.name == todo.area then known = true end
  end
  if todo.area == "" then
    bad("--area is required; use one of: " .. area_names())
  elseif not known then
    bad("--area " .. todo.area .. " is not an area; use one of: " .. area_names())
  end
  local start = (if known then todo.area else "<area>" end) .. "-"
  if not kebab(todo.title) then
    bad("--title must be lowercase kebab words that start with its area and a dash, like " .. start .. "sort-lines")
  elseif known and todo.title:sub(1, #start) ~= start then
    bad("--title must start with its area and a dash: " .. start .. "...")
  end
  if #todo.title > 80 then
    bad("--title is " .. plural.count(#todo.title, "byte") .. "; the limit is 80")
  end
  if todo.source_thread:match("%S") == nil then
    bad("--source says who logged it: the thread title, or \"project chat\"")
  end
  if todo.kind == "idea" then
    size("--what", todo.what, 20, 400, "say what to do")
    size("--why", todo.why, 10, 400, "say why it matters")
    if todo.why:lower():find("^cost") ~= nil or todo.why:find("%f[%a]Cost:") ~= nil then
      bad("--why holds a cost; put it in --cost")
    end
  elseif todo.kind == "friction" then
    size("--what", todo.what, 20, 600, "say what wasted time or tokens")
    size("--evidence", todo.evidence, 10, 800, "say when and where: thread, PR or run link")
    size("--cost", todo.cost, 5, 400, "say the clock time or tokens it wasted")
    size("--fix", todo.fix, 10, 400, "say a fix idea")
  elseif todo.kind == "flake" then
    size("--what", todo.what, 20, 1000, "say how the test failed, with the error text")
    size("--evidence", todo.evidence, 10, 1500, "give the test, the time, and the branch or run link")
  end
  if #todo.cost > 400 or #todo.notes > 2000 or #todo.why > 800 then
    bad("--cost may be 400 bytes, --why 800 and --notes 2000")
  end
  return out
end

local ONE_OFF <const> = { "one-off", "one off", "once only", "this once", "a single run", "single run" }

--- What is wrong with a new item `todo`, on top of [`Todos.problems`]: it has no
--- way to check it, or it describes one event, not a problem that will return.
--- Items already logged are not held to these rules.
--- @param todo the item to log
function Todos.new_problems(todo: Todos.Todo): {string}
  local out: mut {string} = {}
  if todo.kind ~= "flake" and (#todo.check_how < 10 or #todo.check_how > 400) then
    out[#out + 1] = "--check is " .. plural.count(#todo.check_how, "byte") .. "; say in 10 to 400 bytes how to tell it is " ..
      "fixed: a file, PR, run link or command, such as \"cosmic check . prints one line\""
  end
  if todo.kind ~= "idea" then
    local text = (todo.what .. " " .. todo.notes):lower()
    for _, phrase in ipairs(ONE_OFF) do
      if text:find(phrase, 1, true) ~= nil then
        out[#out + 1] = "this reads as a one-off event (\"" .. phrase .. "\"); log it with `cosmic todos seen <title> " ..
          "--evidence ...` on the item it belongs to, or say what will make it happen again"
        break
      end
    end
  end
  return out
end

local function words(text: string): {string:boolean}
  local out: mut {string:boolean} = {}
  for word in text:lower():gmatch("%a[%a%d]+") do
    if #word >= 4 then out[word] = true end
  end
  return out
end

local function overlap(a: {string:boolean}, b: {string:boolean}): number
  local shared, total = 0, 0
  for word in pairs(a) do
    total = total + 1
    if b[word] == true then shared = shared + 1 end
  end
  for word in pairs(b) do
    if a[word] == nil then total = total + 1 end
  end
  if total == 0 then return 0 end
  return shared / total
end

--- The share of words, 0 to 1, that two texts have in common.
--- @param a the first text
--- @param b the second text
function Todos.alike(a: string, b: string): number
  return overlap(words(a), words(b))
end

local function gist(todo: Todos.Todo): string
  return todo.title:gsub("%-", " ") .. " " .. todo.what .. " " .. todo.why .. " " .. todo.fix
end

--- Items of the same kind that look like `todo`: FTS5 finds candidates, then
--- the share of words they have in common (at least `least`) decides.
--- @param db the database
--- @param todo the item
--- @param least the least share of shared words, 0 to 1
--- @param limit the most items returned
function Todos.similar(db: Sqlite.Handle, todo: Todos.Todo, least: number, limit: integer):
    ({Todos.Todo}) | (nil, Failure)
  local mine = words(gist(todo))
  local terms: mut {string} = {}
  for word in pairs(mine) do
    terms[#terms + 1] = '"' .. word .. '"'
  end
  table.sort(terms, function(a: string, b: string): boolean return a < b end)
  local out: mut {Todos.Todo} = {}
  if #terms == 0 then return out end
  local rows, why = db:rows(SELECT .. " WHERE kind = ?2 AND id IN (SELECT rowid FROM todo_fts WHERE todo_fts MATCH ?1 " ..
      "ORDER BY bm25(todo_fts) LIMIT 20)", { table.concat(terms, " OR "), todo.kind })
  if rows == nil then return nil, why end
  local scored: mut {{todo: Todos.Todo, score: number}} = {}
  for _, row in ipairs(rows) do
    local found = todo_of(row)
    local score = overlap(mine, words(gist(found)))
    if score >= least then scored[#scored + 1] = { todo = found, score = score } end
  end
  table.sort(scored, function(a: {todo: Todos.Todo, score: number}, b: {todo: Todos.Todo, score: number}): boolean
    return a.score > b.score
  end)
  for at = 1, math.min(limit, #scored) do
    out[#out + 1] = scored[at].todo
  end
  return out
end

--- The share of shared words at which an item counts as already logged.
Todos.SAME = 0.3

--- Logs `draft`. Returns what is wrong with
--- it, or the items it repeats, without writing, unless `distinct` says how
--- it differs from them.
--- @param db the database
--- @param dir the log's folder
--- @param draft the item
--- @param distinct why the item differs from similar ones, or nil
function Todos.add(db: Sqlite.Handle, dir: string, draft: Todos.Draft, distinct: string?): (Todos.Added) | (nil, Failure)
  local todo: Todos.Todo = {
    kind = draft.kind, title = draft.title, area = draft.area, source_thread = draft.source_thread,
    what = draft.what, why = draft.why, cost = draft.cost, evidence = draft.evidence, fix = draft.fix,
    check_how = draft.check_how, notes = draft.notes, created_at = Todos.now(), picked_at = nil, picked_by = nil,
    done_at = nil, done_ref = nil, dropped_at = nil, dropped_why = nil, verified_at = nil, verified_as = nil,
    verified_evidence = nil, group_name = "", impact = 0, effort = "", triage_note = "", triaged_at = nil,
    part_of = "", blocked_by = "", code_ref = draft.code_ref,
  }
  local problems: mut {string} = {}
  for _, line in ipairs(Todos.problems(todo)) do
    problems[#problems + 1] = line
  end
  for _, line in ipairs(Todos.new_problems(todo)) do
    problems[#problems + 1] = line
  end
  if #problems > 0 then return { similar = {}, problems = problems } end
  local result: Todos.Added = { similar = {}, problems = {} }
  local exists: {string} = { "--title " .. todo.title .. " exists; `cosmic todos show " .. todo.title ..
      "`, and `cosmic todos seen` adds a sighting to it" }
  local ok, why = db:transact(function(): (true) | (nil, Failure)
    local clash, trouble = db:rows("SELECT id FROM todo WHERE title = ?1", { todo.title })
    if clash == nil then return nil, Failure.new(tostring(trouble)) end
    -- Another run may have logged the title since this one read the items. Not Fs.write_new: where a file system takes
    -- no link, a reader could meet its file half written.
    local there, unread = Fs.status(Todos.items(dir) .. "/" .. todo.title .. ".json")
    if there == nil then return nil, unread end
    if clash[1] ~= nil or there.exists then
      result.problems = exists
      return true
    end
    local similar, bad = Todos.similar(db, todo, Todos.SAME, 5)
    if similar == nil then return nil, Failure.new(tostring(bad)) end
    result.similar = similar
    if #similar > 0 and distinct == nil then return true end
    if distinct ~= nil and #similar > 0 then
      todo.notes = (if todo.notes ~= "" then todo.notes .. "\n" else "" end) .. "Distinct from " ..
        similar[1].title .. ": " .. distinct
    end
    local ran, why_not = Todos.insert(db, todo)
    if not ran then return nil, why_not end
    result.id = db:last_insert_rowid()
    return Todos.save(db, dir, todo.title)
  end)
  if not ok then return nil, Failure.new(tostring(why)) end
  return result
end

--- The item with the title: a list of one, or empty.
--- @param db the database
--- @param title the item's title
function Todos.find(db: Sqlite.Handle, title: string): ({Todos.Todo}) | (nil, Failure)
  local rows, why = db:rows(SELECT .. " WHERE title = ?1", { title })
  if rows == nil then return nil, why end
  local out: mut {Todos.Todo} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = todo_of(row)
  end
  return out
end

--- Items of a kind ("all" for every kind) in a state ("all" for every state),
--- of an area or of all areas, oldest first.
--- @param db the database
--- @param kind "idea", "friction", "flake" or "all"
--- @param state "open", "picked", "done", "dropped" or "all"
--- @param area an area, or nil for all
function Todos.list(db: Sqlite.Handle, kind: string, state: string, area: string?): ({Todos.Todo}) | (nil, Failure)
  local rows, why = db:rows(SELECT .. " WHERE (?1 = 'all' OR kind = ?1) AND " ..
      "(?2 = 'all' OR id IN (SELECT id FROM todo_state WHERE state = ?2)) " ..
      "AND (?3 IS NULL OR area = ?3) ORDER BY created_at, id",
    { kind, state, nullable(area) })
  if rows == nil then return nil, why end
  local out: mut {Todos.Todo} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = todo_of(row)
  end
  return out
end

--- Items that match the words, best first.
--- @param db the database
--- @param query words to search for
function Todos.search(db: Sqlite.Handle, query: string): ({Todos.Todo}) | (nil, Failure)
  local terms: mut {string} = {}
  for word in query:lower():gmatch("[%a%d]+") do
    terms[#terms + 1] = '"' .. word .. '"'
  end
  if #terms == 0 then return {} end
  local rows, why = db:rows(SELECT .. " WHERE id IN (SELECT rowid FROM todo_fts WHERE todo_fts MATCH ?1 " ..
      "ORDER BY bm25(todo_fts) LIMIT 50)", { table.concat(terms, " ") })
  if rows == nil then return nil, why end
  local out: mut {Todos.Todo} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = todo_of(row)
  end
  return out
end

--- Stamps an item: "picked" (`by` names who), "done" (`by` is the PR or
--- commit that fixed it, or nil) or "dropped" (`by` is the reason).
--- Returns how many items it stamped: 0 when none has the title or it is already stamped.
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param which "picked", "done" or "dropped"
--- @param by who picked it, the fix, or why it was dropped
function Todos.stamp(db: Sqlite.Handle, dir: string, title: string, which: string, by: string?): (integer) | (nil, Failure)
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local sql: string
  local values: {Sqlite.Param}
  if which == "picked" then
    sql = "UPDATE todo SET picked_at = ?2, picked_by = ?3 WHERE title = ?1 AND picked_at IS NULL"
    values = { title, Todos.now(), by or "" }
  elseif which == "done" then
    sql = "UPDATE todo SET done_at = ?2, done_ref = ?3 WHERE title = ?1 AND done_at IS NULL"
    values = { title, Todos.now(), nullable(by) }
  elseif which == "dropped" then
    sql = "UPDATE todo SET dropped_at = ?2, dropped_why = ?3 WHERE title = ?1 AND dropped_at IS NULL"
    values = { title, Todos.now(), by or "" }
  else
    error("Todos.stamp: " .. which .. " is not picked, done or dropped", 2)
  end
  local ok, why = db:run(sql, values)
  if not ok then return nil, why end
  local count = db:changes()
  if count == 1 then
    local saved, bad = Todos.save(db, dir, title)
    if not saved then return nil, Failure.new(tostring(bad)) end
  end
  return count
end

--- Clears the pick of an open item whose thread let it go, so `rank` offers
--- it again, and keeps who held it and why it was let go in `notes`. Returns
--- how many items it changed: 0 when none has the title or it is not picked,
--- or is done or dropped.
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param why why the pick is let go, 10 to 300 bytes
function Todos.unpick(db: Sqlite.Handle, dir: string, title: string, why: string): (integer) | (nil, Failure)
  if #why < 10 or #why > 300 or why:find("\n", 1, true) ~= nil then
    return nil, Failure.new("--why is " .. plural.count(#why, "byte") ..
        "; say in one line of 10 to 300 of them why the pick is let go")
  end
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local rows, bad = db:rows("SELECT picked_by, notes FROM todo WHERE title = ?1 AND picked_at IS NOT NULL " ..
      "AND done_at IS NULL AND dropped_at IS NULL", { title })
  if rows == nil then return nil, Failure.new(tostring(bad)) end
  local row = rows[1]
  if row == nil then return 0 end
  local by, notes = optional(row, 1) or "", row:text(2)
  if #by > 200 then by = by:sub(1, 200) .. "..." end
  local line = "Unpicked " .. Todos.now() .. " (held by " .. (if by ~= "" then by else "nobody named" end) .. "): " .. why
  local joined = (if notes ~= "" then notes .. "\n" .. line else line end)
  if #joined > 2000 then
    return nil, Failure.new(title .. ": its notes would pass 2000 bytes; shorten them with `cosmic todos edit --notes` first")
  end
  local ok, why_not = db:run("UPDATE todo SET picked_at = NULL, picked_by = NULL, notes = ?2 WHERE title = ?1 " ..
      "AND picked_at IS NOT NULL AND done_at IS NULL AND dropped_at IS NULL", { title, joined })
  if not ok then return nil, why_not end
  if db:changes() ~= 1 then return 0 end
  local saved, save_why = Todos.save(db, dir, title)
  if not saved then return nil, Failure.new(tostring(save_why)) end
  return 1
end

--- Why a verdict cannot be recorded, or nil.
--- @param verdict "fixed", "open" or "obsolete"
--- @param evidence what shows it, 10 to 800 bytes
function Todos.verify_refusal(verdict: string, evidence: string): string?
  if verdict ~= "fixed" and verdict ~= "open" and verdict ~= "obsolete" then
    return "--as " .. verdict .. " is not a verdict; use fixed, open or obsolete"
  end
  if #evidence < 10 or #evidence > 800 then
    return "--evidence is " .. plural.count(#evidence, "byte") .. "; give file and line, PR or command in 10 to 800 of them"
  end
  return nil
end

--- Records what a check of the code found: sets `verified_at`, `verified_as` and
--- `verified_evidence`, replacing an earlier verdict. It does not set `done_at`:
--- for a fixed item, also `cosmic todos done`. Returns how many items it changed (0 when
--- none has the title).
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param verdict "fixed", "open" or "obsolete"
--- @param evidence what shows it: file and line, PR or command, 10 to 800 bytes
function Todos.verify(db: Sqlite.Handle, dir: string, title: string, verdict: string, evidence: string):
    (integer) | (nil, Failure)
  local refused = Todos.verify_refusal(verdict, evidence)
  if refused ~= nil then return nil, Failure.new(refused) end
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local ok, why = db:run("UPDATE todo SET verified_at = ?2, verified_as = ?3, verified_evidence = ?4 WHERE title = ?1",
    { title, Todos.now(), verdict, evidence })
  if not ok then return nil, why end
  local count = db:changes()
  if count == 1 then
    local saved, bad = Todos.save(db, dir, title)
    if not saved then return nil, Failure.new(tostring(bad)) end
  end
  return count
end

local EFFORT_COST <const> = { S = 1, M = 2, L = 4 }

--- Why `change` cannot triage `todo`, or nil: a value out of range, or a group, impact, effort or note that leaves the
--- item with only some of group, impact and effort.
--- @param todo the item as it is
--- @param change what to set
function Todos.triage_refusal(todo: Todos.Todo, change: Todos.Change): string?
  local group, impact, effort, note = change.group, change.impact, change.effort, change.note
  if group ~= nil then
    local known = false
    local names: mut {string} = {}
    for _, each in ipairs(Todos.GROUPS) do
      names[#names + 1] = each.name
      if each.name == group then known = true end
    end
    if not known then
      return "--group " .. group .. " is not a group; use one of: " .. table.concat(names, ", ")
    end
  end
  if impact ~= nil and (impact < 1 or impact > 5) then
    return "--impact is " .. tostring(impact) .. "; use 1 (nuisance) to 5 (blocks work for everyone)"
  end
  if effort ~= nil and EFFORT_COST[effort] == nil then
    return "--effort " .. effort .. " is not a size; use S (under an hour), M (a PR) or L (several PRs)"
  end
  if note ~= nil and #note > 400 then
    return "--note is " .. plural.count(#note, "byte") .. "; the limit is 400"
  end
  local ranks = group ~= nil or impact ~= nil or effort ~= nil or (note ~= nil and note ~= "")
  if ranks and ((group or todo.group_name) == "" or (impact or todo.impact) == 0 or (effort or todo.effort) == "") then
    return todo.title .. " is not triaged yet: give --group, --impact and --effort together"
  end
  return nil
end

--- Triages an item: sets the fields `change` holds and keeps the others. A new group, impact or effort is a new
--- triage, so it moves `triaged_at`; a note, a label or a blocker alone does not. Returns how many items it changed
--- (0 when none has the title).
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param change what to set
function Todos.triage(db: Sqlite.Handle, dir: string, title: string, change: Todos.Change): (integer) | (nil, Failure)
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local found, trouble = Todos.find(db, title)
  if found == nil then return nil, trouble end
  local todo = found[1]!
  local refused = Todos.triage_refusal(todo, change)
  if refused ~= nil then return nil, Failure.new(refused) end
  local ranked = change.group ~= nil or change.impact ~= nil or change.effort ~= nil
  local ok, why = db:run("UPDATE todo SET group_name = ?2, impact = ?3, effort = ?4, triage_note = ?5, triaged_at = ?6, " ..
      "part_of = ?7, blocked_by = ?8 WHERE title = ?1",
    { title, change.group or todo.group_name, change.impact or todo.impact, change.effort or todo.effort,
      change.note or todo.triage_note, nullable(if ranked then Todos.now() else todo.triaged_at end),
      change.part_of or todo.part_of, change.blocked_by or todo.blocked_by })
  if not ok then return nil, why end
  local saved, bad = Todos.save(db, dir, title)
  if not saved then return nil, Failure.new(tostring(bad)) end
  return 1
end

--- Clears the blocker of an item, so `rank --unblocked` lists it again. Returns how many
--- items it changed (0 when none has the title, or it names no blocker).
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
function Todos.unblock(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local ok, why = db:run("UPDATE todo SET blocked_by = '' WHERE title = ?1 AND blocked_by != ''", { title })
  if not ok then return nil, why end
  local count = db:changes()
  if count == 1 then
    local saved, bad = Todos.save(db, dir, title)
    if not saved then return nil, Failure.new(tostring(bad)) end
  end
  return count
end

--- How to tell that an item made from a code TODO is fixed, as `promote` writes it.
--- @param path the TODO's file
function Todos.promoted_check(path: string): string
  return "the TODO at " .. path .. " is gone from the tree (`cosmic todos code --check`)"
end

--- Points an item at another code TODO: sets its `code_ref`, and the file its check names where that is still the
--- one [`Todos.promoted_check`] wrote. Returns how many items it
--- changed (0 when none has the title).
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param old the key it holds; nothing is changed where another run gave it another since, or it is done or dropped
--- @param key the key of the TODO it tracks now
function Todos.relink(db: Sqlite.Handle, dir: string, title: string, old: string, key: string): (integer) | (nil, Failure)
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local found, trouble = Todos.find(db, title)
  if found == nil then return nil, trouble end
  local todo = found[1]!
  if todo.code_ref ~= old or old == key or todo.done_at ~= nil or todo.dropped_at ~= nil then
    return 0
  end
  local check = todo.check_how
  local was, now = check:match("^the TODO at (%S+) is gone"), key:match("^(.-)#")
  if was ~= nil and now ~= nil and check == Todos.promoted_check(was) then
    check = Todos.promoted_check(now)
  end
  local ok, why = db:run("UPDATE todo SET code_ref = ?2, check_how = ?3 WHERE title = ?1", { title, key, check })
  if not ok then return nil, why end
  local count = db:changes()
  if count == 1 then
    local saved, bad = Todos.save(db, dir, title)
    if not saved then return nil, Failure.new(tostring(bad)) end
  end
  return count
end

--- The score of a triaged item: `impact * group weight / size`, with size 1 for S, 2
--- for M and 4 for L. 0 when the item is not triaged.
--- @param todo the item
function Todos.score(todo: Todos.Todo): number
  if todo.impact == 0 then return 0 end
  local weight = 1
  for _, each in ipairs(Todos.GROUPS) do
    if each.name == todo.group_name then weight = each.weight end
  end
  return (todo.impact * weight) / (EFFORT_COST[todo.effort] or 4)
end

--- Open, triaged items, best score first (see [`Todos.score`]); ties go to the older item.
--- @param db the database
--- @param group only this group, or nil for all
--- @param limit the most items returned
function Todos.rank(db: Sqlite.Handle, group: string?, limit: integer): ({Todos.Todo}) | (nil, Failure)
  local rows, why = db:rows(SELECT .. " WHERE id IN (SELECT id FROM todo_state WHERE state = 'open') " ..
      "AND impact > 0 AND (?1 IS NULL OR group_name = ?1) ORDER BY created_at, id", { nullable(group) })
  if rows == nil then return nil, why end
  local found: mut {Todos.Todo} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = todo_of(row)
  end
  table.sort(found, function(a: Todos.Todo, b: Todos.Todo): boolean
    return Todos.score(a) > Todos.score(b)
  end)
  local out: mut {Todos.Todo} = {}
  for at = 1, math.min(limit, #found) do
    out[#out + 1] = found[at]
  end
  return out
end

--- Folds the item `drop` into `keep`: its text becomes a sighting on `keep`, and `drop` is
--- stamped dropped. Returns 1 when it merged, 0 when either title is missing.
--- @param db the database
--- @param dir the log's folder
--- @param drop the title of the item to fold away
--- @param keep the title of the item that stays
function Todos.merge(db: Sqlite.Handle, dir: string, drop: string, keep: string): (integer) | (nil, Failure)
  if drop == keep then return nil, Failure.new("an item cannot merge into itself") end
  local gone, why = Todos.find(db, drop)
  if gone == nil then return nil, why end
  local stays, why2 = Todos.find(db, keep)
  if stays == nil then return nil, why2 end
  local old = gone[1]
  if old == nil or stays[1] == nil then return 0 end
  local text = ("Merged duplicate " .. drop:sub(1, 60) .. ": " .. old.what:sub(1, 260):gsub("\n", " ") .. " | " ..
    old.evidence:sub(1, 160):gsub("\n", " "))
  local noted, bad = Todos.seen(db, dir, keep, text:sub(1, 790))
  if noted == nil then return nil, bad end
  local dropped, trouble = Todos.stamp(db, dir, drop, "dropped", "duplicate of " .. keep .. "; its text is now a sighting there")
  if dropped == nil then return nil, trouble end
  return 1
end

--- Open items that share a `part_of` label: label, how many items, and the sum of their scores.
--- @param db the database
function Todos.clusters(db: Sqlite.Handle): ({{label: string, count: integer, score: number}}) | (nil, Failure)
  local rows, why = db:rows(SELECT .. " WHERE part_of <> '' AND id IN (SELECT id FROM todo_state WHERE state = 'open')", {})
  if rows == nil then return nil, why end
  local counts: mut {string: integer} = {}
  local scores: mut {string: number} = {}
  local labels: mut {string} = {}
  for _, row in ipairs(rows) do
    local found = todo_of(row)
    if counts[found.part_of] == nil then
      counts[found.part_of] = 0
      scores[found.part_of] = 0
      labels[#labels + 1] = found.part_of
    end
    counts[found.part_of] = counts[found.part_of]! + 1
    scores[found.part_of] = scores[found.part_of]! + Todos.score(found)
  end
  table.sort(labels, function(a: string, b: string): boolean return scores[a]! > scores[b]! end)
  local out: mut {{label: string, count: integer, score: number}} = {}
  for _, label in ipairs(labels) do
    out[#out + 1] = { label = label, count = counts[label]!, score = scores[label]! }
  end
  return out
end

--- The open items of one cluster (`part_of`) or group, best score first.
--- @param db the database
--- @param by "cluster" or "group"
--- @param name the label or group name
function Todos.members(db: Sqlite.Handle, by: string, name: string): ({Todos.Todo}) | (nil, Failure)
  local column = if by == "group" then "group_name" else "part_of" end
  local rows, why = db:rows(SELECT .. " WHERE " .. column .. " = ?1 AND id IN (SELECT id FROM todo_state WHERE state = 'open') " ..
      "ORDER BY created_at, id", { name })
  if rows == nil then return nil, why end
  local found: mut {Todos.Todo} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = todo_of(row)
  end
  table.sort(found, function(a: Todos.Todo, b: Todos.Todo): boolean
    return Todos.score(a) > Todos.score(b)
  end)
  return found
end

local function short(text: string, most: integer): string
  local one = text:gsub("%s+", " ")
  if #one <= most then return one end
  return one:sub(1, most - 3) .. "..."
end

--- A brief for a new thread that works `items`, as Markdown: the goal, each item with what,
--- why, cost, evidence, fix idea and how to check it, and the rules for closing items.
--- @param name the cluster label or group name
--- @param items the items, best first
function Todos.brief(name: string, items: {Todos.Todo}): string
  local total = 0.0
  for _, item in ipairs(items) do
    total = total + Todos.score(item)
  end
  local title = name:gsub("%-", " ")
  local lines: mut {string} = {
    "# Brief: " .. title,
    "",
    "Work these " .. tostring(#items) .. " open `todo` items (total score " .. string.format("%.1f", total) ..
      "). They share one cause or one change, so plan one design first, then land it in as few PRs as you can.",
    "",
    "Start: `sh /mnt/project-files/ideas/bin/todo list --state open` and `cosmic todos show <title>` for the full text of each item.",
    "Before you work an item: `cosmic todos pick --by \"<your thread>\" <title>`. When a PR fixes it: `cosmic todos done --ref \"#PR\" <title>`.",
    "Log new problems you meet with `cosmic todos add` (a repeat is `cosmic todos seen`). Follow the project's instructions for tests, review and hand-off.",
    "",
    "## Items, best first",
    "",
  }
  for _, item in ipairs(items) do
    local blocked = ""
    if item.blocked_by ~= "" then blocked = " (blocked by " .. item.blocked_by .. ")" end
    lines[#lines + 1] = "### `" .. item.title .. "` (" .. item.kind .. ", impact " .. tostring(item.impact) ..
      ", effort " .. item.effort .. ")" .. blocked
    lines[#lines + 1] = "- What: " .. short(item.what, 420)
    if item.why ~= "" then lines[#lines + 1] = "- Why: " .. short(item.why, 300) end
    if item.cost ~= "" then lines[#lines + 1] = "- Cost: " .. short(item.cost, 240) end
    if item.evidence ~= "" then lines[#lines + 1] = "- Evidence: " .. short(item.evidence, 300) end
    if item.fix ~= "" then lines[#lines + 1] = "- Fix idea: " .. short(item.fix, 300) end
    if item.check_how ~= "" then
      lines[#lines + 1] = "- Done when: " .. short(item.check_how, 240)
    end
    if item.triage_note ~= "" then
      lines[#lines + 1] = "- Triage: " .. short(item.triage_note, 300)
    end
    lines[#lines + 1] = ""
  end
  return table.concat(lines, "\n")
end

--- How many sightings (`cosmic todos seen`) an item got after it was triaged: when this is not 0, its
--- impact may be out of date. 0 for an item that is not triaged.
--- @param todo the item
function Todos.fresh_sightings(todo: Todos.Todo): integer
  local at = todo.triaged_at
  if at == nil then return 0 end
  local count = 0
  for line in todo.evidence:gmatch("[^\n]+") do
    local stamp = line:match("^Seen again %(([^)]+)%)")
    if stamp ~= nil and stamp > at then count = count + 1 end
  end
  return count
end

--- Adds a sighting to an item's evidence: a flake that failed again, a
--- friction met again. Returns how many items it changed (0 when none has the title).
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param sighting when and where, 10 to 800 bytes
function Todos.seen(db: Sqlite.Handle, dir: string, title: string, sighting: string): (integer) | (nil, Failure)
  if #sighting < 10 or #sighting > 800 then
    return nil, Failure.new("--evidence is " .. plural.count(#sighting, "byte") .. "; give when and where in 10 to 800 of them")
  end
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return 0 end
  local ok, why = db:run("UPDATE todo SET evidence = evidence || char(10) || ?2 WHERE title = ?1",
    { title, "Seen again (" .. Todos.now() .. "): " .. sighting })
  if not ok then return nil, why end
  local count = db:changes()
  if count == 1 then
    local saved, bad = Todos.save(db, dir, title)
    if not saved then return nil, Failure.new(tostring(bad)) end
  end
  return count
end

--- Changes the fields of one item named in `changes` (any of "area", "source_thread",
--- "what", "why", "cost", "evidence", "fix", "check_how", "notes"), checks the result as `add` does,
--- and rewrites the file. Returns what is wrong with the result, with nothing changed,
--- or how many items it changed (0 when no item has the title).
--- @param db the database
--- @param dir the log's folder
--- @param title the item's title
--- @param changes the new value of each field to change, by field name
function Todos.edit(db: Sqlite.Handle, dir: string, title: string, changes: {string:string}): (Todos.Edited) | (nil, Failure)
  local there, unread = current(db, dir, title)
  if there == nil then return nil, unread end
  if not there then return { problems = {}, changed = 0 } end
  local found, why = Todos.find(db, title)
  if found == nil then return nil, why end
  local old = found[1]!
  local function pick(key: string, was: string): string
    local value = changes[key]
    if value == nil then return was end
    return value
  end
  local todo: Todos.Todo = {
    kind = old.kind, title = old.title, area = pick("area", old.area),
    source_thread = pick("source_thread", old.source_thread), what = pick("what", old.what),
    why = pick("why", old.why), cost = pick("cost", old.cost), evidence = pick("evidence", old.evidence),
    fix = pick("fix", old.fix), check_how = pick("check_how", old.check_how), notes = pick("notes", old.notes),
    created_at = old.created_at, picked_at = old.picked_at, picked_by = old.picked_by, done_at = old.done_at,
    done_ref = old.done_ref, dropped_at = old.dropped_at, dropped_why = old.dropped_why,
    verified_at = old.verified_at, verified_as = old.verified_as, verified_evidence = old.verified_evidence,
    group_name = old.group_name, impact = old.impact, effort = old.effort, triage_note = old.triage_note,
    triaged_at = old.triaged_at, part_of = old.part_of, blocked_by = old.blocked_by,
  }
  local problems = Todos.problems(todo)
  if #problems > 0 then return { problems = problems, changed = 0 } end
  local ok, bad = db:run("UPDATE todo SET area = ?2, source_thread = ?3, what = ?4, why = ?5, cost = ?6, " ..
      "evidence = ?7, fix = ?8, notes = ?9, check_how = ?10 WHERE title = ?1",
    { title, todo.area, todo.source_thread, todo.what, todo.why, todo.cost, todo.evidence, todo.fix, todo.notes,
      todo.check_how })
  if not ok then return nil, Failure.new(tostring(bad)) end
  local saved, trouble = Todos.save(db, dir, title)
  if not saved then return nil, Failure.new(tostring(trouble)) end
  return { problems = {}, changed = 1 }
end

--- The item as text, for a reader.
--- @param todo the item
function Todos.format(todo: Todos.Todo): string
  local lines: mut {string} = {
    todo.title .. "  [" .. todo.kind .. ", " .. Todos.state(todo) .. "]  " .. todo.created_at ..
      "  from " .. todo.source_thread,
    "  what: " .. todo.what,
  }
  local function field(label: string, value: string)
    if value ~= "" then lines[#lines + 1] = "  " .. label .. ": " .. value end
  end
  field("why", todo.why)
  field("cost", todo.cost)
  field("evidence", todo.evidence)
  field("fix", todo.fix)
  field("check", todo.check_how)
  local fresh = Todos.fresh_sightings(todo)
  if fresh > 0 then
    local stale = "  stale triage: " .. plural.count(fresh, "sighting") .. " since " .. (todo.triaged_at or "") ..
      "; triage again"
    lines[#lines + 1] = stale
  end
  field("part of", todo.part_of)
  field("blocked by", todo.blocked_by)
  field("code TODO", todo.code_ref or "")
  if todo.impact > 0 then
    local triage = "  triage: " .. todo.group_name .. ", impact " .. tostring(todo.impact) .. ", effort " ..
      todo.effort .. ", score " .. string.format("%.2f", Todos.score(todo)) ..
      (if todo.triage_note ~= "" then ": " .. todo.triage_note else "" end)
    lines[#lines + 1] = triage
  end
  field("notes", todo.notes)
  local verified = todo.verified_at
  if verified ~= nil then
    lines[#lines + 1] = "  verified: " .. verified .. " as " .. (todo.verified_as or "") .. ": " ..
      (todo.verified_evidence or "")
  end
  local picked, done, dropped = todo.picked_at, todo.done_at, todo.dropped_at
  if picked ~= nil then
    lines[#lines + 1] = "  picked: " .. picked .. " by " .. (todo.picked_by or "")
  end
  if done ~= nil then lines[#lines + 1] = "  done: " .. done .. " " .. (todo.done_ref or "") end
  if dropped ~= nil then
    lines[#lines + 1] = "  dropped: " .. dropped .. " because " .. (todo.dropped_why or "")
  end
  return table.concat(lines, "\n")
end

return Todos
