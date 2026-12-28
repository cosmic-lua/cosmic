--- `cosmic sandbox --closure` refuses a script that does not compile, is
--- not there or requires a module outside the store before any child
--- starts, so these cases need no sandbox and run wherever the program
--- does; the runs that start one are in `sandbox_seal_tool_test.tl`.

local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local fixture = require("cmd.cosmic.sandbox_tool_fixture")

Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" } },
}

local cosmic = fixture.sealing
local left_over = fixture.left_over

local function test_closure_refuses_a_script_that_does_not_compile_or_is_not_there(tmp: string)
  assert(Fs.write(tmp .. "/bad.tl", 'local x: integer = "no"\n'))
  assert(Fs.write(tmp .. "/mine.tl", 'local Mine = require("mine_module")\nprint(Mine)\n'))
  local program = (assert(Proc.executable()))
  local bad = cosmic(tmp, { "sandbox", "--closure", "--", program, "bad.tl" })
  assert(bad.code == 125 and bad.out == "" and bad.err:find("^cosmic: sandbox: bad.tl:1") ~= nil, tostring(bad.code) .. bad.err)
  local gone = cosmic(tmp, { "sandbox", "--closure", "--", program, "absent.tl" })
  assert(gone.code == 125 and gone.err:find("absent.tl", 1, true) ~= nil, tostring(gone.code) .. gone.err)
  -- A module outside the store is refused before the child starts.
  local mine = cosmic(tmp, { "sandbox", "--closure", "--", program, "mine.tl" })
  assert(mine.code == 125 and mine.out == "" and mine.err:find("mine_module", 1, true) ~= nil, tostring(mine.code) .. mine.err)
  -- A folder stands for its main.tl.
  assert(Fs.mkdirs(tmp .. "/tool"))
  assert(Fs.write(tmp .. "/tool/main.tl", 'local Mine = require("folder_module")\nprint(Mine)\n'))
  local folder = cosmic(tmp, { "sandbox", "--closure", "--", program, "tool" })
  assert(folder.code == 125 and folder.err:find("tool/main.tl", 1, true) ~= nil and
      folder.err:find("folder_module", 1, true) ~= nil, tostring(folder.code) .. folder.err)
  assert(#left_over() == 0, "a refused script leaves nothing")
end
