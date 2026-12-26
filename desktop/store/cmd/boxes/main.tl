--- The program of the store ([`desktop.store.boxes`]). OWNER is the SHA-256 of the first invite's code. It keeps its files where it is
--- started, and listens at PORT of the loopback, 8788 where there is none.

local Boxes = require("desktop.store.boxes")
local Env = require("cosmic.env")
local Log = require("cosmic.log")
local Net = require("cosmic.net")
local Web = require("cosmic.web")

local log = Log.new("boxes")

return function(): integer
  local app, why = Boxes.app{ dir = ".", owner = Env.get("OWNER") or "" }
  if app == nil then
    log:complain(tostring(why))
    return 2
  end
  local port = math.tointeger(tonumber(Env.get("PORT") or "8788")) or 0
  local ok, trouble = Web.serve(app, { server = { listeners = { Net.tcp("127.0.0.1", port) } } })
  if not ok then
    log:complain(tostring(trouble))
    return 1
  end
  return 0
end
