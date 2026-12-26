--- Raster images: [`Image.info`] reads the format and the size out of a
--- PNG's, JPEG's, GIF's or WebP's header, [`Image.decode`] gives its
--- pixels, [`Image.frames`] those of each frame of an animation,
--- [`Image.resize`] makes them larger or smaller, [`Image.encode`] writes
--- them as a PNG or a JPEG, and [`Image.text`] draws them in a terminal.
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
--- A decoded JPEG is turned as a viewer shows it, by the orientation a
--- camera writes beside its photo (EXIF). A PNG's or a WebP's EXIF is not
--- read. Colour profiles and gamma are not applied.
--- Of an animated PNG, GIF or WebP, [`Image.decode`] gives the first
--- frame, with nothing around it where it is smaller than the whole.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")

local raw = require("internal.cosmic.image")
local raw_compress = require("internal.cosmic.compress")

local refuse <const> = Failure.refuser("image")

--- An image as pixels.
local record Pixels
  --- The pixels of a row.
  width: integer
  --- The rows.
  height: integer
  --- Four bytes a pixel (red, green, blue and alpha, 0 to 255 each,
  --- the colours not multiplied by the alpha), row by row from the top,
  --- each from the left: the pixel at column x and row y, from 0,
  --- begins at byte `(y * width + x) * 4 + 1`. An image with no
  --- transparency has 255 for every alpha.
  rgba: Codec.Bytes
end

--- One frame of an animation, drawn over what the ones before it left.
local record Frame
  --- The whole picture while the frame is shown.
  image: Pixels
  --- How long it is shown, in nanoseconds, as the file has it. 0 where it
  --- names no time, as a still image, and in many a GIF, where browsers
  --- take 100 ms for any time under 20 ms.
  duration_ns: integer
end

--- A frame of a WebP, or the image of one that is still.
local record WebpFrame
  --- It as a WebP of its own, with nothing beside it but its alpha.
  bytes: string
  width: integer
  height: integer
  --- Where it lies on the canvas.
  left: integer
  top: integer
  --- How long it is shown.
  duration_ns: integer
  --- Whether it is blended with what is there, and whether its place is
  --- cleared before the next.
  over: boolean
  clear: boolean
  --- Where the walk for the next goes on.
  after: integer
end

