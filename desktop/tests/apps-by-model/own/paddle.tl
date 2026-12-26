local Ui = require("cosmic.ui")
local x, on = 0.0, false
local last = 0.0
Ui.run({ title = "paddle",
  draw = function(): Ui.Node
    return Ui.surface("paddle", 300, function(pen: Ui.Pen, now: number)
      if on then x = x + (now - last) * 200 end
      last = now
      if x > 600 then on = false end
      pen:clear() pen:rect(x, 50, 20, 20, "link")
    end, { moves = true, pointer = function(at: Ui.Pointer) if at.down and not on then on, x = true, 0 end end })
  end })
