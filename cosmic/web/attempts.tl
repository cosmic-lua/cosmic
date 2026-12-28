--- Limits failed attempts, such as wrong passwords or one-time codes, for a [`cosmic.web`] app. After `limit`
--- failures for a key within `window_ns`, that key is refused until the oldest failure is `window_ns` old. State
--- lives in memory, so a restart clears it and each process keeps its own.
---
---     local login = Attempts.limiter{ limit = 5, window_ns = Clock.minutes(5) }
---
---     -- in the handler, after reading the form:
---     local key = Attempts.client_key(req)
---     local wait_ns = login:wait_ns(key)
---     if wait_ns > 0 then return Attempts.too_many(wait_ns) end
---     if not good_password(form) then
---       login:failed(key)
---       return Web.abort(401)
---     end
---     login:reset(key)
---
--- The key is what is limited, and choosing it is the trade-off:
---
--- - **One key for everything** (`"login"`) stops a guesser however many addresses it has, but anyone can lock
---   everyone out by failing `limit` times a window. It fits an app with a few known users and a second way in.
--- - **The client's address** ([`Attempts.client_key`]) locks out the guesser alone, but one with many addresses gets
---   `limit` tries from each. An IPv6 client counts by its /64, because one host commonly holds a whole /64. Do not
---   use `req.client.host` as a key, because it gives that host `limit` tries from each address. All clients of one
---   /64 (a home or office network) then share one count. Behind a proxy, every request comes from the proxy's
---   address and shares one key unless the app's `trusted_proxy` names the proxy. When it does, `X-Forwarded-For`
---   gives the client.
--- - **The account name** limits guesses at one account from anywhere, and lets anyone lock that account out.
---
--- You can combine keys: check an address key and an account key, and record a failure under both.
---
--- Asking ([`Attempts.Limiter.wait_ns`], `allowed`) is a check, not a reservation. Requests that wait between asking
--- and `failed` (reading a body, a network call) each see the count from before the others failed. Read the input
--- first, then ask, check the secret and record, with no wait in between. [`Password.verify`] waits, so record the
--- failure before calling it and reset the key if the password is right.
---
--- Memory is bounded: each key holds at most `limit` failure times, and the limiter keeps at most `max_keys` keys.
--- When a new key would pass `max_keys`, the limiter first drops every key whose failures have all aged out. If none
--- has aged out, it drops the eighth of unrefused keys whose newest failures are oldest. A refused key is never
--- dropped, so new keys (made-up account names, many addresses) cannot free it. If fewer than an eighth of keys are
--- unrefused, the limiter is full. Until the first refusal ends, it refuses every key it does not hold (even a client
--- that never failed) and does not keep their failures. Filling the limiter takes about `limit` times `max_keys`
--- failures within a window and locks out every new client for up to a window. A second limiter on another key does
--- not undo that lockout, so set `max_keys` above what a guesser can send in a window.
--- @public

local Clock = require("cosmic.clock")
local Ip = require("cosmic.net.ip")
local Response = require("cosmic.web.response")
local Types = require("cosmic.web.types")

