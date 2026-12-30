--- Fuzz properties for [`internal.cosmic.disk_wire`], whose readers take what another program sends: any fields come
--- back the same through a frame, and any fields read as a node without a raise. `FUZZ_SEED` and `FUZZ_ITERS` pick
--- the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Packed = require("internal.cosmic.packed")
local disk_wire = require("internal.cosmic.disk_wire")

local function gen(src: Fuzz.Source): string
  if src:int(0, 2) == 0 then return Fuzz.bytes(src, 80) end
  local fields: mut {string} = {}
  while Fuzz.more(src, #fields, 14) do
    fields[#fields + 1] = Fuzz.bytes(src, 12)
  end
  return Packed.pack(fields)
end

local function fuzz_any_fields_come_back_through_a_frame_and_read_as_a_node(): Fuzz.Target
  return Fuzz.target({
    name = "disk wire",
    gen = gen,
    check = function(input: string): boolean, string
      local fields = Packed.unpack(input)
      local framed = disk_wire.frame(fields)
      if disk_wire.size(framed:sub(1, 8)) ~= #framed - 8 then
        return false, "the length is not the body's"
      end
      local back = Packed.unpack(framed:sub(9))
      if #back ~= #fields then return false, "a field was lost" end
      for i, field in ipairs(fields) do
        if back[i] ~= field then return false, "field " .. tostring(i) .. " changed" end
      end
      local node = disk_wire.node(fields, 1)
      local again: mut {string} = {}
      disk_wire.put_node(again, node)
      local twice = disk_wire.node(again, 1)
      if twice.id ~= node.id or twice.kind ~= node.kind or twice.path ~= node.path or twice.target ~= node.target then
        return false, "a node read twice differs"
      end
      return true, ""
    end,
  })
end
