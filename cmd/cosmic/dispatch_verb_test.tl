--- A verb's command line loads that verb's module of [`cmd.cosmic.cli`] alone: [`cmd.cosmic.cli`] loads every verb's.
---
--- The verb runs in this process ([`cmd.cosmic.invoke`]), and the modules it loaded are read after it. A child that ran it
--- would name [`cmd.cosmic.dispatch`] in the module its chunk requires. The checker types that module from its sources at
--- every start of the child, which loads the whole compiler's closure and costs seconds of CPU time before the first
--- line. [`build.dispatch_tool_test`] holds the `-e` path. This module keeps one verb-running test, because
--- `package.loaded` is shared by the tests of a process.

local invoke = require("cmd.cosmic.invoke")
local Test = require("cosmic.test")

-- The worker starts with every module it loads, one grant each, and a start takes 512 at most. The
-- directory of build/ stands for its files, which keeps the count under that as the tree grows.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "build", letters = "r" } } }

--- The names of the modules of [`cmd.cosmic.cli`] this process has loaded, sorted.
local function clis(): {string}
  local found: mut {string} = {}
  for name in pairs(package.loaded) do
    local text = tostring(name)
    if text == "cmd.cosmic.cli" or text:sub(1, 16) == "cmd.cosmic.help." then
      found[#found + 1] = text
    end
  end
  table.sort(found)
  return found
end

--- A verb's command line loads that verb's module of [`cmd.cosmic.cli`] alone: [`cmd.cosmic.cli`] loads every verb's.
local function test_a_verb_loads_its_own_cli_module_alone(tmp: string)
  local before = clis()
  assert(#before == 0, "a module of cmd.cosmic.cli was loaded before the verb ran: " .. table.concat(before, ", "))
  local ran = invoke.run({ "rand", "int", "1", "1" }, { cwd = tmp })
  assert(ran.code == 0, "exited with status " .. tostring(ran.code) .. "; stderr: " .. ran.stderr)
  local loaded = clis()
  assert(#loaded == 1 and loaded[1] == "cmd.cosmic.help.rand", "`cosmic rand` loads " .. table.concat(loaded, ", "))
end
