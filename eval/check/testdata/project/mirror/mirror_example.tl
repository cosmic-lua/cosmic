--- Worked examples for [`mirror`].
local Fs = require("cosmic.fs")
local mirror = require("mirror")

local record Example
end

--- List a directory as `serve` lists it.
function Example.listing()
  local dir = assert(Fs.mkdtemp("mirror-example-"))
  assert(Fs.mkdirs(dir .. "/sub"))
  print(mirror.listing(assert(mirror.open(dir)), "")) -- [{"name":"sub","type":"dir"}]
  assert(Fs.remove_tree(dir))
end

return Example
