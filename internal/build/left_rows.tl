--- Keeps documentation rows for modules that a build has no rows for: a broken file (left out by a file run in
--- [`internal.build.importer`]'s `compile_for` and refused by `cosmic test`) and each module that requires it. The
--- projection holds none of their rows, so their last good rows are kept in a database beside the projection.
--- `cosmic docs` and `cosmic uses` read that database after the projection ([`internal.build.docs`]'s `databases`).
--- Those rows stay out of the projection because every module in the projection may be loaded and may supply rows to
--- the next write. The projection resolves no links to these modules, so any link to them from another module or a
--- Markdown file is stored here too. The database is marked ([`symbols.kept_key`]), so a reader of several databases
--- takes those links from it regardless of which database covers the file they are in.
---
--- [`internal.build.writer`] calls [`LeftRows.keep`] when replacing a projection with one that lacks a module,
--- [`LeftRows.again`] when the projection stays unchanged and one of these files is gone, and [`LeftRows.drop`] when
--- a projection lacks no modules.

local Fs = require("cosmic.fs")
local schema = require("internal.build.schema")
local Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local link_index = require("internal.build.link_index")
local symbols = require("internal.cosmic.symbols")
local type build_paths = require("internal.build.paths")
local type work_schema = require("internal.build.work_schema")
local type Build = work_schema.Database

local record LeftRows
end

local text = bind.text

--- Tables read by module: the column that identifies each row's module, and the column list used when copying rows.
--- Rowids are reassigned because the rows may come from two databases.
local tables: {{table: string, module: string, columns: string}} = {
  -- No bytecode, so no copy of these rows can be run.
  { table = "modules", module = "path", columns = "path, file, kind, source_hash, key, x'', tests, source" },
  { table = "imports", module = "path", columns = "*" },
  { table = "bound", module = "path", columns = "*" },
  { table = "public_modules", module = "path", columns = "*" },
  { table = "docs", module = "module",
    columns = "NULL, module, symbol, source_symbol, exported, kind, signature, text, file, line" },
  { table = "uses", module = "from_module", columns = "*" },
  { table = "links", module = "from_module", columns = "*" },
  { table = "examples", module = "module", columns = "NULL, module, name, text, file, line, source" },
  { table = "catalog", module = "module", columns = "NULL, kind, module, symbol, message, text, file, line" },
}

--- Returns true if the database attached as `from` can be read like the projection attached as `out`: it has the same
--- tables, and the same writer wrote it under the same compiler.
local function alike(db: Sqlite.Handle, from: string): boolean
  local rows, _ = db:rows("SELECT NOT EXISTS (SELECT name, sql FROM out.sqlite_master EXCEPT " ..
      "SELECT name, sql FROM " .. from .. ".sqlite_master) AND 2 = (SELECT count(*) FROM out.meta o JOIN " .. from ..
      ".meta f ON f.key = o.key AND f.value = o.value WHERE o.key IN ('written_by', 'compiled_by'))")
  local row = if rows ~= nil then rows[1] else nil end
  return row ~= nil and row:integer(1) == 1
end

--- Fills the database attached as `kept` from each database in `sources` that passes [`alike`], and adds the links in
--- `pending` that point to the modules it then holds.
local function fill(db: Build, sources: {string}, pending: link_index.Pending): boolean, string
  local function each(statements: {string}): boolean, string
    for _, statement in ipairs(statements) do
      local ok, trouble = db:exec(statement)
      if not ok then return false, tostring(trouble) end
    end
    return true, ""
  end
  local made, trouble = each(schema.settings("kept."))
  if made then made, trouble = each(schema.create("kept.")) end
  if made then
    made, trouble = each({ "INSERT INTO kept.meta SELECT * FROM out.meta ORDER BY key",
      "INSERT INTO kept.meta (key, value) VALUES ('" .. symbols.kept_key .. "', '1')" })
  end
  if not made then return false, trouble end
  for _, from in ipairs(sources) do
    if alike(db, from) then
      local statements: mut {string} = {
        "DROP TABLE IF EXISTS temp.left_out",
        -- Skip modules whose file is not in the tree, and modules already taken from an earlier, newer source.
        "CREATE TEMP TABLE left_out AS SELECT path FROM " .. from .. ".modules WHERE path NOT IN " ..
          "(SELECT path FROM out.modules) AND path NOT IN (SELECT path FROM kept.modules) AND file IN " ..
          "(SELECT path FROM main.files)",
      }
      for _, one in ipairs(tables) do
        statements[#statements + 1] = "INSERT INTO kept." .. one.table .. " SELECT " .. one.columns .. " FROM " ..
          from .. "." .. one.table .. " WHERE " .. one.module .. " IN (SELECT path FROM temp.left_out) ORDER BY " ..
          (if one.columns:find("^NULL") ~= nil then "id" else one.module end)
      end
      -- Copy links for a module that breaks after one it links to (which may now be whole again): the replaced
      -- projection lacks the link, but the older rows still have it.
      statements[#statements + 1] = "INSERT OR IGNORE INTO kept.links SELECT * FROM " .. from .. ".links WHERE " ..
        "from_module IN (SELECT path FROM kept.modules) AND module IN " ..
        "(SELECT path FROM kept.modules UNION SELECT path FROM out.modules) ORDER BY 1, 2, 3, 4, 5, 6, 7"
      made, trouble = each(statements)
      if not made then return false, trouble end
    end
  end
  made, trouble = link_index.fill_kept(db, pending, "out.", "kept.")
  if not made then return false, trouble end
  return each(schema.rebuild("kept."))
end

--- Writes to a new database at `path` the rows from `sources` for modules that `out` leaves out ([`fill`]).
local function written(db: Build, sources: {string}, pending: link_index.Pending, path: string): boolean, string
  local attached, attach_trouble = db:exec("ATTACH ':memory:' AS kept")
  if not attached then return false, tostring(attach_trouble) end
  local ok, trouble = fill(db, sources, pending)
  if ok then
    local _, _ = Fs.remove(path)
    local vacuumed, vacuum_trouble = db:run("VACUUM kept INTO ?1", { text(path) })
    if not vacuumed then ok, trouble = false, tostring(vacuum_trouble) end
  end
  local _, _ = db:exec("DROP TABLE IF EXISTS temp.left_out")
  local _, _ = db:exec("DETACH kept")
  if not ok then return false, trouble end
  return true, ""
end

--- Writes beside the projection of `layout` the rows for modules that `out` leaves out, taken from the projection
--- about to be replaced or from the rows already kept beside it. `db` is the working database with the new projection
--- attached as `out`, outside any transaction, whose `files` table lists the tree's files and whose links are
--- `pending`. The caller must hold the rebuild lock.
function LeftRows.keep(db: Build, layout: build_paths.Layout, pending: link_index.Pending): boolean, string
  local at = layout.left
  local sources: mut {string} = {}
  for _, one in ipairs({ { name = "replaced", path = layout.projection }, { name = "older", path = at } }) do
    local there, _ = Fs.status(one.path)
    if there ~= nil and there.exists then
      local joined, _ = db:run("ATTACH DATABASE ?1 AS " .. one.name, { text(one.path) })
      if joined ~= nil then sources[#sources + 1] = one.name end
    end
  end
  local ok, trouble = written(db, sources, pending, at .. ".building")
  for _, name in ipairs(sources) do
    local _, _ = db:exec("DETACH " .. name)
  end
  if not ok then return false, trouble end
  local renamed, rename_trouble = Fs.rename(at .. ".building", at)
  if not renamed then return false, tostring(rename_trouble) end
  return true, ""
end

--- Returns true if the rows beside the projection of `layout` hold a module whose file is not in the tree.
function LeftRows.outdated(db: Sqlite.Handle, layout: build_paths.Layout): boolean
  local at = layout.left
  local there, _ = Fs.status(at)
  if there == nil or not there.exists then return false end
  local joined, _ = db:run("ATTACH DATABASE ?1 AS older", { text(at) })
  if not joined then return false end
  local rows, _ = db:rows("SELECT 1 FROM older.modules WHERE file NOT IN (SELECT path FROM main.files) LIMIT 1")
  local _, _ = db:exec("DETACH older")
  return rows ~= nil and #rows > 0
end

--- Rewrites the rows beside the unchanged projection of `layout`, dropping any module whose file is gone. Expects
--- `db` and the rebuild lock as in [`LeftRows.keep`].
function LeftRows.again(db: Build, layout: build_paths.Layout, pending: link_index.Pending): boolean, string
  local joined, join_trouble = db:run("ATTACH DATABASE ?1 AS out", { text(layout.projection) })
  if not joined then return false, tostring(join_trouble) end
  local ok, trouble = LeftRows.keep(db, layout, pending)
  local _, _ = db:exec("DETACH out")
  if not ok then return false, trouble end
  return true, ""
end

--- Removes the rows kept beside the projection of `layout` (called when the projection leaves out no modules).
function LeftRows.drop(layout: build_paths.Layout)
  local _, _ = Fs.remove(layout.left)
end

return LeftRows
