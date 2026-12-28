--- Fake executable for sandboxed-start tests (including internal/build/confine_test.tl,
--- internal/build/held_worker_test.tl and internal/build/spawn_stage_test.tl), run as a [`cosmic.fake`] main. The
--- first argument names the case, and the remaining arguments are passed to that case.

local Steps = require("cosmic.fake.steps")

--- Each case receives the arguments after its name.
local cases: {string:function({string}): integer} = {
  -- Exits with status `words[1]`, or 2 if none is given.
  exit = function(words: {string}): integer return math.tointeger(tonumber(words[1] or "")) or 2 end,
  -- Exits with 3 if `words[1]` (which it was not given) exists.
  exists = function(words: {string}): integer
    if Steps.exists(words[1]!) then return 3 end
    return 0
  end,
  -- Reads `words[1]`/f and prints whether `words[2]`/f (which it was not given) exists.
  ["given-hidden"] = function(words: {string}): integer
    local stopped = Steps.cat(words[1]! .. "/f") or Steps.print("")
    if stopped ~= nil then return stopped end
    local seen = Steps.attempt(function(): integer? return Steps.present(words[2]! .. "/f") end)
    return Steps.print(if seen then "hidden-seen" else "hidden-absent" end) or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("confine fake", cases, argv)
end

return main
