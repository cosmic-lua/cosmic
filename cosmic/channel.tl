--- A bounded first-in first-out queue between the tasks of one
--- [`Poll.run`] -- a producer [`Channel.Queue.send`]s, a consumer
--- [`Channel.Queue.receive`]s, and either waits (a sender for room, a
--- receiver for an item) while the others run. What a consumer cannot keep
--- up with is the queue's `overflow` policy to settle -- wait, drop the
--- oldest or the newest, or cut the queue off -- so a slow reader never
--- grows memory without bound.
---
---     Poll.run(function()
---       local queue: Channel.Queue<string> = Channel.new({ capacity = 8 })
---       Poll.spawn(function()
---         for i = 1, 3 do assert(queue:send("job " .. tostring(i))) end
---         queue:close()
---       end)
---       while true do
---         local job, why = queue:receive()
---         if job == nil then error(why) end
---         if job == false then break end
---         print(job)
---       end
---     end)
---
--- A queue belongs to the run that made it, as the [`Poll.Notifier`]s it
--- waits on do. It is no `select`: a task that waits on several sources
--- builds that from [`Poll.notifier`].

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Waits = require("internal.cosmic.waits")

--- Asked before an item is queued or taken: a call that finds room or an item never waits, where a cancel is
--- otherwise seen, and one woken may be cancelled before it goes on.
local task_cancelled = assert(Waits.cancelled, "channel: cosmic.poll sets cancelled as it loads")

--- Asked of a task just woken, before `task_cancelled`: most are not cancelled.
local is_cancelled = assert(Waits.is_cancelled, "channel: cosmic.poll sets is_cancelled as it loads")

--- Called before a send or receive, so that a loop that never waits lets another task run, to cancel it.
local give_way = assert(Waits.give_way, "channel: cosmic.poll sets give_way as it loads")

local record Channel
  --- What a full queue does with the next item: "block" makes
  --- [`Channel.Queue.send`] wait for room; "drop_oldest" discards the
  --- oldest queued item to make room; "drop_newest" discards the item
  --- sent; "close" closes the queue, which cuts off a consumer too slow
  --- to follow. A drop counts in [`Channel.Queue.dropped`].
  enum Overflow
    "block"
    "drop_oldest"
    "drop_newest"
    "close"
  end

  record Options
    --- How many items the queue holds, at least 1 (256 when nil).
    capacity?: integer
    --- What a full queue does ("block" when nil).
    overflow?: Channel.Overflow
  end

  --- A queue of `T`, a type that is never nil, returned by [`Channel.new`]. Items leave in the
  --- order they were queued. A closed queue is an outcome, not a
  --- failure: [`send`] returns false and a drained [`receive`] returns
  --- false, so an item is never false (nor nil): a `Queue<boolean>`
  --- carries only `true`. A call that has to
  --- wait does so in a [`Poll.Notifier`] wait: it raises outside a task,
  --- and returns nil and a [`Failure`] of kind "timeout" or "cancelled"
  --- as every wait does. In a cancelled task [`send`] and [`receive`] fail
  --- so even where they would not wait, or the queue is closed, and queue
  --- or take nothing; [`try_send`] still queues, and cleanup that has to
  --- wait calls them inside [`Poll.shielded`]. A task that has held the
  --- thread a while gives the others a turn as it calls [`send`] or
  --- [`receive`], so what [`len`] returned before may be out of date.
  ---
  --- Waiters are noticed longest first, but a notice is no reservation:
  --- a task that does not wait ([`try_send`], or a [`send`] or
  --- [`receive`] that finds room or an item) may take what the noticed
  --- waiter was woken for, and that waiter then waits again, behind the
  --- others. So blocked senders' items can reach the queue out of the
  --- order they began to wait; only one task's own items keep their
  --- order.
  interface Queue<T is Some>
    --- Queues `item` (never nil or false, which raise) and notices the
    --- receiver that has waited longest (which a caller that does not
    --- wait may still outrun). True once it is queued or, under a
    --- "drop_oldest" or "drop_newest" policy, once the drop has settled
    --- the overflow. False once the queue is closed -- also when this
    --- very item overflowed a "close" queue, which it closes. Under
    --- "block" a full queue makes it wait for room, at most `timeout_ns`
    --- nanoseconds (no limit when nil): nil and a Failure of kind
    --- "timeout" or "cancelled".
    send: function(self: Queue<T>, item: T, timeout_ns?: integer): (true) | (false) | (nil, Failure)
    --- [`send`] that never waits: under "block", on a full queue it returns
    --- nil and a Failure whose message is [`Channel.FULL`] instead.
    try_send: function(self: Queue<T>, item: T): (true) | (false) | (nil, Failure)
    --- The oldest item, waiting for one at most `timeout_ns`
    --- nanoseconds (no limit when nil). False once the queue is closed
    --- and every item has been taken: a closed queue still gives up what
    --- it holds first. Nil and a Failure of kind "timeout" or
    --- "cancelled" otherwise.
    receive: function(self: Queue<T>, timeout_ns?: integer): (T | false) | (nil, Failure)
    --- Closes the queue: every task waiting to send or receive wakes, a
    --- [`send`] after it returns false, and a [`receive`] drains what is
    --- queued and then returns false. Closing again does nothing.
    --- It never waits, so a `<close>` handler may call it.
    close: function(self: Queue<T>)
    --- How many items are queued.
    len: function(self: Queue<T>): integer
    --- Whether [`close`] has been called, or an overflow closed the
    --- queue.
    closed: function(self: Queue<T>): boolean
    --- How many items overflow has discarded since the queue was made.
    dropped: function(self: Queue<T>): integer
  end

  --- The message of the Failure [`Channel.Queue.try_send`] returns when
  --- a "block" queue has no room.
  FULL: string

  new: function<T is Some>(opts?: Options): Queue<T>
