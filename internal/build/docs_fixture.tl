--- A shipped database for a test, made from sources by the build's own
--- code rather than from rows written by hand.
---
--- A test of [`cosmic.doc`] or of a reader of the `docs`, `uses` and
--- `examples` tables needs rows shaped as the build writes them: an
--- exported member's own name (`find`) beside the name it was written
--- as ([`Proc.find`]), a use recorded without the module's record. Rows
--- written by hand drift from that shape silently. Here each source is
--- staged into a working database as [`internal.build.work`] stages a tree, parsed
--- by [`internal.build.importer.derive`] -- the same [`internal.build.syntax_analyzer`] analysis a
--- build runs -- and projected by [`internal.build.writer.write_result`], the
--- function that writes `cosmic.db`.

local AnalysisSchema = require("internal.build.analysis_schema")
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

--- A working database that holds the tree `files`: the path of each file, from the root, to its contents. The root is
--- named `dir`, where no file is written. `own` says whether the tree stands in for cosmic's own.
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

--- Writes `result`, made from `handle`, as a file of its own under `dir`, and opens it read-only. A link
--- that names no file or symbol of the tree is dropped, one to the binary's standard library too: such a row would move
--- with the binary.
local function projected(handle: work.Handle, dir: string, result: importer.Result): build_schema.Build
  written = written + 1
  local path = dir .. "/cosmic-" .. tostring(written) .. ".db"
  assert(writer.write_result(handle, path, result, nil, link_index.none))
  assert(handle.db:close())
  return (assert(Sqlite.open(path, { schema = build_schema.Build })))
end

--- The shipped database the tree `files` would build to, written as a
--- file of its own under `dir` and opened read-only. `files` maps each file's path
--- in the tree ([`cosmic/fs.tl`], [`cosmic/fs_example.tl`], `app/main.tl`,
--- [`core/syscalls.h`]) to its contents; a path decides a module's import
--- path and kind as it does in a tree. Nothing is compiled, so a source
--- need not type-check, and every module the tree holds is planned; the
--- projection names as its compiler (`compiled_by`) the one a build in
--- this process compiles under ([`rebuild.compiled_by`]), as a build's does.
function docs_fixture.database(dir: string, files: {string: string}): build_schema.Build
  local handle = staged(dir, files, true)
  local db = handle.db
  assert(importer.derive(handle))
  -- [`internal.build.importer.compile`] plans each module under its key, beside
  -- its compile; this stands in for both, planning every module with
  -- nothing compiled, which no table the fixture is for reads.
  assert(db:exec(
    "INSERT INTO plan (path, key, graph, ordinal) SELECT path, source_hash, '', " ..
      "row_number() OVER (ORDER BY path) FROM inputs " ..
      "WHERE " .. AnalysisSchema.not_declaration("kind") .. " AND kind <> 'vendor'"))
  assert(db:exec(
    "INSERT INTO compiled (key, tool, lua, bytecode, seen) " ..
      "SELECT key, '', '', '', 0 FROM plan"))
  -- The result names the compiler a build in this process names,
  -- though nothing was compiled, so a lookup takes the projection for
  -- its own code's ([`writer.other_code`]).
  return projected(handle, dir, {
    modules = {}, tool = rebuild.compiled_by(), refused = {}, left_out = {}, compiled = 0, cached = 0, shared = 0, fact_wraps = 0, parameter_checks = 0,
    parses = { parsed = 0, shared = 0 },
  })
end

--- The shipped database the project `files` builds to, as [`docs_fixture.database`] gives one, with each module checked
--- and compiled: so it also holds what is recorded only then, a use through a typed value (`w:add_file(...)`, which
--- [`internal.build.syntax_receivers`] finds). Each source must type-check, and the tree is a project and not cosmic's
--- own, whose compile reads the checker's declarations from the root on disk.
function docs_fixture.compiled(dir: string, files: {string: string}): build_schema.Build
  local handle = staged(dir, files, false)
  local result = assert(importer.compile(handle, rebuild.compiled_by()))
  assert(#result.refused == 0, table.concat(result.refused, "\n"))
  return projected(handle, dir, result)
end

return docs_fixture
