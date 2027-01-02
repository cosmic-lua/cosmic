--- What the compress library does where the checked core's instruments
--- reach it: a refused allocation in the middle of a decode leaves its stream
--- finished. Another core has neither instrument, so this module requires
--- `checked`.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local testing = require("internal.cosmic.testing")
local Test = require("cosmic.test")

Test.policy{ cpu_features = true, requires = { "checked" } }

local function gzip_decoder(): Compress.Stream return (assert(Compress.decoder("gzip"))) end

local function test_a_raise_inside_update_leaves_the_stream_finished()
  local input = string.rep("the quick brown fox ", 5000)
  local enc = assert(Compress.encoder("gzip"))
  local packed = assert(enc:update(input)) .. assert(enc:finish())
  local function feed(dec: Compress.Stream)
    local _, _ = dec:update(packed, 1 << 20)
  end
  -- Lua reads a function at its first call, and a refusal there is before the call.
  feed(gzip_decoder())
  local raised = 0
  for after = 0, 100000 do
    local dec = gzip_decoder()
    testing.fail_allocations(after)
    local ok, _ = pcall(feed, dec)
    local refused = testing.allow_allocations()
    if refused == 0 then
      assert(ok)
      break
    end
    if not ok then
      raised = raised + 1
      local again, why = pcall(function() local _, _ = dec:update("") end)
      assert(not again and tostring(why):find("finished", 1, true) ~= nil, tostring(why))
    end
  end
  assert(raised > 0)
end

--- An xz or bzip2 decoder draws its codec's memory from the core's heap,
--- as the zstd codec does: a live decoder holds its codec's window there (8 MiB
--- for xz's default preset, over 2 MiB for bzip2's -9), a refusal there is
--- the decode's own "out of memory", and none of it is left live once the
--- stream is collected.
local function test_xz_and_bzip2_decoders_refuse_and_free_on_the_core_heap()
  local plain = string.rep("the quick brown fox ", 2000)
  -- What `xz -c` and `bzip2 -c` write for it.
  local vectors: {Compress.Format: string} = {
    xz = "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Jw/AFtdADoaCM52x+Xp1gc0w9EOv85V4aq94R0LP9sEl1BXJnTDp6IQ9/uWYgW6mhp4Iyve" ..
      "aHDnlw6KDh9KL8MAu5gmHCl5ZtAHwiAIPt2HflKcwPga1PVhSjhyqcnrAAAAACj+Cq35/cIGAAF3wLgCAABksyXnscRn+wIAAAAABFla",
    bz2 = "QlpoOTFBWSZTWXyiC7cAQmeRgEAAG2m2wDAAu1CmAAmgmqoAAApVRgAabBKrcJVaBKrASqzCg4qkHFUgxqkHlUg9CVXISqwEqsBK" ..
      "rwIGtUg8qkGFUg+qkH1VIPxdyRThQkHyiC7c",
  }
  for format, text in pairs(vectors) do
    local packed = assert(Codec.unbase64(text))
    collectgarbage()
    local bytes_before, _ = testing.c_heap()
    do
      local live <close> = assert(Compress.decoder(format))
      assert(live:update(packed:sub(1, #packed // 2), 16))
      local bytes_live, _ = testing.c_heap()
      assert(bytes_live - bytes_before > (1 << 20), format .. ": the codec's window is not on the core heap")
    end
    local said = 0
    local why = ""
    -- Made before any refusal, so only the decode meets one.
    local function attempt(): string?
      local value, failure = Compress.decode(format, packed)
      if value == nil then why = assert(failure).message end
      return value
    end
    -- Reads the functions, so each refusal below is of the decode.
    assert(attempt() == plain, format)
    for after = 0, 100000 do
      why = ""
      -- Once: a walk refuses every allocation after the first too, so the
      -- message that reports the codec's refusal could not be built.
      testing.fail_allocations(after, true)
      local ok, out = pcall(attempt)
      local refused = testing.allow_allocations()
      if refused == 0 then
        assert(ok and out == plain, format)
        break
      end
      if ok and out == nil and why:find("out of memory", 1, true) ~= nil then said = said + 1 end
    end
    assert(said > 0, format .. ": no refusal reached the codec")
    collectgarbage()
    collectgarbage()
    local bytes_after, _ = testing.c_heap()
    assert(bytes_after <= bytes_before, format .. ": the core heap grew")
  end
end
