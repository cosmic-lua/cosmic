--- Limits failed attempts, such as wrong passwords or one-time codes, for
--- a [`cosmic.web`] app: after `limit` failures for one key within
--- `window_ns`, that key is refused until the oldest of them is
--- `window_ns` old. It lives in memory, so a restart forgets it, and each
--- process of an app keeps its own.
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
--- - **One key for everything** (`"login"`) stops a guesser however many
---   addresses it has, but anyone can lock everyone out by failing
---   `limit` times a window. It fits an app with a few known users and a
---   second way in.
--- - **The client's address** ([`Attempts.client_key`]) locks out the
---   guesser alone, but one with many addresses gets `limit` tries from
---   each. An IPv6 client counts by its /64, which one host commonly
---   holds whole, so `req.client.host` is no key: it gives such a host
---   `limit` tries from each of its addresses. All clients of one /64 (a
---   home or office network) then share one count. Behind a proxy every request
---   comes from the proxy's address, one key for everyone, unless the app's
---   `trusted_proxy` names the proxy, whose `X-Forwarded-For` then gives
---   the client.
--- - **The account name** limits guesses at one account from anywhere,
---   and lets anyone lock that account out.
---
--- Keys can be combined: check an address key and an account key, and
--- record a failure under both.
---
--- Asking ([`Attempts.Limiter.wait_ns`], `allowed`) is a check, not a
--- reservation: requests that wait on the run between asking and
--- `failed` (reading a body, a network call) each see the count from
--- before the others failed. Read the input first, then ask, check the
--- secret and record, with no wait in between.
---
--- Memory is bounded: a key holds at most `limit` times, and at most
--- `max_keys` keys are kept. A new key that would pass `max_keys` first
--- drops every key whose failures have all aged out, then, if none has,
--- the eighth of them whose newest failures are oldest, of those not
--- refused. A refused key is never dropped, so new keys (made-up account
--- names, many addresses) cannot free it. Where fewer than an eighth are
--- not refused, the limiter is full: every key it does not hold is
--- refused too, a client that never failed among them, and its failures
--- are not kept, until the first refusal ends. Filling it takes about
--- `limit` times `max_keys` failures within a window, and locks out every
--- new client for up to a window, which a second limiter on another key
--- does not undo: raise `max_keys` past what a guesser can send in a
--- window.
--- @public

local Clock = require("cosmic.clock")
local Ip = require("internal.cosmic.ip")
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
  --- The latest reading of `clock`, which a reading below it is raised to.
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

  --- Brings the count of keys below `max_keys`: by dropping those that
  --- have aged out, else the eighth of them whose newest failures are
  --- oldest, of those not refused, so a flood of new keys pays for a sweep
  --- once in `max_keys / 8` of them. A refused key is never dropped, and
  --- where fewer than that eighth are not refused, none is: a guesser that
  --- filled the rest with refused keys would otherwise push its own key
  --- out with each new one, before it is refused. Then sets `full_until`
  --- to when the first refusal ends and leaves the count at `max_keys`.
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
  --- The latest reading of `clock`, which a reading below it is raised to.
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

--- A limiter that refuses a key after `opts.limit` failures within
--- `opts.window_ns`, until the oldest of them ages out: see this module's
--- description for choosing the key. Make one per thing limited (login,
--- one-time codes), when the app is built, and share it between requests.
--- Raises, naming the option, for a limit, window or `max_keys` that is
--- not an integer of at least 1.
--- @param opts Attempts.Options How many failures, and for how long
--- @return Attempts.Limiter The limiter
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

--- A count for each key in fixed windows of `opts.window_ns`, each begun
--- by the key's first count after its last window ended: a rate limit
--- that weighs what it counts (bytes, messages), or "say this once a
--- minute" with one key. A count is O(1) but for a new key past
--- `opts.max_keys` keys, which sweeps them: it drops those whose windows
--- have ended, and, where none has, every key, so a flood of new keys starts every count
--- over; key what is limited by something a client cannot make up, or
--- raise `max_keys` past what one can send in a window. Raises, naming
--- the option, for a window or `max_keys` that is not an integer of at
--- least 1.
--- @param opts Attempts.TallyOptions The window, and how many keys
--- @return Attempts.Tally The tally
function Attempts.tally(opts: Attempts.TallyOptions): Attempts.Tally
  local made: Counted = {
    window_ns = positive(opts.window_ns, "window_ns"),
    max_keys = positive(opts.max_keys or DEFAULT_MAX_KEYS, "max_keys"),
    clock = opts.now_ns or Clock.monotonic_ns,
    last = math.mininteger, windows = {}, size = 0,
  }
  return made
end

--- The key of `req`'s client, for a limit by client address: an IPv6
--- address by its /64 ("2001:db8:1:2::/64"), an IPv4-mapped one as its
--- IPv4 address, a loopback or other address as it is written, and "-"
--- for a request with no client. The address is `req.client`'s, which
--- honors the app's `trusted_proxy`.
---
---     local wait_ns = login:wait_ns(Attempts.client_key(req))
--- @param req Types.Request The request
--- @return string The key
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

--- A `Retry-After` value for a wait of `wait_ns`: whole seconds, rounded
--- up, at least 1.
--- @param wait_ns integer The wait, in nanoseconds
--- @return string The header's value
function Attempts.retry_after(wait_ns: integer): string
  return tostring(math.max(1, Clock.ceil(wait_ns, Clock.seconds(1))))
end

--- A 429 problem reply ([`Web.problem`]) with `Retry-After` for a wait of
--- `wait_ns`, as [`Attempts.Limiter.wait_ns`] returns it. A page that
--- shows a form again instead sets the status and header on its own reply:
--- `Web.html(page, { status = 429, headers = { ["Retry-After"] =
--- Attempts.retry_after(wait_ns) } })`.
--- @param wait_ns integer How long until another attempt is allowed
--- @param detail string | nil What to tell the client
--- @return Types.Response The reply
function Attempts.too_many(wait_ns: integer, detail?: string): Types.Response
  local res = Response.problem(429, detail or "Too many failed attempts; try again later.")
  Response.set_header(res, "Retry-After", Attempts.retry_after(wait_ns))
  return res
end

return Attempts
