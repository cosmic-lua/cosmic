--- What [`rebuild.stage`] stages for `cosmic lsp`: a directory a build was
--- started in, never one that is no project, and nothing while another
--- run holds the working database, which it waits for no more than to
--- find it held, nor in one of another schema.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Store = require("cosmic.store")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")
local importer = require("internal.build.importer")
local rebuild = require("internal.build.rebuild")
local run_stamp = require("internal.build.run_stamp")
local work = require("internal.build.work")
local writer = require("internal.build.writer")

local function test_a_directory_that_is_no_project_is_never_staged(tmp: string)
  local root = tmp .. "/stray"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/notes.tl", "return {}\n"))
  local where = assert(rebuild.stage(root))
  assert(not where.project and not where.busy)
  local made = assert(Fs.status(build_paths.required(root))).exists
  assert(made == false, "a directory that is no project gets a build directory")
end

--- A directory whose first build failed, which left the working database
--- every build opens first, is a project, staged as `cosmic test` stages it.
local function test_a_directory_a_build_was_started_in_is_staged(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(work.close((assert(work.open(root)))))
  assert(Fs.write(root .. "/a.tl", "return {}\n"))
  local where = assert(rebuild.stage(root))
  assert(where.project and not where.busy)
  local db = assert(Sqlite.open(build_paths.required(root) .. "/build.db"))
  local rows = assert(db:rows("SELECT path FROM inputs"))
  assert(db:close())
  assert(#rows == 1 and assert(rows[1]):text(1) == "a", tostring(#rows))
end

local function test_a_stage_waits_for_no_run_holding_the_database(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(work.close((assert(work.open(root)))))
  assert(Fs.write(root .. "/a.tl", "return {}\n"))
  local held = assert(Sqlite.open(build_paths.required(root) .. "/build.db", { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  local started = Clock.monotonic_ns()
  local where = assert(rebuild.stage(root))
  local took = Clock.monotonic_ns() - started
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(where.project and where.busy)
  assert(took < Clock.seconds(10), tostring(took) .. " ns")
end

--- A lookup's build of a project whose working database an older tool made
--- makes it again, as the newer writer, rather than leave it and say so on
--- every call; a database of a newer schema it leaves.
local function test_a_lookups_build_makes_a_database_of_an_older_schema_again(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", "--- A.\nlocal record A\nend\n\nreturn A\n"))
  local path = build_paths.required(root) .. "/build.db"
  local function schema_of(): string
    local db = assert(Sqlite.open(path))
    local rows = assert(db:rows("SELECT value FROM meta WHERE key = 'schema'"))
    assert(db:close())
    return assert(rows[1]):text(1)
  end
  assert(work.close((assert(work.open(root)))))
  local current = schema_of()
  local function stamp(schema: string)
    local db = assert(Sqlite.open(path, { writable = true }))
    assert(db:run("UPDATE meta SET value = ?1 WHERE key = 'schema'", { { text = schema } }))
    assert(db:close())
  end
  stamp("99")
  assert(rebuild.here("docs", false, root))
  assert(schema_of() == "99", "a database of a newer schema was made again")
  stamp("1")
  assert(rebuild.here("docs", false, root))
  assert(schema_of() == current, "a database of an older schema was left: " .. schema_of())
end

--- A stage that finds the working database of another schema, another
--- tool's, stages nothing in it and leaves it where it is, returning the
--- schema it found.
local function test_a_stage_leaves_a_database_of_another_schema(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local made = assert(work.open(root))
  assert(made.db:run("UPDATE meta SET value = 'another' WHERE key = 'schema'"))
  assert(work.close(made))
  assert(Fs.write(root .. "/a.tl", "return {}\n"))
  local path = build_paths.required(root) .. "/build.db"
  local before = assert(Fs.stat(path)).ino
  local where = assert(rebuild.stage(root))
  assert(where.project and not where.busy)
  assert(where.other_schema == "another", tostring(where.other_schema))
  assert(assert(Fs.stat(path)).ino == before, "the file was removed")
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT path FROM inputs"))
  assert(db:close())
  assert(#rows == 0, "staged " .. tostring(#rows) .. " files in it")
end

--- A stage reads the sources with the checker's syntax tree, which reads what only the grammar spells (`mut`,
--- `name?: T`), and the rows of its docs are staged.
local function test_a_stage_reads_the_sources_with_the_checker(tmp: string)
  local source = "--- A box.\nlocal record Box\n  --- How wide.\n  mut width: integer\n  --- A label.\n  label?: string\nend\nreturn Box\n"
  local root = tmp .. "/new"
  assert(Fs.mkdirs(root))
  assert(work.close((assert(work.open(root)))))
  assert(Fs.write(root .. "/a.tl", source))
  local where = assert(rebuild.stage(root))
  assert(where.project and not where.busy)
  local db = assert(Sqlite.open(build_paths.required(root) .. "/build.db"))
  local rows = assert(db:rows(
    "SELECT d.symbol FROM docs d JOIN inputs i ON i.source_hash = d.source_hash WHERE i.file = 'a.tl' ORDER BY d.line"))
  assert(db:close())
  local symbols = ""
  for slot, row in ipairs(rows) do
    symbols = symbols .. (if slot > 1 then "," else "" end) .. row:text(1)
  end
  assert(symbols == ",Box,width,label", symbols)
end

--- A build of a project in which nothing a build reads has moved since the last one leaves the projection that build
--- wrote, compiling and writing nothing ([`internal.build.run_stamp`]), and is still a row of the build history; an edit builds
--- again.
local function test_a_build_nothing_moved_for_builds_nothing(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", "--- A.\nlocal record A\nend\n\nreturn A\n"))
  local path = build_paths.required(root) .. "/build.db"
  local projection = build_paths.resolve(root).projection
  --- The last row of the build history, and the projection's inode.
  local function last(): string
    local db = assert(Sqlite.open(path))
    local row = assert(db:one("SELECT (SELECT count(*) FROM builds), compiled, cached, verdict FROM builds " ..
        "ORDER BY run DESC LIMIT 1"))
    assert(db:close())
    local ino = assert(assert(Fs.status(projection)).stat).ino
    return table.concat(row:as_texts(), " ") .. " " .. tostring(ino)
  end
  assert(rebuild.here("fix", true, root))
  local first = last()
  assert(first:find("^1 1 0 PASS ") ~= nil, first)
  local ino = assert(first:match(" (%d+)$"))
  assert(rebuild.here("fix", true, root))
  local again = last()
  assert(again == "2 0 1 PASS " .. ino, "a build nothing moved for wrote again or was not recorded: " .. again)
  assert(Fs.write(root .. "/a.tl", "--- A, edited.\nlocal record A\nend\n\nreturn A\n"))
  assert(rebuild.here("fix", true, root))
  local edited = last()
  assert(edited:find("^3 1 0 PASS ") ~= nil and edited:match(" (%d+)$") ~= ino, "an edit did not build again: " .. edited)
  assert(rebuild.here("fix", true, root))
  local after = last()
  assert(after == "4 0 1 PASS " .. assert(edited:match(" (%d+)$")), "a build after the edit's wrote again: " .. after)
end

--- A build whose working database another run staged an edit into, after the write ended its transaction, keeps its
--- key over what it built: a run of the edited tree does not take its projection, and one of the tree put back does.
local function test_a_build_is_not_kept_for_an_edit_staged_beside_it(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local before = "--- A.\nlocal record A\nend\n\nreturn A\n"
  assert(Fs.write(root .. "/a.tl", before))
  local tool, whole = run_stamp.own_tool(), run_stamp.whole
  local projection = build_paths.resolve(root).projection
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, tool))
  assert(writer.write_result(handle, projection, result))
  local signed = writer.signed()
  assert(Fs.write(root .. "/a.tl", (before:gsub("A%.", "A, edited."))))
  assert(not assert(rebuild.stage(root)).busy)
  run_stamp.mark(handle.dir, assert(run_stamp.key_of(tool, whole, signed.rows, signed.links)), whole, signed.signature)
  assert(work.close(handle))
  --- Whether a run of the tree as it stands takes the projection there.
  local function stands(): boolean
    local next_run = assert(work.open(root))
    assert(work.stage(next_run, { own = false }))
    local key = assert(run_stamp.key(next_run.db, false, tool, whole))
    local held = run_stamp.holds(next_run.dir, key, whole, projection)
    assert(work.close(next_run))
    return held
  end
  assert(not stands(), "an edit staged beside the write is taken as built")
  assert(Fs.write(root .. "/a.tl", before))
  assert(rebuild.stage(root))
  assert(stands(), "the tree the build was of is not")
end

--- A build that a stale tool left for the tool it makes ([`run_stamp.leave`]) is one that tool takes as its own, and an
--- edit after it is not.
local function test_a_build_left_for_the_new_tool_stands(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", "--- A.\nlocal record A\nend\n\nreturn A\n"))
  local tool, whole = run_stamp.own_tool(), run_stamp.whole
  local projection = build_paths.resolve(root).projection
  --- Whether a run of the tree as it stands takes the projection there.
  local function stands(): boolean
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    local held = run_stamp.holds(handle.dir, assert(run_stamp.key(handle.db, false, tool, whole)), whole, projection)
    assert(work.close(handle))
    return held
  end
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, tool))
  assert(writer.write_result(handle, projection, result))
  local signed = writer.signed()
  assert(work.close(handle))
  -- The projection of the tool's own tree names what the tool made of it is; that of a project does not.
  local db = assert(Sqlite.open(projection, { writable = true }))
  assert(db:exec("DELETE FROM meta WHERE key IN ('boot_hash', 'image_hash', 'runtime_basis', 'writer')"))
  for name, value in pairs({ boot_hash = Store.meta("boot_hash"), image_hash = Store.meta("image_hash"),
      runtime_basis = Store.meta("runtime_basis"), writer = Store.meta("writer") }) do
    assert(db:run("INSERT INTO meta (key, value) VALUES (?1, ?2)", { { text = name }, { text = value } }))
  end
  assert(db:close())
  assert(not stands(), "a build nobody kept is taken")
  run_stamp.leave(handle.dir, projection, tool, signed.rows, signed.links, signed.signature)
  assert(stands(), "the build left for the tool is not taken")
  assert(Fs.write(root .. "/a.tl", "--- A, edited.\nlocal record A\nend\n\nreturn A\n"))
  assert(not stands(), "an edit after it is taken as built")
end

--- A build that failed between two passing ones leaves the next unchanged build all modules cached.
local function test_a_build_after_a_failed_one_counts_every_module(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local good = "--- B.\nlocal record B\nend\n\nreturn B\n"
  assert(Fs.write(root .. "/a.tl", "--- A.\nlocal record A\nend\n\nreturn A\n"))
  assert(Fs.write(root .. "/b.tl", good))
  local path = build_paths.required(root) .. "/build.db"
  --- The last row of the build history.
  local function last(): string
    local db = assert(Sqlite.open(path))
    local row = assert(db:one("SELECT compiled, cached, verdict FROM builds ORDER BY run DESC LIMIT 1"))
    assert(db:close())
    return table.concat(row:as_texts(), " ")
  end
  assert(rebuild.here("fix", true, root))
  assert(Fs.write(root .. "/b.tl", "--- B.\nlocal x: integer = \"no\"\nreturn x\n"))
  local _, _ = rebuild.here("fix", true, root)
  assert(Fs.write(root .. "/b.tl", good))
  assert(rebuild.here("fix", true, root))
  assert(rebuild.here("fix", true, root))
  local got = last()
  assert(got == "0 2 PASS", "a build nothing moved for after a failed one did not count every module: " .. got)
end
