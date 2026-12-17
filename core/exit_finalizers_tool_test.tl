--- Guards against an exit that skips finalizers: the release core ends a
--- normal run without freeing its heap (core/surface.c's
--- cosmic_surface_finish, patch/lua/44-exit-finalize-all-api.txt), and
--- what a finalizer writes must still come out, for an object still held
--- and for one dropped but not yet collected, after the program's own
--- last write. The dropped one's finalizer runs first, as lua_close's.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" } }

local script = [[
local sys = require("cosmic.sys")
local chunk = assert(load([=[
  local write = ...
  local held = setmetatable({}, { __gc = function() write("held\n") end })
  setmetatable({}, { __gc = function() write("dropped\n") end })
  return held
]=]))
local function write(text: string) assert(sys.write(1, text)) end
write("main\n")
-- Made last, with no call after them that could run a finalizer early.
local held = chunk(write)
assert(held ~= nil)
]]

local function test_exit_runs_the_finalizers_of_held_and_dropped_objects()
  local started = Test.cosmic({ "-e", script }, { timeout_ns = Clock.seconds(20),
    env = Test.environment(), stdout = "capture", stderr = "capture" })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, tostring(result.stderr))
  local out = tostring(result.stdout)
  assert(out == "main\ndropped\nheld\n", out)
end
