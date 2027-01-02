--- The two-way byte tunnel of the proxies cosmic runs: the sandbox's relay
--- ([`internal.cosmic.relay_server`]) and the general proxy
--- ([`cosmic.net.proxy`]). Each may pass what a side sends through a
--- [`Tunnel.Filter`]. Unlike the two ways of [`Stream.splice`], which
--- end apart, a tunnel ends whole once either way fails.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Front = require("internal.cosmic.proxy_front")
local type Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")
local type Wire = require("internal.cosmic.relay_wire")

--- How many bytes are read at a time.
local CHUNK <const> = 16384

local record Tunnel
  --- What one side sends is passed through before the other hears it. A
  --- nil from any of these ends the tunnel, with why.
  record Filter
    --- What to pass on for `data`, "" for nothing yet.
    feed: function(data: string): string?, string
    --- What is left to pass on once the side has ended what it sends.
    ended?: function(): string?, string
    --- The monotonic time by which `feed` must have let the side through,
    --- 0 for none, asked again before each read. Past it, `late` ends the
    --- tunnel with why.
    deadline?: function(): integer
    late?: function(): string
  end
  --- One side of a tunnel.
  record Side
    conn: Net.Conn
    --- What this side is called where a reason names it.
    name: string
    --- What it has sent already.
    first?: string
    filter?: Filter
  end
  --- Why a tunnel ended whose sides both ended what they send.
  ENDED: string
end

Tunnel.ENDED = "both sides ended"

--- A filter that passes a side's bytes on, through `closer` where it is
--- given, and tells `passed`, where given, how many bytes each time.
function Tunnel.through(closer?: Wire.ResponseCloser, passed?: function(bytes: integer)): Tunnel.Filter
  return { feed = function(data: string): string?, string
    local out: string = data
    if closer ~= nil then
      local rewritten, why = closer:feed(data)
      if rewritten == nil then return nil, tostring(why) end
      out = rewritten
    end
    if passed ~= nil then passed(#out) end
    return out, ""
  end }
end

--- Carries bytes both ways between `a` and `b` until both have ended what
--- they send, one fails, a filter ends it, or no byte moves either way for
--- `idle_ns`; closes both and returns why. A side that ends is passed on
--- as a half-close, or in a page or an app ends the tunnel if the other cannot hear one. Bytes a filter holds have moved: its deadline bounds
--- how long they keep a tunnel open. A cancelled task closes both too. In a task of
--- [`Poll.run`].
function Tunnel.run(a: Tunnel.Side, b: Tunnel.Side, idle_ns: integer): string
  local why_ended = ""
  local moved_at = Clock.monotonic_ns()
  local function end_with(why: string)
    if why_ended ~= "" then return end
    why_ended = why
    -- Closing both ends what the other way waits for, a write too.
    local _, _ = a.conn:close()
    local _, _ = b.conn:close()
  end
  local _ <close> = Defer.new(function() end_with("cancelled") end)

  local function pump(from: Tunnel.Side, to: Tunnel.Side)
    local filter = from.filter
    --- Passes on what the filter gave, or ends the tunnel.
    local function pass(out: string?, why: string): boolean
      if out == nil then
        end_with(why)
        return false
      end
      moved_at = Clock.monotonic_ns()
      if out ~= "" and not Front.send(to.conn, out, idle_ns) then
        end_with(from.name .. ": the other side stopped taking bytes")
        return false
      end
      return true
    end
    local function take(data: string): boolean
      if filter == nil then return pass(data, "") end
      return pass(filter.feed(data))
    end

    local first = from.first or ""
    if first ~= "" and not take(first) then return end
    while why_ended == "" do
      local left = moved_at + idle_ns - Clock.monotonic_ns()
      local late: (function(): string)? = nil
      if filter ~= nil and filter.deadline ~= nil and filter.late ~= nil then
        local deadline = filter.deadline()
        local remaining = deadline - Clock.monotonic_ns()
        if deadline ~= 0 and remaining < left then left, late = remaining, filter.late end
      end
      if left <= 0 then
        end_with(if late ~= nil then late() else ("idle for %s"):format(Front.span(idle_ns)) end)
        return
      end
      from.conn:set_timeout(left)
      local data, why = from.conn:read(CHUNK)
      if why_ended ~= "" then return end
      if data == false then
        if filter ~= nil and filter.ended ~= nil and not pass(filter.ended()) then return end
        local told, untold = to.conn:shutdown("write")
        -- A connection within a page or an app has no half-close: one that ends is closed, and only a close tells the other.
        if Wasm.here and told == nil and untold.errno == sys.ENOSYS then
          end_with(from.name .. ": it ended")
        end
        return
      end
      if data == nil then
        if why.kind ~= "timeout" then
          end_with(from.name .. ": " .. tostring(why))
          return
        end
      elseif not take(data) then
        return
      end
    end
  end

  local back = Poll.spawn(function() pump(b, a) end)
  pump(a, b)
  local _, _ = back:join()
  end_with(Tunnel.ENDED)
  return why_ended
end

return Tunnel
