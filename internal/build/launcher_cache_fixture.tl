--- Shared test helpers for the portable launcher's core cache tests (core/launcher_cache_test.tl,
--- core/launcher_cache_warm_test.tl). Provides launcher invocations and cache-leaf inspection.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

local record launcher_cache_fixture
end

--- Returns the test environment without the startup tests' handshake variables.
function launcher_cache_fixture.environment(): mut {string:string}
  local env = Test.environment()
  env["COSMIC_PORTABLE_STARTUP_TEST_READY"] = nil
  env["COSMIC_PORTABLE_STARTUP_TEST_GO"] = nil
  return env
end

--- Sets `cache` as the cache leaf in `env`. If `cache` ends in /.cache/cosmic/cores, sets HOME so it acts as the
--- default leaf, which is the only leaf a warm start accepts (internal/build/launcher.tl). Otherwise, sets
--- COSMIC_PORTABLE_CACHE.
function launcher_cache_fixture.name_leaf(env: mut {string:string}, cache: string)
  local home = cache:match("^(.*)/%.cache/cosmic/cores$")
  if home ~= nil then
    env["HOME"] = home
    env["COSMIC_PORTABLE_CACHE"] = nil
    env["XDG_CACHE_HOME"] = nil
  else
    env["COSMIC_PORTABLE_CACHE"] = cache
  end
end

--- Launches `program` in `dir` with `cache` as its cache leaf.
function launcher_cache_fixture.launch(program: string, cache: string, dir: string)
  local env = launcher_cache_fixture.environment()
  launcher_cache_fixture.name_leaf(env, cache)
  local r = assert(Child.run({ program, "ok.tl" }, { env = env, cwd = dir,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.ok and r.stdout == "ok\n", tostring(r.stderr))
end

--- Waits until startup will stamp the entry at `path`. Startup withholds a stamp until the second in which the entry
--- last changed has passed. The wait is only what remains of that second, not a second and a tenth on top of the time
--- the test already spent.
function launcher_cache_fixture.settle(path: string)
  local entry = assert(sys.lstat(path))
  local ready_ns = (math.max(entry.ctime, entry.mtime) + 1) * Clock.seconds(1) + Clock.ms(100)
  local wait_ns = ready_ns - Clock.now_ns()
  if wait_ns > 0 then assert(Clock.sleep(wait_ns)) end
end

--- Returns the number of stamped entries in `cache`.
function launcher_cache_fixture.stamps(cache: string): integer
  local count = 0
  for _, name in ipairs((assert(Fs.list(cache)))) do
    if name:sub(1, 10) == ".verified-" then count = count + 1 end
  end
  return count
end

--- Returns the path to the single core entry in `cache`, or raises an error if none exists.
function launcher_cache_fixture.entry_of(cache: string): string
  for _, name in ipairs((assert(Fs.list(cache)))) do
    if name:sub(1, 5) == "core-" then return cache .. "/" .. name end
  end
  error("the cache holds no core")
end

return launcher_cache_fixture
