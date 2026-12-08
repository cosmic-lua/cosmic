--- A shipment: the parcels an invoice is packed in, one a line.
---
--- A parcel is named for the box it goes in and the product in it, so its
--- name is not the name of the invoice line it was packed from.

local Invoice = require("invoice")
local Text = require("text")

local record Shipment
  --- One parcel: the name on its box, and how many items it holds.
  record Line
    name: string
    items: integer
  end

  lines: mut {Line}
end

--- The shipment of `inv`: a parcel for each line, named `box` and the line's name.
function Shipment.of(inv: Invoice, box: string): Shipment
  local out: Shipment = { lines = {} }
  for _, line in ipairs(inv.lines) do
    local packed = line
    out.lines[#out.lines + 1] = { name = box .. " " .. packed.label, items = packed.qty }
  end
  return out
end

--- `s` as text: a line for each parcel, its name and its items.
function Shipment.format(s: Shipment): string
  local out: mut {string} = {}
  for _, line in ipairs(s.lines) do
    out[#out + 1] = Text.pad_right(line.name, 16) .. " " .. tostring(line.items)
  end
  return table.concat(out, "\n")
end

return Shipment
