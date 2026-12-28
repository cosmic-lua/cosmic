--- QR codes (ISO/IEC 18004 Model 2) for text: [`Qr.encode`] makes one,
--- [`Qr.text`] draws it for a terminal, [`Qr.svg`] draws it as an image,
--- and [`Qr.decode_text`] and [`Qr.decode`] read one back.
---
---     local code = assert(Qr.encode("https://example.com/"))
---     print(code.version, code.size)  -- 2  25
---     print(Qr.text(code))            -- half blocks, for a dark terminal
---     print(Qr.svg(code))             -- <svg ... width="264" ...>
---
--- `cosmic qr <text>` does the same from a shell (`cosmic help qr`).
---
--- Encoding supports versions 1 to 40 (21 to 177 modules per side) and picks the smallest version that holds the
--- text. It supports all four error correction levels and picks the mask with the lowest penalty under the standard,
--- unless a mask is given. The text is encoded as a single byte-mode segment. UTF-8 is stored directly with no ECI
--- header: the standard defaults byte mode to ISO-8859-1, but phone cameras and common readers interpret valid UTF-8
--- as UTF-8. Numeric, alphanumeric and kanji modes, ECI, structured append and Micro QR are not produced, so a
--- digits-only code is slightly larger than one from a mode-switching encoder.
---
--- A code holds at most 2953 bytes at level L, 2331 at M, 1663 at Q and 1273 at H (version 40). Input that exceeds
--- this limit, or exceeds the caller's allowed version, returns nil and a Failure. A mask outside 0 to 7, a version
--- outside 1 to 40, or a quiet zone or scale out of range raises.
---
--- [`Qr.decode_text`] reads back the SVG and terminal text that this module draws. [`Qr.decode`] reads a grid of
--- modules from any encoder, supporting numeric, alphanumeric, byte and ECI segments. Kanji, structured append, FNC1
--- and Micro QR are refused. Images such as photos or screenshots are also refused, because they are not module
--- grids.
---
--- A reader needs dark modules on a light background, with a light quiet zone around the code. The standard specifies
--- four modules wide, though many readers accept less.
---
--- This module follows Project Nayuki's QR Code generator algorithm. It produces the same code, module for module,
--- given the text as one byte segment at the same level without raising the level, and with the same mask, or with no
--- mask given to either.
--- @computes

local raw_xml = require("internal.cosmic.xml")
local Failure = require("cosmic.failure")
local String = require("cosmic.string")