end

Channel.FULL = "channel: the queue is full"

local DEFAULT_CAPACITY <const> = 256

local record State<T is Some>
  is Channel.Queue<T>
  items: mut {integer: T}
  mut first: integer
  mut count: integer
  capacity: integer
  overflow: Channel.Overflow
  mut is_closed: boolean
  mut drops: integer
  not_empty: Poll.Notifier
  not_full: Poll.Notifier
  send: function(self: State<T>, item: T, timeout_ns?: integer): (true) | (false) | (nil, Failure)
  try_send: function(self: State<T>, item: T): (true) | (false) | (nil, Failure)
  receive: function(self: State<T>, timeout_ns?: integer): (T | false) | (nil, Failure)
  close: function(self: State<T>)
  len: function(self: State<T>): integer
  closed: function(self: State<T>): boolean
  dropped: function(self: State<T>): integer
end

local function push<T is Some>(self: State<T>, item: T)
  self.items[self.first + self.count] = item
  self.count = self.count + 1
  self.not_empty:notify_one()
end

local function pop<T is Some>(self: State<T>): T
  local item = self.items[self.first]
  -- `pop` runs only with `count > 0`, so the slot at `first` holds an item.
  if item == nil then error("channel: no item at the head of a non-empty queue", 2) end
  self.items[self.first] = nil
  self.first = self.first + 1
  self.count = self.count - 1
  if self.count == 0 then self.first = 1 end
  return item
end

function State.close<T is Some>(self: State<T>)
  if self.is_closed then return end
  self.is_closed = true
  self.not_empty:notify_all()
  self.not_full:notify_all()
end

--- Queues `item` if the policy lets it without waiting: "queued" (also
--- for an item a drop policy settled), "closed", or "full" when a "block"
--- queue has no room and a sender may wait.
local function offer<T is Some>(self: State<T>, item: T): string
  if self.is_closed then return "closed" end
  if self.count < self.capacity then
    push(self, item)
    return "queued"
  end
  local overflow = self.overflow
  if overflow == "drop_oldest" then
    pop(self)
    self.drops = self.drops + 1
    push(self, item)
    return "queued"
  elseif overflow == "drop_newest" then
    self.drops = self.drops + 1
    return "queued"
  elseif overflow == "close" then
    State.close(self)
    return "closed"
  end
  return "full"
end

