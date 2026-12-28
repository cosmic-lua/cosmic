--- Builds a shipped database for tests from source files using the build's own code rather than hand-written rows.
---
--- A test of [`cosmic.doc`] or of a reader of the `docs`, `uses` and `examples` tables needs rows shaped as the build
--- writes them: an exported member's own name (`find`) beside the name it was written as ([`Proc.find`]), and a use
--- recorded without the module's record. Hand-written rows drift from that shape silently. This module stages each
--- source into a working database as [`internal.build.work`] stages a tree, parses it with
--- [`internal.build.importer.derive`] (the same [`internal.build.syntax_analyzer`] analysis a build runs), and
--- projects it with [`internal.build.writer.write_result`], which writes `cosmic.db`.

local AnalysisSchema = require("lang.analysis_schema")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")
local importer = require("internal.build.importer")
local link_index = require("internal.build.link_index")
local rebuild = require("internal.build.rebuild")
local work = require("internal.build.work")
local work_schema = require("internal.build.work_schema")
local writer = require("internal.build.writer")
local build_schema = require("internal.build.schema")

local record docs_fixture
end

--- How many databases this process has written, so each has a file of
--- its own under a directory one test shares.
local written: integer = 0

--- Returns a working database holding `files`, which maps each file's path from the root to its contents. The root is
--- named `dir`, and no files are written there. `own` specifies whether the tree stands in for cosmic's own.
local function staged(dir: string, files: {string: string}, own: boolean): work.Handle
  local db = assert(Sqlite.memory({ schema = work_schema.Database }))
  local paths: mut {string} = {}
  for path in pairs(files) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    -- A file's bytes are a blob, as the stager writes them ([`internal.build.work`]).
    assert(db:run(
      "INSERT INTO files (path, size, mtime_ns, ino, dev, sha256, data) " ..
        "VALUES (?1, length(CAST(?2 AS BLOB)), 0, 0, 0, lower(hex(sha256(?2))), ?2)",
      { { text = path }, { blob = files[path] } }))
  end
  return { db = db, root = dir, dir = build_paths.required(dir), run = 1, inside = false, standing = { own = own } }
end

--- Writes `result`, made from `handle`, to its own file under `dir` and returns it opened read-only. Links that name
--- no file or symbol in the tree are dropped, including links to the binary's standard library, because those rows
--- would change with the binary.
local function projected(handle: work.Handle, dir: string, result: importer.Result): build_schema.Build
  written = written + 1
  local path = dir .. "/cosmic-" .. tostring(written) .. ".db"
  assert(writer.write_result(handle, path, result, nil, link_index.none))
  assert(handle.db:close())
  return (assert(Sqlite.open(path, { schema = build_schema.Build })))
end

--- Builds and returns the shipped database for `files`, written to its own file under `dir` and opened read-only.
--- `files` maps each file's path in the tree ([`cosmic/fs.tl`], [`cosmic/fs_example.tl`], `app/main.tl`,
--- [`core/syscalls.h`]) to its contents. Each path determines a module's import path and kind as it does in a tree.
--- Nothing is compiled, so sources need not type-check, and every module in the tree is planned. The projection
--- records `compiled_by` as [`rebuild.compiled_by`], matching a build in this process.
function docs_fixture.database(dir: string, files: {string: string}): build_schema.Build
  local handle = staged(dir, files, true)
  local db = handle.db
  assert(importer.derive(handle))
  -- [`internal.build.importer.compile`] plans and compiles each module under its key. Here every module is planned
  -- with empty compiled output, which the tables this fixture targets do not read.
  assert(db:exec(
    "INSERT INTO plan (path, key, graph, ordinal) SELECT path, source_hash, '', " ..
      "row_number() OVER (ORDER BY path) FROM inputs " ..
      "WHERE " .. AnalysisSchema.not_declaration("kind") .. " AND kind <> 'vendor'"))
  assert(db:exec(
    "INSERT INTO compiled (key, tool, lua, bytecode, seen) " ..
      "SELECT key, '', '', '', 0 FROM plan"))
  -- Sets `tool` to this process's compiler even though nothing was compiled, so lookups treat the projection as built
  -- by the same code ([`writer.other_code`]).
  return projected(handle, dir, {
    modules = {}, tool = rebuild.compiled_by(), refused = {}, left_out = {}, compiled = 0, cached = 0, shared = 0, fact_wraps = 0, parameter_checks = 0,
    parses = { parsed = 0, shared = 0 },
  })
end

--- Builds and returns the shipped database for the project `files`, like [`docs_fixture.database`], but with each
--- module type-checked and compiled. Because modules are compiled, the database also holds data recorded only at
--- compile time, such as uses through typed values (`w:add_file(...)`, found by [`internal.build.syntax_receivers`]).
--- Each source must type-check. The tree is treated as a project rather than cosmic's own (compiling cosmic's own
--- tree reads the checker's declarations from the root on disk).
function docs_fixture.compiled(dir: string, files: {string: string}): build_schema.Build
  local handle = staged(dir, files, false)
  local result = assert(importer.compile(handle, rebuild.compiled_by()))
  assert(#result.refused == 0, table.concat(result.refused, "\n"))
  return projected(handle, dir, result)
end

return docs_fixture
