--- What the documentation keeps of the modules a build has no rows of: a broken file, which a file run leaves out
--- ([`internal.build.importer`]'s `compile_for`) and `cosmic test` refuses, and each module that requires it. The
--- projection holds none of their rows, so their last good ones are kept in a database beside it, which `cosmic docs`
--- and `cosmic uses` read after it ([`internal.build.docs`]'s `databases`). They stay out of the projection itself
--- because a module there is one that may be loaded, and one that the next write may take the rows of. The projection
--- resolves no link to one of these, so the links that other modules and Markdown files made to them are kept with them,
--- where the file still has the link. A link written since is resolved by the next whole build. The database is marked
--- ([`symbols.kept_key`]), so that a reader of several takes those links from it.
---
--- [`internal.build.writer`] calls [`LeftRows.keep`] as it replaces a projection with one that lacks a module,
--- [`LeftRows.again`] where the projection stands and a file of these is gone, and [`LeftRows.drop`] once a
--- projection lacks none.

local Fs = require("cosmic.fs")
local schema = require("internal.build.schema")
local Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local link_index = require("internal.build.link_index")
local symbols = require("internal.cosmic.symbols")
local type build_paths = require("internal.build.paths")

local record LeftRows
end

local text = bind.text

--- The tables a lookup reads by module: the column that names the module each row is of, and what a copy takes in
--- place of all the row's columns. A rowid is given anew, since the rows may come from two databases.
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

--- What each other file's links to a module of `temp.left_out` were in the database attached as `from`, with the place each has
--- now in its file. A link is known by its file, its form and its text: the one at the same place is the same link, and
--- where there is none the file was edited, so each with that text is.
local function links_to(from: string): {string}
  local same = "w.from_module = r.from_module AND w.from_file = r.from_file AND w.form = r.form AND w.source = r.source " ..
    "AND w.text = r.text"
  return {
    "DROP TABLE IF EXISTS temp.linked_before",
    "CREATE TEMP TABLE linked_before AS SELECT * FROM " .. from .. ".links WHERE from_module NOT IN " ..
      "(SELECT path FROM temp.left_out)",
    "CREATE INDEX temp.linked_before_by_text ON linked_before (from_file, text)",
    "WITH r AS MATERIALIZED (" .. link_index.raw_links .. ") " ..
      "INSERT OR IGNORE INTO kept.links SELECT w.module, w.symbol, w.path, w.anchor, r.from_file, r.line, r.column, " ..
      "r.from_module, w.kind, w.form, w.source, w.text FROM r CROSS JOIN temp.linked_before w ON " .. same ..
      " WHERE w.kind = 'symbol' AND w.module IN (SELECT path FROM temp.left_out) AND " ..
      "((w.line = r.line AND w.column = r.column) OR NOT EXISTS (SELECT 1 FROM temp.linked_before w WHERE " .. same ..
      " AND w.line = r.line AND w.column = r.column)) ORDER BY 1, 2, 3, 4, 5, 6, 7",
    "DROP TABLE temp.linked_before",
  }
end

--- Whether the database attached as `from` may be read as the projection attached as `out` is: its tables are the
--- same, and the same writer wrote it under the same compiler.
local function alike(db: Sqlite.Handle, from: string): boolean
  local rows, _ = db:rows("SELECT NOT EXISTS (SELECT name, sql FROM out.sqlite_master EXCEPT " ..
      "SELECT name, sql FROM " .. from .. ".sqlite_master) AND 2 = (SELECT count(*) FROM out.meta o JOIN " .. from ..
      ".meta f ON f.key = o.key AND f.value = o.value WHERE o.key IN ('written_by', 'compiled_by'))")
  local row = if rows ~= nil then rows[1] else nil end
  return row ~= nil and row:integer(1) == 1
end

--- Fills the database attached as `kept` from those of `sources` that may be read ([`alike`]).
local function fill(db: Sqlite.Handle, sources: {string}): boolean, string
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
        -- One whose file is gone from the tree is no module of it now, and one an earlier source gave is newer there.
        "CREATE TEMP TABLE left_out AS SELECT path FROM " .. from .. ".modules WHERE path NOT IN " ..
          "(SELECT path FROM out.modules) AND path NOT IN (SELECT path FROM kept.modules) AND file IN " ..
          "(SELECT path FROM main.files)",
      }
      for _, one in ipairs(tables) do
        statements[#statements + 1] = "INSERT INTO kept." .. one.table .. " SELECT " .. one.columns .. " FROM " ..
          from .. "." .. one.table .. " WHERE " .. one.module .. " IN (SELECT path FROM temp.left_out) ORDER BY " ..
          (if one.columns:find("^NULL") ~= nil then "id" else one.module end)
      end
      made, trouble = each(statements)
      if made then made, trouble = each(links_to(from)) end
      if not made then return false, trouble end
    end
  end
  return each(schema.rebuild("kept."))
end

--- Writes the rows of the modules `out` leaves out that `sources` have ([`fill`]) to a new database at `path`.
local function written(db: Sqlite.Handle, sources: {string}, path: string): boolean, string
  local attached, attach_trouble = db:exec("ATTACH ':memory:' AS kept")
  if not attached then return false, tostring(attach_trouble) end
  local ok, trouble = fill(db, sources)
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

--- Writes beside the projection of the build directory `layout`, which a write is about to replace with the one attached to `db` as
--- `out`, the rows of the modules `out` leaves out: as the projection replaced has them, or as the rows kept beside it
--- do. `db` is the working database, in no transaction, whose `files` name the tree's; the caller holds the rebuild
--- lock.
function LeftRows.keep(db: Sqlite.Handle, layout: build_paths.Layout): boolean, string
  local at = layout.left
  local sources: mut {string} = {}
  for _, one in ipairs({ { name = "replaced", path = layout.projection }, { name = "older", path = at } }) do
    local there, _ = Fs.status(one.path)
    if there ~= nil and there.exists then
      local joined, _ = db:run("ATTACH DATABASE ?1 AS " .. one.name, { text(one.path) })
      if joined ~= nil then sources[#sources + 1] = one.name end
    end
  end
  local ok, trouble = written(db, sources, at .. ".building")
  for _, name in ipairs(sources) do
    local _, _ = db:exec("DETACH " .. name)
  end
  if not ok then return false, trouble end
  local renamed, rename_trouble = Fs.rename(at .. ".building", at)
  if not renamed then return false, tostring(rename_trouble) end
  return true, ""
end

--- Whether the rows beside the projection of the build directory `layout` hold a module whose file the tree no longer has.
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

--- Writes the rows beside the projection of the build directory `layout`, which stands, again: less those of a module whose file is
--- gone. `db` and the lock are as [`LeftRows.keep`] takes them.
function LeftRows.again(db: Sqlite.Handle, layout: build_paths.Layout): boolean, string
  local joined, join_trouble = db:run("ATTACH DATABASE ?1 AS out", { text(layout.projection) })
  if not joined then return false, tostring(join_trouble) end
  local ok, trouble = LeftRows.keep(db, layout)
  local _, _ = db:exec("DETACH out")
  if not ok then return false, trouble end
  return true, ""
end

--- Removes the rows beside the projection of the build directory `layout`, which leaves out no module.
function LeftRows.drop(layout: build_paths.Layout)
  local _, _ = Fs.remove(layout.left)
end

return LeftRows
