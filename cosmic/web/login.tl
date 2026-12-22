--- What the login middlewares, [`Web.oidc`] and [`Web.passkeys`], both need, written once: the one rule of a
--- secure URL, the `next` a login goes back to, a path option and a clock.
--- A fix to a security rule here is made for both.

local Clock = require("cosmic.clock")
local Response = require("cosmic.web.response")
local type Session = require("cosmic.web.session")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Login
  --- The session key [`Web.oidc`] keeps who logged in under.
  OIDC: string
  --- The session key [`Web.passkeys`] keeps who logged in under.
  PASSKEY: string
end

Login.OIDC = "_oidc"
Login.PASSKEY = "_passkey"

--- The longest `next` a login keeps, in bytes; a longer one goes to "/".
--- A login keeps it in the signed session cookie, beside up to four
--- other logins under way, within the cookie's 3800 bytes.
local MAX_NEXT <const> = 512

--- The parts of `url` where it is https or http to this machine
--- ([`Url.secure`]; `browser` where a browser, not this program, goes to
--- it), or nil.
function Login.secure(url: string, browser: boolean): Url.Parts?
  local parts, _ = Url.parse(url)
  if parts == nil or not Url.secure(parts, browser) then return nil end
  return parts
end

--- The local path the query of `req` names as `next`, where it names one
--- of at most `MAX_NEXT` bytes; "/" for any other.
function Login.next_of(req: Types.Request): string
  local query, _ = req:query()
  local asked = if query ~= nil then Url.query_first(query, "next") else nil end
  if asked ~= nil and #asked > MAX_NEXT then return "/" end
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

--- The clock of a login, in seconds: `now`, a test's, or the system's.
function Login.clock(now?: function(): integer): function(): integer
  return now or function(): integer return Clock.now_ns() // 1000000000 end
end

return Login
