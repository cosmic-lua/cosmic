--- Test fake for core/rlimits_child_test.tl, run as a [`cosmic.fake`] entry point. The first argument selects the
--- case, and the remaining arguments are passed to it.

local Steps = require("cosmic.fake.steps")

--- Case handlers, each called with the arguments after the case name.
local cases: {string:function({string}): integer} = {
  print = function(words: {string}): integer
    return Steps.print(table.concat(words, " ")) or 0
  end,
  -- Reports each named limit, one per line.
  rlimit = function(names: {string}): integer
    for _, name in ipairs(names) do
      local stopped = Steps.rlimit(name)
      if stopped ~= nil then return stopped end
    end
    return 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("rlimits_child_fake", cases, argv)
end

return main
