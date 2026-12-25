local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Ui = require("cosmic.ui")
local shown = "Reading"
local function read()
  local answer, why = Http.get("https://weather.example/now.json", { timeout_ns = 20000000000 })
  if answer == nil then shown = why.message return end
  local got = Json.decode_object(answer.body)
  local c = if got ~= nil then tonumber(tostring(got["celsius"])) else nil end
  shown = if got ~= nil and c ~= nil then ("%s %g C %.1f F"):format(tostring(got["city"]), c, (c * 9) / 5 + 32) else "no answer" end
end
read()
Ui.run({ title = "weather", every = 60, tick = read, draw = function(): Ui.Node
  return Ui.column({ Ui.text(shown, "title"), Ui.button("Refresh", read) })
end })
