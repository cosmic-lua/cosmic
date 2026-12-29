--- The sign-in of a person to a service, which a program of a machine makes and gets no token of ([`Machine.Service`] of [`cosmic.machine`]). The requests
--- of the programs to the hosts of the service end in the machine ([`internal.cosmic.machine_keys`]), and [`SignIn.first`] sees
--- each of them. It makes a request for a token itself, keeps the token, and answers with the token's name.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Credential = require("internal.cosmic.relay_credential")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Url = require("cosmic.url")

--- How long before its end a token is renewed, and the time between two tries, in ms.
local EARLY <const>, AGAIN <const> = 300000, 60000
--- How long a code lasts if the service does not say it, in seconds.
local LASTS <const> = 900
--- How long a service may take to answer.
local ANSWER_NS <const> = Clock.seconds(30)
--- The maximum size in bytes of a request for a token.
local MOST <const> = 16 * 1024
--- How the name begins that a program gets in place of a device code.
local DEVICE <const> = "code:"

--- What the client stores, as JSON.
local record Kept
  --- The token that the service gave, which is not the key for the host any more if the person typed one.
  token?: string
  --- The token that makes a new one.
  refresh?: string
  --- When the token ends, in ms since 1970; nil if it does not.
  ends?: integer
  --- The id of the program at the service that asked for the token.
  client?: string
  --- The answer with the code of the sign-in that waits for the person, as JSON.
  asked?: string
  --- When that code ends, in ms since 1970.
  asked_until?: integer
end

local KEPT <const> = Shape.record_of("Kept")

--- A service, as the client names it.
local record Service
  name: string
  host: string
  code: string
  token: string
  state?: string
end

local record Spec
  --- The PEM of what the certificates of the service are verified against.
  trust: string
  --- Returns the key for a host now.
  key: function(host: string): string?
  --- Keeps `key` for the host, or none with nil, and has the client store it with `state`.
  keep: function(host: string, state: string, key?: string): (true) | (nil, Failure)
end

local function now_ms(): integer
  return Clock.now_ns() // 1000000
end

--- Returns `value` as an answer.
local function says(status: integer, value: {string: Json.Value}): Credential.Answer
  return { status = status, body = assert(Json.encode(value)) }
end

--- Returns the parts of `said`, an answer without a token, that a program needs.
local function refusal(said: {string: Json.Value}): Credential.Answer
  local out: mut {string: Json.Value} = { error = Json.string_of(said["error"]) or "the answer is not complete" }
  for _, name in ipairs({ "error_description", "interval" }) do
    local value = said[name]
    if value ~= nil then out[name] = value end
  end
  return says(400, out)
end

--- Returns the answer `said`, whose code ends at `until_ms`, with a name in place of the device code.
local function gives(said: {string: Json.Value}, until_ms: integer): Credential.Answer
  local out: mut {string: Json.Value} = {}
  for name, value in pairs(said) do
    out[name] = value
  end
  out["device_code"] = DEVICE .. (Json.string_of(said["user_code"]) or "")
  out["expires_in"] = (until_ms - now_ms()) // 1000
  return says(200, out)
end

--- Whether `value`, of the header `authorization`, has `name` in it: as the token, or as the user or the password of a Basic one.
local function named(value: string, name: string): boolean
  local based = value:match("^[Bb][Aa][Ss][Ii][Cc] (.+)$")
  local text = if based ~= nil then Codec.unbase64(based) else value end
  return text ~= nil and text:lower():find(name, 1, true) ~= nil
end

