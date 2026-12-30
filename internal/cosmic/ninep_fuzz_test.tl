--- Fuzz properties for [`internal.cosmic.ninep`], whose readers take what another program sends: any bytes decode, or are
--- refused, without a raise; a message that decodes encodes again to the same bytes; any entries and attach names come
--- back the same. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local ninep = require("internal.cosmic.ninep")

--- The types of message, for a frame with a good head.
local TYPES <const> = { 7, 8, 9, 12, 13, 14, 15, 16, 18, 20, 22, 24, 26, 30, 32, 40, 41, 50, 52, 53, 54, 55, 70, 72, 74,
  76, 100, 101, 102, 104, 108, 110, 111, 116, 117, 118, 119, 120, 122, 250 }

--- Returns bytes that are often a frame: a size and a type that hold, and any body.
local function gen(src: Fuzz.Source): string
  local body = Fuzz.bytes(src, 60)
  if src:int(0, 3) == 0 then return body end
  local kind = TYPES[src:int(1, #TYPES)]!
  return string.pack("<I4BI2", #body + 7, kind, src:int(0, 0xffff)) .. body
end

--- Returns `message` encoded again, or nil for a Tfsync, whose flag `datasync` is not kept.
local function again(message: ninep.Message): string?
  if message.type == ninep.Twalk then
    return ninep.walk(message.tag, message:int(1), message:int(2), message.names)
  end
  if message.type == ninep.Rwalk then return ninep.walked(message.tag, message.qids) end
  if message.type == ninep.Tfsync then return nil end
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

local function fuzz_any_attach_name_comes_back_the_same(): Fuzz.Target
  return Fuzz.target({
    name = "ninep attach names",
    gen = function(src: Fuzz.Source): string
      return Fuzz.bytes(src, 40)
    end,
    check = function(input: string): boolean, string
      -- The bytes are a path, a name and a value: a name has no `=`, and is not empty.
      local third = #input // 3
      local path, name, value = input:sub(1, third), input:sub(third + 1, 2 * third), input:sub(2 * third + 1)
      name = "N" .. name:gsub("=", "")
      local back = ninep.parse_aname(ninep.aname("cosmic.stream", path, { name }, { [name] = value }))
      if back.kind ~= "cosmic.stream" or back.path ~= path then return false, "the path changed" end
      if back.env[name] ~= value then return false, "the value changed" end
      return true, ""
    end,
  })
end
