--- [`cosmic.http.hpack`] against RFC 7541's Appendix C and against Go's
--- golang.org/x/net/http2/hpack. testdata/hpack/vectors.json holds the
--- Appendix C blocks, blocks Go's encoder wrote for random header lists
--- (table size changes among them), and Go's Huffman code of random
--- strings; a Go program outside the tree wrote it.
local type Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local Hpack = require("cosmic.http.hpack")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/hpack/vectors.json", letters = "r" } } }

local record VectorField
  name: string
  value: string
  sensitive?: boolean
end

local record Step
  hex: string
  fields: {VectorField}
  --- The dynamic table's size after the block, where the RFC gives it.
  size?: integer
end

local record Series
  name: string
  table_size: integer
  --- "never" or "always" where an encoder writes these blocks again, else "".
  huffman: string
  steps: {Step}
end

local record Coded
  plain: string
  coded: string
end

local record Vectors
  appendix_c: {Series}
  go_encoder: {Series}
  huffman: {Coded}
end

local VECTORS <const> = Shape.record_of("Vectors")

local function vectors(): Vectors
  return (assert(Shape.decode_into(assert(Fs.read("testdata/hpack/vectors.json")), VECTORS.spec)))
end

local function unhex(text: string): string
  return (text:gsub("%x%x", function(pair: string): string
    return string.char(math.tointeger(tonumber(pair, 16))!)
  end))
end

local function hex(bytes: string): string
  return (bytes:gsub(".", function(c: string): string return ("%02x"):format(c:byte()!) end))
end

