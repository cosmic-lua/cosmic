--- @public
--- Signs in to GitHub through a GitHub App's device flow ([`cosmic.github_device`]). This lets `cosmic agent` push
--- branches and open pull requests as the user without creating a token by hand.
---
--- Only the App's client id is needed; it is not a secret, and [`GithubSignIn.CLIENT`] is cosmic's own App. The
--- sign-in result is stored with the client id as a single string beside the API keys ([`cosmic.agent.keys`]). A
--- token lasts 8 hours, and [`GithubSignIn.fresh`] refreshes it. If the App's setting "Expire user authorization
--- tokens" is off, the token does not expire.
---
---     local kept = assert(GithubSignIn.ask(GithubSignIn.CLIENT, { timeout_ns = Clock.seconds(30) }, function(code: string, url: string)
---       print("Enter " .. code .. " at " .. url)
---     end))
---     local now = assert(GithubSignIn.fresh(kept, { timeout_ns = Clock.seconds(30) }))
---     print(#now.token, now.kept ~= kept)
---
--- No failure includes a token or the sign-in code.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local GithubDevice = require("cosmic.github_device")
local Http = require("cosmic.http")
local Json = require("cosmic.json")

local record GithubSignIn
  --- A token to use now.
  record Fresh
    --- The token sent with GitHub requests.
    token: string
    --- The updated sign-in state to store. Differs from the previous value when the token was refreshed, because each
    --- refresh token works only once.
    kept: string
  end
  --- The client id of cosmic's App, which may read and write contents and pull requests where it is installed.
  CLIENT: string
  --- URL where a user chooses which repositories the App can access.
  INSTALL: string
end

GithubSignIn.CLIENT = "Iv23liCPmlDYIj5DvZkK"
GithubSignIn.INSTALL = "https://github.com/apps/use-cosmic-as/installations/new"

local refuse <const> = Failure.refuser("github")

--- Minimum remaining lifetime for a token to be used in a run, in seconds. Larger values refresh too often and
--- invalidate tokens held by other runs; smaller values risk expiry because a run keeps its starting token.
local LEFT <const> = 60 * 60

--- Encodes `client` and `token` in the stored sign-in format.
local function kept_as(client: string, token: GithubDevice.Token): (string) | (nil, Failure)
  return Json.encode({ client = client, token = GithubDevice.encode(token) })
end

--- Returns true if `text` has the form of an App client id: letters, digits, and dots.
function GithubSignIn.is_client(text: string): boolean
  return #text >= 8 and #text <= 100 and text:find("^[%w.]+$") ~= nil
end

--- Returns the App client id from `kept` (the string returned by [`GithubSignIn.ask`]), or nil if `kept` is not a
--- sign-in.
function GithubSignIn.client(kept: string): string?
  local held, _ = Json.decode_object(kept)
  return Json.string_of(held and held["client"])
end

--- Signs in with the App `client` and returns the sign-in string to store. Calls `show` with the code and
--- verification URL, then waits until the user completes sign-in or the code expires (15 minutes). Calls `goes_on`
--- before and after each poll; if it fails, the wait ends.
function GithubSignIn.ask(client: string, opts: GithubDevice.Options, show: function(code: string, url: string),
                          goes_on?: function(): (true) | (nil, Failure)): (string) | (nil, Failure)
  local code, why = GithubDevice.start(client, opts)
  if code == nil then return nil, why end
  show(code.user_code, code.verification_uri)
  local ends = Clock.monotonic_ns() + Clock.seconds(code.expires_in_seconds)
  local every = math.max(1, code.interval_seconds)
  local lost: Failure? = nil
  while Clock.monotonic_ns() < ends do
    local slept, cancelled = Clock.sleep(Clock.seconds(every))
    if slept == nil then return nil, cancelled end
    if goes_on ~= nil then
      local on, given_up = goes_on()
      if on == nil then return nil, given_up end
    end
    -- Retry failed or rate-limited requests, because the user may already be on the verification page.
    local reached = true
    local got, refused = GithubDevice.poll(client, code.device_code, { ...opts,
      request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        local reply, unsent = (opts.request or Http.request)(method, url, how)
        reached = reply ~= nil and reply.status < 500 and reply.status ~= 429
        if reply == nil then return nil, unsent end
        return reply
      end })
    lost = refused
    if goes_on ~= nil then
      local on, given_up = goes_on()
      if on == nil then return nil, given_up end
    end
    if got ~= nil then
      local token = got.token
      if token ~= nil then return kept_as(client, token) end
      every = math.max(every, got.interval_seconds or 0)
    elseif reached then
      return nil, refused
    end
  end
  return refuse("the code expired: start again" .. (if lost ~= nil then "; the last request failed: " .. tostring(lost) else "" end))
end

--- Returns the token from `kept` if it is still valid for a run starting at `now` (Unix seconds, or the current time
--- if nil), or nil otherwise.
function GithubSignIn.lasting(kept: string, now?: integer): string?
  local held, _ = Json.decode_object(kept)
  local token = GithubDevice.decode(Json.string_of(held and held["token"]) or "")
  return if token == nil or GithubDevice.stale(token, now, LEFT) then nil else token.token end
end

--- Returns a token from `kept` (returned by [`GithubSignIn.ask`]) for use at `now` (Unix seconds, or the current time
--- if nil). Reuses the stored token if it has at least an hour left; otherwise refreshes it. Refreshing consumes the
--- refresh token in `kept`, so call this while no other process can ([`Keys.change`]) and save the returned `kept`
--- before using the token.
function GithubSignIn.fresh(kept: string, opts: GithubDevice.Options, now?: integer): (GithubSignIn.Fresh) | (nil, Failure)
  local held, _ = Json.decode_object(kept)
  local client = Json.string_of(held and held["client"])
  local token = GithubDevice.decode(Json.string_of(held and held["token"]) or "")
  if client == nil or token == nil then return refuse("what is kept is no sign-in") end
  if not GithubDevice.stale(token, now, LEFT) then return { token = token.token, kept = kept } end
  local again = token.refresh
  if again == nil then return refuse("the sign-in has ended") end
  local made, why = GithubDevice.refresh(client, again, opts, now)
  if made == nil then
    -- Fall back to the current token if it still has time left.
    if not GithubDevice.stale(token, now, 60) then return { token = token.token, kept = kept } end
    return nil, why
  end
  local text, bad = kept_as(client, made)
  if text == nil then return nil, bad end
  return { token = made.token, kept = text }
end

return GithubSignIn
