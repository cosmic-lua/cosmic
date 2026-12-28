--- A D1 database: SQLite at Cloudflare, which many copies of a program share.
---
---     local db = assert(D1.named("DB"))
---     assert(db:run("INSERT INTO visits (path) VALUES (?1)", { "/" }))
---     local rows = assert(db:rows("SELECT count(*) FROM visits"))
---     print(rows[1]!:integer(1))
---
--- `d1 = { DB = "notes" }` in the project's `cmd/deploy` ([`cosmic.cloudflare`]) gives a Worker the database. On
--- another machine, set `DB` to `https://api.cloudflare.com/client/v4/accounts/<account>/d1/database/<database id>`
--- and CLOUDFLARE_API_TOKEN to a token that can edit D1.
---
--- Each call is a network request. Transactions cannot span calls; use [`Database.batch`] to run several statements
--- as one. Parameters use the same types as [`cosmic.sqlite`]. A blob is at most 1 MB because it is sent as hex and
--- D1 accepts up to 2 MB.
---
--- Rows pass through JavaScript, which affects values:
---
--- - An integer past 2^53 is rounded; read it with `CAST(id AS TEXT)`.
--- - A REAL with no fractional part becomes an integer.
--- - An infinite REAL becomes NULL.
--- @public

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.cloudflare.store")

--- A statement of a batch.
local record Statement
  --- One statement of SQL.
  sql: string
  --- The value of each `?N`, or of each `?` in turn.
  params?: {Sqlite.Param}
end

--- The result of a statement.
local record Done
  --- How many rows it inserted, changed or deleted.
  changes: integer
  --- The rowid of the last row inserted.
  last_insert_rowid: integer
end

--- How a query is run.
local record QueryOptions
  --- When true, a nearby copy of the database may serve the query. That copy may lack the latest changes, including
  --- the program's own. It is faster far from the database when read replication is on. Cloudflare's API has no such
  --- copies.
  stale?: boolean
end

--- Returns `param` as text and a SQL expression that reconstructs its value, with `@` as the parameter placeholder.
--- JSON and JavaScript have only one number type, so 7 would be stored as 7.0 in a typeless or text column. The `+`
--- removes affinity from the cast value, matching a bound parameter.
local function sent(param: Sqlite.Param): (string, string)
  local held: (string | number | boolean)? = nil
  if param is string or param is number or param is boolean then
    held = param
  else
    local blob = param.blob
    if blob ~= nil then return Codec.hex(blob), "unhex(@)" end
    held = param.integer or param.number or param.text
  end
  -- SQLite stores NaN as NULL too.
  if held == nil or held ~= held then return "", "nullif(@, '')" end
  if held is string then return held, "@" end
  if held is boolean then return if held then "1" else "0" end, "(+CAST(@ AS INTEGER))" end
  if held is integer then return tostring(held), "(+CAST(@ AS INTEGER))" end
  local text = if held == math.huge then "9e999" elseif held == -math.huge then "-9e999" else string.format("%.17g", held) end
  return text, "(+CAST(@ AS REAL))"
end

--- Closing delimiter for each SQL string, quoted identifier, or comment opener.
local ENDS <const>: {string:string} = { ["'"] = "'", ['"'] = '"', ["`"] = "`", ["["] = "]", ["-"] = "\n", ["/"] = "*/" }

--- Returns `statement` as Cloudflare's API expects it, or nil and a failure if it has more than one statement. The
--- API and a Worker handle multiple statements differently.
local function asked(sql: string, params?: {Sqlite.Param}): ({string: Json.Value}) | (nil, Failure)
  local values, makers: mut {Json.Value}, mut {string} = {}, {}
  for i, param in ipairs(params or {}) do
    values[i], makers[i] = sent(param)
  end
  local out: mut {string} = {}
  -- SQL text since the last `;`, and whether the statement is a trigger (which can contain inner statements).
  local piece: mut {string} = {}
  local at, last, ended, trigger = 1, 0, false, false
  while at <= #sql do
    local stop = sql:find("['\"`%[%-/?;]", at) or (#sql + 1)
    local code = sql:sub(at, stop - 1)
    local mark = sql:sub(stop, stop)
    local two = sql:sub(stop, stop + 1)
    local comment = two == "--" or two == "/*"
    if ended and (code:find("%S") ~= nil or (mark ~= "" and mark ~= ";" and not comment)) then
      return nil, Failure.new("d1: the SQL has more than one statement: give each to `Database.batch`")
    end
    if (" " .. code):find("[^%w_$][:@$][%a_]") ~= nil then
      return nil, Failure.new("d1: the SQL has a parameter with a name: write `?1` for the first value")
    end
    out[#out + 1] = code
    piece[#piece + 1] = code
    piece[#piece + 1] = if mark == ";" then "" elseif comment then " " else mark end
    if mark == "?" then
      local digits = sql:match("^%d+", stop + 1) or ""
      -- An unnumbered `?` takes the index after the highest seen so far.
      local place = if digits == "" then last + 1 else math.tointeger(tonumber(digits)) or 0 end
      last = math.max(last, place)
      local maker = makers[place] or "@"
      out[#out + 1] = (maker:gsub("@", "?" .. digits))
      at = stop + 1 + #digits
    elseif comment or (mark ~= "" and mark ~= "-" and mark ~= "/" and mark ~= ";") then
      local over = ENDS[mark]!
      local _, final = sql:find(over, stop + (if comment then 2 else 1 end), true)
      final = final or #sql
      out[#out + 1] = sql:sub(stop, final)
      at = final + 1
    else
      if mark == ";" then
        local text = table.concat(piece):upper():gsub("%s+", " "):gsub("^ ", "")
        trigger = trigger or (text:gsub("^CREATE TEMP(O?R?A?R?Y?) ", "CREATE ")):find("^CREATE TRIGGER ") ~= nil
        -- The semicolon that ends a trigger follows END alone.
        ended = ended or not trigger or text:find("^END ?$") ~= nil
        piece = {}
      end
      out[#out + 1] = mark
      at = stop + 1
    end
  end
  return { sql = table.concat(out), params = Json.array(values) }
end

--- Converts a JSON `value` from a query response into a SQLite cell value.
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

--- Sends `body` to the database `at` and returns one result entry per statement, or nil and a failure.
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
    -- Build the rows through SQLite so they match what a local file query returns.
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

  --- Runs `statements` in order in one transaction: all succeed, or none take effect if any fails.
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
      return nil, Failure.new("d1: the answer has a different count of statements, and they may have run")
    end
    return out
  end

  --- Runs one statement and returns its result.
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

--- Returns the database whose address is in the environment variable `name`. Fails if `name` is unset or names
--- neither Cloudflare's API nor what [`cosmic.cloudflare`] gives a Worker. Uses `env` when given, or the process
--- environment when nil.
function D1.named(name: string, env?: {string:string}): (D1.Database) | (nil, Failure)
  local at, why = Store.named("d1", name, env)
  if at == nil then return nil, why end
  return D1.open(at)
end

--- Returns a handle to the database at `at` without contacting it.
function D1.open(at: D1.Options): D1.Database
  local database: Database = { at = at }
  return database
end

return D1
