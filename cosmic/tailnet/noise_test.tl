--- [`cosmic.tailnet.noise`] against Go's `tailscale.com/control/controlbase`:
--- testdata/tailnet/control/vectors.json holds handshakes Go's client and
--- server made with fixed static and ephemeral keys, and the frames each
--- wrote after. Both sides here are held to those bytes. The rest checks
--- what a peer can send wrong, and reads and writes in tasks at once.
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Noise = require("cosmic.tailnet.noise")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local TailKey = require("cosmic.tailnet.key")
local Test = require("cosmic.test")

Test.policy{
  grants = { { path = "testdata/tailnet/control/vectors.json", letters = "r" } },
  loopback = { "127.0.0.1" },
}

local record Record
  dir: string
  plaintext?: string
  rule?: string
  length?: integer
  wire?: string
  wire_length?: integer
  wire_sha256?: string
end

local record NoiseVector
  version: integer
  machine_private: string
  control_private: string
  client_ephemeral: string
  server_ephemeral: string
  initiation: string
  response: string
  handshake_hash: string
  records: {Record}
end

local record Vectors
  noise: {NoiseVector}
end

local VECTORS <const> = Shape.record_of("Vectors")

local function vectors(): Vectors
  return (assert(Shape.decode_into(assert(Fs.read("testdata/tailnet/control/vectors.json")), VECTORS.spec)))
end

local function unhex(text: string): string
  return (assert(Codec.unhex(text)))
end

--- Raises unless a call failed (`got` nil) with words that hold `words`.
local function refused(got: any, why: any, words: string, plain?: integer, exact?: boolean)
  assert(got == nil, "the call did not fail")
  assert(tostring(why):find(words, plain, exact) ~= nil, tostring(why))
end