local class SignIn
  name: string
  host: string
  code: Url.Parts
  token: Url.Parts
  spec: Spec
  mut kept: Kept
  --- Held during a request to the service, because a code and a token for renewal work only once.
  turn: Poll.Lock
  --- The time of the next try, after one that failed.
  mut later: integer

  --- The hosts of the service, some twice.
  function hosts(self): mut {string}
    return { self.host, self.code.host, self.token.host }
  end

  function has(self, name: string): boolean
    return name == self.host or name == self.code.host or name == self.token.host
  end

  --- Stores `kept`, with `key` for the host.
  function store(self, kept: Kept, key?: string): (true) | (nil, Failure)
    local ok, why = self.spec.keep(self.host, assert(Json.encode_any(kept)), key)
    if ok == nil then return nil, why end
    self.kept = kept
    return true
  end

  --- Sends the form `fields` to `to`. Returns the status and the answer, which can have an `error`.
  function post(self, to: Url.Parts, fields: {Url.Pair}): (integer, {string: Json.Value}) | (nil, Failure)
    -- Not every service has a hybrid key exchange yet.
    local got, why = Oauth.post("https://" .. to.host .. to.path, fields, { timeout_ns = ANSWER_NS, classical = true,
      request = function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        return Http.request(method, url, { ...how, roots = "none", ca = self.spec.trust })
      end })
    if got == nil then return nil, why end
    if got.status >= 500 or got.status == 429 then
      return nil, Failure.new("status " .. tostring(got.status))
    end
    local said = Json.decode_object(got.body)
    if said == nil then return nil, Failure.new("the answer is not a JSON object") end
    return got.status, said
  end

  --- Keeps the token of the answer `said` to `client` as the key for the host. `waits` has the sign-in that still waits.
  function take(self, said: {string: Json.Value}, waits: Kept, client?: string, refresh?: string): (true) | (nil, Failure)
    local token, lasts = Json.string_of(said["access_token"]), Json.integer_of(said["expires_in"])
    return self:store({ token = token, refresh = Json.string_of(said["refresh_token"]) or refresh, client = client,
      ends = if lasts ~= nil then now_ms() + lasts * 1000 else nil end, asked = waits.asked, asked_until = waits.asked_until }, token)
  end

  --- Returns the answer with the code that waits for the person, or nil.
  function waiting(self): {string: Json.Value}?
    local asked, until_ms = self.kept.asked, self.kept.asked_until
    if asked == nil or until_ms == nil or until_ms <= now_ms() then return nil end
    return (Json.decode_object(asked))
  end

  --- Answers a request of a program for a device code.
  function gives_code(self, fields: {Url.Pair}): Credential.Answer
    local asked = self:waiting()
    -- The person can be at the service with this code, and the program that asked for it can have ended.
    if asked ~= nil then return gives(asked, self.kept.asked_until!) end
    local status, said = self:post(self.code, fields)
    if status == nil then
      return says(502, { error = self.name .. " did not answer: " .. said.message })
    end
    if Json.string_of(said["device_code"]) == nil or Json.string_of(said["user_code"]) == nil then
      return refusal(said)
    end
    local ends = now_ms() + (Json.integer_of(said["expires_in"]) or LASTS) * 1000
    local kept, why = self:store({ ...self.kept, asked = assert(Json.encode(said)), asked_until = ends }, self.spec.key(self.host))
    if kept == nil then return says(400, { error = why.message }) end
    return gives(said, ends)
  end

  --- Answers a request of a program for a token.
  function gives_token(self, given: {Url.Pair}): Credential.Answer
    local fields: mut {Url.Pair} = {}
    local client: string? = nil
    local with_code = false
    for _, pair in ipairs(given) do
      local value = pair.value
      if pair.name == "device_code" then
        local asked = self:waiting()
        local device = if asked ~= nil then Json.string_of(asked["device_code"]) else nil end
        if asked == nil or device == nil or value ~= DEVICE .. (Json.string_of(asked["user_code"]) or "") then
          return says(400, { error = "expired_token" })
        end
        value, with_code = device, true
      end
      if pair.name == "client_id" then client = value end
      fields[#fields + 1] = { name = pair.name, value = value }
    end
    local status, said = self:post(self.token, fields)
    if status == nil then
      return says(502, { error = self.name .. " did not answer: " .. said.message })
    end
    if Json.string_of(said["access_token"]) == nil then
      local why = Json.string_of(said["error"])
      -- The next sign-in needs a new code.
      if with_code and why ~= "authorization_pending" and why ~= "slow_down" then
        local _, _ = self:store({ ...self.kept, asked = nil, asked_until = nil }, self.spec.key(self.host))
      end
      return refusal(said)
    end
    local taken, why = self:take(said, {}, client)
    if taken == nil then return says(400, { error = why.message }) end
    return says(status, { access_token = "key:" .. self.host, token_type = "bearer", scope = Json.string_of(said["scope"]) or "" })
  end

  --- Answers a request of a program to `to`, `code` or `token`, with the body `text`.
  function asks(self, text: string?, to: Url.Parts): Credential.Answer
    local form = if text ~= nil then Url.decode_query(text) else nil end
    if form == nil then return says(400, { error = "the body is not a form" }) end
    if self.turn:acquire() == nil then return says(502, { error = "the machine ends" }) end
    local _ <close> = Defer.new(function() self.turn:release() end)
    return if to == self.token then self:gives_token(form.pairs) else self:gives_code(form.pairs) end
  end

  --- Waits until what the service answers is stored.
  function rests(self)
    if self.turn:acquire() ~= nil then self.turn:release() end
  end

  --- Sees a request to `host` first ([`Credential.To`]).
  function first(self, host: string, asked: Credential.Asked): Credential.Answer?
    if asked.method == "POST" then
      for _, one in ipairs({ self.code, self.token }) do
        if host == one.host and asked.path == one.path then
          return self:asks(asked.body(MOST), one)
        end
      end
    end
    if host ~= self.host or self.spec.key(host) ~= nil or not named(asked.headers["authorization"] or "", "key:" .. host) then
      return nil
    end
    -- Anyone can read what is public.
    if asked.method == "GET" or asked.method == "HEAD" then
      asked.headers["authorization"] = nil
      return nil
    end
    return says(401, { message = "You are not signed in to " .. self.name .. ". To sign in, run: win run " .. self.name })
  end

  --- Whether the token ends soon and can be renewed now, or has ended.
  function due(self): boolean
    local kept, now = self.kept, now_ms()
    local ends = kept.ends
    -- The person can have typed a token of their own.
    if ends == nil or self.spec.key(self.host) ~= kept.token then return false end
    return now >= ends - (if kept.refresh ~= nil then EARLY else 0 end) and now >= self.later
  end

  --- Renews a token that ends soon. If the service refuses, the person is no longer signed in when the token ends. If the service
  --- does not answer, the old token stays, and a later request tries again.
  function renew(self)
    if not self:due() or self.turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- Another request can have done it meanwhile.
    if not self:due() then return end
    local token, refresh, client = self.kept.token, self.kept.refresh, self.kept.client
    local said: {string: Json.Value} = {}
    if refresh ~= nil then
      local status, got = self:post(self.token, { { name = "grant_type", value = "refresh_token" }, { name = "refresh_token", value = refresh },
        { name = "client_id", value = client or "" } })
      if status == nil then
        self.later = now_ms() + AGAIN
        return
      end
      said = got
    end
    -- The person can have typed another token meanwhile.
    if self.spec.key(self.host) ~= token then return end
    if Json.string_of(said["access_token"]) ~= nil then
      local _, _ = self:take(said, self.kept, client, refresh)
    elseif now_ms() < (self.kept.ends or 0) then
      -- The token still works, and another try can succeed.
      self.later = now_ms() + AGAIN
    else
      local _, _ = self:store({ asked = self.kept.asked, asked_until = self.kept.asked_until })
    end
  end
end

local record SignIns
  type Service = Service
  type SignIn = SignIn
  type Spec = Spec
end

--- Returns the address `text` of a service.
local function address(text: string): (Url.Parts) | (nil, Failure)
  local url, why = Url.parse(text)
  if url == nil then return nil, why end
  if url.scheme ~= "https" or url.port ~= nil or url.query ~= nil then
    return nil, Failure.new("an address of a service is an https URL with no port and no query: " .. text)
  end
  return url
end

--- Returns the sign-in to `service`.
function SignIns.new(service: Service, spec: SignIns.Spec): (SignIn) | (nil, Failure)
  local code, why = address(service.code)
  if code == nil then return nil, why end
  local token, bad = address(service.token)
  if token == nil then return nil, bad end
  local kept: Kept = {}
  local state = service.state
  if state ~= nil then
    -- The text is secret, so the failure does not show it.
    local read = Shape.decode_into(state, KEPT.spec)
    if read == nil then
      return nil, Failure.new("the state of the sign-in to " .. service.name .. " is not one that a machine gave")
    end
    kept = read
  end
  return { name = service.name, host = service.host:lower(), code = code, token = token, spec = spec, kept = kept,
    turn = Poll.lock("machine: outside a task"), later = 0 }
end

return SignIns
