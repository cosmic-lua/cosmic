local Catalog = require("catalog")
local Invoice = require("invoice")
local Money = require("money")
local Shipment = require("shipment")

local TEA: Catalog.Product = { sku = "t1", name = "green tea", price = Money.of(350) }

local function test_a_parcel_is_named_for_its_box_and_its_line()
  local inv = Invoice.new({ name = "Ada", city = "Leeds" })
  Invoice.add(inv, TEA, 2)
  local s = Shipment.of(inv, "box 1:")
  assert(s.lines[1]!.name == "box 1: green tea")
  assert(s.lines[1]!.items == 2)
  assert(Shipment.format(s) == "box 1: green tea 2")
end
