--- What the login middlewares, [`Web.oidc`] and [`Web.passkeys`], both need, written once: the logins under way in a
--- session, the one rule of a secure URL, the `next` a login goes back to, a path option and a clock; and
--- [`Login.require`], which takes a login of either.
--- A fix to a security rule here is made for both.

local Clock = require("cosmic.clock")
local Identities = require("cosmic.web.identity")
local Json = require("cosmic.json")
local Request = require("cosmic.web.request")
local Response = require("cosmic.web.response")
local type Session = require("cosmic.web.session")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Login
  --- The session key [`Web.oidc`] keeps who logged in under.
  OIDC: string
  --- The session key [`Web.passkeys`] keeps who logged in under.
  PASSKEY: string
  --- Where a session's values say who each login logged in, as SQLite's JSON paths: the ID token's `sub`, and the
  --- passkey's user handle in base64url. A store finds sessions by these, beside the app's own binding, so that no login
  --- or logout can leave them out of step with who is logged in.
  SUBJECT_PATHS: {string}
  --- The key [`Web.oidc`] keeps its login path under, for [`Login.require`].
  PATH: Types.Key<string>

  --- Whose login [`Login.require`] takes.
  enum By
    "oidc"
    "passkey"
  end

  --- What a session holds under way at one of its keys, each entry by the text that a response to it names: a
  --- `state`, a challenge. A session holds at most `MAX_PENDING` at a key, one a tab, and none that has lapsed.
  --- Those at all its keys together fit in `MAX_PENDING_BYTES`, but for the newest, which is always kept.
  interface Pending
    --- The session's key.
    key: string
    --- How long one may take, in seconds: it lapses at its `at` and this.
    seconds: integer
    --- Keeps `entry` under way as `name` from the time `t`, its `at`; the oldest go
    --- where the session would hold more than its most.
    begin: function(self: Pending, session: Session.Handle, name: string, entry: mut {string: Json.Value}, t: integer)
    --- What is under way as `name` at the time `t`, or nil.
    find: function(self: Pending, session: Session.Handle, name: string, t: integer): {string: Json.Value}?
    --- Removes what is under way as `name`, and what has lapsed at the time `t`.
    spend: function(self: Pending, session: Session.Handle, name: string, t: integer)
  end
end

Login.OIDC = "_oidc"
Login.PASSKEY = "_passkey"
Login.SUBJECT_PATHS = { "$." .. Login.OIDC .. ".claims.sub", "$." .. Login.PASSKEY .. ".user" }
Login.PATH = Request.key("login.path")

--- The most a session holds under way at a key: the oldest goes.
local MAX_PENDING <const> = 4
--- The most bytes a session holds under way at all of its keys, as JSON. In base64 they are 2000 of the 3800 bytes a
--- signed session cookie may have, which leaves the rest to who is logged in and to what the app keeps.
local MAX_PENDING_BYTES <const> = 1500
--- What [`Login.pending`] made, by key.
local ALL_PENDING: mut {string: Login.Pending} = {}

--- The longest `next` a login keeps, in bytes of JSON; a longer one goes to "/".
--- A login under way keeps it in the session, which may be a signed cookie.
local MAX_NEXT <const> = 512

--- The parts of `url` where it is https or http to this machine
--- ([`Url.secure`]; `browser` where a browser, not this program, goes to
--- it), or nil.
function Login.secure(url: string, browser: boolean): Url.Parts?
  local parts, _ = Url.parse(url)
  if parts == nil or not Url.secure(parts, { browser = browser }) then return nil end
  return parts
end

--- The local path the query of `req` names as `next`, where it names one
--- of at most `MAX_NEXT` bytes as JSON; "/" for any other.
function Login.next_of(req: Types.Request): string
  local query, _ = req:query()
  local asked = if query ~= nil then Url.query_first(query, "next") else nil end
  if asked == nil then return "/" end
  -- Nil for text that is not UTF-8, which the session could not keep.
  local held, _ = Json.encode(asked)
  if held == nil or #held - 2 > MAX_NEXT then return "/" end
  return Response.safe_next(asked, "/")
end

--- A path option `value`, `default` when nil, checked to be a local path
--- with no query. Raises at the caller of the middleware that calls it,
--- with `what` ("web: oidc: login_path") naming the option.
function Login.path(value: string?, default: string, what: string): string
  local path = value or default
  if not Response.local_path(path) or path:find("?", 1, true) ~= nil then
    error(what .. " must be a local path with no query", 3)
  end
  return path
end

--- Forgets who `session` says logged in, by either way, for a login that
--- takes their place: the two may be different people. The login
--- regenerates the session too: a key this request never saw is not
--- removed from a store that merges, but the new id leaves it behind.
function Login.forget(session: Session.Handle)
  session:delete(Login.OIDC)
  session:delete(Login.PASSKEY)
end

--- What `session` holds under way at `pending.key` at the time `t`, by name, what has lapsed left out.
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
        -- What has lapsed there goes too, rather than take room from this one.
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

--- What a session holds under way at `key`, each for `seconds`.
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

--- The clock of a login, in seconds: `now`, a test's, or the system's.
function Login.clock(now?: function(): integer): function(): integer
  return now or function(): integer return Clock.now_ns() // 1000000000 end
end

return Login
