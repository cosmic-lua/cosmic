--- `cosmic sandbox --closure` on macOS removes the program it sealed
--- wherever the program moved it, as `sandbox_seal_tool_test.tl` holds on
--- Linux: a held descriptor's name is asked of the system there too
--- ([`sys.descriptor_path`]). macOS alone has Seatbelt, and no `requires`
--- name stands for it, so the test skips on any other host.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Proc = require("cosmic.proc")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")
local fixture = require("cmd.cosmic.sandbox_tool_fixture")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" } },
  env = { "TMPDIR" },
}

--- The program moves its file, then the directory it was in, and puts
--- another file where its own was: its own and the directory go, and the
--- other stays, in a directory that then does.
local function test_a_moved_program_and_its_directory_are_removed(tmp: string)
  SeatbeltFixture.macos_only("a program")
  assert(Fs.write(tmp .. "/run.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
return function(args: {string}): integer
  local top = args[1]!
  for _, found in ipairs(assert(Fs.list(top))) do
    if found:find("^sandbox%-") ~= nil then
      assert(sys.rename(top .. "/" .. found .. "/program.db", top .. "/moved"))
      if args[2] == "stand-in" then assert(Fs.write(top .. "/" .. found .. "/program.db", "kept")) end
      assert(sys.rename(top .. "/" .. found, top .. "/away"))
    end
  end
  print("moved")
  return 0
end
]]))
  for _, case in ipairs({ "plain", "stand-in" }) do
    local top = assert(sys.realpath(tmp)) .. "/" .. case
    assert(Fs.mkdirs(top))
    local ran = fixture.sealing(tmp, { "sandbox", "--promise=fattr", "--cwd", tmp, "--grant", tmp .. ":r",
      "--grant", top .. ":rwc", "--closure", "--", (assert(Proc.executable())), "run.tl", top, case }, top)
    assert(ran.code == 0 and ran.out == "moved\n", tostring(ran.code) .. ran.out .. ran.err)
    local left = table.concat(assert(Fs.list(top)), " ")
    if case == "plain" then
      assert(left == "", left)
    else
      assert(left == "away" and Fs.read(top .. "/away/program.db") == "kept", left)
    end
  end
end
