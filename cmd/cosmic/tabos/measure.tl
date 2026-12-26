--- What the desktop measured of itself, in `measure.db` beside the files: what happened, and how long each kind of work
--- took. The page tells most of it (cmd/cosmic/static/desktop/measure.js), and whoever may use the desktop asks for it
--- in SQL (`desk measure`). It stays in this browser, and does not come along with `cosmic download` or `cosmic store`.
---
--- It holds words of the program's own alone: no line that was typed, no name of a host or of a file but a program's
--- (apps/NAME.tl), no text of an error, as each may be or hold a secret. [`Measures.take`] leaves out what has no such form.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local VerbHelp = require("cmd.cosmic.verb_help")

local type Object = {string: Json.Value}

--- How many rows each table keeps, the newest: about 5 MB in all. They are counted once in so many batches.
local EVENTS <const>, TIMES <const>, COUNTED_EVERY <const> = 20000, 20000, 50
--- How many rows an answer has, how many bytes and columns, and how long a query runs, as the tab's node does nothing else then.
local ROWS_MOST <const>, BYTES_MOST <const>, COLUMNS_MOST <const>, LIMIT <const> = 1000, 200000, 100, Clock.seconds(2)
--- How long a word is.
local WORD_MOST <const> = 80

--- A database of another version is dropped: what it holds is worth no step from one to the next.
local VERSION <const> = 1
local TABLES <const> = [==[
CREATE TABLE event (id INTEGER PRIMARY KEY, start INTEGER NOT NULL, at INTEGER NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, ms REAL, more TEXT NOT NULL);
CREATE INDEX kinds ON event (kind, id);
CREATE TABLE time (start INTEGER NOT NULL, hour INTEGER NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, under REAL NOT NULL,
  count INTEGER NOT NULL, failed INTEGER NOT NULL, total REAL NOT NULL, most REAL NOT NULL, PRIMARY KEY (start, hour, kind, name, under)) WITHOUT ROWID;
CREATE VIEW summary AS
  WITH bucket AS (SELECT kind, name, under, sum(count) AS count, sum(failed) AS failed, sum(total) AS total, max(most) AS most FROM time GROUP BY kind, name, under),
  upto AS (SELECT *, sum(count) OVER (PARTITION BY kind, name ORDER BY under) AS upto, sum(count) OVER (PARTITION BY kind, name) AS whole FROM bucket)
  SELECT kind, name, sum(count) AS count, sum(failed) AS failed, round(sum(total) / sum(count), 1) AS mean,
    round(min(min(CASE WHEN upto >= 0.5 * whole THEN under END), max(most)), 1) AS half_under, round(min(min(CASE WHEN upto >= 0.95 * whole THEN under END), max(most)), 1) AS most_under,
    round(max(most), 1) AS most, round(sum(total)) AS total
  FROM upto GROUP BY kind, name;
]==]

--- What `desk measure` gives with no query: what took the most time in all, and after it what may have waited for a person, for
--- the network or for one another.
local FIRST <const> = "SELECT * FROM summary ORDER BY kind IN ('program', 'call', 'ask', 'node'), total DESC LIMIT 60"

--- The calls of one kind of work that took less than `under` ms, and no less than half of that.
local record Bucket
  kind: string
  name: string
  under: number
  count: integer
  failed: integer
  total: number
  most: number
end

--- One thing that the tab's node did: its name, how long that took, and whether it did it.
local record Took
  name: string
  ms: number
  ok: boolean
end

--- What a query gave.
local record Answer
  rows: {Object}
  --- Whether there are more rows than these.
  more: boolean
end

--- The bucket of `ms`: the powers of two, from a quarter.
local function under(ms: number): number
  local at = 0.25
  while at < ms and at < 2 ^ 30 do
    at = at * 2
  end
  return at
end

--- `value` where it is a word that the program itself may have written, or nil: letters, digits and what stands between them.
local function word(value?: Json.Value): string?
  return if value is string and #value <= WORD_MOST and value:find("^[%w][%w ._:/+-]*$") ~= nil then value else nil end
