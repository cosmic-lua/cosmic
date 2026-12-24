--- A build of a checkout, for the tests of what checkouts share through a cache. Test support.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local nested = require("internal.build.nested_test_fixture")

local record shared_cache_fixture
end

--- Writes the checkout of `project`, its files by path, at `root`, with `changed` written over it (a file to "" is left
--- out).
function shared_cache_fixture.checkout(project: {string:string}, root: string, changed?: {string:string})
  local files: mut {string:string} = {}
  for name, source in pairs(project) do
    files[name] = source
  end
  for name, source in pairs(changed or {}) do
    files[name] = source
  end
  for name, source in pairs(files) do
    if source ~= "" then
      assert(Fs.mkdirs(Fs.dirname(root .. "/" .. name)))
      assert(Fs.write(root .. "/" .. name, source))
    end
  end
end

--- The environment the builds of a case run in, sharing through the cache `tmp`/cache/cache.db.
function shared_cache_fixture.environment(tmp: string): mut {string:string}
  local env = Test.environment()
  env["COSMIC_BUILD_CACHE"] = tmp .. "/cache/cache.db"
  env["COSMIC_TEST_ALL"] = nil
  -- It runs no test, so it sandboxes none: the same on every host.
  env["COSMIC_TEST_SANDBOX"] = "0"
  return env
end

--- Builds the checkout at `root` (`cosmic test`, which has nothing to run), returning what it printed; it must pass
--- unless `fails`.
function shared_cache_fixture.build(root: string, env: {string:string}, fails?: boolean): string
  local ran = nested.run({}, { cwd = root, env = env, timeout_ns = Clock.seconds(60) })
  assert(ran.result.ok == (fails ~= true), ran.text)
  return ran.text
end

--- Builds `root` and checks its build line says `wanted`.
function shared_cache_fixture.built(root: string, env: {string:string}, wanted: string): string
  local text = shared_cache_fixture.build(root, env)
  assert(text:find(wanted, 1, true), wanted .. "\n" .. text)
  return text
end

return shared_cache_fixture
