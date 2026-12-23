--- A value a server sent, as words in a message.

local Json = require("cosmic.json")
local String = require("cosmic.string")

local record Clip
end

--- `text` quoted, at most `most` bytes of it, cut where a character starts, and `...` after a cut one.
---
---     assert(require("internal.cosmic.clip").quoted("abc", 2) == '"ab"...')
function Clip.quoted(text: string, most: integer): string
  if #text <= most then return Json.quote(text) end
  return Json.quote(String.cut(text, most)) .. "..."
end

return Clip
