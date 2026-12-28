--- The stamps the running binary's database carries: identities a start
--- would otherwise work out again from the same rows every time, which
--- the build that wrote the database worked out once and kept as `meta`
--- rows ([`internal.build.stamps`] names them and fills them).
---
--- The invariant: a stamp `read` returns is the value this binary would
--- work out from its own database. Two things hold it:
---
--- - [`internal.build.stamps`] writes stamps only where the code that works them
---   out is the code the database carries, so this binary's code would
---   work out the same from the same rows.
--- - `read` returns a stamp only where the database's `stamp_of` row is
---   the digest of the rows the stamps were worked out from
---   (`content`), taken again here. A database that came to hold stamps
---   made for other rows gives none, and the caller works the value
---   out as it would with no stamp.
---
--- `read` asks the binary's own database and no other, whatever is
--- attached ahead of it: a project's projection names another binary.
---
--- COSMIC_STAMPS=0 has `read` return none of the binary's own, so each
--- caller works its value out: for the test that holds a run to reaching
--- the same keys either way (internal/build/sandboxed_verdicts_test.tl), and for
--- telling whether a stamp is at fault. A sealed test worker, which does
--- not see it, still reads the stamps its runner carried into its database
--- ([`internal.build.test_key`]'s `sealed_stamps`).

local Env = require("cosmic.env")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local StampRows = require("internal.cosmic.stamp_rows")
local Warm = require("internal.build.warm")
local artifact = require("internal.build.artifact")

local record stamp
  --- The row that binds a database's stamps to its rows (`content`).
  of: string

  --- The digest of the rows of `db` its stamps are functions of: which
  --- compiler compiled it and the runtime basis (`meta`), each module by
  --- its kind and the hash of its source, each declaration by its source,
  --- and what each module and declaration requires. A module's bytecode
  --- and stub follow from its source and that compiler. Nil and why where
  --- `db` cannot be read.
  content: function(db: Sqlite.Handle): string?, string

  --- SQL for the rows of `tbl` each as `expr` reads it, joined ([`internal.cosmic.stamp_rows`]'s `joined`).
  joined: function(expr: string, tbl: string, order: string, where?: string): string

  --- The stamp `key` of `db`, by default the running binary's own
  --- database: nil where it holds none, or where its stamps are not of
  --- its rows. The binary's own are read once a process, and none of them
  --- is returned under COSMIC_STAMPS=0.
  read: function(key: string, db?: Sqlite.Handle): string?

  --- Each of `keys` that `db` holds of its own rows, by key; one it does
  --- not hold is left out. Binding the stamps to the rows digests every
  --- module, so it is done once for all of `keys`, where `read` does it
  --- for each.
  read_all: function(keys: {string}, db: Sqlite.Handle): {string:string}

  --- Whether the running binary's database carries stamps of its own
  --- rows, whatever COSMIC_STAMPS says: what a read of one rests on.
  carried: function(): boolean

  --- The `meta` row `key` of the running binary's database as its build wrote it, whatever COSMIC_STAMPS says, and
  --- without the check that the stamps are of its rows, which digests every module: nil for none, or an empty one.
  --- Only for telling whether the tool is to be written again ([`internal.build.fresh_tool`]), and for finding the last
  --- good run of a file ([`internal.build.run_stamp`]'s `tool_as_written`), where a stamp of other rows gives
  --- the answer of the tool that it is of; what keys a result reads [`stamp.read`].
  written: function(key: string): string?
end

stamp.of = StampRows.of

stamp.joined = StampRows.joined

local content_sql <const> = StampRows.content

function stamp.content(db: Sqlite.Handle): string?, string
  local rows, trouble = db:rows(content_sql)
  if rows == nil then return nil, tostring(trouble) end
  local row = rows[1]
  if row == nil then return nil, "the digest of a database's rows returned no row" end
  return row:text(1), ""
end

--- The value of `db`'s `meta` row `key`, or nil for none.
local function meta_of(db: Sqlite.Handle, key: string): string?
  local rows, _ = db:rows("SELECT value FROM meta WHERE key = ?1", { { text = key } })
  if rows == nil then return nil end
  local row = rows[1]
  if row == nil then return nil end
  -- A meta value is a blob column of any type a binary wrote.
  return row:as_text(1)
end

--- Whether `db`'s stamps are of its rows.
local function bound(db: Sqlite.Handle): boolean
  local of = meta_of(db, stamp.of)
  if of == nil or of == "" then return false end
  local content, _ = stamp.content(db)
  return content ~= nil and content == of
end

--- What this process has read of the binary's own stamps: whether they
--- are of its rows (nil until asked), and each one read, "" for none.
local record Own
  mut bound: boolean?
  read: mut {string:string}
end

local own: Own = { bound = nil, read = {} }

function stamp.carried(): boolean
  local is_bound = own.bound
  if is_bound == nil then
    local databases = Store.databases()
    local binary = databases[#databases]
    -- Checked as a read of no module ([`Store.stamped`]), so a test's key can hold only the modules it read.
    is_bound = binary ~= nil and Store.stamped()
    own.bound = is_bound
  end
  return is_bound
end

function stamp.written(key: string): string?
  local databases = Store.databases()
  local binary = databases[#databases]
  if binary == nil then return nil end
  local value = meta_of(binary, key)
  return if value ~= "" then value else nil end
end

-- Whether the stamps are of the rows digests every module of the database: a forking test worker works it out once,
-- for each of its copies.
Warm.add(function() local _ = stamp.carried() end)

function stamp.read_all(keys: {string}, db: Sqlite.Handle): {string:string}
  local out: mut {string:string} = {}
  if not bound(db) then return out end
  for _, key in ipairs(keys) do
    local held = meta_of(db, key)
    if held ~= nil and held ~= "" then out[key] = held end
  end
  return out
end

function stamp.read(key: string, db?: Sqlite.Handle): string?
  if db ~= nil then
    return stamp.read_all({ key }, db)[key]
  end
  if Env.read("COSMIC_STAMPS") == "0" then return nil end
  local read = own.read[key]
  if read ~= nil then return if read ~= "" then read else nil end end
  local value: string? = nil
  if stamp.carried() then
    local databases = Store.databases()
    local binary = databases[#databases]
    if binary ~= nil then
      -- `stamp_extras` holds a row of each module and declaration, which its reader only names a run's keys by
      -- ([`internal.build.test_key`]'s `library_digest`), so it is told as no read.
      local _ = artifact.read_as(if key == "stamp_extras" then {} else { "meta " .. key } end, function(): boolean
        value = meta_of(binary, key)
        return value ~= nil
      end)
    end
    -- `stamp_of` stands for every module's rows.
    if value ~= nil and key == stamp.of then Store.reads({}, "it read the program's " .. key) end
  end
  if value == "" then value = nil end
  own.read[key] = value or ""
  return value
end

return stamp