local record Attempts
  --- What [`Attempts.limiter`] takes.
  record Options
    --- The failures one key may have within `window_ns`; the next attempt
    --- is refused. At least 1.
    limit: integer
    --- How long a failure counts, in nanoseconds. At least 1.
    window_ns: integer
    --- The most keys kept at once (10000). At least 1.
    max_keys?: integer
    --- The clock, in nanoseconds ([`Clock.monotonic_ns`]); a test passes
    --- its own. A reading below an earlier one is taken as the earlier.
    now_ns?: function(): integer
  end

  --- Counts the failures of each key: made by [`Attempts.limiter`].
  interface Limiter
    --- The failures one key may have within `window_ns`.
    limit: integer
    --- How long a failure counts, in nanoseconds.
    window_ns: integer
    --- Whether `key` may make an attempt now. Asking records nothing.
    allowed: function(Limiter, key: string): boolean
    --- How long until `key` may make an attempt, in nanoseconds: 0 when
    --- it may now. Asking records nothing.
    wait_ns: function(Limiter, key: string): integer
    --- Records a failed attempt for `key` now. Record only an attempt
    --- that `allowed` let through: one recorded while refused pushes the
    --- refusal later.
    failed: function(Limiter, key: string)
    --- Forgets `key`'s failures, as after a success.
    reset: function(Limiter, key: string)
  end

  --- What [`Attempts.tally`] takes.
  record TallyOptions
    --- How long a key's window lasts, in nanoseconds. At least 1.
    window_ns: integer
    --- The most keys kept at once (10000). At least 1.
    max_keys?: integer
    --- The clock, in nanoseconds ([`Clock.monotonic_ns`]); a test passes
    --- its own. A reading below an earlier one is taken as the earlier.
    now_ns?: function(): integer
  end

  --- What each key counted in its window: made by [`Attempts.tally`].
  interface Tally
    --- How long a key's window lasts, in nanoseconds.
    window_ns: integer
    --- Adds `n`, an integer of at least 0, to `key`'s count, and returns
    --- the count of its window, which stops at `math.maxinteger`. Adding 0
    --- begins no window. Raises for any other `n`.
    add: function(Tally, key: string, n: integer): integer
    --- `key`'s count in its window: 0 where it has none.
    count: function(Tally, key: string): integer
    --- How long until `key`'s window ends, in nanoseconds: 0 where it
    --- has none.
    wait_ns: function(Tally, key: string): integer
  end
end

local DEFAULT_MAX_KEYS <const> = 10000