local function plaintext(r: Record): string
  local text = r.plaintext
  if text ~= nil then return unhex(text) end
  local out: mut {string} = {}
  local step = if r.rule == "i*7" then 7 else 1 end
  for i = 0, r.length! - 1 do
    out[#out + 1] = string.char((i * step) % 256)
  end
  return table.concat(out)
end

--- Raises unless `wire` is the record's bytes.
local function same_wire(wire: string, r: Record, where: string)
  if r.wire ~= nil then
    assert(Codec.hex(wire) == r.wire, where)
  else
    assert(#wire == r.wire_length, where .. ": " .. tostring(#wire) .. " bytes")
    assert(Hash.hex_sha256(wire) == r.wire_sha256, where)
  end
end

--- The wire bytes of every record that goes `dir`, in order, sealed
--- again here from the vector's keys: each direction counts its own
--- frames, so the other's records do not enter. The other side's test
--- holds these same bytes to Go's.
local function wires(v: NoiseVector, dir: string): string
  local control = assert(TailKey.parse_private(v.control_private))
  local machine = assert(TailKey.parse_private(v.machine_private))
  local init = Noise.initiate(machine, control.public, v.version,
    { ephemeral = assert(Key.secret("x25519", unhex(v.client_ephemeral))) })
  local to_client = Stream.collect()
  local server = assert(Noise.accept(init.message, Stream.from_string(""), to_client, control,
    { ephemeral = assert(Key.secret("x25519", unhex(v.server_ephemeral))) }))
  local to_server = Stream.collect()
  local client = assert(Noise.finish(init, Stream.from_string(to_client:result()), to_server))
  local side = if dir == "c2s" then client else server end
  local sink = if dir == "c2s" then to_server else to_client end
  local from = #sink:result()
  for _, r in ipairs(v.records) do
    if r.dir == dir then assert(side:write(plaintext(r))) end
  end
  return sink:result():sub(from + 1)
end

local function test_client_matches_go()
  for n, v in ipairs(vectors().noise) do
    local where = "vector " .. tostring(n)
    local machine = assert(TailKey.parse_private(v.machine_private))
    local control = assert(TailKey.parse_private(v.control_private))
    local init = Noise.initiate(machine, control.public, v.version,
      { ephemeral = assert(Key.secret("x25519", unhex(v.client_ephemeral))) })
    assert(Codec.hex(init.message) == v.initiation, where .. ": initiation")
    local sink = Stream.collect()
    local source = Stream.from_string(unhex(v.response) .. wires(v, "s2c"))
    local conn = assert(Noise.finish(init, source, sink))
    assert(Codec.hex(conn.handshake_hash) == v.handshake_hash, where .. ": handshake hash")
    assert(conn.version == v.version and conn.peer.bytes == control.public.bytes)
    local sent = 0
    for i, r in ipairs(v.records) do
      local pt = plaintext(r)
      if r.dir == "c2s" then
        assert(conn:write(pt))
        local all = sink:result()
        same_wire(all:sub(sent + 1), r, where .. " record " .. tostring(i))
        sent = #all
      else
        assert(assert(Stream.read_exact(conn, #pt)) == pt, where .. " record " .. tostring(i))
      end
    end
    assert(conn:read() == false)
  end
end

local function test_server_matches_go()
  for n, v in ipairs(vectors().noise) do
    local where = "vector " .. tostring(n)
    local control = assert(TailKey.parse_private(v.control_private))
    local machine = assert(TailKey.parse_private(v.machine_private))
    local sink = Stream.collect()
    local conn = assert(Noise.accept(unhex(v.initiation), Stream.from_string(wires(v, "c2s")), sink, control,
      { ephemeral = assert(Key.secret("x25519", unhex(v.server_ephemeral))) }))
    assert(Codec.hex(sink:result()) == v.response, where .. ": response")
    assert(Codec.hex(conn.handshake_hash) == v.handshake_hash, where .. ": handshake hash")
    assert(conn.peer.bytes == machine.public.bytes and conn.version == v.version)
    local sent = #sink:result()
    for i, r in ipairs(v.records) do
      local pt = plaintext(r)
      if r.dir == "s2c" then
        assert(conn:write(pt))
        local all = sink:result()
        same_wire(all:sub(sent + 1), r, where .. " record " .. tostring(i))
        sent = #all
      else
        assert(assert(Stream.read_exact(conn, #pt)) == pt, where .. " record " .. tostring(i))
      end
    end
  end
end

--- A client whose reads after the handshake's 51-byte response are what
--- `after` returns; it is given the server and what the server sent.
local function client_reading(after: function(server: Noise.Conn, sent: Stream.Collector): string): Noise.Conn
  local machine, control = TailKey.generate(), TailKey.generate()
  local init = Noise.initiate(machine, control.public, 130)
  local to_client = Stream.collect()
  local server = assert(Noise.accept(init.message, Stream.from_string(""), to_client, control))
  local response = to_client:result()
  return assert(Noise.finish(init, Stream.from_string(response .. after(server, to_client)), Stream.collect()))
end

local function test_a_tampered_frame_ends_reading()
  local machine, control = TailKey.generate(), TailKey.generate()
  local init = Noise.initiate(machine, control.public, 130)
  local to_client = Stream.collect()
  local server = assert(Noise.accept(init.message, Stream.from_string(""), to_client, control))
  assert(server:write("first"))
  assert(server:write("second"))
  local all = to_client:result()
  -- Flip a byte of the first frame's ciphertext, which starts after the
  -- 51-byte response and its own 3-byte header.
  local at = 51 + 3 + 2
  local bad = all:sub(1, at - 1) .. string.char(all:byte(at)! ~ 1) .. all:sub(at + 1)
  local client = assert(Noise.finish(init, Stream.from_string(bad), Stream.collect()))
  local got, why = client:read()
  refused(got, why, "does not open")
  local again, why2 = client:read()
  assert(again == nil and tostring(why2) == tostring(why), "a failed frame stays failed")
end

local function test_a_frame_of_another_type_or_too_long_is_refused()
  local client = client_reading(function(_: Noise.Conn, _: Stream.Collector): string
    return "\x02\x00\x05hello"
  end)
  local got, why = client:read()
  refused(got, why, "type 2")
  local long = client_reading(function(_: Noise.Conn, _: Stream.Collector): string
    return "\x04\x10\x00" .. string.rep("x", 4096)
  end)
  local got2, why2 = long:read()
  refused(got2, why2, "exceeds the maximum")
end

local function test_the_end_of_the_stream()
  -- Cut inside a frame: a failure. Cut between frames: the end, each time.
  local cut = client_reading(function(server: Noise.Conn, sent: Stream.Collector): string
    assert(server:write("whole"))
    return sent:result():sub(52, -3)
  end)
  local got, why = cut:read()
  refused(got, why, "inside a frame")
  local ended = client_reading(function(server: Noise.Conn, sent: Stream.Collector): string
    assert(server:write("whole"))
    return sent:result():sub(52)
  end)
  assert(ended:read(2) == "wh")
  assert(ended:read() == "ole")
  assert(ended:read() == false)
  assert(ended:read() == false)
end

--- The step of a [`Scripted`] reader that times out.
local TIMEOUT <const> = "<timeout>"

--- A reader of `script`, in order: each string is one read's bytes, or
--- [`TIMEOUT`] for a read that times out; past its end, the end of the
--- stream.
local class Scripted is Stream.Reader
  script: {string}
  mut at: integer
  --- What is left of the step at `at`.
  mut left: string
  skip?: function(Scripted, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.left == "" then
      local step = self.script[self.at]
      if step == nil then return false end
      self.at = self.at + 1
      if step == TIMEOUT then return nil, Failure.timeout() end
      self.left = step
    end
    local n = max_bytes or #self.left
    local out = self.left:sub(1, n)
    self.left = self.left:sub(n + 1)
    return out
  end

  function close(self): (true) | (nil, Failure)
    local _ = self
    return true
  end
end

local function test_a_timeout_inside_a_frame_loses_no_bytes()
  -- The stream gives the frame's first 8 bytes, then times out, then the
  -- rest: the read after the timeout opens the whole frame.
  local machine, control = TailKey.generate(), TailKey.generate()
  local init = Noise.initiate(machine, control.public, 130)
  local to_client = Stream.collect()
  local server = assert(Noise.accept(init.message, Stream.from_string(""), to_client, control))
  local response = to_client:result()
  assert(server:write("hello, frame"))
  local frame = to_client:result():sub(#response + 1)
  local source: Scripted = { at = 1, left = "", skip = nil, script = {
    response, frame:sub(1, 2), TIMEOUT, frame:sub(3, 8), TIMEOUT, frame:sub(9),
  } }
  local client = assert(Noise.finish(init, source, Stream.collect()))
  local got, why = client:read()
  assert(got == nil and why.kind == "timeout", tostring(why))
  local got2, why2 = client:read()
  assert(got2 == nil and why2.kind == "timeout", tostring(why2))
  assert(client:read() == "hello, frame")
  assert(client:read() == false)
end

local function test_handshake_refusals()
  local machine, control, other = TailKey.generate(), TailKey.generate(), TailKey.generate()
  -- The server sends an error frame, as Go's does before it refuses.
  local init = Noise.initiate(machine, control.public, 130)
  local got, why = Noise.finish(init, Stream.from_string("\x03\x00\x05nope!"), Stream.collect())
  refused(got, why, "nope!", 1, true)
  -- A server holding another key: the response does not open.
  local init2 = Noise.initiate(machine, control.public, 130)
  local wrong = Stream.collect()
  local server, why2 = Noise.accept(init2.message, Stream.from_string(""), wrong, other)
  refused(server, why2, "does not open")
  -- An initiation of the wrong size, type or length: an error frame goes
  -- back, as Go's.
  local good = init2.message
  for want, bad in pairs({
      size = "short", type = good:sub(1, 2) .. "\2" .. good:sub(4), length = good:sub(1, 4) .. "\95" .. good:sub(6),
  }) do
    local back = Stream.collect()
    local conn, why3 = Noise.accept(bad, Stream.from_string(""), back, control)
    refused(conn, why3, want)
    assert(back:result():sub(1, 1) == "\x03")
  end
  local used = Noise.initiate(machine, control.public, 1)
  local _, _ = Noise.finish(used, Stream.from_string(""), Stream.collect())
  Test.raises(function()
    local _, _ = Noise.finish(used, Stream.from_string(""), Stream.collect())
  end, "initiation already finished")
end

--- Over loopback, each side reads in one task while two others write
--- large messages at once: no frame of one write lands inside another's,
--- and every byte arrives in order.
local function test_reads_and_writes_in_tasks_at_once()
  local machine, control = TailKey.generate(), TailKey.generate()
  local size = 300000
  local a = string.rep("a", size)
  local b = string.rep("b", size)
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(20) }))
    local server_task = Poll.spawn(function()
      local raw <close> = assert(listener:accept())
      local conn = assert(Noise.accept(assert(Stream.read_exact(raw, Noise.INITIATION_SIZE)), raw, raw, control))
      assert(conn.peer.bytes == machine.public.bytes)
      -- Echo everything back while the client still writes.
      while true do
        local chunk, why = conn:read()
        if chunk == nil then error(tostring(why)) end
        if chunk == false then break end
        assert(conn:write(chunk))
      end
      assert(conn:close())
    end)
    local raw = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(20) }))
    local conn = assert(Noise.client(raw, raw, machine, control.public, 130))
    local got: mut {string} = {}
    local reader = Poll.spawn(function()
      local have = 0
      while have < 2 * size do
        local chunk, why = conn:read()
        if chunk == nil then error(tostring(why)) end
        assert(chunk ~= false, "the echo ended early")
        got[#got + 1] = chunk
        have = have + #chunk
      end
    end)
    local wa = Poll.spawn(function() assert(conn:write(a)) end)
    local wb = Poll.spawn(function() assert(conn:write(b)) end)
    assert(wa:join(Clock.seconds(20)))
    assert(wb:join(Clock.seconds(20)))
    assert(reader:join(Clock.seconds(20)))
    local all = table.concat(got)
    assert(all == a .. b or all == b .. a, "the two writes interleaved")
    assert(conn:close())
    assert(server_task:join(Clock.seconds(20)))
  end)
end