end

--- What a program is called, by its first word, which a person typed: a verb of cosmic, or the path of a Teal file at home, or
--- else "other".
local function program(typed?: Json.Value): string
  local first = Json.string_of(typed) or ""
  local name = word((first:gsub("^/home/tab/", ""):gsub("^%./", ""))) or ""
  return if VerbHelp.commands[name] ~= nil or name:find("^[%w._/-]+%.tl$") ~= nil then name else "other" end
end

--- `more` with its numbers, its yes or no, and its words alone.
local function plain(more?: Json.Value): Object
  local out: mut {string: Json.Value} = {}
  for name, value in pairs(Json.object_of(more) or {}) do
    if word(name) == nil then continue end
    local said = word(value)
    if value is number or value is boolean then
      out[name] = value
    elseif said ~= nil then
      out[name] = said
    end
  end
  return out
end

local class Measures
  --- Where the database is, and the handle once something is kept.
  path: string
  mut db?: Sqlite.Handle
  --- The id of the event with which the page's present start began, 0 for none.
  mut start: integer
  mut batches: integer

  --- The database, made where there is none that can be used.
  function open(self): (Sqlite.Handle) | (nil, Failure)
    local there = self.db
    if there ~= nil then return there end
    -- What was measured last may be lost with the machine's power.
    local options: Sqlite.OpenOptions = { writable = true, synchronous = "off" }
    local db, why = Sqlite.open(self.path, options)
    local version = if db ~= nil then db:one("PRAGMA user_version") else nil end
    if db == nil or version == nil or version:integer(1) ~= VERSION then
      if db ~= nil then local _, _ = db:close() end
      for _, tail in ipairs({ "", "-journal" }) do
        local _, _ = Fs.remove(self.path .. tail)
      end
      db, why = Sqlite.open(self.path, options)
      if db == nil then return nil, why end
      local made, why2 = db:exec("BEGIN; " .. TABLES .. "PRAGMA user_version = " .. tostring(VERSION) .. "; COMMIT")
      if made == nil then
        local _, _ = db:close()
        return nil, why2
      end
    end
    local last, why3 = db:one("SELECT coalesce(max(id), 0) FROM event WHERE kind = 'start'")
    if last == nil then
      local _, _ = db:close()
      return nil, why3 or Failure.new("no measures")
    end
    self.db, self.start = db, last:integer(1)
    return db
  end

  --- Keeps what the page tells: `events`, in the order in which they happened, and `times`, which it has counted; and what the tab's
  --- node `took`. An event `start` begins what comes after it.
  function take(self, took: {Took}, events?: Json.Value, times?: Json.Value): (true) | (nil, Failure)
    local db, why = self:open()
    if db == nil then return nil, why end
    local start = self.start
    local ok, why2 = db:transact(function(): (true) | (nil, Failure)
      for _, value in ipairs(Json.array_of(events) or {}) do
        local one = Json.object_of(value) or {}
        local kind, name, at = word(one["kind"]), word(one["name"]), Json.integer_of(one["at"])
        if kind == nil or at == nil then continue end
        local known = if kind == "program" then program(one["name"]) else name or "other" end
        local more, unwritten = Json.encode(plain(one["more"]))
        if more == nil then return nil, unwritten end
        local done, why3 = db:run("INSERT INTO event (start, at, kind, name, ms, more) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
          { start, at, kind, known, Json.number_of(one["ms"]) or Sqlite.NULL, more })
        if done == nil then return nil, why3 end
        if kind == "start" then
          start = db:last_insert_rowid()
          done, why3 = db:run("UPDATE event SET start = id WHERE id = ?1", { start })
          if done == nil then return nil, why3 end
        end
      end
      local hour = (Clock.now_ns() // Clock.seconds(3600)) * 3600000
      local function count(one: Bucket): (true) | (nil, Failure)
        return db:run("INSERT INTO time VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9) ON CONFLICT DO UPDATE SET count = count + excluded.count, " ..
            "failed = failed + excluded.failed, total = total + excluded.total, most = max(most, excluded.most)",
          { start, hour, one.kind, one.name, one.under, one.count, one.failed, one.total, one.most })
      end
      for _, value in ipairs(Json.array_of(times) or {}) do
        local one = Json.object_of(value) or {}
        local kind, most = word(one["kind"]), Json.number_of(one["most"]) or 0
        if kind == nil then continue end
        local name = word(one["name"]) or "other"
        local done, why3 = count({ kind = kind, name = if kind == "program" then program(one["name"]) else name end, under = under(most), count = Json.integer_of(one["count"]) or 1,
          failed = Json.integer_of(one["failed"]) or 0, total = Json.number_of(one["total"]) or most, most = most })
        if done == nil then return nil, why3 end
      end
      for _, one in ipairs(took) do
        local done, why3 = count({ kind = "node", name = one.name, under = under(one.ms), count = 1, failed = if one.ok then 0 else 1 end, total = one.ms, most = one.ms })
        if done == nil then return nil, why3 end
      end
      return true
    end)
    if ok == nil then return nil, why2 end
    self.start = start
    self.batches = self.batches + 1
    if self.batches % COUNTED_EVERY ~= 1 then return true end
    -- Whole hours go, the oldest first.
    return db:exec(("DELETE FROM event WHERE id <= (SELECT max(id) FROM event) - %d; " ..
      "DELETE FROM time WHERE (start, hour) <= (SELECT start, hour FROM time ORDER BY start DESC, hour DESC LIMIT 1 OFFSET %d)"):format(EVENTS, TIMES))
  end

  --- What the query `sql` gives, or, with none, what took the most time. It can only read, and only this.
  function ask(self, sql?: string): (Answer) | (nil, Failure)
    -- There is a database then.
    local made, why = self:open()
    if made == nil then return nil, why end
    local opened, why2 = Sqlite.open(self.path, { reads_only = true })
    if opened == nil then return nil, why2 end
    local db <close> = opened
    -- That limit is for each row, and `began` for all.
    db:time_limit(LIMIT)
    -- Nor is there a value that is longer than the whole answer.
    local _, _ = db:limit("length", BYTES_MOST), db:limit("column", COLUMNS_MOST)
    local began = Clock.monotonic_ns()
    local prepared, why3 = db:prepare(sql or FIRST)
    if prepared == nil then return nil, why3 end
    local statement <close> = prepared
    local names = statement:names()
    local seen: mut {string: boolean} = {}
    for _, name in ipairs(names) do
      if seen[name] ~= nil then
        return nil, Failure.new("two columns have one name: give one another with AS")
      end
      seen[name] = true
    end
    local query, why4 = statement:query()
    if query == nil then return nil, why4 end
    local rows: mut {Object} = {}
    local size = 0
    for row in query:each() do
      if Clock.monotonic_ns() - began > LIMIT then
        return nil, Failure.new("the query takes too long: ask for less")
      end
      if #rows == ROWS_MOST then return { rows = rows, more = true } end
      local out: mut {string: Json.Value} = {}
      for i, name in ipairs(names) do
        local kind = row:kind(i)
        if kind == "null" then continue end
        size = size + #name + #(row:as_text(i) or "")
        if size > BYTES_MOST then
          if #rows == 0 then return nil, Failure.new("the first row is too long: ask for less") end
          return { rows = rows, more = true }
        end
        if kind == "integer" then
          out[name] = row:integer(i)
        elseif kind == "number" then
          out[name] = row:number(i)
        else
          out[name] = row:as_text(i) or "a blob"
        end
      end
      rows[#rows + 1] = out
    end
    local broke = query:failure()
    if broke ~= nil then return nil, broke end
    return { rows = rows, more = false }
  end
end

local record Measure
  type Measures = Measures
  type Took = Took
end

--- What was measured in the directory `dir`, which it opens once something is kept or asked.
function Measure.at(dir: string): Measures
  return { path = dir .. "/measure.db", db = nil, start = 0, batches = 0 }
end

return Measure
