--- Fuzz properties for [`internal.cosmic.derp_wire`]'s frame codec, which
--- reads what a server sends: frames written are read back whole
--- however the bytes are split, and any bytes are frames, the end, or a
--- failure, each frame a message or passed over, never a raise.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local DerpWire = require("internal.cosmic.derp_wire")
local Fuzz = require("cosmic.fuzz")
local Stream = require("cosmic.stream")

local TYPES <const> = {
  DerpWire.SERVER_KEY, DerpWire.SERVER_INFO, DerpWire.RECV_PACKET, DerpWire.KEEP_ALIVE, DerpWire.PEER_GONE, DerpWire.PEER_PRESENT, DerpWire.PING,
  DerpWire.PONG, DerpWire.HEALTH, DerpWire.RESTARTING, 0x00, 0x7f, 0xff,
}

local BOX_KEY <const> = string.rep("k", 32)

--- Frames as packed fields: the chunk size to read in, then a type byte
--- and a payload for each frame.
local function gen_frames(src: Fuzz.Source): string
  local fields: mut {string} = { tostring(src:int(1, 64)) }
  while Fuzz.more(src, (#fields - 1) // 2, 8) do
    fields[#fields + 1] = string.char(Fuzz.pick(src, TYPES))
    local payload = Fuzz.bytes(src, 80)
    if src:int(0, 2) == 0 then payload = string.rep("\0", src:int(32, 60)) .. payload end
    fields[#fields + 1] = payload
  end
  return Fuzz.pack(fields)
end

-- Frames written are read back, each whole, in order, at any split.
local function fuzz_frames_read_back(): Fuzz.Target
  return Fuzz.target({
    name = "derp frames round trip",
    gen = gen_frames,
    requires = { "frames", "none" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local chunk = math.tointeger(tonumber(fields[1]))!
      local parts: mut {string} = {}
      for i = 2, #fields - 1, 2 do
        local framed = DerpWire.frame(fields[i]!:byte()!, fields[i + 1]!)
        parts[#parts + 1] = framed
      end
      local frames = DerpWire.frames(Stream.from_string(table.concat(parts), chunk))
      for i = 2, #fields - 1, 2 do
        local frame, why = frames:next()
        if not (frame is DerpWire.Frame) then
          return false, "frame " .. tostring(i // 2) .. ": " .. tostring(why)
        end
        if frame.type ~= fields[i]!:byte() or frame.payload ~= fields[i + 1] then
          return false, "frame " .. tostring(i // 2) .. " read back differently"
        end
      end
      local last, why = frames:next()
      if last ~= false then return false, "no end after the frames: " .. tostring(why) end
      Fuzz.label(if #fields > 1 then "frames" else "none" end)
      return true, ""
    end,
  })
end

local function gen_bytes(src: Fuzz.Source): string
  local framed = Fuzz.unpack(gen_frames(src))
  local parts: mut {string} = {}
  for i = 2, #framed - 1, 2 do
    local one = DerpWire.frame(framed[i]!:byte()!, framed[i + 1]!)
    parts[#parts + 1] = one
  end
  return Fuzz.pack({ framed[1]!, Fuzz.mutate(src, table.concat(parts), src:int(0, 6)) })
end

--- Reads every frame of `text`, split into chunks of `chunk` bytes, and
--- decodes each, labeling what each came to.
local function walk(text: string, chunk: integer): boolean
  local frames = DerpWire.frames(Stream.from_string(text, chunk))
  while true do
    local frame, _ = frames:next()
    if frame == false then return true end
    if frame == nil then
      Fuzz.label("failed")
      return true
    end
    local message, _ = DerpWire.decode(frame, BOX_KEY)
    Fuzz.label(if message is DerpWire.Received then "message" else "passed over" end)
  end
end

-- Any bytes read as frames and decoded raise nothing: each frame is a
-- message or passed over, and the reading ends or fails.
local function fuzz_any_bytes_decode_without_raising(): Fuzz.Target
  return Fuzz.target({
    name = "derp decode total",
    gen = gen_bytes,
    requires = { "message", "passed over", "failed" },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local ok, why = pcall(walk, fields[2]!, math.tointeger(tonumber(fields[1]))!)
      if not ok then return false, "raised: " .. tostring(why) end
      return true, ""
    end,
  })
end
