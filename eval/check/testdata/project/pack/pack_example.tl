--- Worked examples for [`pack`].
local pack = require("pack")

local record Example
end

--- The line `list` prints for a file.
function Example.lines()
  print(pack.lines({ { path = "a.txt", data = "alpha" } }, false)[1]) -- 5	a.txt
end

return Example
