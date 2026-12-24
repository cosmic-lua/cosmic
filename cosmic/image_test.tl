local Bench = require("cosmic.bench")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Hash = require("cosmic.hash")
local Image = require("cosmic.image")
local Test = require("cosmic.test")
local image_fixture = require("internal.build.image_fixture")
local raw_image = require("internal.cosmic.image")

local BASELINE <const> = image_fixture.BASELINE
local PROGRESSIVE <const> = image_fixture.PROGRESSIVE
local GREY <const> = image_fixture.GREY
local CMYK <const> = image_fixture.CMYK
local WEBP_LOSSY <const> = image_fixture.WEBP_LOSSY
local WEBP_LOSSLESS <const> = image_fixture.WEBP_LOSSLESS
local WEBP_LOSSY_ALPHA <const> = image_fixture.WEBP_LOSSY_ALPHA
local WEBP_LOSSLESS_ALPHA <const> = image_fixture.WEBP_LOSSLESS_ALPHA
local gif_header, gif_frame = image_fixture.gif_header, image_fixture.gif_frame
local webp, vp8x, anmf = image_fixture.webp, image_fixture.vp8x, image_fixture.anmf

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
    { bytes = gif_header(17, 9), format = "gif" }, { bytes = WEBP_LOSSY, format = "webp" }, { bytes = WEBP_LOSSLESS, format = "webp" },
    { bytes = WEBP_LOSSY_ALPHA, format = "webp" }, { bytes = WEBP_LOSSLESS_ALPHA, format = "webp" },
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
local function exif(order: string, value: integer, tag?: integer, kind?: integer, count?: integer): string
  local magic = if order == "<" then "II\42\0" else "MM\0\42" end
  return "Exif\0\0" .. magic .. string.pack(order .. "I4", 12) .. "\0\0\0\0" .. string.pack(order .. "I2", 2) ..
    string.pack(order .. "I2I2I4I4", 0x10f, 2, 4, 0) ..
    string.pack(order .. "I2I2I4I2I2", tag or 0x112, kind or 3, count or 1, value, 0) .. string.pack(order .. "I4", 0)
end

--- Where the pixel at column `x` and row `y` of 17 by 9 stored ones is
--- shown, by each of EXIF's orientations.
local PLACES <const>: {function(x: integer, y: integer): integer, integer} = {
  function(x: integer, y: integer): integer, integer return x, y end,
  function(x: integer, y: integer): integer, integer return 16 - x, y end,
  function(x: integer, y: integer): integer, integer return 16 - x, 8 - y end,
  function(x: integer, y: integer): integer, integer return x, 8 - y end,
  function(x: integer, y: integer): integer, integer return y, x end,
  function(x: integer, y: integer): integer, integer return 8 - y, x end,
  function(x: integer, y: integer): integer, integer return 8 - y, 16 - x end,
  function(x: integer, y: integer): integer, integer return y, 16 - x end,
}

local function test_a_jpeg_is_turned_as_its_exif_names()
  local stored = decoded(BASELINE)
  for _, order in ipairs({ "<", ">" }) do
    for value, place in ipairs(PLACES) do
      local bytes = with_app1(exif(order, value))
      local shown = decoded(bytes)
      local info = assert(Image.info(bytes))
      local wide, high = if value < 5 then 17 else 9 end, if value < 5 then 9 else 17 end
      assert(info.width == wide and info.height == high and shown.width == wide and shown.height == high, tostring(value))
      for y = 0, 8 do
        for x = 0, 16 do
          local to_x, to_y = place(x, y)
          local from, to = (y * 17 + x) * 4 + 1, (to_y * wide + to_x) * 4 + 1
          assert(shown.rgba:sub(to, to + 3) == stored.rgba:sub(from, from + 3), ("%d: (%d, %d)"):format(value, x, y))
        end
      end
      local frames <close> = assert(Image.frames(bytes))
      assert(frames.width == wide and frames.height == high)
      local frame = frames:next()
      assert(frame ~= nil and frame ~= false and frame.image.width == wide and frame.image.rgba == shown.rgba)
    end
  end
end

local function test_a_turn_goes_over_every_square()
  -- 70 by 40, each pixel its own number, there and back.
  local cells: mut {string} = {}
  for n = 1, 70 * 40 do
    cells[n] = string.pack("<I4", n)
  end
  local rgba = table.concat(cells)
  local back: {integer} = { 1, 2, 3, 4, 5, 8, 7, 6 }
  for value, other in ipairs(back) do
    local turned = assert(raw_image.turn(rgba, 70, 40, value))
    assert((turned == rgba) == (value == 1))
    local wide, high = if value < 5 then 70 else 40 end, if value < 5 then 40 else 70 end
    assert(raw_image.turn(turned, wide, high, other) == rgba, tostring(value))
  end
  assert(Test.raises(function() local _, _ = raw_image.turn(rgba, 70, 40, 9) end))
  assert(Test.raises(function() local _, _ = raw_image.turn(rgba, 70, 41, 1) end))
end

