--- Reads the stamps carried by the running binary's database. Stamps are identities that startup would otherwise
--- recompute from the same rows every time. The build that wrote the database computed them once and stored them as
--- `meta` rows ([`internal.build.stamps`] lists and fills them).
---
--- Invariant: any stamp that `read` returns equals the value this binary would compute from its own database. Two
--- checks enforce this:
---
--- - [`internal.build.stamps`] writes stamps only when the code computing them matches the code the database carries,
---   so this binary's code computes the same values from the same rows.
--- - `read` returns a stamp only when the database's `stamp_of` row matches the digest of the rows the stamps were
---   computed from (`content`), recomputed here. A database holding stamps made for other rows returns no stamps, and
---   the caller computes the value as it would without a stamp.
---
--- `read` queries only the binary's own database, regardless of what is attached ahead of it (a project's projection
--- names another binary).
---
--- Setting COSMIC_STAMPS=0 makes `read` return no stamps from the binary's own database, so each caller computes its
--- value. This supports the test that checks a run reaches the same keys either way
--- (internal/build/sandboxed_verdicts_test.tl), and helps tell whether a stamp is at fault. A sealed test worker does
--- not see COSMIC_STAMPS and still reads the stamps its runner carried into its database
--- ([`internal.build.test_key`]'s `sealed_stamps`).

local Env = require("cosmic.env")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local StampRows = require("internal.cosmic.stamp_rows")
local Warm = require("lang.warm")
local artifact = require("internal.build.artifact")

local record stamp
  --- The row that binds a database's stamps to its rows (`content`).
  of: string

  --- Returns the digest of the rows in `db` that its stamps depend on: the compiler that compiled `db` and the
  --- runtime basis (`meta`), each module by its kind and source hash, each declaration by its source, and what each
  --- module and declaration requires. A module's bytecode and stub follow from its source and that compiler. Returns
  --- nil and an error message if `db` cannot be read.
  content: function(db: Sqlite.Handle): string?, string

  --- Returns SQL that joins the rows of `tbl`, each evaluated by `expr` ([`internal.cosmic.stamp_rows`]'s `joined`).
  joined: function(expr: string, tbl: string, order: string, where?: string): string

  --- Returns the stamp `key` from `db` (defaults to the running binary's own database). Returns nil if `db` holds no
  --- such stamp or if its stamps do not match its rows. Stamps from the running binary's database are read once per
  --- process, and COSMIC_STAMPS=0 causes this function to return nil for all of them.
  read: function(key: string, db?: Sqlite.Handle): string?

  --- Returns a map of each key in `keys` that `db` holds for its own rows, omitting keys not present. Checking that
  --- the stamps match the rows digests every module, so [`read_all`] does it once for all of `keys` instead of once per
  --- key as `read` does.
  read_all: function(keys: {string}, db: Sqlite.Handle): {string:string}

  --- Returns true if the running binary's database carries stamps that match its own rows, regardless of
  --- COSMIC_STAMPS. Reading a stamp depends on this check.
  carried: function(): boolean

  --- Returns the `meta` row `key` of the running binary's database as its build wrote it, regardless of COSMIC_STAMPS
  --- and without checking that the stamps match the rows (which digests every module). Returns nil if the row is
  --- missing or empty.
  ---
  --- Use this only to tell whether the tool must be rewritten ([`internal.build.fresh_tool`]) or to find the last
  --- good run of a file ([`internal.build.run_stamp`]'s `tool_as_written`), where a stamp from other rows reflects
  --- the tool it came from, or after [`stamp.carried`] has returned true. Code that keys a result uses [`stamp.read`].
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

--- Returns the value of `db`'s `meta` row `key`, or nil if missing.
local function meta_of(db: Sqlite.Handle, key: string): string?
  local rows, _ = db:rows("SELECT value FROM meta WHERE key = ?1", { { text = key } })
  if rows == nil then return nil end
  local row = rows[1]
  if row == nil then return nil end
  -- A meta value is a blob column of any type a binary wrote.
  return row:as_text(1)
end

--- Returns true if `db`'s stamps match its rows.
local function bound(db: Sqlite.Handle): boolean
  local of = meta_of(db, stamp.of)
  if of == nil or of == "" then return false end
  local content, _ = stamp.content(db)
  return content ~= nil and content == of
end

--- Stamps from the running binary's database read by this process: whether they match the binary's rows (nil until
--- checked), and each stamp read ("" for a missing stamp).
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

-- Checking whether the stamps match the rows digests every module in the database, so a forking test worker computes
-- it once for all of its copies.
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
      -- `stamp_extras` holds a row for each module and declaration. Its reader ([`internal.build.test_key`]'s
      -- `library_digest`) uses it only to key a run, so this records no read.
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
