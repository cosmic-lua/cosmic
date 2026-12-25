local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Ui = require("cosmic.ui")
Ui.run({ title = "spending", changed = function(_: string) end, draw = function(): Ui.Node
  local sums: mut {string: number} = {}
  local names: mut {string} = {}
  local total = 0.0
  for line in String.lines(Fs.read("spend.csv")!) do
    local name, amount = line:match("^([^,]+),([%d.]+)$")
    if name ~= nil and amount ~= nil then
      local n = tonumber(amount) or 0
      if sums[name] == nil then names[#names + 1] = name end
      sums[name] = (sums[name] or 0) + n
      total = total + n
    end
  end
  table.sort(names, function(a: string, b: string): boolean return (sums[a] or 0) > (sums[b] or 0) end)
  local list: mut {Ui.Node} = { Ui.text(("Total %.2f"):format(total), "title") }
  for _, name in ipairs(names) do
    list[#list + 1] = Ui.meter(("%s %.2f"):format(name, sums[name] or 0), (sums[name] or 0) / total)
  end
  return Ui.column(list)
end })
