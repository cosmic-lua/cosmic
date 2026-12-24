-- Wuffs' image decoders at the Lua boundary, as the core provides them.
-- cosmic/image.tl documents the contract.
--- @kind binding

local type Failure = require("cosmic.failure")

local record image
  -- The pixels of the image in `bytes`, of `format` "png", "jpeg", "gif"
  -- or "webp", four bytes each (red, green, blue, alpha), its width and
  -- its height; of a GIF, its first frame, with nothing around it. nil and a Failure for an image
  -- that is corrupt, cut short or of a kind Wuffs has not, for one of more
  -- than `max_pixels` pixels, for an animated WebP, and where memory runs
  -- out. Raises on any other format, and on a limit that is not positive.
  decode: function(format: string, bytes: string, max_pixels: integer): (string, integer, integer) | (nil, Failure)
  -- The rows of a PNG's data as they go to deflate, from `rgba`, four bytes
  -- a pixel: each row its filter's number and its filtered bytes. true
  -- where every pixel is opaque, whose rows hold no alpha. nil and a Failure
  -- where memory runs out. Raises on a size that is not positive or not
  -- that of `rgba`.
  filter: function(rgba: string, width: integer, height: integer): (string, boolean) | (nil, Failure)
end

return image
