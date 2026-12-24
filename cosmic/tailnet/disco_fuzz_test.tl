--- Fuzz properties for [`cosmic.tailnet.disco`]: a message written is
--- read back, one read is written back as the bytes it was read from, and
--- a sealed packet that was changed does not open.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Cipher = require("cosmic.cipher")
local Fuzz = require("cosmic.fuzz")
local Key = require("cosmic.key")
local Disco = require("cosmic.tailnet.disco")
local Test = require("cosmic.test")
local fuzz_fixture = require("internal.build.fuzz_fixture")

Test.policy{ cpu_features = true }

local MINE <const> = assert(Key.secret("x25519", string.rep("m", 32)))
local THEIRS <const> = assert(Key.secret("x25519", string.rep("t", 32)))
local SEALING <const> = assert(Cipher.box_key(MINE, THEIRS.public))
local OPENING <const> = assert(Cipher.box_key(THEIRS, MINE.public))
local NONCE <const> = string.rep("n", Cipher.extended_nonce_length)

--- The bytes inside a box: a type (one of the three read, mostly), a
--- version and a body about as long as the type wants.
local function gen_plain(src: Fuzz.Source): string
  local kind = src:int(1, 4)
  local version = if src:int(0, 7) == 0 then src:int(1, 255) else 0 end
  local body = ""
  if kind == 1 then
    body = fuzz_fixture.exactly(src, 12) .. (if src:int(0, 1) == 0 then "" else fuzz_fixture.exactly(src, 32) end) ..
      string.rep("\0", src:int(0, 40))
  elseif kind == 2 then
    body = fuzz_fixture.exactly(src, 12) .. (if src:int(0, 1) == 0 then fuzz_fixture.exactly(src, 18) else
      string.rep("\0", 10) .. "\xff\xff" .. fuzz_fixture.exactly(src, 6) end)
  else
    local parts: mut {string} = {}
    while Fuzz.more(src, #parts, 4) do
      parts[#parts + 1] = fuzz_fixture.exactly(src, 18)
    end
    body = table.concat(parts)
  end
  return Fuzz.mutate(src, string.char(kind, version) .. body, 2)
end

--- What differs between two messages, "" where nothing does.
local function difference(a: Disco.Message, b: Disco.Message): string
  if a.kind ~= b.kind then return "kind" end
  if a.tx_id ~= b.tx_id then return "tx_id" end
  if a.node_key ~= b.node_key then return "node_key" end
  if a.padding ~= b.padding then return "padding" end
  if a.source ~= b.source then return "source" end
  if table.concat(a.endpoints or {}, " ") ~= table.concat(b.endpoints or {}, " ") then
    return "endpoints"
  end
  return ""
end

-- Any bytes read raise nothing. A message read, written and read again is
-- the same message, through a box and out of it, and where nothing was
-- ignored (a later version, bytes past the fields) its bytes are the ones
-- it was read from.
local function fuzz_a_message_read_is_written_back(): Fuzz.Target
  return Fuzz.target({
    name = "disco message round trip",
    gen = gen_plain,
    requires = { "ping", "pong", "call_me_maybe", "refused" },
    check = function(input: string): boolean, string
      local message, why = Disco.decode(input)
      if message == nil then
        Fuzz.label("refused")
        return tostring(why) ~= "", "a refusal with no reason"
      end
      Fuzz.label(message.kind)
      local written = Disco.encode(message)
      local again, unread = Disco.open(OPENING, Disco.seal(SEALING, MINE.public.bytes, message, NONCE))
      if again == nil then return false, "does not open: " .. tostring(unread) end
      local differs = difference(message, again)
      if differs ~= "" then return false, "read back with another " .. differs end
      local whole = message.kind == "ping" or (message.kind == "pong" and #input == 32) or
        (message.kind == "call_me_maybe" and (#input - 2) % 18 == 0)
      -- A ping's padding need not be zeros on the wire: only its size is kept.
      local zeros = message.kind ~= "ping" or input:sub(#input - message.padding! + 1):find("[^\0]") == nil
      if input:byte(2) == 0 and whole and zeros and written ~= input then
        return false, "written as other bytes than it was read from"
      end
      return true, ""
    end,
  })
end

local function gen_packet(src: Fuzz.Source): string
  local message: Disco.Message = { kind = "ping", tx_id = fuzz_fixture.exactly(src, 12), node_key = string.rep("k", 32) }
  return Fuzz.mutate(src, Disco.seal(SEALING, MINE.public.bytes, message, NONCE), 4)
end

-- A changed packet raises nothing and does not open: the box covers the
-- message, and its key and nonce stand in the header.
local function fuzz_a_changed_packet_does_not_open(): Fuzz.Target
  return Fuzz.target({
    name = "disco packet changed",
    gen = gen_packet,
    requires = { "opened", "refused" },
    check = function(input: string): boolean, string
      if not Disco.looks_like(input) then
        Fuzz.label("refused")
        return Disco.open(OPENING, input) == nil, "opened, but does not look like a disco message"
      end
      local key, _ = Cipher.box_key(THEIRS, assert(Key.public("x25519", Disco.sender(input))))
      local message = if key ~= nil then Disco.open(key, input) else nil end
      if message == nil then
        Fuzz.label("refused")
        return true, ""
      end
      Fuzz.label("opened")
      -- X25519 reads past the top bit of a public key, so the packet that
      -- differs there alone opens, in Go too: no peer has such a key.
      local at = Disco.HEADER_BYTES
      local told = input:sub(1, at - 1) .. string.char(input:byte(at)! & 0x7f) .. input:sub(at + 1)
      return told == Disco.seal(SEALING, MINE.public.bytes, message, NONCE), "a changed packet opened"
    end,
  })
end
