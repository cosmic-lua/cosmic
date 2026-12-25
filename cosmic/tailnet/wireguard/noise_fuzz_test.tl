--- A fuzz property for [`cosmic.tailnet.wireguard.noise`]: each kind of
--- message is taken only while the bytes its keys cover are the ones that
--- were sent, and one refused leaves the handshake as it was.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Key = require("cosmic.key")
local Noise = require("cosmic.tailnet.wireguard.noise")
local Test = require("cosmic.test")

Test.policy{ cpu_features = true }

local function secret(byte: string): Key.Secret
  return (assert(Key.secret("x25519", string.rep(byte, 32))))
end

local INITIATOR <const> = secret("i")
local RESPONDER <const> = secret("r")
local SHARED <const> = assert(Noise.static_static(INITIATOR, RESPONDER.public.bytes))
local KEM <const> = assert(Key.secret("ml-kem-768", string.rep("k", 64)))
local PSK <const> = string.rep("p", 32)
local TIMESTAMP <const> = Noise.tai64n(1700000000000000000)
local COOKIE <const> = string.rep("c", 16)
local COOKIE_KEY <const> = Noise.cookie_key(RESPONDER.public.bytes)
local TRANSPORT_KEY <const> = string.rep("t", 32)

--- One kind of message, by its label.
local record Kind
  --- The first byte its keys cover, and how many at its end they do not.
  first: integer
  uncovered: integer
  --- Whether its reader looks at its type; such a message has a mac1.
  typed: boolean
  --- Whether `message` is taken; where it is not, it must leave nothing
  --- behind that keeps `sent` from being taken after it.
  take: function(message: string, sent: string): boolean, boolean
  --- The message as its sender makes it.
  make: function(): string
end

local function initiate(hybrid: boolean): (string, Noise.Handshake)
  local message, state = Noise.initiation({
    static = INITIATOR, remote_static = RESPONDER.public.bytes, static_static = SHARED, ephemeral = secret("e"),
    index = 0x01020304, timestamp = TIMESTAMP, kem = if hybrid then KEM else nil end,
  })
  if message == nil then error(state) end
  return (Noise.add_macs(message, Noise.mac1_key(RESPONDER.public.bytes))), state
end

--- Whether the responder reads the initiation `message` to its end; with
--- the handshake it began, where it got that far.
local function read_initiation(message: string): (boolean, Noise.Handshake?)
  local state, _ = Noise.read_initiation(RESPONDER, message)
  if state == nil then return false, nil end
  local timestamp, _ = Noise.finish_initiation(state, message, SHARED)
  return timestamp == TIMESTAMP and state.remote_static == INITIATOR.public.bytes, state
end

local function initiation_kind(hybrid: boolean): Kind
  return {
    first = 9, uncovered = 32, typed = true,
    make = function(): string return (initiate(hybrid)) end,
    take = function(message: string, sent: string): boolean, boolean
      local taken, state = read_initiation(message)
      -- The second half of a reading that failed there may be tried again.
      if taken or state == nil or #message ~= #sent then return taken, (read_initiation(sent)) end
      return false, message:sub(9, -61) ~= sent:sub(9, -61) or Noise.finish_initiation(state, sent, SHARED) == TIMESTAMP
    end,
  }
end

local function response_kind(hybrid: boolean): Kind
  return {
    first = 13, uncovered = 32, typed = true,
    make = function(): string
      local _, state = read_initiation((initiate(hybrid)))
      local message, why = Noise.response(state!, { ephemeral = secret("f"), index = 0x05060708, psk = PSK })
      if message == nil then error(why) end
      return (Noise.add_macs(message, Noise.mac1_key(INITIATOR.public.bytes)))
    end,
    take = function(message: string, sent: string): boolean, boolean
      local _, state = initiate(hybrid)
      if Noise.read_response(state, INITIATOR, message, PSK) ~= nil then return true, true end
      return false, Noise.read_response(state, INITIATOR, sent, PSK) ~= nil
    end,
  }
end

local KINDS <const>: {string: Kind} = {
  initiation = initiation_kind(false),
  ["hybrid initiation"] = initiation_kind(true),
  response = response_kind(false),
  ["hybrid response"] = response_kind(true),
  cookie = {
    first = 9, uncovered = 0, typed = false,
    make = function(): string
      return Noise.cookie_reply((initiate(false)), 7, COOKIE_KEY, COOKIE, string.rep("n", 24))
    end,
    take = function(message: string, _sent: string): boolean, boolean
      local mac1 = (initiate(false)):sub(-32, -17)
      return Noise.open_cookie(message, COOKIE_KEY, mac1) == COOKIE, true
    end,
  },
  transport = {
    first = 9, uncovered = 0, typed = false,
    make = function(): string return Noise.transport(TRANSPORT_KEY, 7, 9, "a packet") end,
    take = function(message: string, _sent: string): boolean, boolean
      local plain, counter = Noise.open_transport(TRANSPORT_KEY, message)
      return plain == "a packet" and counter == 9, true
    end,
  },
}

local LABELS <const> = {
  "initiation", "hybrid initiation", "response", "hybrid response", "cookie", "transport",
}

-- The fields: the kind, the message sent, and what came of it. The
-- message is in the input, as a hybrid response is another at each making:
-- so the input kept is the one that shows a failure again, not its seed.
local function gen_message(src: Fuzz.Source): string
  local label = Fuzz.pick(src, LABELS)
  local sent = KINDS[label]!.make()
  return Fuzz.pack({ label, sent, Fuzz.mutate(src, sent, 3) })
end

local function fuzz_a_message_is_taken_only_as_sent(): Fuzz.Target
  return Fuzz.target({
    name = "wireguard message changed",
    gen = gen_message,
    requires = { "taken", "refused", table.unpack(LABELS) },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local label, sent, came = fields[1]!, fields[2]!, fields[3]!
      local kind = KINDS[label]!
      local whole = #came == #sent and
        came:sub(kind.first, -1 - kind.uncovered) == sent:sub(kind.first, -1 - kind.uncovered) and
        (not kind.typed or Noise.kind(came) == Noise.kind(sent))
      Fuzz.label(label)
      Fuzz.label(if whole then "taken" else "refused" end)
      if kind.typed then
        local to = if label:find("initiation", 1, true) ~= nil then RESPONDER else INITIATOR end
        local right = Noise.check_mac1(came, Noise.mac1_key(to.public.bytes))
        if right ~= (#came == #sent and came:sub(1, -17) == sent:sub(1, -17)) then
          return false, label .. ": mac1 is " .. (if right then "right for a changed one" else "refused" end)
        end
      end
      local taken, after = kind.take(came, sent)
      if taken ~= whole then
        return false, label .. (if taken then ": a changed one was taken" else ": refused" end)
      end
      return after, label .. ": the one sent is refused after a changed one"
    end,
  })
end
