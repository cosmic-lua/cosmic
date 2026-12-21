--- A timer loop for a task of [`Poll.run`]: it waits for its owner's next deadline, or for an earlier timer armed
--- meanwhile, and then ticks, until it is stopped.

local Poll = require("cosmic.poll")

--- A timer loop, from [`Tickers.new`]: [`run`] runs it, [`armed`] wakes it early, [`stop`] ends it.
local class Ticker
  --- Internal: what wakes [`run`] early while it waits.
  mut notifier?: Poll.Notifier
  --- Internal: when [`run`] waits for; nil while it waits for no deadline.
  mut planned?: integer
  --- Internal: whether [`stop`] has run.
  mut stopped: boolean

  --- Wakes [`run`] where it plans to wait past `at`, a timer just armed.
  function armed(self, at: integer)
    local notifier, planned = self.notifier, self.planned
    if notifier ~= nil and (planned == nil or at < planned) then notifier:notify_all() end
  end

  --- Makes [`run`] return once it wakes, and wakes it.
  function stop(self)
    self.stopped = true
    local notifier = self.notifier
    if notifier ~= nil then notifier:notify_all() end
  end

  --- Waits for `deadline()` on `clock`, or for no deadline when it is nil, then calls `tick`, until [`stop`]
  --- or the task's cancel.
  function run(self, clock: function(): integer, deadline: function(): integer?, tick: function())
    while not self.stopped do
      local at = deadline()
      local wait: integer? = nil
      if at ~= nil then wait = math.max(at - clock(), 0) end
      local notifier = Poll.notifier()
      self.notifier, self.planned = notifier, at
      local _, why = notifier:wait(wait)
      self.notifier, self.planned = nil, nil
      if why ~= nil and why.kind == "cancelled" then return end
      tick()
    end
  end
end

local record Tickers
  type Ticker = Ticker
end

--- A ticker not yet running.
function Tickers.new(): Ticker
  local ticker: Ticker = { notifier = nil, planned = nil, stopped = false }
  return ticker
end

return Tickers
