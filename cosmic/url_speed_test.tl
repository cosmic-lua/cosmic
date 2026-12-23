--- The speed of [`Url.resolve`] on a path of many dot segments, held to a count of its work and never to a clock: four times the
--- `../` costs about four times as much. Dot segments are taken out in one forward scan; a copy of the rest of the path
--- at each step, as before, cost sixteen times, so a server that resolves a client's URL could be slowed by a long one.
local Speed = require("lang.speed")
local Test = require("cosmic.test")
local Url = require("cosmic.url")

Test.policy{}

--- Resolving `g` against a base of `n` `../` segments, which all climb past the root.
local function resolve(n: integer): function()
  local base = "http://a/" .. string.rep("../", n)
  return function()
    assert(Url.resolve(base, "g") == "http://a/g")
  end
end

local function test_resolve_takes_dot_segments_out_in_linear_time()
  local ok, why = Speed.within(resolve(2500), resolve(10000), 6)
  assert(ok, "four times the dot segments cost more than six times as much: " .. why)
end

--- A long path of segments each taken out again, and of `./`, resolves to the reference alone.
local function test_a_long_path_of_dot_segments_resolves()
  local long = "/" .. string.rep("a/../", 60000) .. string.rep("./", 60000)
  assert(Url.resolve(long, "b") == "/b")
end
