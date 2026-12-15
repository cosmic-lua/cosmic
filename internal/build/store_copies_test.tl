--- End to end: the closure stores a cold sandboxed run writes in copies of its process before it keys
--- ([`internal.build.test_key`]'s `write_stores`) are the bytes keying writes of them one after another, and the run counts each
--- store once whoever wrote it. A copy that fails leaves its stores to keying, which writes them as it would have.
--- Where this host cannot sandbox a worker, there are no stores to write, and the test is skipped.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")
local confine = require("internal.build.confine")
local test_key = require("internal.build.test_key")
local Test = require("cosmic.test")

--- What a sandboxed run of `cosmic test` needs of the host, the program it runs and roots of their own for its
--- workers (`nests`), as internal/build/sandboxed_verdicts_test.tl's runs do.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/dev/urandom", letters = "r" },
    { path = "core/vector.c", letters = "r" }, { calls = "nest" } },
  env = { "COSMIC_SANDBOX", "COSMIC_TEST_SANDBOX" },
  -- Three cold runs of a suite of seventeen modules, each bounded at 90 s.
  timeout = 300,
}

-- What these tests start is this very program.
confine.confine({ reads = confine.itself() })

--- How many test modules the suite has, each with a closure of its own: more than twice the stores a copy is
--- forked for (`stores_per_copy`, 8), so a host of two processors or more writes them in two copies at least.
local MODULES <const> = 17

--- A checkout at `root` of `MODULES` test modules, each requiring a library module of its own.
local function checkout(root: string)
  assert(Fs.mkdirs(root .. "/suite"))
  for i = 1, MODULES do
    local n = string.format("%02d", i)
    assert(Fs.write(root .. "/suite/lib" .. n .. ".tl", "local record Lib\n  value: integer\nend\n" ..
        "local lib: Lib = { value = " .. tostring(i) .. " }\nreturn lib\n"))
    assert(Fs.write(root .. "/suite/t" .. n .. "_test.tl", "local lib = require(\"suite.lib" .. n .. "\")\n\n" ..
        "local function test_value()\n  assert(lib.value == " .. tostring(i) .. ")\nend\n"))
  end
end

--- The environment of a cold run of the checkout, its build directory and shared cache under `home`.
local function environment(home: string): mut {string:string}
  local env = Test.environment()
  env["COSMIC_BUILD_HOME"] = home .. "/build"
  env["COSMIC_VERDICT_CACHE"] = home .. "/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  env["COSMIC_TEST_NO_SHARED"] = nil
  env["COSMIC_SANDBOX"] = nil
  env["COSMIC_TEST_SANDBOX"] = nil
  env["COSMIC_COMPILE_COPIES"] = nil
  env["COSMIC_TEST_STORE_COPIES_FAIL"] = nil
  return env
end

--- Runs `cosmic test` on `root` under `env`, returning what it printed, which must say it passed.
local function run(root: string, output: string, env: {string:string}): string
  local fd = assert(Fs.open_write(output)):release()
  local started = Test.cosmic({ "test" }, {
    cwd = root, env = env, stdout = fd, stderr = fd, process_group = true, timeout_ns = Clock.seconds(90),
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(Fs.close(fd))
  local text = assert(Fs.read(output))
  assert(result ~= nil and result.ok, tostring(trouble) .. text)
  return text
end

--- Ends the test as skipped where the run sandboxed no worker, so wrote no store.
local function skip_if_unsandboxed(text: string)
  if text:find("; sandboxed", 1, true) then return end
  if assert(sys.uname()).sysname == "Linux" then
    Test.skip(confine.unsandboxed_reason(text), "nest")
  end
  Test.skip("this platform sandboxes no worker")
end

--- The bytes of each closure store the run under `env` left for `root`, by its name.
local function stores(root: string, env: {string:string}): {string:string}
  local directory = assert(build_paths.directory(root, env)) .. "/stores"
  local names = assert(Fs.list(directory))
  local out: mut {string:string} = {}
  for _, name in ipairs(names) do
    if name:match("%.db$") ~= nil then
      out[name] = assert(Fs.read(directory .. "/" .. name))
    end
  end
  return out
end

--- Whether `a` and `b` hold the same names with the same bytes; why not where they differ.
local function same(a: {string:string}, b: {string:string}): boolean, string
  for name, bytes in pairs(a) do
    if b[name] == nil then return false, name .. " is in one and not the other" end
    if b[name] ~= bytes then return false, name .. " differs" end
  end
  for name in pairs(b) do
    if a[name] == nil then return false, name .. " is in one and not the other" end
  end
  return true, ""
end

local function count(found: {string:string}): integer
  local n = 0
  for _ in pairs(found) do
    n = n + 1
  end
  return n
end

local function test_copies_write_the_stores_keying_would_and_a_failed_copy_leaves_them_to_keying(tmp: string)
  -- Where this host has room for no copy, the runs below would all key alone, and prove nothing of copies.
  if test_key.store_copies(MODULES) == 0 then
    Test.skip("this host has room for no copy of the process that writes closure stores")
  end
  local root = tmp .. "/root"
  checkout(root)
  local fanned_env = environment(tmp .. "/fanned")
  local fanned = run(root, tmp .. "/fanned.out", fanned_env)
  skip_if_unsandboxed(fanned)
  local serial_env = environment(tmp .. "/serial")
  serial_env["COSMIC_COMPILE_COPIES"] = "0"
  local serial = run(root, tmp .. "/serial.out", serial_env)
  local failed_env = environment(tmp .. "/failed")
  failed_env["COSMIC_TEST_STORE_COPIES_FAIL"] = "1"
  local failed = run(root, tmp .. "/failed.out", failed_env)
  -- Each run wrote a store of each module's closure, and says so once for each.
  local written = tostring(MODULES) .. " closure stores written"
  assert(fanned:find(written, 1, true), fanned)
  assert(serial:find(written, 1, true), serial)
  assert(failed:find(written, 1, true), failed)
  local fanned_stores = stores(root, fanned_env)
  assert(count(fanned_stores) >= MODULES, tostring(count(fanned_stores)))
  -- The same bytes, whether copies wrote them, keying wrote them, or keying wrote them after the copies failed.
  local alike, why = same(fanned_stores, stores(root, serial_env))
  assert(alike, "copies and keying: " .. why)
  alike, why = same(fanned_stores, stores(root, failed_env))
  assert(alike, "copies and keying after failed copies: " .. why)
end
