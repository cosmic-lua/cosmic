--- @public
--- Signs in to GitHub by the code of a GitHub App (its device flow, [`cosmic.github_device`]), so that `cosmic agent`
--- pushes branches and opens pull requests as the person, with no token to make by hand. The App's client id is all that is
--- needed: it is no secret, and [`GithubSignIn.CLIENT`] is that of cosmic's own App. What the sign-in gives is kept as one text beside the API keys ([`cosmic.agent.keys`]), with the
--- client id. A token lasts 8 hours, and [`GithubSignIn.fresh`] makes the next one; where the App's setting "Expire user
--- authorization tokens" is off, it does not end.
---
---     local kept = assert(GithubSignIn.ask(GithubSignIn.CLIENT, { timeout_ns = Clock.seconds(30) }, function(code: string, url: string)
---       print("Enter " .. code .. " at " .. url)
---     end))
---     local now = assert(GithubSignIn.fresh(kept, { timeout_ns = Clock.seconds(30) }))
---     print(#now.token, now.kept ~= kept)
---
--- No failure names a token or the code that the program asks with.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local GithubDevice = require("cosmic.github_device")
local Http = require("cosmic.http")
local Json = require("cosmic.json")

local record GithubSignIn
  --- A token to use now.
  record Fresh
    --- What requests to GitHub carry.
    token: string
    --- What to keep from now on: another text than before where the token is a new one, as what makes one serves once.
    kept: string
  end
  --- The client id of cosmic's App, which may read and write contents and pull requests where it is installed.
  CLIENT: string
  --- Where a person chooses the repositories of that App.
  INSTALL: string
end

GithubSignIn.CLIENT = "Iv23liCPmlDYIj5DvZkK"
GithubSignIn.INSTALL = "https://github.com/apps/use-cosmic-as/installations/new"

local refuse <const> = Failure.refuser("github")

--- How long a token must last yet to be used for a run, in seconds. Not more, as to make a new one ends the old one, which
--- another run may hold; nor less, as a run keeps the one that it began with.
local LEFT <const> = 60 * 60

--- `token` of the App `client`, as it is kept.
local function kept_as(client: string, token: GithubDevice.Token): (string) | (nil, Failure)
  return Json.encode({ client = client, token = GithubDevice.encode(token) })
end

--- Whether `text` has the form of an App's client id: letters, digits and dots.
function GithubSignIn.is_client(text: string): boolean
  return #text >= 8 and #text <= 100 and text:find("^[%w.]+$") ~= nil
end

--- The client id of the App that `kept`, what [`GithubSignIn.ask`] gave, was signed in by; nil where it is no sign-in.
function GithubSignIn.client(kept: string): string?
  local held, _ = Json.decode_object(kept)
  return Json.string_of(held and held["client"])
end

--- Signs in by the App whose client id is `client`: `show` is given the code and the page where the person enters it, and
--- this waits until they have, or the code ends, 15 minutes later. `goes_on` is asked before and after each look at whether they
--- have, and its failure ends the wait. Returns the text to keep.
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
    -- A request that did not get through, or came too soon after others, is made again: the person may be at the page.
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

--- The token of `kept` where it serves a run that begins at `now` (Unix seconds; the time where nil), as it is.
function GithubSignIn.lasting(kept: string, now?: integer): string?
  local held, _ = Json.decode_object(kept)
  local token = GithubDevice.decode(Json.string_of(held and held["token"]) or "")
  return if token == nil or GithubDevice.stale(token, now, LEFT) then nil else token.token end
end

--- A token of `kept`, the text that [`GithubSignIn.ask`] gave, to use at `now` (Unix seconds; the time where nil): the one
--- it holds where that lasts an hour yet, else a new one. A new one uses up what `kept` held to make it with, so ask for
--- it while no other process can ([`Keys.change`]), and keep its `kept` before it is used.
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
    -- It may last a while yet.
    if not GithubDevice.stale(token, now, 60) then return { token = token.token, kept = kept } end
    return nil, why
  end
  local text, bad = kept_as(client, made)
  if text == nil then return nil, bad end
  return { token = made.token, kept = text }
end

return GithubSignIn
