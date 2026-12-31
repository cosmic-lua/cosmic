--- Fuzz properties for [`internal.cosmic.ninep`], whose readers take what another program sends: any bytes decode, or are
--- refused, without a raise; a message that decodes encodes again to the same bytes; any entries come back the
--- same. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local ninep = require("internal.cosmic.ninep")

--- The types of message, for a frame with a good head.
local TYPES <const> = { 7, 12, 13, 24, 25, 26, 27, 40, 41, 50, 51, 72, 73, 74, 75, 76, 77, 100, 101, 104, 105, 107, 108, 109, 110, 111, 116,
  117, 118, 119, 120, 121, 250 }

--- Returns bytes that are often a frame: a size and a type that hold, and any body.
local function gen(src: Fuzz.Source): string
  local body = Fuzz.bytes(src, 60)
  if src:int(0, 3) == 0 then return body end
  local kind = TYPES[src:int(1, #TYPES)]!
  return string.pack("<I4BI2", #body + 7, kind, src:int(0, 0xffff)) .. body
end

--- Returns `message` encoded again, or nil for a Tfsync, whose flag `datasync` is not kept, and for a
--- type that is not known.
local function again(message: ninep.Message): string?
  if message.type == ninep.Twalk then
    return ninep.walk(message.tag, message:int(1), message:int(2), message.names)
  end
  if message.type == ninep.Rwalk then return ninep.walked(message.tag, message.qids) end
  if message.type == ninep.Tfsync or message.type == 250 then return nil end
  return ninep.encode(message.type, message.tag, message.values)
end

local function fuzz_any_bytes_decode_to_a_message_that_encodes_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "ninep",
    gen = gen,
    check = function(input: string): boolean, string
      local message = ninep.decode(input)
      if message == nil then return true, "" end
      local encoded = again(message)
      if encoded ~= nil and encoded ~= input then
        return false, "a message encodes to other bytes"
      end
      return true, ""
    end,
  })
end

local function fuzz_any_entries_read_without_a_raise_and_come_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "ninep entries",
    gen = function(src: Fuzz.Source): string
      return Fuzz.bytes(src, 80)
    end,
    check = function(input: string): boolean, string
      local entries = ninep.entries(input)
      if entries == nil then return true, "" end
      local parts: mut {string} = {}
      for _, entry in ipairs(entries) do
        parts[#parts + 1] = ninep.entry(entry)
      end
      if table.concat(parts) ~= input then return false, "entries encode to other bytes" end
      return true, ""
    end,
  })
end
