--- What the tab keeps.
local Test = require("cosmic.test")
local Home = require("cmd.cosmic.tabos.home")

Test.policy{}

local function test_a_file_keeps_its_mode_until_one_is_given(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(files:write("run.sh", "one", "text/plain", 493))
  assert(files:write("run.sh", "two", "text/plain"))
  assert(files:write("a.txt", "a", "text/plain"))
  local list = assert(files:list())
  assert(list[1]!.mode == nil and list[2]!.mode == 493)
  assert(files:write("run.sh", "two", "text/plain", 420))
  assert(assert(files:list())[2]!.mode == 420)
end
