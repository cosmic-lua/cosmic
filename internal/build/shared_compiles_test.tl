--- The cache of compiles shared between checkouts
--- (internal/build/shared_compiles.tl), in-process: its key, what it keeps and
--- what it lets go. What a build makes of it, end to end, is in
--- internal/build/shared_compiles_tool_test.tl.

local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local shared_compiles = require("internal.build.shared_compiles")
local fanout = require("internal.build.compile_fanout")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local type importer = require("internal.build.importer")

--- A key names what decides a compile beside the module's own key:
--- each salt moves it, and the same inputs make the same key.
local function test_the_shared_key_moves_with_each_salt()
  local key = shared_compiles.key
  local base = key("k", false, false)
  assert(base == key("k", false, false))
  local others: {string} = {
    key("k2", false, false),
    key("k", true, false),
    key("k", false, true),
    key("k", false, false, "compiled_v3"),
  }
  local seen: mut {string:boolean} = { [base] = true }
  for index, other in ipairs(others) do
    assert(seen[other] ~= true, "salt " .. tostring(index) .. " did not move the key")
    seen[other] = true
  end
  assert(base == key("k", false, false, "compiled_v2"), "the format is not this one's")
end

--- A compile kept comes back whole, bytes, uses and all, and a row no
--- build has used for thirty days goes the next time one is written.
local function test_a_kept_compile_comes_back_whole(tmp: string)
  local path = tmp .. "/cache/cache.db"
  local cache = assert(shared_compiles.open(path))
  local day = 24 * 3600 * 1000000000
  local lua = "return {}\n"
  local bytecode = "\27Lua\0\1\2\255"
  assert(shared_compiles.settle(cache, { kept = {
    { key = "old", lua = lua, bytecode = bytecode, references = {}, stale = {},
      fact_wraps = 0, parameter_checks = 0 },
  }, used = {} }, 1))
  assert(shared_compiles.settle(cache, { kept = {
    { key = "new", lua = lua, bytecode = bytecode, references = {
      { module = "c", member = "Box.value", line = 7 },
      { module = "cosmic.fs", member = "Stat.size", line = 12 },
    }, stale = {
      { stage = "declared", file = "new.tl", code = "float_key", line = 3, count = 1 },
      { stage = "scoped", file = "new.tl", code = "unused_local", line = 9, count = 2 },
    }, fact_wraps = 0, parameter_checks = 0 },
  }, used = {} }, 31 * day))
  local found = assert(shared_compiles.look(cache, "new", "new.tl"))
  assert(found.lua == lua and found.bytecode == bytecode)
  assert(#found.references == 2 and found.references[2].module == "cosmic.fs" and
      found.references[2].member == "Stat.size" and found.references[2].line == 12)
  assert(#found.stale == 2)
  local late = assert(found.stale[2])
  assert(late.stage == "scoped" and late.file == "new.tl" and late.code == "unused_local" and late.line == 9 and late.count == 2)
  local gone, trouble = shared_compiles.look(cache, "old", "old.tl")
  assert(gone == nil and trouble == "", "a row unused for thirty days was kept")
  shared_compiles.close(cache)
end

--- Past its bound, the cache keeps the rows most lately used: one
--- written long ago but used now stays, and the rows neither written nor
--- used since go.
local function test_past_its_bound_the_least_lately_used_go(tmp: string)
  local cache = assert(shared_compiles.open(tmp .. "/cache/cache.db"))
  local function kept(key: string): shared_compiles.Kept
    return { key = key, lua = "return {}\n", bytecode = "\27Lua", references = {}, stale = {},
      fact_wraps = 0, parameter_checks = 0 }
  end
  for at, key in ipairs({ "k1", "k2", "k3" }) do
    assert(shared_compiles.settle(cache, { kept = { kept(key) }, used = {} }, at))
  end
  local sizes = assert(cache.db:rows("SELECT DISTINCT size FROM compiled_v2"))
  assert(#sizes == 1, "rows of one shape differ in size")
  local size = sizes[1]:integer(1)
  assert(shared_compiles.settle(cache, { kept = { kept("k4") }, used = { "k1" } }, 5, 2 * size))
  local left = assert(cache.db:rows("SELECT key FROM compiled_v2 ORDER BY key"))
  shared_compiles.close(cache)
  local first, second = left[1], left[2]
  assert(#left == 2 and first ~= nil and second ~= nil and first:text(1) == "k1" and second:text(1) == "k4",
    tostring(first and first:text(1)) .. " " .. tostring(second and second:text(1)))
end

--- A static file's compressions are bounded with the rest: past the bound the least lately used go, and one taken
--- since it was kept counts as used then.
local function test_past_its_bound_the_least_lately_used_compressions_go(tmp: string)
  local cache = assert(shared_compiles.open(tmp .. "/cache/cache.db"))
  local function row(path: string): importer.Shared.Compressed
    return { path = path, sha256 = "s", rules = "r", core = "c", gzip = "g", zstd = nil }
  end
  for at, path in ipairs({ "a", "b", "c" }) do
    assert(shared_compiles.keep_compressed(cache, { row(path) }, {}, at))
  end
  local size = assert(assert(cache.db:rows("SELECT size FROM compressed_v1 WHERE path = 'a'"))[1]):integer(1)
  local taken = assert(shared_compiles.look_compressed(cache, row("a")))
  assert(taken.gzip == "g" and taken.zstd == nil, "a row came back other than kept")
  assert(shared_compiles.keep_compressed(cache, { row("d") }, { taken }, 5, 2 * size))
  local left = assert(cache.db:rows("SELECT path FROM compressed_v1 ORDER BY path"))
  shared_compiles.close(cache)
  local first, second = left[1], left[2]
  assert(#left == 2 and first ~= nil and second ~= nil and first:text(1) == "a" and second:text(1) == "d",
    tostring(first and first:text(1)) .. " " .. tostring(second and second:text(1)))
end

--- A build that meets a damaged cache, at its open or a lookup, of compiles or of compressions, goes on without it and
--- empties it, and the next one's rows stand.
local function test_a_damaged_cache_is_emptied(tmp: string)
  local path = tmp .. "/cache/cache.db"
  local function row(name: string): importer.Shared.Compressed
    return { path = name, sha256 = "s", rules = "r", core = "c", gzip = ("g"):rep(900), zstd = nil }
  end
  local function statics(): importer.Shared.Statics?
    local build = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = path }))
    build.finish()
    local open = assert(build.statics)
    return open()
  end
  local function damage(first: integer)
    local cache = assert(shared_compiles.open(path))
    for i = 1, 40 do
      assert(shared_compiles.keep_compressed(cache, { row(tostring(i)) }, {}, i))
    end
    shared_compiles.close(cache)
    local bytes = assert(Fs.read(path))
    assert(Fs.write(path, bytes:sub(1, first - 1) .. ("\xff"):rep(#bytes - first + 1)))
  end
  local function empty(): boolean
    local cache, why = shared_compiles.open(path)
    assert(cache ~= nil, why)
    local count = assert(assert(cache.db:rows("SELECT count(*) FROM compressed_v1"))[1]):integer(1)
    shared_compiles.close(cache)
    return count == 0
  end
  damage(4097)
  local read = assert(statics())
  assert(read.look(row("1")) == nil)
  read.finish()
  assert(empty(), "compressions")
  damage(4097)
  local build = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = path }))
  assert(build.parse("analyzer", "hash", false) == nil)
  build.finish()
  assert(empty(), "compiles")
