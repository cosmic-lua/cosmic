--- [`cosmic.agent.program`] with a program of this computer.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Program = require("cosmic.agent.program")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")

Test.policy{ profiles = { "system" } }

--- The words that a program reads and writes go through, and its standard error is there after its end.
local function test_a_program_reads_and_writes()
  local program = assert(Program.here({ "sh", "-c", "read x; echo got $x; echo why >&2" }))
  assert(program:write("it\n"))
  assert(program:read() == "got it\n")
  assert(program:read() == false)
  assert(program:last_words() == "why\n")
  assert(program:close())
  assert(program:close())
end

--- A program that is not there is a failure at the start.
local function test_a_program_that_is_not_there()
  local none, why = Program.here({ "no-such-program" })
  assert(none == nil and tostring(why):find("no%-such%-program") ~= nil, tostring(why))
end

--- In a machine with a disk, a program has the home folder of the computer, also as its directory. One that the person set, and a
--- directory of the computer, stay.
local function test_the_home_in_a_machine(tmp: string)
  local own = assert(Fs.absolute(tmp))
  local volume <close> = assert(Volume.memory())
  assert(volume:mount("/disk"))
  -- A shell with musl writes its first line alone, so one read does not have to bring both.
  local function tells(): string
    local program = assert(Program.here({ "sh", "-c", 'printf "%s\\n%s\\n" "$HOME" "$(pwd)"' }))
    local said = ""
    for _ = 1, 9 do
      local more, why = program:read()
      if more == false then break end
      said = said .. assert(more, why)
    end
    assert(program:close())
    return said
  end
  local before = assert(sys.getcwd())
  assert(Env.with("COSMIC_HOST_HOME", own, function()
    assert(Env.with("HOME", "/disk", function()
      assert(sys.chdir("/disk"))
      local said = tells()
      assert(said == own .. "\n" .. own .. "\n", said)
    end))
    assert(sys.chdir("/"))
    assert(Env.with("HOME", "/other", function() assert(tells() == "/other\n/\n") end))
  end))
  assert(sys.chdir(before))
end
