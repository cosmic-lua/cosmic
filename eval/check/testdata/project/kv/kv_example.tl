--- Worked examples for [`kv`].
local kv = require("kv")

local record Example
end

--- A full map drops the entry used longest ago.
function Example.new()
  local lru: kv.Lru<string, integer> = kv.Lru.new(1)
  lru:put("a", 1)
  print(lru:put("b", 2)) -- a	1
end

return Example
