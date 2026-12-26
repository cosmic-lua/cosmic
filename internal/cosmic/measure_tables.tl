--- Internal: the database that measures are kept in, of a program (cosmic.measure) and of the desktop
--- (cmd/cosmic/tabos/measure.tl): what happened, and how long each kind of work took.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")

--- How many rows each table keeps, the newest: about 5 MB in all.
local EVENTS <const>, TIMES <const> = 20000, 20000

--- A database of another version is dropped or refused: what it holds is worth no step from one to the next.
local VERSION <const> = 1
--- By which a file is known to be one of these: "meas".
local MARK <const> = 0x6d656173
local TABLES <const> = [==[
CREATE TABLE IF NOT EXISTS event (id INTEGER PRIMARY KEY, start INTEGER NOT NULL, at INTEGER NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, ms REAL, more TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS kinds ON event (kind, id);
CREATE TABLE IF NOT EXISTS time (start INTEGER NOT NULL, hour INTEGER NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, under REAL NOT NULL,
  count INTEGER NOT NULL, failed INTEGER NOT NULL, total REAL NOT NULL, most REAL NOT NULL, PRIMARY KEY (start, hour, kind, name, under)) WITHOUT ROWID;
CREATE VIEW IF NOT EXISTS summary AS
  WITH bucket AS (SELECT kind, name, under, sum(count) AS count, sum(failed) AS failed, sum(total) AS total, max(most) AS most FROM time GROUP BY kind, name, under),
  upto AS (SELECT *, sum(count) OVER (PARTITION BY kind, name ORDER BY under) AS upto, sum(count) OVER (PARTITION BY kind, name) AS whole FROM bucket)
  SELECT kind, name, sum(count) AS count, sum(failed) AS failed, round(sum(total) / sum(count), 3) AS mean,
    round(min(min(CASE WHEN upto >= 0.5 * whole THEN under END), max(most)), 3) AS half_under, round(min(min(CASE WHEN upto >= 0.95 * whole THEN under END), max(most)), 3) AS most_under,
    round(max(most), 3) AS most, round(sum(total), 1) AS total
  FROM upto GROUP BY kind, name;
]==]

--- The calls of one kind of work that took less than `under` ms, and no less than half of that.
local record Bucket
  kind: string
  name: string
  under: number
  mut count: integer
  mut failed: integer
  mut total: number
  mut most: number
end

--- One thing that happened.
local record Event
  --- When, in ms since 1970.
  at: integer
  kind: string
  name: string
  ms?: number
  more: {string: Json.Value}
end

local record MeasureTables
  type Bucket = Bucket
  type Event = Event
end

--- The bucket of `ms`: the powers of two, from about a microsecond.
function MeasureTables.under(ms: number): number
  local at = 2.0 ^ -10
  while at < ms and at < 2 ^ 30 do
    at = at * 2
  end
  return at
end

--- The database at `path`, made where there is none. One that holds something else is refused, or, where `anew`, removed.
function MeasureTables.open(path: string, anew: boolean): (Sqlite.Handle) | (nil, Failure)
  -- What was measured last may be lost with the machine's power.
  local options: Sqlite.OpenOptions = { writable = true, synchronous = "off", busy_timeout_ns = Clock.seconds(2) }
  local db, why = Sqlite.open(path, options)
  local held = if db ~= nil then db:one("SELECT (SELECT user_version FROM pragma_user_version), (SELECT count(*) FROM sqlite_schema), (SELECT application_id FROM pragma_application_id)") else nil end
  if db ~= nil and held ~= nil and held:integer(1) == VERSION and held:integer(3) == MARK then
    return db
  end
  if db == nil or held == nil or held:integer(2) > 0 or held:integer(1) > 0 then
    if db ~= nil then local _, _ = db:close() end
    if not anew then
      return nil, why or Failure.new(path .. " holds something else than measures: name another file")
    end
    for _, tail in ipairs({ "", "-journal" }) do
      local _, _ = Fs.remove(path .. tail)
    end
    db, why = Sqlite.open(path, options)
    if db == nil then return nil, why end
  end
  -- Another process may make them at the same time.
  local made, why2 = db:exec("BEGIN IMMEDIATE; " .. TABLES .. "PRAGMA user_version = " .. tostring(VERSION) .. "; PRAGMA application_id = " .. tostring(MARK) .. "; COMMIT")
  if made == nil then
    local _, _ = db:close()
    return nil, why2
  end
  return db
end

--- Keeps `event` as one of the start `start`, and gives its id. One of the kind "start" begins a start of its own.
function MeasureTables.event(db: Sqlite.Handle, start: integer, event: Event): (integer) | (nil, Failure)
  local more, unwritten = Json.encode(event.more)
  if more == nil then return nil, unwritten end
  local done, why = db:run("INSERT INTO event (start, at, kind, name, ms, more) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    { start, event.at, event.kind, event.name, event.ms or Sqlite.NULL, more })
  if done == nil then return nil, why end
  local id = db:last_insert_rowid()
  if event.kind == "start" then
    done, why = db:run("UPDATE event SET start = id WHERE id = ?1", { id })
    if done == nil then return nil, why end
  end
  return id
end

--- Adds the calls of `one` to what the start `start` has of this hour.
function MeasureTables.count(db: Sqlite.Handle, start: integer, one: Bucket): (true) | (nil, Failure)
  local hour = (Clock.now_ns() // Clock.seconds(3600)) * 3600000
  return db:run("INSERT INTO time VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9) ON CONFLICT DO UPDATE SET count = count + excluded.count, " ..
      "failed = failed + excluded.failed, total = total + excluded.total, most = max(most, excluded.most)",
    { start, hour, one.kind, one.name, one.under, one.count, one.failed, one.total, one.most })
end

--- Drops the oldest rows past those that are kept: whole hours of `time`, and never the newest.
function MeasureTables.trim(db: Sqlite.Handle): (true) | (nil, Failure)
  return db:exec(("DELETE FROM event WHERE id <= (SELECT max(id) FROM event) - %d; " ..
    "DELETE FROM time WHERE hour < (SELECT hour FROM time ORDER BY hour DESC LIMIT 1 OFFSET %d)"):format(EVENTS, TIMES))
end

return MeasureTables
