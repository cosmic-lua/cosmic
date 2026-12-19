--- Fuzz properties for [`cosmic.http.h2`] and [`cosmic.http.hpack`]: the
--- frame reader, the HPACK decoder and a client fed whatever a server
--- might send each take any bytes without raising, and what they read
--- is written back as bytes that read the same.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Clock = require("cosmic.clock")
local Fuzz = require("cosmic.fuzz")
local H2 = require("cosmic.http.h2")
local Hpack = require("cosmic.http.hpack")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")

local function frame(kind: integer, flags: integer, stream: integer, payload: string): string
  return H2.frame({ type = kind, flags = flags, stream = stream, payload = payload })
end

--- A server's side of a connection, each frame type once: SETTINGS, the
--- response's headers in two parts, data, trailers, PING, WINDOW_UPDATE,
--- RST_STREAM and GOAWAY.
local SERVER <const> = frame(H2.SETTINGS, 0, 0, string.pack(">I2I4I2I4", 0x4, 100, 0x1, 256)) ..
  frame(H2.HEADERS, 0, 1, "\x88\x40\x03x-a") ..
  frame(H2.CONTINUATION, H2.END_HEADERS, 1, "\x01b") ..
  frame(H2.DATA, H2.PADDED, 1, "\x02body\0\0") ..
  frame(H2.PING, 0, 0, "12345678") ..
  frame(H2.WINDOW_UPDATE, 0, 1, string.pack(">I4", 1000)) ..
  frame(H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, "\x40\x01t\x01v") ..
  frame(H2.RST_STREAM, 0, 1, string.pack(">I4", 8)) ..
  frame(H2.GOAWAY, 0, 0, string.pack(">I4I4", 1, 0) .. "bye")

--- A table size update and Appendix C fields, to mutate.
local BLOCK <const> = "\x3f\xe1\x01\x82\x86\x84\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff" ..
  "\x48\x03\x33\x30\x32\x58\x07private\x10\x08password\x06secret\xbe"

local function fuzz_frames_read_back(): Fuzz.Target
  return Fuzz.target({
    name = "frames of changed bytes",
    requires = { "a frame", "the end" },
    gen = function(src: Fuzz.Source): string
      if src:int(0, 7) == 0 then return Fuzz.bytes(src, 300) end
      return Fuzz.mutate(src, SERVER, 6)
    end,
    check = function(input: string): boolean, string
      local reader = H2.frames(Stream.from_string(input, 7))
      local frames: mut {H2.Frame} = {}
      local written: mut {string} = {}
      while true do
        local f, why = reader:next()
        if f == nil then
          if tostring(why) == "" then return false, "a failure with no reason" end
          break
        end
        if f == false then
          Fuzz.label("the end")
          break
        end
        Fuzz.label("a frame")
        frames[#frames + 1] = f
        written[#written + 1] = H2.frame(f)
      end
      -- The stream's reserved bit is dropped as it is read, so the frames,
      -- not the bytes, are the same.
      local again = H2.frames(Stream.from_string(table.concat(written)))
      for i, want in ipairs(frames) do
        local got, _ = again:next()
        if got == nil or got == false or got.type ~= want.type or got.flags ~= want.flags or
            got.stream ~= want.stream or got.payload ~= want.payload then
          return false, "frame " .. tostring(i) .. " does not read back"
        end
      end
      if again:next() ~= false then return false, "the frames written read back with more" end
      return true, ""
    end,
  })
end

local function fuzz_hpack_decode_is_total_and_reads_back(): Fuzz.Target
  return Fuzz.target({
    name = "decode a changed header block",
    requires = { "decoded" },
    gen = function(src: Fuzz.Source): string
      if src:int(0, 7) == 0 then return Fuzz.bytes(src, 100) end
      return Fuzz.mutate(src, BLOCK, 4)
    end,
    check = function(input: string): boolean, string
      local fields, why = Hpack.decoder():decode(input)
      if fields == nil then
        if why.code ~= Hpack.MALFORMED and why.code ~= Hpack.TOO_LARGE then
          return false, tostring(why)
        end
        return true, ""
      end
      Fuzz.label("decoded")
      local again, trouble = Hpack.decoder():decode(Hpack.encoder():encode(fields))
      if again == nil then
        return false, "what was written does not read back: " .. tostring(trouble)
      end
      if #again ~= #fields then return false, "a field was lost" end
      for i, f in ipairs(fields) do
        local g = again[i]!
        if g.name ~= f.name or g.value ~= f.value then
          return false, "field " .. tostring(i) .. " reads back changed"
        end
      end
      return true, ""
    end,
  })
end

--- A client whose server sends changed frames: whatever comes, the
--- request returns or fails, the client ends, and nothing raises.
local function fuzz_a_client_takes_any_server(): Fuzz.Target
  return Fuzz.target({
    name = "a client over a changed server",
    requires = { "answered", "refused" },
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, SERVER, 6)
    end,
    check = function(input: string): boolean, string
      local ended = false
      Poll.run(function()
        local client = H2.client(Stream.from_string(input, 13), Stream.collect())
        -- Asked before the reader task first runs, so the server's frames
        -- find stream 1 open.
        local response, _ = client:request({ method = "GET", path = "/", authority = "a",
          timeout_ns = Clock.seconds(5) })
        if response == nil then
          Fuzz.label("refused")
        else
          Fuzz.label("answered")
          local _, _ = Stream.read_all(response)
        end
        assert(client:close())
        ended = client:failure() ~= nil
      end)
      return ended, "the client did not end"
    end,
  })
end
