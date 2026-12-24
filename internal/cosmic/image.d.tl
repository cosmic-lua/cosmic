-- Wuffs' image decoders at the Lua boundary, as the core provides them.
-- cosmic/image.tl documents the contract.
--- @kind binding

local type Failure = require("cosmic.failure")

local record image
  -- The pixels of the PNG or JPEG in `bytes`, four bytes each (red, green,
  -- blue, alpha), its width and its height. nil and a Failure for an image
  -- that is corrupt, cut short or of a kind Wuffs has not, for one of more
  -- than `max_pixels` pixels, and where memory runs out. Raises on a format
  -- other than "png" and "jpeg", and on a limit that is not positive.
  decode: function(format: string, bytes: string, max_pixels: integer): (string, integer, integer) | (nil, Failure)
  -- The rows of a PNG's data as they go to deflate, from `rgba`, four bytes
  -- a pixel: each row its filter's number and its filtered bytes. true
  -- where every pixel is opaque, whose rows hold no alpha. nil and a Failure
  -- where memory runs out. Raises on a size that is not positive or not
  -- that of `rgba`.
  filter: function(rgba: string, width: integer, height: integer): (string, boolean) | (nil, Failure)
end

return image
