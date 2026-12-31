--- cosmic.sandbox.xcrun chooses the developer directory, tools and SDK that a Mac's own xcode-select and xcrun chose.
--- What they answered on Macs set up in different ways is recorded in testdata/xcrun/cases.json
--- (`bin/cosmic internal/build/write_xcrun_cases.tl NAME` records a Mac's), and the test replays it, so no program runs and
--- every host checks every setup.
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local Xcrun = require("cosmic.sandbox.xcrun")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

Test.policy{ grants = { { path = "testdata/xcrun", letters = "r" } } }

local DATA <const> = "testdata/xcrun/cases.json"

--- One Mac's setup (the real path of each path there) and what its commands answered.
local record Case
  real: {string:string}
  developer: string
  tools: {string:string}
  sdk: string
end

--- The recorded cases, by name.
local record Cases
  cases: {string:Case}
end

local CASES <const> = Shape.record_of("Cases")

--- Puts a Mac holding the paths of `real` in the place of this host until the returned value closes: each names what
--- it maps to, a program anyone may execute (the file `program` here), and nothing else is there.
local function mac(real: {string:string}, program: string): Defer
  local realpath = testing.swap_call("realpath", function(path: string): (string) | (nil, string, integer)
    local found = real[path]
    if found == nil then return nil, "No such file or directory", sys.ENOENT end
    return found
  end)
  local stat = sys.stat
  local stat_before = testing.swap_call("stat", function(_path: string): (sys.Stat) | (nil, string, integer)
    return stat(program)
  end)
  return Defer.new(function()
    local _ = testing.swap_call("realpath", realpath)
    local _ = testing.swap_call("stat", stat_before)
  end)
end

local function test_the_choices_are_those_of_apples_commands(tmp: string)
  local program = tmp .. "/program"
  assert(Fs.write(program, "", 493))
  local recorded: Cases = assert(Shape.decode_into(assert(Fs.read(DATA)), CASES.spec))
  local count = 0
  for name, case in pairs(recorded.cases) do
    count = count + 1
    local _ <close> = mac(case.real, program)
    local developer = Xcrun.developer_dir()
    assert(developer == case.developer, name .. ": " .. tostring(developer) .. ", not " .. case.developer)
    for tool, want in pairs(case.tools) do
      local start = Xcrun.start("/usr/bin/" .. tool)
      assert(start ~= nil, name .. ": no " .. tool)
      assert(start.tool == want, name .. ": " .. start.tool .. ", not " .. want)
      assert(start.sdkroot == case.sdk, name .. ": " .. tostring(start.sdkroot) .. ", not " .. case.sdk)
    end
  end
  assert(count >= 3, "few cases: " .. tostring(count))
end

--- With neither a choice nor a default there is no directory, and DEVELOPER_DIR is taken as given, if absolute.
local function test_no_directory_and_the_environments(tmp: string)
  local _ <close> = mac({}, tmp)
  assert(Xcrun.developer_dir() == nil and Xcrun.start("/usr/bin/git") == nil)
  assert(Xcrun.developer_dir({ DEVELOPER_DIR = "/given" }) == "/given")
  assert(Xcrun.developer_dir({ DEVELOPER_DIR = "given" }) == nil)
end