-- A false item would read as what `receive` returns for a closed queue.
local function need_item<T is Some>(item: T)
  if item == nil then error("channel: send of nil", 3) end
  if rawequal(item, false) then error("channel: send of false", 3) end
end

function State.try_send<T is Some>(self: State<T>, item: T): (true) | (false) | (nil, Failure)
  need_item(item)
  local result = offer(self, item)
  if result == "queued" then return true end
  if result == "closed" then return false end
  return nil, Failure.new(Channel.FULL)
end

--- Whether the task that `turn` just woke is cancelled. The item or room it was woken for is the next waiter's then,
--- and also where the task is killed as this asks, which lets others run.
local function cancelled_as_woken(turn: Poll.Notifier): boolean
  if not is_cancelled() then return false end
  local goes_on = false
  local _hand_on <close> = Defer.new(function()
    if not goes_on then turn:notify_one() end
  end)
  goes_on = not task_cancelled()
  return not goes_on
end

function State.send<T is Some>(self: State<T>, item: T, timeout_ns?: integer): (true) | (false) | (nil, Failure)
  need_item(item)
  Poll.checked_ns(timeout_ns, "channel", "timeout_ns", 2)
  local deadline = Clock.deadline(timeout_ns)
  give_way()
  if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
  while true do
    local result = offer(self, item)
    if result == "queued" then return true end
    if result == "closed" then return false end
    local left: integer? = nil
    if deadline ~= nil then
      left = deadline - Clock.monotonic_ns()
      if left <= 0 then return nil, Failure.timeout(Poll.TIMEOUT) end
    end
    local woke, reason = self.not_full:wait(left)
    if not woke then return nil, reason end
    if cancelled_as_woken(self.not_full) then return nil, Failure.cancelled(Poll.CANCELLED) end
  end
end

function State.receive<T is Some>(self: State<T>, timeout_ns?: integer): (T | false) | (nil, Failure)
  Poll.checked_ns(timeout_ns, "channel", "timeout_ns", 2)
  local deadline = Clock.deadline(timeout_ns)
  give_way()
  if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
  while self.count == 0 do
    if self.is_closed then return false end
    local left: integer? = nil
    if deadline ~= nil then
      left = deadline - Clock.monotonic_ns()
      if left <= 0 then return nil, Failure.timeout(Poll.TIMEOUT) end
    end
    local woke, reason = self.not_empty:wait(left)
    if not woke then return nil, reason end
    if cancelled_as_woken(self.not_empty) then return nil, Failure.cancelled(Poll.CANCELLED) end
  end
  local item = pop(self)
  self.not_full:notify_one()
  return item
end

function State.len<T is Some>(self: State<T>): integer return self.count end
function State.closed<T is Some>(self: State<T>): boolean return self.is_closed end
function State.dropped<T is Some>(self: State<T>): integer return self.drops end

--- A new empty queue for the tasks of the running [`Poll.run`]; `T`
--- comes from the declaration it is bound to
--- (`local q: Channel.Queue<string> = Channel.new()`). It raises outside a
--- run, and for a capacity under 1.
function Channel.new<T is Some>(opts?: Channel.Options): Channel.Queue<T>
  local run = Waits.run
  if run == nil or run() == 0 then
    error("channel: Channel.new outside Poll.run: make the queue in the function `Poll.run(main)` runs, or in a task " ..
        "that function spawns", 2)
  end
  local capacity = DEFAULT_CAPACITY
  local overflow: Channel.Overflow = "block"
  if opts ~= nil then
    local opts_capacity = opts.capacity
    if opts_capacity ~= nil then
      if opts_capacity < 1 then
        error("channel: capacity must be an integer of at least 1", 2)
      end
      capacity = opts_capacity
    end
    local opts_overflow = opts.overflow
    if opts_overflow ~= nil then
      overflow = opts_overflow
    end
  end
  local queue: State<T> = {
    items = {}, first = 1, count = 0, capacity = capacity, overflow = overflow,
    is_closed = false, drops = 0,
    not_empty = Poll.notifier(), not_full = Poll.notifier(),
    send = State.send, try_send = State.try_send, receive = State.receive,
    close = State.close, len = State.len, closed = State.closed, dropped = State.dropped,
  }
  return queue
end

return Channel
