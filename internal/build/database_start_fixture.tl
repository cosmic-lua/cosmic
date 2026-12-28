--- Shared helpers for core/database_start_test.tl and core/database_start_sandbox_test.tl: fixture databases built
--- with the tree's own schema, starting a bare core directly against a fixture database past its launcher, and
--- parsing the lines a fixture program prints. Test support.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local schema = require("internal.build.schema")

local record database_start_fixture
  --- A module of a fixture database: Lua source, compiled to the
  --- bytecode the store loads, and the names it requires.
  record Module
    name: string
    kind: string
    source: string
    requires: {string}
  end

  --- What a fixture database records of itself.
  record Made
    --- The program the database names as `main`, or nil if unset.
    main?: string
    --- The digest of the core the database was written for, or nil if unset.
    core?: string
    --- Whether it carries the standard library modules its programs load.
    library: boolean
  end
end

local type Module = database_start_fixture.Module
local type Made = database_start_fixture.Made

local function text(value: string): Sqlite.Value
  return { text = value }
end

local function blob(value: string): Sqlite.Value
  return { blob = value }
end

--- Returns the modules `roots` need (with the names each requires) and their bytecode, read from the running binary's
--- rows for a program that loads the same libraries as this test. [`Store.requires`] and [`Store.bytecode`] cover any
--- module in this test's closure.
local function closure(roots: {string}): {Module}, {string:string}
  local found: mut {Module} = {}
  local bytecode: mut {string:string} = {}
  local seen: mut {string:boolean} = {}
  local function visit(name: string)
    if seen[name] == true then return end
    seen[name] = true
    local code, _ = Store.bytecode(name)
    if code == nil then return end
    local requires = assert(Store.requires(name))
    bytecode[name] = code
    found[#found + 1] = { name = name, kind = "module", source = "", requires = requires }
    for _, required in ipairs(requires) do
      visit(required)
    end
  end
  for _, root in ipairs(roots) do
    visit(root)
  end
  return found, bytecode
end

local LIBRARY <const> = { "cosmic.store", "cosmic.proc", "cosmic.child", "cosmic.sys", "cosmic.fs" }

--- A row of the `meta` table.
local record Meta
  key: string
  value: string
end

--- Writes a fixture database to `path` containing `modules`, the library modules they load if `made.library` is true,
--- and the meta rows specified by `made`.
function database_start_fixture.write_database(path: string, modules: {Module}, made: Made)
  local _, _ = Fs.remove(path)
  local db = assert(schema.hold(assert(Sqlite.open(path, { writable = true }))))
  local rows: mut {Module} = {}
  local bytecode: mut {string:string} = {}
  if made.library then
    local library, codes = closure(LIBRARY)
    for _, module in ipairs(library) do
      rows[#rows + 1] = module
    end
    for name, code in pairs(codes) do
      bytecode[name] = code
    end
  end
  for _, module in ipairs(modules) do
    rows[#rows + 1] = module
    local chunk = assert(load(module.source, "=" .. module.name))
    bytecode[module.name] = string.dump(chunk, true)
  end
  for _, module in ipairs(rows) do
    -- Each row came from `closure` or `modules`, and both filled `bytecode` under its name.
    local code = assert(bytecode[module.name], "no bytecode for " .. module.name)
    assert(db:run("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, " ..
        "tests, source) VALUES (?1, ?2, ?3, X'', X'', deflate(?4), '', X'')",
      { text(module.name), text(module.name), text(module.kind), blob(code) }))
    for _, required in ipairs(module.requires) do
      assert(db:run("INSERT OR IGNORE INTO imports (path, requires) VALUES (?1, ?2)",
        { text(module.name), text(required) }))
    end
  end
  local meta: mut {Meta} = { { key = "runtime_basis", value = "fixture-basis" } }
  local main = made.main
  if main ~= nil then meta[#meta + 1] = { key = "main", value = main } end
  local core = made.core
  if core ~= nil then meta[#meta + 1] = { key = "core_sha256", value = core } end
  for _, pair in ipairs(meta) do
    assert(db:run("INSERT INTO meta (key, value) VALUES (?1, ?2)",
      { text(pair.key), text(pair.value) }))
  end
  assert(db:close())
end

--- Returns the digest of the core the tests start, as recorded by a database that the core can run against.
function database_start_fixture.core_digest(): string
  return (assert(Store.meta("host_image"), "this process has no core digest to record"))
end

--- Returns the path to the core to start bare, or nil if this process has no core to relaunch (a host program, which
--- a bare core is not).
local function core_path(): string?
  local relaunch, _ = Proc.relaunch()
  if relaunch == nil then return nil end
  return relaunch.argv[1]
end

--- Returns the path to the core to start bare, or skips the test if this process has no core to relaunch.
function database_start_fixture.core_or_skip(): string
  local core = core_path()
  if core == nil then Test.skip("this program has no core to start bare: it is a host program") end
  local found = assert(core, "Test.skip ends the test where there is no core")
  return found
end

--- Returns the environment for starting a bare core: this program's environment without the portable startup test
--- variables.
function database_start_fixture.environment(): {string:string}
  local env = Test.environment()
  env["COSMIC_PORTABLE_STARTUP_TEST_READY"] = nil
  env["COSMIC_PORTABLE_STARTUP_TEST_GO"] = nil
  return env
end

function database_start_fixture.run(argv: {string}): Child.Result
  return (assert(Child.run(argv, { env = database_start_fixture.environment(), stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(30) })))
end

--- Parses `output` lines of the form `name<TAB>value` into a table from name to value.
function database_start_fixture.fields(output: string): {string:string}
  local out: mut {string:string} = {}
  for line in output:gmatch("([^\n]*)\n") do
    local name, value = line:match("^([^\t]+)\t(.*)$")
    if name ~= nil and value ~= nil then out[name] = value end
  end
  return out
end

--- A program that reports what it runs against.
local INFO <const> = [==[
local Store = require("cosmic.store")
local Proc = require("cosmic.proc")
local Child = require("cosmic.child")
local function say(name, value) print(name .. "\t" .. tostring(value)) end
return function(args)
  if args[1] == "child" then
    say("child_databases", #Store.databases())
    say("child_main", Store.meta("main"))
    say("child_args", table.concat(args, "|"))
    return 0
  end
  local relaunch = assert(Proc.relaunch())
  say("arg0", args[0])
  say("args", table.concat(args, "|"))
  say("databases", #Store.databases())
  say("main", Store.meta("main"))
  say("context", Store.meta("runtime_context"))
  say("host_image", Store.meta("host_image"))
  say("runtime", Store.meta("runtime") ~= nil)
  say("artifact", Store.meta("artifact"))
  say("executable", Proc.executable())
  say("relaunch", table.concat(relaunch.argv, "|"))
  -- A relaunch hands on the descriptor this core reads its database
  -- through, at 253, and names it so, and nothing else.
  local only_env = relaunch.env["COSMIC_PORTABLE_DATABASE_FD"] == "253"
  for name, _ in pairs(relaunch.env) do
    if name ~= "COSMIC_PORTABLE_DATABASE_FD" then only_env = false end
  end
  local only_fd = relaunch.fds[253] ~= nil
  for number, _ in pairs(relaunch.fds) do
    if number ~= 253 then only_fd = false end
  end
  say("relaunch_env", only_env)
  say("relaunch_fds", only_fd)
  if args[1] == "sandboxed" then
    -- This program's own file is the core, which the start runs with no grant of it.
    local result, why = Child.run({ Proc.executable(), "child", "z" },
      { timeout_ns = Child.FOREVER, policy = {}, stdout = "capture", stderr = "capture" })
    if result == nil then
      say("sandbox_refused", why)
    else
      say("child_code", result.code)
      say("child_stderr", result.stderr)
      print(result.stdout)
    end
  end
  if args[1] == "spawn" then
    local argv = {}
    for _, word in ipairs(relaunch.argv) do argv[#argv + 1] = word end
    argv[#argv + 1] = "child"
    argv[#argv + 1] = "x y"
    local result = assert(Child.run(argv, { timeout_ns = Child.FOREVER, env = relaunch.env, fds = relaunch.fds,
      cwd = relaunch.cwd, stdout = "capture", stderr = "capture" }))
    say("child_code", result.code)
    say("child_stderr", result.stderr)
    print(result.stdout)
  end
  return 0
end
]==]

function database_start_fixture.info_module(): Module
  return { name = "probe.main", kind = "main", source = INFO, requires = LIBRARY }
end

--- Writes a fixture database running `INFO` in `tmp` (named `name`, or `program.db` by default) and returns its path.
function database_start_fixture.info_database(tmp: string, name?: string): string
  local path = tmp .. "/" .. (name or "program.db")
  database_start_fixture.write_database(path, { database_start_fixture.info_module() },
    { main = "probe.main", core = database_start_fixture.core_digest(), library = true })
  return path
end

return database_start_fixture
