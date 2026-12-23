--- Worked examples for [`relay`].
local relay = require("relay")

local record Example
end

--- A target is written as its numeric host and its port.
function Example.target()
  print(assert(relay.target("127.0.0.1:8080")).port) -- 8080
end

return Example
