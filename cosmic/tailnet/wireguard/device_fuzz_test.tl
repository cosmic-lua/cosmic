--- Fuzz properties for a [`cosmic.tailnet.wireguard`] device: against one
--- who holds the wire between two devices, and against a peer who holds
--- the session's keys. Neither makes it raise or deliver what it must not;
--- the first can not draw a device's datagrams to itself with what it made
--- up, and once it stops, packets pass again.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Key = require("cosmic.key")
local Packet = require("cosmic.netstack.packet")
local Number = require("cosmic.number")
local Wireguard = require("cosmic.tailnet.wireguard")
local Noise = require("cosmic.tailnet.wireguard.noise")
local Replay = require("cosmic.tailnet.wireguard.replay")
local Test = require("cosmic.test")

Test.policy{ cpu_features = true }

local SECOND <const> = 1000000000
local UDP <const> = 17
local A <const> = "\100\64\0\1"
local B <const> = "\100\64\0\2"
local A_KEY <const> = assert(Key.secret("x25519", string.rep("a", 32)))
local B_KEY <const> = assert(Key.secret("x25519", string.rep("b", 32)))
--- 2^64 - 2^13 - 1, as an unsigned 64-bit integer.
local REJECT <const> = -(1 << 13) - 1
local ZERO_PSK <const> = string.rep("\0", 32)

--- A datagram that a device sent, and which one did.
local record Sent
  from_a: boolean
  data: string
end

--- Two devices, each the other's peer, and all that passed.
local record Wire
  a: Wireguard.Device
  b: Wireguard.Device
  --- The time, moved by hand.
  mut now: integer
  --- What was sent and has not arrived, in order.
  flight: mut {Sent}
  --- All that was ever sent.
  sent: mut {Sent}
  --- The packets given to each device to send, and how often each arrived.
  given: mut {string: integer}
  --- What is wrong with a delivery or a datagram sent, "" where nothing is.
  mut wrong: string
end