local class Tracked is Attempts.Limiter
  limit: integer
  window_ns: integer
  max_keys: integer
  clock: function(): integer
  --- The latest reading of `clock`. Any lower reading is raised to this value.
  mut last: integer
  --- Each key's failure times, oldest first; never empty.
  times: mut {string: {integer}}
  --- How many keys `times` holds.
  mut count: integer
  --- When the limiter is full (every kept key refused, `max_keys` of
  --- them), the time the first refusal ends; else at most the last reading.
  mut full_until: integer

  --- The clock, held from going backwards so the times stay in order.
  function tick(self): integer
    local now = math.max(self.clock(), self.last)
    self.last = now
    return now
  end

  --- Forgets `key`, which `times` holds: there is room, so the limiter is
  --- not full.
  function drop(self, key: string)
    self.times[key] = nil
    self.count = self.count - 1
    self.full_until = math.mininteger
  end

  --- `key`'s failure times within the window, oldest first, or nil (and
  --- the key forgotten) when none is left. `now - at` cannot overflow, as
  --- no time is after `now`.
  function live(self, key: string, now: integer): {integer}?
    local list = self.times[key]
    if list == nil then return nil end
    if now - assert(list[1]) < self.window_ns then return list end
    if now - assert(list[#list]) >= self.window_ns then
      self:drop(key)
      return nil
    end
    local kept: mut {integer} = {}
    for _, at in ipairs(list) do
      if now - at < self.window_ns then kept[#kept + 1] = at end
    end
    self.times[key] = kept
    return kept
  end

  --- Brings the key count below `max_keys`. First drops keys that have aged out. If none has, drops the eighth of
  --- unrefused keys whose newest failures are oldest, so a flood of new keys pays for a sweep once every
  --- `max_keys / 8` keys. Never drops a refused key. If fewer than an eighth are unrefused, drops none, sets
  --- `full_until` to when the first refusal ends, and leaves the count at `max_keys`. Without this rule, a guesser
  --- that filled the rest with refused keys could push its own key out with each new key before it is refused.
  function make_room(self, now: integer)
    local keys: mut {string} = {}
    for key in pairs(self.times) do
      keys[#keys + 1] = key
    end
    for _, key in ipairs(keys) do
      self:live(key, now)
    end
    if self.count < self.max_keys then return end
    local newest: mut {string: integer} = {}
    local open: mut {string} = {}
    local soonest = math.maxinteger
    for key, list in pairs(self.times) do
      local first = assert(list[1])
      if #list < self.limit then
        newest[key] = assert(list[#list])
        open[#open + 1] = key
      elseif first > 0 and self.window_ns > math.maxinteger - first then
        -- The refusal ends when the oldest kept failure ages out.
        soonest = math.min(soonest, math.maxinteger)
      else
        soonest = math.min(soonest, first + self.window_ns)
      end
    end
    local eighth = math.max(1, self.max_keys // 8)
    if #open < eighth then
      self.full_until = soonest
      return
    end
    table.sort(open, function(x: string, y: string): boolean
      local nx, ny = assert(newest[x]), assert(newest[y])
      if nx ~= ny then return nx < ny end
      return x < y
    end)
    for i = 1, eighth do
      self:drop(assert(open[i]))
    end
  end

  --- Whether a key the limiter does not hold is refused now, as the
  --- limiter is full.
  function full(self, now: integer): boolean
    return self.count >= self.max_keys and self.full_until > now
  end

  function wait_ns(self, key: string): integer
    local now = self:tick()
    local list = self:live(key, now)
    if list == nil and self:full(now) then return self.full_until - now end
    if list == nil or #list < self.limit then return 0 end
    -- Written so as not to overflow: `now - list[1]` is below the window.
    return self.window_ns - (now - assert(list[1]))
  end

  function allowed(self, key: string): boolean
    return self:wait_ns(key) == 0
  end

  function failed(self, key: string)
    local now = self:tick()
    local list = self:live(key, now)
    local kept: mut {integer} = {}
    if list == nil then
      if self:full(now) then return end
      if self.count >= self.max_keys then self:make_room(now) end
      if self.count >= self.max_keys then return end
      self.count = self.count + 1
    else
      local from = math.max(1, #list - self.limit + 2)
      for i = from, #list do
        kept[#kept + 1] = assert(list[i])
      end
    end
    kept[#kept + 1] = now
    self.times[key] = kept
  end

  function reset(self, key: string)
    if self.times[key] ~= nil then self:drop(key) end
  end
end

--- One key's window of [`Counted`]: when it began, and its count.
local record Window
  start: integer
  mut count: integer
end

local class Counted is Attempts.Tally
  window_ns: integer
  max_keys: integer
  clock: function(): integer
  --- The latest reading of `clock`. Any lower reading is raised to this value.
  mut last: integer
  mut windows: mut {string: Window}
  --- How many keys `windows` holds.
  mut size: integer

  function tick(self): integer
    local now = math.max(self.clock(), self.last)
    self.last = now
    return now
  end

  --- `key`'s window where it has not ended, else nil.
  function live(self, key: string, now: integer): Window?
    local window = self.windows[key]
    if window ~= nil and now - window.start < self.window_ns then return window end
    return nil
  end

  --- Brings the count of keys below `max_keys`: by dropping those whose
  --- windows have ended, else every key.
  function make_room(self, now: integer)
    for key, window in pairs(self.windows) do
      if now - window.start >= self.window_ns then
        self.windows[key] = nil
        self.size = self.size - 1
      end
    end
    if self.size >= self.max_keys then
      self.windows = {}
      self.size = 0
    end
  end

  function add(self, key: string, n: integer): integer
    if math.type(n) ~= "integer" or n < 0 then
      error("attempts: a tally adds an integer of at least 0", 2)
    end
    local now = self:tick()
    local window = self:live(key, now)
    if window == nil and n == 0 then return 0 end
    if window == nil then
      if self.windows[key] == nil then
        if self.size >= self.max_keys then self:make_room(now) end
        self.size = self.size + 1
      end
      window = { start = now, count = 0 }
      self.windows[key] = window
    end
    -- Held at the most an integer holds, so a weight cannot wrap it below the limit.
    window.count = if window.count > math.maxinteger - n then math.maxinteger else window.count + n end
    return window.count
  end

  function count(self, key: string): integer
    local window = self:live(key, self:tick())
    return if window ~= nil then window.count else 0 end
  end

  function wait_ns(self, key: string): integer
    local now = self:tick()
    local window = self:live(key, now)
    return if window ~= nil then self.window_ns - (now - window.start) else 0 end
  end
end

--- `value` when it is an integer of at least 1; raises naming `name`.
local function positive(value: integer, name: string): integer
  if math.type(value) ~= "integer" or value < 1 then
    error(("attempts: %s must be an integer of at least 1"):format(name), 3)
  end
  return value
end

--- Returns a limiter that refuses a key after `opts.limit` failures within `opts.window_ns`, until the oldest failure
--- ages out. See this module's description for choosing the key. Make one per thing limited (login, one-time codes)
--- when the app is built, and share it between requests. `opts` sets how many failures are allowed and for how long.
--- Raises, naming the option, if `limit`, `window_ns` or `max_keys` is not an integer of at least 1.
function Attempts.limiter(opts: Attempts.Options): Attempts.Limiter
  local made: Tracked = {
    limit = positive(opts.limit, "limit"),
    window_ns = positive(opts.window_ns, "window_ns"),
    max_keys = positive(opts.max_keys or DEFAULT_MAX_KEYS, "max_keys"),
    clock = opts.now_ns or Clock.monotonic_ns,
    last = math.mininteger, times = {}, count = 0, full_until = math.mininteger,
  }
  return made
end

--- Returns a tally that counts each key in fixed windows of `opts.window_ns`. Each window begins on the key's first
--- count after its last window ends. Use it for a rate limit that weighs what it counts (bytes, messages), or for
--- "say this once a minute" with one key.
---
--- Counting is O(1), except when a new key would pass `opts.max_keys`. Then the tally drops keys whose windows have
--- ended; if none has, it drops every key. A flood of new keys therefore resets every count, so key on something a
--- client cannot make up, or set `max_keys` above what a client can send in a window. Raises, naming the option, if
--- `window_ns` or `max_keys` is not an integer of at least 1.
function Attempts.tally(opts: Attempts.TallyOptions): Attempts.Tally
  local made: Counted = {
    window_ns = positive(opts.window_ns, "window_ns"),
    max_keys = positive(opts.max_keys or DEFAULT_MAX_KEYS, "max_keys"),
    clock = opts.now_ns or Clock.monotonic_ns,
    last = math.mininteger, windows = {}, size = 0,
  }
  return made
end

--- Returns the key for `req`'s client, for a limit by client address. Uses `req.client`, which honors the app's
--- `trusted_proxy`:
---
--- - an IPv6 address as its /64 ("2001:db8:1:2::/64")
--- - an IPv4-mapped address as its IPv4 address
--- - a loopback or other address as written
--- - "-" for a request with no client
---
---     local wait_ns = login:wait_ns(Attempts.client_key(req))
function Attempts.client_key(req: Types.Request): string
  local client = req.client
  if client == nil then return "-" end
  local bytes = Ip.address(client.host)
  if bytes == nil or Ip.loopback(client.host) then return client.host end
  bytes = Ip.unmapped(bytes)
  if #bytes == 4 then return Ip.text(bytes) end
  local prefix: mut {integer} = {}
  for i = 1, 16 do
    prefix[i] = if i <= 8 then bytes[i]! else 0 end
  end
  return Ip.ipv6_text(prefix) .. "/64"
end

--- Returns a `Retry-After` header value for a wait of `wait_ns`: whole seconds, rounded up, at least 1.
function Attempts.retry_after(wait_ns: integer): string
  return tostring(math.max(1, Clock.ceil(wait_ns, Clock.seconds(1))))
end

--- Returns a 429 problem reply ([`Web.problem`]) with a `Retry-After` header for a wait of `wait_ns`, as returned by
--- [`Attempts.Limiter.wait_ns`]. `wait_ns` is how long until another attempt is allowed, and `detail` is the message
--- for the client. A page that shows a form again can set the status and header on its own reply:
--- `Web.html(page, { status = 429, headers = { ["Retry-After"] = Attempts.retry_after(wait_ns) } })`.
function Attempts.too_many(wait_ns: integer, detail?: string): Types.Response
  local res = Response.problem(429, detail or "Too many failed attempts; try again later.")
  Response.set_header(res, "Retry-After", Attempts.retry_after(wait_ns))
  return res
end

return Attempts
