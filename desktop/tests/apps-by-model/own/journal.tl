local Fs = require("cosmic.fs")
local Shell = require("cosmic.shell")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local Ui = require("cosmic.ui")
local today = Time.format_date(Clock.now_ns())
local typed, shown = "", ""
Ui.run({ title = "journal", changed = function(_: string) end, draw = function(): Ui.Node
  local list: mut {Ui.Node} = {}
  for _, path in ipairs((Shell.find("journal", ".txt")) or {}) do
    local day = path:match("([%d-]+)%.txt$") or path
    if day ~= today then list[#list + 1] = Ui.button(day, function() shown = Fs.read(path)! end) end
  end
  return Ui.column({
    Ui.field("Today", typed, { long = true, change = function(t: string) typed = t end }),
    Ui.button("Save", function()
      Fs.mkdirs("journal")!
      Fs.write("journal/" .. today .. ".txt", typed)!
    end),
    Ui.column(list),
    Ui.text(shown),
  })
end })
