--- A bounded first-in first-out queue between the tasks of one [`Poll.run`]. A producer calls [`Channel.Queue.send`]
--- and a consumer calls [`Channel.Queue.receive`]; either waits (a sender for room, a receiver for an item) while
--- other tasks run. When a consumer cannot keep up, the queue's `overflow` policy decides what happens: wait, drop
--- the oldest or newest item, or close the queue. A slow reader never grows memory without bound.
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
--- A queue belongs to the run that created it, like the [`Poll.Notifier`] values it waits on. It does not provide
--- `select`; a task that waits on several sources builds that with [`Poll.notifier`].

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Waits = require("internal.cosmic.waits")

--- Checked before queuing or taking an item: a call that does not wait would otherwise miss cancellation, and a woken
--- task may be cancelled before it resumes.
local task_cancelled = assert(Waits.cancelled, "channel: cosmic.poll sets cancelled as it loads")

--- Asked of a task just woken, before `task_cancelled`: most are not cancelled.
local is_cancelled = assert(Waits.is_cancelled, "channel: cosmic.poll sets is_cancelled as it loads")

--- Called before a send or receive so a loop that never waits yields to other tasks, allowing cancellation.
local give_way = assert(Waits.give_way, "channel: cosmic.poll sets give_way as it loads")

local record Channel
  --- What a full queue does with the next item:
  ---
  --- - "block": [`Channel.Queue.send`] waits for room.
  --- - "drop_oldest": discards the oldest queued item to make room.
  --- - "drop_newest": discards the item being sent.
  --- - "close": closes the queue, cutting off a consumer that falls behind.
  ---
  --- Drops increment [`Channel.Queue.dropped`].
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

  --- A queue of non-nil `T` values, returned by [`Channel.new`]. Items leave in the order they were queued. Closing a
  --- queue is a normal outcome, not a failure: [`send`] returns false and a drained [`receive`] returns false.
  --- Because of this, an item can never be false or nil; a `Queue<boolean>` carries only `true`.
  ---
  --- A call that waits uses [`Poll.Notifier`]. It raises outside a task, and returns nil and a [`Failure`] of kind
  --- "timeout" or "cancelled" like any other wait. In a cancelled task, [`send`] and [`receive`] fail with
  --- "cancelled" even if they would not wait or the queue is closed, and they queue or take nothing. [`try_send`]
  --- still queues in a cancelled task; cleanup that must wait can run inside [`Poll.shielded`]. A task that has held
  --- the thread for a while yields when it calls [`send`] or [`receive`], so a prior [`len`] result may be stale.
  ---
  --- Waiters are notified in longest-waiting order, but a notification is not a reservation. A task that does not
  --- wait ([`try_send`], or a [`send`] or [`receive`] that finds room or an item) can take the slot or item before
  --- the woken waiter runs. That waiter then waits again at the back of the line. As a result, blocked senders' items
  --- can enter the queue out of wait order; only items from a single task keep their order.
  interface Queue<T is Some>
    --- Queues `item` (raises on nil or false) and notifies the longest-waiting receiver, though a non-waiting caller
    --- may still take the item first. Returns true once `item` is queued or handled by a "drop_oldest" or
    --- "drop_newest" policy. Returns false if the queue is closed, including when this item overflows and closes a
    --- "close" queue. Under "block", a full queue waits for room for at most `timeout_ns` nanoseconds (no limit when
    --- nil), returning nil and a Failure of kind "timeout" or "cancelled".
    send: function(self: Queue<T>, item: T, timeout_ns?: integer): (true) | (false) | (nil, Failure)
    --- Queues `item` like [`send`] without waiting. Under "block", returns nil and a Failure with message
    --- [`Channel.FULL`] if the queue is full.
    try_send: function(self: Queue<T>, item: T): (true) | (false) | (nil, Failure)
    --- Returns the oldest item, waiting at most `timeout_ns` nanoseconds (no limit when nil). Returns false once the
    --- queue is closed and drained; a closed queue still yields any remaining items first. Returns nil and a Failure
    --- of kind "timeout" or "cancelled" if the wait fails.
    receive: function(self: Queue<T>, timeout_ns?: integer): (T | false) | (nil, Failure)
    --- Closes the queue and wakes every task waiting to send or receive. A [`send`] after it returns false. A
    --- [`receive`] drains what is queued, then returns false. Closing again does nothing. It never waits, so a
    --- `<close>` handler may call it.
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

--- Queues `item` without waiting if the overflow policy allows it. Returns "queued" (including when a drop policy
--- handles overflow), "closed", or "full" when a "block" queue has no room and a sender may wait.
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

--- Whether the task that `turn` just woke is cancelled. If it is, or if asking kills it (which lets other tasks run),
--- the item or room passes to the next waiter.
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

--- Returns a new empty queue for the tasks of the running [`Poll.run`]. `T` comes from the declaration it is bound to
--- (`local q: Channel.Queue<string> = Channel.new()`). Raises outside a run or for a capacity under 1.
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
