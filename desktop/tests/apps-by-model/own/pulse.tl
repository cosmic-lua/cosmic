local Fs = require("cosmic.fs")
local Ui = require("cosmic.ui")
Ui.run({ title = "pulse", draw = function(): Ui.Node
  local text = Fs.read("load.csv")!
  return Ui.surface("pulse", 300, function(pen: Ui.Pen) pen:clear() pen:text(10, 40, text:sub(-12), "text") end)
end })
