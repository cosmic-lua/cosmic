--- The child of cosmic/volume_child_test.tl, a main for [`Fake.build`]: it says where it is, copies its input to its output
--- and to the file that its first word names, and writes to its standard error. With the words "starts", a program and a
--- directory it starts that program there, says so, and waits for it. With "become", a program and a word it becomes
--- that program, given the word.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
-- What a program must hold to have its parent's volumes.
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  if words[1] == "starts" then
    local started <close> = assert(Child.start({ words[2]! }, { cwd = words[3]!, timeout_ns = Child.FOREVER }))
    assert(Fs.stdout:write("started\n"))
    return if assert(started:wait()).ok then 0 else 1 end
  end
  if words[1] == "become" then
    error(tostring(Proc.exec({ assert(words[2]), assert(words[3]) })))
  end
  local input = assert(Stream.read_all(Stream.from_fd(0)))
  print("in " .. assert(sys.getcwd()))
  print(input)
  assert(Fs.stderr:write("and an error\n"))
  local name = words[1]
  if name ~= nil then assert(Fs.write(name, input)) end
  return 0
end

return main
