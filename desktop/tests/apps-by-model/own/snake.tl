local Ui = require("cosmic.ui")
local x, on = 0.0, false
local last = 0.0
Ui.run({ title = "snake", key = function(key: string) if key:find("Arrow", 1, true) ~= nil and not on then on, x = true, 0 end end,
  draw = function(): Ui.Node
    return Ui.surface("snake", 300, function(pen: Ui.Pen, now: number)
      if on then x = x + (now - last) * 200 end
      last = now
      if x > 600 then on = false end
      pen:clear() pen:rect(x, 50, 20, 20, "link")
    end, { moves = true })
  end })
