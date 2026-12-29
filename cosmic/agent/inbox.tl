--- @public
--- Holds what a person or a program sends to an agent while its model works. An item can go to the model in the turn that
--- runs, wait for the end of the turn, or change the turns after it. `cosmic agent chat` and `cosmic agent rpc` follow
--- these rules, and a program with an agent of its own can too:
---
--- - A `steer` goes to the model after the tool that runs.
--- - A `now` is a steer that also stops that tool. If the stop ends the turn, the item begins the next one.
--- - A `later` waits for the end of the turn.
--- - A `setting`, such as another model, waits too.
--- - A `clear` begins the conversation anew after the turn, so each item after it waits for that.
--- - After the turn, the items come in the order of arrival, except that a steer that came too late goes before each
---   `later`. The first item begins a turn, and each steer behind it goes into that turn.
--- - A stop ends the turn and nothing else. The items that wait are kept, and come next.
---
--- An item has any type: a line, or an event of a window. A session reads the inbox through two functions:
---
---     local inbox: Inbox.Queue<string> = Inbox.new()
---     agent.steering = function(): {string} return inbox:steering() end
---     agent.stopping = function(): boolean return inbox:stopping() end
---     inbox:add("use the other file", "steer")
---     inbox:add("then run the tests", "later")
---
--- Take the items after a turn with [`Inbox.Queue.next`], and call [`Inbox.Queue.begin`] before each turn.

local record Inbox
  --- What becomes of an item.
  enum Kind
    --- Goes to the model in the turn that runs.
    "steer"
    --- Goes to the model in the turn that runs, and stops the tool that runs.
    "now"
    --- Waits for the end of the turn.
    "later"
    --- Waits for the end of the turn, and changes the turns after it.
    "setting"
    --- Waits for the end of the turn, and begins the conversation anew.
    "clear"
  end

  --- The items that wait for one agent.
  interface Queue<T is Some>
    --- Adds `item`.
    add: function(self: Queue<T>, item: T, kind: Kind)
    --- Stops the turn that runs.
    stop: function(self: Queue<T>)
    --- Begins a turn: a stop or a `now` before it does not end it.
    begin: function(self: Queue<T>)
    --- Returns whether the turn must stop, because of [`stop`] or a `now` that the model has not received.
    stopping: function(self: Queue<T>): boolean
    --- Removes and returns the items that go to the model in the turn that runs. There are none after [`stop`].
    steering: function(self: Queue<T>): {T}
    --- Removes and returns the next item after a turn, or returns nil if none waits.
    next: function(self: Queue<T>): T?
    --- Returns how many items wait.
    count: function(self: Queue<T>): integer
  end

  new: function<T is Some>(): Queue<T>
end

local record State<T is Some>
  is Inbox.Queue<T>
  items: mut {T}
  --- The kind of each item.
  mut kinds: mut {Inbox.Kind}
  mut stopped: boolean
  add: function(self: State<T>, item: T, kind: Inbox.Kind)
  stop: function(self: State<T>)
  begin: function(self: State<T>)
  stopping: function(self: State<T>): boolean
  steering: function(self: State<T>): {T}
  next: function(self: State<T>): T?
  count: function(self: State<T>): integer
end

function State.add<T is Some>(self: State<T>, item: T, kind: Inbox.Kind)
  self.items[#self.items + 1] = item
  self.kinds[#self.kinds + 1] = kind
end

function State.stop<T is Some>(self: State<T>) self.stopped = true end
function State.count<T is Some>(self: State<T>): integer return #self.items end

function State.begin<T is Some>(self: State<T>)
  self.stopped = false
  -- The tool that a `now` was to stop is over.
  local kinds: mut {Inbox.Kind} = {}
  for _, kind in ipairs(self.kinds) do
    kinds[#kinds + 1] = if kind == "now" then "steer" else kind end
  end
  self.kinds = kinds
end

function State.stopping<T is Some>(self: State<T>): boolean
  if self.stopped then return true end
  for _, kind in ipairs(self.kinds) do
    if kind == "clear" then return false end
    if kind == "now" then return true end
  end
  return false
end

--- Removes and returns the item at `at`, or returns nil if there is none.
local function take<T is Some>(self: State<T>, at: integer): T?
  table.remove(self.kinds, at)
  return table.remove(self.items, at)
end

function State.steering<T is Some>(self: State<T>): {T}
  local out: mut {T} = {}
  if self.stopped then return out end
  local at = 1
  while true do
    local kind = self.kinds[at]
    if kind == nil or kind == "clear" then return out end
    if kind == "steer" or kind == "now" then out[#out + 1] = take(self, at)! else at = at + 1 end
  end
end

function State.next<T is Some>(self: State<T>): T?
  for at, kind in ipairs(self.kinds) do
    if kind == "setting" or kind == "clear" then break end
    if kind ~= "later" then return take(self, at) end
  end
  return take(self, 1)
end

--- Returns an empty inbox. `T` comes from the declaration that it is bound to
--- (`local inbox: Inbox.Queue<string> = Inbox.new()`).
function Inbox.new<T is Some>(): Inbox.Queue<T>
  local box: State<T> = { items = {}, kinds = {}, stopped = false, add = State.add, stop = State.stop, begin = State.begin,
    stopping = State.stopping, steering = State.steering, next = State.next, count = State.count }
  return box
end

return Inbox
