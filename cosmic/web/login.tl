--- Shared helpers for [`Web.oidc`] and [`Web.passkeys`]: pending logins in a session, the secure URL check, the
--- `next` return path, path option validation, a clock, and [`Login.require`], which accepts either login. A security
--- fix here applies to both middlewares.

local Clock = require("cosmic.clock")
local Identities = require("cosmic.web.identity")
local Json = require("cosmic.json")
local Request = require("cosmic.web.request")
local Response = require("cosmic.web.response")
local type Session = require("cosmic.web.session")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Login
  --- The session key where [`Web.oidc`] stores the logged-in user.
  OIDC: string
  --- The session key where [`Web.passkeys`] stores the logged-in user.
  PASSKEY: string
  --- SQLite JSON paths to the logged-in user in a session's values: the ID token's `sub` and the passkey's user
  --- handle in base64url. A store finds sessions by these alongside the app's own binding, so no login or logout can
  --- leave them out of step with who is logged in.
  SUBJECT_PATHS: {string}
  --- The key where [`Web.oidc`] stores its login path, for [`Login.require`].
  PATH: Types.Key<string>

  --- Which login method [`Login.require`] accepts.
  enum By
    "oidc"
    "passkey"
  end

  --- Pending login entries stored under one session key, keyed by the text a response names (such as a `state` or
  --- challenge). A session holds at most `MAX_PENDING` unexpired entries per key, one per tab. Entries across all
  --- keys fit in `MAX_PENDING_BYTES`, except the newest entry, which is always kept.
  interface Pending
    --- The session's key.
    key: string
    --- How long a pending entry lasts, in seconds. It lapses at its `at` plus this value.
    seconds: integer
    --- Stores `entry` under `name` with timestamp `t` as its `at`. Drops the oldest entries if the session would
    --- exceed its limits.
    begin: function(self: Pending, session: Session.Handle, name: string, entry: mut {string: Json.Value}, t: integer)
    --- Returns the pending entry for `name` if it has not expired at time `t`, or nil.
    find: function(self: Pending, session: Session.Handle, name: string, t: integer): {string: Json.Value}?
    --- Removes the pending entry for `name` and any entries expired at time `t`.
    spend: function(self: Pending, session: Session.Handle, name: string, t: integer)
  end
end

Login.OIDC = "_oidc"
Login.PASSKEY = "_passkey"
Login.SUBJECT_PATHS = { "$." .. Login.OIDC .. ".claims.sub", "$." .. Login.PASSKEY .. ".user" }
Login.PATH = Request.key("login.path")

--- Maximum pending entries per session key; older entries are dropped.
local MAX_PENDING <const> = 4
--- Maximum total JSON bytes of pending entries across all keys in a session. In base64, this is 2000 of the 3800
--- bytes a signed session cookie allows, leaving room for the logged-in user and app data.
local MAX_PENDING_BYTES <const> = 1500
--- Pending stores created by [`Login.pending`], keyed by session key.
local ALL_PENDING: mut {string: Login.Pending} = {}

--- Maximum length of `next` in JSON bytes; a longer path falls back to "/". A pending login stores `next` in the
--- session, which may be a signed cookie.
local MAX_NEXT <const> = 512

--- Parses `url` and returns its parts if it is https or http to this machine ([`Url.secure`]), or nil. Set `browser`
--- to true when a browser, not this program, visits the URL.
function Login.secure(url: string, browser: boolean): Url.Parts?
  local parts, _ = Url.parse(url)
  if parts == nil or not Url.secure(parts, { browser = browser }) then return nil end
  return parts
end

--- Returns the `next` query parameter of `req` if it is a local path of at most `MAX_NEXT` JSON bytes, or "/"
--- otherwise.
function Login.next_of(req: Types.Request): string
  local query, _ = req:query()
  local asked = if query ~= nil then Url.query_first(query, "next") else nil end
  if asked == nil then return "/" end
  -- Nil for text that is not UTF-8, which the session could not keep.
  local held, _ = Json.encode(asked)
  if held == nil or #held - 2 > MAX_NEXT then return "/" end
  return Response.safe_next(asked, "/")
end

--- Returns `value` (or `default` if nil) after checking that it is a local path with no query. Raises at the
--- middleware's caller if invalid, with `what` (such as "web: oidc: login_path") naming the option.
function Login.path(value: string?, default: string, what: string): string
  local path = value or default
  if not Response.local_path(path) or path:find("?", 1, true) ~= nil then
    error(what .. " must be a local path with no query", 3)
  end
  return path
