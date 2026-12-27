--- Passes the sign-in to GitHub of a desktop on ([`cosmic.github_device`]): github.com lets no web page read what its two addresses answer,
--- and this does.
---
---     POST   /login/device/code           a code for the person to enter at GitHub
---     POST   /login/oauth/access_token    the token, once they did, or a new one for a refresh token
---
--- It serves cosmic's own App alone ([`GithubSignIn.CLIENT`]), and holds no secret: what it asks GitHub, anyone may ask from a machine of
--- their own. So it takes the pages of every origin. A token passes through it, and it keeps and logs none.
--- @tree

local Attempts = require("cosmic.web.attempts")
local Clock = require("cosmic.clock")
local Cors = require("cosmic.web.cors")
local GithubSignIn = require("cosmic.agent.github_sign_in")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Web = require("cosmic.web")
local type Github = require("cosmic.github")

local record Relay
  --- What [`Relay.app`] takes.
  record Spec
    --- Sends a request: [`Http.request`] when nil. A test hands its own.
    request?: Github.Request
    --- How many requests a network may make in a minute: 60 when nil. Who waits for the person asks 12 times.
    minute?: integer
  end
end

--- What each address takes, and which kinds of grant.
local FIELDS <const>: {string: {string}} = {
  ["/login/device/code"] = {},
  ["/login/oauth/access_token"] = { "grant_type", "device_code", "refresh_token" },
}
local GRANTS <const>: {string: boolean} = { ["urn:ietf:params:oauth:grant-type:device_code"] = true, refresh_token = true }
--- The most bytes that a request and an answer have.
local MOST <const> = 16 * 1024

--- An error in the form of GitHub's own, which the desktop shows.
local function refuse(status: integer, why: string): Web.Response
  return Web.json({ error = why }, { status = status })
end

--- The app of the relay.
function Relay.app(spec: Relay.Spec): Web.App
  local send: Github.Request = spec.request or Http.request
  local requests = Attempts.tally{ window_ns = Clock.minutes(1) }
  local routes: mut {Web.Route} = {}
  for path, fields in pairs(FIELDS) do
    routes[#routes + 1] = Web.post(path, function(req: Web.Request): Web.Response
      if requests:add(Attempts.client_key(req), 1) > (spec.minute or 60) then
        return refuse(429, "too many requests: wait a minute")
      end
      local body, _ = req:bytes()
      local asked = if body ~= nil then Json.decode_object(body) else nil end
      if asked == nil then return refuse(400, "the body is no JSON object") end
      if asked["client_id"] ~= GithubSignIn.CLIENT then
        return refuse(400, "this signs in by cosmic's own App alone")
      end
      local grant = Json.string_of(asked["grant_type"])
      if #fields > 0 and not (grant ~= nil and GRANTS[grant] == true) then
        return refuse(400, "no such grant")
      end
      local passed: mut {string: Json.Value} = { client_id = GithubSignIn.CLIENT }
      for _, name in ipairs(fields) do
        local value = Json.string_of(asked[name])
        if value ~= nil then passed[name] = value end
      end
      local got, _ = send("POST", "https://github.com" .. path, { timeout_ns = Clock.seconds(20), body = assert(Json.encode(passed)), follow = false,
        -- github.com has no hybrid key exchange yet.
        classical = true, max_bytes = MOST,
        headers = { Accept = "application/json", ["Content-Type"] = "application/json", ["User-Agent"] = "cosmic" } })
      if got == nil then return refuse(502, "GitHub did not answer") end
      return Web.text(got.body, { status = got.status, headers = { ["Content-Type"] = "application/json" } })
    end, { body_limit = MOST })
  end
  return Web.app{
    routes = routes,
    middleware = {
      function(inner: Web.Handler): Web.Handler
        return function(req: Web.Request): Web.Response
          local res = inner(req)
          Web.set_header(res, "Cache-Control", "no-store")
          Web.set_header(res, "X-Content-Type-Options", "nosniff")
          return res
        end
      end,
      Cors.middleware{ allow_origins = { "*" }, allow_methods = { "POST" }, allow_headers = { "Content-Type", "User-Agent" }, max_age_seconds = 86400 },
    },
    trusted_proxy = { "loopback" },
    trailing_slash = "strict",
    builtin = false,
  }
end

return Relay
