--- The environment `load` gives a chunk it is handed none for: the base functions that reach nothing else and the pure
--- libraries, and no path to `require`, `package` or the globals. A program that needs more passes an environment.
local Env = require("cosmic.env")
local Globals = require("internal.cosmic.globals")
local Svg = require("cosmic.svg")
local Test = require("cosmic.test")

Test.policy{}

--- Runs `source` as a chunk with the default environment and returns what the chunk returns.
local function run(source: string): any
  local chunk, why = load(source, "=load_env", "t")
  assert(chunk ~= nil, tostring(why))
  local value: any = chunk()
  return value
end

local function test_a_chunk_with_no_environment_reads_neither_require_nor_package_nor_the_globals()
  assert(run("return require") == nil, "require")
  assert(run("return package") == nil, "package")
  assert(run("return _G") == nil, "_G")
  assert(run("return rawget(_ENV, 'require')") == nil, "rawget of require")
  assert(run("return rawget(_ENV, '_G')") == nil, "rawget of _G")
  assert(run("return os") == nil and run("return io") == nil and run("return debug") == nil, "os, io, debug")
end

local function test_the_environment_has_no_metatable_that_leads_back_to_the_globals()
  assert(run("return getmetatable(_ENV)") == nil, "the environment has a metatable")
  assert(run("return select('#', getmetatable('x'))") == 1)
  -- The string metatable a chunk reads is a copy that reaches a copy of the string library alone.
  assert(run("return getmetatable('x').__index == string") == false)
  assert(run("return type(getmetatable('x').__index.rep)") == "function")
  assert(run("return getmetatable(print)") == nil)
end

--- The chunk walks its own environment and the tables in it, and returns the first name that reaches the globals, `require` or
--- `package` (given as its arguments), or nil.
local WALK <const> = [[
local globals, require_function, package_table, host = ...
local function reaches(value)
  if value == globals or value == require_function or value == package_table then return true end
  for _, held in ipairs(host) do
    if value == held then return true end
  end
  return false
end
local count = 0
for name, value in pairs(_ENV) do
  count = count + 1
  if reaches(value) then return name end
  if type(value) == 'table' and value ~= _ENV then
    for inner_name, inner in pairs(value) do
      if reaches(inner) then return name .. '.' .. tostring(inner_name) end
    end
  end
end
if count < 20 then return 'nearly empty: ' .. count end
return nil
]]

local function test_nothing_the_environment_holds_is_the_globals_or_require_or_package_or_a_table_holding_them()
  local globals = Globals.table()
  assert(globals["require"] ~= nil and globals["package"] ~= nil and globals["_G"] ~= nil)
  local chunk = assert(load(WALK, "=walk", "t"))
  -- The host's libraries and the metatable of its strings, which a chunk must not be handed or write to.
  local host_chunk = assert(load("return { string, table, math, utf8, coroutine, getmetatable(''), " ..
      "getmetatable('').__index }", "=host_values", "t", globals))
  local host: any = host_chunk()
  local found: any = chunk(globals, globals["require"], globals["package"], host)
  assert(found == nil, tostring(found))
end

local function test_a_load_the_chunk_makes_is_held_to_the_same_environment()
  assert(run("return load('return require')()") == nil, "a nested load reads require")
  assert(run("return load('return package')()") == nil, "a nested load reads package")
  assert(run("return load('return load')() ~= nil") == true, "load is in the environment")
end

local function test_a_chunk_given_an_environment_reads_what_it_names()
  assert(run("return 1 + 1") == 2)
  local globals = Globals.table()
  local chunk = assert(load("return require, package, _G", "=whole", "t", globals))
  local first: any = chunk()
  assert(first == globals["require"], "the globals give require")
  local bare = assert(load("return require", "=bare", "t", {}))
  local none: any = bare()
  assert(none == nil, "an environment that names nothing gives nothing")
end

--- What the host reads of `name` in its own libraries, with the globals as the chunk's environment.
local function host_reads(source: string): any
  local chunk = assert(load(source, "=host", "t", Globals.table()))
  local value: any = chunk()
  return value
end

