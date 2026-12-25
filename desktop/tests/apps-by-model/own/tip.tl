local Ui = require("cosmic.ui")
local bill, people, tip = "", "", "15"
Ui.run({ title = "tip", draw = function(): Ui.Node
  local a, b = tonumber(bill) or 0, tonumber(people) or 1
  return Ui.column({
    Ui.field("Bill", bill, { change = function(t: string) bill = t end }),
    Ui.field("People", people, { change = function(t: string) people = t end }),
    Ui.choice("Tip", { "10", "15", "20" }, tip, function(t: string) tip = t end),
    Ui.text(("%.2f"):format((a * (1 + (tonumber(tip) or 0) / 100)) / math.max(1, b)), "title"),
  })
end })
