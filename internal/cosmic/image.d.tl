-- Wuffs' image decoders at the Lua boundary, as the core provides them.
-- cosmic/image.tl documents the contract.
--- @kind binding

local type Failure = require("cosmic.failure")

local record image
  -- The canvas of an animation, on which each frame is drawn over what the
  -- one before it left. It takes 4 bytes a pixel, and as much again once a
  -- frame is to be taken off for the one before it, until it is closed or
  -- has failed: every call on it then raises.
  record Frames
    userdata

    -- The canvas with the next frame drawn, as `decode` gives pixels, and
    -- how long it is shown in nanoseconds; false after the last. `bytes`
    -- are those `frames` was given. nil and a Failure as `decode`. Raises on
    -- what `canvas` made.
    next: function(Frames, bytes: string): (string | false, integer) | (nil, Failure)
    -- The canvas with a frame of `width` by `height` pixels drawn at `left`
    -- and `top`: blended with what is there where `over`, and cleared before
    -- the next where `clear`. nil and a Failure where memory runs out.
    -- Raises where the frame leaves the canvas or `rgba` is not of its size.
    draw: function(Frames, rgba: string, width: integer, height: integer, left: integer, top: integer,
                   over: boolean, clear: boolean): (string) | (nil, Failure)
    __close: function(Frames, any)
  end

  -- The frames of the image in `bytes`, for [`Frames.next`], and the width and
  -- the height of its canvas. nil and a Failure, and raises, as `decode`.
  frames: function(format: string, bytes: string, max_pixels: integer): (Frames, integer, integer) | (nil, Failure)
  -- A transparent canvas, for [`Frames.draw`]. nil and a Failure where memory
  -- runs out. Raises on a side that is not from 1 to 16777216.
  canvas: function(width: integer, height: integer): (Frames) | (nil, Failure)
  -- The pixels of the image in `bytes`, of `format` "png", "jpeg", "gif"
  -- or "webp", four bytes each (red, green, blue, alpha), its width and
  -- its height; of a GIF, its first frame, with nothing around it. nil and a Failure for an image
  -- that is corrupt, cut short or of a kind Wuffs has not, for one of more
  -- than `max_pixels` pixels, for an animated WebP, and where memory runs
  -- out. Raises on any other format, and on a limit that is not positive.
  decode: function(format: string, bytes: string, max_pixels: integer): (string, integer, integer) | (nil, Failure)
  -- `rgba` turned and mirrored from an EXIF orientation (1 to 8) to how it
  -- is shown: from 5 on, `height` pixels wide. nil and a Failure where memory
  -- runs out. Raises on another orientation, and as `filter`.
  turn: function(rgba: string, width: integer, height: integer, orientation: integer): (string) | (nil, Failure)
  -- `rgba` made `new_width` by `new_height` pixels. nil and a Failure where
  -- memory runs out. Raises on a side that is not positive, and as `filter`.
  resize: function(rgba: string, width: integer, height: integer, new_width: integer, new_height: integer): (string) | (nil, Failure)
  -- `rgba` as a JPEG of `quality` 1 to 100, over white where it is not
  -- opaque. nil and a Failure where memory runs out. Raises on another
  -- quality, on a side over 65535, and as `filter`.
  jpeg: function(rgba: string, width: integer, height: integer, quality: integer): (string) | (nil, Failure)
  -- The rows of a PNG's data as they go to deflate, from `rgba`, four bytes
  -- a pixel: each row its filter's number and its filtered bytes. true
  -- where every pixel is opaque, whose rows hold no alpha. nil and a Failure
  -- where memory runs out. Raises on a size that is not positive or not
  -- that of `rgba`.
  filter: function(rgba: string, width: integer, height: integer): (string, boolean) | (nil, Failure)
end

return image
