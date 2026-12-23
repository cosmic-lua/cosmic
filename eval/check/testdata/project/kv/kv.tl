--- A key-value store served over HTTP, and the bounded map it keeps its keys in.
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")

--- A map of at most `capacity` entries, which drops the least recently used.
local class Lru<K is Key, V>
  capacity: integer
  values: mut {K: V}
  --- Every key, the least recently used first.
  order: mut {K}

  --- Takes `key` out of the order.
  function forget(self, key: K)
    for i, held in ipairs(self.order) do
      if held == key then
        table.remove(self.order, i)
        return
      end
    end
  end

  function get(self, key: K): V?
    local value = self.values[key]
    if value ~= nil then
      self:forget(key)
      self.order[#self.order + 1] = key
    end
    return value
  end

  --- Sets `key`, and returns the entry dropped to make room for it, if any.
  function put(self, key: K, value: V): K?, V?
    local gone: K? = nil
    local dropped: V? = nil
    if self.values[key] ~= nil then
      self:forget(key)
    elseif #self.order >= self.capacity then
      gone = table.remove(self.order, 1)
      if gone ~= nil then
        dropped = self.values[gone]
        self.values[gone] = nil
      end
    end
    self.values[key] = value
    self.order[#self.order + 1] = key
    return gone, dropped
  end

  function delete(self, key: K): boolean
    if self.values[key] == nil then return false end
    self.values[key] = nil
    self:forget(key)
    return true
  end

  function len(self): integer
    return #self.order
  end

  function keys(self): {K}
    return { table.unpack(self.order) }
  end
end

--- An empty map of at most `capacity` entries.
function Lru.new<K is Key, V>(capacity: integer): Lru<K, V>
  return { capacity = capacity, values = {}, order = {} }
end

--- What [`kv.Lru`] is as a value: its constructor.
local record Maker
  new: function<K is Key, V>(capacity: integer): Lru<K, V>
end

local record kv
  type Lru<K is Key, V> = Lru<K, V>
  Lru: Maker
end

kv.Lru = { new = Lru.new }

--- The seconds a GET's query asks it to wait: 0 with no query, nil where it is no such number.
function kv.wait_of(query: string): number?
  if query == "" then return 0 end
  local seconds = tonumber(query:match("^wait=(%d*%.?%d*)$") or "")
  if seconds == nil or seconds > 60 then return nil end
  return seconds
end

--- A GET that waits for its key: the value a PUT hands it.
local record Waiter
  set: Poll.Notifier
  mut value?: string
end

--- What answers each request to a store of at most `max_keys` keys.
function kv.handler(max_keys: integer): function(Server.Request): Server.Reply
  local lru: Lru<string, string> = Lru.new(max_keys)
  local waiting: mut {string: mut {Waiter}} = {}

  --- The value of `key`, once it is set or `seconds` have passed.
  local function wait_for(key: string, seconds: number): string?
    local value = lru:get(key)
    if value ~= nil or seconds == 0 then return value end
    local waiter: Waiter = { set = Poll.notifier() }
    local same = waiting[key] or {}
    waiting[key] = same
    same[#same + 1] = waiter
    local _, _ = waiter.set:wait(math.floor(seconds * Clock.seconds(1)))
    if waiter.value == nil then
      for i, other in ipairs(same) do
        if rawequal(other, waiter) then
          table.remove(same, i)
          break
        end
      end
      if #same == 0 and waiting[key] == same then waiting[key] = nil end
    end
    return waiter.value
  end

  local function top(req: Server.Request): Server.Reply
    if req.method ~= "GET" then return { status = 405 } end
    if req.query ~= "" then return { status = 400 } end
    local keys: mut {string} = {}
    for _, key in ipairs(lru:keys()) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    return { status = 200, body = table.concat(keys, "\n") .. (if #keys > 0 then "\n" else "" end) }
  end

  return function(req: Server.Request): Server.Reply
    if req.path == "/" then return top(req) end
    local key = req.path:match("^/([%w_-]+)$")
    if key == nil then return { status = 400 } end
    if req.method == "GET" then
      local seconds = kv.wait_of(req.query)
      if seconds == nil then return { status = 400 } end
      local value = wait_for(key, seconds)
      if value == nil then return { status = 404 } end
      return { status = 200, body = value }
    end
    if req.query ~= "" then return { status = 400 } end
    if req.method == "PUT" then
      local value, unread = Stream.read_all(req.body)
      if value == nil then error(tostring(unread)) end
      lru:put(key, value)
      -- Handed over, since another request may remove the key before a waiter runs.
      for _, waiter in ipairs(waiting[key] or {}) do
        waiter.value = value
        waiter.set:notify_all()
      end
      waiting[key] = nil
      return { status = 204 }
    elseif req.method == "DELETE" then
      return { status = if lru:delete(key) then 204 else 404 end }
    end
    return { status = 405 }
  end
end

return kv