--- Raises unless `got` is the vector's fields, in order.
local function same_fields(got: {Hpack.Field}, want: {VectorField}, where: string)
  assert(#got == #want, where .. ": " .. tostring(#got) .. " fields, not " .. tostring(#want))
  for i, w in ipairs(want) do
    local g = got[i]!
    assert(g.name == w.name and g.value == w.value, ("%s: field %d is %q: %q"):format(where, i, g.name, g.value))
    assert((g.sensitive == true) == (w.sensitive == true), where .. ": field " .. tostring(i) .. "'s sensitivity")
  end
end

local function decode_series(series: Series)
  local decoder = Hpack.decoder({ max_size = series.table_size })
  for n, step in ipairs(series.steps) do
    local where = series.name .. " block " .. tostring(n)
    local fields = assert(decoder:decode(unhex(step.hex)))
    same_fields(fields, step.fields, where)
    if step.size ~= nil then
      assert(decoder:size() == step.size, where .. ": table size " .. tostring(decoder:size()))
    end
  end
end

--- Each Appendix C block decodes to its fields, the table at the size
--- the RFC gives after it.
local function test_the_appendix_c_blocks_decode()
  for _, series in ipairs(vectors().appendix_c) do
    decode_series(series)
  end
end

--- After C.3's three requests the table is the RFC's, newest first.
local function test_the_table_after_c3_is_the_rfcs()
  local series = vectors().appendix_c[5]!
  assert(series.name == "C.3")
  local decoder = Hpack.decoder()
  for _, step in ipairs(series.steps) do
    assert(decoder:decode(unhex(step.hex)))
  end
  local entries = decoder:entries()
  local want = { { "custom-key", "custom-value" }, { "cache-control", "no-cache" }, { ":authority", "www.example.com" } }
  assert(#entries == 3)
  for i, w in ipairs(want) do
    assert(entries[i]!.name == w[1] and entries[i]!.value == w[2], "entry " .. tostring(i))
  end
end

--- An encoder writes C.3 to C.6 again byte for byte: Huffman never for
--- C.3 and C.5, always for C.4 and C.6. A table of 256 bytes (C.5, C.6)
--- is a change from the 4096 a decoder starts with, which the first
--- block says first (size update 256: 3f e1 01).
local function test_an_encoder_writes_the_appendix_c_blocks_again()
  local written = 0
  for _, series in ipairs(vectors().appendix_c) do
    if series.huffman ~= "" then
      local mode: Hpack.Huffman = if series.huffman == "always" then "always" else "never" end
      local encoder = Hpack.encoder({ huffman = mode, max_size = series.table_size })
      for n, step in ipairs(series.steps) do
        local fields: mut {Hpack.Field} = {}
        for _, f in ipairs(step.fields) do
          table.insert(fields, { name = f.name, value = f.value })
        end
        local want = step.hex
        if n == 1 and series.table_size == 256 then want = "3fe101" .. want end
        local got = hex(encoder:encode(fields))
        assert(got == want, series.name .. " block " .. tostring(n) .. ": " .. got)
        if step.size ~= nil then assert(encoder:size() == step.size) end
        written = written + 1
      end
    end
  end
  assert(written == 12)
end

--- What Go's encoder wrote, never-indexed fields and table size updates
--- among it, decodes to the header lists it was given.
local function test_go_encoders_blocks_decode()
  local series = vectors().go_encoder
  assert(#series == 6)
  for _, s in ipairs(series) do
    decode_series(s)
  end
end

--- The Huffman code of each string is Go's, and Go's decodes back.
local function test_the_huffman_code_is_gos()
  local pairs_ = vectors().huffman
  assert(#pairs_ == 64)
  for i, p in ipairs(pairs_) do
    local plain, coded = unhex(p.plain), unhex(p.coded)
    assert(Hpack.huffman_encode(plain) == coded, "string " .. tostring(i))
    assert(assert(Hpack.huffman_decode(coded)) == plain, "string " .. tostring(i))
  end
  for b = 0, 255 do
    local c = string.char(b)
    assert(assert(Hpack.huffman_decode(Hpack.huffman_encode(c:rep(3)))) == c:rep(3), "byte " .. tostring(b))
  end
end

--- The codes are canonical, as RFC 7541's Appendix B lists them: in order of length, then of byte, each is the last
--- plus one, shifted left as the length grows, and EOS, 30 ones, is the one left over.
local function test_each_bytes_code_is_the_next_one()
  local lengths: mut {integer} = {}
  local order: mut {integer} = {}
  for b = 0, 255 do
    -- Eight of a code of n bits are n bytes.
    local length = #Hpack.huffman_encode(string.char(b):rep(8))
    lengths[#lengths + 1] = length
    order[#order + 1] = b
  end
  table.sort(order, function(a: integer, b: integer): boolean
    local la, lb = lengths[a + 1]!, lengths[b + 1]!
    if la ~= lb then return la < lb end
    return a < b
  end)
  local code, length = -1, lengths[order[1]! + 1]!
  for _, b in ipairs(order) do
    local l = lengths[b + 1]!
    code, length = (code + 1) << (l - length), l
    local bits = 0
    for i = 1, 4 do
      bits = (bits << 8) | (Hpack.huffman_encode(string.char(b)):byte(i) or 0xff)
    end
    assert((bits >> (32 - l)) == code, "byte " .. tostring(b))
  end
  assert(((code + 1) << (30 - length)) == (1 << 30) - 1, "EOS is not the last code")
end

--- Each way a Huffman code is refused says which, and the shortest codes, which make the most text, decode whole.
local function test_a_huffman_code_says_why_it_is_refused()
  local cases: {string: string} = {
    ["\xff\xff\xff\xfc"] = "hpack: a string holds EOS",
    ["\xff\xff\xff\xff"] = "hpack: a string holds EOS",
    ["\xff"] = "hpack: a string's padding is not the start of EOS",
    ["\xff\xff\xff"] = "hpack: a string's padding is not the start of EOS",
    ["\x00"] = "hpack: a string's padding is not the start of EOS",
    ["\x1c"] = "hpack: a string's padding is not the start of EOS",
  }
  for data, message in pairs(cases) do
    local text, why = Hpack.huffman_decode(data)
    assert(text == nil, hex(data))
    assert(why.message == message and why.code == Hpack.MALFORMED, hex(data) .. ": " .. why.message)
  end
  assert(Hpack.huffman_decode("") == "" and Hpack.huffman_encode("") == "")
  local zeros = ("0"):rep(80000)
  local coded = Hpack.huffman_encode(zeros)
  assert(coded == ("\0"):rep(50000) and Hpack.huffman_decode(coded) == zeros)
end

--- What one encoder writes, one decoder reads, the two tables in step
--- through evictions and size changes.
local function test_an_encoder_and_a_decoder_stay_in_step()
  local encoder = Hpack.encoder()
  local decoder = Hpack.decoder()
  local lists: {{Hpack.Field}} = {
    { { name = ":status", value = "200" }, { name = "x-a", value = ("a"):rep(1000) } },
    { { name = "x-a", value = ("a"):rep(1000) }, { name = "x-b", value = ("b"):rep(3000) } },
    { { name = "authorization", value = "secret", sensitive = true }, { name = "x-b", value = ("b"):rep(3000) } },
    { { name = "x-c", value = "" }, { name = "x-a", value = ("a"):rep(1000) } },
  }
  for round = 1, 3 do
    for n, list in ipairs(lists) do
      if round == 2 and n == 2 then encoder:limit(100) end
      if round == 3 and n == 1 then
        encoder:limit(0)
        encoder:limit(4096)
      end
      local got = assert(decoder:decode(encoder:encode(list)))
      assert(#got == #list)
      for i, f in ipairs(list) do
        assert(got[i]!.name == f.name and got[i]!.value == f.value, ("round %d list %d field %d"):format(round, n, i))
      end
      assert(decoder:size() == encoder:size(), ("round %d list %d"):format(round, n))
      local e, d = encoder:entries(), decoder:entries()
      assert(#e == #d)
      for i, f in ipairs(e) do
        assert(d[i]!.name == f.name and d[i]!.value == f.value)
      end
    end
  end
  for _, f in ipairs(decoder:entries()) do
    assert(f.name ~= "authorization", "a sensitive field was indexed")
  end
end

--- A field that is in a table is written as its index, one byte.
local function test_a_field_in_a_table_is_one_byte()
  local encoder = Hpack.encoder()
  assert(encoder:encode({ { name = ":method", value = "GET" } }) == "\x82")
  encoder:encode({ { name = "x-id", value = "7" } })
  assert(encoder:encode({ { name = "x-id", value = "7" } }) == "\xbe")
end

--- Each way a block can break the format fails MALFORMED.
local function test_a_broken_block_fails_malformed()
  local cases: {string: string} = {
    ["index 0"] = "\x80",
    ["an index past the tables"] = "\xbe",
    ["a size update past the most"] = "\x3f\xe2\x1f",
    ["a size update after a field"] = "\x82\x20",
    ["an integer cut short"] = "\xff",
    ["an integer too large"] = "\xff\xff\xff\xff\xff\xff\x7f",
    ["a string past the block"] = "\x40\x05ab",
    ["a length that would wrap past 2^63"] = "\x00\x7f" .. ("\x80"):rep(9) .. "\x01abc",
    ["an integer longer than it need be"] = "\x3f\x80\x00",
    ["a string cut at its length"] = "\x40",
    ["EOS in a string"] = "\x40\x84\xff\xff\xff\xff\x01a",
    ["padding of 8 bits"] = "\x40\x81\xff\x01a",
    ["padding not of ones"] = "\x40\x81\x00\x01a",
  }
  for what, block in pairs(cases) do
    local got, why = Hpack.decoder():decode(block)
    assert(got == nil, what)
    assert(why.code == Hpack.MALFORMED, what .. ": " .. tostring(why))
  end
end

--- A header list past the limit fails TOO_LARGE, and the decoder reads
--- the next block in step: the oversized block's entries are in its table.
local function test_a_list_past_the_limit_fails_and_stays_in_step()
  local encoder = Hpack.encoder()
  local decoder = Hpack.decoder({ max_list_bytes = 100 })
  local big = encoder:encode({ { name = "x-a", value = ("a"):rep(200) } })
  local got, why = decoder:decode(big)
  assert(got == nil and why.code == Hpack.TOO_LARGE, tostring(why))
  local small = assert(decoder:decode(encoder:encode({ { name = "x-a", value = "b" }, { name = "x-a", value = "b" } })))
  assert(#small == 2 and small[2]!.value == "b")
  assert(decoder:size() == encoder:size())
end

--- A table lowered and raised again between two blocks: the next block
--- tells the peer the smallest size first, so its table drops what the
--- encoder's dropped, then the last (RFC 7541 4.2).
local function test_the_least_table_size_is_sent_before_the_last()
  local encoder = Hpack.encoder()
  local decoder = Hpack.decoder()
  assert(decoder:decode(encoder:encode({ { name = "x-a", value = "1" } })))
  encoder:limit(0)
  encoder:limit(100)
  local block = encoder:encode({})
  assert(block == "\x20\x3f\x45", hex(block))
  assert(#assert(decoder:decode(block)) == 0)
  assert(decoder:size() == 0 and encoder:size() == 0)
end

--- Eviction does not copy the dynamic table on each add: with the
--- collector stopped, 6000 adds to a full table of 1724 entries
--- allocate about what their fields take, where a copy per add would
--- allocate some 75 MiB. The table still holds the newest entries, in
--- order.
local function test_eviction_does_not_copy_the_table()
  local parts: mut {string} = {}
  for i = 1, 6000 do
    local value = ("%05d"):format(i)
    parts[i] = "\x40\x01a" .. string.char(#value) .. value
  end
  local block = table.concat(parts)
  local d = Hpack.decoder({ max_size = 64 * 1024, max_list_bytes = 1024 * 1024 })
  collectgarbage("collect")
  collectgarbage("stop")
  local before = collectgarbage("count")
  local fields, why = d:decode(block)
  local grew_kib = collectgarbage("count") - before
  collectgarbage("restart")
  if fields == nil then error(tostring(why)) end
  assert(#fields == 6000)
  assert(grew_kib < 16 * 1024, ("decoding allocated %d KiB"):format(math.floor(grew_kib)))
  local entries = d:entries()
  local kept = (64 * 1024) // (1 + 5 + 32)
  assert(#entries == kept and d:size() == kept * 38, ("%d entries, %d bytes"):format(#entries, d:size()))
  for i, e in ipairs(entries) do
    assert(e.name == "a" and e.value == ("%05d"):format(6001 - i), e.value)
  end
end

--- The first header fields a browser sends on a connection, none in a table yet.
local REQUEST <const>: {Hpack.Field} = {
  { name = ":method", value = "GET" },
  { name = ":scheme", value = "https" },
  { name = ":authority", value = "www.example.com" },
  { name = ":path", value = "/articles/2026/12/a-longer-title?page=2" },
  { name = "accept", value = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" },
  { name = "accept-language", value = "en-US,en;q=0.5" },
  { name = "accept-encoding", value = "gzip, deflate, br, zstd" },
  { name = "user-agent", value = "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0" },
}

local function bench_encode_first_request(b: Bench.B)
  for _ = 1, b.n do
    local _ = Hpack.encoder():encode(REQUEST)
  end
end

local function bench_decode_first_request(b: Bench.B)
  local block = Hpack.encoder():encode(REQUEST)
  b.bytes = #block
  b.reset()
  for _ = 1, b.n do
    local _ = assert(Hpack.decoder():decode(block))
  end
end
