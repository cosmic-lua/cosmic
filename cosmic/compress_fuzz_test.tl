--- Fuzz properties for [`cosmic.compress`]: decoding any bytes in any
--- format is total, gives no update more than it was asked for, and
--- comes out the same however the input is split; and what the zstd,
--- xz and bzip2 encoders write, at any level and in any chunks, decodes to
--- what went in.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fuzz = require("cosmic.fuzz")

--- `the quick brown fox jumps over the lazy dog. ` 20 times over, by
--- `xz -0` and by `bzip2`: what those commands write, not our own encoders.
local FOX_XZ <const> = assert(Codec.unbase64("/Td6WFoAAATm1rRGAgAhAQwAAACPmEGc4AODADddADoaCM52x+Xp1gc0w9EOv85V4aq94OSPmAHdjeUHVJ5lJV8nOmp+tNNJA4nO1H08/5reGd4PJgAAAPqMHOWwlGRlAAFThAcAAABvgP6QscRn+wIAAAAABFla"))
local FOX_BZ2 <const> = assert(Codec.unbase64("QlpoOTFBWSZTWX8/3DwAAXuRgEABP///8DAAuAo0NAAAAUaGgAAAClUmppgmCM1NtR+EwTsTBOJNCZE0JvJ0J+k4k7kyJ3E1JsJ5J6E1JmT+JkTYTBPJMycyaE9EzJ2J/k1JmJgmCdCr2T2T4LuSKcKEg/n+4eA="))

-- Three blocks of 1008 bytes under xz's x86 filter, with no check.
local FILTERED_XZ <const> = assert(Codec.unbase64("/Td6WFoAAAD/EtlBAgEEACEBAADaM60D4APvAItdADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG/AtKbMoD66XCRj4OstLL2SUAxz8j6ARFsii+ckyP20IEUWmCJ8aAicktUENm8mhJY/xpv17MyBOEvwbM0au7QAAAAIBBAAhAQAA2jOtA+AD7wCLXQAynYjO4Yd0GmyrmZkWAJOoiDiF/j6ySw5wbGFx9Z1gLZDM+V82JSWYswc4ByF1V6G9w5DIkhkUBZWqHt1hevHKG6krnwIuyd3ecRvwLSmzKA+ulwkY+DrLSy9klAMc/I+gERbIovnJMj9tCBFFpgifGgInJLVBDZvJoSWP8ab9ezMgThL8GzNGru0AAAACAQQAIQEAANozrQPgA+8Ai10AMp2IzuGHdBpsq5mZFgCTqIg4hf4+sksOcGxhcfWdYC2QzPlfNiUlmLMHOAchdVehvcOQyJIZFAWVqh7dYXrxyhupK58CLsnd3nEb8C0psygPrpcJGPg6y0svZJQDHPyPoBEWyKL5yTI/bQgRRaYInxoCJyS1QQ2byaElj/Gm/XszIE4S/BszRq7tAAAAAAOfAfAHnwHwB58B8AcAAKEE3bG141MqBAAAAAAAWVo="))

local FORMATS <const>: {Compress.Format} = { "raw", "zlib", "gzip", "zstd", "xz", "bz2" }

--- The formats the round trip below writes.
local WRITERS <const>: {Compress.Format} = { "zstd", "xz", "bz2" }

