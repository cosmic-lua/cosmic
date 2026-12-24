--- Worked examples for [`cosmic.image`], shown by `cosmic docs` and run by
--- `cosmic test`.

local Codec = require("cosmic.codec")
local Image = require("cosmic.image")

local record Example end

--- A red pixel beside a half-transparent blue one, as a PNG.
local PNG <const> = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGP4z8Dwn4HhfwMAD3oDfgvLLrEAAAAASUVORK5CYII="

--- The header says what an image is before it is decoded, and a pixel is
--- four bytes of the decoded string.
function Example.decode()
  local bytes = assert(Codec.unbase64(PNG))
  local info = assert(Image.info(bytes))
  print(info.format, info.width, info.height) -- png	2	1
  local image = assert(Image.decode(bytes, { max_pixels = 1024 * 1024 }))
  print(image.rgba:byte(1, 4)) -- 255	0	0	255
  print(image.rgba:byte(5, 8)) -- 0	0	255	128
end

--- An image larger than the limit is refused by its header alone.
function Example.limit()
  local bytes = assert(Codec.unbase64(PNG))
  local image, err = Image.decode(bytes, { max_pixels = 1 })
  assert(image == nil)
  print(err) -- image: 2 x 1 is over the limit of 1 pixels
end

--- A thumbnail: every second pixel of every second row, as a new PNG.
function Example.encode()
  local width, height = 4, 4
  local large = { width = width, height = height, rgba = string.rep("\255\128\0\255", width * height) }
  local pixels: mut {string} = {}
  for y = 0, height - 1, 2 do
    for x = 0, width - 1, 2 do
      local at = (y * width + x) * 4 + 1
      pixels[#pixels + 1] = large.rgba:sub(at, at + 3)
    end
  end
  local bytes = assert(Image.encode({ width = width // 2, height = height // 2, rgba = table.concat(pixels) }))
  local info = assert(Image.info(bytes))
  print(info.format, info.width, info.height) -- png	2	2
end

return Example
