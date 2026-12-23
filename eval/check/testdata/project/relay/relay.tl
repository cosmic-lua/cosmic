--- Copies bytes both ways between two connections until both ways have ended.
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")

local record Options
  --- How long nothing may move before the pair is closed; nil for no limit.
  idle_ns?: integer
  --- Told the bytes each write passed up and down.
  passed?: function(up: integer, down: integer)
end

local record Stats
  mut up: integer
  mut down: integer
  mut idle: boolean
end

local record relay
  type Options = Options
  type Stats = Stats
end

--- Copies between `a` and `b` until both ways have ended, one fails or nothing has moved for
--- `options.idle_ns`; closes both and returns what passed.
function relay.pipe(a: Net.Conn, b: Net.Conn, options: relay.Options): relay.Stats
  local stats: Stats = { up = 0, down = 0, idle = false }
  local moved = Clock.monotonic_ns()
  a:set_timeout(nil)
  b:set_timeout(nil)

  --- Ends both ways, whatever they wait for.
  local function stop()
    local _, _ = a:close()
    local _, _ = b:close()
  end

  --- Copies `from` to `to` to its end, and passes the end on.
  local function copy(from: Net.Conn, to: Net.Conn, up: boolean)
    while true do
      local chunk = from:read()
      if chunk == nil then return stop() end
      if chunk == false then
        local _, _ = to:shutdown("write")
        return
      end
      moved = Clock.monotonic_ns()
      if not to:write(chunk) then return stop() end
      moved = Clock.monotonic_ns()
      if up then stats.up = stats.up + #chunk else stats.down = stats.down + #chunk end
      if options.passed ~= nil then
        options.passed(if up then #chunk else 0 end, if up then 0 else #chunk end)
      end
    end
  end

  local ended = Poll.notifier()
  -- Run too where a server that stops kills this task: with both closed and the watch woken, the tasks end
  -- by themselves.
  local over = false
  local _ <close> = Defer.new(function()
    over = true
    stop()
    ended:notify_all()
  end)
  local up = Poll.spawn(function() copy(a, b, true) end)
  local down = Poll.spawn(function() copy(b, a, false) end)
  local idle_ns = options.idle_ns
  if idle_ns ~= nil then
    Poll.spawn(function()
      while not over do
        local left = moved + idle_ns - Clock.monotonic_ns()
        if left <= 0 then
          stats.idle = true
          return stop()
        end
        local _, _ = ended:wait(math.min(left, Poll.MOST_NS))
      end
    end)
  end
  local _, _ = up:join()
  local _, _ = down:join()
  return stats
end

--- The numeric address `<host>:<port>` names, or nil.
function relay.target(text: string): Net.Address?
  local host, digits = text:match("^(%d+%.%d+%.%d+%.%d+):(%d+)$")
  local port = math.tointeger(tonumber(digits or ""))
  if host == nil or port == nil or port < 1 or port > 65535 then return nil end
  for octet in host:gmatch("%d+") do
    if #octet > 3 or (tonumber(octet) or 256) > 255 then return nil end
  end
  return Net.tcp(host, port)
end

return relay
