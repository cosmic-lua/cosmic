--- A child of cosmic/volume_child_system_test.tl that finds the encrypted volume of its parent locked, and opens it with
--- the key: a main for [`Fake.build`]. With a second word it is that program's own child.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")

local function main(words: {string}): integer
  local tmp = assert(words[1])
  if words[2] ~= nil then
    print("in a child " .. assert(Fs.read(tmp .. "/v/word")))
    return 0
  end
  local _, why = Fs.read(tmp .. "/v/word")
  print(if why ~= nil and why.errno == sys.EACCES then "locked" else tostring(why) end)
  local argv, env, fds, _ = Proc.relaunch_command({ tmp, "child" })
  if argv == nil then error(tostring(env)) end
  local limit = Clock.seconds(20)
  local ran, unrun = Child.run(argv, { env = env, fds = fds, cwd = tmp .. "/v", timeout_ns = limit })
  print(if ran == nil and tostring(unrun):find("Permission denied", 1, true) ~= nil then "no start in it" else "started" end)
  local volume <close> = assert(Volume.open(tmp .. "/first.db", { key = ("k"):rep(32) }))
  assert(volume:mount(tmp .. "/v"))
  print(assert(Fs.read(tmp .. "/v/word")))
  local again = assert(Child.run(argv, { env = env, fds = fds, cwd = tmp, timeout_ns = limit }))
  return again.code or 1
end

return main