local record Qr
  --- An error correction level: the share of a code's codewords that can
  --- be lost and mended. L about 7%, M 15%, Q 25% and H 30%.
  enum Level
    "L"
    "M"
    "Q"
    "H"
  end

  --- Options for [`Qr.encode`].
  record Options
    --- The error correction level (default `"M"`).
    level?: Qr.Level
    --- The mask (0 to 7) to use instead of the lowest-penalty mask.
    mask?: integer
    --- The largest version to use (default 40), keeping the code small enough to read where it is shown. Text that
    --- needs a larger version is refused.
    max_version?: integer
  end

  --- Options for [`Qr.text`].
  record TextOptions
    --- The light border around the code, in modules (default 4, the
    --- standard's; 0 to 16).
    quiet?: integer
    --- Draws the dark modules with characters instead of the light modules and quiet zone. Leave this off for light
    --- text on a dark background, the common case, so characters show the light modules and the terminal's background
    --- shows the dark ones. Set it for dark text on a light background or for paper. `color` is clear on either.
    invert?: boolean
    --- Uses ASCII only, for terminals or fonts without block characters. Each module is two characters (`##` or two
    --- spaces) and each row is one line, so the code is twice as tall in lines.
    ascii?: boolean
    --- Paints each line with ANSI escapes (black on bright white) so the code shows dark on light regardless of the
    --- terminal's colours. Characters draw the dark modules and `invert` is ignored. [`Qr.decode_text`] reads it
    --- back, escapes and all. Leave this off for a pipe or a file not shown on a terminal.
    color?: boolean
  end

  --- Options for [`Qr.svg`]. The image is deterministic: the same code and options give the same bytes.
  record SvgOptions
    --- The light border around the code, in modules (default 4, the
    --- standard's; 0 to 16).
    quiet?: integer
    --- The pixels per module in the image's `width` and `height` (default 8; 1 to 1000). The image scales without
    --- blurring either way because its `viewBox` uses one unit per module.
    scale?: integer
    --- The SVG paint of the dark modules (default `"#000"`).
    dark?: string
    --- The SVG paint of the background (default `"#fff"`). `"none"` omits the background so it is transparent; a
    --- reader still needs a light background.
    light?: string
    --- What the image shows, for a screen reader: an SVG `<title>`
    --- and `aria-label`. None when nil.
    title?: string
  end

  --- A QR code: `size` modules a side, with no quiet zone. [`Qr.dark`]
  --- says which are dark.
  record Code
    --- 1 to 40; `size` is `version * 4 + 17`.
    version: integer
    --- The modules per side, without the quiet zone, used to size a drawing. [`Qr.size`] adds a quiet zone.
    size: integer
    --- The error correction level it was drawn at.
    level: Qr.Level
    --- The mask it was drawn with, 0 to 7.
    mask: integer
    --- The modules by `y * size + x` from the top left at 0, true where
    --- dark; a light one may be false or absent. Read it with [`Qr.dark`].
    modules: {integer: boolean}
  end

  --- What [`Qr.decode`] and [`Qr.decode_text`] return for a code they read.
  record Decoded
    --- The bytes the code holds, with all segments joined. Byte segments keep their raw bytes (UTF-8 stays UTF-8),
    --- and numeric and alphanumeric segments become their characters. An ECI header is skipped, so its bytes are not
    --- converted.
    text: string
    --- The code as read, before any module was mended: its version,
    --- level, mask and modules.
    code: Qr.Code
    --- The number of codewords mended by error correction (0 for a clean code). A code damaged well past what its
    --- level mends is almost always refused. However, Reed-Solomon can mend it into another valid block, so text read
    --- from a badly damaged code is not certain.
    corrected: integer
  end
end

-- By level, then version: error correction codewords per block, and blocks.
local ECC_PER_BLOCK <const>: {Qr.Level: {integer}} = {
  L = { 7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26, 28, 30,
    30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30 },
  M = { 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24, 28, 28, 26, 26, 26, 26, 28, 28, 28, 28, 28, 28,
    28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28, 28 },
  Q = { 13, 22, 18, 26, 18, 24, 18, 22, 20, 24, 28, 26, 24, 20, 30, 24, 28, 28, 26, 30, 28, 30, 30, 30, 30, 28, 30,
    30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30 },
  H = { 17, 28, 22, 16, 22, 28, 26, 26, 24, 28, 24, 28, 22, 24, 24, 30, 28, 28, 26, 28, 30, 24, 30, 30, 30, 30, 30,
    30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30, 30 },
}
local BLOCKS <const>: {Qr.Level: {integer}} = {
  L = { 1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12, 12, 12, 13, 14, 15, 16, 17, 18,
    19, 19, 20, 21, 22, 24, 25 },
  M = { 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10, 10, 11, 13, 14, 16, 17, 17, 18, 20, 21, 23, 25, 26, 28, 29, 31,
    33, 35, 37, 38, 40, 43, 45, 47, 49 },
  Q = { 1, 1, 2, 2, 4, 4, 6, 6, 8, 8, 8, 10, 12, 16, 12, 17, 16, 18, 21, 20, 23, 23, 25, 27, 29, 34, 34, 35, 38, 40,
    43, 45, 48, 51, 53, 56, 59, 62, 65, 68 },
  H = { 1, 1, 2, 4, 4, 4, 5, 6, 8, 8, 11, 11, 16, 16, 18, 16, 19, 21, 25, 25, 25, 34, 30, 32, 35, 37, 40, 42, 45, 48,
    51, 54, 57, 60, 63, 66, 70, 74, 77, 81 },
}
-- Each level's two bits in the format information.
local FORMAT_LEVEL <const>: {Qr.Level: integer} = { L = 1, M = 0, Q = 3, H = 2 }

--- What a level is drawn with, by version.
local record Shape
  level: Qr.Level
  ecc: {integer}
  blocks: {integer}
  format: integer
end

local function shape(level: Qr.Level): Shape
  local ecc, blocks, format = ECC_PER_BLOCK[level], BLOCKS[level], FORMAT_LEVEL[level]
  if ecc == nil or blocks == nil or format == nil then
    error("qr: the level is L, M, Q or H, not " .. tostring(level), 4)
  end
  return { level = level, ecc = ecc, blocks = blocks, format = format }
end

--- A list of bytes as a map from 1 with its length: what the codec reads
--- and writes in place.
local record Bytes
  n: integer
  at: mut {integer: integer}
end

local function bytes(n: integer): Bytes
  local made: Bytes = { n = n, at = {} }
  for i = 1, n do
    made.at[i] = 0
  end
  return made
end

local function byte_at(b: Bytes, i: integer): integer
  return b.at[i] or 0
end

--- Returns the product of `x` and `y` in GF(2^8) modulo x^8 + x^4 + x^3 + x^2 + 1.
local function multiply(x: integer, y: integer): integer
  local z = 0
  for i = 7, 0, -1 do
    z = ((z << 1) ~ ((z >> 7) * 0x11D)) & 0xFF
    z = z ~ (((y >> i) & 1) * x)
  end
  return z
end

--- GF(2^8) lookup tables: powers of 2 from 0 to 509 (so a sum of two logarithms indexes `exp` without a modulo) and
--- logarithms of 1 to 255.
local record Field
  exp: {integer: integer}
  log: {integer: integer}
end

local function field(): Field
  local exp: mut {integer: integer} = {}
  local log: mut {integer: integer} = {}
  local x = 1
  for i = 0, 254 do
    exp[i] = x
    log[x] = i
    x = multiply(x, 2)
  end
  for i = 255, 509 do
    exp[i] = exp[i - 255] or 0
  end
  return { exp = exp, log = log }
end

local GF <const> = field()

local function gexp(i: integer): integer return GF.exp[i] or 0 end
local function glog(x: integer): integer return GF.log[x] or 0 end

--- Returns the product of `x` and `y` in GF(2^8) using the lookup tables. The codec calls this per codeword instead
--- of [`multiply`], which takes eight steps.
local function times(x: integer, y: integer): integer
  if x == 0 or y == 0 then return 0 end
  return GF.exp[(GF.log[x] or 0) + (GF.log[y] or 0)] or 0
end

--- Returns the Reed-Solomon generator of `degree` without its leading 1: the product of (x - 2^i) for i from 0 to
--- `degree` - 1.
local function divisor(degree: integer): Bytes
  local result = bytes(degree)
  result.at[degree] = 1
  local root = 1
  for _ = 1, degree do
    for j = 1, degree do
      result.at[j] = times(byte_at(result, j), root)
      if j < degree then result.at[j] = byte_at(result, j) ~ byte_at(result, j + 1) end
    end
    root = times(root, 0x02)
  end
  return result
end

--- Returns the error correction codewords of `data` for the generator `div`.
local function remainder(data: Bytes, div: Bytes): Bytes
  local result = bytes(div.n)
  for k = 1, data.n do
    local factor = byte_at(data, k) ~ byte_at(result, 1)
    for i = 1, div.n - 1 do
      result.at[i] = byte_at(result, i + 1)
    end
    result.at[div.n] = 0
    for i = 1, div.n do
      result.at[i] = byte_at(result, i) ~ times(byte_at(div, i), factor)
    end
  end
  return result
end

--- Returns how many modules of `version` hold data and error correction.
local function raw_modules(version: integer): integer
  local result = (16 * version + 128) * version + 64
  if version >= 2 then
    local align = version // 7 + 2
    result = result - ((25 * align - 10) * align - 55)
    if version >= 7 then result = result - 36 end
  end
  return result
end

local function data_codewords(version: integer, s: Shape): integer
  return raw_modules(version) // 8 - (s.ecc[version] or 0) * (s.blocks[version] or 0)
end

--- Returns the bit length of byte mode's character count at `version`.
local function count_bits(version: integer): integer
  return if version <= 9 then 8 else 16 end
end

--- Returns the centre coordinates of the alignment patterns of `version` on either axis.
local function alignments(version: integer, size: integer): {integer}
  if version == 1 then return {} end
  local count = version // 7 + 2
  local step = ((version * 8 + count * 3 + 5) // (count * 4 - 4)) * 2
  local result: mut {integer} = { 6 }
  for i = count - 2, 0, -1 do
    result[#result + 1] = size - 7 - i * step
  end
  return result
end

--- A code being drawn: its modules, and which belong to function patterns.
local record Grid
  size: integer
  dark: mut {integer: boolean}
  fixed: mut {integer: boolean}
end

local function set(g: Grid, x: integer, y: integer, dark: boolean)
  g.dark[y * g.size + x] = dark
  g.fixed[y * g.size + x] = true
end

local function is_dark(g: Grid, x: integer, y: integer): boolean
  return g.dark[y * g.size + x] == true
end

local function is_fixed(g: Grid, x: integer, y: integer): boolean
  return g.fixed[y * g.size + x] == true
end

--- Draws the format information twice: the level and mask with their BCH(15, 5) check, XORed with 101010000010010.
local function format_bits(g: Grid, s: Shape, mask: integer)
  local data = (s.format << 3) | mask
  local rem = data
  for _ = 1, 10 do
    rem = (rem << 1) ~ ((rem >> 9) * 0x537)
  end
  local bits = ((data << 10) | rem) ~ 0x5412
  local function bit(i: integer): boolean return ((bits >> i) & 1) ~= 0 end
  for i = 0, 5 do
    set(g, 8, i, bit(i))
  end
  set(g, 8, 7, bit(6))
  set(g, 8, 8, bit(7))
  set(g, 7, 8, bit(8))
  for i = 9, 14 do
    set(g, 14 - i, 8, bit(i))
  end
  for i = 0, 7 do
    set(g, g.size - 1 - i, 8, bit(i))
  end
  for i = 8, 14 do
    set(g, 8, g.size - 15 + i, bit(i))
  end
  set(g, 8, g.size - 8, true)
end

--- Draws the version information twice for version 7 or later, with its BCH(18, 6) check.
local function version_bits(g: Grid, version: integer)
  if version < 7 then return end
  local rem = version
  for _ = 1, 12 do
    rem = (rem << 1) ~ ((rem >> 11) * 0x1F25)
  end
  local bits = (version << 12) | rem
  for i = 0, 17 do
    local dark = ((bits >> i) & 1) ~= 0
    local a, b = g.size - 11 + i % 3, i // 3
    set(g, a, b, dark)
    set(g, b, a, dark)
  end
end

local function function_patterns(g: Grid, version: integer, s: Shape)
  for i = 0, g.size - 1 do
    set(g, 6, i, i % 2 == 0)
    set(g, i, 6, i % 2 == 0)
  end
  for _, centre in ipairs({ { 3, 3 }, { g.size - 4, 3 }, { 3, g.size - 4 } }) do
    local cx, cy = centre[1] or 0, centre[2] or 0
    for dy = -4, 4 do
      for dx = -4, 4 do
        local x, y = cx + dx, cy + dy
        if x >= 0 and x < g.size and y >= 0 and y < g.size then
          local distance = math.max(math.abs(dx), math.abs(dy))
          set(g, x, y, distance ~= 2 and distance ~= 4)
        end
      end
    end
  end
  local positions = alignments(version, g.size)
  local last = #positions
  for i, px in ipairs(positions) do
    for j, py in ipairs(positions) do
      if not ((i == 1 and j == 1) or (i == 1 and j == last) or (i == last and j == 1)) then
        for dy = -2, 2 do
          for dx = -2, 2 do
            set(g, px + dx, py + dy, math.max(math.abs(dx), math.abs(dy)) ~= 1)
          end
        end
      end
    end
  end
  -- Reserved here so the codewords go around it; drawn for the mask later.
  format_bits(g, s, 0)
  version_bits(g, version)
end

--- Writes `data`'s bits into the non-pattern modules in two-column strips from the right, zigzagging up and down and
--- skipping the vertical timing column. The remainder bits stay light.
local function codewords(g: Grid, data: Bytes)
  local i = 0
  local total = data.n * 8
  local right = g.size - 1
  while right >= 1 do
    if right == 6 then right = 5 end
    for vertical = 0, g.size - 1 do
      for j = 0, 1 do
        local x = right - j
        local upward = ((right + 1) & 2) == 0
        local y = if upward then g.size - 1 - vertical else vertical end
        if not is_fixed(g, x, y) and i < total then
          g.dark[y * g.size + x] = ((byte_at(data, (i >> 3) + 1) >> (7 - (i & 7))) & 1) ~= 0
          i = i + 1
        end
      end
    end
    right = right - 2
  end
end

local function masked(mask: integer, x: integer, y: integer): boolean
  if mask == 0 then return (x + y) % 2 == 0 end
  if mask == 1 then return y % 2 == 0 end
  if mask == 2 then return x % 3 == 0 end
  if mask == 3 then return (x + y) % 3 == 0 end
  if mask == 4 then return (x // 3 + y // 2) % 2 == 0 end
  if mask == 5 then return (x * y) % 2 + (x * y) % 3 == 0 end
  if mask == 6 then return ((x * y) % 2 + (x * y) % 3) % 2 == 0 end
  return ((x + y) % 2 + (x * y) % 3) % 2 == 0
end

--- Flips the data modules `mask` selects; a second call undoes the first.
local function apply_mask(g: Grid, mask: integer)
  local dark, fixed = g.dark, g.fixed
  local i = 0
  for y = 0, g.size - 1 do
    for x = 0, g.size - 1 do
      if fixed[i] ~= true and masked(mask, x, y) then
        dark[i] = dark[i] ~= true
      end
      i = i + 1
    end
  end
end

--- Returns how many finder-like patterns (0 to 2) end at a light run of `a` modules, given the six preceding runs
--- with the nearest first.
local function finders(a: integer, b: integer, c: integer, d: integer, e: integer, f: integer, g: integer): integer
  if b == 0 or c ~= b or d ~= b * 3 or e ~= b or f ~= b then return 0 end
  return (if a >= b * 4 and g >= b then 1 else 0 end) + (if g >= b * 4 and a >= b then 1 else 0 end)
end

--- Returns the penalty score of `g` under the standard's four rules: runs of five or more, two by two blocks, the
--- 1:1:3:1:1 finder-like pattern with four light modules on a side (counting the quiet zone as light), and the
--- balance of dark and light. It reads the modules in place because it runs for each of the eight masks.
local function penalty(g: Grid): integer
  local n = g.size
  local modules = g.dark
  local score = 0
  for pass = 1, 2 do
    local step = if pass == 1 then 1 else n end
    for a = 0, n - 1 do
      local i = if pass == 1 then a * n else a end
      -- The last six runs of the line, newest first. The first run is light and has the quiet zone before it. If the
      -- line starts dark, that run has no modules.
      local h1, h2, h3, h4, h5, h6 = 0, 0, 0, 0, 0, 0
      local colour, run, quiet = false, 0, n
      for _ = 1, n do
        local here = modules[i] == true
        i = i + step
        if here == colour then
          run = run + 1
          if run == 5 then score = score + 3 elseif run > 5 then score = score + 1 end
        else
          run = run + quiet
          quiet = 0
          if not colour then score = score + finders(run, h1, h2, h3, h4, h5, h6) * 40 end
          h1, h2, h3, h4, h5, h6 = run, h1, h2, h3, h4, h5
          colour, run = here, 1
        end
      end
      -- The quiet zone after the line ends it with a light run.
      if colour then
        h1, h2, h3, h4, h5, h6 = run, h1, h2, h3, h4, h5
        run = 0
      end
      score = score + finders(run + quiet + n, h1, h2, h3, h4, h5, h6) * 40
    end
  end
  local dark = 0
  local i = 0
  for y = 0, n - 1 do
    -- The module to the left, and the one below it: they differ before the
    -- first column, so no block ends there.
    local left, corner = false, true
    for _ = 1, n do
      local here = modules[i] == true
      if here then dark = dark + 1 end
      local below = if y < n - 1 then modules[i + n] == true else not here end
      if here == below and left == here and corner == here then score = score + 3 end
      left, corner = here, below
      i = i + 1
    end
  end
  -- The smallest k for which dark/total is within (50 ± 5(k + 1))%.
  local total = n * n
  local k = (math.abs(dark * 20 - total * 10) + total - 1) // total - 1
  return score + k * 10
end

--- Splits `data` into blocks, appends each block's error correction, and interleaves the blocks' codewords.
local function interleave(data: Bytes, version: integer, s: Shape): Bytes
  local blocks_n, ecc_len = s.blocks[version] or 1, s.ecc[version] or 0
  local raw = raw_modules(version) // 8
  local short_blocks = blocks_n - raw % blocks_n
  local short_len = raw // blocks_n
  local div = divisor(ecc_len)
  -- Each block at the long length, a short one with a gap before its ECC.
  local blocks: mut {integer: Bytes} = {}
  local k = 1
  for i = 0, blocks_n - 1 do
    local length = short_len - ecc_len + (if i < short_blocks then 0 else 1 end)
    local block = bytes(length)
    for j = 1, length do
      block.at[j] = byte_at(data, k + j - 1)
    end
    k = k + length
    local ecc = remainder(block, div)
    local whole = bytes(short_len + 1)
    for j = 1, length do
      whole.at[j] = byte_at(block, j)
    end
    local at = length + (if i < short_blocks then 1 else 0 end)
    for j = 1, ecc.n do
      whole.at[at + j] = byte_at(ecc, j)
    end
    blocks[i + 1] = whole
  end
  local all = bytes(raw)
  local placed = 0
  for i = 1, short_len + 1 do
    for j = 1, blocks_n do
      if i ~= short_len - ecc_len + 1 or j > short_blocks then
        local block = blocks[j]
        placed = placed + 1
        all.at[placed] = if block ~= nil then byte_at(block, i) else 0 end
      end
    end
  end
  return all
end

-- Encodes `text` and returns any failure message as a string.
local function encode_text(text: string, opts?: Qr.Options): Qr.Code?, string
  local level: Qr.Level = (opts and opts.level) or "M"
  local s = shape(level)
  local mask = opts and opts.mask
  if mask ~= nil and (math.type(mask) ~= "integer" or mask < 0 or mask > 7) then
    error("qr: a mask is 0 to 7, not " .. tostring(mask), 3)
  end
  local max_version = (opts and opts.max_version) or 40
  if math.type(max_version) ~= "integer" or max_version < 1 or max_version > 40 then
    error("qr: a version is 1 to 40, not " .. tostring(max_version), 3)
  end
  local version = 0
  for v = 1, max_version do
    if 4 + count_bits(v) + #text * 8 <= data_codewords(v, s) * 8 then
      version = v
      break
    end
  end
  if version == 0 then
    local most = (data_codewords(max_version, s) * 8 - 4 - count_bits(max_version)) // 8
    return nil, ("qr: the text is %s, and a version %d code at level %s holds %d"):format(
      String.counted(#text, "byte"), max_version, level, most)
  end
  -- The bits: byte mode, the count, the bytes, a terminator, and padding.
  local capacity = data_codewords(version, s)
  local data = bytes(capacity)
  local nbits = 0
  local function put(value: integer, length: integer)
    for i = length - 1, 0, -1 do
      local at = (nbits >> 3) + 1
      data.at[at] = byte_at(data, at) | (((value >> i) & 1) << (7 - (nbits & 7)))
      nbits = nbits + 1
    end
  end
  put(4, 4)
  put(#text, count_bits(version))
  for i = 1, #text do
    put(text:byte(i) or 0, 8)
  end
  put(0, math.min(4, capacity * 8 - nbits))
  put(0, (8 - nbits % 8) % 8)
  local pad = 0xEC
  for i = nbits // 8 + 1, capacity do
    data.at[i] = pad
    pad = if pad == 0xEC then 0x11 else 0xEC end
  end
  -- Draw it, and keep the named mask or the one of the lowest penalty.
  local size = version * 4 + 17
  local g: Grid = { size = size, dark = {}, fixed = {} }
  function_patterns(g, version, s)
  codewords(g, interleave(data, version, s))
  if mask == nil then
    local best, best_score = 0, math.maxinteger
    for m = 0, 7 do
      apply_mask(g, m)
      format_bits(g, s, m)
      local score = penalty(g)
      if score < best_score then best, best_score = m, score end
      apply_mask(g, m)
    end
    mask = best
  end
  apply_mask(g, mask)
  format_bits(g, s, mask)
  return { version = version, size = size, level = level, mask = mask, modules = g.dark }, ""
end

--- Returns the QR code for `text`'s bytes, or nil and a Failure if no allowed version holds them at the chosen level.
function Qr.encode(text: string, opts?: Qr.Options): (Qr.Code) | (nil, Failure)
  local value, why = encode_text(text, opts)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- Returns whether the module at `x`, `y` of `code` (0-based from the top left) is dark. Modules outside the code are
--- light, matching the quiet zone.
function Qr.dark(code: Qr.Code, x: integer, y: integer): boolean
  if x < 0 or y < 0 or x >= code.size or y >= code.size then return false end
  return code.modules[y * code.size + x] == true
end

--- Returns `value` if it is an integer from `lo` to `hi`, or `default` when nil. Raises if `value` is not an integer
--- or is out of range.
local function bounded(value: integer?, default: integer, lo: integer, hi: integer, what: string): integer
  if value == nil then return default end
  if math.type(value) ~= "integer" or value < lo or value > hi then
    error(("qr: %s is %d to %d, not %s"):format(what, lo, hi, tostring(value)), 3)
  end
  return value
end

--- Returns the side length of `code` in modules, including a `quiet` module border on each side (0 to 16, default 4;
--- raises otherwise). This is the side length that [`Qr.svg`] and [`Qr.text`] draw. [`Qr.text`] draws each module one
--- character wide, or two with `ascii`.
function Qr.size(code: Qr.Code, quiet?: integer): integer
  return code.size + 2 * bounded(quiet, 4, 0, 16, "a quiet zone")
end

-- The half blocks by what each half of a cell shows: ink above, ink below.
local HALVES <const>: {string} = { " ", "\u{2584}", "\u{2580}", "\u{2588}" }
-- What `color` puts around each line: black on bright white, then a reset before the newline so the background does
-- not bleed past the line.
local PAINT <const> = "\27[30;107m"
local UNPAINT <const> = "\27[0m"

--- Returns `code` as terminal text with each line ended by a newline, including the quiet zone. Each character holds
--- two rows of modules using the half blocks `▀`, `▄`, `█` and a space, so the code is roughly square in most
--- fonts. A last row alone has nothing below it. Without `invert`, characters show the light modules for a dark
--- terminal ([`Qr.TextOptions`] explains the options). With `color`, characters show the dark modules on a background
--- painted by escapes.
function Qr.text(code: Qr.Code, opts?: Qr.TextOptions): string
  local quiet = bounded(opts and opts.quiet, 4, 0, 16, "a quiet zone")
  local color = opts ~= nil and opts.color == true
  local invert = color or (opts ~= nil and opts.invert == true)
  local before = if color then PAINT else "" end
  local after = if color then UNPAINT else "" end
  local side = Qr.size(code, quiet)
  -- Returns whether a module of the drawing (including the quiet zone) takes ink.
  local function ink(x: integer, y: integer): boolean
    if y >= side then return false end
    return Qr.dark(code, x - quiet, y - quiet) == invert
  end
  local lines: mut {string} = {}
  if opts ~= nil and opts.ascii == true then
    for y = 0, side - 1 do
      local line: mut {string} = {}
      for x = 0, side - 1 do
        line[#line + 1] = if ink(x, y) then "##" else "  " end
      end
      lines[#lines + 1] = before .. table.concat(line) .. after .. "\n"
    end
  else
    for y = 0, side - 1, 2 do
      local line: mut {string} = {}
      for x = 0, side - 1 do
        line[#line + 1] = HALVES[(if ink(x, y) then 2 else 0 end) + (if ink(x, y + 1) then 1 else 0 end) + 1] or " "
      end
      lines[#lines + 1] = before .. table.concat(line) .. after .. "\n"
    end
  end
  return table.concat(lines)
end

--- Returns `code` as an SVG image with its quiet zone. It sets `width` and `height` in pixels and a `viewBox` of one
--- unit per module, so it displays at a readable size and scales without blurring. The dark modules form one path of
--- crisp-edged rectangles, one per run in a row. Each paint and the title are escaped for where they appear.
function Qr.svg(code: Qr.Code, opts?: Qr.SvgOptions): string
  local quiet = bounded(opts and opts.quiet, 4, 0, 16, "a quiet zone")
  local scale = bounded(opts and opts.scale, 8, 1, 1000, "a scale")
  local dark = (opts and opts.dark) or "#000"
  local light = (opts and opts.light) or "#fff"
  local title = opts and opts.title
  local side = Qr.size(code, quiet)
  local path: mut {string} = {}
  for y = 0, code.size - 1 do
    local x = 0
    while x < code.size do
      if Qr.dark(code, x, y) then
        local run = 1
        while Qr.dark(code, x + run, y) do run = run + 1 end
        path[#path + 1] = ("M%d,%dh%dv1h-%dz"):format(x + quiet, y + quiet, run, run)
        x = x + run
      else
        x = x + 1
      end
    end
  end
  local parts: mut {string} = {
    ('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d" ' ..
      'shape-rendering="crispEdges"'):format(side * scale, side * scale, side, side),
  }
  if title ~= nil then
    parts[#parts + 1] = (' role="img" aria-label="%s"><title>%s</title>'):format(raw_xml.escape_attribute(title), raw_xml.escape_text(title))
  else
    parts[#parts + 1] = ">"
  end
  if light ~= "none" then
    parts[#parts + 1] = ('<rect width="100%%" height="100%%" fill="%s"/>'):format(raw_xml.escape_attribute(light))
  end
  parts[#parts + 1] = ('<path d="%s" fill="%s"/>'):format(table.concat(path), raw_xml.escape_attribute(dark))
  parts[#parts + 1] = "</svg>"
  return table.concat(parts)
end

-- Reading a code: error correction, then the codewords, then the segments.

local function gmul(a: integer, b: integer): integer
  if a == 0 or b == 0 then return 0 end
  return gexp(glog(a) + glog(b))
end

local function gdiv(a: integer, b: integer): integer
  if a == 0 then return 0 end
  return gexp(glog(a) + 255 - glog(b))
end

--- Returns the value at `x` of the polynomial with coefficients `p`, from the constant term at 0 up to degree `n`.
local function poly_at(p: {integer: integer}, n: integer, x: integer): integer
  local y = 0
  for i = n, 0, -1 do
    y = gmul(y, x) ~ (p[i] or 0)
  end
  return y
end

--- Returns the syndromes of codeword `c` (bytes 1 to `n`, highest power first) for the `nsym` roots 2^0 to 2^(nsym -
--- 1), indexed from 0, and whether all are 0.
local function syndromes(c: Bytes, nsym: integer): {integer: integer}, boolean
  local s: mut {integer: integer} = {}
  local clean = true
  for j = 0, nsym - 1 do
    local root, y = gexp(j), 0
    for i = 1, c.n do
      y = gmul(y, root) ~ byte_at(c, i)
    end
    s[j] = y
    if y ~= 0 then clean = false end
  end
  return s, clean
end

--- Mends codeword `c` in place using Berlekamp-Massey, Chien's search and Forney's formula. Returns how many bytes it
--- changed, or nil if there are more errors than `nsym` error correction bytes can mend.
local function mend(c: Bytes, nsym: integer): integer?
  local s, clean = syndromes(c, nsym)
  if clean then return 0 end
  -- The error locator, its coefficients from the constant at 0.
  local lam: mut {integer: integer} = { [0] = 1 }
  local prev: mut {integer: integer} = { [0] = 1 }
  local l, m, b = 0, 1, 1
  for n = 0, nsym - 1 do
    local d = s[n] or 0
    for i = 1, l do
      d = d ~ gmul(lam[i] or 0, s[n - i] or 0)
    end
    if d == 0 then
      m = m + 1
    else
      local before: mut {integer: integer} = {}
      for i, v in pairs(lam) do
        before[i] = v
      end
      local factor = gdiv(d, b)
      for i, v in pairs(prev) do
        lam[i + m] = (lam[i + m] or 0) ~ gmul(factor, v)
      end
      if 2 * l <= n then
        l, prev, b, m = n + 1 - l, before, d, 1
      else
        m = m + 1
      end
    end
  end
  if 2 * l > nsym then return nil end
  -- The error evaluator: the syndromes times the locator, mod x^nsym.
  local omega: mut {integer: integer} = {}
  for i = 0, nsym - 1 do
    local v = 0
    for j = 0, math.min(i, l) do
      v = v ~ gmul(lam[j] or 0, s[i - j] or 0)
    end
    omega[i] = v
  end
  -- The locator's formal derivative: its odd terms, each a power down.
  local derivative: mut {integer: integer} = {}
  for i = 1, l, 2 do
    derivative[i - 1] = lam[i] or 0
  end
  local found = 0
  for p = 0, c.n - 1 do
    -- A byte `p` powers from the end is wrong where the locator is 0 at 2^-p.
    local inverse = gexp((255 - p) % 255)
    if poly_at(lam, l, inverse) == 0 then
      local denominator = poly_at(derivative, l - 1, inverse)
      if denominator == 0 then return nil end
      local magnitude = gmul(gexp(p), gdiv(poly_at(omega, nsym - 1, inverse), denominator))
      local at = c.n - p
      c.at[at] = byte_at(c, at) ~ magnitude
      found = found + 1
    end
  end
  if found ~= l then return nil end
  local _, mended = syndromes(c, nsym)
  if not mended then return nil end
  return found
end

--- The 15 bits of the format information for `level`'s bits and `mask`.
local function format_word(level_bits: integer, mask: integer): integer
  local data = (level_bits << 3) | mask
  local rem = data
  for _ = 1, 10 do
    rem = (rem << 1) ~ ((rem >> 9) * 0x537)
  end
  return ((data << 10) | rem) ~ 0x5412
end

local function distance(a: integer, b: integer): integer
  local x, n = a ~ b, 0
  while x ~= 0 do
    n = n + (x & 1)
    x = x >> 1
  end
  return n
end

--- A code's format information: its level and mask.
local record Format
  level: Qr.Level
  mask: integer
end

--- Returns the level and mask from both copies of `g`'s format information. It picks the valid word nearest either
--- copy within the three bit errors the code mends, or returns nil if none is that near.
local function read_format(g: Grid): Format?
  local function bit(x: integer, y: integer, i: integer): integer
    return if is_dark(g, x, y) then 1 << i else 0 end
  end
  local first, second = 0, 0
  for i = 0, 5 do
    first = first | bit(8, i, i)
  end
  first = first | bit(8, 7, 6) | bit(8, 8, 7) | bit(7, 8, 8)
  for i = 9, 14 do
    first = first | bit(14 - i, 8, i)
  end
  for i = 0, 7 do
    second = second | bit(g.size - 1 - i, 8, i)
  end
  for i = 8, 14 do
    second = second | bit(8, g.size - 15 + i, i)
  end
  local found: Format? = nil
  local best = 4
  for level, level_bits in pairs(FORMAT_LEVEL) do
    for mask = 0, 7 do
      local word = format_word(level_bits, mask)
      local d = math.min(distance(word, first), distance(word, second))
      if d < best then found, best = { level = level, mask = mask }, d end
    end
  end
  return found
end

--- A code's data codewords, and how many codewords were mended.
local record Opened
  data: Bytes
  mended: integer
end

--- Undoes [`interleave`] on `all`, the codewords as read, and mends each block. Returns the data codewords and how
--- many were mended. Returns nil and a reason if a block has more errors than it can mend.
local function deinterleave(all: Bytes, version: integer, s: Shape): Opened?, string
  local blocks_n, ecc_len = s.blocks[version] or 1, s.ecc[version] or 0
  local raw = raw_modules(version) // 8
  local short_blocks = blocks_n - raw % blocks_n
  local short_len = raw // blocks_n
  local wholes: mut {integer: Bytes} = {}
  for j = 1, blocks_n do
    wholes[j] = bytes(short_len + 1)
  end
  local taken = 0
  for i = 1, short_len + 1 do
    for j = 1, blocks_n do
      if i ~= short_len - ecc_len + 1 or j > short_blocks then
        taken = taken + 1
        local whole = wholes[j]
        if whole ~= nil then whole.at[i] = byte_at(all, taken) end
      end
    end
  end
  local data: mut {integer: integer} = {}
  local count, mended = 0, 0
  for j = 1, blocks_n do
    local whole = assert(wholes[j], "each block was made above")
    local length = short_len - ecc_len + (if j <= short_blocks then 0 else 1 end)
    local at = length + (if j <= short_blocks then 1 else 0 end)
    local codeword = bytes(length + ecc_len)
    for k = 1, length do
      codeword.at[k] = byte_at(whole, k)
    end
    for k = 1, ecc_len do
      codeword.at[length + k] = byte_at(whole, at + k)
    end
    local fixed = mend(codeword, ecc_len)
    if fixed == nil then
      return nil, ("qr: block %d of the version %d code at level %s has more errors than it can mend"):format(j,
        version, s.level)
    end
    mended = mended + fixed
    for k = 1, length do
      count = count + 1
      data[count] = byte_at(codeword, k)
    end
  end
  return { data = { n = count, at = data }, mended = mended }, ""
end

local ALPHANUMERIC <const> = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:"

--- The text of the segments in `data`, or nil and why.
local function segments(data: Bytes, version: integer): string?, string
  local total, at = data.n * 8, 0
  local function take(n: integer): integer?
    if at + n > total then return nil end
    local v = 0
    for _ = 1, n do
      v = (v << 1) | ((byte_at(data, (at >> 3) + 1) >> (7 - (at & 7))) & 1)
      at = at + 1
    end
    return v
  end
  local band = if version <= 9 then 1 elseif version <= 26 then 2 else 3 end
  local out: mut {string} = {}
  local short = "qr: a segment runs past the end of the data"
  while total - at >= 4 do
    local mode = take(4) or 0
    if mode == 0 then break end
    if mode == 1 then
      local count = take(({ 10, 12, 14 })[band] or 10)
      if count == nil then return nil, short end
      while count > 0 do
        local digits = math.min(count, 3)
        local v = take(({ 4, 7, 10 })[digits] or 10)
        if v == nil or v >= 10 ^ digits then
          return nil, "qr: a numeric segment holds a value that is not digits"
        end
        out[#out + 1] = ("%0" .. tostring(digits) .. "d"):format(v)
        count = count - digits
      end
    elseif mode == 2 then
      local count = take(({ 9, 11, 13 })[band] or 9)
      if count == nil then return nil, short end
      while count > 0 do
        local pair = count >= 2
        local v = take(if pair then 11 else 6 end)
        if v == nil then return nil, short end
        local first = if pair then v // 45 else v end
        local second = v % 45
        if first >= 45 then
          return nil, "qr: an alphanumeric segment holds a value past its 45 characters"
        end
        out[#out + 1] = ALPHANUMERIC:sub(first + 1, first + 1)
        if pair then out[#out + 1] = ALPHANUMERIC:sub(second + 1, second + 1) end
        count = count - (if pair then 2 else 1 end)
      end
    elseif mode == 4 then
      local count = take(({ 8, 16, 16 })[band] or 8)
      if count == nil then return nil, short end
      local chars: mut {string} = {}
      for _ = 1, count do
        local v = take(8)
        if v == nil then return nil, short end
        chars[#chars + 1] = string.char(v)
      end
      out[#out + 1] = table.concat(chars)
    elseif mode == 7 then
      -- The assignment number, in one to three bytes by its leading bits.
      local first = take(8)
      if first == nil then return nil, short end
      local more = if (first & 0x80) == 0 then 0 elseif (first & 0x40) == 0 then 8 else 16 end
      if more > 0 and take(more) == nil then return nil, short end
    else
      local names: {integer: string} = { [3] = "structured append", [5] = "FNC1", [8] = "kanji", [9] = "FNC1" }
      return nil, ("qr: %s segments are not read"):format(names[mode] or ("mode " .. tostring(mode)))
    end
  end
  return table.concat(out), ""
end

--- Reads the code whose modules are `dark`, `size` a side.
local function decode_modules(size: integer, dark: {integer: boolean}): Qr.Decoded?, string
  if size < 21 or size > 177 or (size - 17) % 4 ~= 0 then
    return nil, ("qr: a code is 21 to 177 modules a side, 4 apart, not %d"):format(size)
  end
  local version = (size - 17) // 4
  -- The patterns, drawn apart, mark which modules hold no data.
  local patterns: Grid = { size = size, dark = {}, fixed = {} }
  function_patterns(patterns, version, shape("M"))
  local modules: mut {integer: boolean} = {}
  for i, v in pairs(dark) do
    modules[i] = v
  end
  local g: Grid = { size = size, dark = modules, fixed = patterns.fixed }
  local format = read_format(g)
  if format == nil then return nil, "qr: the format information is unreadable" end
  local level, mask = format.level, format.mask
  local s = shape(level)
  local read: Qr.Code = { version = version, size = size, level = level, mask = mask, modules = dark }
  apply_mask(g, mask)
  -- The codewords, in the order [`codewords`] placed them.
  local all = bytes(raw_modules(version) // 8)
  local i, total = 0, all.n * 8
  local right = size - 1
  while right >= 1 do
    if right == 6 then right = 5 end
    for vertical = 0, size - 1 do
      for j = 0, 1 do
        local x = right - j
        local y = if ((right + 1) & 2) == 0 then size - 1 - vertical else vertical end
        if not is_fixed(g, x, y) and i < total then
          if is_dark(g, x, y) then
            local at = (i >> 3) + 1
            all.at[at] = byte_at(all, at) | (1 << (7 - (i & 7)))
          end
          i = i + 1
        end
      end
    end
    right = right - 2
  end
  local opened, trouble = deinterleave(all, version, s)
  if opened == nil then return nil, trouble end
  local text, why = segments(opened.data, version)
  if text == nil then return nil, why end
  return { text = text, code = read, corrected = opened.mended }, ""
end

--- Whether a module of `rows` is dark.
local function any_dark(rows: {{boolean}}): boolean
  for _, row in ipairs(rows) do
    for _, v in ipairs(row) do
      if v then return true end
    end
  end
  return false
end

--- Trims the light border from `rows` and returns the side length and the dark modules keyed by `y * side + x`, or
--- nil and a reason. When `flip` is true, light modules are read as dark.
local function trimmed(rows: {{boolean}}, flip: boolean): integer?, {integer: boolean}, string
  local top, bottom, left, right = math.maxinteger, -1, math.maxinteger, -1
  for y, row in ipairs(rows) do
    for x, v in ipairs(row) do
      if v ~= flip then
        top, bottom = math.min(top, y), math.max(bottom, y)
        left, right = math.min(left, x), math.max(right, x)
      end
    end
  end
  if bottom < 0 then return nil, {}, "qr: no module is dark" end
  local side = right - left + 1
  if bottom - top + 1 ~= side then
    return nil, {}, ("qr: the dark modules span %d by %d, not a square"):format(side, bottom - top + 1)
  end
  local dark: mut {integer: boolean} = {}
  for y = top, bottom do
    local row = rows[y] or {}
    for x = left, right do
      if (row[x] == true) ~= flip then dark[(y - top) * side + (x - left)] = true end
    end
  end
  return side, dark, ""
end

-- Qr.decode, its failure in words.
local function decode_text(rows: {{boolean}}): Qr.Decoded?, string
  local side, dark, why = trimmed(rows, false)
  local found: Qr.Decoded? = nil
  if side ~= nil then found, why = decode_modules(side, dark) end
  if found ~= nil then return found, "" end
  local flipped_side, flipped, flipped_why = trimmed(rows, true)
  if flipped_side ~= nil then
    local again, _ = decode_modules(flipped_side, flipped)
    if again ~= nil then return again, "" end
  elseif not any_dark(rows) then
    why = flipped_why
  end
  return nil, why
end

--- Reads a code from `rows`, where `rows[y][x]` is true for a dark module, starting at 1 in the top left. It skips a
--- light quiet zone around the code and also reads codes drawn light on dark. It mends what the code's error
--- correction can. Returns nil and a Failure if the modules are not a code or more is lost than its level mends.
---
---     local code = assert(Qr.encode("hello"))
---     print(assert(Qr.decode(Qr.rows(code))).text)  -- hello
function Qr.decode(rows: {{boolean}}): (Qr.Decoded) | (nil, Failure)
  local value, why = decode_text(rows)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- Returns `code`'s modules as rows, the format [`Qr.decode`] reads. `rows[y][x]` is true where dark, starting at 1
--- in the top left, with a light quiet zone of `quiet` modules (default 4, range 0 to 16) around the code.
function Qr.rows(code: Qr.Code, quiet?: integer): {{boolean}}
  local q = bounded(quiet, 4, 0, 16, "a quiet zone")
  local side = Qr.size(code, q)
  local rows: mut {{boolean}} = {}
  for y = 0, side - 1 do
    local row: mut {boolean} = {}
    for x = 0, side - 1 do
      row[#row + 1] = Qr.dark(code, x - q, y - q)
    end
    rows[#rows + 1] = row
  end
  return rows
end

-- What each half block puts ink on: the half above, the half below.
local INK_ABOVE <const>: {string: boolean} = { [" "] = false, ["\u{2580}"] = true, ["\u{2584}"] = false,
  ["\u{2588}"] = true }
local INK_BELOW <const>: {string: boolean} = { [" "] = false, ["\u{2580}"] = false, ["\u{2584}"] = true,
  ["\u{2588}"] = true }

--- Returns the ink of `drawing` (text [`Qr.text`] drew) as rows, or nil and a reason. It removes what copying from a
--- terminal, page or message adds: terminal escapes, no-break spaces (replaced with spaces), CRLF, surrounding blank
--- lines, trailing spaces, and any leading indent of spaces and tabs shared by all lines.
local function text_ink(drawing: string): {{boolean}}?, string
  local plain = (drawing:gsub("\27%[[%d;:?]*%a", ""):gsub("\u{a0}", " "))
  local lines: mut {string} = {}
  for line in (plain .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = (line:gsub("[ \t\r]+$", ""))
  end
  while #lines > 0 and lines[#lines]:match("^%s*$") ~= nil do table.remove(lines) end
  while #lines > 0 and lines[1]:match("^%s*$") ~= nil do table.remove(lines, 1) end
  if #lines == 0 then return nil, "qr: the text draws nothing" end
  -- The spaces and tabs every line that is not blank starts with: an
  -- indent, or a quiet zone drawn as spaces, which a reader can do without.
  local indent: string? = nil
  for _, line in ipairs(lines) do
    if line ~= "" then
      local lead = line:match("^[ \t]*") or ""
      if indent == nil then
        indent = lead
      else
        local n = 0
        while n < #indent and n < #lead and indent:byte(n + 1) == lead:byte(n + 1) do n = n + 1 end
        indent = indent:sub(1, n)
      end
    end
  end
  local cut = #(indent or "")
  for n, line in ipairs(lines) do
    lines[n] = line:sub(cut + 1)
  end
  local blocks = false
  for _, char in ipairs({ "\u{2580}", "\u{2584}", "\u{2588}" }) do
    if plain:find(char, 1, true) ~= nil then blocks = true end
  end
  local rows: mut {{boolean}} = {}
  if blocks then
    local width = 0
    for _, line in ipairs(lines) do
      width = math.max(width, utf8.len(line) or 0)
    end
    for n, line in ipairs(lines) do
      if utf8.len(line) == nil then return nil, ("qr: line %d is not UTF-8"):format(n) end
      local above: mut {boolean} = {}
      local below: mut {boolean} = {}
      for _, point in utf8.codes(line) do
        local char = utf8.char(point)
        local up, down = INK_ABOVE[char], INK_BELOW[char]
        if up == nil or down == nil then
          return nil, ("qr: line %d holds U+%04X, which no code draws"):format(n, point)
        end
        above[#above + 1], below[#below + 1] = up, down
      end
      -- A terminal can drop the spaces at a line's end.
      while #above < width do above[#above + 1], below[#below + 1] = false, false end
      rows[#rows + 1] = above
      rows[#rows + 1] = below
    end
    -- The last line's lower half is empty where the code's rows are odd.
    local last = rows[#rows] or {}
    local empty = true
    for _, v in ipairs(last) do
      if v then empty = false end
    end
    if empty then table.remove(rows) end
  else
    local width = 0
    for _, line in ipairs(lines) do
      width = math.max(width, #line + #line % 2)
    end
    for n, line in ipairs(lines) do
      local row: mut {boolean} = {}
      local padded = line .. (" "):rep(width - #line)
      for x = 1, width, 2 do
        local cell = padded:sub(x, x + 1)
        if cell ~= "##" and cell ~= "  " then
          return nil, ("qr: line %d holds %q, where a module is ## or two spaces"):format(n, cell)
        end
        row[#row + 1] = cell == "##"
      end
      rows[#rows + 1] = row
    end
  end
  return rows, ""
end

--- The modules of `svg`, an SVG [`Qr.svg`] drew, as rows; nil and why.
local function svg_rows(svg: string): {{boolean}}?, string
  local w, h = svg:match('viewBox="0 0 (%d+) (%d+)"')
  local side = math.tointeger(tonumber(w or ""))
  if side == nil or w ~= h or side < 1 or side > 209 then
    return nil, "qr: the SVG has no square viewBox of a module a unit"
  end
  local dark: mut {integer: boolean} = {}
  local d = svg:match('<path d="([^"]*)"') or ""
  local covered = 0
  for whole, xs, ys, ns, back in d:gmatch("(M(%d+),(%d+)h(%d+)v1h%-(%d+)z)") do
    covered = covered + #whole
    local x, y, n = math.tointeger(tonumber(xs)), math.tointeger(tonumber(ys)), math.tointeger(tonumber(ns))
    if x == nil or y == nil or n == nil or ns ~= back or y >= side or n > side - x then
      return nil, "qr: the SVG's path holds " .. whole .. ", which is not a run of modules inside it"
    end
    for i = x, x + n - 1 do
      dark[y * side + i] = true
    end
  end
  if covered ~= #d then return nil, "qr: the SVG's path is not the runs of modules Qr.svg draws" end
  local rows: mut {{boolean}} = {}
  for y = 0, side - 1 do
    local row: mut {boolean} = {}
    for x = 0, side - 1 do
      row[#row + 1] = dark[y * side + x] == true
    end
    rows[#rows + 1] = row
  end
  return rows, ""
end

-- Qr.decode_text, its failure in words.
local function read_text(drawing: string): Qr.Decoded?, string
  local rows: {{boolean}}?
  local why: string
  if drawing:find("<svg", 1, true) ~= nil then
    rows, why = svg_rows(drawing)
    if rows == nil then return nil, why end
    return decode_text(rows)
  end
  rows, why = text_ink(drawing)
  if rows == nil then return nil, why end
  -- Ink in the top left corner is the quiet zone drawn light: no ink is dark.
  local corner = (rows[1] or {})[1] == true
  if corner then
    local flipped: mut {{boolean}} = {}
    for _, row in ipairs(rows) do
      local r: mut {boolean} = {}
      for _, v in ipairs(row) do
        r[#r + 1] = not v
      end
      flipped[#flipped + 1] = r
    end
    rows = flipped
  end
  return decode_text(rows)
end

--- Reads the code in `drawing`, which must be an SVG from [`Qr.svg`] or text from [`Qr.text`]. For text, it accepts
--- half blocks or ASCII, inverted or normal, with or without color, with any quiet zone, and with or without
--- indentation. It refuses SVGs from other programs and images such as photos. Returns nil and a Failure if `drawing`
--- is not one of those drawings or [`Qr.decode`] cannot read the code.
---
---     local code = assert(Qr.encode("https://example.com/"))
---     print(assert(Qr.decode_text(Qr.text(code))).text)  -- https://example.com/
---     print(assert(Qr.decode_text(Qr.svg(code))).text)   -- https://example.com/
function Qr.decode_text(drawing: string): (Qr.Decoded) | (nil, Failure)
  local value, why = read_text(drawing)
  if value == nil then return nil, Failure.new(why) end
  return value
end

return Qr
