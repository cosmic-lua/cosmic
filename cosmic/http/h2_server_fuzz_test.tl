--- Fuzz properties for the HTTP/2 server ([`cosmic.http.h2_server`]):
--- whatever frames a client sends, the connection ends, no handler or
--- server step raises, and a handler reads its body to an end or a
--- failure. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Clock = require("cosmic.clock")
local Fuzz = require("cosmic.fuzz")
local H2 = require("cosmic.http.h2")
local Hpack = require("cosmic.http.hpack")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local h2_server = require("cosmic.http.h2_server")

local function frame(kind: integer, flags: integer, stream: integer, payload: string): string
  return H2.frame({ type = kind, flags = flags, stream = stream, payload = payload })
end

local BLOCK <const> = Hpack.encoder():encode({
  { name = ":method", value = "POST" }, { name = ":scheme", value = "https" },
  { name = ":authority", value = "example.test" }, { name = ":path", value = "/a?b=1" },
  { name = "content-length", value = "4" }, { name = "cookie", value = "a=1" }, { name = "cookie", value = "b=2" },
})

--- A client's side of a connection, each frame type once: SETTINGS, a
--- request's headers in two parts, its body padded, trailers, a second
--- stream, PING, PRIORITY, WINDOW_UPDATE, RST_STREAM and GOAWAY.
local CLIENT <const> = H2.PREFACE ..
  frame(H2.SETTINGS, 0, 0, string.pack(">I2I4I2I4", 0x4, 100, 0x1, 256)) ..
  frame(H2.HEADERS, 0, 1, BLOCK:sub(1, 10)) ..
  frame(H2.CONTINUATION, H2.END_HEADERS, 1, BLOCK:sub(11)) ..
  frame(H2.DATA, H2.PADDED, 1, "\x02body\0\0") ..
  frame(H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, "\x40\x01t\x01v") ..
  frame(H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 3, "\x82\x87\x84\x41\x01a") ..
  frame(H2.PING, 0, 0, "12345678") ..
  frame(H2.PRIORITY, 0, 3, "\0\0\0\1\16") ..
  frame(H2.WINDOW_UPDATE, 0, 1, string.pack(">I4", 1000)) ..
  frame(H2.RST_STREAM, 0, 3, string.pack(">I4", 8)) ..
  frame(H2.GOAWAY, 0, 0, string.pack(">I4I4", 0, 0) .. "bye")

--- A server over a client that sends changed frames: whatever comes,
--- the connection ends, nothing raises, and each body read ends.
local function fuzz_a_server_takes_any_client(): Fuzz.Target
  return Fuzz.target({
    name = "a server under a changed client",
    requires = { "handled", "not handled" },
    gen = function(src: Fuzz.Source): string
      if src:int(0, 7) == 0 then return H2.PREFACE .. Fuzz.bytes(src, 300) end
      return Fuzz.mutate(src, CLIENT, 6)
    end,
    check = function(input: string): boolean, string
      local troubles: mut {string} = {}
      local handled, ended = 0, false
      Poll.run(function()
        h2_server.serve(Stream.from_string(input, 11), Stream.collect(), "", {
          handle = function(call: h2_server.Call): h2_server.Reply?
            handled = handled + 1
            call.body:limit(1024)
            local _, _ = Stream.read_all(call.body)
            return { status = 200, headers = { ["X-Path"] = call.head.path }, body = "ok" }
          end,
          report = function(trouble: string) troubles[#troubles + 1] = trouble end,
          date = function(): string return "Mon, 21 Dec 2026 00:00:00 GMT" end,
          idle = function(_: boolean) end,
          started = function(_: function()) end,
          max_streams = 4, head_bytes = 4096, max_headers = 20, line_bytes = 1024,
          timeout_ns = Clock.seconds(1), idle_ns = Clock.seconds(1), body_ns = Clock.seconds(1),
        })
        ended = true
      end)
      Fuzz.label(if handled > 0 then "handled" else "not handled" end)
      if not ended then return false, "the connection did not end" end
      if #troubles > 0 then return false, "reported: " .. table.concat(troubles, "\n") end
      return true, ""
    end,
  })
end
