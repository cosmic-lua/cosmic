local Array = require("cosmic.array")
--- Proves the streaming codecs round-trip, decode published vectors,
--- and refuse corrupt or truncated input rather than returning
--- something wrong.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")
local raw_compress = require("internal.cosmic.compress")

Test.policy{ cpu_features = true }

local formats: {Compress.Format} = { "raw", "zlib", "gzip" }

-- Feeds `data` through `stream` in pieces of `size` bytes (the whole of
-- it in one piece when `size` is nil), draining each piece's held
-- output, collecting every update's output plus finish's, and returns
-- it with the error `finish` gives, if any.
local function drive(stream: Compress.Stream, data: string, size?: integer): string, string
  local parts: mut {string} = {}
  local step = size or #data
  if step < 1 then step = 1 end
  local pos = 1
  while pos <= #data do
    local piece = data:sub(pos, pos + step - 1)
    while true do
      local out, trouble = stream:update(piece)
      if out == nil then
        return "", tostring(trouble)
      end
      parts[#parts + 1] = out
      if not stream:pending() then break end
      piece = ""
    end
    pos = pos + step
  end
  local last, trouble = stream:finish()
  if last == nil then
    return table.concat(parts), tostring(trouble)
  end
  parts[#parts + 1] = last
  return table.concat(parts), ""
end

local function roundtrip(format: Compress.Format, plain: string, chunk_size?: integer)
  local enc = assert(Compress.encoder(format))
  local packed, enc_trouble = drive(enc, plain, chunk_size)
  assert(enc_trouble == "", enc_trouble)

  local dec = assert(Compress.decoder(format))
  local out, dec_trouble = drive(dec, packed, chunk_size)
  assert(dec_trouble == "", dec_trouble)
  assert(out == plain, format .. ": " .. tostring(#out) .. " vs " .. tostring(#plain))
  assert(dec:done())
end

local function test_raw_zlib_gzip_roundtrip_many_small_chunks()
  local plain = string.rep("the quick brown fox jumps over the lazy dog. ", 500)
  for _, format in ipairs(formats) do
    roundtrip(format, plain, 7)
  end
end

local function test_raw_zlib_gzip_roundtrip_one_big_chunk()
  -- 8 MB of semi-compressible data: large enough that the codec cannot
  -- know its size up front and must stream through its output buffer
  -- more than once.
  local piece = string.rep("cosmic ", 97) .. "\0\1\2\3"
  local plain = string.rep(piece, (8 * 1024 * 1024) // #piece + 1)
  for _, format in ipairs(formats) do
    roundtrip(format, plain)
  end
end

local function test_raw_zlib_gzip_roundtrip_a_block_flushed_at_the_finish()
  -- Bytes that do not compress, just past the tokens of one block
  -- (16,384): the finish drains the lookahead, which ends a block on the
  -- way, and the final block must still follow.
  local bytes: mut {string} = {}
  local x = 1
  for i = 1, 16385 do
    x = (x * 1103515245 + 12345) & 0xffffffff
    bytes[i] = string.char((x >> 16) & 0xff)
  end
  local plain = table.concat(bytes)
  for _, format in ipairs(formats) do
    roundtrip(format, plain)
  end
end

local function test_gzip_known_vector_decodes()
  -- `printf 'hello, cosmic!' | gzip -9 -n`
  local vector = "\31\139\8\0\0\0\0\0\2\3\203\72\205\201\201\215\81\72\206\47\206\205\76\86\4\0\92\110\87\198\14\0\0\0"
  local dec = assert(Compress.decoder("gzip"))
  local out, trouble = drive(dec, vector, 1)
  assert(tostring(trouble) == "", trouble)
  assert(out == "hello, cosmic!", out)
  assert(dec:done())
  assert(dec:rest() == "")
end

local function test_gzip_multi_member_decodes_every_member()
  -- gzip.compress(b"first") .. gzip.compress(b"second"), both mtime 0
  local vector = "\31\139\8\0\0\0\0\0\2\3\75\203\44\42\46\1\0\87\238\113\146\5\0\0\0" ..
    "\31\139\8\0\0\0\0\0\2\3\43\78\77\206\207\75\1\0\105\17\31\182\6\0\0\0"
  local dec = assert(Compress.decoder("gzip"))
  local out, trouble = drive(dec, vector)
  assert(tostring(trouble) == "", trouble)
  assert(out == "firstsecond", out)
  assert(dec:done())
end

local function test_gzip_trailing_bytes_after_the_stream_become_rest()
  local member = "\31\139\8\0\0\0\0\0\2\3\203\72\205\201\201\215\81\72\206\47\206\205\76\86\4\0\92\110\87\198\14\0\0\0"
  local dec = assert(Compress.decoder("gzip"))
  local out1 = assert(dec:update(member))
  assert(not dec:done())
  local out2 = assert(dec:update("trailer bytes"))
  assert(dec:done())
  assert(dec:rest() == "trailer bytes")
  local last = assert(dec:finish())
  assert(out1 .. out2 .. last == "hello, cosmic!")
end

local function test_gzip_corrupt_crc_is_refused()
  local vector = "\31\139\8\0\0\0\0\0\2\3\203\72\205\201\201\215\81\72\206\47\206\205\76\86\4\0\92\110\87\199\14\0\0\0"
  local dec = assert(Compress.decoder("gzip"))
  local _, trouble = drive(dec, vector)
  assert(trouble ~= "" and trouble:find("CRC", 1, true) ~= nil, trouble)
end

--- A member with FNAME and FHCRC, as `gzip.decompress` reads it; its
--- header CRC is the low 16 bits of the CRC-32 of the header before it.
local NAMED_HCRC_HEADER = "\31\139\8\10\0\0\0\0\2\3a\0"
local HELLO_BODY = "\203\72\205\201\201\215\81\72\206\47\206\205\76\86\4\0\92\110\87\198\14\0\0\0"

local function test_a_gzip_header_crc_is_checked_however_the_input_is_split()
  local good = NAMED_HCRC_HEADER .. "\103\224" .. HELLO_BODY
  local bad = NAMED_HCRC_HEADER .. "\104\224" .. HELLO_BODY
  for _, size in ipairs({ 1, 3, #good }) do
    local out, trouble = drive(assert(Compress.decoder("gzip")), good, size)
    assert(tostring(trouble) == "" and out == "hello, cosmic!", trouble)
    local _, refused = drive(assert(Compress.decoder("gzip")), bad, size)
    assert(refused == "compress: gzip header CRC mismatch", refused)
    -- The second member's header CRC counts its own header alone.
    local twice, again = drive(assert(Compress.decoder("gzip")), good .. good, size)
    assert(again == "" and twice == "hello, cosmic!hello, cosmic!", again)
  end
end

local function test_a_gzip_header_with_reserved_flags_is_refused()
  local reserved = "\31\139\8\32\0\0\0\0\2\3" .. HELLO_BODY
  local _, trouble = drive(assert(Compress.decoder("gzip")), reserved)
  assert(tostring(trouble) == "compress: gzip header sets reserved flags", trouble)
end

local function test_zlib_and_raw_truncated_input_errors_on_finish()
  local both: {Compress.Format} = { "raw", "zlib" }
  for _, format in ipairs(both) do
    local enc = assert(Compress.encoder(format))
    local packed = assert(drive(enc, string.rep("abcdefgh", 200)))
    local dec = assert(Compress.decoder(format))
    assert(dec:update(packed:sub(1, #packed - 4)))
    local last, trouble = dec:finish()
    assert(last == nil, tostring(trouble))
  end
end

local function test_gzip_truncated_mid_header_errors_on_finish()
  local dec = assert(Compress.decoder("gzip"))
  assert(dec:update("\31\139\8"))
  local last, trouble = dec:finish()
  assert(last == nil, tostring(trouble))
end

local function test_corrupt_deflate_data_is_refused()
  local dec = assert(Compress.decoder("zlib"))
  local out, trouble = dec:update("not a zlib stream at all, just garbage")
  assert(out == nil, tostring(trouble))
  -- The core's own Failure: no wrapper re-wraps its words.
  assert(trouble.kind == "other" and trouble.errno == 0 and trouble.message:find("^compress: ") ~= nil, trouble)
  assert(tostring(trouble) == trouble.message, tostring(trouble))
end

--- Bytes that look random and are the same on every run.
local function random_like(size: integer): string
  local parts: mut {string} = {}
  for i = 1, size // 32 + 1 do
    parts[i] = Hash.digest("sha256", tostring(i))
  end
  return table.concat(parts):sub(1, size)
end

--- A flush gives out all that went in, and ends with an empty stored block, wherever the compressor's own blocks end:
--- one that it writes as the flush drains its lookahead (bytes that do not compress, just past 31 KiB or twice that; or
--- its buffer of codes full) once left the rest behind.
local function test_a_flush_gives_out_all_that_went_in()
  local bytes = random_like(64000)
  local digits = Codec.hex(random_like(60000))
  local inputs: mut {string} = { "", "a", ("a"):rep(100000) }
  for size = 31700, 32050 do
    table.insert(inputs, bytes:sub(1, size))
  end
  for size = 63450, 63800, 7 do
    table.insert(inputs, bytes:sub(1, size))
  end
  for size = 60000, 120000, 501 do
    table.insert(inputs, digits:sub(1, size))
  end
  local shared, reads <close> = assert(raw_compress.deflater("raw")), assert(raw_compress.inflater("raw"))
  for _, plain in ipairs(inputs) do
    local alone <close> = assert(raw_compress.deflater("raw"))
    local packed = assert(alone:update(plain)) .. alone:flush()
    assert(packed:sub(-4) == "\0\0\255\255", tostring(#plain))
    -- What follows a flush, another flush too, ends the stream well.
    packed = packed .. alone:flush() .. assert(alone:update("z")) .. assert(alone:finish())
    assert(Compress.decode("raw", packed) == plain .. "z", tostring(#plain))
    -- One stream flushed over and over gives each input by itself.
    local piece = assert(shared:update(plain)) .. shared:flush()
    assert(reads:update(piece) == plain and not reads:pending(), tostring(#plain))
  end
  assert(shared:finish())
end

--- A deflater of a smaller window makes no match further back than it, and one just as far. Random
--- bytes that repeat only one past the window hardly get shorter; however they are fed and flushed, they inflate to themselves.
local function keeps_to_its_window(level: integer)
  for bits = 9, 15 do
    local window = 1 << bits
    for _, period in ipairs({ window, window + 1 }) do
      local plain = random_like(period):rep(200000 // period)
      for _, step in ipairs({ 100, 250, 5000, #plain }) do
        local deflater = assert(raw_compress.deflater("raw", level, bits))
        local parts: mut {string} = {}
        for at = 1, #plain, step do
          parts[#parts + 1] = assert(deflater:update(plain:sub(at, at + step - 1)))
          if step == 250 or step == 5000 then parts[#parts + 1] = deflater:flush() end
        end
        parts[#parts + 1] = assert(deflater:finish())
        local packed = table.concat(parts)
        local case = ("%d bits, period %d, step %d: %d of %d"):format(bits, period, step, #packed, #plain)
        assert(Compress.decode("raw", packed) == plain, case)
        if period <= window then
          assert(#packed < #plain // 2, case)
        else
          assert(#packed > (#plain * 3) // 4, case)
        end
      end
    end
  end
end

local function test_a_deflater_keeps_to_its_window()
  -- Level 1 takes the first match it finds, 6, the default, puts it off, and 9 for longer.
  keeps_to_its_window(1)
  keeps_to_its_window(6)
  keeps_to_its_window(9)
  Test.raises(function() local _, _ = raw_compress.deflater("raw", nil, 8) end, "window_bits must be 9 to 15")
  Test.raises(function() local _, _ = raw_compress.deflater("raw", nil, 16) end, "window_bits must be 9 to 15")
end

--- Puts `list` in an order that looks random and is the same on every run.
local function shuffle(list: mut {integer})
  local bytes = random_like(3 * #list)
  for i = #list, 2, -1 do
    local j = (bytes:byte(3 * i - 2)! | (bytes:byte(3 * i - 1)! << 8)) % i + 1
    list[i], list[j] = list[j]!, list[i]!
  end
end

--- The three ways deflate writes a block, by its first three bits: bytes that do not compress are stored, a few are
--- written with the fixed codes, and text with codes made for it. The last input is made so that the
--- lengths of its code would take 8 bits at best in their own code, which may have 7.
local function test_a_block_is_written_the_smallest_way()
  -- How many byte values, all odd, take each length of code: a value is seen 1 << (12 - length) times.
  local lengths: mut {integer} = {}
  for length, values in ipairs({ 0, 0, 4, 1, 2, 14, 21, 3, 8, 5, 36 }) do
    for _ = 1, values do
      lengths[#lengths + 1] = length
    end
  end
  shuffle(lengths)
  local steep: mut {integer} = {}
  for value, length in ipairs(lengths) do
    for _ = 1, 1 << (12 - length) do
      steep[#steep + 1] = 2 * value - 1
    end
  end
  shuffle(steep)
  local record Case
    name: string
    plain: string
    kind: integer
    most: integer
  end
  local cases: {Case} = {
    { name = "nothing", plain = "", kind = 1, most = 2 },
    { name = "a word", plain = "hello", kind = 1, most = 7 },
    { name = "random", plain = random_like(16000), kind = 0, most = 16005 },
    { name = "text", plain = Codec.hex(random_like(8000)), kind = 2, most = 8800 },
    { name = "steep", plain = string.char(table.unpack(steep)), kind = 2, most = 2860 },
  }
  for _, case in ipairs(cases) do
    for level = 1, 9 do
      local packed = assert(Compress.encode("raw", case.plain, { level = level }))
      local first = packed:byte(1)
      assert((first! & 1) == 1 and ((first! >> 1) & 3) == case.kind, ("%s: %d"):format(case.name, first))
      assert(#packed <= case.most, ("%s: %d bytes"):format(case.name, #packed))
      assert(Compress.decode("raw", packed) == case.plain, case.name)
    end
  end
end

--- What a deflater writes follows from its input, its level and where it was flushed: not from how the input was split,
--- nor from what the compressor it reuses held before.
local function test_a_deflaters_bytes_do_not_follow_the_split()
  local text = Codec.hex(random_like(9000)):rep(5) .. random_like(50000) .. ("ab"):rep(40000) .. Codec.hex(random_like(40000))
  for _, format in ipairs(formats) do
    for level = 1, 9, 4 do
      local whole = assert(Compress.encode(format, text, { level = level }))
      for _, size in ipairs({ 997, 32768, 100000 }) do
        assert(Compress.encode(format, random_like(size)))
        local packed, trouble = drive(assert(Compress.encoder(format, { level = level })), text, size)
        assert(trouble == "" and packed == whole, ("%s, level %d, %d at a time"):format(format, level, size))
      end
      assert(Compress.decode(format, whole) == text, format)
    end
  end
end

local function test_only_a_deflater_is_flushed()
  local gzip = assert(raw_compress.deflater("gzip"))
  local packed = gzip:flush() .. assert(gzip:update("one")) .. gzip:flush() .. assert(gzip:finish())
  assert(Compress.decode("gzip", packed) == "one")
  Test.raises(function() local _ = gzip:flush() end, "finished")
  local inflater = assert(raw_compress.inflater("raw"))
  Test.raises(function() local _ = inflater:flush() end, "only a deflater")
end

--- The core's codec makes its Failure through cosmic.failure, requiring
--- it where it is not loaded yet, and gives its words alone where it
--- cannot be required (core/fail.h's cosmic_failure_from_top).
local function test_a_core_failure_requires_cosmic_failure_or_gives_words()
  -- A chunk of Lua, because the checker would not let a test unload a module.
  local chunk = assert(load([[
    local raw, package = ...
    local garbage = "not a zlib stream at all, just garbage"
    local loaded, searchers = package.loaded["cosmic.failure"], package.searchers
    package.loaded["cosmic.failure"] = nil
    local _, required = assert(raw.inflater("zlib")):update(garbage)
    package.loaded["cosmic.failure"], package.searchers = nil, {}
    local _, words = assert(raw.inflater("zlib")):update(garbage)
    package.loaded["cosmic.failure"], package.searchers = loaded, searchers
    return required.kind, tostring(required):find("^compress: ") ~= nil, type(words), tostring(words):find("^compress: ") ~= nil
  ]]))
  local kind, said, words_type, words_said: any, any, any, any = chunk(raw_compress, package)
  assert(kind == "other" and said == true, "the core requires cosmic.failure for its Failure")
  -- The .d.tl names a Failure; without cosmic.failure the core gives words.
  assert(words_type == "string" and words_said == true, "without cosmic.failure the core gives words")
end

-- A gzip member whose deflate body is a dynamic block with no codes at
-- all: every code-length code's length is zero, so every literal's is
-- too. An earlier decoder took that as literal 0 of zero bits, forever,
-- from these bytes (the head of the input a fuzz run of cosmic.archive
-- found). The zeros after the block's first bytes are input to spare,
-- so the decoder takes its fast path rather than waiting for more.
local NO_CODES_GZIP <const> = "\31\139\8\0\0\0\0\0\0\255\237\211" .. string.rep("\0", 12)

-- A raw deflate dynamic block whose literal/length table holds one
-- code, end-of-block's, one bit long: `0` ends the block, `1` is no
-- code at all. This is the block's header and tables; the byte after
-- it holds the data: "\31" a well-formed empty block, "\95" the `1`.
local EOB_ONLY <const> = "\5\224\129\8\0\0\0\0\32\248\91"

local function test_a_block_with_no_codes_is_refused_rather_than_decoded_forever()
  local both: {Compress.Format} = { "gzip", "raw" }
  for _, format in ipairs(both) do
    local bytes = if format == "gzip" then NO_CODES_GZIP else NO_CODES_GZIP:sub(11) end
    local dec = assert(Compress.decoder(format))
    -- One update is enough: before, it returned a full megabyte of
    -- zeros, and every update after it another.
    local out, trouble = dec:update(bytes)
    assert(out == nil and tostring(trouble) == "compress: corrupt compressed data (no Huffman codes)", format .. ": " .. tostring(out and #out))
    local one_shot, why = Compress.decode(format, bytes)
    assert(one_shot == nil and tostring(why):find("^compress: ") ~= nil, format)
  end
end

local function test_bits_that_name_no_code_are_refused()
  -- The one code the table holds decodes.
  local dec = assert(Compress.decoder("raw"))
  local out: string?
  local trouble: string
  out, trouble = drive(dec, EOB_ONLY .. "\31")
  assert(out == "" and trouble == "", trouble)
  -- The bits no code has, followed by 8 bytes (read on the fast
  -- path), 2 or 3 (the slow path, which has enough to decode with), or
  -- none. One update each, so a decoder returning zeros for them
  -- fails here rather than looping.
  local record Case
    tail: string
    want: string
  end
  local cases: {Case} = {
    { tail = string.rep("\0", 8), want = "compress: corrupt compressed data (bad Huffman code)" },
    { tail = string.rep("\0", 2), want = "compress: corrupt compressed data (bad Huffman code)" },
    { tail = string.rep("\0", 3), want = "compress: corrupt compressed data (bad Huffman code)" },
    { tail = "", want = "compress: corrupt compressed data (bad Huffman code)" },
  }
  for _, case in ipairs(cases) do
    local tail, want = case.tail, case.want
    dec = assert(Compress.decoder("raw"))
    local got, why = dec:update(EOB_ONLY .. "\95" .. tail)
    if got ~= nil then
      assert(got == "" and not dec:pending(), tostring(#tail) .. ": " .. tostring(#got) .. " bytes out")
      got, why = dec:finish()
    end
    out, trouble = got, tostring(why)
    assert(out == nil and trouble == want, tostring(#tail) .. ": " .. trouble)
  end
end

--- Raw deflate streams zlib refuses, each made by hand and checked
--- against zlib's own inflate.
--- Each is refused whole and a byte at a time, so a check that counts
--- what came before a match holds across updates too.
local function test_what_zlib_refuses_is_refused()
  local record Case
    name: string
    bytes: string
    why: string
  end
  local cases: {Case} = {
    { name = "fixed literal/length symbol 286", bytes = "\27\3\0\0\0\0\0\0\0\0",
      why = "bad Huffman code" },
    { name = "fixed distance symbol 30", bytes = "\75\4\62\0\0\0\0\0\0\0\0",
      why = "bad Huffman code" },
    { name = "a distance past the first byte", bytes = "\75\4\66\0",
      why = "bad distance" },
    { name = "HLIT of 287", bytes = "\245\0\0\0\0\0\0\0\0\0\0",
      why = "bad literal/length code count" },
    { name = "HDIST of 32", bytes = "\5\31\0\0\0\0\0\0\0\0\0",
      why = "bad distance code count" },
    { name = "one distance code two bits long",
      bytes = "\5\192\1\4\0\0\0\128\32" .. string.rep("\0", 12) .. "\1" .. string.rep("\0", 19) .. "\45" .. string.rep("\0", 8),
      why = "bad Huffman code (under-subscribed)" },
    { name = "a code-length table of one code", bytes = "\5\0\0\4\0\0\0\0\0\0\0\0",
      why = "bad Huffman code (under-subscribed)" },
    { name = "no end-of-block code",
      bytes = "\5\192\1\4\0\0\0\0\16" .. string.rep("\0", 12) .. "\3" .. string.rep("\0", 19) .. "\1" .. string.rep("\0", 8),
      why = "missing end-of-block code" },
  }
  for _, case in ipairs(cases) do
    for _, size in ipairs({ #case.bytes, 1 }) do
      local out, trouble = drive(assert(Compress.decoder("raw")), case.bytes, size)
      assert(trouble == "compress: corrupt compressed data (" .. case.why .. ")",
        ("%s, %d at a time: %q, %d bytes out"):format(case.name, size, trouble, #out))
    end
    local one_shot, why = Compress.decode("raw", case.bytes)
    assert(one_shot == nil and tostring(why):find(case.why, 1, true) ~= nil, case.name .. ": " .. tostring(why))
  end
  -- What zlib takes still decodes: a match two back after two bytes,
  -- and a distance table of one code one bit long.
  local good: {{string}} = {
    { "\75\76\2\66\0", "ababa" },
    { "\5\192\1\4\0\0\0\0\16" .. string.rep("\0", 12) .. "\1" .. string.rep("\0", 18) .. "\128\5", "a" },
  }
  for _, case in ipairs(good) do
    for _, size in ipairs({ #assert(case[1]), 1 }) do
      local out, trouble = drive(assert(Compress.decoder("raw")), assert(case[1]), size)
      assert(trouble == "" and out == case[2], trouble)
    end
  end
end

--- Every piece of `packed` fed through `dec`, `size` bytes at a time,
--- counting what comes out rather than keeping it: the bytes out, or
--- nil and why not.
local function count_out(dec: Compress.Stream, packed: string, size: integer): integer?, string
  local total = 0
  for pos = 1, #packed, size do
    local piece = packed:sub(pos, pos + size - 1)
    repeat
      local out, trouble = dec:update(piece)
      if out == nil then return nil, tostring(trouble) end
      total = total + #out
      piece = ""
    until not dec:pending()
  end
  local last, trouble = dec:finish()
  if last == nil then return nil, tostring(trouble) end
  return total + #last, ""
end

local function test_deflates_most_compressible_stream_decodes()
  -- Zeros at level 9 come near deflate's largest ratio (1032 to 1), so
  -- one byte of input gives many matches; whole and a byte at a time.
  local size = 100 << 20
  local both: {Compress.Format} = { "raw", "gzip" }
  for _, format in ipairs(both) do
    local enc = assert(Compress.encoder(format, { level = 9 }))
    local parts: mut {string} = {}
    local zeros = string.rep("\0", 1 << 20)
    for _ = 1, size >> 20 do
      parts[#parts + 1] = assert(enc:update(zeros))
    end
    parts[#parts + 1] = assert(enc:finish())
    local packed = table.concat(parts)
    assert(#packed * 1000 < size, format .. " packed to " .. tostring(#packed))
    for _, piece in ipairs({ #packed, 1 }) do
      local total, trouble = count_out(assert(Compress.decoder(format)), packed, piece)
      assert(total == size, format .. " in pieces of " .. tostring(piece) .. ": " .. tostring(total) .. " " .. trouble)
    end
  end
end

local function test_bz2_known_vector_decodes_one_byte_at_a_time()
  -- `printf 'hello, cosmic!' | bzip2 -9`
  local vector = "\66\90\104\57\49\65\89\38\83\89\153\84\167\133\0\0\3\17\128\96\4\10\102\136\0\32\0\34\0\30\160\128\105\166\135\131\39\44\211\152\60\93\201\20\225\66\66\101\82\158\20"
  local dec = assert(Compress.decoder("bz2"))
  local out, trouble = drive(dec, vector, 1)
  assert(tostring(trouble) == "", trouble)
  assert(out == "hello, cosmic!", out)
  assert(dec:done())
end

local function test_bz2_multi_stream_decodes_every_stream()
  -- bz2.compress(b"first") .. bz2.compress(b"second")
  local vector = "\66\90\104\57\49\65\89\38\83\89\178\57\11\221\0\0\0\1\128\1\32\28\0\32\0\33\131\65\154\2\92\113\119\36\83\133\9\11\35\144\189\208" ..
    "\66\90\104\57\49\65\89\38\83\89\38\138\2\52\0\0\2\129\128\14\1\136\0\32\0\34\24\104\48\7\2\152\93\201\20\225\66\64\154\40\8\208"
  local dec = assert(Compress.decoder("bz2"))
  local out, trouble = drive(dec, vector)
  assert(tostring(trouble) == "", trouble)
  assert(out == "firstsecond", out)
  assert(dec:done())
end

local function test_bz2_truncated_input_errors_on_finish()
  local vector = "\66\90\104\57\49\65\89\38\83\89\153\84\167\133\0\0\3\17\128\96\4\10\102\136\0\32\0\34\0\30\160\128\105\166\135\131\39\44\211\152\60\93\201\20\225\66\66\101\82\158\20"
  local dec = assert(Compress.decoder("bz2"))
  assert(dec:update(vector:sub(1, #vector - 5)))
  local last, trouble = dec:finish()
  assert(last == nil, tostring(trouble))
end

local function test_bz2_corrupt_magic_is_refused()
  local dec = assert(Compress.decoder("bz2"))
  local out, trouble = dec:update("not a bzip2 stream")
  assert(out == nil, tostring(trouble))
end

local function test_xz_known_vector_decodes_one_byte_at_a_time()
  -- `printf 'hello, cosmic!' | xz -c`
  local vector = "\253\55\122\88\90\0\0\4\230\214\180\70\2\0\33\1\28\0\0\0\16\207\88\204\1\0\13\104\101\108\108\111\44\32\99\111\115\109\105\99\33\0\0\0\195\231\225\101\211\83\88\122\0\1\38\14\8\27\224\4\31\182\243\125\1\0\0\0\0\4\89\90"
  local dec = assert(Compress.decoder("xz"))
  local out, trouble = drive(dec, vector, 1)
  assert(tostring(trouble) == "", trouble)
  assert(out == "hello, cosmic!", out)
  assert(dec:done())
end

local function test_xz_multi_stream_decodes_every_stream()
  -- `xz -c <<<first` .. `xz -c <<<second`
  local vector = "\253\55\122\88\90\0\0\4\230\214\180\70\2\0\33\1\22\0\0\0\116\47\229\163\1\0\4\102\105\114\115\116\0\0\0\0\86\173\25\37\122\6\229\243\0\1\29\5\184\45\128\175\31\182\243\125\1\0\0\0\0\4\89\90" ..
    "\253\55\122\88\90\0\0\4\230\214\180\70\2\0\33\1\22\0\0\0\116\47\229\163\1\0\5\115\101\99\111\110\100\0\0\0\56\232\136\197\198\48\180\116\0\1\30\6\193\47\164\29\31\182\243\125\1\0\0\0\0\4\89\90"
  local dec = assert(Compress.decoder("xz"))
  local out, trouble = drive(dec, vector)
  assert(tostring(trouble) == "", trouble)
  assert(out == "firstsecond", out)
  assert(dec:done())
end

local function test_xz_decodes_the_x86_and_delta_filters()
  -- `xz --x86 --lzma2 -c` and `xz --delta=dist=1 --lzma2 -c`, both over
  -- "hello, cosmic!": proves the BCJ and delta filters this build
  -- vendors actually run, not just plain LZMA2.
  local x86 = "\253\55\122\88\90\0\0\4\230\214\180\70\2\1\4\0\33\1\22\0\13\134\53\31\1\0\13\104\101\108\108\111\44\32\99\111\115\109\105\99\33\0\0\0\195\231\225\101\211\83\88\122\0\1\38\14\8\27\224\4\31\182\243\125\1\0\0\0\0\4\89\90"
  local delta = "\253\55\122\88\90\0\0\4\230\214\180\70\2\1\3\1\0\33\1\22\121\32\196\238\1\0\13\104\253\7\0\3\189\244\67\12\4\250\252\250\190\0\0\0\195\231\225\101\211\83\88\122\0\1\38\14\8\27\224\4\31\182\243\125\1\0\0\0\0\4\89\90"
  for _, vector in ipairs({ x86, delta }) do
    local dec = assert(Compress.decoder("xz"))
    local out, trouble = drive(dec, vector)
    assert(tostring(trouble) == "", trouble)
    assert(out == "hello, cosmic!", out)
  end
end

local function test_xz_truncated_input_errors_on_finish()
  local vector = "\253\55\122\88\90\0\0\4\230\214\180\70\2\0\33\1\28\0\0\0\16\207\88\204\1\0\13\104\101\108\108\111\44\32\99\111\115\109\105\99\33\0\0\0\195\231\225\101\211\83\88\122\0\1\38\14\8\27\224\4\31\182\243\125\1\0\0\0\0\4\89\90"
  local dec = assert(Compress.decoder("xz"))
  assert(dec:update(vector:sub(1, #vector - 10)))
  local last, trouble = dec:finish()
  assert(last == nil, tostring(trouble))
end

local function test_xz_unsupported_check_is_refused()
  -- `printf 'hello, cosmic!' | xz -0`, its stream flags made to name
  -- check 5, which the format reserves (8 bytes, like CRC-64), and both
  -- flags' CRC-32s made again. No decoder can verify it, so a byte
  -- changed in the data would decode unnoticed: `xz -t` warns of it.
  local reserved = assert(Codec.unhex(
    "fd377a585a00000570e6b331020021010c0000008f98419c01000d68656c6c6f2c20636f736d696321" ..
      "000000c3e7e165d353587a0001260e081be0048986f40a010000000005595a"))
  local _, trouble = drive(assert(Compress.decoder("xz")), reserved)
  assert(trouble == "compress: cannot read xz data (unsupported checksum algorithm)", trouble)
  -- A stream with no check at all (`xz --check=none`) is the format's own
  -- choice, and still decodes.
  local none = assert(Codec.unhex(
    "fd377a585a000000ff12d941020021010c0000008f98419c01000d68656c6c6f2c20636f736d696321" ..
      "00000000011e0ef3a77f1306729e7a010000000000595a"))
  local out, why = drive(assert(Compress.decoder("xz")), none)
  assert(why == "" and out == "hello, cosmic!", why)
  -- Each stream of a file is held to it, not the first alone.
  local _, later = drive(assert(Compress.decoder("xz")), none .. reserved)
  assert(later == "compress: cannot read xz data (unsupported checksum algorithm)", later)
end

local function test_xz_corrupt_magic_is_refused()
  local dec = assert(Compress.decoder("xz"))
  local out, trouble = dec:update("not an xz stream")
  assert(out == nil, tostring(trouble))
end

-- Everything below exercises the bounded-output contract and the
-- member and trailer rules the four multi-member decoders share.

-- 8 MiB of NUL bytes as `xz -0 --check=crc32` writes it: 1352 bytes.
local xz_bomb = assert(Codec.unhex(
  "fd377a585a0000016922de36020021010c0000008f98419cffff11016c5d00006ffdffffa3b7ff473e481572396151b8" ..
    "9228e6a38607f9eee41e82d32fc53a3c014bb17ec98a8a4d2fa30dd97fa6e38c231153e05918c5758ae277f8b6947f0c" ..
    "6ac0de744964e2e95c53b204d8f7440cab5f0d6d46e9e5c37688b79657acb64de1691d6ffb4b88106c42cb883f5c008f" ..
    "d04eaf262894711f3d8f24e1709ea7235fec28cb85d195988a7e2a91f22775f719c006984d98fdd8afd5900fc42553f8" ..
    "f591363105a5b0ee6fc1704d470cd19111aaad601dbaceb127185c5986e9665258bee976ac59e4e55b0508f9c7daadfc" ..
    "fb522b74cd1e5b2042f9dd533df82964093b80cb2a6cdfb53bf0c4bd2e5faa0f3e4b664290130eff1093f8717859f80b" ..
    "cdff9528460fa9fc7cdefb9a302e56c08f85f38381c065c42553f8f591363105a5b0ee6fc1704d470cd19111aaad601d" ..
    "baceb127185c5986e9665258bee976ac59e4e55b0508f9c7daadfcfb522b74cd1e5b2042f9dd533df82964093b80cb2a" ..
    "6cdfb53bf0c4bc4827e6589fff10012b00ec7353a7fdbeae7c311a9fb78d316e709ea7235fec28cb85d195988a7e2a91" ..
    "f22775f719c006984d98fdd8afd5900fc42553f8f591363105a5b0ee6fc1704d470cd19111aaad601dbaceb127185c59" ..
    "86e9665258bee976ac59e4e55b0508f9c7daadfcfb522b74cd1e5b2042f9dd533df82964093b80cb2a6cdfb53bf0c4bd" ..
    "2e5faa0f3e4b664290130eff1093f8717859f80bcdff9528460fa9fc7cdefb9a302e56c08f85f38381c065c42553f8f5" ..
    "91363105a5b0ee6fc1704d470cd19111aaad601dbaceb127185c5986e9665258bee976ac59e4e55b0508f9c7daadfcfb" ..
    "522b74cd1e5b2042f9dd533df82964093b80cb2a6cdfb53bf0c4bd2e5faa0f3e4b664290130eff1093f8717859f80bcd" ..
    "ff9528460fa9fc7cdefb9a302e56c08f85f38381c065c425510f3fb29fff10012b00ec7353a7fdbeae7c311a9fb78d31" ..
    "6e709ea7235fec28cb85d195988a7e2a91f22775f719c006984d98fdd8afd5900fc42553f8f591363105a5b0ee6fc170" ..
    "4d470cd19111aaad601dbaceb127185c5986e9665258bee976ac59e4e55b0508f9c7daadfcfb522b74cd1e5b2042f9dd" ..
    "533df82964093b80cb2a6cdfb53bf0c4bd2e5faa0f3e4b664290130eff1093f8717859f80bcdff9528460fa9fc7cdefb" ..
    "9a302e56c08f85f38381c065c42553f8f591363105a5b0ee6fc1704d470cd19111aaad601dbaceb127185c5986e96652" ..
    "58bee976ac59e4e55b0508f9c7daadfcfb522b74cd1e5b2042f9dd533df82964093b80cb2a6cdfb53bf0c4bd2e5faa0f" ..
    "3e4b664290130eff1093f8717859f80bcdff9528460fa9fc7cdefb9a302e56c08f85f38381c065c425510f3fb29fff10" ..
    "012b00ec7353a7fdbeae7c311a9fb78d316e709ea7235fec28cb85d195988a7e2a91f22775f719c006984d98fdd8afd5" ..
    "900fc42553f8f591363105a5b0ee6fc1704d470cd19111aaad601dbaceb127185c5986e9665258bee976ac59e4e55b05" ..
    "08f9c7daadfcfb522b74cd1e5b2042f9dd533df82964093b80cb2a6cdfb53bf0c4bd2e5faa0f3e4b664290130eff1093" ..
    "f8717859f80bcdff9528460fa9fc7cdefb9a302e56c08f85f38381c065c42553f8f591363105a5b0ee6fc1704d470cd1" ..
    "9111aaad601dbaceb127185c5986e9665258bee976ac59e4e55b0508f9c7daadfcfb522b74cd1e5b2042f9dd533df829" ..
    "64093b80cb2a6cdfb53bf0c4bd2e5faa0f3e4b664290130eff1093f8717859f80bcdff9528460fa9fc7cdefb9a302e56" ..
    "c08f85f38381c065c425510f3fb28003ba0005007b61f7ef0000000045bcd21a0001a20a80808004708db3ed3e300d8b" ..
    "020000000001595a"))

-- The same 8 MiB of NULs as `bzip2 -9` writes it: 48 bytes.
local bz2_bomb = assert(Codec.unhex("425a6839314159265359a23d4b580040404080c00000040008200030cc0529a60100d8808078bb9229c2848511ea5ac0"))

local hello_gz = "\31\139\8\0\0\0\0\0\2\3\203\72\205\201\201\215\81\72\206\47\206\205\76\86\4\0\92\110\87\198\14\0\0\0"
local hello_bz2 = "\66\90\104\57\49\65\89\38\83\89\153\84\167\133\0\0\3\17\128\96\4\10\102\136\0\32\0\34\0\30\160\128\105\166\135\131\39\44\211\152\60\93\201\20\225\66\66\101\82\158\20"
local hello_xz = "\253\55\122\88\90\0\0\4\230\214\180\70\2\0\33\1\28\0\0\0\16\207\88\204\1\0\13\104\101\108\108\111\44\32\99\111\115\109\105\99\33\0\0\0\195\231\225\101\211\83\88\122\0\1\38\14\8\27\224\4\31\182\243\125\1\0\0\0\0\4\89\90"
-- `printf 'hello, cosmic!' | zstd -c`: one frame, its content's checksum
-- in the last four bytes.
local hello_zst = "\40\181\47\253\4\88\113\0\0\104\101\108\108\111\44\32\99\111\115\109\105\99\33\150\176\201\168"

-- The same 8 MiB of NULs as `zstd -19` writes it: 274 bytes.
local zstd_bomb = assert(Codec.unhex(
  "28b52ffd04684c000008000100fcff391002020010000200100002001000020010000200100002001000020010000200" ..
    "100002001000020010000200100002001000020010000200100002001000020010000200100002001000020010000200" ..
    "100002001000020010000200100002001000020010000200100002001000020010000200100002001000020010000200" ..
    "100002001000020010000200100002001000020010000200100002001000020010000200100002001000020010000200" ..
    "100002001000020010000200100002001000020010000200100002001000020010000200100002001000020010000200" ..
    "1000020010000200100002001000020010000200100002001000030010000fdff661"))

local type Maker = function(): Compress.Stream

--- A compressed bomb and the decoder that opens it.
local record Bomb
  packed: string
  make: Maker
end

local function gzip_decoder(): Compress.Stream return (assert(Compress.decoder("gzip"))) end
local function bz2_decoder(): Compress.Stream return (assert(Compress.decoder("bz2"))) end
local function xz_decoder(): Compress.Stream return (assert(Compress.decoder("xz"))) end
local function zstd_decoder(): Compress.Stream return (assert(Compress.decoder("zstd"))) end

-- Feeds `data` in one update and drains it the way the contract asks,
-- asserting no call returns more than `max_bytes` bytes. Returns the whole
-- output, and what `finish` alone gave.
local function drain(stream: Compress.Stream, data: string, max_bytes: integer): string, string
  local parts: mut {string} = {}
  local out = assert(stream:update(data, max_bytes))
  while true do
    assert(#out <= max_bytes, tostring(#out) .. " bytes from one update, limit " .. tostring(max_bytes))
    parts[#parts + 1] = out
    if not stream:pending() then break end
    out = assert(stream:update("", max_bytes))
  end
  local last = assert(stream:finish())
  parts[#parts + 1] = last
  return table.concat(parts), last
end

--- 1008 bytes: a line of text 912 bytes long, then instructions that each
--- of xz's processor filters rewrites (calls and jumps of x86, PowerPC, Arm,
--- Thumb, SPARC, 64-bit Arm and IA-64).
local BCJ_BLOCK <const> = ("every rule of the road bends once and then it is a habit, says the clerk. "):rep(20):sub(1, 912) ..
  assert(Codec.unhex("e810200000909090e94433ffff9090904800010148000101102000eb102000eb00f010f800f010f840001000400010001000009410000094100000901000009016008c0400140018090028003012005016008c04001400180900280030120050"))

local function test_each_processor_filter_decodes_in_pieces()
  -- 70 of the block by `xz --check=crc32 --<name> --lzma2=dict=128KiB`: more
  -- than the decoder's 64 KiB of output room, so even one call decodes it
  -- in two steps. A filter holds its last bytes back between two steps. RISC-V's
  -- filter is not here: xz 5.4, which made these, does not write it.
  local filtered: {string: string} = {
    x86 = "/Td6WFoAAAFpIt42AgEEACEBCgBQ20L54ROfAlpdADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG/AtKbMoD66XCRj4OstLL2SUAxz8j6ARFsii+ckyP20IEUWmCJ8aAicktUENm8mhJY/xpv17MyBOEvwbM0oAAfUFpZufzCNSHBglR0u4oQxwMJaZn6d/OJkJ/xtWSJMuWcEaLPTUzL0xfvEmU2mIkd+ONIYySTk90Yl3rS2MeLvYgJ2CsZnqr2SWeXGWebjY/MsNzP1Dcuj+3N74m3vXertrvlx3dhn0jled0ewxErXevurBOvp7L5XV6SwcT7oRXAawO/VY/5ZFHlqoVlbpUDQS8gsGt0GJF/gTMrc9pBa6iWjyd4Lyy5mLARlIVJYMGPB4Ll/CjfYuBUJ597n+x1Mb52R94ohHdKJgZ0TcQFa8Q8c8qqrpLRoV7UqQMcc8hyy2Rqz+lkVBHOvGbhXOJy6Ki9bEUwst1izmphjInELU865JC8JfR1Rugzdi1wMcMaANcys5ifdF3thHk1T4zy1sfMt0di77y/pU3N3n6/Irj2NzXf5LZnL70m4ijQ0TOJk6HMCMhnWDxAu7+1L3flz6PBvyh2ojsnXsZCBnun5nuGA0EHaFii3MUGaDIzWUJDkm+2/jhax1CmjXd4d4Xd6PiDBF8D/EMfMVK7+i0AZSK4q11129k4UY6KazKDAd/CtHqnFFAUzOAp+jLXh7fVjDtcuZuW+FLq6zGQJbAvOitCMI2ZWTLcop9RdIVCAAAAAAeUZWwAAB8gSgpwQA612/mz4wDYsCAAAAAAFZWg==",
    powerpc = "/Td6WFoAAAFpIt42AgEFACEBCgD1CB4y4ROfAfVdADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG++HCVIIEH0H+EQJffdM4LYSDlyb/rYJzwVopJ3tuuoQFLxSbWDEB4N5b32lUmtTcsbr0oXiQPs1QxoVzXNZMP6eqZeCOlpKABiq90LOwENL9kij/QvxaYdxX5imnYSRs3YW0Prob5+MnpMiq1IvLK6enSg7BAQoGH1a8zXGxkWYWeVMAB28AdSowCNgC3l8tGVk3ktL01K5IWL6k+qpQJsZMYNZWFiPwML8you4eVz68LIg9/oFTUW4kXokcFgCfWp7F8cUeFwVF6NIew0QOLiakwDZUkCcKY16ko1hffccdeMQ5MDLLWoMm2YDjpBzIkRlGWLJEJ4/qKusAp3RSRESVwGvMGtSl2LAZuS5ZkWJEtHaeM2fJTmdy7PtmzzU7BIQ4c6LDbOYUyh5CfyyvKuu3qteVr87gz5kQEWWzVOSjUqW+Aa8T/4qe7Z52WqOOKxoBDK2iH/4rNIkMqifApHBizXUhIIGZH4hA6kAZqv/hGB1PS3GXoVyV6eiJfD0sux01oL0J+CVIByzDZMUHKJwMQ63oYMpt43lQWzihVNa/JD/g5ocTYHgAAAAAAB5RlbAAAGNBKCnBAD/4sthPjANiwIAAAAAAVla",
    ia64 = "/Td6WFoAAAFpIt42AgEGACEBCgBbeoq04ROfBDldADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG++HCVIIEH0H+EQJffdM4LYSA4CA1l0+Ti4eQIDIhTCHDXA8umx+SNLwaE9tmvCChE5KSikOELvKjAnJGJhm3KmGjaShmXrELW9tP1eYGzgLBOfTjPeF3UcTLbRYgTn/035ceGuSsuNL46c2KxHPck+sVvC+m2h1SasjTw/iZ29jdhMoe3KDxxn7N+AaLF9ZgFrz/BY/PmL9UDzTkC49g6bd9Dp9asXguJQtLx6qNwcLAZu5+zHXLNdqhQBQxYK2FlAsNDl52T+GSCavSp3oFpwvUoOPmwfIgPNlh7jPlObEJSP9olwcczi1hX6WdrRmBf3hSNDKcRGeE9igs7qgudOzTMAaEuSp2SFIiamQu69UhiZyAaHY8Ul9qjCq6XnGDJLdQgvgSEqupDvyIJms2e0VDgeTJMExo00Er8MgQA2Tx3EG2PO2NMzF5hMKivFY6cvVTWUmXwgE4IFd7HT4axinDx2j8JKdW/x48F1USmdBNpmhAv534XGC0LzKUc30v/8cgMUx7PIcxzxdmqjydoNkhQVr48iIUjE9nq39oV3+B9FOp/C6BXx5JnzM/jLPHk8f01KJxdi7CgmBeLEWdFurVhTJHs8eRSHCcQt/v2Wmqggqa5mjKHDhYCZ0yxrHvxyxcasYOYNZFVCKO1/r+ZkokWVu73RwUeTtu+NHYmctUg8tBB/B9cssvRwvo3St//DU8ZDI3v34Xr8ioGGB1CRdSqi+lK2Lh98Rz23F5/0nmJoEhn8MWg6sYQ/Iszg/lDiwybukeBNgwoR1Q6FmfooKClyavI/y3L+5m1Mhd374yPCiFN+Eio0rxWEwshrxPmaJmgAMkT/OO5HEzNA1oQhlZBhtO+qLnC5NaUAXT8B07gtUzHg0u5Sduhzx+3ixR/KutZlxBdNEDZvTuqlvBeWzVT0fjdPSQUdB8s+Sxs5T3bfJE6Ls+vztyN30z1z37ZdKjWTzMGmwwLBdD3Va/YhuxSO3aPluAl5xnIfL+JkwIyr2rPrQuluzHF9eam7Bi+1k4unm5eiSZ56FfK/QImvc8zMGLuQNvyLKQis2P/UT2GS/MpVgpvkoEBbNo1H1/L97zR+a6kPLQ7K+tHITXfQBU86NGNCaRx+ZsyNX1mlQka74pzvMJBS0YYqiVp3FMH4L7RkKVU2OF5YXucZV4xTQ7NYwwMybdpdn0CuuRufpwKlDMn/+VkPu23kqSkTt5EMHdRZkM/bt7FEz2TyM0Y/ia9Bm4wlRD+gu0SkPww4v/CW2QGWM2aLt2/cbEz4Xv8bqc83d+Gtn/19v5d+fYWrmPaAp70hoIsFxylKVCqJu1Akn1xIb76Ij/RXIBMAAAAAAeUZWwAAB0QigpwQAcsd33z4wDYsCAAAAAAFZWg==",
    arm = "/Td6WFoAAAFpIt42AgEHACEBCgD+qdZ/4ROfAkRdADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG++HCVIIEH0H+EQJffdM4LYSA4CA1IRpQcIBE6Auw0XeID6SmRJnysv32DuPOmhXDLAWOB2nJObSpX4cMXA0t7ha0mdqTyefbKst49h5YEmrIbKQVl9xOrFJeD5Nm5sMvCgCC/7pktLZ5AZcosR+cOjFiADfRyBDepdxxhtWxZFFvFEqANssZMJi3BlTKG94mYB9OtH1h7go9Yo4W35u1sLPTMccJe9X+bVmz7t0FwTIWWCW7Stv68mo6x2M3ldb5L7FW4CriZKOo43XWvyNlv3yv8VXydKS1t6++fLTKt/gwWNUeq+6Ta/93iejhC8vO6Gfowu/ZehT1wl8j1grB3GWWFa2r8zRke+ENwrAu+bD3NBEhcqxy3/rxXHCKhCbJ3E4a8gy0gPEeFH46vzXwTJ8uVnzZsAMZaG6sWPvTnfMb1zYLO6rkRZC8BCm77d4VrfBjCa3uNiZwKU/JHaO7Dyag32NAs2BRh87UN2ekzcgqaCcgHohhLnYPvrFUBBpzim/lBDyxU1CUoP44tMCAFqrK2GFZ+OPf6DONVl7boXlcWYswqLKbixTugHB5UT6i4yvYItdd2/aItKjNMvxWhx5KJoCHFGM3mGIluL9uwJ/7be4Sta4q6q3hEQdYsLEIfc/QilDPvYhRkCPqEbw4NE2AjY4jbE3QAAAeUZWwAAB3ASgpwQArTkZpj4wDYsCAAAAAAFZWg==",
    armthumb = "/Td6WFoAAAFpIt42AgEIACEBCgArG4CO4ROfAmddADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG++HCVIIEH0H+EQJffdM4LYSA4CA1l0+Ti4eRlG0YHhBYqM/UnVL9N2Bcks21QdDAqLJqXU3runcuvzgIMtzj50+3xTtZsnO8tePVt+fYclJmiRi9Q1mF9oTzS4gMwG820ecoJDiQvCjWCm5475jJ5WgrOisP6M4G1iBkCZt3Zyv+ZqXT4xVbeh/NIucf3mIwW+AZ777gqbFzy+2VZ47OwfH+568N/427exgpPOqVLiB9Pm6gdTsiANKwoNbdz62BN/UhMZ+1tyi8jimEJCy18ggW9uCnAVxhEtMqUmHJF0PlfV8FEN1znj+WhYRcX2xxKMZCNZCjZ6oWsVAdoj/ySOZ8xh1kzAgq0MZJd9jfG44fCROESeFnqr2gcSrlljctUFD/8hcRPRgygXUx/XuOC65F8g0cZl/aeIO7kTcyBXheMOg96KaD+DtJ85vAPuLLl2gkyeq1P6CnJSub559hU1fYR8EdVsjl3VKwMKcMtOIEksqM0e1F+YkHWBKTK9nZMRHhvbMDBqimon4txSHbhzjQLL4yNPsIW06oBMFtsbfSTEgHOsshNgM8qCYPQD8AWQ0bS5Nxv6UA6F2xwLpqTlUQ9uHvbJBcC9dQg0SKyFi168V+YpZxfyoSecva/Ch1NOUHJnJJg0nMq1BsZAJbO6iXBVj9leB6UDIJEn1YH5DELSdI+6zo1vCZfZZyVyY0gO4mCeM0qfgYBfAAAAAeUZWwAAB/wSgpwQANU4hJz4wDYsCAAAAAAFZWg==",
    sparc = "/Td6WFoAAAFpIt42AgEJACEBCgCOyNxF4ROfAhxdADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG++HCVIIEH0H+EQJffdM4LYSA4CA1l0+Ti4eQIDIhTCHGkijK5YbVw7rXFHFPkyYd7ntmpMIqdMaUC7G8CZYM3bPHMyhxCh0j+0HhPSBSRxX/DDpn+IY9nF9Xq5C59rV9q17B4r4pndULdBRHEHn4q4xwsETvNEPt0KzQgLsk+MdXZvSlLvxaerjcB9V4vdY1JpVsfkuRuFYSFe3OvQm9iZHI7PpOg9ubcJuqvqXR3/F4OdlmtuTbgVogw+hO+g0I17R4CtaoGCnKFfsyQwmDbF/dVlPA8Vj/XNCZWSOIVjCAlmhFPAkOeJAogvA9aktjZgSFpcGQiMLjkpImf2SkfsJPjBaaMoJvNkSJu4ZDDc3U9pTV/6UnZYvyuJRIsS4JLuMXlaHLt2uHD1YLSipLkBnAGI/0fxSYUD/H/ro9k7g3X6vANKS5x0hgCxFPNCbqx7/qXwp+813JeHQxPCEvZIQSpvEUPKbBLoTEqZrBLnEejJc29bxacx6mB/vwXAW2aY1nCtU/iYRsmDnm5QhWajOzBNZFLncV5IV5ycbmSFzQ7sf/LyCMSv4R2QEfOdGmbeGDjSaOUTypYDvLiOXT3VN9fI6rHmvGVhE9XqO1vOvQAB5RlbAAAG0BKCnBACatL5CPjANiwIAAAAAAVla",
    arm64 = "/Td6WFoAAAFpIt42AgEKACEBCgAgukjD4ROfAqddADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG++HCVIIEH0H+EQJffdM4LYSA4CA1l0+Ti4eQIDIhTCHDXBSfifU0C30kk2o5RLEamvXtK8y+QNJ0exv5QIi28KOXZowXMlLWY6aZAJp/H6rFmCxB8w56IDH5T4jApiC7epkc1Usi5WKrQQ1AyvhBaGf6xHRdmRaL74eB1YcMP/bSq3dFEmQif2znCRqD8pYDSq7jVyX6VxW81vhIBfOr599rfh0BUEaxkmPoNOn92kGN4m6k/MaOXk7SjJmd3IQfB9ajv95uiD8gTbZq9NIXKmnjW7xA7Isi87CHv3bDkGaYqMLlfKiqsVIWGFBcSpnwfiDPUF4fpnMo+XxyOkmVf39YoEymT96iDCPQzga5xUgj2jHle1HNSvkGVCRzTsU192PbA8Yk2tvDYjdzmHz4fYd0IZcBKC/sjF2AXc9+RMRu8K9h8e41aFHkcPNxYDnOyU+3RInQFYIgSCHv9zBLqnTfrYIoc/+VJ1J97OeuAXS2GkIhjUuLGT/V2JtBHeh5GYAw9MdOcPIo+5XOPRgo4LiQMteDBZhFlh9RfIwwKcwRNzJ+oQo/JLe2aQHL2XvuqYYwVaD9G4zEN2bM8UCvQghO34rEu0t1QcPbr8f1feVe6rx+j0C/7u+c06U908l6V35G501E/8oQRsErbZr1wETKSjjx19187LoXywusUgUKwJNMPH5Cd8KTFxn2LSOv4WfY2jRhlMKLPhceDQefVLZV/iOP0uGN1Ek1bXdhX84yF1igO6GhkIpLvRrKiOuIL+Grbmo1KbX1slT5lPhX6lvGZEV+nyIZC2N4AAAAHlGVsAAAb8FoKcEAOltGRU+MA2LAgAAAAABWVo=",
  }
  local plain = BCJ_BLOCK:rep(70)
  for name, text in pairs(filtered) do
    local packed = assert(Codec.unbase64(text))
    assert(assert(Compress.decode("xz", packed)) == plain, name)
    for _, size in ipairs({ 1, 7, 100 }) do
      local out, trouble = drive(assert(Compress.decoder("xz")), packed, size)
      assert(trouble == "" and out == plain, ("%s, %d at a time: %s"):format(name, size, trouble))
    end
    assert(drain(assert(Compress.decoder("xz")), packed, 11) == plain, name .. ", 11 out at a time")
  end
end

local function test_a_processor_filter_starts_anew_in_each_block()
  -- Three of the block by `xz --check=none --block-size=1008 --x86`.
  local packed = assert(Codec.unbase64(
    "/Td6WFoAAAD/EtlBAgEEACEBAADaM60D4APvAItdADKdiM7hh3QabKuZmRYAk6iIOIX+PrJLDnBsYXH1nWAtkMz5XzYlJZizBzgHIXVXob3DkMiSGRQFlaoe3WF68cobqSufAi7J3d5xG/AtKbMoD66XCRj4OstLL2SUAxz8j6ARFsii+ckyP20IEUWmCJ8aAicktUENm8mhJY/xpv17MyBOEvwbM0au7QAAAAIBBAAhAQAA2jOtA+AD7wCLXQAynYjO4Yd0GmyrmZkWAJOoiDiF/j6ySw5wbGFx9Z1gLZDM+V82JSWYswc4ByF1V6G9w5DIkhkUBZWqHt1hevHKG6krnwIuyd3ecRvwLSmzKA+ulwkY+DrLSy9klAMc/I+gERbIovnJMj9tCBFFpgifGgInJLVBDZvJoSWP8ab9ezMgThL8GzNGru0AAAACAQQAIQEAANozrQPgA+8Ai10AMp2IzuGHdBpsq5mZFgCTqIg4hf4+sksOcGxhcfWdYC2QzPlfNiUlmLMHOAchdVehvcOQyJIZFAWVqh7dYXrxyhupK58CLsnd3nEb8C0psygPrpcJGPg6y0svZJQDHPyPoBEWyKL5yTI/bQgRRaYInxoCJyS1QQ2byaElj/Gm/XszIE4S/BszRq7tAAAAAAOfAfAHnwHwB58B8AcAAKEE3bG141MqBAAAAAAAWVo="))
  assert(assert(Compress.decode("xz", packed)) == BCJ_BLOCK:rep(3))
  local out, trouble = drive(assert(Compress.decoder("xz")), packed, 1)
  assert(trouble == "" and out == BCJ_BLOCK:rep(3), trouble)
end

local function test_a_processor_filter_beside_another_is_refused()
  -- `printf abcdefghij | xz --check=none --x86 --delta=dist=4`: the decoder
  -- cannot undo both, and no check would tell.
  local both = assert(Codec.unbase64("/Td6WFoAAAD/EtlBAwIEAAMBAyEBAAAADBK9twEACWFiY2QEBAQEBAQAAAAAAR4K6mMSFAZynnoBAAAAAABZWg=="))
  local _, trouble = drive(assert(Compress.decoder("xz")), both)
  assert(trouble == "compress: cannot read xz data (unsupported filter combination)", trouble)
  -- Two delta filters are undone.
  local deltas = assert(Codec.unbase64("/Td6WFoAAAFpIt42AwIDAQADAQMhAQAAmhMzDAEACWEBAQGgAAAAAAAAAAA6cIE5AAEiChUa4WeQQpkNAQAAAAABWVo="))
  assert(assert(Compress.decode("xz", deltas)) == "abcdefghij")
end

local function test_a_decompression_bomb_comes_out_in_bounded_pieces()
  local zeros = string.rep("\0", 8 << 20)
  local cases: mut {Bomb} = {
    { packed = xz_bomb, make = xz_decoder },
    { packed = bz2_bomb, make = bz2_decoder },
    { packed = zstd_bomb, make = zstd_decoder },
  }
  for _, format in ipairs(formats) do
    local enc = assert(Compress.encoder(format, { level = 9 }))
    local packed = assert(enc:update(zeros)) .. assert(enc:finish())
    assert(#packed < 16 * 1024, format .. " packed to " .. tostring(#packed))
    cases[#cases + 1] = { packed = packed, make = function(): Compress.Stream
      return (assert(Compress.decoder(format)))
    end }
  end
  for _, case in ipairs(cases) do
    local out, tail = drain(case.make(), case.packed, 1 << 20)
    assert(out == zeros, tostring(#out))
    assert(tail == "", "a drained stream left " .. tostring(#tail) .. " bytes for finish")
    -- The default limit bounds a plain update too.
    local first = assert(case.make():update(case.packed))
    assert(#first == (1 << 20), tostring(#first))
  end
end

local function test_a_tiny_output_limit_still_decodes_everything()
  local plain = string.rep("the quick brown fox jumps over the lazy dog. ", 300)
  for _, format in ipairs(formats) do
    local enc = assert(Compress.encoder(format))
    local packed = assert(enc:update(plain)) .. assert(enc:finish())
    local dec = assert(Compress.decoder(format))
    assert(drain(dec, packed, 7) == plain, format)
    assert(dec:done())
  end
  assert(drain(xz_decoder(), hello_xz, 3) == "hello, cosmic!")
  assert(drain(bz2_decoder(), hello_bz2, 3) == "hello, cosmic!")
  assert(drain(zstd_decoder(), hello_zst, 3) == "hello, cosmic!")
end

local function test_finish_refuses_while_output_is_pending()
  -- finish would otherwise hand over the whole held-back expansion at
  -- once: it raises instead, and the stream stays usable.
  local cases: {Bomb} = {
    { packed = bz2_bomb, make = bz2_decoder },
    { packed = xz_bomb, make = xz_decoder },
    { packed = zstd_bomb, make = zstd_decoder },
  }
  for _, case in ipairs(cases) do
    local dec = case.make()
    local total = #assert(dec:update(case.packed, 1024))
    assert(dec:pending())
    Test.raises(function() local _, _ = dec:finish() end, "pending")
    while dec:pending() do total = total + #assert(dec:update("", 1 << 20)) end
    local last = assert(dec:finish())
    assert(last == "" and total == (8 << 20), tostring(total))
  end
end

local function test_every_success_carries_no_failure()
  local constructors: {function(): (Compress.Stream) | (nil, Failure)} = {
    function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("gzip") end,
    function(): (Compress.Stream) | (nil, Failure) return Compress.encoder("gzip") end,
    function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("xz") end,
    function(): (Compress.Stream) | (nil, Failure) return Compress.decoder("bz2") end,
  }
  for _, construct in ipairs(constructors) do
    local s, trouble = construct()
    assert(s ~= nil and trouble == nil, tostring(trouble))
  end
  local enc, etrouble = Compress.encoder("gzip")
  assert(enc ~= nil and etrouble == nil)
  local body, utrouble = enc:update("hello, cosmic!")
  assert(body ~= nil and utrouble == nil)
  local tail, ftrouble = enc:finish()
  assert(tail ~= nil and ftrouble == nil)
  local dec = gzip_decoder()
  local out, dtrouble = dec:update(body .. tail)
  assert(out == "hello, cosmic!" and dtrouble == nil, tostring(dtrouble))
  local last, ltrouble = dec:finish()
  assert(last == "" and ltrouble == nil, tostring(ltrouble))
end

-- How to make each kind of stream, and a first chunk for it. A stream made
-- on demand is held by nothing else, so a test can let go of it.
local record Kind
  make: function(): Compress.Stream
  chunk: string
end

local function every_kind(): {Kind}
  return {
    { make = gzip_decoder, chunk = hello_gz },
    { make = bz2_decoder, chunk = hello_bz2 },
    { make = xz_decoder, chunk = hello_xz },
    { make = function(): Compress.Stream return (assert(Compress.decoder("zlib"))) end, chunk = "x\156\203" },
    { make = function(): Compress.Stream return (assert(Compress.encoder("gzip"))) end, chunk = "hello" },
  }
end

--- The stream a [`Holder`]'s finalizer hands back.
local revived_stream: mut {integer: Compress.Stream} = {}

--- A table whose finalizer hands back the stream it holds.
local class Holder
  mut s?: Compress.Stream
  function __gc(self)
    local held = self.s
    if held ~= nil then revived_stream[1] = held end
  end
end

local function test_a_stream_revived_by_a_finalizer_is_finished()
  for _, case in ipairs(every_kind()) do
    -- The holder is marked for finalization before the stream is made, so the stream's finalizer runs first.
    do
      local holder: Holder = { s = nil }
      holder.s = case.make()
    end
    -- The stream is collected in the same cycle as the table whose
    -- finalizer hands it back: an update on it must not read freed
    -- codec state.
    collectgarbage()
    collectgarbage()
    local kept = assert(revived_stream[1], "the finalizer ran")
    revived_stream[1] = nil
    Test.raises(function() local _, _ = kept:update(case.chunk) end, "compress: the stream is finished")
    Test.raises(function() local _, _ = kept:finish() end)
    assert(not kept:pending())
    assert(kept:rest() == "")
  end
end

local function test_a_closed_stream_is_finished_and_keeps_rest()
  do
    local dec <close> = gzip_decoder()
    assert(assert(dec:update(hello_gz .. "TRAILER")) == "hello, cosmic!")
  end
  local kept: Compress.Stream
  do
    local dec <close> = gzip_decoder()
    kept = dec
    assert(assert(dec:update(hello_gz .. "TRAILER")) == "hello, cosmic!")
  end
  assert(kept:rest() == "TRAILER" and kept:done())
  Test.raises(function() local _, _ = kept:update("") end)
  Test.raises(function() local _, _ = kept:finish() end)
  -- Closing a finished stream, or closing twice, is harmless.
  for _, case in ipairs(every_kind()) do
    local s <close> = case.make()
    local closer = assert(getmetatable(s as {any: any})).__close as function(any, any) -- declared: key_type -- checked: cast_refused*2
    closer(s, nil)
    closer(s, nil)
  end
end

local function test_input_after_the_limit_queues_behind_the_backlog()
  local dec = gzip_decoder()
  local parts = { assert(dec:update(hello_gz, 2)) }
  assert(dec:pending())
  parts[#parts + 1] = assert(dec:update("trailer", 2))
  while dec:pending() do parts[#parts + 1] = assert(dec:update("", 2)) end
  assert(table.concat(parts) .. assert(dec:finish()) == "hello, cosmic!")
  assert(dec:rest() == "trailer", dec:rest())
end

local function test_xz_empty_updates_are_not_an_error()
  local dec = xz_decoder()
  assert(dec:update(hello_xz:sub(1, 20)))
  assert(dec:update(""))
  assert(dec:update(""))
  assert(dec:update(""))
  local out = assert(dec:update(hello_xz:sub(21)))
  assert(out .. assert(dec:finish()) == "hello, cosmic!")
end

-- Every way of splitting `data` in two gives the same output, the same
-- rest, and a finished, done decoder.
local function every_split(make: Maker, data: string, want: string, rest: string)
  for cut = 0, #data do
    local dec = make()
    local out = assert(dec:update(data:sub(1, cut))) .. assert(dec:update(data:sub(cut + 1)))
    local last, trouble = dec:finish()
    assert(last ~= nil, "cut " .. tostring(cut) .. ": " .. tostring(trouble))
    assert(out .. last == want, "cut " .. tostring(cut))
    assert(dec:rest() == rest, "cut " .. tostring(cut) .. ": rest " .. dec:rest())
    assert(dec:done())
  end
end

local function test_trailing_bytes_become_rest_however_the_input_is_split()
  -- For each format: a member, and trailers that begin with none of
  -- its magic, with part of it, and with all but its last byte.
  local record Member
    make: Maker
    member: string
    trailers: {string}
  end
  local cases: {Member} = {
    { make = gzip_decoder, member = hello_gz, trailers = { "TRAILER", "\31\0tar padding", "\31" } },
    { make = bz2_decoder, member = hello_bz2, trailers = { "TRAILER", "BZh0", "BZ" } },
    { make = xz_decoder, member = hello_xz, trailers = { "TRAILER", "\253\55\122\88\90\1", "\253\55" } },
    { make = zstd_decoder, member = hello_zst, trailers = { "TRAILER", "\40\181\47\0", "\40\181\47", "\80\42\77" } },
  }
  for _, case in ipairs(cases) do
    local make, member = case.make, case.member
    for _, trailer in ipairs(case.trailers) do
      every_split(make, member .. trailer, "hello, cosmic!", trailer)
      every_split(make, member .. member .. trailer, "hello, cosmic!hello, cosmic!", trailer)
    end
    every_split(make, member, "hello, cosmic!", "")
  end
end

local function test_trailing_bytes_in_the_same_chunk_mark_done_at_once()
  local record Member
    make: Maker
    member: string
  end
  local cases: {Member} = {
    { make = gzip_decoder, member = hello_gz },
    { make = bz2_decoder, member = hello_bz2 },
    { make = xz_decoder, member = hello_xz },
    { make = zstd_decoder, member = hello_zst },
  }
  for _, case in ipairs(cases) do
    local dec = case.make()
    assert(assert(dec:update(case.member .. "TRAILER")) == "hello, cosmic!")
    assert(dec:done(), "done after a member and a trailer")
    assert(dec:rest() == "TRAILER")
    assert(assert(dec:update("more")) == "")
    assert(dec:rest() == "TRAILERmore")
  end
end

local function test_xz_stream_padding_is_skipped_but_ragged_nuls_are_rest()
  every_split(xz_decoder, hello_xz .. "\0\0\0\0" .. hello_xz .. "\0\0\0\0\0\0\0\0",
    "hello, cosmic!hello, cosmic!", "")
  every_split(xz_decoder, hello_xz .. "\0\0\0\0junk", "hello, cosmic!", "junk")
  every_split(xz_decoder, hello_xz .. "\0\0", "hello, cosmic!", "\0\0")
  local out, trouble = xz_decoder():update(hello_xz .. "\0\0" .. hello_xz)
  assert(out == nil and tostring(trouble):find("padding", 1, true) ~= nil, tostring(trouble))
end

local function test_xz_memory_limit_is_enforced()
  local out, trouble = assert(Compress.decoder("xz", { max_memory = 1024 })):update(hello_xz)
  assert(out == nil and tostring(trouble) == "compress: xz memory limit exceeded", tostring(trouble))
  -- hello_xz asks for a 64 MiB dictionary (`xz -9`), which fits in 80 MiB.
  assert(drain(assert(Compress.decoder("xz", { max_memory = 80 << 20 })), hello_xz, 100) == "hello, cosmic!")
end

local function test_raw_and_zlib_truncation_is_reported_as_truncation()
  local stream_formats: {Compress.Format} = { "raw", "zlib" }
  for _, format in ipairs(stream_formats) do
    local enc = assert(Compress.encoder(format))
    local packed = assert(enc:update(string.rep("abcdefgh", 200))) .. assert(enc:finish())
    for _, cut in ipairs({ 1, 4, #packed // 2 }) do
      local dec = assert(Compress.decoder(format))
      assert(dec:update(packed:sub(1, #packed - cut)))
      local last, trouble = dec:finish()
      assert(last == nil and tostring(trouble) == "compress: truncated compressed stream",
        format .. ": " .. tostring(trouble))
    end
    local _, trouble = assert(Compress.decoder(format)):finish()
    assert(tostring(trouble) == "compress: truncated compressed stream", tostring(trouble))
  end
end

local function test_the_first_member_must_carry_the_magic()
  local record Refusal
    make: Maker
    trouble: string
  end
  local cases: {Refusal} = {
    { make = gzip_decoder, trouble = "compress: not a gzip stream" },
    { make = bz2_decoder, trouble = "compress: not a bzip2 stream" },
    { make = xz_decoder, trouble = "compress: not an xz stream" },
    { make = zstd_decoder, trouble = "compress: not a zstd stream" },
  }
  for _, case in ipairs(cases) do
    local out, trouble = case.make():update("TRAILER")
    assert(out == nil and tostring(trouble) == case.trouble, tostring(trouble))
  end
  -- A partial magic and nothing else is a truncated stream.
  local dec = gzip_decoder()
  assert(dec:update("\31"))
  local _, trouble = dec:finish()
  assert(tostring(trouble) == "compress: truncated gzip stream", tostring(trouble))
end

local function test_argument_shape_errors_raise()
  Test.raises(function() local _, _ = Compress.decoder("brotli" as Compress.Format) end) -- checked: cast_refused
  Test.raises(function() local _, _ = Compress.encoder("brotli" as Compress.Format) end) -- checked: cast_refused
  Test.raises(function() local _, _ = Compress.encoder("raw", { level = 10 }) end)
  Test.raises(function() local _, _ = Compress.encoder("raw", { level = 0 }) end)
  Test.raises(function() local _, _ = Compress.decoder("xz", { max_memory = 0 }) end)
  Test.raises(function() local _, _ = Compress.decoder("zstd", { max_window = 1023 }) end)
  Test.raises(function() local _, _ = Compress.encoder("zstd", { level = 0 }) end)
  Test.raises(function() local _, _ = Compress.encoder("zstd", { level = 20 }) end)
  assert((assert(Compress.decoder("zstd", { max_window = 1024 }))))
  assert((assert(Compress.encoder("zstd", { level = 1 }))))
  assert((assert(Compress.encoder("zstd", { level = 19 }))))
  local dec = assert(Compress.decoder("raw"))
  Test.raises(function() local _, _ = dec:update("x", 0) end)
  assert((assert(Compress.encoder("raw", { level = 1 }))))
  assert((assert(Compress.encoder("raw", { level = 9 }))))
end

local function test_a_failed_stream_throws_afterward()
  local dec = bz2_decoder()
  local garbage, _ = dec:update("garbage")
  assert(garbage == nil)
  Test.raises(function() local _, _ = dec:update("") end)
  Test.raises(function() local _, _ = dec:finish() end)
end

local function test_one_shot_deflate_and_inflate_round_trip()
  local plain = string.rep("cosmic one-shot ", 1000)
  local packed = assert(Compress.encode("zlib", plain, { level = 9 }))
  assert(#packed < #plain)
  assert(assert(Compress.decode("zlib", packed)) == plain)
  assert(assert(Compress.decode("zlib", packed, { max_bytes = #plain })) == plain)
  local out, trouble = Compress.decode("zlib", packed, { max_bytes = #plain - 1 })
  assert(out == nil and tostring(trouble):find("larger than", 1, true) ~= nil, trouble)
  out, trouble = Compress.decode("zlib", packed .. "x")
  assert(out == nil and tostring(trouble):find("trailing", 1, true) ~= nil, trouble)
  out, trouble = Compress.decode("zlib", packed:sub(1, -2))
  assert(out == nil and tostring(trouble) == "compress: truncated compressed stream", trouble)
  assert(assert(Compress.decode("zlib", (assert(Compress.encode("zlib", ""))))) == "")
end

local function test_inflate_validates_max_bytes()
  local packed = assert(Compress.encode("zlib", "abc"))
  assert(assert(Compress.decode("zlib", packed, { max_bytes = 3 })) == "abc")
  local out, trouble = Compress.decode("zlib", packed, { max_bytes = 2 })
  assert(out == nil and tostring(trouble) == "stream: output is larger than 2 bytes", trouble)
  assert(assert(Compress.decode("zlib", (assert(Compress.encode("zlib", ""))), { max_bytes = 0 })) == "")
  Test.raises(function() local _, _ = Compress.decode("zlib", packed, { max_bytes = -1 }) end, "compress: max_bytes")
end

--- Each one-shot call frames its bytes as `format` says, the same
--- framing the streaming codec for that format writes and reads.
local function test_one_shot_deflate_frames_as_its_format_says()
  local plain = string.rep("framed ", 200)
  local gz = assert(Compress.encode("gzip", plain))
  assert(gz:sub(1, 2) == "\31\139", "no gzip magic")
  local raw = assert(Compress.encode("raw", plain))
  local zl = assert(Compress.encode("zlib", plain))
  assert((String.byte_at(zl, 1) & 0x0F) == 8, "no zlib header")
  for format, packed in pairs({ gzip = gz, raw = raw, zlib = zl } as {Compress.Format: string}) do -- checked: cast_refused
    assert(assert(Compress.decode(format, packed)) == plain, format)
    local dec = assert(Compress.decoder(format))
    local out = assert(dec:update(packed))
    assert(out .. assert(dec:finish()) == plain, format)
  end
  -- A framing is not guessed: zlib bytes are neither a raw deflate
  -- stream nor a gzip one.
  local as_raw, _ = Compress.decode("raw", zl)
  assert(as_raw == nil)
  local as_gzip, _ = Compress.decode("gzip", zl)
  assert(as_gzip == nil)
  Test.raises(function() local _, _ = Compress.encode("lz4" as Compress.Format, plain) end) -- checked: cast_refused
end

--- Without a level, a one-shot zlib encode compresses as a streaming
--- encoder does without one.
local function test_one_shot_encode_defaults_to_the_encoder_level()
  local plain = ("the quick brown fox jumps over the lazy dog "):rep(400) ..
    string.rep("0123456789", 300)
  local enc = assert(Compress.encoder("zlib"))
  local streamed = assert(enc:update(plain)) .. assert(enc:finish())
  assert(assert(Compress.encode("zlib", plain)) == streamed)
end

--- `chunk(X)` returns a module's bytecode as it was dumped, whichever way
--- X stores it: the chunk itself, or its raw deflate. No deflate stream
--- begins with a chunk's first byte, so one is never taken for the other.
local function test_sql_chunk_answers_bytecode_stored_either_way()
  local db = assert(Sqlite.memory())
  local dumped = string.dump(function(...: any): any return ... end, true)
  local rows = assert(db:rows("SELECT chunk(?1), chunk(deflate(?1)), chunk(NULL) IS NULL",
    { { blob = dumped } }))
  local row = Array.at(rows, 1)
  assert(row:blob(1) == dumped and row:blob(2) == dumped and row:integer(3) == 1)
  for _, refused in ipairs({ "", "not a chunk" }) do
    local none, trouble = db:rows("SELECT chunk(?1)", { { blob = refused } })
    assert(none == nil and trouble.message ~= "", refused)
  end
  -- A stream that began with the byte would open with a copy from before its start: none inflates,
  -- whatever byte follows.
  local as_stream, why = Compress.decode("raw", dumped)
  assert(as_stream == nil and tostring(why):find("^compress: ") ~= nil, "a chunk inflated as a deflate stream")
  for second = 0, 255 do
    local stream = "\27" .. string.char(second) .. string.rep("\0", 16)
    local inflated, _ = Compress.decode("raw", stream)
    assert(inflated == nil, "a deflate stream begins with a chunk's first byte and " .. tostring(second))
  end
  assert(db:close())
end

--- A query's `deflate(X)` and `inflate(X)` speak the same raw deflate
--- `Compress` does, byte for byte, so the build can store text with one
--- and any reader decode it with the other; and `inflate` refuses a
--- stream that is damaged, cut short, or followed by more bytes, rather
--- than returning part of one, or one that decodes past the handle's
--- length limit.
local function test_sql_deflate_and_inflate_speak_raw_deflate()
  local db = assert(Sqlite.memory())
  local text = string.rep("the quick brown fox jumps over the lazy dog\n", 200)
  for _, input in ipairs({ text, "", "x" }) do
    local rows = assert(db:rows(
      "SELECT deflate(?1), inflate(deflate(?1))", { { text = input } }))
    local stored = Array.at(rows, 1):blob(1)
    assert(stored == assert(Compress.encode("raw", input)),
      "SQL and Compress deflate alike")
    assert(assert(Compress.decode("raw", stored)) == input)
    assert(Array.at(rows, 1):kind(2) == "blob" and Array.at(rows, 1):blob(2) == input)
    local back = assert(db:rows("SELECT inflate(?1)",
      { { blob = assert(Compress.encode("raw", input)) } }))
    assert(Array.at(back, 1):blob(1) == input, "SQL inflates what Compress deflated")
  end
  assert(#assert(Compress.encode("raw", text)) < #text // 10)
  local nulls = assert(db:rows(
    "SELECT deflate(NULL) IS NULL, inflate(NULL) IS NULL"))
  assert(Array.at(nulls, 1):integer(1) == 1 and Array.at(nulls, 1):integer(2) == 1)
  local stream = assert(Compress.encode("raw", text))
  local record Damaged
    blob: string
    why: string
  end
  local damaged: {Damaged} = {
    { blob = stream:sub(1, #stream - 4), why = "truncated deflate stream" },
    { blob = stream .. "\0", why = "the deflate stream is followed by more bytes" },
    { blob = "\xff\xff\xff\xff", why = "the deflate stream is damaged" },
  }
  for _, case in ipairs(damaged) do
    local rows, trouble = db:rows("SELECT inflate(?1)", { { blob = case.blob } })
    assert(rows == nil, case.why)
    assert(tostring(trouble):find(case.why, 1, true) ~= nil, trouble)
  end
  -- A stream far smaller than the limit that decodes past it is refused;
  -- one that decodes to the limit exactly is not.
  local _ = db:limit("length", 1000)
  local at_limit = assert(db:rows("SELECT length(inflate(?1))",
    { { blob = assert(Compress.encode("raw", string.rep("a", 1000))) } }))
  assert(Array.at(at_limit, 1):integer(1) == 1000)
  local past, past_why = db:rows("SELECT inflate(?1)",
    { { blob = assert(Compress.encode("raw", string.rep("a", 1001))) } })
  assert(past == nil and tostring(past_why):find("limit", 1, true) ~= nil, tostring(past_why))
  assert(db:close())
end

local function test_zstd_known_vector_decodes_one_byte_at_a_time()
  -- `printf 'hello, cosmic!' | zstd -c`
  local vector = "\40\181\47\253\4\88\113\0\0\104\101\108\108\111\44\32\99\111\115\109\105\99\33\150\176\201\168"
  local dec = assert(Compress.decoder("zstd"))
  local out, trouble = drive(dec, vector, 1)
  assert(tostring(trouble) == "", trouble)
  assert(out == "hello, cosmic!", out)
  assert(dec:done())
  assert(dec:rest() == "")
end

local function test_zstd_multi_frame_decodes_every_frame()
  -- `printf first | zstd -c` .. `printf second | zstd -c`
  local vector = "\40\181\47\253\4\88\41\0\0\102\105\114\115\116\90\143\190\228" ..
    "\40\181\47\253\4\88\49\0\0\115\101\99\111\110\100\55\0\94\77"
  local sizes: {integer} = { 1, 5 }
  for _, size in ipairs(sizes) do
    local out, trouble = drive(assert(Compress.decoder("zstd")), vector, size)
    assert(tostring(trouble) == "", trouble)
    assert(out == "firstsecond", out)
  end
end

local function test_zstd_skippable_frames_are_skipped()
  -- A skippable frame: a magic from 0x184D2A50 to 0x184D2A5F, a
  -- little-endian length, and that many bytes, which decode to nothing.
  local skip = "\80\42\77\24\3\0\0\0abc"
  local last = "\95\42\77\24\0\0\0\0"
  local sizes: {integer} = { 1, 7 }
  for _, size in ipairs(sizes) do
    local dec = assert(Compress.decoder("zstd"))
    local out, trouble = drive(dec, skip .. hello_zst .. last .. hello_zst, size)
    assert(tostring(trouble) == "", trouble)
    assert(out == "hello, cosmic!hello, cosmic!", out)
    assert(dec:rest() == "")
  end
  -- A stream of skippable frames alone holds nothing, and is no error.
  local out, trouble = drive(assert(Compress.decoder("zstd")), skip)
  assert(out == "" and trouble == "", trouble)
end

local function test_zstd_frame_without_a_checksum_decodes()
  -- `printf 'hello, cosmic!' | zstd -c --no-check`
  local vector = "\40\181\47\253\0\88\113\0\0\104\101\108\108\111\44\32\99\111\115\109\105\99\33"
  local out, trouble = drive(assert(Compress.decoder("zstd")), vector)
  assert(tostring(trouble) == "", trouble)
  assert(out == "hello, cosmic!", out)
end

local function test_zstd_corrupt_checksum_is_refused()
  local bad = hello_zst:sub(1, -2) .. string.char((assert(hello_zst:byte(-1)) + 1) % 256)
  local out, trouble = drive(assert(Compress.decoder("zstd")), bad)
  assert(tostring(trouble) == "compress: corrupt zstd data", trouble)
  assert(out == "", out)
  -- A flipped byte in the content is caught by the same checksum.
  local flipped = hello_zst:sub(1, 9) .. "j" .. hello_zst:sub(11)
  local _, flipped_trouble = drive(assert(Compress.decoder("zstd")), flipped)
  assert(flipped_trouble == "compress: corrupt zstd data", flipped_trouble)
end

local function test_zstd_frame_short_of_its_declared_size_is_corrupt_however_split()
  -- A single-segment frame that declares 72 bytes of content and ends on an
  -- empty last block. zstd checks the size itself only when it decodes the
  -- frame whole or ends it on a block holding data, so the result used to
  -- depend on how the input was split. Followed by a skippable frame, it
  -- is the same.
  local short = "\40\181\47\253\32\72\1\0\0"
  for _, frame in ipairs({ short, short .. "\80\42\77\24\0\0\0\0" }) do
    for size = 1, #frame do
      local out, trouble = drive(assert(Compress.decoder("zstd")), frame, size)
      assert(tostring(trouble) == "compress: corrupt zstd data", ("split by %d: %q"):format(size, trouble))
      assert(out == "", out)
    end
  end
  -- Frames that keep their promise decode however they are split: an
  -- empty frame that declares none, and a block of data that declares all.
  local empty = "\40\181\47\253\32\0\1\0\0"
  local one = "\40\181\47\253\32\1\9\0\0x"
  for _, frame in ipairs({ empty, one }) do
    for size = 1, #frame do
      local out, trouble = drive(assert(Compress.decoder("zstd")), frame, size)
      assert(tostring(trouble) == "", ("split by %d: %q"):format(size, trouble))
      assert(out == (if frame == one then "x" else "" end), out)
    end
  end
  -- What is held of one frame is not carried into the next: a skippable
  -- frame with a payload (whose length zstd reports as its content size),
  -- and a frame that declares no size, each after one that declared 1.
  local record Case
    frames: string
    want: string
  end
  local cases: {Case} = {
    { frames = one .. "\80\42\77\24\4\0\0\0abcd", want = "x" },
    { frames = one .. "\40\181\47\253\0\0\9\0\0y", want = "xy" },
  }
  for _, case in ipairs(cases) do
    for size = 1, #case.frames do
      local out, trouble = drive(assert(Compress.decoder("zstd")), case.frames, size)
      assert(tostring(trouble) == "", ("split by %d: %q"):format(size, trouble))
      assert(out == case.want, ("split by %d: %q"):format(size, out))
    end
  end
  -- A second frame short of its declared size is corrupt as the first is.
  local twice = one .. short
  for size = 1, #twice do
    local _, trouble = drive(assert(Compress.decoder("zstd")), twice, size)
    assert(tostring(trouble) == "compress: corrupt zstd data", ("split by %d: %q"):format(size, trouble))
  end
end

local function test_zstd_malformed_frame_header_is_corrupt()
  -- The frame header descriptor's bit 3 is reserved and must be zero:
  -- ZSTD_getFrameHeader refuses the header before any window is judged.
  local reserved = "\40\181\47\253\8\0\0\0\0\0"
  local out, trouble = assert(Compress.decoder("zstd")):update(reserved)
  assert(out == nil and tostring(trouble) == "compress: corrupt zstd data", tostring(trouble))
end

local function test_zstd_header_window_log_over_the_maximum_is_refused()
  -- A window descriptor of 0xF8 has exponent 31, a window log of 41,
  -- over zstd's maximum: the header parse itself returns windowTooLarge,
  -- which reads as the window message, not as corrupt.
  local huge = "\40\181\47\253\0\248\1\0\0\0"
  local out, trouble = assert(Compress.decoder("zstd")):update(huge)
  assert(out == nil and tostring(trouble) == "compress: zstd window larger than the limit", tostring(trouble))
end

local function test_zstd_truncated_input_errors_on_finish()
  local cuts: {integer} = { 1, 4, 20 }
  for _, cut in ipairs(cuts) do
    local dec = assert(Compress.decoder("zstd"))
    assert(dec:update(hello_zst:sub(1, #hello_zst - cut)))
    local last, trouble = dec:finish()
    assert(last == nil and tostring(trouble) == "compress: truncated zstd stream", tostring(trouble))
  end
end

local function test_zstd_window_limit_is_enforced()
  -- `printf 'hello, cosmic!' | zstd -c --long=28`: its header asks for a
  -- 256 MiB window, over the default limit of 128 MiB.
  local wide = "\40\181\47\253\4\144\113\0\0\104\101\108\108\111\44\32\99\111\115\109\105\99\33\150\176\201\168"
  local out, trouble = assert(Compress.decoder("zstd")):update(wide)
  assert(out == nil and tostring(trouble) == "compress: zstd window larger than the limit", tostring(trouble))
  assert(drain(assert(Compress.decoder("zstd", { max_window = 1 << 28 })), wide, 100) == "hello, cosmic!")
  -- The limit is compared as given, not rounded: 2^28 - 1 refuses 2^28.
  local _, rounded = assert(Compress.decoder("zstd", { max_window = (1 << 28) - 1 })):update(wide)
  assert(tostring(rounded) == "compress: zstd window larger than the limit", tostring(rounded))
  -- hello_zst asks for 2 MiB, which 1 MiB refuses.
  local _, small = assert(Compress.decoder("zstd", { max_window = 1 << 20 })):update(hello_zst)
  assert(tostring(small) == "compress: zstd window larger than the limit", tostring(small))
end

local function test_zstd_window_limit_holds_for_a_frame_decoded_in_one_pass()
  -- A frame whose header declares a 256 MiB window and 300 bytes of "a":
  -- zstd decodes it whole before it looks at the window, so the limit
  -- is judged from the header, however the bytes arrive.
  local frame = "\40\181\47\253\64\144\44\0\99\9\0\97"
  local refused = "compress: zstd window larger than the limit"
  local _, whole = assert(Compress.decoder("zstd")):update(frame)
  assert(tostring(whole) == refused, tostring(whole))
  local _, bounded = assert(Compress.decoder("zstd")):update(frame, 100)
  assert(tostring(bounded) == refused, tostring(bounded))
  local _, bytewise = drive(assert(Compress.decoder("zstd")), frame, 1)
  assert(bytewise == refused, bytewise)
  assert(drain(assert(Compress.decoder("zstd", { max_window = 1 << 28 })), frame, 100) == string.rep("a", 300))
end

local function test_zstd_decoder_survives_many_empty_updates_mid_frame()
  local dec = assert(Compress.decoder("zstd"))
  local first = assert(dec:update(hello_zst:sub(1, 10)))
  local parts: mut {string} = { first }
  for _ = 1, 40 do
    parts[#parts + 1] = assert(dec:update(""))
  end
  parts[#parts + 1] = assert(dec:update(hello_zst:sub(11)))
  parts[#parts + 1] = assert(dec:finish())
  assert(table.concat(parts) == "hello, cosmic!")
end

local function test_zstd_encoder_writes_what_the_zstd_command_writes()
  -- One frame, its window from the level and no content size (a stream
  -- does not know it), then the checksum: byte for byte the command's.
  local enc = assert(Compress.encoder("zstd"))
  assert(assert(enc:update("hello, cosmic!")) .. assert(enc:finish()) == hello_zst)
  -- `zstd -19` differs only in the window its level asks for.
  local enc19 = assert(Compress.encoder("zstd", { level = 19 }))
  local packed = assert(enc19:update("hello, cosmic!")) .. assert(enc19:finish())
  assert(packed == hello_zst:sub(1, 5) .. "\104" .. hello_zst:sub(7), Codec.hex(packed))
end

local function test_zstd_round_trips_at_every_level_and_chunking()
  local noise: mut {string} = {}
  for i = 1, 4096 do
    noise[i] = string.char(((i * 2654435761) >> 13) % 256)
  end
  local plain = string.rep("the quick brown fox jumps over the lazy dog. ", 2000) .. table.concat(noise)
  local levels: {integer} = { 1, 3, 9, 19 }
  local sizes: {integer} = { 1000, #plain }
  for _, level in ipairs(levels) do
    for _, size in ipairs(sizes) do
      local packed, enc_trouble = drive(assert(Compress.encoder("zstd", { level = level })), plain, size)
      assert(enc_trouble == "", enc_trouble)
      assert(#packed < #plain, tostring(level) .. ": " .. tostring(#packed))
      local dec = assert(Compress.decoder("zstd"))
      local out, dec_trouble = drive(dec, packed, size)
      assert(dec_trouble == "", dec_trouble)
      assert(out == plain, tostring(level) .. "/" .. tostring(size) .. ": " .. tostring(#out))
    end
  end
  -- Nothing in is one empty frame out, which decodes to nothing.
  local empty = assert(Compress.encoder("zstd"))
  local packed = assert(empty:update("")) .. assert(empty:finish())
  assert(packed:sub(1, 4) == "\40\181\47\253", Codec.hex(packed))
  local out, trouble = drive(assert(Compress.decoder("zstd")), packed)
  assert(out == "" and trouble == "", trouble)
end

local function test_zstd_encoder_output_is_the_same_from_run_to_run()
  local plain = string.rep("reproducible ", 5000)
  local first = assert(Compress.encoder("zstd", { level = 12 }))
  local a = assert(first:update(plain)) .. assert(first:finish())
  local second = assert(Compress.encoder("zstd", { level = 12 }))
  local b = assert(second:update(plain:sub(1, 777))) .. assert(second:update(plain:sub(778))) ..
    assert(second:finish())
  assert(a == b, "the same input and level, split differently, came out differently")
end

local function test_zstd_encoder_throws_after_finish()
  local enc = assert(Compress.encoder("zstd"))
  assert(enc:update("x"))
  assert(enc:finish())
  local updated, _ = pcall(function() local _, _ = enc:update("y") end)
  assert(not updated)
  local finished, _ = pcall(function() local _, _ = enc:finish() end)
  assert(not finished)
  assert(enc:pending() == false)
end

-- 200000 bytes of one 1500-letter text over and over, as `xz
-- --check=sha256 --lzma2=dict=4KiB` and `bzip2 -1` write them: every
-- match reaches 1500 bytes back, so the output passes the 4 KiB
-- dictionary's end and the decoder's 64 KiB slice at many offsets, and
-- bzip2 needs three blocks.
local period_xz = assert(Codec.unbase64(
  "/Td6WFoAAArh+wyhAgAhAQAAAAA3J5fW4w0/BBhdADedyx+QpBVbDTUhCTwWysF5qv4PcxMf9rABiDDxv+7F6FDtvUm6OG6K1wkh" ..
    "AOYpRhiOiu4xBzG/4iMW+3F2a70tXzG8I5oiKabvpKR6e4BQiy8ylwfXy8LCFapt9OFz1uDGFfuTlgZBoPPbH4TqVFTAGXrf1s9O" ..
    "Aey5/Vo7UgAHyO1HiJ2wbsxqtr4n+Vz0a7uAvb2aw7VL5Z8WdpVCE2TtmPi2u12BMPFXf0SKspoVhidcewhtslvZRDD1H6i3DZLZ" ..
    "KWy2GqiBGqsD3BlzRRuZO3ne9WOTRJrxjj6CqkxG/esK81k8gxKuY0aGKJDy+vOfn/CuWBAjhe+ZGCr49+LZUZLNLQ8LYkVI4yl4" ..
    "fwb525tDA8+7iMoqvA4ybOO0q2DDf4OsbtJFXhDhw5nSXx/BLRghk3VeqVTHYWOMC3jMyXU5MGrdn3u8atwifOWZwpj8bk3dwR9r" ..
    "FWfhMT+J+4vzVTassQ8AUVG6/LRKlB28Hvu1+vrrrI2Ih44e1FFfJCYwVx35M+nbOxAFrWBA+uUveSapPlkJBAce4pOiuEBmwmiM" ..
    "EgOhxJYknQQmX2/NoQvFMibeDnP9wrZjhZqFo0Aho0meGPsZKgpRfVqqtubYRnyYLLD5hvNgHQiB0X2W76Gv+ftO6h4vP8RIgmmo" ..
    "HgnxtEeT6jO2RvKqZZxH/RwaoaTZ2JMtJJxrgZFApJKfHsl0speVQslNnJlUZJuL6rY3taxhWQqHPxJbjOGFefxBwvaj3Y6NvPrK" ..
    "mSV9Pf5btWlHQLkDYnwfswuGbS65cwJrQaLoa9lQm0x4Ij07SsHGITCI7D1Q+QrY7qkUkLMDkZisoAfmfgMtsMq8bWIPlRURaVUN" ..
    "PHs23bbe+lPRJNfMEGsGa0hCENincWZx0zBjcoh/M2S3ayN1nL+erWkVEK2Kyu69j3Yw02O6uhK6X91lp62SlFqcC9+I3NhAixy4" ..
    "l5kdytQS9pYP/zTzgWTbf4ShBzrfi4uKUCZZid5R4L9ZVrrl150iPlVsYfHGxbkqJqXQGNyLau3MlgDlPLhQ7oHvptMrSn2kgQlo" ..
    "Qtam7A6vE98n8Vrph0tRtabV/RRDmlm79GeAHHRo8Z9GDLs1ploSUBFt2VmY9DWUX2l4KXSByvl4y6qLaXmeIj4FgUDOvP4AImQl" ..
    "A48ZexavuvVauWAcFUoIu7QKD5W54qtLZdr71ZAANDbeLFAx+5jSlpyo6Ykp/splZnazTyi0yIWL/fUE9KiJS/TIA8rbZ0KeWMfi" ..
    "h0T3bap/HROolzPovHPJfJo8NFOKmrZG/wviHu8NDzms6dIKvDrr8N6xDRcF0ViMyEjKt3WDBLz0GHSd5GL6UVjf/ac71LIoJkyN" ..
    "SlkZebpvtdAw6PJTP2sBEkFrIuqJ/SveDKbMVAAAuTZaKtAXpudQO/sA4POr5KSA4mjB8eJ3msSC/XSRkT4AAcwIwJoMAP/dc7+2" ..
    "6d8cAgAAAAAKWVo="))
local period_bz2 = assert(Codec.unbase64(
  "QlpoMTFBWSZTWVwjE1wAbsWBgD////BgGV8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACgAADJkFAAAGTIKAAAMmQUAAAZMgoAAA" ..
    "yZAUqo00TyGhoGk+UHdB8oPlBjQZ0H5QeqDdQaIOVBmg7IPqDJB6oMkHKg+0GtBwQeUHGg1QaINkHNBuoPtBlQfqD5QcqD5QfaD1" ..
    "QbIPNB4oPKDGg3UHygyoNKDSgwoPaDgg/INiDRB+oNqDCg5oNqDJB2oPFB7oNUHpB8oPVBig7UHug/UH8gwoMaDOg4UGqDwg6UGi" ..
    "Dsg/kHqg60H2gyQbUHZBnQeEG+gwoPqDzQaUG+g9IOtBxQdaDzQfqDJB4QYUGVB5oOdBsgyoOVB9QcKDtQY0Hyg1oMEHGg40HGg8" ..
    "0HdB5QcaD6g5UH9QZUHag+UG+g+0Hug+IOFBig6oNaDkgzoPVBsg30G9BrQd0GdB8oM6DSg80HWgyoOVB7QbqD8g1oO6D7QaIMqD" ..
    "Og4UGlB1oOlB/UGdBuoPqDBBhQaIP1B1Qe0HSgwoO9B2oNyD9QbUHqg2oPVB6oPiDVBnQZIMqDyg9IPFB4Qa0GdBhQeqDHvQeaD2" ..
    "g8IMaDfQfyDKg/UHqg5oMaD7Qb1ByoM6DrQYoMKD3IOiD+oPsg/UGxB7oNEGaD7Qd5B9oPNB9INaDjQaKDzQdkH2g3qDRB8oN9Bq" ..
    "gyoN1BrQaIOyD+Qb6DNB+oPNB+QfaDzIPdBxoOCDjQfqDqoPiDdIMqDrQfqD5QdkG6g5oOiDnQdqD8g9UHRB9oNaDog4UHag4IPV" ..
    "B2oNaDsgzoOCDegyoN9Big4IM6D+QclBpQdaDnQaUHhBjQdEH6gzoM6DrQb6DpQaSDrQeqDig70Hmg8UG0g3UHRBzoPNB5QfqDrQ" ..
    "bUGqDRB7oNqDRB4Qd0H9QZIPtBig+oNEHOg7UG6g5UGFBzoPtB+oNqDtQaUHug80HCg50H2g7UG9B5oMEHCg9oPVB6oP6g2oPyDx" ..
    "QbUGFB2oO1B3kGtB1oOtBhQbqDWg3oPCDCgyoN9BlQbUHmg70GiDag80HxBog/UHWg8IN9ByoONB1oM0Gig9IMqDkQfEHSg9UG6g" ..
    "xoO9BhQYIOlBrQcaDWg8qDGg3oOlBnQdkGCD1Qb6DagxoNUHGg+oOqDfQYoOKg/IPqDzQdUHxB9oNKDaQcEHyg5IOSDjQYUHig+U" ..
    "GiDhQckHpBvQYUHRByQYIPtBvoNEHWg1Qf1BhEWKDgg2oOFBhQckHmg7UH9Qa0HWg80HNB3oMqDeg40Heg2oMKDVB8kGtB5QfyD5" ..
    "QeqDGg50GVBwQdUHSgxoOVBwQaUGaDeg2oP1B+QaoNKDGgzoOCDRB+oPNBnQa0GNB8oNUHug5UG1BlQeKDrQd0G1BtQYUHRBlQYI" ..
    "PhBrQdUHmg90HWg8yD9QaINKDGg1oONBnQcaDioMKD1QckHdQcKDtQa0HKgzoOiDJBwQfKDqg50H2g4oOlBog9UH8g9UGdBvoOaD" ..
    "zQeaDSg70HCgzoOVB+oOyDlQaINKD7QcEGdBxoPFBhQblB9QeUH2g0oONBuoMUHCg5INqDgg+0H5B+QZUG6g6UH9QdkGdB8oPNBg" ..
    "g/kGdB4QYIN6D5QZoNUH6gzoOtBxQekGaD+oPNBpQdaDgg2QfqDegyoOSg+0H6g1Qc6Dcg7oPCDSg50GCDvQb0HiQZoO1B/IMEHV" ..
    "B0Qd0GqD0g50Hig4IMEHWgwQfZBlQZINyDhQckHJB9oMaDpQckHSg0QbIO1B4oOqDBB+oP5QbpB/UHugxQckGqD4g2QdEHWg3oO1" ..
    "B5Qd6DdQa0G+g7oN1BlQaIMEHCg7UHBBtQe6DlQdKDfQY0GqDtIMKDvQa0G1BjQc6DnQdaDkg3IPyD3QeKDygxoOSD7Qb6Dug60G" ..
    "yD8g+UHyg4oOFB7oOCDqg70Heg5IMkHJB0oO1B8QeaDmgyQdqDxQZoOyDjQfkGCDKgzoM6D9QbUHGg90H1BlQYUHBBlQcKDjQeqD" ..
    "Cg30HmgwIO9BhIPhBuoMKDeg9IOiDxQa0Hqg/qDkgwQeEHSg+UHKg/qDrQd6DWg70GOyDagxQfaDGg40G5B1oM0GyDtQb6DSgzoO" ..
    "NBig7oMaD6g1oPdBnQZIO1BjQdqDVB7QeaDCgzQdaDRByoM6DWg9KDdQdaDnQaUGSDtQZoP1B/UHFB3QaIPSDsg5UH2g5oNyDGg1" ..
    "oPtBzQaINEG1B3oOKD5QY0HSg70HWgxQeKDxQb6DkgxQaIPdBwoNqDfQcUHNBvoMUGlBhQd6DNB0oOVBtQYUGtB6oNkG1BvoPVB+" ..
    "QaUHNBvoNUGaDxIMqD1QeKDgg4UGFBkg7UG6g40GiDjQbkG6g1Qf1BvQc0H9QY0HCg3UH9QaoMkG+g6IONByoN1B1oPiDcoO9B/I" ..
    "O6Dqg5UG1BggxQeaD1QbqDig+UH6g3qDhQZ0HWg5oPVB+oONB9oPlB7oNKDZB2QZUHOg3UHdB9oPdBig/UHGg8UHiQbqDWg4INEG" ..
    "FB5oO1B3oNUHBB9oNEHmg1UGFB2Qc1B3oN1B0oPkgyoOtB2oOlBxoNkG1BzQZUHCgyQdEH5B4oPqD5Qe0Hig/qDmg40HOg5IOlB/" ..
    "UHCg5UGdB5QfEHGg/SDsg+oMkH2g4oPFB3oNqDJB/UH2g40GSDfQeZBnQZUHCgxoMKD8g90GNBtQbqDog8UH6g70GNB/INkGqDRB" ..
    "woPtBjQd6D3QeqDnIP1B2oNVB7oPKD9QfEHGg40HSg6UH9Qb6DGg80HSg0oM0GdBlQeqDFB3QdqDSg/qDxQY0Hag60HCg/UG1B1o" ..
    "OlBggxoOKDag1oNFB+oOVBwoOVBxoN9B3QZ0HNB7oNKDfQfyDjQdaDigyoMKDrQf1BrQaIOVBzoOiDVBgg40HhBxoPaDSg/kG9B7" ..
    "oOiDOg4UHmg7IOKDVB0QbUGKDZBxQeaDug80Heg0kGFBig8IONBtQbUG9B2oOSDlQbkHqg+qD2g50GtB7IOcgxoN1B3oP6g30GCD" ..
    "5QeUG+gyoO6DfQcqDFBvoMkGVB/UGtByQfyDdQb0HOg3UHlByoOVBkgzoNaDRB5oNqDZB1oOigwoPlBgg5UGVBhQfUH1B0oPqDyg" ..
    "60HdQeKDmg0oPFBqg9UHmg5UH1BvoPaD1QdkHKgyoOtBrQe6Dkg/qDCQbqDnIPVBwoNqDag9UHyg6oO9B2QZoNaD1QfqDjQaUHug" ..
    "zQc6D7QZ0H6g+UHkg8qDFBnQeqDCg90HtB8QYoN6D+oPtB/UH9QbUGNBjQcaDxQaUHpBnQd6Dag90HSg40GNB+oMkHmgzQfaD9Qe" ..
    "aD4g3UHugxoNkH1B6kGqDGg1QbkHtB3oPyg7oM6DCgwQaUHxBkgxoPCDGg3UHOg/UG5BwQYoNZBpQckHSg90Hug80GaDyg4oN1B0" ..
    "oONB2oPVB1kHBBuoPFBvQb6DrQd0HCgxoN1BwoMaDjQcaD9QdaD+oPdBuUHCg9IOSDug1QfUGJBwQZIPFBnQb0GKD4g6oOFBwQcq" ..
    "DFB1QcaDpQZUHWg7KDpQZUG6g60HxB4oO1B1oPaDtQfaDhINqDmg30H+YoKyTKayCgDTqgCzpQMAf///4MAyvgAAAAAAAAAAAAAA" ..
    "AAAAAAAAAAAAAAAAAAAUAAAZMgoAAAyZBQAABkyCgAADJkFAAAGTIClVGIE2Q0GifKDvQfEHxBlQdKD8QekG6g0oOKDpQdqDag50" ..
    "Hqg50HGg2Qa0GNB5oOCDWg0oPtB/UG5Bsg50H5B8QcUHxBsg9IPtB5QeKDzQZINyD5Qc0GlBpQYUHugxoP1B9UGlB+oPqDCg/qD7" ..
    "Qc6DtQeEHug1oPVB8QeqDKg7UHug/IOVBhQZIOlBig1oPFB1oNKDtQcqD0gzoNkHOg+0Hag6UHig30GFBtQeaDRBvQeqDNBwoM6D" ..
    "yg/UHOg8UGCDnQeUH8g+0HNBxoNqDFB2QZIPlBqgwoOFBwQcKDyg70Hmg4INqDjQckHNB2QfKDfQbUHug+UGNBlQZ0GqDjQdEHpB" ..
    "9oN9BvoNUHeg6IPlB0QaUHlBmg5oOKD3QbqD9Qa0Heg2QaUHOg6IMaDSgzQdaDkg6INyDagwoMKDSg/IM6D3QdaDBB3QdqDdQfqD" ..
    "7QeqD7QekHqg+UGtB0oOdBzQeaD0g8UHig1oOlBhQeqDvQeaD3QeKDFBvQcaDkg/IPSDpQZUGyDeQcaDogzoMqDBB7UHWg5INlB+" ..
    "QfVB7QaUHSg2oO8g2QeqDZQa0HBBpIPNB2oNkG+QaUHxBvQa0HNBuQaoNKDtQcqDeg6UH6g8oP1BtQeZB7QcEGNBwQfqDOQfKDdI" ..
    "OaDOg/IPlB2oNyD+oOtB/UHZB+oPVB1oNkGqDrQY0HagxoPVB2oNUHag6IMaDfQc0G9BlQY0HRByoOMg0oM0H8g0QeKDKg60H6g6" ..
    "IOiDOg3oOtBpIM6D1QcKDug80Hig+yDdQdaD+QeaDzQfqDOg+0GtBpQe0H1BpQeKDvQcqDnQbIMqDag0oP5B2oNyDjQYUH9QbIP1" ..
    "B9QdkGlB7QeUGKD+QbUHZBvoPKDCgxoPdB6oPSDlQfUH6g8IPqDCg7IOyDuoNaDOgzoMEG5BrQb6DxQYUHNBvoOdB9QeUHdBpQfa" ..
    "Dyg+UGlB+oM0Hig30HGg4UGdB0oNCD1Qc0HFQfKDrQeqDcgyQd0GCDCg6oNUHCg1QeVBlQb6DrQdEHagwoPSDfQfaDKg1oOFBtQZ" ..
    "0G9BlQcFB+oNqDzQZ0Hyg2oNKD7IMaD4g40HGg4IMKDwg+UGlBjQcaD1Qb6DBB1oONBhQbIN6DSgzQa0HJBhEWVBjQfUGKDCg40H" ..
    "mg7UHJBqgzoPKD+oO9BzQb6DhQd6D6gwoNaD5INaDzQcqD5QekGSD+Qc6DGgzoOqDJBxoMaDRB0oN9B9QfkH6g1oNKDJB0oMaDSg" ..
    "/UHmg6UGqDKg+INaD3QcUH2g5oPFBmg70H1B9QYIOtBzoMKD4oNaDOg80HugzoPKg/UGlBpQZUGtBwoOiDgg4SDCg9IONB3IMaDs" ..
    "g1oOKDpQdaDnQY0HxBnQfyDag4UHVBpQekHKg9IOiDfQf1B5QeaDRB3oMaDpQcUH5B2oONBpQaUGyDGg6IOCDwgwQbiDag80G1Bp" ..
    "QcEG6gyoMaDjQfUGNBsg/UH6g5oNyDrQckHag6IPiDygwoOVB0QeKDCg30Hyg6UGtB+oOlBmg4UHqg6UHKg80GiDNBjQfaD8g30H" ..
    "NBxUG1B+oNaD+QbqDvQeKDSg/qDCg7oN9B4kHSg7IOVB7xQaUGdB4oPNB7oOtBqgxoMKDSgwoNlBzoOdBuoMaDjQcaDZBlQZ0HGg" ..
    "zQdqD7Qd6DVBnQYUH6g5SDdIOVB8oMqDjQa0G1B+oOtBmg30HZB5oO6DdQaoN9B3oN1BzQaUGFBjQdqDGg/IPaDjQdaDfQZUGtB2" ..
    "kGFB3QaoP1Bkg/kH8gzQcaDdQbUHtB4oPNBkg40G1BvQd6DOg+0H6g+IPiDhQYoPdBjQZ0HdB3oONBzoONB1QdqD5QeUH9Qc6DtQ" ..
    "eEHSg7UHCg/UGFBzoOiDog/IPqDhQe0G1BzQYUGNBzoMUHCg9UGCDeg80GCg7oMJB8UG6gwQb6D1QdaDxQaoPSDlQcaDCg8UHVB8" ..
    "oONByQZoO9BrQd6D7QfUGNBtQYoMkG6gzQdKD7QdkG+g0QdKDggyoO9BlQbUGtB7oOlBzoPFBlQdqDWg90HmgwQdKDNBpQcaDog1" ..
    "QepBuoM0H9QaUHOg7UHSg/UHKg4UHeg0oPVB2oOKDZB/UG6gyQa0G1B/UGlBpQfUHeg4UHygyQdaDvQZ0GVB4QeEG9BxoMqDSg9o" ..
    "MUH2g3oOFB/UG9BlQaUGCDug6UHVBxQfUGFBrQeqD7QfaDeg9IP1BpQf1BvoNaDpQeJBzQekHigxoMUGCDnQdqDcg4INKDhQbqDc" ..
    "g1oOVBvoP6g5UGSDFBuQckGtBzoN9B1oOCDjQbkGaD5QblB3oOVB3oM6Dig+oOWNBwoPNB6oNyDjQfEH5BvkGKD+Qbs6DrQekH6g" ..
    "4UGyD5Qe0GlB9oO1BzQdaDcg8UG1B7QZUH6g4IPCDxINyDWgxoNKDBB5oOyDug1oMaDZBpQeUGsgwoO1B/SDug3IOqDaQc0GaDtQ" ..
    "daDhQfaDag/qDnQY0HOg60H6g8INqD4g90HhByoP6g4IP5BxoOqDlQYoOKDog80Hyg4UH5QdqDag50GyDhQeEHeg+oOdByoNqDgg" ..
    "50G+g8yDog5oMUGSDBB+oPaDKg+oN1B1oPCD9Qd0GVByoPtBrQaUGKDZBlQd0HtB6oP5QfkHZBrIPaDzQfkHyg4IOCDrQdUHJBvo" ..
    "MkHmg6oNKDpQdEHOg9UGVB3oO1BpQcqDxQZIOyDNBjQfkH2gzQdUGFBlQcKD6g1QaSD8g40GNBxQcKDeg70HSg/qD3QaUG+g5UHB" ..
    "BnQcKDnQYUGaDlQa0GlBxoP6g60GtBhQcEHig4UHug0QcqDfQe6DrQdKDGg80Hag4UGtB1oPqDKg+0HCg8oO9B5Qd6DSQYIMqDxQ" ..
    "cKD6g+0G+g7IONBxoN1B6oNiD3Qf1BrQe1B/KDJBuoO6DlQb6DCg+UHmg3oOaDvQb0HFBlQb6DnQc0HKg1oONByoNyDfQfyDdQea" ..
    "DjQcaDnQdKDVBpQeUH2g+0GdB1kGFB8QYUHFBzQYUG1BtQdaDag80GaDuQeEH9QaIPFBrQekHlBxoNqDfQe6D0g7UHFBzQZoNaD2" ..
    "g40HKgwkG6g/lB6oMUH2g+0Hqg+UGdB3QdqDpQa0Hqg/UHBBpQe0HSg/kGyDpQfkHxB5UHmQZUHSg9IMKD3Qe6D5QZUG+g5INqDl" ..
    "QckH1BlQZIOCDxQaIPVB0Qd6D6g9oOqDhQZUH5BzoPKDpQbIPyDzQfKDdQe6DKg+0G1B6UGtBlQa0G6g90HdB+UHeg6IMEGFBpQf" ..
    "KDnQZIPFBkg3UH8g/IN1BjQZUGqg0oONB1Qe0Hug80HSg80HCg3IOqDgg7UHpBnIMaDdQeKDfQb0GdB3oMUGSDcgxoMqDgg4IP1B" ..
    "nQckHug3EGNB6oONB3oNaDagyUGNBzoPFB0Qb6DKg+UGdBjQY0HFBlQZ0HBB1Qc6DOg7SDrQc0G5Bmg+UHhB2QZ0Hug7INkGMg+o" ..
    "P6g3oP8xQVkmU1lfAkEdAAAFAYA/Ob5wIAAiI9QGjI2oKZMTIMjItDAMuNg6RSj1Vn6COVnS5K79T4u5IpwoSBLHb+MA"))

local function period(): string
  local letters: mut {string} = {}
  local x = 777
  for i = 1, 1500 do
    x = (x * 1103515245 + 12345) % 2147483648
    letters[i] = string.char(97 + (x >> 16) % 26)
  end
  return table.concat(letters):rep(134):sub(1, 200000)
end

local function test_xz_and_bz2_decode_across_dictionaries_slices_and_blocks()
  local plain = period()
  local both: {Compress.Format: string} = { xz = period_xz, bz2 = period_bz2 }
  for format, packed in pairs(both) do
    for _, size in ipairs({ #packed, 100, 1 }) do
      local out, trouble = drive(assert(Compress.decoder(format)), packed, size)
      assert(trouble == "" and out == plain, format .. " in pieces of " .. tostring(size) .. ": " .. trouble)
    end
    -- An output limit smaller than any slice.
    local dec = assert(Compress.decoder(format))
    local parts: mut {string} = { (assert(dec:update(packed, 777))) }
    while dec:pending() do
      parts[#parts + 1] = assert(dec:update("", 777))
      assert(#assert(parts[#parts]) <= 777)
    end
    assert(table.concat(parts) .. assert(dec:finish()) == plain, format)
    -- One bit of the data changed fails the check, whatever it decodes to.
    local middle = #packed // 2
    local bent = packed:sub(1, middle - 1) .. string.char(packed:byte(middle)! ~ 1) .. packed:sub(middle + 1)
    local bad, why = Compress.decode(format, bent)
    assert(bad == nil and tostring(why):find("^compress: corrupt ") ~= nil, tostring(why))
  end
end

-- `bzip2 -c -1` and `bzip2 -c -9` of 40000 lines of "abcdefg", written
-- once by the command itself (bzip2 1.0.8) and embedded: -1 cuts three
-- full blocks of 100 kB and a fourth partial one, -9 one.
local abcdefg_bz2_1 = assert(Codec.unhex(
  "425a6831314159265359278494e30030d1410000103f8020007043020295007a1282c42505dd22505b44a0b889417512" ..
    "82dc2505e84a0be6282b24ca6b2d2390eea0124e9820000207f004000e08604052a00f22505844a0b289416a1282dc25" ..
    "05c84a0b3d84a0bc89417cc50564994d678a9569e40124e704000040fe008001c10c080a5401e84a0b10941661282cea" ..
    "1282da2505c44a0ba8941791282f98a0ac9329aca70c9939000272e08000081fc0100028430204d5401e250ac5142b24" ..
    "a15a250ad928570942ba4a15e250af8bb9229c284809829e2680"))
local abcdefg_bz2_9 = assert(Codec.unhex(
  "425a6839314159265359ea5990b9009c3fc10000103f8020007043020295007808546008546408546808546c08547008" ..
    "547408547808547c5dc914e14243a96642e4"))

local function test_bz2_decodes_what_the_bzip2_command_writes()
  local plain = string.rep("abcdefg\n", 40000)
  assert(assert(Compress.decode("bz2", abcdefg_bz2_1)) == plain)
  assert(assert(Compress.decode("bz2", abcdefg_bz2_9)) == plain)
  -- `bzip2 -c < /dev/null`: the header, the end-of-stream magic, a zero CRC.
  assert(assert(Compress.decode("bz2", assert(Codec.unhex("425a683917724538509000000000")))) == "")
end

local function test_xz_decodes_the_empty_stream()
  -- `xz -c </dev/null`: header, an index of no blocks, footer.
  assert(assert(Compress.decode("xz", assert(Codec.unhex(
    "fd377a585a000004e6d6b446000000001cdf44211fb6f37d010000000004595a")))) == "")
end

--- `n` as xz's variable-length integer: seven bits a byte, low first.
local function xz_number(n: integer): string
  local out: mut {string} = {}
  while n >= 128 do
    out[#out + 1] = string.char((n & 127) | 128)
    n = n >> 7
  end
  return table.concat(out) .. string.char(n)
end

local function crc32_le(text: string): string
  return string.pack("<I4", raw_compress.crc32(text))
end

--- An xz stream of `blocks` as `xz` writes data it cannot shrink, in
--- uncompressed LZMA2 chunks: each block a text and the byte that names
--- its dictionary's size (0 is 4 KiB, 18 is 2 MiB).
local function stored_xz(blocks: {{string | integer}}): string
  local flags = "\0\1"
  local out: mut {string} = { "\2537zXZ\0" .. flags .. crc32_le(flags) }
  local index: mut {string} = { "\0" .. xz_number(#blocks) }
  for _, block in ipairs(blocks) do
    local plain, dictionary = block[1], block[2]
    assert(plain is string and dictionary is integer)
    local header = "\2\0\33\1" .. string.char(dictionary) .. "\0\0\0"
    local chunks: mut {string} = {}
    for at = 1, #plain, 65536 do
      local piece = plain:sub(at, at + 65535)
      chunks[#chunks + 1] = (if at == 1 then "\1" else "\2" end) .. string.pack(">I2", #piece - 1) .. piece
    end
    local data = table.concat(chunks) .. "\0"
    out[#out + 1] = header .. crc32_le(header) .. data .. ("\0"):rep(-#data % 4) .. crc32_le(plain)
    index[#index + 1] = xz_number(#header + 4 + #data + 4) .. xz_number(#plain)
  end
  local indexed = table.concat(index)
  indexed = indexed .. ("\0"):rep(-#indexed % 4)
  local tail = string.pack("<I4", (#indexed + 4) // 4 - 1) .. flags
  return table.concat(out) .. indexed .. crc32_le(indexed) .. crc32_le(tail) .. tail .. "YZ"
end

--- A block that begins with an uncompressed chunk asks for its dictionary
--- too (patch/wuffs/01-uncompressed-chunk-asks-for-workbuf.txt): without
--- it the stream failed at the first full slice. The second block's
--- dictionary is larger than the first's.
local function test_xz_decodes_uncompressed_chunks_and_a_growing_dictionary()
  local noise: mut {string} = {}
  local x = 1
  for i = 1, 200000 do
    x = (x * 1103515245 + 12345) % 2147483648
    noise[i] = string.char((x >> 16) % 256)
  end
  local plain = table.concat(noise)
  local packed = stored_xz({ { plain, 0 }, { plain:reverse(), 18 }, { "tail", 0 } })
  for _, size in ipairs({ #packed, 1000 }) do
    local out, trouble = drive(assert(Compress.decoder("xz")), packed, size)
    assert(trouble == "" and out == plain .. plain:reverse() .. "tail", trouble)
  end
  -- The limit holds for each block's dictionary, not the first's alone.
  local out, why = Compress.decode("xz", packed, { max_memory = 1 << 20 })
  assert(out == nil and tostring(why) == "compress: xz memory limit exceeded", tostring(why))
end

--- A CRC-32 carried on from any earlier one is that of the whole.
local function test_crc32_continues_from_an_earlier_one()
  assert(raw_compress.crc32("123456789") == 0xcbf43926)
  assert(raw_compress.crc32("") == 0 and raw_compress.crc32("", 0xffffffff) == 0xffffffff)
  local text = period():sub(1, 3000)
  local whole = raw_compress.crc32(text)
  for _, at in ipairs({ 1, 2, 7, 1499, 2999 }) do
    assert(raw_compress.crc32(text:sub(at + 1), raw_compress.crc32(text:sub(1, at))) == whole, tostring(at))
  end
end

--- A zlib stream that wants a preset dictionary (RFC 1950's FDICT) is
--- refused, and said to be whole.
local function test_a_zlib_stream_that_wants_a_dictionary_is_refused()
  local out, why = Compress.decode("zlib", "\120\187\0\0\0\1\3\0\0\0\0\1")
  assert(out == nil and tostring(why) == "compress: cannot read compressed data (dictionary required)", tostring(why))
end

-- The message of what `f` raised, which names the line of this file
-- that called the public function.
local function raised_here(f: function()): string
  local ok, why = pcall(f)
  assert(not ok, "expected a raise, but the call returned")
  local text = tostring(why)
  assert(text:match("^cosmic%.compress_test:%d+: ") ~= nil, text)
  return text
end

--- Texts at the edges of what the xz and bzip2 encoders do: bzip2's runs of 4 to 255 and its blocks,
--- xz's chunks of 64 KiB, one stored among packed ones, its window and its repeated distances.
local function edges(): {string: string}
  local runs: mut {string} = {}
  for _, n in ipairs({ 1, 2, 3, 4, 5, 254, 255, 256, 258, 259, 260, 600 }) do
    runs[#runs + 1] = ("a"):rep(n) .. ("b"):rep(n)
  end
  local noise = random_like(150000)
  local rows: mut {string} = {}
  for i = 1, 6000 do
    rows[i] = ("row %d is %d;\0\1"):format(i, (i * 7919) % 1000)
  end
  local table_of = table.concat(rows)
  return {
    nothing = "", ["one byte"] = "a", runs = table.concat(runs), ["one long run"] = ("\0"):rep(300001),
    period = period(), rows = table_of, ["noise in rows"] = table_of .. noise .. table_of,
    -- Runs that end a bzip2 block of level 1 on its last byte, and that must open the next one instead.
    ["a full block"] = random_like(99995) .. ("\0"):rep(4) .. "tail",
    ["a block too full"] = random_like(99996) .. ("\0"):rep(4) .. "tail",
    ["every byte"] = assert(Codec.unhex("000102030405060708ff")):rep(3),
  }
end

local own: {Compress.Format} = { "xz", "bz2" }
local every_format: {Compress.Format} = { "raw", "zlib", "gzip", "zstd", "xz", "bz2" }

--- What the xz and bzip2 encoders write, at any level and however the input is split, is the same stream, and it decodes.
local function test_xz_and_bz2_encoders_round_trip_and_do_not_follow_the_split()
  for name, plain in pairs(edges()) do
    for _, format in ipairs(own) do
      for _, level in ipairs({ 1, 4, 9 }) do
        local packed = assert(Compress.encode(format, plain, { level = level }))
        assert(assert(Compress.decode(format, packed)) == plain, format .. ": " .. name)
        if format == "bz2" and level < 9 then
          for _, size in ipairs({ 997, 70001 }) do
            local split = drive(assert(Compress.encoder(format, { level = level })), plain, size)
            assert(split == packed, ("%s of %s in pieces of %d"):format(format, name, size))
          end
        end
      end
    end
    local whole = drive(assert(Compress.encoder("xz", { level = 1 })), plain)
    assert(assert(Compress.decode("xz", whole)) == plain, name)
    for _, size in ipairs({ 997, 70001 }) do
      assert(drive(assert(Compress.encoder("xz", { level = 1 })), plain, size) == whole, name)
    end
  end
end

--- An update of nothing, before the input or in it, changes nothing.
local function test_an_empty_update_changes_no_encoders_stream()
  for _, format in ipairs(every_format) do
    local enc = assert(Compress.encoder(format))
    local parts: mut {string} = {}
    for _, piece in ipairs({ "", "hello, ", "", "cosmic!", "" }) do
      parts[#parts + 1] = assert(enc:update(piece))
    end
    parts[#parts + 1] = assert(enc:finish())
    local packed = table.concat(parts)
    assert(packed == drive(assert(Compress.encoder(format)), "hello, cosmic!"), format)
    assert(assert(Compress.decode(format, packed)) == "hello, cosmic!", format)
  end
end

--- An xz encoder whose input is longer than its window (1 MiB at level 1) moves it along, and finds what is still in it.
local function test_an_xz_encoder_moves_its_window()
  local far = random_like(700000)
  local plain = far:rep(5) .. ("cosmic "):rep(1000)
  local packed = drive(assert(Compress.encoder("xz", { level = 1 })), plain, 300007)
  assert(#packed < 720000, tostring(#packed))
  assert(assert(Compress.decode("xz", packed)) == plain)
end

--- They pack about as well as the `xz -6` and `bzip2 -9` commands do.
local function test_xz_and_bz2_encoders_pack_as_the_commands_do()
  local texts = edges()
  local record Bound
    text: string
    format: Compress.Format
    most: integer
  end
  local bounds: {Bound} = {
    { text = "runs", format = "xz", most = 128 }, -- the command: 124
    { text = "runs", format = "bz2", most = 80 }, -- the command: 78
    { text = "period", format = "xz", most = 1180 }, -- the command: 1112
    { text = "period", format = "bz2", most = 2960 }, -- the command: 2923
    { text = "rows", format = "xz", most = 6200 }, -- the command: 5592
    { text = "rows", format = "bz2", most = 12200 }, -- the command: 11750
    { text = "noise in rows", format = "xz", most = 159000 }, -- the command: 156944
    { text = "noise in rows", format = "bz2", most = 174000 }, -- the command: 170921
  }
  for _, bound in ipairs(bounds) do
    local packed = assert(Compress.encode(bound.format, texts[bound.text]!))
    assert(#packed <= bound.most, ("%s of %s: %d bytes"):format(bound.format, bound.text, #packed))
  end
end

--- An xz encoder told how much input follows refuses more.
local function test_an_xz_encoder_refuses_input_past_its_size()
  local enc = assert(raw_compress.xz_encoder(6, 5))
  assert(enc:update("hel"))
  local out, why = enc:update("lo!")
  assert(out == nil and tostring(why) == "compress: the input is longer than its size", tostring(why))
  Test.raises(function() local _, _ = raw_compress.xz_encoder(6, -1) end)
  Test.raises(function() local _, _ = raw_compress.xz_encoder(0) end)
  Test.raises(function() local _, _ = raw_compress.bz2_encoder(10) end)
end

local record Case
  words: string
  call: function()
end

--- An option the format does not read raises, blaming the caller.
local function test_an_option_of_another_format_raises()
  local cases: {Case} = {
    { words = "max_memory is not an option of gzip", call = function()
      local _, _ = Compress.decode("gzip", "x", { max_memory = 5 })
    end },
    { words = "max_window is not an option of xz", call = function()
      local _, _ = Compress.decode("xz", "x", { max_window = 5000 })
    end },
    { words = "max_window is not an option of bz2", call = function()
      local _, _ = Compress.decoder("bz2", { max_window = 5000 })
    end },
    { words = "max_bytes is an option of Compress.decode, not of a decoder",
      call = function() local _, _ = Compress.decoder("gzip", { max_bytes = 1 }) end },
  }
  for _, case in ipairs(cases) do
    local text = raised_here(case.call)
    assert(text:find(case.words, 1, true) ~= nil, text)
  end
end

--- A level or a limit out of its range raises in this module's words,
--- blaming the caller.
local function test_a_value_out_of_range_raises_from_the_caller()
  local cases: {Case} = {
    { words = "gzip level must be 1 to 9, not 10", call = function()
      local _, _ = Compress.encode("gzip", "x", { level = 10 })
    end },
    { words = "zstd level must be 1 to 19, not 0", call = function()
      local _, _ = Compress.encoder("zstd", { level = 0 })
    end },
    { words = "xz level must be 1 to 9, not 0", call = function()
      local _, _ = Compress.encode("xz", "x", { level = 0 })
    end },
    { words = "bz2 level must be 1 to 9, not 10", call = function()
      local _, _ = Compress.encoder("bz2", { level = 10 })
    end },
    { words = "max_memory must be positive", call = function()
      local _, _ = Compress.decoder("xz", { max_memory = 0 })
    end },
    { words = "max_window must be at least 1024", call = function()
      local _, _ = Compress.decode("zstd", "x", { max_window = 1023 })
    end },
    { words = "max_bytes must be at least 0", call = function()
      local _, _ = Compress.decode("gzip", "x", { max_bytes = -1 })
    end },
  }
  for _, case in ipairs(cases) do
    local text = raised_here(case.call)
    assert(text:find(case.words, 1, true) ~= nil, text)
  end
end

--- Bytes after the end of the compressed data fail, in every format.
local function test_decode_refuses_trailing_bytes_in_every_format()
  for _, format in ipairs(every_format) do
    local packed = assert(Compress.encode(format, "a"))
    assert(assert(Compress.decode(format, packed)) == "a", format)
    local out, why = Compress.decode(format, packed .. "zz")
    assert(out == nil, format)
    local failure = assert(why)
    assert(failure.message:find("trailing bytes", 1, true) ~= nil, format .. ": " .. failure.message)
  end
end

--- Benches. Text that repeats, 1 MiB of a JSON table of rows, through each format both ways.
local MIB <const> = 1024 * 1024

local function repeating_mib(): string
  local rows: mut {string} = {}
  for i = 1, 1000 do
    rows[i] = ('{"id":%d,"name":"user%d","score":%d.5,"at":{"x":%d,"y":%d},"tags":["a","b"]}'):format(i, i, i, i, -i)
  end
  local one = "[" .. table.concat(rows, ",") .. "]"
  return string.rep(one, 1 + MIB // #one):sub(1, MIB)
end

local function encoding(b: Bench.B, format: Compress.Format)
  local text = repeating_mib()
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Compress.encode(format, text)!
  end
end

local function expanding(b: Bench.B, format: Compress.Format, packed: string)
  b.bytes = #assert(Compress.decode(format, packed))
  b.reset()
  for _ = 1, b.n do
    local _ = Compress.decode(format, packed)!
  end
end

local function decoding(b: Bench.B, format: Compress.Format)
  expanding(b, format, assert(Compress.encode(format, repeating_mib())))
end

local function bench_encode_gzip_1_mib(b: Bench.B) encoding(b, "gzip") end
local function bench_decode_gzip_1_mib(b: Bench.B) decoding(b, "gzip") end
local function bench_encode_zstd_1_mib(b: Bench.B) encoding(b, "zstd") end
local function bench_decode_zstd_1_mib(b: Bench.B) decoding(b, "zstd") end
local function bench_encode_xz_1_mib(b: Bench.B) encoding(b, "xz") end
local function bench_encode_bz2_1_mib(b: Bench.B) encoding(b, "bz2") end
local function bench_decode_xz_1_mb(b: Bench.B) expanding(b, "xz", period_xz:rep(5)) end
local function bench_decode_bz2_1_mb(b: Bench.B) expanding(b, "bz2", period_bz2:rep(5)) end