--- The image, `width` by `height`, among the chunks from `from` to `last`
--- of the WebP in `bytes`, as a WebP of its own, or false where there is
--- none. Wuffs reads a WebP of one frame, and refuses some whose header
--- names what stands beside it (an alpha that the lossless form holds
--- itself), so it is given the image alone.
local function webp_image(bytes: string, from: integer, last: integer, width: integer, height: integer): (string | false) | (nil, Failure)
  local alpha = ""
  local at = from
  while at + 7 <= last do
    local kind = bytes:sub(at, at + 3)
    local length = string.unpack("<I4", bytes, at + 4)
    local after = at + 8 + length
    if after - 1 > last then return refuse("truncated WebP") end
    if kind == "ALPH" or kind == "VP8 " or kind == "VP8L" then
      -- A chunk of an odd length has a byte of padding.
      local padded = bytes:sub(at, after - 1) .. string.rep("\0", length & 1)
      if kind == "ALPH" then
        -- Wuffs takes the pixels that one with no compression lacks as clear.
        if length < 1 or (((bytes:byte(at + 8) or 0) & 3) == 0 and length < 1 + width * height) then
          return refuse("truncated WebP")
        end
        alpha = padded
      else
        if kind == "VP8 " and alpha ~= "" then
          padded = string.pack("<c4I4I4I3I3", "VP8X", 10, 0x10, width - 1, height - 1) .. alpha .. padded
        end
        return "RIFF" .. string.pack("<I4", 4 + #padded) .. "WEBP" .. padded
      end
    end
    at = after + (length & 1)
  end
  return false
end

--- Where a WebP's chunks begin, after its magic.
local WEBP_CHUNKS <const> = 13

--- The frame of the WebP in `bytes`, whose canvas is `width` by `height`,
--- that is next from `from`, which is `WEBP_CHUNKS` for the first and
--- `after` the last for another; or false after the last.
local function webp_frame(bytes: string, from: integer, width: integer, height: integer): (WebpFrame | false) | (nil, Failure)
  local first = from == WEBP_CHUNKS
  local whole = string.unpack("<I4", bytes, 5) + 8
  -- Whatever follows the animation in the file is no part of it.
  local last = if first then #bytes else math.min(#bytes, whole) end
  local at = from
  while at + 7 <= last do
    local kind = bytes:sub(at, at + 3)
    local length = string.unpack("<I4", bytes, at + 4)
    local body = at + 8
    local after = body + length
    if after - 1 > last then return refuse("truncated WebP") end
    if kind == "ANMF" then
      if length < 16 then return refuse("corrupt WebP (a frame that holds no image)") end
      local x, y, w, h, ms, flags = string.unpack("<I3I3I3I3I3B", bytes, body)
      local left, top, wide, high = x * 2, y * 2, w + 1, h + 1
      if left + wide > width or top + high > height then
        return refuse("corrupt WebP (a frame outside of its canvas)")
      end
      -- The frame's own chunks come after its place, its time and its flags.
      local image, why = webp_image(bytes, body + 16, after - 1, wide, high)
      if image == nil then return nil, why end
      if image == false then return refuse("corrupt WebP (a frame that holds no image)") end
      return {
        bytes = image, width = wide, height = high, left = left, top = top, duration_ns = ms * 1000000,
        over = (flags & 2) == 0, clear = (flags & 1) == 1, after = after + (length & 1),
      }
    end
    if first and (kind == "VP8 " or kind == "VP8L") then
      -- From the first chunk, for the alpha that comes before it.
      local image, why = webp_image(bytes, from, last, width, height)
      if image == nil then return nil, why end
      if image == false then break end
      return {
        bytes = image, width = width, height = height, left = 0, top = 0, duration_ns = 0,
        over = false, clear = false, after = math.max(#bytes, whole) + 1,
      }
    end
    at = after + (length & 1)
  end
  if first or (#bytes < whole and from <= whole) then return refuse("truncated WebP") end
  return false
end

--- The pixels of `frame` alone.
local function frame_pixels(frame: WebpFrame, max_pixels: integer): (string) | (nil, Failure)
  local rgba, width, height = raw.decode("webp", frame.bytes, max_pixels)
  if rgba == nil then return nil, width end
  if width ~= frame.width or height ~= frame.height then
    return refuse("corrupt WebP (a frame of another size than its header names)")
  end
  return rgba
end

--- The next frame's canvas and time, or false after the last.
local function step(self: Frames): (string | false, integer) | (nil, Failure)
  if not self.webp then
    local rgba, duration_ns = self.raw:next(self.bytes)
    if rgba == nil then return nil, duration_ns end
    local orientation = self.orientation
    if rgba == false or orientation == 1 then return rgba, duration_ns end
    -- The size is that of the picture as shown, which lies aside from 5 on.
    local across, down = self.width, self.height
    if orientation >= 5 then across, down = down, across end
    local turned, trouble = raw.turn(rgba, across, down, orientation)
    if turned == nil then return nil, trouble end
    return turned, duration_ns
  end
  local frame, why = webp_frame(self.bytes, self.at, self.width, self.height)
  if frame == nil then return nil, why end
  if frame == false then return false, 0 end
  local rgba, trouble = frame_pixels(frame, self.max_pixels)
  if rgba == nil then return nil, trouble end
  local shown, err = self.raw:draw(rgba, frame.width, frame.height, frame.left, frame.top, frame.over, frame.clear)
  if shown == nil then return nil, err end
  self.at = frame.after
  return shown, frame.duration_ns
end

--- An image's frames, first to last: see [`Image.frames`]. It is a class, so
--- the frames are held in a `<close>` variable.
local class Frames
  --- The pixels of a row of every frame.
  width: integer
  --- The rows of every frame.
  height: integer
  --- Internal: the canvas the frames are drawn on.
  raw: raw.Frames
  --- Internal: the image, as a file has it.
  bytes: string
  --- Internal: whether [`webp_frame`] finds the frames, or the core's decoder.
  webp: boolean
  --- Internal: how a JPEG's stored picture is turned, by EXIF's number.
  orientation: integer
  --- Internal: the most pixels one frame may have.
  max_pixels: integer
  --- Internal: where the walk for the next frame begins.
  mut at: integer
  --- Internal: whether the last frame has been given.
  mut ended: boolean
  --- Internal: what every later `next` returns.
  mut failed?: Failure

  --- The next frame, or false after the last. Nil and a Failure for one
  --- that is corrupt or cut short, where memory runs out, and once closed:
  --- the same again from then on.
  function next(self): (Frame | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    if self.ended then return false end
    local rgba, duration_ns = step(self)
    -- No call after the last needs the canvas.
    if rgba == nil then
      local _held <close> = self.raw
      self.failed = duration_ns
      return nil, duration_ns
    end
    if rgba == false then
      local _held <close> = self.raw
      self.ended = true
      return false
    end
    return { image = { width = self.width, height = self.height, rgba = rgba }, duration_ns = duration_ns }
  end

  --- Gives back the memory, as the collector would later.
  function __close(self)
    if self.failed == nil then self.failed = Failure.new("image: the frames are closed") end
    local _held <close> = self.raw
  end
end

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
    --- In pixels, as [`Image.decode`] gives it: that of a photo turned
    --- upright. For an animation, that of its whole canvas.
    width: integer
    --- As the width.
    height: integer
  end

  type Pixels = Pixels
  type Frame = Frame
  type Frames = Frames

  --- How [`Image.decode`] and [`Image.frames`] read.
  record DecodeOptions
    --- The most pixels, width times height, an image may have: 67108864
    --- (2^26) by default. A larger one fails before any memory is taken for
    --- it. While it is read, a PNG takes 4 to 12 bytes a pixel (8 for 8-bit
    --- RGBA), a progressive JPEG up to 16 (1 GiB at the default), a JPEG
    --- that is turned at least 8, a GIF 4, and a WebP 6 to 9 and 3 MiB
    --- more, or up to 14 where its first frame is smaller than the whole,
    --- and up to three copies of the file. [`Image.frames`] takes up to 8
    --- more, and 4 for each frame that is held or not yet collected. Not
    --- positive raises.
    max_pixels?: integer
  end

  --- How [`Image.encode`] writes.
  record EncodeOptions
    --- What to write. `"png"`, the default, loses nothing: for a
    --- screenshot, a drawing, or a picture that will be changed again.
    --- `"jpeg"` keeps what the eye sees, in about a tenth of the bytes:
    --- for a photo.
    format?: "png" | "jpeg"
    --- How hard to compress a PNG, 1 to 9, default 6, as
    --- [`Compress.encode`] does for zlib. Any other raises, and so does one
    --- for a JPEG.
    level?: integer
    --- How true a JPEG is to the pixels, 1 to 100, default 85, on the scale
    --- that most programs share. From 90 on it keeps each pixel's colour,
    --- where one below keeps a colour for every four: text and thin lines
    --- need that. Any other raises, and so does one for a PNG.
    quality?: integer
  end

  --- How [`Image.text`] draws.
  record TextOptions
    --- The most columns of the terminal the picture takes, default 80.
    --- Less than 1 raises.
    columns?: integer
    --- The most rows it takes, default 24. Less than 1 raises.
    rows?: integer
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

--- The orientation that `segment`, the data of a JPEG's APP1, names, or nil where it is no EXIF, is cut short or names none. EXIF is a TIFF
--- file's header and its first directory, whose entries take 12 bytes each.
--- It is how a viewer turns the stored picture to show it: 1 as it is, 2
--- mirrored left to right, 3 turned by 180 degrees, 4 mirrored top to
--- bottom, 5 mirrored left to right, then turned by 270 degrees clockwise,
--- 6 turned by 90 degrees clockwise, 7 mirrored left to right, then turned
--- by 90 degrees clockwise, 8 turned by 270 degrees clockwise.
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
--- and the orientation that the EXIF before it names, or 1.
--- No size where there is none before the image's data or the end. As the
--- decoder does, it passes over stray bytes between two segments.
local function jpeg_size(bytes: string): integer?, integer?, integer
  local at = 3
  local named: integer? = nil
  while true do
    -- A marker is a byte after one or more 255s, and no 0.
    local _, last = bytes:find("\255+", at)
    if last == nil then return nil, nil, named or 1 end
    local marker = bytes:byte(last + 1)
    if marker == nil then return nil, nil, named or 1 end
    at = last + 2
    -- SOF0 to SOF15, but for the three among them that are no frame: DHT,
    -- JPG and DAC. The length and the precision come before the size.
    if marker >= 0xc0 and marker <= 0xcf and marker ~= 0xc4 and marker ~= 0xc8 and marker ~= 0xcc then
      if at + 6 > #bytes then return nil, nil, named or 1 end
      local height, width = string.unpack(">I2I2", bytes, at + 3)
      return width, height, named or 1
    end
    -- The image's data or its end.
    if marker == 0xd9 or marker == 0xda then return nil, nil, named or 1 end
    -- Neither a 0 nor a restart marker has a length.
    if marker ~= 0 and (marker < 0xd0 or marker > 0xd7) then
      if at + 1 > #bytes then return nil, nil, named or 1 end
      local length = math.max(2, (string.unpack(">I2", bytes, at)))
      if marker == 0xe1 and named == nil then
        named = orientation_of(bytes:sub(at + 2, at + length - 1))
      end
      at = at + length
    end
  end
end

--- How the picture in `bytes`, of `format`, is turned to show it, by EXIF's
--- number: 1 where it is not, or is no JPEG.
local function orientation_in(format: Image.Format, bytes: string): integer
  if format ~= "jpeg" then return 1 end
  local _, _, orientation = jpeg_size(bytes)
  return orientation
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

--- `rgba`, the pixels of `frame`, on a canvas of `width` by `height` pixels
--- that is transparent elsewhere.
local function on_canvas(rgba: string, frame: WebpFrame, width: integer, height: integer): string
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

--- The size of the WebP in `bytes`, held to `max_pixels`.
local function webp_canvas(bytes: string, max_pixels: integer): (integer, integer) | (nil, Failure)
  local width, height = webp_size(bytes)
  if width == nil or height == nil or width == 0 or height == 0 then
    return refuse("the webp header is cut short or names no size")
  end
  if width * height > max_pixels then
    return refuse(("%d x %d is over the limit of %d pixels"):format(width, height, max_pixels))
  end
  return width, height
end

--- The pixels of the WebP in `bytes`, on its whole canvas.
local function webp_pixels(bytes: string, max_pixels: integer): (Image.Pixels) | (nil, Failure)
  local width, height = webp_canvas(bytes, max_pixels)
  if width == nil then return nil, height end
  local frame, why = webp_frame(bytes, WEBP_CHUNKS, width, height)
  if frame == nil then return nil, why end
  if frame == false then return refuse("truncated WebP") end
  local rgba, trouble = frame_pixels(frame, max_pixels)
  if rgba == nil then return nil, trouble end
  return { width = width, height = height, rgba = on_canvas(rgba, frame, width, height) }
end

--- The format and the size that the header of the image in `bytes` names.
--- Only the header is read, so the first part of a file is enough: 30
--- bytes, but for a JPEG, whose size comes after its metadata. Nil and a
--- Failure for bytes that begin as none of [`Image.Format`]'s, or that end
--- or make no sense before the size.
function Image.info(bytes: Codec.Bytes): (Image.Info) | (nil, Failure)
  local format = format_of(bytes)
  if format == nil then return refuse("not a PNG, JPEG, GIF or WebP image") end
  local width, height: integer?, integer?
  if format == "png" then
    if #bytes >= 24 and bytes:sub(13, 16) == "IHDR" then
      width, height = string.unpack(">I4I4", bytes, 17)
    end
  elseif format == "jpeg" then
    local orientation: integer
    width, height, orientation = jpeg_size(bytes)
    if orientation >= 5 then width, height = height, width end
  elseif format == "gif" then
    if #bytes >= 10 then width, height = string.unpack("<I2I2", bytes, 7) end
  else
    width, height = webp_size(bytes)
  end
  if width == nil or height == nil or width == 0 or height == 0 then
    return refuse("the " .. format .. " header is cut short or names no size")
  end
  return { format = format, width = width, height = height }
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
function Image.decode(bytes: Codec.Bytes, opts?: Image.DecodeOptions): (Image.Pixels) | (nil, Failure)
  local asked = if opts ~= nil then opts.max_pixels else nil end
  local max_pixels = asked or MAX_PIXELS
  if max_pixels <= 0 then error("image: max_pixels must be positive", 2) end
  local format = format_of(bytes)
  if format == nil then return refuse("not a PNG, JPEG, GIF or WebP image") end
  if format == "webp" then return webp_pixels(bytes, max_pixels) end
  local rgba, width, height = raw.decode(format, bytes, max_pixels)
  if rgba == nil then return nil, width end
  local orientation = orientation_in(format, bytes)
  if orientation == 1 then return { width = width, height = height, rgba = rgba } end
  local turned, why = raw.turn(rgba, width, height, orientation)
  if turned == nil then return nil, why end
  if orientation >= 5 then width, height = height, width end
  return { width = width, height = height, rgba = turned }
end

--- The frames of the animated PNG, GIF or WebP in `bytes`, one at a time,
--- each decoded when it is asked for; of a still image, its one. The
--- background is transparent, as in browsers, whatever colour the file
--- names. A PNG's picture for viewers that show no animation is not given
--- where it is no frame of it. Nil and a Failure as [`Image.decode`], but
--- for what is wrong with a frame, which `next` gives after the whole ones.
---
--- A small file may hold many frames of a large canvas: a program that reads
--- anyone's bounds the frames it takes, as well as `max_pixels`.
---
---     local frames <close> = assert(Image.frames(bytes))
---     while true do
---       local frame, why = frames:next()
---       if frame == nil then error(why) end
---       if frame == false then break end
---       print(#frame.image.rgba, frame.duration_ns // 1000000)
---     end
function Image.frames(bytes: Codec.Bytes, opts?: Image.DecodeOptions): (Image.Frames) | (nil, Failure)
  local asked = if opts ~= nil then opts.max_pixels else nil end
  local max_pixels = asked or MAX_PIXELS
  if max_pixels <= 0 then error("image: max_pixels must be positive", 2) end
  local format = format_of(bytes)
  if format == nil then return refuse("not a PNG, JPEG, GIF or WebP image") end
  local held: raw.Frames
  local width, height: integer, integer
  if format == "webp" then
    local wide, high = webp_canvas(bytes, max_pixels)
    if wide == nil then return nil, high end
    local made, why = raw.canvas(wide, high)
    if made == nil then return nil, why end
    held, width, height = made, wide, high
  else
    local made, wide, high = raw.frames(format, bytes, max_pixels)
    if made == nil then return nil, wide end
    held, width, height = made, wide, high
  end
  local orientation = orientation_in(format, bytes)
  if orientation >= 5 then width, height = height, width end
  local frames: Frames = {
    width = width, height = height, raw = held, bytes = bytes, webp = format == "webp",
    orientation = orientation, max_pixels = max_pixels, at = WEBP_CHUNKS,
    ended = false, failed = nil,
  }
  return frames
end

local SIDE <const> = "image: a side must be from 1 to 2147483647 pixels"

--- Raises, at the caller of the public function, on pixels that are no image.
local function check_pixels(pixels: Image.Pixels)
  local width, height = pixels.width, pixels.height
  if width < 1 or width > MAX_SIDE or height < 1 or height > MAX_SIDE then error(SIDE, 3) end
  if #pixels.rgba % 4 ~= 0 or #pixels.rgba // 4 ~= width * height then
    error(("image: %d x %d pixels take 4 bytes each, and rgba has %d"):format(width, height, #pixels.rgba), 3)
  end
end

--- `pixels` as a picture of `width` by `height`, larger or smaller, by a
--- bicubic filter in which every pixel has its part, so that text and thin
--- lines do not break up as they shrink. The two sides need not keep their
--- proportion. A pixel counts by its alpha, so a transparent one leaves no
--- rim of its colour. Nil and a Failure where memory runs out. While it
--- works it may take as much as the two pictures again, and about 50 bytes
--- for each pixel of a row, the old and the new, or of a column where the
--- rows are far longer. Raises where a side is less than 1 or more than
--- 2147483647, or `pixels.rgba` is not of its size.
---
---     -- At most 1024 pixels a side, and no larger than it is.
---     local photo = assert(Image.decode(bytes))
---     local scale = math.min(1.0, 1024 / math.max(photo.width, photo.height))
---     local small = assert(Image.resize(photo, math.max(1, math.floor(photo.width * scale)),
---       math.max(1, math.floor(photo.height * scale))))
function Image.resize(pixels: Image.Pixels, width: integer, height: integer): (Image.Pixels) | (nil, Failure)
  check_pixels(pixels)
  if width < 1 or width > MAX_SIDE or height < 1 or height > MAX_SIDE then error(SIDE, 2) end
  local rgba, why = raw.resize(pixels.rgba, pixels.width, pixels.height, width, height)
  if rgba == nil then return nil, why end
  return { width = width, height = height, rgba = rgba }
end

--- The most pixels a JPEG's side may have.
local JPEG_SIDE <const> = 65535

--- One of a PNG's chunks.
local function chunk(kind: string, data: string): string
  return string.pack(">I4", #data) .. kind .. data .. string.pack(">I4", raw_compress.crc32(kind .. data))
end

--- `pixels` as a PNG, with nothing lost: 8 bits a channel, and no alpha
--- where every pixel is opaque. Or, where `opts.format` says so, as a JPEG
--- (baseline, 8 bits), which has no alpha: a pixel that is not opaque is
--- drawn over white. Nil and a Failure where memory runs out, for more than
--- 2 GiB of a PNG's compressed data, and for a JPEG with a side over 65535
--- pixels, the most it can have. Raises where `pixels.rgba` is
--- not `width * height * 4` bytes, or a side is less than 1 or more than
--- 2147483647.
---
---     local red = { width = 2, height = 1, rgba = string.rep("\255\0\0\255", 2) }
---     local bytes = assert(Image.encode(red))
---     local photo = assert(Image.encode(red, { format = "jpeg", quality = 80 }))
function Image.encode(pixels: Image.Pixels, opts?: Image.EncodeOptions): (Codec.Bytes) | (nil, Failure)
  check_pixels(pixels)
  local width, height = pixels.width, pixels.height
  local level = if opts ~= nil then opts.level else nil end
  local quality = if opts ~= nil then opts.quality else nil end
  if opts ~= nil and opts.format == "jpeg" then
    if level ~= nil then error("image: level is for a PNG; a JPEG takes quality", 2) end
    quality = quality or 85
    if quality < 1 or quality > 100 then error("image: quality must be 1 to 100", 2) end
    if width > JPEG_SIDE or height > JPEG_SIDE then
      return refuse(("a JPEG's side is at most %d pixels, and this is %d x %d"):format(JPEG_SIDE, width, height))
    end
    return raw.jpeg(pixels.rgba, width, height, quality)
  end
  if quality ~= nil then error("image: quality is for a JPEG; a PNG takes level", 2) end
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

--- A character's cell as [`Image.text`] counts it, in pixels: half as wide as it is high, as in most fonts.
local CELL_WIDTH <const>, CELL_HEIGHT <const> = 8, 16
--- The most pixels that are sent for one of those: a sharp screen has about so many.
local SHARP <const> = 2
--- The most base64 the protocol takes in one escape.
local ESCAPE_MOST <const> = 4096

--- The text that draws `pixels` in a terminal, with a newline after it: the
--- escapes of the kitty graphics protocol, which kitty, Ghostty, iTerm2,
--- WezTerm, Konsole and Warp read, and cosmic's own desktop. [`Proc.draws`] says whether a stream is
--- such a terminal; another may show nothing, or stray characters. The
--- picture keeps its proportion in at most `opts.columns` by `opts.rows`
--- cells, and is made no larger than it is but to fill its last column or row. One with more pixels than a
--- sharp screen shows there is made smaller first. Nil and a Failure where
--- memory runs out. Raises as [`Image.encode`].
---
---     if Proc.draws(Fs.stdout.fd) then
---       print(assert(Image.text(assert(Image.decode(bytes)), { columns = 40 })))
---     end
function Image.text(pixels: Image.Pixels, opts?: Image.TextOptions): (string) | (nil, Failure)
  check_pixels(pixels)
  local columns = if opts ~= nil and opts.columns ~= nil then opts.columns else 80 end
  local rows = if opts ~= nil and opts.rows ~= nil then opts.rows else 24 end
  if columns < 1 or rows < 1 then error("image: columns and rows must be at least 1", 2) end
  local wide, high = pixels.width / CELL_WIDTH, pixels.height / CELL_HEIGHT
  local scale = math.min(1.0, columns / wide, rows / high)
  -- One side is named, and the terminal finds the other: the width, or the height where that width would make it too high.
  -- A width in whole columns may be more than the picture's, and its height then more than the rows.
  local across = math.min(columns, math.ceil(wide * scale))
  local side = if (across / wide) * high > rows then "r=" .. tostring(math.min(rows, math.ceil(high * scale))) else "c=" .. tostring(across) end
  local drawn = pixels
  if scale * SHARP < 1 then
    local small, why = Image.resize(pixels, math.max(1, math.floor(pixels.width * scale * SHARP)),
      math.max(1, math.floor(pixels.height * scale * SHARP)))
    if small == nil then return nil, why end
    drawn = small
  end
  local png, why = Image.encode(drawn)
  if png == nil then return nil, why end
  local data = Codec.base64(png)
  local parts: mut {string} = {}
  for from = 1, #data, ESCAPE_MOST do
    -- q=2: the terminal answers nothing, which would be read as typed.
    parts[#parts + 1] = "\27_G" .. (if from == 1 then "a=T,f=100,q=2," .. side .. "," else "" end) ..
      (if from + ESCAPE_MOST <= #data then "m=1;" else "m=0;" end) .. data:sub(from, from + ESCAPE_MOST - 1) .. "\27\\"
  end
  parts[#parts + 1] = "\n"
  return table.concat(parts)
end

return Image