local function test_a_chunk_that_writes_into_a_library_changes_its_own_copy_and_not_the_hosts()
  run("string.rep = function() return 'POISON' end")
  assert(host_reads("return ('a'):rep(2)") == "aa", "string.rep reached the host")
  run("table.insert = function() error('POISON') end math.floor = function() return -1 end")
  run("utf8.char = function() return 'POISON' end coroutine.wrap = function() return 'POISON' end")
  assert(host_reads("local t = {} table.insert(t, 1) return #t") == 1, "table.insert reached the host")
  assert(host_reads("return math.floor(1.5)") == 1, "math.floor reached the host")
  assert(host_reads("return utf8.char(65)") == "A", "utf8.char reached the host")
  assert(host_reads("return type(coroutine.wrap(function() end))") == "function", "coroutine.wrap reached the host")
  -- The next chunk starts from the libraries as they were.
  assert(run("return string.rep('a', 2)") == "aa", "a chunk saw what another wrote")
end

local function test_a_chunk_that_writes_through_a_strings_metatable_changes_a_copy()
  run("getmetatable('').__index.rep = function() return 'POISON' end")
  run("getmetatable('').__index = {}")
  run("rawset(getmetatable(''), '__index', nil)")
  assert(host_reads("return ('a'):rep(2)") == "aa", "the string metatable reached the host")
  assert(host_reads("return getmetatable('').__index == string") == true, "the host's string metatable changed")
end

local function test_a_default_environment_holds_no_state_of_the_host_and_no_way_to_make_a_binary_chunk()
  assert(run("return string.dump") == nil, "string.dump")
  assert(run("return math.random") == nil and run("return math.randomseed") == nil, "math.random")
  assert(run("return collectgarbage") == nil, "collectgarbage")
  assert(run("return warn") == nil, "warn")
  assert(run("return type(math.floor) == 'function' and type(string.rep) == 'function'") == true)
end

--- No `load` loads a binary chunk, with an environment or without one, in a chunk or in the host: Lua checks no bytecode,
--- so a hand-made chunk reaches anything an instruction can. The mode 'b' is refused by name, and a binary chunk given
--- the mode "t" or none is refused by Lua.
local function test_no_load_loads_a_binary_chunk()
  local made = assert(load("return string.dump(load('return 1'))", "=made", "t", Globals.table()))
  local binary: any = made()
  for _, call in ipairs({
      "return load(b, '=b', 'b')", "return load(b, '=b', 'b', {})", "return load(b, '=b', 'bt', {})",
  }) do
    local in_chunk = assert(load("local b = ... local ok, why = pcall(function() " .. call .. " end) return ok, why", "=inner", "t"))
    local ok_chunk, why_chunk: any, any = in_chunk(binary)
    assert(ok_chunk == false and tostring(why_chunk):find("mode 'b' is refused", 1, true) ~= nil, call .. ": " ..
        tostring(why_chunk))
    local in_host = assert(load("local b = ... local ok, why = pcall(function() " .. call .. " end) return ok, why", "=host", "t",
      Globals.table()))
    local ok_host, why_host: any, any = in_host(binary)
    assert(ok_host == false and tostring(why_host):find("mode 'b' is refused", 1, true) ~= nil, call .. ": " ..
        tostring(why_host))
  end
  for _, call in ipairs({ "return load(...)", "return load(..., '=b')", "return load(..., '=b', 't', {})" }) do
    local plain = assert(load(call, "=plain", "t", Globals.table()))
    local chunk, why: any, any = plain(binary)
    assert(chunk == nil and tostring(why):find("attempt to load a binary chunk", 1, true) ~= nil, call .. ": " ..
        tostring(why))
  end
end

--- What a chunk the global `load` built, with the globals as its environment, says of a call of `require` (given as
--- the source of the call, `name` its argument): true and the value, or false and the message.
local function required_by_loaded(call: string, name: string, chunkname: string): (boolean, any)
  local chunk = assert(load("local name = ... local ok, value = pcall(function() return " .. call ..
    " end) return ok, value", chunkname, "t", Globals.table()))
  local ok, value: any, any = chunk(name)
  return ok == true, value
end

