--- The other program of cosmic/watch_test.tl, a main for [`Fake.build`]: it writes its second word to the file that its first word
--- names, or, where that is a number, each number up to it, one after another.

local Fs = require("cosmic.fs")
-- What a program must hold to have its parent's volumes.
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  local name, text = words[1]!, words[2]!
  local count = math.tointeger(tonumber(text))
  if count == nil then assert(Fs.write(name, text)) end
  for i = 1, count or 0 do
    assert(Fs.write(name, tostring(i)))
  end
  return 0
end

return main
