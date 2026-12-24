--- Fuzz properties for [`cosmic.image`]: reading any bytes is total, and
--- what it gives holds to its own sizes.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Compress = require("cosmic.compress")
local Fuzz = require("cosmic.fuzz")
local Image = require("cosmic.image")
local image_fixture = require("internal.build.image_fixture")

local WHOLE <const>: {string} = {
  image_fixture.BASELINE,
  image_fixture.PROGRESSIVE,
  image_fixture.GREY,
  image_fixture.CMYK,
  image_fixture.WEBP_LOSSY,
  image_fixture.WEBP_LOSSLESS,
  image_fixture.WEBP_LOSSY_ALPHA,
  image_fixture.WEBP_LOSSLESS_ALPHA,
  image_fixture.WEBP_SEGMENTS,
  image_fixture.WEBP_STEPS,
}
local chunk = image_fixture.chunk

--- A PNG with true checksums whose header, palette and rows are drawn, so
--- that a decoder meets them past the checksums a plain edit breaks.
local function gen_png(src: Fuzz.Source): string
  local depth = Fuzz.pick(src, { 1, 2, 4, 8, 16, 3 })
  local colour = Fuzz.pick(src, { 0, 2, 3, 4, 6, 1 })
  local header = string.pack(">I4I4BBBBB", src:int(0, 40), src:int(0, 40), depth, colour, 0, 0, src:int(0, 1))
  local rows = Fuzz.bytes(src, 64) .. string.rep(Fuzz.bytes(src, 8), src:int(0, 200))
  local data = assert(Compress.encode("zlib", rows))
  if src:int(0, 3) == 0 then data = Fuzz.mutate(src, data, 3) end
  local cut = src:int(0, #data)
  return image_fixture.PNG_MAGIC .. chunk("IHDR", header) .. chunk("PLTE", string.rep(Fuzz.bytes(src, 3), src:int(0, 90))) ..
    chunk("tRNS", Fuzz.bytes(src, 8)) .. chunk("IDAT", data:sub(1, cut)) .. chunk("IDAT", data:sub(cut + 1)) .. chunk("IEND", "")
end

--- A GIF of up to two frames, whose sizes and places need not fit.
local function gen_gif(src: Fuzz.Source): string
  local out: mut {string} = { image_fixture.gif_header(src:int(0, 12), src:int(0, 12)) }
  for _ = 1, src:int(0, 2) do
    local width, height = src:int(0, 12), src:int(0, 12)
    local indexes = string.rep(string.char(src:int(0, 127), src:int(0, 127)), (width * height + src:int(0, 2)) // 2)
    out[#out + 1] = image_fixture.gif_frame(src:int(0, 4), src:int(0, 4), width, height, indexes, src:int(0, 127), src:int(0, 1) == 1, src:int(0, 7))
  end
  local bytes = table.concat(out) .. ";"
  return if src:int(0, 3) == 0 then Fuzz.mutate(src, bytes, 4) else bytes end
end

--- A WebP of chunks in any order, among them the frames of an animation,
--- so that the walk over them meets what a plain edit seldom makes.
local function gen_webp(src: Fuzz.Source): string
  local parts: {string} = {
    image_fixture.WEBP_LOSSY:sub(13), image_fixture.WEBP_LOSSLESS:sub(13), image_fixture.WEBP_LOSSY_ALPHA:sub(31),
    image_fixture.WEBP_LOSSLESS_ALPHA:sub(31), image_fixture.riff("ALPH", "\0" .. string.rep("\7", 153)), image_fixture.riff("what", "\1\2\3"),
  }
  local out: mut {string} = { image_fixture.vp8x(src:int(0, 63), src:int(17, 19), src:int(9, 12)) }
  for _ = 1, src:int(1, 3) do
    local inner = Fuzz.pick(src, parts)
    if src:int(0, 2) == 0 then inner = Fuzz.pick(src, parts) .. inner end
    if src:int(0, 2) > 0 then
      inner = image_fixture.anmf(src:int(0, 4), src:int(0, 4), src:int(16, 17), 9, inner, src:int(0, 3))
    end
    out[#out + 1] = inner
  end
  local bytes = image_fixture.webp(table.concat(out))
  return if src:int(0, 3) == 0 then Fuzz.mutate(src, bytes, 4) else bytes end
end

--- An animated PNG of up to four frames, whose places need not fit.
local function gen_apng(src: Fuzz.Source): string
  local width, height = src:int(1, 8), src:int(1, 8)
  local colour = Fuzz.pick(src, { 0, 2, 4, 6 })
  local out: mut {string} = {
    image_fixture.PNG_MAGIC, chunk("IHDR", string.pack(">I4I4BBBBB", width, height, 8, colour, 0, 0, src:int(0, 1))),
    chunk("acTL", string.pack(">I4I4", src:int(1, 4), 0)),
  }
  local sequence = 0
  local still = src:int(0, 1) == 0
  if still then
    out[#out + 1] = chunk("IDAT", assert(Compress.encode("zlib", string.rep("\0", 400))))
  end
  for _ = 1, src:int(1, 4) do
    local left, top = src:int(0, 2), src:int(0, 2)
    out[#out + 1] = chunk("fcTL", string.pack(">I4I4I4I4I4I2I2BB", sequence, math.max(1, width - left), math.max(1, height - top),
      left, top, src:int(0, 9), src:int(0, 3), src:int(0, 2), src:int(0, 1)))
    -- The byte is a filter's number, wherever the rows begin.
    local data = assert(Compress.encode("zlib", string.rep(string.char(src:int(0, 4)), 600)))
    if still or sequence > 0 then
      out[#out + 1] = chunk("fdAT", string.pack(">I4", sequence + 1) .. data)
      sequence = sequence + 2
    else
      out[#out + 1] = chunk("IDAT", data)
      sequence = sequence + 1
    end
  end
  local bytes = table.concat(out) .. chunk("IEND", "")
  return if src:int(0, 7) == 0 then Fuzz.mutate(src, bytes, 2) else bytes end
end

local function gen_image(src: Fuzz.Source): string
  local kind = src:int(0, 7)
  if kind == 0 then return gen_png(src) end
  if kind == 1 then return gen_gif(src) end
  if kind == 2 then return gen_webp(src) end
  if kind <= 4 then return gen_apng(src) end
  local bytes = Fuzz.pick(src, WHOLE)
  if src:int(0, 3) > 0 then bytes = Fuzz.mutate(src, bytes, 6) end
  return bytes
end

local function fuzz_reading_any_image_is_total(): Fuzz.Target
  return Fuzz.target({
    name = "image decode total",
    gen = gen_image,
    requires = { "decoded", "refused" },
    check = function(input: string): boolean, string
      local info, why = Image.info(input)
      if info == nil and tostring(why):find("^image: ") == nil then return false, tostring(why) end
      local image, err = Image.decode(input, { max_pixels = 1 << 20 })
      Fuzz.label(if image ~= nil then "decoded" else "refused" end)
      if image == nil then return tostring(err):find("^image: ") ~= nil, tostring(err) end
      if #image.rgba ~= image.width * image.height * 4 then
        return false, "the pixels are not of the size"
      end
      if info == nil then return false, "decoded, and its header was refused" end
      if info.width ~= image.width or info.height ~= image.height then
        return false, "the header's size is not the image's"
      end
      if image.width > 0 and image.height > 0 then
        local again = assert(Image.decode(assert(Image.encode(image))))
        if again.rgba ~= image.rgba or again.width ~= image.width then
          return false, "written and read, it is another image"
        end
      end
      -- The same bytes give the same pixels: none is left from the heap.
      return assert(Image.decode(input)).rgba == image.rgba, "a second reading gave other pixels"
    end,
  })
end

--- The frames of `input`, at most 40, and why there is no more.
local function read_frames(input: string): {string}, string
  local frames, why = Image.frames(input, { max_pixels = 1 << 20 })
  if frames == nil then return {}, tostring(why) end
  local held <close> = frames
  local shown: mut {string} = {}
  while #shown < 40 do
    local frame, trouble = held:next()
    if frame == nil then return shown, tostring(trouble) end
    if frame == false then return shown, "" end
    if #frame.image.rgba ~= held.width * held.height * 4 or frame.duration_ns < 0 then
      return shown, "a frame of another size"
    end
    shown[#shown + 1] = frame.image.rgba
  end
  return shown, ""
end

local function fuzz_reading_any_images_frames_is_total(): Fuzz.Target
  return Fuzz.target({
    name = "image frames total",
    gen = gen_image,
    requires = { "one frame", "more frames", "refused" },
    check = function(input: string): boolean, string
      local shown, why = read_frames(input)
      Fuzz.label(if #shown == 0 then "refused" elseif #shown == 1 then "one frame" else "more frames" end)
      if why ~= "" and why:find("^image: ") == nil then return false, why end
      local image, err = Image.decode(input, { max_pixels = 1 << 20 })
      if (image == nil) ~= (#shown == 0) then
        return false, "one reads it and one does not: " .. why .. ", " .. tostring(err)
      end
      if image ~= nil and image.rgba ~= shown[1] then
        return false, "the first frame is another image"
      end
      local again = read_frames(input)
      if #again ~= #shown then return false, "a second reading gave other frames" end
      for i, rgba in ipairs(again) do
        if rgba ~= shown[i] then return false, "a second reading gave other pixels" end
      end
      return true, ""
    end,
  })
end
