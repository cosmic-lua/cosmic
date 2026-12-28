--- The child of cosmic/volume_child_test.tl, a main for [`Fake.build`]: it says where it is, copies its input to its output
--- and to the file that its first word names, and writes to its standard error. A second word, a number, has it write the numbers up to that one to the file as
--- well, one after another.

local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
-- What a program must hold to have its parent's volumes.
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  local input = assert(Stream.read_all(Stream.from_fd(0)))
  print("in " .. assert(sys.getcwd()))
  print(input)
  assert(Fs.stderr:write("and an error\n"))
  local name, count = words[1], math.tointeger(tonumber(words[2] or ""))
  if name ~= nil then assert(Fs.write(name, input)) end
  if name ~= nil and count ~= nil then
    for i = 1, count do
      assert(Fs.write(name, tostring(i)))
    end
  end
  return 0
end

return main
