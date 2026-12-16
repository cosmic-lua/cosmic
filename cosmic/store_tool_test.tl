--- The cases of cosmic/store_test.tl that start this program, where the binary's own database is the last one searched. It declares
--- `tool` because it starts this program; the cases that read the store
--- beyond their closure are in cosmic/store_handles_test.tl.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local test_child = require("internal.build.test_child")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")

--- The program itself, which the test starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- The child that runs as the program does: the binary's own database is the one [`Store.databases`] ends with, and
--- every module there the searcher hands a raw value is a wrapper the core grants one. A project database then attached
--- holds an impostor under each of those names and under one ordinary `build.*` module; each wrapper must still come
--- from the binary with its raw value, and the ordinary one from the project.
test_child.register("shadowing", function(argv: {string}): integer
  local search = assert(package.searchers[#package.searchers])
  local databases = Store.databases()
  local binary = assert(databases[#databases])
  local wrappers: mut {string} = {}
  local ordinary: string? = nil
  for _, row in ipairs((assert(binary:rows(
      "SELECT path FROM modules WHERE kind = 'module' ORDER BY path")))) do
    local name = row:text(1)
    local _, extra = search(name)
    if extra is table then
      table.insert(wrappers, name)
    elseif ordinary == nil and name:sub(1, 15) == "internal.build." then
      ordinary = name
    end
  end
  assert(ordinary ~= nil, "no ordinary build.* module to compare")

  local db = assert(Sqlite.open((argv[1] or ""), { writable = true }))
  assert(db:exec("CREATE TABLE modules (path TEXT, bytecode BLOB, " ..
      "kind TEXT, source TEXT, file TEXT); CREATE TABLE meta (key TEXT, value TEXT)"))
  -- An impostor returns its first argument, which the real loader never does.
  local impostor = string.dump(function(...: any): any return ... end)
  local names: mut {string} = { ordinary }
  for _, name in ipairs(wrappers) do
    table.insert(names, name)
  end
  for _, name in ipairs(names) do
    assert(db:run("INSERT INTO modules (path, bytecode, kind) VALUES (?1, deflate(?2), 'module')",
      { { text = name }, { blob = impostor } }))
  end
  assert(db:close())
  assert(Store.attach((argv[1] or ""), { unchecked_bytecode = true }))

  for _, name in ipairs(wrappers) do
    local _, extra = search(name)
    assert(extra is table, name .. " was shadowed by the project's database")
    print("wrapper " .. name)
  end
  local loader, extra = search(ordinary)
  if type(loader) ~= "function" then
    error(ordinary .. " has no loader: " .. tostring(loader))
  end
  assert(extra == ordinary and loader("impostor") == "impostor",
    ordinary .. " did not resolve project first")
  return 0
end)

--- Every wrapper the core hands a raw value resolves from the binary's
--- own database ahead of a project's, so a project cannot shadow one
--- into an untrusted load without its raw value -- while any other
--- `build.*` name still resolves project first.
local function test_a_project_cannot_shadow_a_raw_value_wrapper(tmp: string)
  local started = Test.cosmic(test_child.words(tmp, "cosmic.store_tool_test", "shadowing", { tmp .. "/project.db" }),
    { env = { XDG_CACHE_HOME = tmp .. "/cache" },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stderr))
  local out = assert(result.stdout)
  for _, name in ipairs({ "internal.build.artifact", "cosmic.fuzz", "cosmic.store" }) do
    assert(out:find("wrapper " .. name .. "\n", 1, true), name .. " not found: " .. out)
  end
end

--- The searcher loads a module's bytecode stored as `string.dump` wrote
--- it, and inflates one an older build stored deflated. A row that is
--- neither is refused by name, one with no bytecode as kept for its source
--- alone, and one that only opens as a chunk by Lua's loader: `require`
--- raises for each.
test_child.register("stored", function(argv: {string}): integer
  local db = assert(Sqlite.open((argv[1] or ""), { writable = true }))
  assert(db:exec("CREATE TABLE modules (path TEXT, bytecode BLOB, kind TEXT, source TEXT, file TEXT); " ..
      "CREATE TABLE meta (key TEXT, value TEXT)"))
  local chunk = string.dump(function(...: any): any return ... end, true)
  assert(db:run("INSERT INTO modules (path, bytecode, kind) VALUES ('project.packed', deflate(?1), 'module')",
    { { blob = chunk } }))
  assert(db:run("INSERT INTO modules (path, bytecode, kind) VALUES ('project.plain', ?1, 'module')",
    { { blob = chunk } }))
  assert(db:run("INSERT INTO modules (path, bytecode, kind) VALUES ('project.neither', ?1, 'module')",
    { { blob = "return 1" } }))
  assert(db:exec("INSERT INTO modules (path, bytecode, kind, source) VALUES ('project.source_only', X'', 'module', " ..
      "'return 1')"))
  assert(db:run("INSERT INTO modules (path, bytecode, kind) VALUES ('project.damaged', ?1, 'module')",
    { { blob = chunk:sub(1, 12) .. "not the rest of a chunk" } }))
  assert(db:close())
  assert(Store.attach((argv[1] or ""), { unchecked_bytecode = true }))
  local search = assert(package.searchers[#package.searchers])
  for _, name in ipairs({ "project.packed", "project.plain" }) do
    local loader = search(name)
    if type(loader) ~= "function" then
      error(name .. " has no loader: " .. tostring(loader))
    end
    assert(loader(name) == name, name)
    local bytes = assert(Store.bytecode(name))
    assert(bytes == chunk, name .. "'s bytecode is answered as it was dumped")
  end
  local ok, trouble = pcall(search, "project.neither")
  assert(not ok and tostring(trouble):find("bad bytecode of module 'project.neither'", 1, true) ~= nil,
    tostring(trouble))
  -- One kept for its source alone says so, not that a deflate stream is truncated.
  local kept, kept_trouble = pcall(search, "project.source_only")
  assert(not kept and tostring(kept_trouble):find("module 'project.source_only' has no bytecode in this database: " ..
      "it is kept for its source alone", 1, true) ~= nil, tostring(kept_trouble))
  local no_bytecode, no_bytecode_why = Store.bytecode("project.source_only")
  assert(no_bytecode == nil and tostring(no_bytecode_why):find("kept for its source alone", 1, true) ~= nil,
    tostring(no_bytecode_why))
  -- One that opens as a chunk and is none is stored as it is, and Lua's own loader refuses it.
  local loads, load_trouble = pcall(search, "project.damaged")
  assert(not loads and load_trouble ~= nil, "a damaged chunk was loaded")
  local neither, why = Store.bytecode("project.neither")
  assert(neither == nil and tostring(why):find("project.neither", 1, true) ~= nil, why)
  print("stored")
  return 0
end)

local function test_the_searcher_loads_bytecode_stored_as_it_is_or_deflated_and_refuses_any_other(tmp: string)
  local started = Test.cosmic(test_child.words(tmp, "cosmic.store_tool_test", "stored", { tmp .. "/packed.db" }),
    { env = { XDG_CACHE_HOME = tmp .. "/cache" },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stderr))
  assert(assert(result.stdout):find("stored\n", 1, true))
end

--- A seal with no path, in a process whose cache is the test's own: the
--- file is `<cache>/cosmic/sandbox/<digest>.db` and its bytes are the
--- digest's.
local sealing <const> = [[
local Store = require("cosmic.store")

return function(): integer
  print(assert(Store.seal({ "cosmic.codec" })))
  return 0
end
]]

local function test_a_seal_without_a_path_lands_in_the_cache(tmp: string)
  local script = tmp .. "/sealing.tl"
  assert(Fs.write(script, sealing))
  local started = Test.cosmic({ "--standalone", script },
    { env = { XDG_CACHE_HOME = tmp .. "/cache", TMPDIR = tmp },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stderr))
  local digest = (assert(result.stdout):gsub("%s+$", ""))
  local bytes = assert(Fs.read(tmp .. "/cache/cosmic/sandbox/" .. digest .. ".db"))
  assert(Hash.hex_sha256(bytes) == digest)
end
