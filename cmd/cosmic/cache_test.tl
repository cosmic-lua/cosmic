--- Real SQLite caches exercise retention, save identities and conservative failures.
local bare_fixture = require("internal.build.bare_fixture")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local cache = require("cmd.cosmic.cache")
local formats = require("internal.build.cache_formats")
local maintenance = require("internal.build.cache_maintenance")
local support = require("internal.build.test_support_fixture")

local function database(path: string, schema: {string}): Sqlite.Handle
  local db = assert(Sqlite.open(path, { writable = true }))
  for _, sql in ipairs(schema) do
    assert(db:exec(sql))
  end
  return db
end

local function compiled(db: Sqlite.Handle, key: string, stamp: integer)
  assert(db:run("INSERT INTO compiled_v2 VALUES (?1, x'00ff', x'61', x'', 'digest', 2, ?2)",
    { { text = key }, { integer = stamp } }))
end

local function trim(path: string, family: maintenance.Family, since?: integer,
                    restored?: string): maintenance.Result
  return maintenance.run({ family = family, paths = { path }, since_ns = since,
    whole = since == nil, restored = restored })
end

local function count(path: string, name: string): integer
  local db = assert(Sqlite.open(path))
  local rows = assert(db:rows("SELECT count(*) FROM " .. name))
  assert(db:close())
  return support.nth(rows, 1):integer(1)
end

local function test_compiles_trim_even_when_no_row_was_reached(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "old", 4)
  assert(db:exec("INSERT INTO parsed_v1 VALUES ('a','s',0,'',x'','d',0,4)"))
  assert(db:close())
  local result = trim(path, "compiles", 5)
  assert(result.complete, support.nth(result.report.files, 1).reason)
  local file = support.nth(result.report.files, 1)
  assert(file.kept == 0 and file.removed == 2 and file.reached ~= true)
  assert(count(path, "compiled_v2") == 0 and count(path, "parsed_v1") == 0)
end

