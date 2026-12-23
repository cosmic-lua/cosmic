--- Worked examples for [`notes`].
local notes = require("notes")

local record Example
end

--- Keep a note, and list it.
function Example.open()
  local store <close> = assert(notes.open(":memory:"))
  store:add("hello")
  print(assert(store:list()[1]).text) -- hello
end

return Example
