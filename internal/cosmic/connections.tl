--- Internal: serves each connection of a listener in a task of its own, in a run that goes on after the listener closes.
--- [`Net.serve`] is for a program that only serves.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Net = require("cosmic.net")
local Poll = require("cosmic.poll")

--- What serves the connections. Close it to stop.
local class Served
  listener: Net.Acceptor
  tasks: mut {Poll.Task: boolean}
  mut closed: boolean

  --- Takes no more connections, and ends each one.
  function close(self)
    if self.closed then return end
    self.closed = true
    for task in pairs(self.tasks) do
      task:cancel()
    end
    local _, _ = self.listener:close()
  end

  function __close(self)
    self:close()
  end

  function spawn(self, does: function())
    local task: Poll.Task? = nil
    local one = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local mine = task
        if mine ~= nil then self.tasks[mine] = nil end
      end)
      does()
    end)
    task = one
    self.tasks[one] = true
  end
end

local record connections
  record Options
    --- The most connections that are served at once, in all and for one address of a peer, nil for no limit.
    connections?: integer
    connections_each?: integer
    --- Called for each connection that a limit closes, and with the error that `serve` raised.
    on_error: function(trouble: string)
    --- Called once if the listener ends before [`Served.close`].
    on_end?: function()
  end

  type Served = Served
end

--- Calls `serve` with each connection of `listener`, in tasks of [`Poll.run`], until what it returns is closed. A connection is
--- closed once `serve` returns or raises.
function connections.serve(listener: Net.Acceptor, serve: function(conn: Net.Conn), options: connections.Options): Served
  local served: Served = { listener = listener, tasks = {}, closed = false }
  local most, most_each = options.connections or math.maxinteger, options.connections_each or math.maxinteger
  local open = 0
  local of_each: mut {string: integer} = {}
  served:spawn(function()
    while true do
      local conn, trouble = listener:accept()
      if conn ~= nil then
        local peer = conn:peer()
        local host = if peer ~= nil then peer.host or "" else "" end
        local its = of_each[host] or 0
        if open >= most or its >= most_each then
          local _, _ = conn:close()
          options.on_error(("a connection from %s is closed: %d are open, %d of them from there"):format(
            if host == "" then "a peer with no address" else host end, open, its))
          continue
        end
        open, of_each[host] = open + 1, its + 1
        served:spawn(function()
          local _ <close> = Defer.new(function()
            local left = of_each[host]! - 1
            open = open - 1
            if left > 0 then of_each[host] = left else of_each[host] = nil end
            local _, _ = conn:close()
          end)
          local ran, raised = pcall(serve, conn)
          -- A close cancels the waits of `serve`, which is no trouble.
          if not ran and not served.closed then options.on_error(tostring(raised)) end
        end)
      elseif trouble.kind == "closed" or trouble.kind == "cancelled" or Clock.sleep(Clock.ms(20)) == nil then
        -- Any other trouble, such as no descriptor left, may pass.
        break
      end
    end
    local on_end = options.on_end
    if on_end ~= nil and not served.closed then on_end() end
  end)
  return served
end

return connections
