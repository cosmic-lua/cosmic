--- What the desktop, its apps and its agents logged, the newest first. This window is the desktop's own; as apps/log.tl among your
--- files it is yours, and yours is what `open log` shows: type `edit apps/log.tl`, change it, and save. Remove that file, and this one
--- is back.
local Json = require("cosmic.json")
local Ui = require("cosmic.ui")

Ui.run{
  title = "Log",
  -- The desktop has it look at each new line, and this is for one that it did not hear of.
  every = 60,
  tick = function() end,
  draw = function(): Ui.Node
    local got, why = Ui.desk("log")
    if got == nil then return Ui.text(why.message, "bad") end
    local all = Json.array_of(got["lines"]) or {}
    if #all == 0 then return Ui.text("Nothing is logged yet.", "soft") end
    local rows: mut {Ui.Node} = {}
    for i = #all, 1, -1 do
      local one = Json.object_of(all[i]) or {}
      rows[#rows + 1] = Ui.text((Json.string_of(one["at"]) or "") .. "  " .. (Json.string_of(one["text"]) or ""), "code")
    end
    return Ui.column(rows)
  end,
}
