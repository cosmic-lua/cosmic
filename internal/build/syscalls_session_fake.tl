--- The fake for core/syscalls_session_test.tl, a [`cosmic.fake`] main that a confined child runs. Its first argument
--- names the case.

local Steps = require("cosmic.fake.steps")

--- Cases by name. Each receives the arguments after its name.
local cases: {string:function({string}): integer} = {
  -- Tries to renice init's autogroup and prints whether that succeeded, waits, then renices its own autogroup and
  -- prints it.
  autogroup = function(_: {string}): integer
    local init = Steps.attempt(function(): integer?
      return Steps.append("/proc/1/autogroup", "19")
    end)
    return Steps.print(if init then "init-set" else "init-kept" end) or Steps.sleep(200) or
      Steps.append("/proc/self/autogroup", "19") or Steps.cat("/proc/self/autogroup") or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("syscalls session fake", cases, argv)
end

return main
