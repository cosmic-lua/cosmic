local Bench = require("cosmic.bench")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Image = require("cosmic.image")
local Test = require("cosmic.test")
local image_fixture = require("internal.build.image_fixture")

local BASELINE <const> = image_fixture.BASELINE
local PROGRESSIVE <const> = image_fixture.PROGRESSIVE
local GREY <const> = image_fixture.GREY
local CMYK <const> = image_fixture.CMYK
-- The first bytes of a GIF and of the three kinds of WebP, of the same
-- gradient.
local GIF <const> = assert(Codec.unbase64("R0lGODdhEQAJAIEAAA=="))
local WEBP_LOSSY <const> = assert(Codec.unbase64("UklGRk4AAABXRUJQVlA4IEIAAAAwAwCdASoRAAkAP3Ggxli0q6ejsA=="))
local WEBP_LOSSLESS <const> = assert(Codec.unbase64("UklGRioAAABXRUJQVlA4TB4AAAAvEAACALmM6H/sIqL/ASEBYYj/Vw=="))
local WEBP_ALPHA <const> = assert(Codec.unbase64("UklGRpwAAABXRUJQVlA4WAoAAAAQAAAAEAAACAAAQUxQSDYAAAABuQ=="))

local PNG_MAGIC <const> = image_fixture.PNG_MAGIC
local chunk = image_fixture.chunk

--- What a hand-made PNG is of.
local record Made
  width: integer
  height: integer
  depth: integer
  --- 0 grey, 2 RGB, 3 palette, 4 grey and alpha, 6 RGBA.
  colour: integer
  --- The rows, each after its filter's byte.
  rows: string
  --- Chunks between the header and the data.
  before?: string
end

local function png(made: Made): string
  local header = string.pack(">I4I4BBBBB", made.width, made.height, made.depth, made.colour, 0, 0, 0)
  return PNG_MAGIC .. chunk("IHDR", header) .. (made.before or "") ..
    chunk("IDAT", assert(Compress.encode("zlib", made.rows))) .. chunk("IEND", "")
end

--- `image`'s pixel at column `x` and row `y`, from 0, as four numbers.
local function pixel(image: Image.Pixels, x: integer, y: integer): {integer}
  local at = (y * image.width + x) * 4 + 1
  return { image.rgba:byte(at, at + 3) }
end