local function wire(hybrid: boolean, under_load: integer): Wire
  local held: mut {Wire} = {}
  local function device(from_a: boolean): Wireguard.Device
    local peer = if from_a then B_KEY else A_KEY end
    return Wireguard.new({
      secret = if from_a then A_KEY else B_KEY end, seed = if from_a then 1 else 2 end, under_load = under_load,
      clock = function(): integer
        return if held[1] ~= nil then held[1].now else 1000 * SECOND end
      end,
      wall_clock = function(): integer
        return 1700000000 * SECOND + (if held[1] ~= nil then held[1].now else 0 end)
      end,
      send = function(data: string, public: string?, endpoint: string?)
        local one: Sent = { from_a = from_a, data = data }
        local w = held[1]!
        w.flight[#w.flight + 1] = one
        w.sent[#w.sent + 1] = one
        -- A cookie reply, which names no peer, goes back where its cause came from.
        if endpoint == "evil" and public ~= nil then w.wrong = "sent to who made a datagram up" end
      end,
      deliver = function(packet: string, public: string)
        local w = held[1]!
        local times = w.given[packet]
        if public ~= peer.public.bytes then w.wrong = "delivered as another peer's" end
        if times == nil then w.wrong = "delivered what was not sent" end
        if times ~= nil and times > 0 then w.wrong = "delivered twice" end
        w.given[packet] = (times or 0) + 1
      end,
    })
  end
  local w: Wire = {
    a = device(true), b = device(false), now = 1000 * SECOND, flight = {}, sent = {}, given = {}, wrong = "",
  }
  held[1] = w
  assert(w.a:set_peer(B_KEY.public.bytes, { allowed_ips = { "100.64.0.2" }, endpoint = "b", hybrid = hybrid }))
  assert(w.b:set_peer(A_KEY.public.bytes, { allowed_ips = { "100.64.0.1" }, endpoint = "a", hybrid = hybrid }))
  return w
end

--- Gives the device a packet of its own to send, which `n` tells apart.
local function give(w: Wire, from_a: boolean, n: integer): string
  local text = "packet " .. tostring(n) .. string.rep(".", n % 40)
  local packet = if from_a then Packet.ip(A, B, UDP, text) else Packet.ip(B, A, UDP, text) end
  w.given[packet] = 0
  local _ = (if from_a then w.a else w.b end):send(packet)
  return packet
end

--- `data` arrives at the other device than `one` came from, from where that
--- one is, or where `made_up`, from "evil".
local function arrive(w: Wire, one: Sent, data: string, made_up: boolean)
  local from = if made_up then "evil" elseif one.from_a then "a" else "b" end
  if one.from_a then w.b:receive(data, from) else w.a:receive(data, from) end
end

--- Carries all that is on the wire, and what that has the devices send.
local function pump(w: Wire)
  while #w.flight > 0 do
    local one = table.remove(w.flight, 1)!
    arrive(w, one, one.data, false)
  end
end

--- Moves the clock, running each timer at its time; where `carry`, what
--- is sent arrives at once.
local function advance(w: Wire, by: integer, carry: boolean)
  local target = w.now + by
  if carry then pump(w) end
  while true do
    local at = target
    for _, d in ipairs({ w.a, w.b }) do
      local due = d:deadline()
      if due ~= nil and due < at then at = due end
    end
    w.now = math.max(w.now, at)
    w.a:tick()
    w.b:tick()
    if carry then pump(w) end
    if at >= target then return end
  end
end

--- What the one on the wire may do, each step a word and up to three numbers.
local STEPS <const> = {
  "a sends", "b sends", "pass", "pass", "pass", "pass all", "lose", "replay", "change", "cut", "reflect", "wait",
  "junk",
}

local function gen_steps(src: Fuzz.Source): string
  local fields = { tostring(src:int(0, 1)), tostring(Fuzz.pick(src, { 128, 1, 3 })), "a sends 0 0 0" }
  while Fuzz.more(src, #fields, 40) do
    fields[#fields + 1] = ("%s %d %d %d"):format(Fuzz.pick(src, STEPS), src:int(0, 200), src:int(0, 200),
      src:int(0, 255))
  end
  return Fuzz.pack(fields)
end

--- Takes the step `word` with its numbers.
local function step(w: Wire, word: string, n: integer, x: integer, y: integer, z: integer)
  if word == "a sends" or word == "b sends" then
    local _ = give(w, word == "a sends", n)
  elseif word == "pass all" then
    pump(w)
  elseif word == "wait" then
    advance(w, if y > 100 then x * SECOND else (x * SECOND) // 100 end, false)
  elseif word == "junk" then
    -- Zeros of a message's size and type.
    local size = ({ 148, 92, 64, 32, 1348, 1196 })[1 + x % 6]!
    arrive(w, { from_a = y % 2 == 0, data = "" }, string.char(z % 6) .. string.rep("\0", size - 1), true)
  elseif word == "pass" or word == "lose" then
    if #w.flight == 0 then return end
    local one = table.remove(w.flight, 1 + x % #w.flight)!
    if word == "pass" then arrive(w, one, one.data, false) end
  elseif #w.sent > 0 then
    -- The newest is the one most often picked: old sessions are past.
    local one = w.sent[#w.sent - math.min(x % 8, #w.sent - 1)]!
    local data, made_up = one.data, word == "cut"
    if word == "reflect" then
      arrive(w, { from_a = not one.from_a, data = data }, data, true)
      return
    elseif word == "change" then
      local at = 1 + (y * 7 + z) % #data
      -- No key covers a message's type, its indices or mac2: one changed there
      -- alone is as good as the one sent. All stand in the ends left out here.
      made_up = at > 16 and at <= #data - 16
      data = data:sub(1, at - 1) .. string.char(data:byte(at)! ~ (1 + z % 255)) .. data:sub(at + 1)
    elseif word == "cut" then
      data = data:sub(1, (y * 7 + z) % #data)
    end
    arrive(w, one, data, made_up)
  end
end

-- Whoever holds the wire may lose, replay, reorder, change, cut and
-- reflect datagrams and send its own: each packet that arrives is one that
-- was sent, once, what it made up draws no datagram to it, and when it
-- stops, packets pass again.
local function fuzz_a_hostile_wire(): Fuzz.Target
  return Fuzz.target({
    name = "wireguard hostile wire",
    gen = gen_steps,
    requires = { "arrived", "hybrid", "a cookie", "no arrival" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local w = wire(fields[1] == "1", math.tointeger(tonumber(fields[2]))!)
      for i = 3, #fields do
        local word, x, y, z = fields[i]!:match("^(.-) (%d+) (%d+) (%d+)$")
        step(w, word!, i, math.tointeger(tonumber(x))!, math.tointeger(tonumber(y))!, math.tointeger(tonumber(z))!)
        if w.wrong ~= "" then return false, ("step %d, %s: %s"):format(i - 2, word, w.wrong) end
      end
      local arrived = false
      for _, times in pairs(w.given) do
        if times > 0 then arrived = true end
      end
      Fuzz.label(if arrived then "arrived" else "no arrival" end)
      if fields[1] == "1" then Fuzz.label("hybrid") end
      for _, one in ipairs(w.sent) do
        if Noise.kind(one.data) == Noise.COOKIE_REPLY then Fuzz.label("a cookie") end
      end
      -- A packet under a session that the other device has dropped is lost,
      -- and the device that hears nothing for 15 seconds begins another, in
      -- a few tries under load: so not every round's packets arrive, but
      -- those of one after the first do.
      local again = false
      for round = 1, 3 do
        local there, back = give(w, true, 1000 + round), give(w, false, 2000 + round)
        advance(w, 40 * SECOND, true)
        if w.wrong ~= "" then return false, "after the steps: " .. w.wrong end
        if round > 1 and w.given[there] == 1 and w.given[back] == 1 then again = true end
      end
      if not again then return false, "the devices do not speak again" end
      return true, ""
    end,
  })
end

--- A counter: a small one, or one near an end of the unsigned range.
local function gen_counter(src: Fuzz.Source): integer
  local near = Fuzz.pick(src, { 0, 0, 8128, math.maxinteger - 40, math.mininteger, -8300, -100 })
  return Number.wrapping_add(near, src:int(0, 80))
end

-- The fields: whether the peer began the handshake, then its messages: a
-- counter and what it sealed.
local function gen_messages(src: Fuzz.Source): string
  local fields: mut {string} = { tostring(src:int(0, 1)) }
  while Fuzz.more(src, #fields, 12) do
    local source = Fuzz.pick(src, { B, B, B, A, string.rep("\253", 16) })
    local target = if #source == 4 then A else string.rep("\254", 16) end
    local packet = Packet.ip(source, target, UDP, Fuzz.bytes(src, 30))
    fields[#fields + 1] = string.pack("<i8", gen_counter(src)) .. Fuzz.mutate(src, packet, 2)
  end
  return Fuzz.pack(fields)
end

--- Another end than the device: a peer played by [`Noise`]'s own steps,
--- so that it may send what no device would.
local function fuzz_a_hostile_peer(): Fuzz.Target
  return Fuzz.target({
    name = "wireguard hostile peer",
    gen = gen_messages,
    requires = { "delivered", "dropped" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local out: mut {string} = {}
      local delivered: mut {string} = {}
      local device = Wireguard.new({
        secret = A_KEY, seed = 1, clock = function(): integer return 1000 * SECOND end,
        send = function(data: string, _public: string?, _endpoint: string?) out[#out + 1] = data end,
        deliver = function(packet: string, _public: string) delivered[#delivered + 1] = packet end,
      })
      assert(device:set_peer(B_KEY.public.bytes, { allowed_ips = { "100.64.0.2" } }))
      local shared = assert(Noise.static_static(B_KEY, A_KEY.public.bytes))
      local ephemeral = assert(Key.secret("x25519", string.rep("e", 32)))
      local key, index = "", 0
      if fields[1] == "0" then
        assert(device:send(Packet.ip(A, B, UDP, "hello")))
        local initiation = out[1]!
        local state = assert(Noise.read_initiation(B_KEY, initiation))
        assert(Noise.finish_initiation(state, initiation, shared))
        local response = assert(Noise.response(state, { ephemeral = ephemeral, index = 7, psk = ZERO_PSK }))
        device:receive((Noise.add_macs(response, Noise.mac1_key(A_KEY.public.bytes))), "b")
        local _, sending = Noise.keys(state)
        key, index = sending, state.remote_index!
      else
        local initiation, state = Noise.initiation({
          static = B_KEY, remote_static = A_KEY.public.bytes, static_static = shared, ephemeral = ephemeral,
          index = 7, timestamp = Noise.tai64n(1700000000 * SECOND),
        })
        if initiation == nil then error(state) end
        device:receive((Noise.add_macs(initiation, Noise.mac1_key(A_KEY.public.bytes))), "b")
        assert(Noise.read_response(state, B_KEY, out[1]!, ZERO_PSK))
        local sending, _ = Noise.keys(state)
        key, index = sending, state.remote_index!
      end
      -- What must be delivered, in order: whole packets from the peer's
      -- address, under counters that a window over a set of them takes.
      local wanted: mut {string} = {}
      local had: mut {integer: boolean} = {}
      local newest = 0
      for i = 2, #fields do
        local counter: integer = string.unpack("<i8", fields[i]!)
        local plain = fields[i]!:sub(9)
        device:receive(Noise.transport(key, index, counter, plain), "b")
        local late = math.ult(counter, newest) and
          math.ult(Replay.WINDOW, Number.wrapping_sub(newest, counter))
        if math.ult(counter, REJECT) and had[counter] ~= true and not late then
          had[counter] = true
          if math.ult(newest, counter) then newest = counter end
          local source, _, length = Packet.addresses(plain)
          if source == B and length! <= #plain then wanted[#wanted + 1] = plain:sub(1, length) end
        end
      end
      if #delivered ~= #wanted then
        return false, ("%d packets delivered, not %d"):format(#delivered, #wanted)
      end
      for i, packet in ipairs(delivered) do
        if packet ~= wanted[i] then return false, ("packet %d is another"):format(i) end
      end
      Fuzz.label(if #delivered > 0 then "delivered" else "dropped" end)
      return true, ""
    end,
  })
end