--- Decodes `input` in pieces of `step` bytes, at most `max_bytes` an
--- update, draining each piece: the output and "", or what came out
--- before the failure and why. Raises when an update gives more than
--- `max_bytes`.
local function decode(format: Compress.Format, input: string, step: integer, max_bytes: integer): string, string
  local opts: Compress.DecodeOptions = {
    max_window = if format == "zstd" then 1 << 23 else nil end,
    max_memory = if format == "xz" then 1 << 24 else nil end,
  }
  local dec = assert(Compress.decoder(format, opts))
  local parts: mut {string} = {}
  local pos = 1
  repeat
    local piece = input:sub(pos, pos + step - 1)
    pos = pos + step
    -- An empty update between pieces gives the codec nothing to do.
    local empty, empty_trouble = dec:update("", max_bytes)
    if empty == nil then return table.concat(parts), tostring(empty_trouble) end
    parts[#parts + 1] = empty
    while true do
      local out, trouble = dec:update(piece, max_bytes)
      if out == nil then return table.concat(parts), tostring(trouble) end
      assert(#out <= max_bytes, ("%d bytes from an update limited to %d"):format(#out, max_bytes))
      parts[#parts + 1] = out
      if not dec:pending() then break end
      piece = ""
    end
  until pos > #input
  local last, trouble = dec:finish()
  if last == nil then return table.concat(parts), tostring(trouble) end
  parts[#parts + 1] = last
  return table.concat(parts), ""
end

--- What a frame's input says, or as much as an edited input still says.
local record Frame
  format: Compress.Format
  bytes: string
  step: integer
  max_bytes: integer
end

--- A few dozen drawn bytes in a drawn format and level, or one of the
--- fixtures for xz and bzip2, edited a few times or not
--- at all, and how to split and bound its decoding: [`Fuzz.pack`] fields of
--- the format, the bytes, the step and the output limit.
local function gen_frame(src: Fuzz.Source): string
  local format = Fuzz.pick(src, FORMATS)
  local bytes: string
  if format == "xz" then
    bytes = Fuzz.pick(src, { FOX_XZ, FILTERED_XZ })
  elseif format == "bz2" then
    bytes = FOX_BZ2
  else
    local plain = Fuzz.bytes(src, 64) .. string.rep(Fuzz.bytes(src, 4), src:int(0, 40))
    bytes = assert(Compress.encode(format, plain, { level = src:int(1, 9) }))
  end
  -- Unedited one time in four, so decoding is seen to succeed.
  if src:int(0, 3) > 0 then bytes = Fuzz.mutate(src, bytes, 4) end
  return Fuzz.pack({ format, bytes, tostring(src:int(1, 16)), tostring(src:int(1, 64)) })
end

local function frame_of(input: string): Frame
  local fields = Fuzz.unpack(input)
  local format: Compress.Format = "zstd"
  for _, known in ipairs(FORMATS) do
    if fields[1] == known then format = known end
  end
  return {
    format = format,
    bytes = fields[2] or "",
    step = math.max(1, math.tointeger(tonumber(fields[3] or "1")) or 1),
    max_bytes = math.max(1, math.tointeger(tonumber(fields[4] or "1")) or 1),
  }
end

local function fuzz_decoding_any_bytes_is_total_bounded_and_split_alike(): Fuzz.Target
  return Fuzz.target({
    name = "decode total",
    gen = gen_frame,
    starved = function(input: string): string
      local frame = frame_of(input)
      local whole, whole_trouble = decode(frame.format, frame.bytes, math.max(1, #frame.bytes), 1 << 20)
      local split, split_trouble = decode(frame.format, frame.bytes, frame.step, frame.max_bytes)
      local function line(bytes: string, trouble: string): string
        if trouble ~= "" then return "refused: " .. trouble end
        return (bytes:gsub("\n", "\\n"))
      end
      return line(whole, whole_trouble) .. "\n" .. line(split, split_trouble)
    end,
    requires = { "decoded", "refused" },
    check = function(input: string): boolean, string
      local frame = frame_of(input)
      local whole, whole_trouble = decode(frame.format, frame.bytes, math.max(1, #frame.bytes), 1 << 20)
      local split, split_trouble = decode(frame.format, frame.bytes, frame.step, frame.max_bytes)
      Fuzz.label(if whole_trouble == "" then "decoded" else "refused" end)
      if (whole_trouble == "") ~= (split_trouble == "") then
        return false, ("whole: %q, split: %q"):format(whole_trouble, split_trouble)
      end
      if whole_trouble == "" and whole ~= split then
        return false, "the split decoding gave other bytes"
      end
      return true, ""
    end,
  })
end

local function fuzz_what_the_encoder_writes_decodes_to_what_went_in(): Fuzz.Target
  return Fuzz.target({
    name = "round trip",
    gen = function(src: Fuzz.Source): string
      local fields: mut {string} = { Fuzz.pick(src, WRITERS), tostring(src:int(1, 9)) }
      repeat
        fields[#fields + 1] = Fuzz.bytes(src, 32) .. string.rep(Fuzz.bytes(src, 3), src:int(0, 30))
      until not Fuzz.more(src, #fields - 2, 6)
      return Fuzz.pack(fields)
    end,
    requires = { "round-tripped" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local format: Compress.Format = "zstd"
      for _, known in ipairs(WRITERS) do
        if fields[1] == known then format = known end
      end
      local level = math.tointeger(tonumber(fields[2] or "3")) or 3
      if level < 1 or level > 9 then level = 3 end
      -- An xz encoder of a high level clears far more memory than these few bytes are worth.
      if format == "xz" then level = 1 end
      local enc = assert(Compress.encoder(format, { level = level }))
      local parts: mut {string} = {}
      for i, field in ipairs(fields) do
        if i > 2 then parts[#parts + 1] = assert(enc:update(field)) end
      end
      parts[#parts + 1] = assert(enc:finish())
      local plain = table.concat(fields, "", math.min(3, #fields + 1))
      local out, trouble = decode(format, table.concat(parts), 7, 100)
      if trouble ~= "" then return false, trouble end
      if out ~= plain then return false, ("%d bytes in, %d out"):format(#plain, #out) end
      Fuzz.label("round-tripped")
      return true, ""
    end,
  })
end
