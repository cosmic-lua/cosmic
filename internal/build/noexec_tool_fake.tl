--- Fake for core/noexec_tool_test.tl, run as a [`cosmic.fake`] main. The first argument names the case and the
--- remaining arguments are passed to it.

local Steps = require("cosmic.fake.steps")

--- Case handlers, each receiving the arguments after its name.
local cases: {string:function({string}): integer} = {
  -- Exits with status `words[1]`, or 2 if omitted or not an integer.
  exit = function(words: {string}): integer return math.tointeger(tonumber(words[1] or "")) or 2 end,
  cat = function(words: {string}): integer return Steps.cat(words[1]!) or 0 end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("noexec_tool_fake", cases, argv)
end

return main
