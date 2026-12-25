local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Ui = require("cosmic.ui")
local typed = ""
local function lines(): mut {string}
  local all: mut {string} = {}
  local text, _ = Fs.read("groceries.txt")
  for line in String.lines(text or "") do if line ~= "" then all[#all + 1] = line end end
  return all
end
local function save(all: {string})
  Fs.write("groceries.txt", if #all > 0 then table.concat(all, "\n") .. "\n" else "" end)!
end
local function add(text: string)
  if text == "" then return end
  local all = lines()
  all[#all + 1] = text
  save(all)
  typed = ""
end
Ui.run({ title = "groceries", changed = function(_: string) end, draw = function(): Ui.Node
  local list: mut {Ui.Node} = {}
  for i, line in ipairs(lines()) do
    list[i] = Ui.row({ Ui.text(line), Ui.button("Remove", function()
      local all = lines()
      table.remove(all, i)
      save(all)
    end) })
  end
  return Ui.column({ Ui.row({ Ui.field("Thing", typed, { change = function(t: string) typed = t end, enter = add }), Ui.button("Add", function() add(typed) end) }), Ui.column(list) })
end })
