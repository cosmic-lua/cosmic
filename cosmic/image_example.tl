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

--- A thumbnail, as a new PNG.
function Example.resize()
  local large = { width = 40, height = 30, rgba = string.rep("\255\128\0\255", 40 * 30) }
  local small = assert(Image.resize(large, 20, 15))
  print(small.rgba:byte(1, 4)) -- 255	128	0	255
  local info = assert(Image.info(assert(Image.encode(small))))
  print(info.format, info.width, info.height) -- png	20	15
end

--- A picture for a terminal that draws them, 4 columns wide.
function Example.text()
  local square = { width = 32, height = 32, rgba = string.rep("\0\128\255\255", 32 * 32) }
  local text = assert(Image.text(square, { columns = 4 }))
  print(text:sub(2, 22)) -- _Ga=T,f=100,q=2,c=4,m
end

--- Every frame of an animated GIF, each the whole picture, one at a time.
function Example.frames()
  -- One pixel, black for 100 ms and then white for 200.
  local bytes = "GIF89a\1\0\1\0\240\0\0\0\0\0\255\255\255" ..
    "!\249\4\0\10\0\0\0,\0\0\0\0\1\0\1\0\0\2\2\68\1\0" ..
    "!\249\4\0\20\0\0\0,\0\0\0\0\1\0\1\0\0\2\2\76\1\0;"
  local frames <close> = assert(Image.frames(bytes))
  while true do
    local frame, why = frames:next()
    if frame == nil then error(why) end
    if frame == false then break end
    print(frame.image.rgba:byte(1), frame.duration_ns // 1000000)
  end
  -- 0	100
  -- 255	200
end

return Example
