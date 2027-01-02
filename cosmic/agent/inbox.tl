--- @public
--- Holds what a person or a program sends to an agent while its model works. An item can go to the model in the turn that
--- runs, wait for the end of the turn, or change the turns after it. `cosmic agent chat` follows these rules, and a
--- program with an agent of its own can too:
---
--- - A `steer` goes to the model after the tool that runs.
--- - A `later` waits for the end of the turn.
--- - A `setting`, such as another model, waits too.
--- - A `clear` begins the conversation anew after the turn, so each item after it waits for that.
--- - After the turn, the items come in the order of arrival, except that a steer that came too late goes before each
---   `later`. The first item begins a turn, and each steer behind it goes into that turn.
---
--- An item has any type: a line, or an event of a window. A session reads the inbox through `steering`:
---
---     local inbox: Inbox.Queue<string> = Inbox.new()
---     agent.steering = function(): {string} return inbox:steering() end
---     inbox:add("use the other file", "steer")
---     inbox:add("then run the tests", "later")
---
--- Take the items after a turn with [`Inbox.Queue.next`].

local record Inbox
  --- What becomes of an item.
  enum Kind
    --- Goes to the model in the turn that runs.
    "steer"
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
    --- Removes and returns the items that go to the model in the turn that runs.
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
  kinds: mut {Inbox.Kind}
  add: function(self: State<T>, item: T, kind: Inbox.Kind)
  steering: function(self: State<T>): {T}
  next: function(self: State<T>): T?
  count: function(self: State<T>): integer
end

function State.add<T is Some>(self: State<T>, item: T, kind: Inbox.Kind)
  self.items[#self.items + 1] = item
  self.kinds[#self.kinds + 1] = kind
end

function State.count<T is Some>(self: State<T>): integer return #self.items end

--- Removes and returns the item at `at`, or returns nil if there is none.
local function take<T is Some>(self: State<T>, at: integer): T?
  table.remove(self.kinds, at)
  return table.remove(self.items, at)
end

function State.steering<T is Some>(self: State<T>): {T}
  local out: mut {T} = {}
  local at = 1
  while true do
    local kind = self.kinds[at]
    if kind == nil or kind == "clear" then return out end
    if kind == "steer" then out[#out + 1] = take(self, at)! else at = at + 1 end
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
  local box: State<T> = { items = {}, kinds = {}, add = State.add, steering = State.steering, next = State.next, count = State.count }
  return box
end

return Inbox
