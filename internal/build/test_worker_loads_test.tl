--- What a worker loads of the tree besides its test's closure is
--- [`worker.loads`] (internal/build/test_worker.tl), and no more: a worker started
--- by hand, as `cosmic test` starts one, runs a module whose closure is
--- small, and what its report says it ran of the tree -- all but Lua's
--- libraries and the core's own -- is that module's closure and
--- [`worker.loads`], which names nothing it did not run. Nor does it run the code that computes a key
--- but the parts it spells (internal.build.key_parts), nor hash through
--- cosmic.hash and cosmic.codec rather than internal.build.digest. It starts this
--- program, so it declares `tool`.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local worker = require("internal.build.test_worker")
-- The module the worker below runs, which its store must hold.
local _ = require("internal.build.key_parts")
local Clock = require("cosmic.clock")

--- The program itself, which it starts as a worker.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- What a worker loads that is no module of the tree: Lua's own
--- libraries, beside the core's [`cosmic.sys`] and `internal.cosmic.*`,
--- which the runtime's identity keys.
local lua <const>: {string:boolean} = {
  _G = true, coroutine = true, debug = true, io = true, math = true, os = true,
  package = true, string = true, table = true, utf8 = true,
}

local function test_a_worker_loads_what_worker_loads_names(tmp: string)
  local root = assert(Fs.absolute("."))
  assert(Fs.mkdirs(tmp .. "/tmp"))
  local started = Test.cosmic({ "test", "--worker", root, "internal.build.key_parts",
    "test_none", tmp .. "/tmp", tmp .. "/children", "", "--store",
    build_paths.resolve(root).projection }, {
      cwd = root, stdin = "null", stdout = "capture", stderr = "stdout",
      fds = { [worker.report_fd] = "capture" }, timeout_ns = Clock.seconds(30),
    })
  local result = assert(Child.run(started.argv, started.options))
  local sent = result.captured[worker.report_fd]
  assert(sent ~= nil, tostring(result.stdout))
  local report = worker.decode(sent)
  assert(report ~= nil, tostring(result.stdout))
  assert(report.message == "internal.build.key_parts has no test named test_none", report.message)
  local ran: mut {string:boolean} = {}
  for _, name in ipairs(report.modules) do
    ran[name] = true
  end
  local listed: mut {string:boolean} = {}
  for _, name in ipairs(worker.loads) do
    listed[name] = true
    assert(ran[name] == true, "worker.loads names " .. name .. ", which a worker did not load")
  end
  for _, name in ipairs(report.modules) do
    if lua[name] ~= true and name ~= "cosmic.sys" and name:match("^internal%.cosmic%.") == nil then
      assert(listed[name] == true, "a worker loaded " .. name .. ", which worker.loads does not name")
    end
  end
  for _, name in ipairs({ "internal.build.declared_key", "internal.build.artifact", "internal.build.core_image",
      "internal.build.launcher", "internal.build.logger", "cosmic.time", "cosmic.log",
      "cosmic.string", "cosmic.hash", "cosmic.codec" }) do
    assert(ran[name] ~= true, "a worker loaded " .. name)
  end
end

--- A worker attaches the store `--store` names, as the runner names it
--- where it is given one: one that is not there fails it before anything
--- loads, naming it, and so does a worker given none.
local function test_a_worker_attaches_the_store_it_is_given(tmp: string)
  local root = assert(Fs.absolute("."))
  assert(Fs.mkdirs(tmp .. "/tmp"))
  local missing = tmp .. "/missing/closure.db"
  local started = Test.cosmic({ "test", "--worker", root, "internal.build.key_parts",
    "test_none", tmp .. "/tmp", tmp .. "/children", "", "--store", missing,
    "internal.build.key_parts", "--tree", "internal.build.key_parts" }, {
      cwd = root, stdin = "null", stdout = "capture", stderr = "stdout",
      fds = { [worker.report_fd] = "capture" }, timeout_ns = Clock.seconds(30),
    })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 2, tostring(result.code) .. ": " .. tostring(result.stdout))
  assert(tostring(result.stdout):find(missing, 1, true), tostring(result.stdout))
  -- Given the tree's own projection, the same worker attaches it and runs.
  started = Test.cosmic({ "test", "--worker", root, "internal.build.key_parts",
    "test_none", tmp .. "/tmp", tmp .. "/children-again", "", "--store",
    build_paths.resolve(root).projection, "internal.build.key_parts", "--tree", "internal.build.key_parts" }, {
      cwd = root, stdin = "null", stdout = "capture", stderr = "stdout",
      fds = { [worker.report_fd] = "capture" }, timeout_ns = Clock.seconds(30),
    })
  result = assert(Child.run(started.argv, started.options))
  local sent = result.captured[worker.report_fd]
  assert(sent ~= nil, tostring(result.stdout))
  local report = worker.decode(sent)
  assert(report ~= nil, tostring(result.stdout))
  assert(report.message == "internal.build.key_parts has no test named test_none", report.message)
  -- Given none, it resolves no build directory of its own: it refuses.
  started = Test.cosmic({ "test", "--worker", root, "internal.build.key_parts",
    "test_none", tmp .. "/tmp", tmp .. "/children-none", "",
    "internal.build.key_parts", "--tree", "internal.build.key_parts" }, {
      cwd = root, stdin = "null", stdout = "capture", stderr = "stdout",
      fds = { [worker.report_fd] = "capture" }, timeout_ns = Clock.seconds(30),
    })
  result = assert(Child.run(started.argv, started.options))
  assert(result.code == 2, tostring(result.code) .. ": " .. tostring(result.stdout))
  assert(tostring(result.stdout):find("--store needs a path", 1, true), tostring(result.stdout))
end