end

--- Clears both OIDC and passkey login keys from `session` before a new login replaces them, since the two may be
--- different users. The login also regenerates the session: a merging store does not remove a key this request never
--- saw, but the new ID leaves it behind.
function Login.forget(session: Session.Handle)
  session:delete(Login.OIDC)
  session:delete(Login.PASSKEY)
end

--- Returns the unexpired pending entries in `session` under `pending.key` at time `t`, keyed by name.
local function under_way(pending: Login.Pending, session: Session.Handle, t: integer): mut {string: {string: Json.Value}}
  local out: mut {string: {string: Json.Value}} = {}
  local value = session:get(pending.key)
  if value == nil then return out end
  local object, _ = Json.to_object(value)
  for name, entry in pairs(object or {}) do
    local each, _ = Json.to_object(entry)
    if each ~= nil then
      local at = each["at"]
      if at is integer and at <= t and t - at < pending.seconds then out[name] = each end
    end
  end
  return out
end

--- What [`Login.pending`] makes.
local class Held is Login.Pending
  function begin(self, session: Session.Handle, name: string, entry: mut {string: Json.Value}, t: integer)
    local held = under_way(self, session, t)
    local names: mut {string} = {}
    for each in pairs(held) do
      names[#names + 1] = each
    end
    local function at_of(each: string): integer
      local at = (held[each] or {})["at"]
      return if at is integer then at else 0 end
    end
    table.sort(names, function(a: string, b: string): boolean
      local at_a, at_b = at_of(a), at_of(b)
      return if at_a ~= at_b then at_a < at_b else a < b end
    end)
    entry["at"] = t
    held[name] = entry
    local others = 0
    for key, other in pairs(ALL_PENDING) do
      if key ~= self.key then
        -- Drop expired entries under other keys too, so they do not take room from this one.
        local live = under_way(other, session, t)
        if next(live) ~= nil then
          others = others + #assert(Json.encode(live))
          session:set(key, live)
        elseif session:get(key) ~= nil then
          session:delete(key)
        end
      end
    end
    for i, oldest in ipairs(names) do
      if #names - i + 2 <= MAX_PENDING and others + #assert(Json.encode(held)) <= MAX_PENDING_BYTES then
        break
      end
      held[oldest] = nil
    end
    session:set(self.key, held)
  end

  function find(self, session: Session.Handle, name: string, t: integer): {string: Json.Value}?
    return under_way(self, session, t)[name]
  end

  function spend(self, session: Session.Handle, name: string, t: integer)
    local held = under_way(self, session, t)
    held[name] = nil
    session:set(self.key, if next(held) == nil then nil else held end)
  end
end

--- Returns a handle for pending entries that a session holds at `key`, each for `seconds`.
function Login.pending(key: string, seconds: integer): Login.Pending
  local held: Held = { key = key, seconds = seconds }
  ALL_PENDING[key] = held
  return held
end

--- Middleware that requires a login: see [`Web.require_login`].
function Login.require(by?: Login.By): Types.Middleware
  if by ~= nil and by ~= "oidc" and by ~= "passkey" then
    error("web: require_login: by is \"oidc\" or \"passkey\", not " .. tostring(by), 2)
  end
  return function(inner: Types.Handler): Types.Handler
    return function(req: Types.Request): Types.Response
      if (by ~= "passkey" and req:get(Identities.OIDC) ~= nil) or
          (by ~= "oidc" and req:get(Identities.PASSKEY) ~= nil) then
        return inner(req)
      end
      local login_path = if by ~= "passkey" then req:get(Login.PATH) else nil end
      if login_path ~= nil and (req.method == "GET" or req.method == "HEAD") and
          req:accepts({ "text/html", "application/json" }) == "text/html" then
        local here = req.path .. (if req.query_string ~= "" then "?" .. req.query_string else "" end)
        return Response.redirect(login_path .. "?" .. Url.encode_query({ { name = "next", value = here } }))
      end
      return Response.problem(401, "this needs a login")
    end
  end
end

--- Returns a clock function in seconds: `now` if given (for tests), or the system clock.
function Login.clock(now?: function(): integer): function(): integer
  return now or function(): integer return Clock.now_ns() // 1000000000 end
end

return Login
