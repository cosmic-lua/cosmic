local Clock = require("cosmic.clock")
local Ui = require("cosmic.ui")
local left, ends = 1500.0, 0.0
local on = false
local function now(): number return Clock.monotonic_ns() / 1e9 end
local function rest(): number return if on then math.max(0, ends - now()) else left end end
Ui.run({ title = "focus", every = 1, tick = function() end, draw = function(): Ui.Node
  local s = math.ceil(rest())
  return Ui.column({ Ui.text(("%02d:%02d"):format((s // 1) // 60, (s // 1) % 60), "title"), Ui.row({
    Ui.button("Start", function() if not on then ends, on = now() + left, true end end),
    Ui.button("Pause", function() left, on = rest(), false end),
    Ui.button("Reset", function() left, on = 1500, false end),
  }) })
end })
