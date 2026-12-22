--- A build of a checkout, for the tests of what checkouts share through a cache. Test support.

local Clock = require("cosmic.clock")
local nested = require("internal.build.nested_test_fixture")

local record shared_cache_fixture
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
