--- Fuzz properties for [`internal.cosmic.ninep`], whose readers take what another program sends: any bytes decode, or are
--- refused, without a raise; a message that decodes encodes again to the same bytes; any entries and stats come
--- back the same. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local ninep = require("internal.cosmic.ninep")

--- The types of message, for a frame with a good head.
local TYPES <const> = { 7, 12, 13, 14, 15, 16, 17, 22, 23, 24, 25, 26, 27, 40, 41, 50, 51, 72, 73, 74, 75, 76, 77, 100, 101, 104, 105, 107, 108, 109, 110, 111, 116,
  117, 118, 119, 120, 121, 112, 113, 114, 115, 122, 123, 124, 125, 126, 127, 250 }

--- Returns bytes that are often a frame: a size and a type that hold, and any body.
local function gen(src: Fuzz.Source): string
  local body = Fuzz.bytes(src, 60)
  if src:int(0, 3) == 0 then return body end
  local kind = TYPES[src:int(1, #TYPES)]!
  return string.pack("<I4BI2", #body + 7, kind, src:int(0, 0xffff)) .. body
end

--- Returns `message` encoded again, or nil for a Tfsync, whose flag `datasync` is not kept, and for a
--- type that is not known.
local function again(message: ninep.Message, plain: boolean): string?
  if message.type == ninep.Twalk then
    return ninep.walk(message.tag, message:int(1), message:int(2), message.names)
  end
  if message.type == ninep.Rwalk then return ninep.walked(message.tag, message.qids) end
  local known, _ = pcall(ninep.encode, message.type, message.tag, message.values, plain)
  if message.type == ninep.Tfsync or known ~= true then return nil end
  return ninep.encode(message.type, message.tag, message.values, plain)
end

local function fuzz_any_bytes_decode_to_a_message_that_encodes_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "ninep",
    gen = gen,
    check = function(input: string): boolean, string
      for _, plain in ipairs({ false, true }) do
        local message = ninep.decode(input, plain)
        local encoded = if message ~= nil then again(message, plain) else nil end
        if encoded ~= nil and encoded ~= input then
          return false, "a message encodes to other bytes"
        end
        -- The same message comes out of two pieces.
        if encoded ~= nil then
          local frames = ninep.frames()
          frames:feed(input:sub(1, #input // 2))
          frames:feed(input:sub(#input // 2 + 1))
          local pieces = frames:next(#input, plain)
          if pieces == nil or pieces == false or again(pieces, plain) ~= input then
            return false, "a message in two pieces is another one"
          end
        end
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

local function fuzz_any_stats_read_without_a_raise_and_come_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "ninep stats",
    gen = function(src: Fuzz.Source): string
      local body = Fuzz.bytes(src, 80)
      return if src:int(0, 3) == 0 then body else string.pack("<s2", body) end
    end,
    check = function(input: string): boolean, string
      local stats = ninep.stats(input)
      if stats == nil then return true, "" end
      local parts: mut {string} = {}
      for _, stat in ipairs(stats) do
        parts[#parts + 1] = ninep.stat(stat)
      end
      if table.concat(parts) ~= input then return false, "stats encode to other bytes" end
      return true, ""
    end,
  })
end