--- A chunk no checker read may not require the tool's raw tables, or `package` or `_G`, which reach them, however it
--- calls `require` and whatever it names itself: only the public module that wraps one,
--- which requires it as its own caller.
local function test_a_loaded_chunk_may_not_require_cosmic_internal()
  for _, chunkname in ipairs({ "=loaded", "@cosmic.proc", "plain" }) do
    for _, call in ipairs({ "require(name)", "(function() return require(name) end)()", "select(2, pcall(require, name))",
        "coroutine.wrap(require)(name)", "coroutine.wrap(function() return require(name) end)()" }) do
      for _, name in ipairs({ "internal.cosmic.process", "internal.cosmic", "package", "_G" }) do
        -- `pcall(require, name)` returns the message where the others raise it.
        local _, value = required_by_loaded(call, name, chunkname)
        assert(tostring(value):find("are the tool's own", 1, true),
          chunkname .. ": " .. call .. " " .. name .. ": " .. tostring(value))
      end
    end
    local ok, value = required_by_loaded("require(name)", "cosmic.fs", chunkname)
    -- A module has one spelling: the searchers read no slash as a dot.
    local _, slashed = required_by_loaded("require(name)", "internal/cosmic/process", chunkname)
    assert(tostring(slashed):find("not found", 1, true), chunkname .. ": " .. tostring(slashed))
    assert(ok and value == require("cosmic.fs"), chunkname .. ": the public module: " .. tostring(value))
  end
  -- A name that only begins with the prefix's letters is any other module's.
  local ok, value = required_by_loaded("require(name)", "internal.cosmicx", "=loaded")
  assert(not ok and not tostring(value):find("the tool's own", 1, true), tostring(value))
end

--- Nor may it require the tool's modules that run a name or a text they are handed as a chunk of the tree's, which is
--- served the raw tables: either would hand it them.
local function test_a_loaded_chunk_may_not_require_the_tools_loaders()
  local _, through = required_by_loaded("require('internal.build.load_module').load(name)", "internal.cosmic.process", "=loaded")
  assert(tostring(through):find('require("internal.build.load_module")', 1, true), tostring(through))
  for _, name in ipairs({ "internal.build.load_module", "internal.build.standalone" }) do
    for _, call in ipairs({ "require(name)", "select(2, pcall(require, name))" }) do
      local _, value = required_by_loaded(call, name, "@cosmic.proc")
      assert(tostring(value):find("are the tool's own", 1, true), call .. " " .. name .. ": " .. tostring(value))
    end
  end
end

--- Nor may it borrow the trust of a tree function that calls what it is handed: one that calls it with a value it is
--- handed too ([`Svg.map`]), or that raises again what a function raised ([`Env.with`]), with `require` as the handler of
--- an `xpcall` around it, which runs on the frame of `error`.
local function test_a_loaded_chunk_may_not_have_a_tree_function_require_cosmic_internal()
  -- `require` and no other way to the tables: `package.loaded` of the globals holds them.
  local globals = Globals.table()
  local held: mut {string: any} = { require = globals["require"], pcall = globals["pcall"], select = globals["select"] }
  local mapped = assert(load("local name, map = ... return select(2, pcall(map, { name }, require))", "=loaded", "t",
      held))
  local handled = assert(load([=[
    local name, with = ...
    -- A refusal raises in the handler, which Lua calls again on the refusal's message: loaded as a module of that
    -- name, the message ends it there, where a search for it would raise again on a longer one, and so on.
    local refused = select(2, pcall(require, name))
    package.loaded[refused] = refused
    local _, value = xpcall(function()
      with("COSMIC_LOAD_ENV_TEST", nil, function() error(name, 0) end)
    end, require)
    package.loaded[refused] = nil
    return value
  ]=], "=loaded", "t", Globals.table()))
  for _, name in ipairs({ "internal.cosmic.process", "package", "_G" }) do
    local by_map, by_handler: any, any = mapped(name, Svg.map), handled(name, Env.with)
    assert(tostring(by_map):find("are the tool's own", 1, true), name .. ": " .. tostring(by_map))
    assert(tostring(by_handler):find("are the tool's own", 1, true), name .. ": " .. tostring(by_handler))
  end
end

--- A chunk named with '@' by `load` is named with '=' instead, which Lua shows the same way.
local function test_a_loaded_chunk_named_with_an_at_sign_is_shown_by_its_name()
  local chunk = assert(load("error('here')", "@cosmic.proc", "t"))
  local ok, why = pcall(function() chunk() end)
  assert(not ok and tostring(why) == "cosmic.proc:1: here", tostring(why))
end
