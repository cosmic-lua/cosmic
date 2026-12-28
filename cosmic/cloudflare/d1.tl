--- A D1 database: SQLite at Cloudflare, which many copies of a program share.
---
---     local db = assert(D1.named("DB"))
---     assert(db:run("INSERT INTO visits (path) VALUES (?1)", { "/" }))
---     local rows = assert(db:rows("SELECT count(*) FROM visits"))
---     print(rows[1]!:integer(1))
---
--- `d1 = { DB = "notes" }` in the project's `cmd/deploy` ([`cosmic.cloudflare`]) gives a Worker the database. On another machine set `DB` to
--- `https://api.cloudflare.com/client/v4/accounts/<account>/d1/database/<database id>`, and CLOUDFLARE_API_TOKEN to a token
--- that may edit D1.
---
--- Each call is a request over the network. There is no transaction that stays open between two: [`Database.batch`] runs
--- several statements as one. A parameter is of the type that it has in [`cosmic.sqlite`],
--- and a blob has 1 MB at most: it goes as hex, and D1 takes 2 MB. A row comes through JavaScript: an
--- integer past 2^53 is rounded, so read it with `CAST(id AS TEXT)`; a REAL with no fraction is an integer; an infinite one is NULL.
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

--- `param` as text, and what makes its value of that text in SQL, where `@` is its place. JSON and JavaScript have one kind of
--- number, so 7 would be kept as 7.0 in a column with no type or one of text. The `+` leaves the value with no affinity, as
--- that of a parameter has none.
local function sent(param: Sqlite.Param): (string, string)
  local held: (string | number | boolean)? = nil
  if param is string or param is number or param is boolean then
    held = param
  else
    local blob = param.blob
    if blob ~= nil then return Codec.hex(blob), "unhex(@)" end
    held = param.integer or param.number or param.text
  end
  -- SQLite holds a number that is none as NULL too.
  if held == nil or held ~= held then return "", "nullif(@, '')" end
  if held is string then return held, "@" end
  if held is boolean then return if held then "1" else "0" end, "(+CAST(@ AS INTEGER))" end
  if held is integer then return tostring(held), "(+CAST(@ AS INTEGER))" end
  local text = if held == math.huge then "9e999" elseif held == -math.huge then "-9e999" else string.format("%.17g", held) end
  return text, "(+CAST(@ AS REAL))"
end

--- What ends a part of SQL that starts so and is no code.
local ENDS <const>: {string:string} = { ["'"] = "'", ['"'] = '"', ["`"] = "`", ["["] = "]", ["-"] = "\n", ["/"] = "*/" }

--- `statement` as Cloudflare's API takes it, or nil and why it cannot go: it is more than one, which the API and a Worker would
--- answer differently.
local function asked(sql: string, params?: {Sqlite.Param}): ({string: Json.Value}) | (nil, Failure)
  local values, makers: mut {Json.Value}, mut {string} = {}, {}
  for i, param in ipairs(params or {}) do
    values[i], makers[i] = sent(param)
  end
  local out: mut {string} = {}
  -- The code since the last `;`, and whether the statement, a trigger, has others in it.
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
      -- One with no number is the next after the highest so far.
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
        -- The one that a trigger ends with is after its END alone.
        ended = ended or not trigger or text:find("^END ?$") ~= nil
        piece = {}
      end
      out[#out + 1] = mark
      at = stop + 1
    end
  end
  return { sql = table.concat(out), params = Json.array(values) }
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
      return nil, Failure.new("d1: the answer has a different count of statements, and they may have run")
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
--- neither Cloudflare's API nor what [`cosmic.cloudflare`] gives a Worker. `env` is the environment: the process's when nil.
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
