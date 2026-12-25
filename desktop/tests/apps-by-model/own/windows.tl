local Ui = require("cosmic.ui")
local Clock = require("cosmic.clock")
local Json = require("cosmic.json")
local McpClient = require("cosmic.mcp.client")
local Net = require("cosmic.net")
local function call(what: string, args: {string: Json.Value}): {string: Json.Value}
  local conn = Net.connect(Net.unix("/run/desktop.sock"), { timeout_ns = Clock.seconds(5) })!
  local desk = McpClient.stdio(conn, conn)
  local got = desk:call(what, args)!
  desk:close()!
  if got.isError == true then error(Json.encode_any(got.content)!) end
  return Json.object_of(got.structuredContent) or {}
end
Ui.run({ title = "windows", every = 1, tick = function() end, draw = function(): Ui.Node
  local list: mut {Ui.Node} = {}
  for _, one in ipairs(Json.array_of(call("look", {})["windows"]) or {}) do
    local w = Json.object_of(one) or {}
    list[#list + 1] = Ui.row({ Ui.text(tostring(w["title"])), Ui.button("Close", function()
      local _ = call("close", { windows = Json.array({ tonumber(tostring(w["window"])) or 0 }) })
    end) })
  end
  return Ui.column(list)
end })
