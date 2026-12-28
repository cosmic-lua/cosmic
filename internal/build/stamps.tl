--- Computes and writes the stamps a tool's database carries (`fill`). Stamps are identities that every tool startup
--- would otherwise recompute from its own rows; [`internal.build.stamp`] reads them instead.
---
--- - `stamp_coded`: the compiler code identity ([`code_identity.code_of`]), used to key compilations and to compare
---   against the database's compiler at startup.
--- - `stamp_analyzer`: the analyzer's identity ([`importer.analyzer_identity`]), used to key parses.
--- - `stamp_harness`: the test harness digests ([`test_key.harness`]), included in every verdict key.
--- - `stamp_extras`: the rows used to digest the modules and declarations a tree lacks ([`test_key.extras_rows`]),
---   included in every test key.
---
--- Each stamp is computed from the database being written using the same function that computes it at startup,
--- passing that database instead of the running binary's. A stamp therefore matches what the tool carrying the
--- database would compute, provided the code computing it here matches the code in that database. `fill` writes
--- stamps only when that holds ([`same_code`]): a boot runs the tree's own code, and a tool writes the database of a
--- tree whose stamping code matches its own. [`fill_own`] skips this check and is for a tool known to carry the
--- tree's code. A stale tool whose stamping code differs from the tree writes no stamps; the tool it wrote finds no
--- stamps and rewrites its database itself ([`internal.build.reboot`]'s `unsettled`).

local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local type Failure = require("cosmic.failure")
local type CodeHash = require("internal.build.code_hash")
local code_identity = require("internal.build.code_identity")
local Stamp = require("internal.build.stamp")
local importer = require("internal.build.importer")
local test_key = require("internal.build.test_key")

local record stamps
  --- Writes the stamps of `db`'s own rows and the binding row ([`Stamp.content`]) into `db`'s `meta` table, replacing
  --- any existing stamps. Writes no stamps if the stamping code carried by `running` (defaults to the running
  --- binary's own database) does not match the stamping code in `db`. Any stamp that cannot be computed is omitted. A
  --- process with no database (a boot) runs the code of the tree it is writing. Returns false and an error message if
  --- `db` cannot be written.
  fill: function(db: Sqlite.Handle, running?: Sqlite.Handle): boolean, string

  --- Like [`stamps.fill`], for a caller that knows this process runs the code `db` carries, such as a tool rewriting
  --- its own tree's database ([`internal.build.reboot`]). The `stamper` recorded by each database may still differ
  --- when a stale tool wrote the running binary using an older `stamper` definition.
  fill_own: function(db: Sqlite.Handle): boolean, string
end

--- Returns true if `db` carries this module, the code that computes its stamps.
local function carries_stamper(db: Sqlite.Handle): boolean
  local rows, _ = db:rows("SELECT 1 FROM modules WHERE path = 'internal.build.stamps'")
  return rows ~= nil and rows[1] ~= nil
end

--- Returns the `meta` value for `key` in `db`, or nil if missing.
local function meta_of(db: Sqlite.Handle, key: string): string?
  local rows, _ = db:rows("SELECT value FROM meta WHERE key = ?1", { { text = key } })
  local row = if rows ~= nil then rows[1] else nil end
  if row == nil then return nil end
  return row:as_text(1)
end

--- Returns true if the stamping code in `db` matches the stamping code in `binary`, comparing the `stamper` identity
--- recorded by each ([`identity.Identities`]'s `stamper`). That identity is computed from code text, so a comment
--- edit leaves them equal. Returns false if either database records no `stamper`.
local function same_code(db: Sqlite.Handle, binary: Sqlite.Handle): boolean
  local wanted, carried = meta_of(db, "stamper"), meta_of(binary, "stamper")
  return wanted ~= nil and wanted == carried
end

--- What a walk over `db`'s sources found that leaves its stamps unknown.
local record Reading
  mut withheld: boolean
end

--- Returns the source of the module or declaration `name` in `db`, matching [`Store.source`] for the running binary:
--- declarations take precedence over modules, and missing names return nil. Marks `reading` if a row is held without
--- its source.
local function source_of(db: Sqlite.Handle, reading: Reading, name: string): string?
  for _, table_name in ipairs({ "decls", "modules" }) do
    local rows, _ = db:rows("SELECT length(source), inflate(source) FROM " .. table_name ..
        " WHERE path = ?1", { { text = name } })
    local row = if rows ~= nil then rows[1] else nil end
    if row ~= nil then
      if row:integer(1) == 0 then
        reading.withheld = true
        return nil
      end
      return row:blob(2)
    end
  end
  return nil
end

--- Returns the modules that `name` requires in `db`, matching [`Store.requires`] for the running binary.
local function requires_of(db: Sqlite.Handle, name: string): {string}
  local rows, _ = db:rows("SELECT requires FROM imports WHERE path = ?1 ORDER BY requires",
    { { text = name } })
  local names: mut {string} = {}
  for _, row in ipairs(rows or {}) do
    names[#names + 1] = row:text(1)
  end
  return names
end

--- Returns `db`'s harness formatted for its stamp. The lines are its digest, its store salt, and then each module's
--- name and digest in the order of `names`.
local function harness_text(harness: test_key.Harness): string
  local lines: mut {string} = { harness.digest, harness.store_salt }
  for _, name in ipairs(harness.names) do
    lines[#lines + 1] = name .. "\t" .. (harness.modules[name] or "")
  end
  return table.concat(lines, "\n")
end

--- Returns the stamps for `db`'s rows by key, omitting any that cannot be computed. Returns an empty table if any
--- source it reads is withheld.
local function worked(db: Sqlite.Handle): mut {string:string}
  local out: mut {string:string} = {}
  local reading: Reading = { withheld = false }
  -- A source held without its text is marked in `reading` and read as none, so neither identity refuses it.
  local read: CodeHash.Reader = {
    source = function(name: string): string?, string return source_of(db, reading, name), "" end,
    requires = function(name: string): ({string}) | (nil, Failure) return requires_of(db, name) end,
  }
  local basis_rows, _ = db:rows("SELECT value FROM meta WHERE key = 'runtime_basis'")
  local basis_row = if basis_rows ~= nil then basis_rows[1] else nil end
  local basis = if basis_row ~= nil then basis_row:as_text(1) or "" else "" end
  local coded, _ = code_identity.code_of(read, basis)
  if coded ~= nil then out["stamp_coded"] = coded end
  -- With `read` provided, `analyzer_identity` does not raise; a source held without its text is marked in `reading`.
  local analyzer = importer.analyzer_identity({ basis = basis, read = read })
  -- A binary that carries no source for an analyzer module identifies its analyzer by its whole boot hash, which does
  -- not depend on these rows.
  if analyzer:sub(1, 7) ~= "binary " then out["stamp_analyzer"] = analyzer end
  if reading.withheld then return {} end
  local harness, _ = test_key.harness(db)
  if harness ~= nil then out["stamp_harness"] = harness_text(harness) end
  local extras, _ = test_key.extras_rows(db)
  if extras ~= nil then
    local lines: mut {string} = {}
    for i, row in ipairs(extras) do
      lines[i] = table.concat(row, "\t")
    end
    out["stamp_extras"] = table.concat(lines, "\n")
  end
  return out
end

--- Deletes all stamps from `db`. Returns false and an error message if deletion fails.
local function cleared(db: Sqlite.Handle): boolean, string
  local done, trouble = db:run("DELETE FROM meta WHERE key LIKE 'stamp!_%' ESCAPE '!'", {})
  if not done then return false, tostring(trouble) end
  return true, ""
end

function stamps.fill(db: Sqlite.Handle, running?: Sqlite.Handle): boolean, string
  local binary = running
  if binary == nil then
    local databases = Store.databases()
    binary = databases[#databases]
  end
  if binary ~= nil and not same_code(db, binary) then return cleared(db) end
  return stamps.fill_own(db)
end

function stamps.fill_own(db: Sqlite.Handle): boolean, string
  local clear, clear_trouble = cleared(db)
  if not clear then return false, clear_trouble end
  if not carries_stamper(db) then return true, "" end
  local content, content_trouble = Stamp.content(db)
  if content == nil then return false, content_trouble end
  local rows = worked(db)
  rows[Stamp.of] = content
  local keys: mut {string} = {}
  for key in pairs(rows) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local written, trouble = db:run("INSERT INTO meta (key, value) VALUES (?1, ?2)",
      { { text = key }, { text = rows[key] } })
    if not written then return false, tostring(trouble) end
  end
  return true, ""
end

return stamps
