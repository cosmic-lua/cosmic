--- The speed of [`Json.to_value`] for tables that are shared, held to a count of its work and never to a clock: four times the
--- input costs about four times as much. A table reached by several ways at several depths is copied once, so a
--- ladder whose every rung holds the one below it bare and wrapped in one to four singleton tables is linear in its
--- rungs; copying a table again for each depth it is met at would not be.
local CpuTime = require("lang.cpu_time")
local Json = require("cosmic.json")
local Speed = require("lang.speed")
local Test = require("cosmic.test")
local JsonFixture = require("internal.build.json_fixture")

Test.policy{}

local wrapped = JsonFixture.wrapped

--- A ladder of `rungs` rungs: each holds the one below it, and that rung inside one to four arrays.
local function ladder(rungs: integer): Json.Value
  local rung: Json.Value = { 1 }
  for _ = 1, rungs do
    rung = { rung, wrapped(rung, 1), wrapped(rung, 2), wrapped(rung, 3), wrapped(rung, 4) }
  end
  return rung
end

local function test_to_value_of_a_shared_ladder_is_linear()
  local small, large = ladder(10), ladder(40)
  local ok, why = Speed.within(function()
    local value, trouble = Json.to_value(small)
    assert(value ~= nil, trouble)
  end, function()
    local value, trouble = Json.to_value(large)
    assert(value ~= nil, trouble)
  end, 6)
  assert(ok, "four times the rungs cost more than six times as much: " .. why)
end

--- Numbers far from 1, and those that no table of powers settles, cost some tens of times a plain one. libc's strtod, which they went to
--- once, takes 90 to 460 times as long for most of them, and a peer may send nothing else. The dearest here costs 33 times a plain one on
--- x86_64 Linux and about 60 on macOS, so the limit stands above both and below what strtod took for 1e300.
local function test_no_number_is_slow_to_read()
  local function many(number: string): string
    return "[" .. (number .. ","):rep(4000) .. "1]"
  end
  local plain = many("1.25")
  for _, number in ipairs({ "1e300", "1e23", "9e307", "5e-324", "2.2250738585072011e-308", "99937128512538144721e-339" }) do
    local text = many(number)
    local ok, why = CpuTime.within(function() assert(Json.decode_array(plain)) end,
      function() assert(Json.decode_array(text)) end, 90)
    assert(ok, number .. " costs more than 90 times what 1.25 does: " .. why)
  end
end
