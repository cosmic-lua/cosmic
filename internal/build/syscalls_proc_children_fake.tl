--- The fake of core/syscalls_proc_children_test.tl and its macOS twin,
--- core/children_darwin_test.tl, run as a [`cosmic.fake`] main. Its first argument
--- names the case and the rest are that case's words.

local Steps = require("cosmic.fake.steps")

--- Each case, handed the words past its name.
local cases: {string:function({string}): integer} = {
  -- Copies stdin to stdout until EOF.
  cat = function(_: {string}): integer return Steps.cat() or 0 end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("syscalls_proc_children_fake", cases, argv)
end

return main
