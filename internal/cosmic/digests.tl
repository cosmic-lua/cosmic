--- The hexadecimal SHA-256 of a text, over the core alone: [`cosmic.hash`], which hashes files too, requires
--- [`cosmic.fs`] and all it reaches, and the parse of a source ([`internal.build.code_walk`]'s `analyzer`), which hashes
--- only texts, would be made again for an edit to any of them.

local codec = require("internal.cosmic.text")
local hash = require("internal.cosmic.hash")

local record Digests
end

--- The SHA-256 of `data` as `sha256sum` prints it.
function Digests.hex_sha256(data: string): string
  return codec.hex(hash.digest("sha256", data))
end

return Digests
