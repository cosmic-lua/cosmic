--- Raster images: [`Image.info`] reads the format and the size out of a
--- PNG's, JPEG's, GIF's or WebP's header, [`Image.decode`] gives its
--- pixels, and [`Image.encode`] writes pixels as a PNG.
---
---     local bytes = assert(Fs.read("photo.jpg"))
---     local info = assert(Image.info(bytes))
---     print(info.format, info.width, info.height)  -- jpeg  1920  1080
---     local photo = assert(Image.decode(bytes))
---     print(#photo.rgba == photo.width * photo.height * 4)  -- true
---
--- The bytes may come from anyone. The decoders are Wuffs', whose compiler
--- proves that no index leaves its bounds, and the size a header names is
--- held to a limit before memory is taken for it.
---
--- A decoded image is the picture as stored. Colour profiles, gamma, and
--- the orientation a camera writes beside its photo (EXIF) are not applied:
--- [`Image.info`] gives a JPEG's as `orientation`, to turn the pixels by.
--- Of an animated PNG, GIF or WebP, the first frame is given, with nothing
--- around it where it is smaller than the whole.

local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")

local raw = require("internal.cosmic.image")
local raw_compress = require("internal.cosmic.compress")

local refuse <const> = Failure.refuser("image")

local record Image
  --- The formats [`Image.info`] and [`Image.decode`] read.
  enum Format
    "png"
    "jpeg"
    "gif"
    "webp"
  end

  --- What an image's header says.
  record Info
    --- What its first bytes say it is.
    format: Image.Format
    --- In pixels, as stored. For an animation, those of its whole canvas.
    width: integer
    --- As the width.
    height: integer
    --- How a viewer turns the stored picture to show it, from a JPEG's
    --- EXIF: 1 as it is, 2 mirrored left to right, 3 turned by 180 degrees,
    --- 4 mirrored top to bottom, 5 mirrored left to right, then turned by
    --- 270 degrees clockwise, 6 turned by 90 degrees clockwise, 7 mirrored
    --- left to right, then turned by 90 degrees clockwise, 8 turned by 270
    --- degrees clockwise. From 5 on, the picture shown is `height` wide and
    --- `width` high. Nil where a JPEG names none of these, and for every
    --- other format, whose EXIF is not read.
    orientation?: integer
  end

  --- An image as pixels.
  record Pixels
    --- The pixels of a row.
    width: integer
    --- The rows.
    height: integer
    --- Four bytes a pixel (red, green, blue and alpha, 0 to 255 each,
    --- the colours not multiplied by the alpha), row by row from the top,
    --- each from the left: the pixel at column x and row y, from 0,
    --- begins at byte `(y * width + x) * 4 + 1`. An image with no
    --- transparency has 255 for every alpha.
    rgba: string
  end

  --- How [`Image.decode`] reads.
  record DecodeOptions
    --- The most pixels, width times height, an image may have: 67108864
    --- (2^26) by default. A larger one fails before any memory is taken
    --- for it. While it is read, a PNG takes 4 to 12 bytes a pixel (8
    --- for 8-bit RGBA), a progressive JPEG up to 16 (1 GiB at the
    --- default), a GIF 4, and a WebP 6 to 9 and 3 MiB more, or up to 14
    --- where its first frame is smaller than the whole, and up to three
    --- copies of the file. Not positive raises.
    max_pixels?: integer
  end

  --- How [`Image.encode`] writes.
  record EncodeOptions
    --- How hard to compress, 1 to 9, default 6, as [`Compress.encode`]
    --- does for zlib. Any other raises.
    level?: integer
  end
end

local MAX_PIXELS <const> = 1 << 26

--- The largest number a PNG's four bytes may hold: a side, or a chunk's
--- length.
local MAX_SIDE <const> = 0x7fffffff

local PNG_MAGIC <const> = "\137PNG\r\n\26\n"

--- The format `bytes` begin as, or nil.
local function format_of(bytes: string): Image.Format?
  if bytes:sub(1, 8) == PNG_MAGIC then return "png" end
  if bytes:sub(1, 3) == "\255\216\255" then return "jpeg" end
  local six = bytes:sub(1, 6)
  if six == "GIF87a" or six == "GIF89a" then return "gif" end
  if bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then return "webp" end
  return nil
end

--- The orientation that `segment`, the data of a JPEG's APP1, names: 1 to 8,
--- or nil where it is no EXIF, is cut short or names none. EXIF is a TIFF
--- file's header and its first directory, whose entries take 12 bytes each.
local function orientation_of(segment: string): integer?
  if segment:sub(1, 6) ~= "Exif\0\0" then return nil end
  local tiff = segment:sub(7)
  local big = tiff:sub(1, 4) == "MM\0\42"
  if #tiff < 8 or not (big or tiff:sub(1, 4) == "II\42\0") then return nil end
  local function short(at: integer): integer
    return (if big then string.unpack(">I2", tiff, at) else string.unpack("<I2", tiff, at) end)
  end
  local function long(at: integer): integer
    return (if big then string.unpack(">I4", tiff, at) else string.unpack("<I4", tiff, at) end)
  end
  local directory = long(5) + 1
  if directory + 1 > #tiff then return nil end
  for index = 0, short(directory) - 1 do
    local entry = directory + 2 + index * 12
    if entry + 11 > #tiff then return nil end
    if short(entry) == 0x112 then
      -- One 16-bit number (kind 3), which the entry itself holds.
      local value = short(entry + 8)
      local fits = short(entry + 2) == 3 and long(entry + 4) == 1 and value >= 1 and value <= 8
      return if fits then value else nil end
    end
  end
  return nil
end

--- The size in a JPEG's first frame header, found by walking its segments,
--- and the orientation that the EXIF before it names, or nil.
--- No size where there is none before the image's data or the end. As the
--- decoder does, it passes over stray bytes between two segments.
local function jpeg_size(bytes: string): integer?, integer?, integer?
  local at = 3
  local orientation: integer? = nil
  while true do
    -- A marker is a byte after one or more 255s, and no 0.
    local _, last = bytes:find("\255+", at)
    if last == nil then return nil, nil, nil end
    local marker = bytes:byte(last + 1)
    if marker == nil then return nil, nil, nil end
    at = last + 2
    -- SOF0 to SOF15, but for the three among them that are no frame: DHT,
    -- JPG and DAC. The length and the precision come before the size.
    if marker >= 0xc0 and marker <= 0xcf and marker ~= 0xc4 and marker ~= 0xc8 and marker ~= 0xcc then
      if at + 6 > #bytes then return nil, nil, nil end
      local height, width = string.unpack(">I2I2", bytes, at + 3)
      return width, height, orientation
    end
    -- The image's data or its end.
    if marker == 0xd9 or marker == 0xda then return nil, nil, nil end
    -- Neither a 0 nor a restart marker has a length.
    if marker ~= 0 and (marker < 0xd0 or marker > 0xd7) then
      if at + 1 > #bytes then return nil, nil, nil end
      local length = math.max(2, (string.unpack(">I2", bytes, at)))
      if marker == 0xe1 and orientation == nil then
        orientation = orientation_of(bytes:sub(at + 2, at + length - 1))
      end
      at = at + length
    end
  end
end

--- The size in a WebP's first chunk, which one of its three kinds holds.
local function webp_size(bytes: string): integer?, integer?
  local kind = bytes:sub(13, 16)
  if kind == "VP8X" and #bytes >= 30 then
    local width, height = string.unpack("<I3I3", bytes, 25)
    return width + 1, height + 1
  end
  if kind == "VP8L" and #bytes >= 25 and bytes:byte(21) == 0x2f then
    local bits = string.unpack("<I4", bytes, 22)
    return (bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1
  end
  if kind == "VP8 " and #bytes >= 30 and bytes:sub(24, 26) == "\157\1\42" then
    local width, height = string.unpack("<I2I2", bytes, 27)
    return width & 0x3fff, height & 0x3fff
  end
  return nil, nil
end

--- The first frame of a WebP, or its only one.
local record Frame
  --- It as a WebP of its own, with nothing beside it but its alpha.
  bytes: string
  width: integer
  height: integer
  --- Where it lies on the canvas.
  left: integer
  top: integer
end

--- The first frame of the WebP in `bytes`, whose canvas is `width` by
--- `height`, found by walking its chunks. Wuffs reads a WebP of one frame,
--- and refuses some whose header names what stands beside it (an alpha that
--- the lossless form holds itself), so it is given the frame alone.
local function webp_frame(bytes: string, width: integer, height: integer): (Frame) | (nil, Failure)
  local left, top = 0, 0
  local alpha = ""
  local animated = false
  -- The walk is over the file, and then over the frame.
  local at, last = 13, #bytes
  while at + 7 <= last do
    local kind = bytes:sub(at, at + 3)
    local length = string.unpack("<I4", bytes, at + 4)
    local body = at + 8
    local after = body + length
    if after - 1 > last then return refuse("truncated WebP") end
    if kind == "ANMF" then
      if animated or length < 16 then break end
      animated = true
      last, alpha = after - 1, ""
      left, top, width, height = string.unpack("<I3I3I3I3", bytes, body)
      left, top, width, height = left * 2, top * 2, width + 1, height + 1
      -- The frame's own chunks come after its place, its time and its flags.
      at = body + 16
    else
      local wanted = kind == "ALPH" or kind == "VP8 " or kind == "VP8L"
      -- A chunk of an odd length has a byte of padding.
      local padded = if wanted then bytes:sub(at, after - 1) .. string.rep("\0", length & 1) else "" end
      if kind == "ALPH" then
        -- Wuffs takes the pixels that one with no compression lacks as clear.
        if length < 1 or (((bytes:byte(body) or 0) & 3) == 0 and length < 1 + width * height) then
          return refuse("truncated WebP")
        end
        alpha = padded
      elseif wanted then
        if kind == "VP8 " and alpha ~= "" then
          padded = string.pack("<c4I4I4I3I3", "VP8X", 10, 0x10, width - 1, height - 1) .. alpha .. padded
        end
        local whole = "RIFF" .. string.pack("<I4", 4 + #padded) .. "WEBP" .. padded
        return { bytes = whole, width = width, height = height, left = left, top = top }
      end
      at = after + (length & 1)
    end
  end
  if not animated then return refuse("truncated WebP") end
  return refuse("corrupt WebP (its first frame holds no image)")
end

--- `rgba`, the pixels of `frame`, on a canvas of `width` by `height` pixels
--- that is transparent elsewhere.
local function on_canvas(rgba: string, frame: Frame, width: integer, height: integer): string
  if frame.width == width and frame.height == height then return rgba end
  local row = frame.width * 4
  local gap = string.rep("\0", (width - frame.width) * 4)
  local parts: mut {string} = { string.rep("\0", (frame.top * width + frame.left) * 4) }
  for y = 0, frame.height - 1 do
    if y > 0 then parts[#parts + 1] = gap end
    parts[#parts + 1] = rgba:sub(y * row + 1, (y + 1) * row)
  end
  local below = (height - frame.top - frame.height) * width + (width - frame.left - frame.width)
  parts[#parts + 1] = string.rep("\0", below * 4)
  return table.concat(parts)
end

--- The pixels of the WebP in `bytes`, on its whole canvas.
local function webp_pixels(bytes: string, max_pixels: integer): (Image.Pixels) | (nil, Failure)
  local width, height = webp_size(bytes)
  if width == nil or height == nil then
    return refuse("the webp header is cut short or names no size")
  end
  if width * height > max_pixels then
    return refuse(("%d x %d is over the limit of %d pixels"):format(width, height, max_pixels))
  end
  local frame, why = webp_frame(bytes, width, height)
  if frame == nil then return nil, why end
  if frame.left + frame.width > width or frame.top + frame.height > height then
    return refuse("corrupt WebP (a frame outside of its canvas)")
  end
  local rgba, got_width, got_height = raw.decode("webp", frame.bytes, max_pixels)
  if rgba == nil then return nil, got_width end
  if got_width ~= frame.width or got_height ~= frame.height then
    return refuse("corrupt WebP (a frame of another size than its header names)")
  end
  return { width = width, height = height, rgba = on_canvas(rgba, frame, width, height) }
end

--- The format and the size that the header of the image in `bytes` names,
--- and a JPEG's orientation.
--- Only the header is read, so the first part of a file is enough: 30
--- bytes, but for a JPEG, whose size comes after its metadata. Nil and a
--- Failure for bytes that begin as none of [`Image.Format`]'s, or that end
--- or make no sense before the size.
function Image.info(bytes: string): (Image.Info) | (nil, Failure)
  local format = format_of(bytes)
  if format == nil then return refuse("not a PNG, JPEG, GIF or WebP image") end
  local width, height, orientation: integer?, integer?, integer?
  if format == "png" then
    if #bytes >= 24 and bytes:sub(13, 16) == "IHDR" then
      width, height = string.unpack(">I4I4", bytes, 17)
    end
  elseif format == "jpeg" then
    width, height, orientation = jpeg_size(bytes)
  elseif format == "gif" then
    if #bytes >= 10 then width, height = string.unpack("<I2I2", bytes, 7) end
  else
    width, height = webp_size(bytes)
  end
  if width == nil or height == nil or width == 0 or height == 0 then
    return refuse("the " .. format .. " header is cut short or names no size")
  end
  return { format = format, width = width, height = height, orientation = orientation }
end

--- The pixels of the PNG, JPEG, GIF or WebP in `bytes`, whole: every depth,
--- palette and interlacing of PNG, each sample brought to 8 bits; baseline
--- and progressive JPEG, in grey or colour; and lossy and lossless WebP,
--- with its alpha. What it is comes from its first bytes, not from any name.
--- Nil and a Failure for anything else, for an image that is corrupt or cut
--- short, for one of more than `opts.max_pixels` pixels, and for a lossless
--- WebP of more than 256 groups of Huffman codes. A PNG is not read past
--- its last pixel, so one that lacks only its end marker decodes; nor is an
--- animation read past its first frame.
---
---     local icon = assert(Image.decode(bytes, { max_pixels = 1024 * 1024 }))
---     local red, green, blue, alpha = icon.rgba:byte(1, 4)
function Image.decode(bytes: string, opts?: Image.DecodeOptions): (Image.Pixels) | (nil, Failure)
  local asked = if opts ~= nil then opts.max_pixels else nil end
  local max_pixels = asked or MAX_PIXELS
  if max_pixels <= 0 then error("image: max_pixels must be positive", 2) end
  local format = format_of(bytes)
  if format == nil then return refuse("not a PNG, JPEG, GIF or WebP image") end
  if format == "webp" then return webp_pixels(bytes, max_pixels) end
  local rgba, width, height = raw.decode(format, bytes, max_pixels)
  if rgba == nil then return nil, width end
  return { width = width, height = height, rgba = rgba }
end

--- One of a PNG's chunks.
local function chunk(kind: string, data: string): string
  return string.pack(">I4", #data) .. kind .. data .. string.pack(">I4", raw_compress.crc32(kind .. data))
end

--- `pixels` as a PNG, with nothing lost: 8 bits a channel, and no alpha
--- where every pixel is opaque. Nil and a Failure where memory runs out,
--- and for more than 2 GiB of compressed data. Raises where `pixels.rgba` is
--- not `width * height * 4` bytes, or a side is less than 1 or more than
--- 2147483647.
---
---     local red = { width = 2, height = 1, rgba = string.rep("\255\0\0\255", 2) }
---     local bytes = assert(Image.encode(red))
function Image.encode(pixels: Image.Pixels, opts?: Image.EncodeOptions): (string) | (nil, Failure)
  local width, height = pixels.width, pixels.height
  if width < 1 or width > MAX_SIDE or height < 1 or height > MAX_SIDE then
    error("image: a side must be from 1 to 2147483647 pixels", 2)
  end
  if #pixels.rgba % 4 ~= 0 or #pixels.rgba // 4 ~= width * height then
    error(("image: %d x %d pixels take 4 bytes each, and rgba has %d"):format(width, height, #pixels.rgba), 2)
  end
  local level = if opts ~= nil then opts.level else nil end
  if level ~= nil and (level < 1 or level > 9) then error("image: level must be 1 to 9", 2) end
  local rows, opaque = raw.filter(pixels.rgba, width, height)
  if rows == nil then return nil, opaque end
  local data, why = Compress.encode("zlib", rows, { level = level })
  if data == nil then return nil, why end
  if #data > MAX_SIDE then return refuse("the PNG's data is over 2 GiB") end
  local colour = if opaque then 2 else 6 end
  return PNG_MAGIC .. chunk("IHDR", string.pack(">I4I4BBBBB", width, height, 8, colour, 0, 0, 0)) ..
    chunk("IDAT", data) .. chunk("IEND", "")
end

return Image