end

--- A real query failure mentioning malformed is not evidence that a
--- database may be renamed while another connection holds its WAL.
local function test_a_query_failure_leaves_other_connections_and_files_alone(tmp: string)
  local path = tmp .. "/cache/cache.db"
  local build = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = path }))
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("DROP TABLE parsed_v1"))
  assert(holder:exec("CREATE VIEW parsed_v1 AS SELECT * FROM missing_malformed_table"))
  local sibling = path .. ".corrupt-older"
  assert(Fs.write(sibling, "earlier evidence"))
  local files = { path, path .. "-wal", path .. "-shm", sibling }
  local inodes: mut {integer} = {}
  for index, file in ipairs(files) do
    inodes[index] = assert(Fs.stat(file)).ino
  end
  local bytes = assert(Fs.read(path))
  local wal = assert(Fs.read(path .. "-wal"))
  assert(build.parse("analyzer", "hash", false) == nil)
  assert(build.parse("analyzer", "hash", false) == nil)
  build.finish()
  build.finish()
  for index, file in ipairs(files) do
    assert(assert(Fs.stat(file)).ino == inodes[index], file)
  end
  assert(assert(Fs.read(path)) == bytes and assert(Fs.read(path .. "-wal")) == wal)
  assert(assert(Fs.read(sibling)) == "earlier evidence")
  assert(#assert(Fs.list(Fs.dirname(path))) == 4, "a cache was renamed or replaced")
  assert(holder:exec("CREATE TABLE healthy (value TEXT)"))
  assert(holder:exec("INSERT INTO healthy VALUES ('still usable')"))
  local reader = assert(Sqlite.open(path))
  assert(Array.at(assert(reader:rows("SELECT value FROM healthy")), 1):text(1) == "still usable")
  assert(reader:close())
  assert(holder:close())
  assert(not assert(Fs.status(path .. "-wal")).exists, "the failed build kept a connection open")
end

--- A meminfo that says the host has memory for every copy: what it has free is not what these tests check.
local plenty <const> = "MemAvailable: 1073741824 kB\n"

--- Many modules are compiled in copies of the process, and each comes
--- back as the copy that had it made it: its own Lua and bytecode, its
--- counts. A module no copy made a compile of is nil, for the build to
--- make. Fewer than a copy is worth are not made at once.
local function test_many_compiles_made_at_once_come_back_each_its_own(tmp: string)
  local build = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = tmp .. "/cache/cache.db" }))
  local fan = assert(build.fan)
  local due: mut {importer.Module} = {}
  for index = 1, 400 do
    local path = "suite.m" .. tostring(index)
    due[index] = { path = path, file = "suite/m" .. tostring(index) .. ".tl", kind = "module", source = "",
      source_hash = "", requires = {}, tests = {}, inputs = nil, key = "key of " .. path }
  end
  local function make(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?
    assert(rest[m.path] == nil, "a module being made is not among those yet to make")
    if m.path == "suite.m7" then return nil end
    return { lua = "-- lua of " .. m.path, bytecode = "bytecode of " .. m.path, references = {},
      stale = { { stage = "checked", file = m.file, code = "map_field", line = #m.path, count = 1 } },
      fact_wraps = #m.path, parameter_checks = 2 }
  end
  assert(fan({ assert(due[1]), assert(due[2]) }, true, make) == nil, "two modules are the process's own")
  fanout.meminfo = plenty
  local fanned = fan(due, true, make)
  fanout.meminfo = nil
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  if fanned == nil then
    Test.skip("this host made no copy of the process, though it has more than one processor: COSMIC_COMPILE_COPIES, memory room or a refused fork")
  end
  local made = assert(fanned)
  for _, m in ipairs(due) do
    local found = made.look(m)
    if m.path == "suite.m7" then
      assert(found == nil, "a module no copy compiled came back")
    else
      assert(found ~= nil, "no copy made the compile of " .. m.path .. ": one was not forked, or ended badly")
      assert(found.lua == "-- lua of " .. m.path and found.bytecode == "bytecode of " .. m.path, m.path)
      assert(found.fact_wraps == #m.path and found.parameter_checks == 2 and #found.references == 0)
      local spot = assert(found.stale[1])
      assert(#found.stale == 1 and spot.file == m.file and spot.stage == "checked" and spot.code == "map_field" and
          spot.line == #m.path and spot.count == 1, m.path)
    end
  end
  assert(made.look({ path = "suite.other", file = "suite/other.tl", kind = "module", source = "", source_hash = "",
    requires = {}, tests = {}, inputs = nil, key = "another key" }) == nil)
  made.close()
  -- What was made at once is this run's alone until the build keeps it.
  assert(not assert(build.known)(assert(due[1]), true))
  build.finish()
end

--- Many parses are made in copies of the process, and each comes back as its copy made it, by its source and whether
--- its lines are mapped. A source no copy made a parse of is nil, for the build to parse.
local function test_many_parses_made_at_once_come_back_each_its_own(tmp: string)
  local build = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = tmp .. "/cache/cache.db" }))
  local fan_parses = assert(build.fan_parses)
  local count = 400
  fanout.meminfo = plenty
  local fanned = fan_parses(count, function(copy: integer, copies: integer): {importer.Shared.ParseMade}
    local out: mut {importer.Shared.ParseMade} = {}
    for index = copy, count, copies do
      if index ~= 7 then
        out[#out + 1] = { source_hash = "hash" .. tostring(index), mapped = index % 2 == 0,
          parse = { requires = { "suite.r" .. tostring(index) }, rows = "rows of " .. tostring(index) } }
      end
    end
    return out
  end)
  fanout.meminfo = nil
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  if fanned == nil then
    Test.skip("this host made no copy of the process, though it has more than one processor: COSMIC_COMPILE_COPIES, memory room or a refused fork")
  end
  local made = assert(fanned)
  for index = 1, count do
    local found = made.look("hash" .. tostring(index), index % 2 == 0)
    if index == 7 then
      assert(found == nil, "a source no copy parsed came back")
    else
      assert(found ~= nil, "no copy made the parse of source " .. tostring(index) .. ": one was not forked, or ended badly")
      assert(found.rows == "rows of " .. tostring(index) and found.requires[1] == "suite.r" .. tostring(index))
      assert(made.look("hash" .. tostring(index), index % 2 ~= 0) == nil, "a parse came back for the other mapping")
    end
  end
  made.close()
  build.finish()
end
