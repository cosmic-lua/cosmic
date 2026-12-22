--- The fake of the tests of a start in a sandbox of its own
--- (internal/build/confine_test.tl, internal/build/held_worker_test.tl and
--- internal/build/spawn_stage_test.tl among them), run as a
--- [`cosmic.fake`] main. Its first argument names the case and the rest are that case's words.

local Steps = require("cosmic.fake.steps")

--- Each case, handed the words past its name.
local cases: {string:function({string}): integer} = {
  -- Ends with status `words[1]`, or 2 where it names none.
  exit = function(words: {string}): integer return math.tointeger(tonumber(words[1] or "")) or 2 end,
  -- Ends with 3 where `words[1]`, which it was not given, is there.
  exists = function(words: {string}): integer
    if Steps.exists(words[1]!) then return 3 end
    return 0
  end,
  -- Reads `words[1]`/f, and says whether `words[2]`/f, not given it, is there.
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
