--- A D1 database: SQLite at Cloudflare, which many copies of a program share (`cosmic deploy --near`).
---
---     local db = assert(D1.named("DB"))
---     assert(db:run("INSERT INTO visits (path) VALUES (?1)", { "/" }))
---     local rows = assert(db:rows("SELECT count(*) FROM visits"))
---     print(rows[1]!:integer(1))
---
--- `cosmic deploy --near --d1 DB=<database id> cmd/hello` gives a Worker the database. On another machine set `DB` to
--- `https://api.cloudflare.com/client/v4/accounts/<account>/d1/database/<database id>`, and CLOUDFLARE_API_TOKEN to a token
--- that may edit D1.
---
--- Each call is a request over the network. There is no transaction that stays open between two: [`Database.batch`] runs
--- several statements as one. Values and rows are those of [`cosmic.sqlite`], but for integers past 2^53, which Cloudflare
--- rounds, so one as a parameter is refused.
--- @public

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.cloudflare.store")

--- A statement of a batch.
local record Statement
  --- One statement of SQL.
  sql: string
  --- The value of each `?N`, in order.
  params?: {Sqlite.Param}
end

--- What a statement did.
local record Done
  --- How many rows it inserted, changed or deleted.
  changes: integer
  --- The rowid of the last row inserted.
  last_insert_rowid: integer
end

--- How a query is run.
local record QueryOptions
  --- That a copy of the database near the program may answer, which may lack the latest changes, even the program's own:
  --- faster far from the database's own place, where read replication is on. The API of Cloudflare has no such copies.
  stale?: boolean
end

--- The largest whole number that JavaScript, and so Cloudflare, holds with every one below it.
local EXACT <const> = 9007199254740991

