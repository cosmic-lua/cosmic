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
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Url = require("cosmic.url")

--- How long before its end a token is renewed, and the time between two tries, in ms.
local EARLY <const>, AGAIN <const> = 300000, 60000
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
  --- The newest sign-in that waits for the person: the code that they enter, and the device code, which gives the token.
  code?: string
  device?: string
end

local KEPT <const> = Shape.record_of("Kept")

--- A service, as the client names it.
local record Service
  name: string
  host: string
  code: string
  token: string
  how?: string
  state?: string
end

local record Spec
  --- The PEM of what the certificates of the service are verified against; nil in a page, whose browser verifies them.
  trust?: string
  --- Connects to the service; nil in a page.
  dial?: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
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

--- Whether `value`, of the header `authorization`, has `name` in it: as the token, or as the user or the password of a Basic one.
local function named(value: string, name: string): boolean
  local based = value:match("^[Bb][Aa][Ss][Ii][Cc] (.+)$")
  local text = if based ~= nil then Codec.unbase64(based) else value end
  return text ~= nil and text:lower():find(name, 1, true) ~= nil
end

local class SignIn
  name: string
  host: string
  --- What the person does to sign in, or "".
  how: string
  code: Url.Parts
  token: Url.Parts
  spec: Spec
  mut kept: Kept
  --- Held during a request to the service, because a code and a token for renewal work only once.
  turn: Poll.Lock
  --- Whether the machine ends, so that no new request goes to the service.
  mut ending: boolean
  --- The time of the next try, after one that failed.
  mut later: integer
  --- Why the service did not answer the last try, or "".
  mut unanswered: string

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
    local trust = self.spec.trust
    -- Not every service has a hybrid key exchange yet.
    local got, why = Oauth.post("https://" .. to.host .. to.path, fields, { timeout_ns = ANSWER_NS, classical = true,
      request = if trust == nil then nil else function(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
        return Http.request(method, url, { ...how, roots = "none", ca = trust, dial = self.spec.dial })
      end end })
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
      ends = if lasts ~= nil then now_ms() + lasts * 1000 else nil end, code = waits.code, device = waits.device }, token)
  end

  --- Answers a request of a program for a device code.
  function gives_code(self, fields: {Url.Pair}): Credential.Answer
    local status, said = self:post(self.code, fields)
    if status == nil then
      return says(502, { error = self.name .. " did not answer: " .. said.message })
    end
    local device, code = Json.string_of(said["device_code"]), Json.string_of(said["user_code"])
    if device == nil or code == nil then return refusal(said) end
    local kept, why = self:store({ ...self.kept, code = code, device = device }, self.spec.key(self.host))
    if kept == nil then return says(400, { error = why.message }) end
    local answer: mut {string: Json.Value} = {}
    for name, part in pairs(said) do
      answer[name] = part
    end
    answer["device_code"] = DEVICE .. code
    return says(status, answer)
  end

  --- Answers a request of a program for a token.
  function gives_token(self, given: {Url.Pair}): Credential.Answer
    local fields: mut {Url.Pair} = {}
    local client: string? = nil
    for _, pair in ipairs(given) do
      local value = pair.value
      if pair.name == "device_code" then
        local device = self.kept.device
        -- Another program can have started a newer sign-in.
        if device == nil or value ~= DEVICE .. (self.kept.code or "") then
          return says(400, { error = "expired_token" })
        end
        value = device
      end
      if pair.name == "client_id" then client = value end
      fields[#fields + 1] = { name = pair.name, value = value }
    end
    local status, said = self:post(self.token, fields)
    if status == nil then
      return says(502, { error = self.name .. " did not answer: " .. said.message })
    end
    if Json.string_of(said["access_token"]) == nil then return refusal(said) end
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
    if self.ending then return says(502, { error = "the machine ends" }) end
    return if to == self.token then self:gives_token(form.pairs) else self:gives_code(form.pairs) end
  end

  --- Waits until what the service answers now is stored. Set `ending` before.
  function rests(self)
    if self.turn:acquire() ~= nil then self.turn:release() end
  end

  --- Sees a request to `host` first ([`Credential.To`]). With `other`, the host has a key that is not of this sign-in and that
  --- the client is not told.
  function first(self, host: string, asked: Credential.Asked, other?: boolean): Credential.Answer?
    if asked.method == "POST" then
      for _, one in ipairs({ self.code, self.token }) do
        if host == one.host and asked.path == one.path then
          return self:asks(asked.body(MOST), one)
        end
      end
    end
    if other == true or host ~= self.host or not named(asked.headers["authorization"] or "", "key:" .. host) then
      return nil
    end
    local key = self.spec.key(host)
    if self.unanswered ~= "" and key == self.kept.token and now_ms() >= (self.kept.ends or math.maxinteger) then
      -- The host would refuse a token that has ended, and the person would sign in again for nothing.
      return says(502, { message = "The sign-in to " .. self.name .. " was not renewed: " .. self.unanswered })
    end
    if key ~= nil then return nil end
    -- Anyone can read what is public.
    if asked.method == "GET" or asked.method == "HEAD" then
      asked.headers["authorization"] = nil
      return nil
    end
    return says(401, { message = "You are not signed in to " .. self.name .. "." .. (if self.how ~= "" then " " .. self.how else "" end) })
  end

  --- Whether the token ends soon and can be renewed now, or has ended.
  function due(self): boolean
    local kept, now = self.kept, now_ms()
    local ends = kept.ends
    -- The person can have typed a token of their own.
    if ends == nil or self.spec.key(self.host) ~= kept.token then return false end
    return now >= ends - (if kept.refresh ~= nil then EARLY else 0 end) and (now >= self.later or now >= ends)
  end

  --- Renews a token that ends soon. If the service refuses, the person is no longer signed in when the token ends. If the service
  --- does not answer, the old token stays, and a later request tries again.
  function renew(self)
    local later = self.later
    if not self:due() or self.turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- Another request can have done it meanwhile, or got no answer.
    if self.ending or self.later ~= later or not self:due() then return end
    local token, refresh, client = self.kept.token, self.kept.refresh, self.kept.client
    local said: {string: Json.Value} = {}
    if refresh ~= nil then
      local status, got = self:post(self.token, { { name = "grant_type", value = "refresh_token" }, { name = "refresh_token", value = refresh },
        { name = "client_id", value = client or "" } })
      if status == nil then
        self.later, self.unanswered = now_ms() + AGAIN, (got.message:gsub("^oauth: ", ""))
        return
      end
      said = got
    end
    self.unanswered = ""
    -- The person can have typed another token meanwhile.
    if self.spec.key(self.host) ~= token then return end
    if Json.string_of(said["access_token"]) ~= nil then
      local _, _ = self:take(said, self.kept, client, refresh)
    elseif now_ms() < (self.kept.ends or 0) then
      -- The token still works, and another try can succeed.
      self.later = now_ms() + AGAIN
    else
      local _, _ = self:store({ code = self.kept.code, device = self.kept.device })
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
  return { name = service.name, host = service.host:lower(), how = service.how or "", code = code, token = token, spec = spec, kept = kept,
    turn = Poll.lock("machine: outside a task"), ending = false, later = 0, unanswered = "" }
end

return SignIns