local function decoded(bytes: string, opts?: Image.DecodeOptions): Image.Pixels
  local image = assert(Image.decode(bytes, opts))
  assert(#image.rgba == image.width * image.height * 4)
  return image
end

local function test_a_png_of_each_colour_type_is_read_as_rgba()
  local record Case
    name: string
    made: Made
    rgba: string
  end
  local palette = chunk("PLTE", "\1\2\3\4\5\6\7\8\9")
  local cases: {Case} = {
    { name = "grey, 1 bit", made = { width = 3, height = 2, depth = 1, colour = 0, rows = "\0\160\0\64" },
      rgba = "\255\255\255\255\0\0\0\255\255\255\255\255" .. "\0\0\0\255\255\255\255\255\0\0\0\255" },
    { name = "grey, 8 bits", made = { width = 2, height = 1, depth = 8, colour = 0, rows = "\0\7\200" },
      rgba = "\7\7\7\255\200\200\200\255" },
    { name = "grey, 16 bits", made = { width = 1, height = 1, depth = 16, colour = 0, rows = "\0\18\52" },
      rgba = "\18\18\18\255" },
    { name = "RGB", made = { width = 2, height = 1, depth = 8, colour = 2, rows = "\0\1\2\3\4\5\6" },
      rgba = "\1\2\3\255\4\5\6\255" },
    { name = "RGB, one colour transparent",
      made = { width = 2, height = 1, depth = 8, colour = 2, rows = "\0\1\2\3\4\5\6", before = chunk("tRNS", "\0\1\0\2\0\3") },
      rgba = "\0\0\0\0\4\5\6\255" },
    { name = "palette with alpha",
      made = { width = 3, height = 1, depth = 2, colour = 3, rows = "\0\24", before = palette .. chunk("tRNS", "\255\128") },
      rgba = "\1\2\3\255\4\5\6\128\7\8\9\255" },
    { name = "grey and alpha", made = { width = 1, height = 1, depth = 8, colour = 4, rows = "\0\9\40" },
      rgba = "\9\9\9\40" },
    { name = "RGBA", made = { width = 1, height = 1, depth = 8, colour = 6, rows = "\0\1\2\3\4" },
      rgba = "\1\2\3\4" },
    { name = "RGBA, 16 bits", made = { width = 1, height = 1, depth = 16, colour = 6, rows = "\0\1\0\2\0\3\0\4\0" },
      rgba = "\1\2\3\4" },
    -- Each filter once: none, the byte to the left, the one above, the
    -- mean of both and Paeth's choice, over a column of five grey pixels.
    { name = "every filter",
      made = { width = 2, height = 5, depth = 8, colour = 0, rows = "\0\10\20\1\5\5\2\1\1\3\4\4\4\2\2" },
      rgba = ("\10\20\5\10\6\11\7\13\9\15"):gsub(".", "%0%0%0\255") },
  }
  for _, case in ipairs(cases) do
    local image = decoded(png(case.made))
    assert(image.width == case.made.width and image.height == case.made.height, case.name)
    assert(image.rgba == case.rgba, case.name .. ": " .. Codec.hex(image.rgba))
  end
end

local function test_the_first_frame_of_an_animated_png_is_read()
  -- A still image outside of the animation, and one frame, 1 by 1 at the
  -- lower right of 2 by 2.
  local control = string.pack(">I4I4I4I4I4I2I2BB", 0, 1, 1, 1, 1, 1, 1, 0, 0)
  local bytes = PNG_MAGIC .. chunk("IHDR", string.pack(">I4I4BBBBB", 2, 2, 8, 0, 0, 0, 0)) ..
    chunk("acTL", string.pack(">I4I4", 1, 0)) ..
    chunk("IDAT", assert(Compress.encode("zlib", "\0\7\7\0\7\7"))) .. chunk("fcTL", control) ..
    chunk("fdAT", string.pack(">I4", 1) .. assert(Compress.encode("zlib", "\0\9"))) .. chunk("IEND", "")
  assert(decoded(bytes).rgba == string.rep("\0", 12) .. "\9\9\9\255")
end

local function test_a_jpeg_is_read_as_rgba()
  for name, bytes in pairs({ baseline = BASELINE, progressive = PROGRESSIVE }) do
    local image = decoded(bytes)
    assert(image.width == 17 and image.height == 9, name)
    for y = 0, 8 do
      for x = 0, 16 do
        local got = pixel(image, x, y)
        local want: {integer} = { 15 * x, 28 * y, 10 * (x + y), 255 }
        for i, value in ipairs(want) do
          local difference = math.abs(value - assert(got[i]))
          assert(difference <= 40, ("%s: channel %d of (%d, %d) is %d off"):format(name, i, x, y, difference))
        end
        assert(got[4] == 255, name)
      end
    end
  end
  local grey = decoded(GREY)
  local one = pixel(grey, 8, 4)
  assert(one[1] == one[2] and one[2] == one[3] and one[4] == 255)
  assert(decoded(CMYK).width == 17)
end

--- The pixels are a block of the C heap that Lua is given: while a program
--- holds them, the collector leaves them. core/allocation_test.tl counts
--- the blocks of those it no longer holds.
local function test_pixels_that_are_held_outlive_a_collection()
  local held = decoded(BASELINE).rgba
  local copy = held:sub(1, 300) .. held:sub(301)
  for _ = 1, 20 do
    local _ = decoded(BASELINE)
    collectgarbage()
  end
  assert(held == copy)
end

local function test_info_reads_each_format_from_its_header()
  local record Case
    bytes: string
    format: Image.Format
  end
  local cases: {Case} = {
    { bytes = png({ width = 17, height = 9, depth = 8, colour = 0, rows = "" }):sub(1, 24), format = "png" },
    { bytes = BASELINE, format = "jpeg" }, { bytes = PROGRESSIVE, format = "jpeg" }, { bytes = CMYK, format = "jpeg" },
    { bytes = GIF, format = "gif" }, { bytes = WEBP_LOSSY, format = "webp" }, { bytes = WEBP_LOSSLESS, format = "webp" },
    { bytes = WEBP_ALPHA, format = "webp" },
  }
  for i, case in ipairs(cases) do
    local info = assert(Image.info(case.bytes))
    assert(info.format == case.format and info.width == 17 and info.height == 9,
      ("%d: %s %dx%d"):format(i, info.format, info.width, info.height))
    -- Any part of a header is refused or gives the size.
    for n = 0, #case.bytes do
      local part, err = Image.info(case.bytes:sub(1, n))
      assert((part ~= nil and part.width == 17 and part.height == 9) or (part == nil and tostring(err):find("^image: ") ~= nil))
    end
  end
end

local function test_info_walks_past_a_jpegs_metadata()
  -- A 60,000-byte APP1 segment and fill bytes before the frame's header,
  -- as a camera's thumbnail and some writers put there.
  local before = "\255\225" .. string.pack(">I2", 60000) .. string.rep("\255", 59998)
  local info = assert(Image.info(BASELINE:sub(1, 2) .. before .. "\255\255" .. BASELINE:sub(3)))
  assert(info.width == 17 and info.height == 9)
  -- Stray bytes between two segments are passed over, as the decoder does.
  local stray = BASELINE:sub(1, 20) .. "\0\7" .. BASELINE:sub(21)
  assert(assert(Image.info(stray)).width == 17 and decoded(stray).width == 17)
  -- The end comes before any frame.
  local _, err = Image.info("\255\216\255\225\0\0\0\0\255\217")
  assert(tostring(err) == "image: the jpeg header is cut short or names no size", tostring(err))
end

--- `BASELINE` with an APP1 segment of `data` before the rest.
local function with_app1(data: string): string
  return BASELINE:sub(1, 2) .. "\255\225" .. string.pack(">I2", #data + 2) .. data .. BASELINE:sub(3)
end

--- EXIF in the byte order `order`, whose first directory, 4 bytes past the header, holds another entry and then `tag` as
--- `kind`, `count` and `value`.
local function exif(order: "<" | ">", value: integer, tag?: integer, kind?: integer, count?: integer): string
  local magic = if order == "<" then "II\42\0" else "MM\0\42" end
  return "Exif\0\0" .. magic .. string.pack(order .. "I4", 12) .. "\0\0\0\0" .. string.pack(order .. "I2", 2) ..
    string.pack(order .. "I2I2I4I4", 0x10f, 2, 4, 0) ..
    string.pack(order .. "I2I2I4I2I2", tag or 0x112, kind or 3, count or 1, value, 0) .. string.pack(order .. "I4", 0)
end

local function test_info_gives_the_orientation_a_jpegs_exif_names()
  local orders: {"<" | ">"} = { "<", ">" }
  for _, order in ipairs(orders) do
    for value = 1, 8 do
      local info = assert(Image.info(with_app1(exif(order, value))))
      assert(info.orientation == value and info.width == 17 and info.height == 9, tostring(info.orientation))
    end
    -- The pixels stay as stored.
    local turned = decoded(with_app1(exif(order, 6)))
    assert(turned.width == 17 and turned.rgba == decoded(BASELINE).rgba)
    for _, other in ipairs({ exif(order, 0), exif(order, 9), exif(order, 6, 0x113), exif(order, 6, 0x112, 4),
        exif(order, 6, 0x112, 3, 2) }) do
      assert(assert(Image.info(with_app1(other))).orientation == nil)
    end
    -- Cut anywhere before the entry's end, it names none.
    local whole = exif(order, 6)
    for n = 0, #whole - 5 do
      local named = assert(Image.info(with_app1(whole:sub(1, n)))).orientation
      assert(named == nil, ("%d bytes: %s"):format(n, tostring(named)))
    end
  end
  -- An APP1 of XMP comes before or after it.
  local xmp = "http://ns.adobe.com/xap/1.0/\0<x/>"
  local turned = exif(">", 6)
  for _, pair in ipairs({ { xmp, turned }, { turned, xmp } }) do
    local first, second = with_app1(assert(pair[1])), with_app1(assert(pair[2]))
    assert(assert(Image.info(first:sub(1, 6 + #assert(pair[1])) .. second:sub(3))).orientation == 6)
  end
  -- A directory past the end, and the largest offset.
  for _, at in ipairs({ 200, 0xffffffff }) do
    assert(assert(Image.info(with_app1("Exif\0\0II\42\0" .. string.pack("<I4", at)))).orientation == nil)
  end
  assert(assert(Image.info(BASELINE)).orientation == nil)
end

local function refusal(bytes: string, opts?: Image.DecodeOptions): string
  local image, err = Image.decode(bytes, opts)
  assert(image == nil)
  return tostring(err)
end

local function test_other_formats_are_refused_by_name()
  assert(refusal(GIF) == "image: cosmic reads the size of a gif and not its pixels; it decodes png and jpeg")
  assert(refusal(WEBP_LOSSY) == "image: cosmic reads the size of a webp and not its pixels; it decodes png and jpeg")
  assert(refusal("") == "image: not a PNG or JPEG image")
  assert(refusal("<svg/>") == "image: not a PNG or JPEG image")
  local info, err = Image.info("<svg/>")
  assert(info == nil and tostring(err) == "image: not a PNG, JPEG, GIF or WebP image")
end

local function test_a_size_over_the_limit_is_refused_before_memory_is_taken()
  -- 2^31 - 1 by 2^31 - 1 pixels would be 2^64 bytes, nearly.
  local bomb = png({ width = 0x7fffffff, height = 0x7fffffff, depth = 1, colour = 0, rows = "" })
  local text = refusal(bomb, { max_pixels = math.maxinteger })
  assert(text:find("^image: ") ~= nil, text)
  local wide = png({ width = 100000, height = 100000, depth = 8, colour = 6, rows = "" })
  assert(refusal(wide) == "image: 100000 x 100000 is over the limit of 67108864 pixels", refusal(wide))
  assert(refusal(BASELINE, { max_pixels = 152 }) == "image: 17 x 9 is over the limit of 152 pixels")
  assert(decoded(BASELINE, { max_pixels = 153 }).height == 9)
  assert(Test.raises(function() local _, _ = Image.decode(BASELINE, { max_pixels = 0 }) end))
end

local function test_a_damaged_image_is_refused()
  local whole = png({ width = 2, height = 1, depth = 8, colour = 0, rows = "\0\7\200" })
  for n = 8, #whole - 13 do
    local text = refusal(whole:sub(1, n))
    assert(text == "image: truncated PNG", ("%d bytes: %s"):format(n, text))
  end
  -- What comes after the last pixel is not read.
  assert(decoded(whole:sub(1, #whole - 12)).rgba == decoded(whole).rgba)
  -- One bit of the header, which its checksum catches.
  local bent = whole:sub(1, 19) .. "\3" .. whole:sub(21)
  assert(refusal(bent) == "image: corrupt PNG (bad checksum)", refusal(bent))
  -- Fewer rows than the header names.
  local short = png({ width = 2, height = 2, depth = 8, colour = 0, rows = "\0\7\200" })
  assert(refusal(short):find("^image: corrupt PNG %(") ~= nil, refusal(short))
  for n = 3, #BASELINE - 3 do
    assert(refusal(BASELINE:sub(1, n)) == "image: truncated JPEG", tostring(n) .. refusal(BASELINE:sub(1, n)))
  end
end

local function test_a_written_png_reads_back_the_same()
  local seed = 11
  local function noise(n: integer): string
    local out: mut {string} = {}
    for _ = 1, n do
      seed = (seed * 1103515245 + 12345) & 0x7fffffff
      out[#out + 1] = string.char((seed >> 16) & 255)
    end
    return table.concat(out)
  end
  local sizes: {{integer}} = { { 1, 1 }, { 1, 7 }, { 7, 1 }, { 33, 20 } }
  for _, size in ipairs(sizes) do
    local width, height = assert(size[1]), assert(size[2])
    local mixed = { width = width, height = height, rgba = noise(width * height * 4) }
    local opaque = { width = width, height = height, rgba = (mixed.rgba:gsub("(...).", "%1\255")) }
    for colour, image in pairs({ [6] = mixed, [2] = opaque }) do
      for _, level in ipairs({ 0, 6, 9 }) do
        local bytes = assert(Image.encode(image, { level = level }))
        -- A picture with no transparency is written without an alpha.
        assert(bytes:byte(26) == colour)
        local back = decoded(bytes)
        assert(back.width == width and back.height == height and back.rgba == image.rgba)
      end
    end
  end
end

local function test_each_filter_is_picked_where_it_is_smallest()
  -- The filters' numbers begin the rows of the data.
  local function filters(width: integer, height: integer, rgba: string): string
    local bytes = assert(Image.encode({ width = width, height = height, rgba = rgba }))
    local length = string.unpack(">I4", bytes, 34)
    local rows = assert(Compress.decode("zlib", bytes:sub(42, 41 + length)))
    local out: mut {string} = {}
    for y = 0, height - 1 do
      out[#out + 1] = tostring(rows:byte(1 + y * (1 + width * 3)))
    end
    return table.concat(out)
  end
  local black = string.rep("\0\0\0\255", 4)
  local ramp = "\10\20\30\255\20\40\60\255\30\60\90\255\40\80\120\255"
  assert(filters(4, 1, black) == "0")
  assert(filters(4, 2, ramp .. ramp) == "12")
  -- Halfway between the row above and the pixel to the left; then each
  -- pixel the one to its left plus the one above less the one between.
  assert(filters(2, 2, "\40\40\40\255\80\80\80\255" .. "\20\20\20\255\50\50\50\255"):sub(2) == "3")
  assert(filters(3, 2, "\10\10\10\255\90\90\90\255\90\90\90\255" .. "\100\100\100\255\100\100\100\255\90\90\90\255"):sub(2) ~= "0")
end

local function test_pixels_that_are_not_an_image_raise()
  assert(Test.raises(function() local _, _ = Image.encode({ width = 0, height = 1, rgba = "" }) end))
  assert(Test.raises(function() local _, _ = Image.encode({ width = 1, height = -1, rgba = "" }) end))
  assert(Test.raises(function()
    local _, _ = Image.encode({ width = 2, height = 1, rgba = "\0\0\0\0" })
  end))
  assert(Test.raises(function()
    local _, _ = Image.encode({ width = 1, height = 1, rgba = "\0\0\0\0\0" })
  end))
  local dot = { width = 1, height = 1, rgba = "\0\0\0\0" }
  assert(Test.raises(function() local _, _ = Image.encode(dot, { level = 11 }) end, "image: level must be 0 to 10"))
  -- Sides whose product wraps to nothing.
  assert(Test.raises(function()
    local _, _ = Image.encode({ width = 1 << 32, height = 1 << 32, rgba = "" })
  end))
end

--- Benches. A picture of 1024 by 1024 whose rows are all alike but for
--- noise, as a PNG.
local function megapixel(): string
  local rows: mut {string} = {}
  local seed = 7
  for y = 1, 1024 do
    local row: mut {string} = {}
    for x = 1, 1024 do
      seed = (seed * 1103515245 + 12345) & 0x7fffffff
      row[#row + 1] = string.char((x - 1) // 4, (y - 1) // 4, seed >> 28)
    end
    rows[#rows + 1] = "\0" .. table.concat(row)
  end
  return png({ width = 1024, height = 1024, depth = 8, colour = 2, rows = table.concat(rows) })
end

local function bench_decode_png_1_megapixel(b: Bench.B)
  local bytes = megapixel()
  b.bytes = 1024 * 1024 * 4
  b.reset()
  for _ = 1, b.n do
    local _ = Image.decode(bytes)!
  end
end

local function bench_encode_png_1_megapixel(b: Bench.B)
  local image = decoded(megapixel())
  b.bytes = #image.rgba
  b.reset()
  for _ = 1, b.n do
    local _ = Image.encode(image)!
  end
end