--- `param` as JSON has it, or nil and why it cannot go.
local function sent(param: Sqlite.Param): (Json.Value) | (nil, Failure)
  local held: (string | number | boolean)? = nil
  if param is string or param is number or param is boolean then
    held = param
  else
    local blob = param.blob
    if blob ~= nil then
      local bytes: mut {Json.Value} = {}
      for i = 1, #blob do
        bytes[#bytes + 1] = blob:byte(i)!
      end
      return Json.array(bytes)
    end
    held = param.integer or param.number or param.text
    if held == nil then return Json.null end
  end
  if held is boolean then return if held then 1 else 0 end end
  if held is integer and (held > EXACT or held < -EXACT) then
    return nil, Failure.new("d1: " .. tostring(held) .. " is past 2^53, where D1 rounds an integer: give it as text")
  end
  return held
end

--- `statement` as Cloudflare's API takes it.
local function asked(sql: string, params?: {Sqlite.Param}): ({string: Json.Value}) | (nil, Failure)
  local values: mut {Json.Value} = {}
  for _, param in ipairs(params or {}) do
    local value, why = sent(param)
    if value == nil then return nil, why end
    values[#values + 1] = value
  end
  return { sql = sql, params = Json.array(values) }
end

--- `value` of an answer as a cell.
local function cell(value: Json.Value): Sqlite.Value
  if value is string then return { text = value } end
  if value is integer then return { integer = value } end
  if value is number then return { number = value } end
  if value is boolean then return { integer = if value then 1 else 0 end } end
  local bytes = Json.array_of(value)
  if bytes == nil then return {} end
  local out: mut {string} = {}
  for i, byte in ipairs(bytes) do
    out[i] = string.char((Json.integer_of(byte) or 0) & 0xff)
  end
  return { blob = table.concat(out) }
end

--- What the database `at` answers to `body`: an entry for each statement.
local function ask(at: Store.Options, body: {string: Json.Value}, stale: boolean): ({Json.Value}) | (nil, Failure)
  local text, unsaid = Json.encode(body)
  if text == nil then return nil, Failure.new("d1: " .. tostring(unsaid)) end
  local reply, why = Store.ask("d1", at, { method = "POST", path = "/raw", label = "a query", body = text,
    headers = if stale then { ["X-Stale"] = "1" } else nil end })
  if reply == nil then return nil, why end
  local said, unread = Json.decode_object(reply.body, { null_value = Json.null })
  if said == nil then return nil, Failure.new("d1: the answer: " .. tostring(unread)) end
  local results = Json.array_of(said["result"])
  if results == nil then return nil, Failure.new("d1: the answer has no result") end
  return results
end

--- A database: see [`D1.named`].
local class Database
  --- Internal: how it is reached.
  at: Store.Options

  --- Runs one statement and returns its rows: a query, or an `INSERT ... RETURNING`.
  function rows(self, sql: string, params?: {Sqlite.Param}, options?: QueryOptions): (Sqlite.Rows) | (nil, Failure)
    local body, refused = asked(sql, params)
    if body == nil then return nil, refused end
    local results, why = ask(self.at, body, options ~= nil and options.stale == true)
    if results == nil then return nil, why end
    local first = Json.object_of(results[1])
    local held = Json.object_of(first and first["results"])
    local rows = Json.array_of(held and held["rows"])
    if rows == nil then return nil, Failure.new("d1: the answer has no rows") end
    -- SQLite makes the rows, so that they are what a query of a file gives.
    local maker, unmade = Sqlite.memory()
    if maker == nil then return nil, unmade end
    local _ <close> = maker
    local out: mut {Sqlite.Row} = {}
    for i, row in ipairs(rows) do
      local cells, marks: mut {Sqlite.Param}, mut {string} = {}, {}
      for j, value in ipairs(Json.array_of(row) or {}) do
        cells[j], marks[j] = cell(value), "?"
      end
      local made, why2 = maker:rows("SELECT " .. table.concat(marks, ", "), cells)
      if made == nil then return nil, why2 end
      out[i] = made[1]!
    end
    return out
  end

  --- Runs the statements in order in one transaction: all of them, or none where one fails.
  function batch(self, statements: {Statement}): ({Done}) | (nil, Failure)
    if #statements == 0 then return {} end
    local all: mut {Json.Value} = {}
    for _, statement in ipairs(statements) do
      local body, refused = asked(statement.sql, statement.params)
      if body == nil then return nil, refused end
      all[#all + 1] = body
    end
    local results, why = ask(self.at, { batch = Json.array(all) }, false)
    if results == nil then return nil, why end
    local out: mut {Done} = {}
    for i, result in ipairs(results) do
      local entry = Json.object_of(result)
      local meta = Json.object_of(entry and entry["meta"])
      out[i] = { changes = Json.integer_of(meta and meta["changes"]) or 0,
        last_insert_rowid = Json.integer_of(meta and meta["last_row_id"]) or 0 }
    end
    if #out ~= #statements then
      return nil, Failure.new("d1: the answer is of another count of statements")
    end
    return out
  end

  --- Runs one statement for what it does.
  function run(self, sql: string, params?: {Sqlite.Param}): (Done) | (nil, Failure)
    local done, why = self:batch({ { sql = sql, params = params } })
    if done == nil then return nil, why end
    return done[1]!
  end
end

local record D1
  --- How a database is reached: see [`D1.named`].
  type Options = Store.Options
  type Statement = Statement
  type Done = Done
  type QueryOptions = QueryOptions
  type Database = Database
end

--- The database whose address the variable `name` holds, or nil and why there is none: the variable is not set, or names
--- neither Cloudflare's API nor what `cosmic deploy --d1` gives. `env` is the environment: the process's when nil.
function D1.named(name: string, env?: {string:string}): (D1.Database) | (nil, Failure)
  local at, why = Store.named("d1", name, env)
  if at == nil then return nil, why end
  return D1.open(at)
end

--- The database at `at`. Nothing is asked of it yet.
function D1.open(at: D1.Options): D1.Database
  local database: Database = { at = at }
  return database
end

return D1