local function test_exif_that_names_no_turn_leaves_a_jpeg_as_it_is()
  local stored = decoded(BASELINE).rgba
  local function assert_as_stored(data: string)
    local bytes = with_app1(data)
    assert(assert(Image.info(bytes)).width == 17 and decoded(bytes).rgba == stored, Codec.hex(data))
  end
  for _, order in ipairs({ "<", ">" }) do
    for _, other in ipairs({ exif(order, 0), exif(order, 9), exif(order, 6, 0x113), exif(order, 6, 0x112, 4),
        exif(order, 6, 0x112, 3, 2) }) do
      assert_as_stored(other)
    end
    -- Cut anywhere before the entry's end, it names none.
    local whole = exif(order, 6)
    for n = 0, #whole - 5 do
      assert_as_stored(whole:sub(1, n))
    end
  end
  -- A directory past the end, and the largest offset.
  for _, at in ipairs({ 200, 0xffffffff }) do
    assert_as_stored("Exif\0\0II\42\0" .. string.pack("<I4", at))
  end
  -- An APP1 of XMP comes before or after it.
  local xmp = "http://ns.adobe.com/xap/1.0/\0<x/>"
  local turned = exif(">", 6)
  for _, pair in ipairs({ { xmp, turned }, { turned, xmp } }) do
    local first, second = with_app1(assert(pair[1])), with_app1(assert(pair[2]))
    assert(assert(Image.info(first:sub(1, 6 + #assert(pair[1])) .. second:sub(3))).width == 9)
  end
end

local function refusal(bytes: string, opts?: Image.DecodeOptions): string
  local image, err = Image.decode(bytes, opts)
  assert(image == nil)
  return tostring(err)
end

local function test_other_formats_are_refused()
  assert(refusal("") == "image: not a PNG, JPEG, GIF or WebP image")
  assert(refusal("<svg/>") == "image: not a PNG, JPEG, GIF or WebP image")
  local info, err = Image.info("<svg/>")
  assert(info == nil and tostring(err) == "image: not a PNG, JPEG, GIF or WebP image")
end

--- The palette's colour `n` of [`image_fixture.gif_header`], as a pixel.
local function gif_colour(n: integer): string
  return string.char(n, 2 * n, 255 - n, 255)
end

local function test_a_gif_is_read_as_rgba()
  local bytes = gif_header(3, 2) .. gif_frame(0, 0, 3, 2, "\0\1\2\125\126\127", 2) .. ";"
  local image = decoded(bytes)
  assert(image.width == 3 and image.height == 2)
  assert(image.rgba == gif_colour(0) .. gif_colour(1) .. "\0\0\0\0" .. gif_colour(125) .. gif_colour(126) .. gif_colour(127),
    Codec.hex(image.rgba))
  -- Rows 0, 8, then 4, then 2 and 6, then the odd ones.
  local rows = decoded(gif_header(1, 9) .. gif_frame(0, 0, 1, 9, "\0\8\4\2\6\1\3\5\7", nil, true) .. ";").rgba
  for y = 0, 8 do
    assert(rows:sub(y * 4 + 1, y * 4 + 4) == gif_colour(y), tostring(y))
  end
  -- More pixels than the frame has room for are passed over.
  assert(decoded(gif_header(1, 1) .. gif_frame(0, 0, 1, 1, "\7\8\9") .. ";").rgba == gif_colour(7))
end

local function test_the_first_frame_of_a_gif_lies_on_its_canvas()
  local second = gif_frame(0, 0, 3, 2, "\9\9\9\9\9\9")
  local image = decoded(gif_header(3, 2) .. gif_frame(1, 1, 1, 1, "\5") .. second .. ";")
  assert(image.rgba == string.rep("\0", 16) .. gif_colour(5) .. "\0\0\0\0")
  -- A frame that reaches out of the canvas is cut to it.
  local cut = decoded(gif_header(2, 1) .. gif_frame(1, 0, 2, 2, "\5\6\7\8") .. ";")
  assert(cut.width == 2 and cut.height == 1 and cut.rgba == "\0\0\0\0" .. gif_colour(5))
end

local function test_a_gif_with_no_whole_frame_is_refused()
  local whole = gif_header(2, 2) .. gif_frame(0, 0, 2, 2, "\1\2\3\4") .. ";"
  -- What comes after the last pixel's code is not read.
  for n = 6, #whole - 6 do
    assert(refusal(whole:sub(1, n)) == "image: truncated GIF", ("%d bytes: %s"):format(n, refusal(whole:sub(1, n))))
  end
  assert(refusal(gif_header(2, 2) .. ";") == "image: corrupt GIF (end of data)")
  assert(refusal(gif_header(2, 2) .. gif_frame(0, 0, 2, 2, "\1\2\3") .. ";") == "image: corrupt GIF (not enough data)")
  assert(refusal(gif_header(0, 2) .. gif_frame(0, 0, 2, 2, "\1\2\3\4") .. ";") == "image: the GIF has no pixels")
end

--- Holds each pixel of `image` to the gradient of `image_fixture`, no
--- channel more than `off` from it, and its alpha to the fixtures' one, or
--- to 255 where `alpha` is false.
local function assert_gradient(image: Image.Pixels, off: integer, alpha: boolean)
  assert(image.width == 17 and image.height == 9)
  for y = 0, 8 do
    for x = 0, 16 do
      local got = pixel(image, x, y)
      local want: {integer} = { 15 * x, 28 * y, 10 * (x + y) }
      local see = if not alpha then 255 elseif (x + y) % 3 == 0 then 0 else 255 - 20 * y end
      assert(got[4] == see, ("alpha of (%d, %d): %d"):format(x, y, assert(got[4])))
      -- What a lossy encoder leaves under a pixel no one sees is its own.
      if see > 0 or off == 0 then
        for i, value in ipairs(want) do
          local difference = math.abs(value - assert(got[i]))
          assert(difference <= off, ("channel %d of (%d, %d) is %d off"):format(i, x, y, difference))
        end
      end
    end
  end
end

local function test_a_webp_is_read_as_rgba()
  assert_gradient(decoded(WEBP_LOSSY), 40, false)
  assert_gradient(decoded(WEBP_LOSSLESS), 0, false)
  assert_gradient(decoded(WEBP_LOSSY_ALPHA), 40, true)
  assert_gradient(decoded(WEBP_LOSSLESS_ALPHA), 0, true)
end

--- The hashes are of what libwebp 1.6.0 gives.
local function test_a_lossy_webp_is_read_bit_for_bit()
  local whole = Codec.hex(Hash.sha256(decoded(image_fixture.WEBP_SEGMENTS).rgba))
  assert(whole == "a5162e0e54e61bfdc494eb73c2a1e5bf0747dc4d4a5331c7f15bdcfa6e7ebba5", whole)
  whole = Codec.hex(Hash.sha256(decoded(image_fixture.WEBP_STEPS).rgba))
  assert(whole == "ac46ade78cef78fa522658e46a3ba812d612380a681d4fca3fac0e2ef0a19094", whole)
end

local function test_the_first_frame_of_an_animated_webp_lies_on_its_canvas()
  local lossless, lossy_alpha = WEBP_LOSSLESS:sub(13), WEBP_LOSSY_ALPHA:sub(31)
  local control = image_fixture.riff("ANIM", "\9\9\9\9\0\0")
  local second = anmf(0, 0, 17, 9, WEBP_LOSSY:sub(13))
  -- A chunk no one knows, of an odd length, is passed over.
  local unknown = image_fixture.riff("what", "\1\2\3")
  local full = decoded(webp(vp8x(2, 17, 9) .. control .. unknown .. anmf(0, 0, 17, 9, unknown .. lossless) .. second))
  assert_gradient(full, 0, false)
  for _, case in ipairs({ { lossless, WEBP_LOSSLESS }, { lossy_alpha, WEBP_LOSSY_ALPHA } }) do
    local alone = decoded(assert(case[2])).rgba
    local image = decoded(webp(vp8x(0x12, 21, 14) .. control .. anmf(2, 4, 17, 9, assert(case[1])) .. second))
    assert(image.width == 21 and image.height == 14)
    for y = 0, 13 do
      local row = image.rgba:sub(y * 84 + 1, (y + 1) * 84)
      local inside = y >= 4 and y < 13
      local want = if inside then "\0\0\0\0\0\0\0\0" .. alone:sub((y - 4) * 68 + 1, (y - 3) * 68) .. "\0\0\0\0\0\0\0\0" else string.rep("\0", 84) end
      assert(row == want, tostring(y))
    end
  end
end

local function test_a_webp_that_makes_no_sense_is_refused()
  local lossless = WEBP_LOSSLESS:sub(13)
  local outside = webp(vp8x(2, 17, 9) .. anmf(2, 0, 17, 9, lossless))
  assert(refusal(outside) == "image: corrupt WebP (a frame outside of its canvas)", refusal(outside))
  local other = "image: corrupt WebP (a frame of another size than its header names)"
  for _, width in ipairs({ 16, 18 }) do
    assert(refusal(webp(vp8x(0, width, 9) .. lossless)) == other)
  end
  assert(refusal(webp(vp8x(2, 17, 9) .. anmf(0, 0, 16, 9, lossless))) == other)
  local empty = webp(vp8x(2, 17, 9) .. anmf(0, 0, 17, 9, "") .. anmf(0, 0, 17, 9, lossless))
  assert(refusal(empty) == "image: corrupt WebP (a frame that holds no image)")
  -- Nor does a frame take the image or the alpha that stands beside it.
  assert(refusal(webp(vp8x(2, 17, 9) .. anmf(0, 0, 17, 9, "") .. lossless)) == "image: corrupt WebP (a frame that holds no image)")
  local over = webp(vp8x(2, 17, 9) .. anmf(0, 0, 17, 9, lossless:sub(1, 8)) .. lossless:sub(9))
  assert(refusal(over) == "image: truncated WebP")
  local alpha = image_fixture.riff("ALPH", "\0" .. string.rep("\7", 153))
  local lossy = WEBP_LOSSY:sub(13)
  assert_gradient(decoded(webp(vp8x(2, 17, 9) .. alpha .. anmf(0, 0, 17, 9, lossy))), 40, false)
  assert(decoded(webp(vp8x(16, 17, 9) .. alpha .. lossy)).rgba:byte(4) == 7)
  -- An alpha that is not compressed takes a byte a pixel, and one for its header.
  local short = webp(vp8x(16, 17, 9) .. image_fixture.riff("ALPH", "\0" .. string.rep("\7", 152)) .. lossy)
  assert(refusal(short) == "image: truncated WebP")
  assert(refusal(webp(image_fixture.riff("what", string.rep("\1", 40)))) == "image: the webp header is cut short or names no size")
  -- The canvas is held to the limit, not only the frame on it.
  local wide = webp(vp8x(2, 1 << 24, 1 << 24) .. anmf(0, 0, 17, 9, lossless))
  assert(refusal(wide) == "image: 16777216 x 16777216 is over the limit of 67108864 pixels", refusal(wide))
  assert(refusal(WEBP_LOSSY, { max_pixels = 152 }) == "image: 17 x 9 is over the limit of 152 pixels")
  for _, whole in ipairs({ WEBP_LOSSY, WEBP_LOSSLESS, WEBP_LOSSY_ALPHA, outside }) do
    -- The last chunk may lack its byte of padding.
    for n = 12, 29 do
      local text = refusal(whole:sub(1, n))
      assert(text == "image: truncated WebP" or text == "image: the webp header is cut short or names no size", text)
    end
    for n = 30, #whole - 2 do
      assert(refusal(whole:sub(1, n)) == "image: truncated WebP", ("%d bytes: %s"):format(n, refusal(whole:sub(1, n))))
    end
  end
end

--- What [`Image.frames`] gives, all of it.
local record Shown
  --- The canvas after each frame, and how long each is shown.
  rgba: {string}
  times: {integer}
  --- Why there is no more, or "" at the end.
  why: string
end

local function frames_of(bytes: string): Shown
  local frames <close> = assert(Image.frames(bytes))
  local shown: mut {string} = {}
  local times: mut {integer} = {}
  while true do
    local frame, why = frames:next()
    if frame == nil then
      local again, same = frames:next()
      assert(again == nil and tostring(same) == tostring(why))
      return { rgba = shown, times = times, why = tostring(why) }
    end
    if frame == false then
      assert(frames:next() == false)
      return { rgba = shown, times = times, why = "" }
    end
    assert(frame.image.width == frames.width and frame.image.height == frames.height)
    shown[#shown + 1] = frame.image.rgba
    times[#times + 1] = frame.duration_ns
  end
end

--- Holds `bytes` to the frames `want`, each of `ms` milliseconds.
local function assert_frames(bytes: string, want: {string}, ms: integer)
  local shown = frames_of(bytes)
  assert(shown.why == "", shown.why)
  assert(#shown.rgba == #want, ("%d frames"):format(#shown.rgba))
  for i, rgba in ipairs(want) do
    assert(shown.rgba[i] == rgba, ("frame %d: %s"):format(i, Codec.hex(assert(shown.rgba[i]))))
    assert(shown.times[i] == ms * 1000000, tostring(shown.times[i]))
  end
end

local CLEAR <const> = "\0\0\0\0"

local function test_a_gifs_frames_are_drawn_one_over_the_other()
  local function row(colours: {integer}): string
    local out: mut {string} = {}
    for _, n in ipairs(colours) do
      out[#out + 1] = if n < 0 then CLEAR else gif_colour(n) end
    end
    return table.concat(out)
  end
  local bytes = gif_header(3, 1) .. gif_frame(0, 0, 3, 1, "\1\2\3") ..
    -- Kept; its clear pixel shows what is under it.
    gif_frame(0, 0, 2, 1, "\9\4", 9, false, 1) ..
    -- Taken off for what was there before it, twice over.
    gif_frame(1, 0, 2, 1, "\5\6", nil, false, 3) .. gif_frame(0, 0, 1, 1, "\7", nil, false, 3) ..
    -- Cleared, and only its own place.
    gif_frame(2, 0, 1, 1, "\8", nil, false, 2) .. gif_frame(0, 0, 1, 1, "\10")
  local want: {string} = {
    row({ 1, 2, 3 }), row({ 1, 4, 3 }), row({ 1, 5, 6 }), row({ 7, 4, 3 }), row({ 1, 4, 8 }), row({ 10, 4, -1 }),
  }
  assert_frames(bytes .. ";", want, 100)
  -- A place that is cleared or taken off is within rows and columns.
  local square = gif_header(4, 4) .. gif_frame(0, 0, 4, 4, string.rep("\1", 16)) ..
    gif_frame(1, 2, 2, 1, "\2\3", nil, false, 2) .. gif_frame(3, 3, 1, 1, "\4", nil, false, 3) .. gif_frame(0, 1, 1, 1, "\5")
  local ones, cleared = row({ 1, 1, 1, 1 }), row({ 1, -1, -1, 1 })
  assert_frames(square .. ";", {
    ones .. ones .. ones .. ones, ones .. ones .. row({ 1, 2, 3, 1 }) .. ones,
    ones .. ones .. cleared .. row({ 1, 1, 1, 4 }), ones .. row({ 5, 1, 1, 1 }) .. cleared .. ones,
  }, 100)
  -- With no end, the frames that are whole are given first.
  local shown = frames_of(bytes)
  assert(#shown.rgba == 6 and shown.why == "image: truncated GIF", shown.why)
  shown = frames_of(gif_header(3, 1) .. ";")
  assert(#shown.rgba == 0 and shown.why == "image: corrupt GIF (end of data)", shown.why)
end

--- A frame of [`animated_png`].
local record Drawn
  left: integer
  --- What is done after it: 0 it is kept, 1 cleared, 2 taken off.
  disposal: integer
  --- 0 where it takes the place of what is there, 1 where it is blended.
  blend: integer
  rgba: string
end

--- An animated PNG, 2 by 1, of `frames` after its still image `row`, which
--- is the first of them where it has a `still` control.
local function animated_png(row: string, still: boolean, frames: {Drawn}): string
  local parts: mut {string} = {
    PNG_MAGIC, chunk("IHDR", string.pack(">I4I4BBBBB", 2, 1, 8, 6, 0, 0, 0)), chunk("acTL", string.pack(">I4I4", 5, 0)),
  }
  local sequence = 0
  local function control(left: integer, width: integer, disposal: integer, blend: integer)
    local made = chunk("fcTL", string.pack(">I4I4I4I4I4I2I2BB", sequence, width, 1, left, 0, 1, 4, disposal, blend))
    parts[#parts + 1] = made
    sequence = sequence + 1
  end
  if still then control(0, 2, 0, 0) end
  local data = chunk("IDAT", assert(Compress.encode("zlib", "\0" .. row)))
  parts[#parts + 1] = data
  for _, frame in ipairs(frames) do
    control(frame.left, #frame.rgba // 4, frame.disposal, frame.blend)
    local more = chunk("fdAT", string.pack(">I4", sequence) .. assert(Compress.encode("zlib", "\0" .. frame.rgba)))
    parts[#parts + 1] = more
    sequence = sequence + 1
  end
  return table.concat(parts) .. chunk("IEND", "")
end

local function test_a_pngs_frames_are_drawn_one_over_the_other()
  local red, half, blue = "\255\0\0\255", "\0\0\255\128", "\0\0\255\255"
  local bytes = animated_png(red .. red, true, {
    { left = 0, disposal = 2, blend = 1, rgba = half },
    { left = 0, disposal = 1, blend = 0, rgba = half },
    { left = 1, disposal = 0, blend = 0, rgba = blue },
    { left = 0, disposal = 0, blend = 1, rgba = CLEAR .. CLEAR },
  })
  local shown = frames_of(bytes)
  local mixed = assert(shown.rgba[2]):sub(1, 4)
  assert(mixed == "\127\0\128\255", Codec.hex(mixed))
  assert_frames(bytes, { red .. red, mixed .. red, half .. red, CLEAR .. blue, CLEAR .. blue }, 250)
  -- A still image without a control is no frame.
  assert_frames(animated_png(red .. red, false, { { left = 1, disposal = 0, blend = 1, rgba = half } }), { CLEAR .. half }, 250)
end

local function test_a_webps_frames_are_drawn_one_over_the_other()
  local lossless, clear = WEBP_LOSSLESS:sub(13), WEBP_LOSSLESS_ALPHA:sub(31)
  local under, over = decoded(WEBP_LOSSLESS).rgba, decoded(WEBP_LOSSLESS_ALPHA).rgba
  local head = vp8x(0x12, 17, 9) .. image_fixture.riff("ANIM", "\9\9\9\9\0\0")
  -- The two are one gradient, so the clear one over the whole one changes
  -- no pixel by more than the rounding, and in its place it shows itself.
  local bytes = webp(head .. anmf(0, 0, 17, 9, lossless) .. anmf(0, 0, 17, 9, clear, 1) ..
      anmf(0, 0, 17, 9, clear, 2) .. image_fixture.riff("what", "\1\2\3") .. anmf(0, 0, 17, 9, lossless, 2))
  local shown = frames_of(bytes)
  assert(#shown.rgba == 4 and shown.why == "" and shown.times[4] == 100000000, shown.why)
  assert(shown.rgba[1] == under and shown.rgba[3] == over and shown.rgba[4] == under)
  assert_gradient({ width = 17, height = 9, rgba = assert(shown.rgba[2]) }, 1, false)
  -- Cleared before the next, whose clear pixels then show nothing.
  shown = frames_of(webp(head .. anmf(0, 0, 17, 9, lossless, 1) .. anmf(0, 0, 17, 9, clear)))
  assert_gradient({ width = 17, height = 9, rgba = assert(shown.rgba[2]) }, 255, true)
  -- A frame lies at its place on the canvas.
  shown = frames_of(webp(vp8x(2, 19, 9) .. anmf(2, 0, 17, 9, lossless)))
  assert(assert(shown.rgba[1]):sub(1, 76) == CLEAR .. CLEAR .. under:sub(1, 68))
  -- And only its place is cleared, in rows and columns.
  shown = frames_of(webp(vp8x(2, 21, 13) .. anmf(2, 4, 17, 9, lossless, 1) .. anmf(4, 0, 17, 9, lossless, 2)))
  local want: mut {string} = {}
  for y = 0, 12 do
    local on = y < 9
    want[#want + 1] = if on then string.rep(CLEAR, 4) .. under:sub(y * 68 + 1, y * 68 + 68) else string.rep(CLEAR, 21) end
  end
  assert(shown.rgba[2] == table.concat(want))
  -- What follows the end that the header names is no part of the image.
  shown = frames_of(bytes .. "ANMF\255\255\255\255")
  assert(#shown.rgba == 4 and shown.why == "", shown.why)
  -- Cut in the last frame, and between two.
  local last = 24 + #lossless
  for _, cut in ipairs({ 2, last - 8, last - 1, last }) do
    shown = frames_of(bytes:sub(1, #bytes - cut))
    assert(#shown.rgba == 3 and shown.why == "image: truncated WebP", ("%d: %s"):format(cut, shown.why))
  end
  shown = frames_of(webp(head .. anmf(0, 0, 17, 9, lossless) .. anmf(2, 0, 17, 9, lossless)))
  assert(#shown.rgba == 1 and shown.why == "image: corrupt WebP (a frame outside of its canvas)", shown.why)
end

local function test_a_still_image_is_one_frame()
  local made = png({ width = 2, height = 1, depth = 8, colour = 0, rows = "\0\7\200" })
  for _, bytes in ipairs({ made, BASELINE, WEBP_LOSSY, WEBP_LOSSY_ALPHA, WEBP_LOSSLESS_ALPHA }) do
    assert_frames(bytes, { decoded(bytes).rgba }, 0)
  end
end

local function test_frames_are_refused_as_an_image_is()
  local flat = WEBP_LOSSY:sub(1, 28) .. "\0\0" .. WEBP_LOSSY:sub(31)
  for _, case in ipairs({ "", "<svg/>", "GIF89a", WEBP_LOSSY:sub(1, 20), flat, gif_header(0, 2) .. ";" }) do
    local frames, why = Image.frames(case)
    assert(frames == nil and tostring(why) == refusal(case), tostring(why))
  end
  for _, bytes in ipairs({ BASELINE, WEBP_LOSSY }) do
    local frames, why = Image.frames(bytes, { max_pixels = 152 })
    assert(frames == nil and tostring(why) == "image: 17 x 9 is over the limit of 152 pixels", tostring(why))
  end
  assert(Test.raises(function() local _, _ = Image.frames(BASELINE, { max_pixels = 0 }) end))
end

local function test_closed_frames_give_no_more()
  for _, bytes in ipairs({ BASELINE, WEBP_LOSSY }) do
    local frames = assert(Image.frames(bytes))
    frames:__close()
    local frame, why = frames:next()
    assert(frame == nil and tostring(why) == "image: the frames are closed")
  end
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
      for _, level in ipairs({ 1, 6, 9 }) do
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

--- A picture of one colour.
local function plain(width: integer, height: integer, rgba: string): Image.Pixels
  return { width = width, height = height, rgba = string.rep(rgba, width * height) }
end

local function test_a_resized_picture_keeps_its_colours()
  for _, colour in ipairs({ "\0\0\0\255", "\255\255\255\255", "\7\128\200\255", "\200\3\99\5", "\0\0\0\0" }) do
    for _, size in ipairs({ { 1, 1 }, { 5, 3 }, { 13, 7 }, { 40, 1 }, { 2, 90 }, { 64, 64 } }) do
      local wide, high = assert(size[1]), assert(size[2])
      local made = assert(Image.resize(plain(13, 7, colour), wide, high))
      assert(made.width == wide and made.height == high and made.rgba == string.rep(colour, wide * high),
        ("%s at %d x %d"):format(Codec.hex(colour), wide, high))
    end
  end
  -- At its own size it is the same picture.
  local photo = decoded(BASELINE)
  assert(assert(Image.resize(photo, 17, 9)).rgba == photo.rgba)
end

--- One line of millions of pixels, either way: no sum loses the small part
--- each has. A line read once for each row made of it takes 20 s, which is
--- over a test's time.
local function test_a_long_line_resizes_to_its_colour()
  local long = 8000000
  for _, size in ipairs({ { long, 1 }, { 1, long } }) do
    local line = plain(assert(size[1]), assert(size[2]), "\255\20\30\255")
    for _, side in ipairs({ 1, 200 }) do
      local made = assert(Image.resize(line, side, side))
      assert(made.rgba == string.rep("\255\20\30\255", side * side), ("%d x %d to %d"):format(line.width, line.height, side))
    end
  end
  -- And it is the same picture on its side.
  local wide: Image.Pixels = { width = 300, height = 2, rgba = decoded(BASELINE).rgba:sub(1, 600):rep(4) }
  local parts: mut {string} = {}
  for x = 0, 299 do
    for y = 0, 1 do
      local at = (y * 300 + x) * 4
      parts[#parts + 1] = wide.rgba:sub(at + 1, at + 4)
    end
  end
  local tall: Image.Pixels = { width = 2, height = 300, rgba = table.concat(parts) }
  local across, down = assert(Image.resize(wide, 3, 5)), assert(Image.resize(tall, 5, 3))
  for x = 0, 2 do
    for y = 0, 4 do
      local a, b = pixel(across, x, y), pixel(down, y, x)
      for c = 1, 4 do
        assert(math.abs(assert(a[c]) - assert(b[c])) <= 1, ("%d, %d"):format(x, y))
      end
    end
  end
end

local function test_a_resized_picture_is_its_own_average()
  -- Black and white in turn shrink to one grey.
  local both = string.rep("\0\0\0\255\255\255\255\255", 32)
  local row: Image.Pixels = { width = 64, height = 1, rgba = both }
  local small = assert(Image.resize(row, 8, 1))
  for x = 2, 5 do
    local grey = assert(pixel(small, x, 0)[1])
    assert(grey == 127 or grey == 128, tostring(grey))
  end
  -- A transparent pixel gives no colour, and one no one sees has none.
  local edge: Image.Pixels = { width = 2, height = 1, rgba = "\255\0\0\255\0\255\0\0" }
  local one = pixel(assert(Image.resize(edge, 1, 1)), 0, 0)
  assert(one[1] == 255 and one[2] == 0 and one[3] == 0 and one[4] == 128, tostring(one[4]))
  -- The four corners stay where they are.
  local corners: Image.Pixels = { width = 2, height = 2, rgba = "\255\0\0\255\0\255\0\255\0\0\255\255\9\9\9\255" }
  local large = assert(Image.resize(corners, 20, 30))
  assert(large.rgba:sub(1, 4) == corners.rgba:sub(1, 4) and pixel(large, 19, 0)[2] == 255 and pixel(large, 0, 29)[3] == 255)
end

--- The picture was within half a step of the exact sum of the filter when
--- its hash was taken.
local function test_a_resize_is_the_same_on_every_platform()
  local small = assert(Image.resize(decoded(WEBP_LOSSLESS_ALPHA), 11, 14))
  assert(Codec.hex(Hash.sha256(small.rgba)) == "5ef96e4dccfdb7e6440efd63f0d3402a23bf75b826cc6dc7618f6c5f9bf3059a", Codec.hex(Hash.sha256(small.rgba)))
end

--- The most a channel of `got` is off from `want`'s, and the mean.
local function off_by(got: Image.Pixels, want: Image.Pixels): (integer, number)
  assert(got.width == want.width and got.height == want.height)
  local most, sum = 0, 0
  for at = 1, #want.rgba do
    local off = math.abs(assert(got.rgba:byte(at)) - assert(want.rgba:byte(at)))
    most, sum = math.max(most, off), sum + off
  end
  return most, sum / #want.rgba
end

local function jpeg(image: Image.Pixels, quality?: integer): string
  local bytes = assert(Image.encode(image, { format = "jpeg", quality = quality }))
  local info = assert(Image.info(bytes))
  assert(info.format == "jpeg" and info.width == image.width and info.height == image.height)
  return bytes
end

local function test_a_jpeg_is_near_what_was_written()
  -- Of every size around a square's, with a different last row and column.
  for _, size in ipairs({ { 1, 1 }, { 7, 9 }, { 8, 8 }, { 15, 17 }, { 16, 16 }, { 33, 5 }, { 2, 40 } }) do
    local width, height = assert(size[1]), assert(size[2])
    local parts: mut {string} = {}
    for y = 0, height - 1 do
      for x = 0, width - 1 do
        parts[#parts + 1] = string.char(40 + x * 5, 250 - y * 5, 90 + x + y, 255)
      end
    end
    local image: Image.Pixels = { width = width, height = height, rgba = table.concat(parts) }
    local best = off_by(decoded(jpeg(image, 100)), image)
    assert(best <= 3, ("%d x %d, quality 100: off by %d"):format(width, height, best))
    local most, mean = off_by(decoded(jpeg(image)), image)
    assert(most <= 24 and mean < 4, ("%d x %d: off by %d, %f"):format(width, height, most, mean))
  end
end

local function test_a_jpeg_of_noise_holds_every_code()
  -- Noise of full strength needs the largest numbers there are.
  local seed = 5
  local parts: mut {string} = {}
  for _ = 1, 64 * 64 do
    local three = {}
    for c = 1, 3 do
      seed = (seed * 1103515245 + 12345) & 0x7fffffff
      three[c] = ((seed >> 20) & 1) * 255
    end
    parts[#parts + 1] = string.char(assert(three[1]), assert(three[2]), assert(three[3]), 255)
  end
  local noise: Image.Pixels = { width = 64, height = 64, rgba = table.concat(parts) }
  local lengths: mut {integer} = {}
  for i, quality in ipairs({ 1, 10, 50, 89, 90, 100 }) do
    local bytes = jpeg(noise, quality)
    lengths[i] = #bytes
    assert(i == 1 or #bytes > assert(lengths[i - 1]), tostring(quality))
    local most = off_by(decoded(bytes), noise)
    assert(quality < 100 or most <= 6, tostring(most))
  end
  -- 85 is what it does with nothing asked.
  assert(jpeg(noise) == jpeg(noise, 85) and jpeg(noise) ~= jpeg(noise, 84))
end

local function test_a_jpeg_is_the_same_on_every_platform()
  local bytes = jpeg(decoded(BASELINE), 75) .. jpeg(decoded(BASELINE), 95)
  assert(Codec.hex(Hash.sha256(bytes)) == "2e8bd3d89d018ea4c4cadb00965d8a79e170dbea6112b22ce9d901f75fc1fd4d", Codec.hex(Hash.sha256(bytes)))
end

local function test_a_jpeg_is_over_white_and_has_no_alpha()
  local half = pixel(decoded(jpeg(plain(9, 9, "\0\0\0\128"), 100)), 4, 4)
  assert(math.abs(assert(half[1]) - 127) <= 1 and half[4] == 255, tostring(half[1]))
  local clear = decoded(jpeg(plain(3, 3, "\9\0\77\0"), 100))
  assert(clear.rgba == string.rep("\255", 36))
end

local function test_a_jpeg_refuses_what_it_can_not_be()
  local long = plain(65536, 1, "\1\2\3\255")
  local bytes, why = Image.encode(long, { format = "jpeg" })
  assert(bytes == nil and tostring(why) == "image: a JPEG's side is at most 65535 pixels, and this is 65536 x 1",
    tostring(why))
  assert(decoded(jpeg(plain(65535, 1, "\1\2\3\255"))).width == 65535)
  local dot = plain(1, 1, "\1\2\3\255")
  for _, quality in ipairs({ 0, 101, -1 }) do
    assert(Test.raises(function()
      local _, _ = Image.encode(dot, { format = "jpeg", quality = quality })
    end,
      "image: quality must be 1 to 100"))
  end
  assert(Test.raises(function() local _, _ = Image.encode(dot, { format = "jpeg", level = 6 }) end, "level is for a PNG"))
  assert(Test.raises(function() local _, _ = Image.encode(dot, { quality = 85 }) end, "quality is for a JPEG"))
end

local function test_a_size_that_is_none_raises()
  local dot = plain(1, 1, "\1\2\3\255")
  for _, size in ipairs({ { 0, 1 }, { 1, 0 }, { -1, 1 }, { 1 << 31, 1 } }) do
    assert(Test.raises(function()
      local _, _ = Image.resize(dot, assert(size[1]), assert(size[2]))
    end))
  end
  assert(Test.raises(function()
    local _, _ = Image.resize({ width = 2, height = 1, rgba = "\1\2\3\255" }, 1, 1)
  end))
  -- More pixels than memory holds.
  local huge, why = Image.resize(dot, 0x7fffffff, 0x7fffffff)
  assert(huge == nil and tostring(why) == "image: out of memory", tostring(why))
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
  assert(Test.raises(function() local _, _ = Image.encode(dot, { level = 10 }) end, "image: level must be 1 to 9"))
  -- Sides whose product wraps to nothing.
  assert(Test.raises(function()
    local _, _ = Image.encode({ width = 1 << 32, height = 1 << 32, rgba = "" })
  end))
end

--- The PNG that `text` draws, and the keys of its first escape.
local function drawn(text: string): string, string
  local first: string? = nil
  local parts: mut {string} = {}
  local ended = 0
  local rest = text:gsub("\27_G([^;]*);([^\27]*)\27\\", function(keys: string, data: string): string
    first = first or keys
    assert(#data <= 4096, "a long escape")
    if keys:find("m=0", 1, true) ~= nil then
      ended = ended + 1
    else
      assert(ended == 0 and #data % 4 == 0)
    end
    parts[#parts + 1] = data
    return ""
  end)
  assert(rest == "\n" and ended == 1, "what is not an escape, or no end")
  return assert(Codec.unbase64(table.concat(parts))), assert(first)
end

local function test_text_draws_the_pixels_in_escapes_of_4096()
  local rgba: mut {string} = {}
  local seed = 7
  for i = 1, 100 * 80 do
    seed = (seed * 1103515245 + 12345) & 0x7fffffff
    rgba[i] = string.char((seed >> 23) & 255, (seed >> 15) & 255, (seed >> 7) & 255, 255)
  end
  local noise = { width = 100, height = 80, rgba = table.concat(rgba) }
  local shown, keys = drawn(assert(Image.text(noise)))
  assert(#shown > 4096 and assert(Image.decode(shown)).rgba == noise.rgba)
  assert(keys == "a=T,f=100,q=2,c=13,m=1", keys)
end

local function test_text_keeps_a_picture_in_its_cells()
  local function of(width: integer, height: integer, opts?: Image.TextOptions): string
    local shown, keys = drawn(assert(Image.text({ width = width, height = height,
      rgba = string.rep("\1\2\3\255", width * height) }, opts)))
    local info = assert(Image.info(shown))
    return ("%s %dx%d"):format(assert(keys:match("q=2,(.-),m=")), info.width, info.height)
  end
  -- A cell is 8 by 16, and at most 16 by 32 pixels are sent for one.
  assert(of(1, 1) == "c=1 1x1", of(1, 1))
  assert(of(640, 384) == "c=80 640x384", of(640, 384))
  assert(of(2560, 160) == "c=80 1280x80", of(2560, 160))
  assert(of(400, 1600, { columns = 80, rows = 10 }) == "c=5 80x320", of(400, 1600, { columns = 80, rows = 10 }))
  -- A whole column would be 192 rows of it.
  assert(of(1, 384) == "r=24 1x384", of(1, 384))
  assert(of(1, 200) == "r=13 1x200", of(1, 200))
  assert(of(100, 384) == "r=24 100x384", of(100, 384))
  assert(of(2, 9000, { rows = 2 }) == "r=2 1x64", of(2, 9000, { rows = 2 }))
  local wrong: {Image.TextOptions} = { { columns = 0 }, { rows = 0 } }
  for _, opts in ipairs(wrong) do
    local ok, why = pcall(of, 1, 1, opts)
    assert(not ok and tostring(why):find("columns and rows must be at least 1", 1, true) ~= nil, tostring(why))
  end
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

local function bench_encode_jpeg_1_megapixel(b: Bench.B)
  local image = decoded(megapixel())
  b.bytes = #image.rgba
  b.reset()
  for _ = 1, b.n do
    local _ = Image.encode(image, { format = "jpeg" })!
  end
end