--- The boot bridge's compiles (core/bridge.lua) share the file, and a trim
--- takes those no build has used since the cutoff as it takes any other
--- compile's, without calling their table unknown.
local function test_bridge_rows_are_trimmed_with_the_compiles(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  for _, statement in ipairs(formats.bridge_statements) do
    assert(db:exec(statement))
  end
  assert(db:exec("INSERT INTO bridge_v2 VALUES ('old','modules','',x'00','d',1,4)"))
  assert(db:exec("INSERT INTO bridge_v2 VALUES ('new','modules','',x'00','d',1,6)"))
  assert(db:close())
  local result = trim(path, "compiles", 5)
  assert(result.complete, support.nth(result.report.files, 1).reason)
  local file = support.nth(result.report.files, 1)
  assert(file.removed == 1 and #file.unknown_tables == 0 and count(path, "bridge_v2") == 1)
end

local function test_equal_cutoff_is_kept_and_fresh_counts_only_compiles(tmp: string)
  local path, old = tmp .. "/cache.db", tmp .. "/snapshot.db"
  local db = database(path, formats.compiles)
  compiled(db, "old", 4)
  compiled(db, "equal", 5)
  compiled(db, "new", 6)
  assert(db:exec("INSERT INTO parsed_v1 VALUES ('a','s',0,'',x'','d',0,5)"))
  assert(db:close())
  db = database(old, formats.compiles)
  compiled(db, "equal", 1)
  assert(db:close())
  local result = trim(path, "compiles", 5, old)
  assert(result.complete, table.concat(result.report.warnings, ";"))
  assert(support.nth(result.report.files, 1).kept == 3 and support.nth(result.report.files, 1).removed == 1)
  assert(result.report.fresh == 1)
  assert(count(old, "compiled_v2") == 1, "the snapshot belongs to the caller")
  local absent = trim(path, "compiles", 5, tmp .. "/absent.db")
  assert(absent.complete and absent.report.fresh == 2)
  assert(not assert(Fs.status(tmp .. "/absent.db")).exists)
end

local function test_verdicts_keep_unreached_then_trim_all_supported_tables(tmp: string)
  local path = tmp .. "/verdicts.db"
  local db = database(path, formats.verdicts)
  assert(db:exec(formats.legacy_verdicts))
  assert(db:exec("INSERT INTO declared_v1 VALUES ('d','test',x'',0,1,'origin','')"))
  assert(db:exec("INSERT INTO stores_v1 VALUES ('address','digest',1)"))
  assert(db:exec("INSERT INTO observed_v1 VALUES ('rest',x'','digest','d',1)"))
  assert(db:exec("INSERT INTO verdicts_v4 VALUES ('v','test','m',x'',x'',0,1,'origin')"))
  assert(db:close())
  local untouched = trim(path, "verdicts", 5)
  assert(untouched.complete and support.nth(untouched.report.files, 1).kept == 4 and
      support.nth(untouched.report.files, 1).removed == 0 and support.nth(untouched.report.files, 1).reached ~= true)
  db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("INSERT INTO stores_v1 VALUES ('new','digest',5)"))
  assert(db:close())
  local cut = trim(path, "verdicts", 5)
  assert(cut.complete and support.nth(cut.report.files, 1).kept == 1 and support.nth(cut.report.files, 1).removed == 4)
end

local function test_whole_verdicts_never_vacuum_or_delete_active_rows(tmp: string)
  local path = tmp .. "/verdicts.db"
  local db = database(path, formats.verdicts)
  assert(db:exec("INSERT INTO stores_v1 VALUES ('address','digest',1)"))
  assert(db:close())
  local before = assert(Fs.read(path))
  local result = trim(path, "verdicts")
  assert(result.complete and support.nth(result.report.files, 1).kept == 1)
  assert(support.nth(result.report.files, 1).removed == 0 and support.nth(result.report.files, 1).reached == nil)
  assert(assert(Fs.read(path)) == before)
end

local function test_future_shapes_and_constraints_remain_whole(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, {})
  assert(db:exec("CREATE TABLE compiled_v2 (key TEXT PRIMARY KEY, used_ns INTEGER)"))
  assert(db:exec("INSERT INTO compiled_v2 VALUES ('old', 1)"))
  assert(db:exec("CREATE TABLE compiled_v99 (key TEXT, used_ns INTEGER)"))
  assert(db:exec("INSERT INTO compiled_v99 VALUES ('future', 1)"))
  assert(db:exec("CREATE TABLE parsed_v99 (value TEXT)"))
  assert(db:exec("INSERT INTO parsed_v99 VALUES ('unversioned')"))
  assert(db:close())
  local result = trim(path, "compiles", 5)
  assert(result.complete and support.nth(result.report.files, 1).kept == 3 and support.nth(result.report.files, 1).removed == 0)
  assert(#support.nth(result.report.files, 1).unknown_tables == 3 and #support.nth(result.report.files, 1).unstamped_tables == 1)
  assert(result.report.digest ~= nil)
  local compared = trim(path, "compiles", 5, tmp .. "/missing")
  assert(not compared.complete and compared.report.fresh == nil and #compared.report.warnings == 1)
end

local function test_trigger_cannot_delete_unrelated_data(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "old", 1)
  assert(db:exec("CREATE TABLE unrelated (value TEXT); INSERT INTO unrelated VALUES ('keep')"))
  assert(db:exec("CREATE TRIGGER surprising AFTER DELETE ON compiled_v2 BEGIN DELETE FROM unrelated; END"))
  assert(db:close())
  local result = trim(path, "compiles", 5)
  assert(result.complete and support.nth(result.report.files, 1).removed == 0)
  assert(count(path, "compiled_v2") == 1 and count(path, "unrelated") == 1)
end

local function test_missing_and_unreadable_active_files_are_never_created_or_removed(tmp: string)
  local missing = tmp .. "/missing/absent.db"
  local result = trim(missing, "compiles", 5)
  assert(result.complete and support.nth(result.report.files, 1).state == "missing" and result.report.digest == nil)
  assert(not assert(Fs.status(tmp .. "/missing")).exists)
  local path = tmp .. "/cache.db"
  assert(Fs.write(path, "not a SQLite database"))
  result = trim(path, "compiles", 5)
  assert(not result.complete and support.nth(result.report.files, 1).state == "failed" and result.report.digest == nil)
  assert(assert(Fs.read(path)) == "not a SQLite database")
end

--- A damaged file fails its pass, so nothing of it is saved, and is emptied for the runs to come.
local function test_a_damaged_active_file_fails_and_is_emptied(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  for i = 1, 400 do
    compiled(db, "key" .. tostring(i), i)
  end
  assert(db:close())
  local bytes = assert(Fs.read(path))
  assert(Fs.write(path, bytes:sub(1, 4096) .. ("\xff"):rep(#bytes - 4096)))
  local result = trim(path, "compiles", 5)
  local file = support.nth(result.report.files, 1)
  assert(not result.complete and file.state == "failed" and result.report.digest == nil)
  assert(file.reason:find("now empty", 1, true) ~= nil, file.reason)
  assert(count(path, "sqlite_schema") == 0)
end

local function test_only_exact_retired_basename_siblings_are_removed(tmp: string)
  local path = tmp .. "/cache.db"
  local retired = { ".corrupt-1", ".corrupt-1234567890123456789-wal", ".corrupt-2-shm" }
  local kept = { ".corrupt-notes", ".corrupt-", ".corrupt--1", ".corrupt-1.extra",
    ".corrupt-1-wal.extra", ".corrupt-1-shm.extra", ".corrupt-1-journal", "-wal", "-shm" }
  for _, suffix in ipairs(retired) do
    assert(Fs.write(path .. suffix, "retired"))
  end
  for _, suffix in ipairs(kept) do
    assert(Fs.write(path .. suffix, "unowned"))
  end
  local other = tmp .. "/other.db.corrupt-1"
  assert(Fs.write(other, "other"))
  local result = trim(path, "compiles", 5)
  assert(result.complete and #support.nth(result.report.files, 1).removed_set_aside == #retired)
  for _, suffix in ipairs(retired) do
    assert(not assert(Fs.status(path .. suffix)).exists)
  end
  for _, suffix in ipairs(kept) do
    assert(assert(Fs.read(path .. suffix)) == "unowned")
  end
  assert(assert(Fs.read(other)) == "other")
end

local function test_retired_names_do_not_authorize_removing_other_file_kinds(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "keep", 5)
  assert(db:close())
  local directory = path .. ".corrupt-1"
  local link = path .. ".corrupt-2-wal"
  local pipe = path .. ".corrupt-3-shm"
  assert(Fs.mkdirs(directory))
  assert(Fs.write(directory .. "/keep", "inside"))
  assert(Fs.symlink(path, link))
  assert(sys.mkfifo(pipe))
  local result = trim(path, "compiles", 5)
  assert(result.complete, support.nth(result.report.files, 1).reason)
  assert(#support.nth(result.report.files, 1).removed_set_aside == 0)
  assert(assert(Fs.read(directory .. "/keep")) == "inside")
  assert(assert(sys.lstat(link)).kind == "link" and assert(Fs.readlink(link)) == path)
  assert(assert(sys.lstat(pipe)).kind == "fifo")
  assert(count(path, "compiled_v2") == 1)
end

local function test_failed_retired_file_removal_withholds_save_digest(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "keep", 5)
  assert(db:close())
  local retired = path .. ".corrupt-1"
  assert(Fs.write(retired, "retired"))
  local original = Fs.remove
  Fs.remove = function(name: string): (true) | (nil, Failure) -- checked: field_fixed
    if name == retired then return nil, Failure.new("injected unlink failure", name) end
    return original(name)
  end
  local ok, result = pcall(function(): maintenance.Result return trim(path, "compiles", 5) end)
  Fs.remove = original -- checked: field_fixed
  assert(ok and not result.complete and result.report.digest == nil)
  assert(support.nth(result.report.files, 1).reason == retired .. ": injected unlink failure")
  assert(#support.nth(result.report.files, 1).removed_set_aside == 0)
  assert(assert(Fs.read(retired)) == "retired" and count(path, "compiled_v2") == 1)
end

local function test_retired_file_disappearance_before_inspection_is_harmless(tmp: string)
  local path = tmp .. "/cache.db"
  local retired = path .. ".corrupt-1"
  assert(Fs.write(retired, "retired"))
  local original = Fs.list
  Fs.list = function(dir: string): ({string}) | (nil, Failure) -- checked: field_fixed
    local names, why = original(dir)
    if dir == tmp then assert(Fs.remove(retired)) end
    if names == nil then return nil, why end
    return names
  end
  local ok, result = pcall(function(): maintenance.Result return trim(path, "compiles", 5) end)
  Fs.list = original -- checked: field_fixed
  assert(ok and result.complete and support.nth(result.report.files, 1).state == "missing")
  assert(#support.nth(result.report.files, 1).removed_set_aside == 0)
  assert(not assert(Fs.status(retired)).exists)
end

local function test_failed_retired_file_inspection_withholds_save_digest(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "keep", 5)
  assert(db:close())
  local retired = path .. ".corrupt-1"
  assert(Fs.write(retired, "retired"))
  local original = sys.lstat
  sys.lstat = function(name: string): (sys.Stat) | (nil, string, integer) -- checked: field_fixed
    if name == retired then return nil, "injected lstat failure", sys.EACCES end
    return original(name)
  end
  local ok, result = pcall(function(): maintenance.Result return trim(path, "compiles", 5) end)
  sys.lstat = original -- checked: field_fixed
  assert(ok and not result.complete and result.report.digest == nil)
  assert(support.nth(result.report.files, 1).reason == "injected lstat failure")
  assert(#support.nth(result.report.files, 1).removed_set_aside == 0)
  assert(assert(Fs.read(retired)) == "retired" and count(path, "compiled_v2") == 1)
end

local function test_digest_ignores_stamps_pages_and_locations_but_keeps_cell_kinds(tmp: string)
  assert(Fs.mkdirs(tmp .. "/a"))
  assert(Fs.mkdirs(tmp .. "/b"))
  local a, b = tmp .. "/a/cache.db", tmp .. "/b/cache.db"
  for i, path in ipairs({ a, b }) do
    local db = database(path, formats.compiles)
    compiled(db, "same", i * 10)
    assert(db:exec("CREATE TABLE mixed (a,b,c,d,e); INSERT INTO mixed VALUES (NULL, x'00ff', 'a'||char(0)||'b', 42, 0.5)"))
    assert(db:close())
  end
  local first, second = trim(a, "compiles", 0), trim(b, "compiles", 0)
  assert(first.complete and second.complete)
  assert(first.report.digest == second.report.digest)
  local db = assert(Sqlite.open(b, { writable = true }))
  assert(db:exec("UPDATE mixed SET b = CAST(b AS TEXT)"))
  assert(db:close())
  local changed = trim(b, "compiles", 0)
  assert(changed.complete and changed.report.digest ~= first.report.digest)
end

local function test_cli_usage_and_json_empty_arrays(tmp: string)
  local argv: mut {string} = { "cache", "trim", "compiles", tmp .. "/missing", "--since-ns", "0", "--json" }
  local ran = bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return cache.run(argv, { out = io.out, err = io.err })
  end)
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(assert(Json.check(ran.out)) and ran.out:find('"warnings":[]', 1, true) ~= nil, ran.out)
  table.remove(argv, 6)
  table.insert(argv, 6, "-1")
  local refused = bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return cache.run(argv, { out = io.out, err = io.err })
  end)
  assert(refused.code == 2, refused.err)
end

local function test_failed_delete_rolls_back_earlier_tables(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "old", 1)
  assert(db:exec("INSERT INTO parsed_v1 VALUES ('a','s',0,'',x'','d',0,1)"))
  assert(db:close())
  -- A trigger of the connection alone refuses the delete, so the file's
  -- schema is the one the trim knows.
  local original = Sqlite.open
  Sqlite.open = function(name: string, options?: Sqlite.OpenOptions): (Sqlite.Handle) | (nil, Failure) -- checked: field_fixed
    local opened, why = original(name, options)
    if opened == nil then return nil, why end
    if name ~= path then return opened end
    assert(opened:exec('CREATE TEMP TRIGGER refuse BEFORE DELETE ON main."parsed_v1" ' ..
        "BEGIN SELECT RAISE(ABORT, 'injected delete failure'); END"))
    return opened
  end
  local ok, result = pcall(function(): maintenance.Result return trim(path, "compiles", 5) end)
  Sqlite.open = original -- checked: field_fixed
  assert(ok, tostring(result))
  assert(not result.complete and result.report.digest == nil)
  assert(support.nth(result.report.files, 1).removed == 0 and support.nth(result.report.files, 1).kept == 2)
  assert(count(path, "compiled_v2") == 1 and count(path, "parsed_v1") == 1)
end

local function test_declared_format_without_parts_is_supported_without_migration(tmp: string)
  local path = tmp .. "/verdicts.db"
  local db = database(path, {})
  local old_schema = support.nth(formats.verdicts, 1):gsub(",%s*parts TEXT NOT NULL DEFAULT ''", "")
  assert(db:exec(old_schema))
  assert(db:exec("INSERT INTO declared_v1 VALUES ('old','test',x'',0,1,'origin'), ('new','test',x'',0,5,'origin')"))
  assert(db:close())
  local result = trim(path, "verdicts", 5)
  assert(result.complete and support.nth(result.report.files, 1).removed == 1)
  db = assert(Sqlite.open(path))
  assert(#assert(db:rows("PRAGMA table_info(declared_v1)")) == 6)
  assert(db:close())
end

local function test_foreign_keys_and_added_constraints_are_kept(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "old", 1)
  assert(db:exec("CREATE TABLE dependent (key TEXT REFERENCES compiled_v2(key) ON DELETE CASCADE)"))
  assert(db:exec("INSERT INTO dependent VALUES ('old')"))
  assert(db:close())
  local result = trim(path, "compiles", 5)
  assert(result.complete and support.nth(result.report.files, 1).removed == 0 and count(path, "dependent") == 1)
  local other = tmp .. "/constrained.db"
  local constrained = support.nth(formats.compiles, 1):gsub("used_ns INTEGER NOT NULL", "used_ns INTEGER NOT NULL CHECK (used_ns > 0)")
  db = database(other, { constrained })
  compiled(db, "old", 1)
  assert(db:close())
  result = trim(other, "compiles", 5)
  assert(result.complete and #support.nth(result.report.files, 1).unknown_tables == 1 and support.nth(result.report.files, 1).removed == 0)
end

local function test_disappearance_before_open_does_not_recreate_database(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, formats.compiles)
  compiled(db, "old", 1)
  assert(db:close())
  local original = Sqlite.open
  Sqlite.open = function(name: string, options?: Sqlite.OpenOptions): (Sqlite.Handle) | (nil, Failure) -- checked: field_fixed
    if name == path then assert(Fs.remove(path)) end
    return original(name, options)
  end
  local ok, result = pcall(function(): maintenance.Result return trim(path, "compiles", 5) end)
  Sqlite.open = original -- checked: field_fixed
  assert(ok and not result.complete and result.report.digest == nil)
  assert(not assert(Fs.status(path)).exists)
end

local function test_busy_checkpoint_row_suppresses_save_digest(tmp: string)
  local path = tmp .. "/verdicts.db"
  local db = database(path, formats.verdicts)
  assert(db:exec("PRAGMA journal_mode = WAL"))
  assert(db:exec("PRAGMA user_version = 1"))
  -- A reader on the log's frames keeps a checkpoint from truncating it.
  local reader = assert(Sqlite.open(path))
  assert(reader:exec("BEGIN"))
  assert(#assert(reader:rows("SELECT count(*) FROM sqlite_schema")) == 1)
  local result = maintenance.run({ family = "verdicts", paths = { path }, whole = true, lock_wait_ns = 0 })
  assert(reader:exec("COMMIT"))
  assert(reader:close())
  assert(db:close())
  assert(not result.complete and result.report.digest == nil)
  assert(support.nth(result.report.files, 1).reason:find("checkpoint", 1, true))
end

--- Captured from the pre-migration CI feed_rows/digest on the same fixture,
--- including NULL, blob, embedded NUL text, integer and floating-point cells.
local function test_existing_ci_digest_golden(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, {})
  assert(db:exec("CREATE TABLE mixed (a,b,c,d,e,used_ns); INSERT INTO mixed VALUES (NULL,x'00ff','a'||char(0)||'b',42,0.5,100)"))
  assert(db:close())
  local result = trim(path, "compiles", 0)
  assert(result.complete, support.nth(result.report.files, 1).reason)
  assert(result.report.digest == "a78d0fce16d987ecc7f27677e5e7003a9f03a4a7cf6a4826fbbc82911ea6bac3", result.report.digest)
end

local function test_vacuum_failure_reports_already_committed_row_counts(tmp: string)
  local path = tmp .. "/cache.db"
  local db = database(path, { support.nth(formats.compiles, 1) })
  compiled(db, "old", 1)
  compiled(db, "new", 5)
  assert(db:close())
  -- VACUUM needs its temporary attached database; the trim before it
  -- attaches none.
  local original = Sqlite.open
  Sqlite.open = function(name: string, options?: Sqlite.OpenOptions): (Sqlite.Handle) | (nil, Failure) -- checked: field_fixed
    local opened, why = original(name, options)
    if opened == nil then return nil, why end
    local _ = opened:limit("attached", 0)
    return opened
  end
  local ok, result = pcall(function(): maintenance.Result return trim(path, "compiles", 5) end)
  Sqlite.open = original -- checked: field_fixed
  assert(ok and not result.complete and result.report.digest == nil)
  assert(support.nth(result.report.files, 1).kept == 1 and support.nth(result.report.files, 1).removed == 1)
  assert(count(path, "compiled_v2") == 1, "the delete committed before compaction failed")
end

local function test_one_failed_verdict_file_suppresses_the_aggregate_save(tmp: string)
  local healthy, broken = tmp .. "/healthy.db", tmp .. "/broken.db"
  local db = database(healthy, formats.verdicts)
  assert(db:exec("INSERT INTO stores_v1 VALUES ('a','d',1)"))
  assert(db:close())
  assert(Fs.write(broken, "unreadable active cache"))
  local result = maintenance.run({ family = "verdicts", paths = { healthy, broken }, whole = true })
  assert(not result.complete and result.report.digest == nil and result.report.fresh == nil)
  assert(#result.report.files == 2 and support.nth(result.report.files, 1).state == "kept" and
      support.nth(result.report.files, 1).kept == 1 and support.nth(result.report.files, 2).state == "failed")
  assert(count(healthy, "stores_v1") == 1 and assert(Fs.read(broken)) == "unreadable active cache")
end
