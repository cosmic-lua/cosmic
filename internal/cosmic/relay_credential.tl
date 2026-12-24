--- The sandbox relay's one HTTP exchange that carries a secret: a program's
--- plain request to a host of a policy's `credential` grant
--- ([`cosmic.sandbox`]), made again over TLS with the secret in the place of
--- the placeholder the program holds. [`internal.cosmic.relay_server`]
--- calls it for port 80 of such a host, whichever way the program asked
--- (a plain request to a proxy, a CONNECT or SOCKS5).
---
--- What the program sends is untrusted, and it wants the secret. So:
---
--- - The host is the grant's, never one the request names: its Host header
---   and the host of an absolute target are dropped. The server is
---   verified against that name.
--- - The request is read whole by the grammar [`cosmic.http.server`]
---   reads, which refuses a request with two readings, and
---   [`cosmic.http`] writes a new one: no byte of the program's framing is
---   passed on. One request is read from a connection.
--- - The placeholder is looked for in `Authorization` and `X-Api-Key`
---   alone, as the whole credential. Anywhere else (a path, a body, a
---   User-Agent) a server may keep it and show it.
--- - No redirect is followed: the program gets it.
--- - TRACE, which has a server send the request back, is refused, and a
---   secret in a reply's headers or body is put as its placeholder, which is as
---   long. The server is asked for no compressed body, which would hide it.
---   No part of a body is asked for, which could cut it in two. A server
---   that encodes what it sends back (base64, JSON escapes) still gives it
---   away.
---
---     local line = Credential.exchange(client, first, {
---       host = "api.github.com", held = held, trust = pem, dial = dial,
---       head_ns = Clock.seconds(10), idle_ns = Clock.minutes(5),
---     })

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local type Net = require("cosmic.net")
local Stream = require("cosmic.stream")
local Time = require("cosmic.time")
local type Config = require("internal.cosmic.relay_config")
local wire = require("cosmic.http.wire")

local record Credential
  --- Where a request goes, and how.
  record To
    --- The host, as the grant names it.
    host: string
    --- The secrets for it.
    held: mut {Config.Credential}
    --- The PEM of what the host's certificate is verified against.
    trust: string
    --- Connects to the host's port 443. The same function for each request
    --- to one host, so that [`cosmic.http`] keeps its connections.
    dial: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    --- How long the request's head may take.
    head_ns: integer
    --- How long either side may send nothing.
    idle_ns: integer
  end
end

--- The headers a placeholder is looked for in.
local CARRIERS <const>: {string} = { "authorization", "x-api-key" }

--- The headers of one connection, not of the message it carries, or that
--- this module or [`cosmic.http`] writes itself.
local OWN <const>: {string: boolean} = {
  ["connection"] = true, ["keep-alive"] = true, ["proxy-authorization"] = true, ["proxy-authenticate"] = true,
  ["proxy-connection"] = true, ["te"] = true, ["trailer"] = true, ["transfer-encoding"] = true, ["upgrade"] = true,
  ["expect"] = true, ["host"] = true, ["date"] = true, ["accept-encoding"] = true,
}

local LIMITS <const>: wire.Limits = { head_bytes = 64 * 1024, line_bytes = 32 * 1024, max_headers = 100,
  body_bytes = math.maxinteger }

--- What a program's connection sends, each wait bounded.
local class Sent is Stream.Reader
  conn: Net.Conn
  --- The longest one wait.
  each: integer
  --- When what is being read must be whole; nil for no such time.
  mut deadline?: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local wait = self.each
    local deadline = self.deadline
    if deadline ~= nil then wait = math.max(math.min(wait, deadline - Clock.monotonic_ns()), 1) end
    self.conn:set_timeout(wait)
    return self.conn:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- `text` with each secret of `held` put as its placeholder.
local function hidden(text: string, held: {Config.Credential}): string
  for _, one in ipairs(held) do
    if text:find(one.value, 1, true) ~= nil then
      text = text:gsub(one.value:gsub("%W", "%%%0"), one.placeholder)
    end
  end
  return text
end

--- How many of the last bytes of `text` may begin a secret of `held`.
local function begun(text: string, held: {Config.Credential}): integer
  local most = 0
  for _, one in ipairs(held) do
    for size = math.min(#one.value - 1, #text), most + 1, -1 do
      if text:sub(-size) == one.value:sub(1, size) then
        most = size
        break
      end
    end
  end
  return most
end

--- A reply's body with each secret put as its placeholder. It holds back
--- only bytes that may begin one, so a stream of events is not delayed.
local class Hidden is Stream.Reader
  source: Stream.Reader
  held: {Config.Credential}
  --- Bytes that may be given.
  mut ready: string
  --- Bytes that may begin a secret.
  mut tail: string
  mut ended: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while self.ready == "" do
      if self.ended then return false end
      local piece, why = self.source:read()
      if piece == nil then return nil, why end
      if piece == false then
        self.ended = true
        self.ready, self.tail = self.tail, ""
      else
        local text = hidden(self.tail .. piece, self.held)
        local kept = begun(text, self.held)
        self.ready, self.tail = text:sub(1, #text - kept), text:sub(#text - kept + 1)
      end
    end
    local given = self.ready:sub(1, max_bytes or -1)
    self.ready = self.ready:sub(#given + 1)
    return given
  end

  function close(self): (true) | (nil, Failure)
    return self.source:close()
  end
end

--- A header's value with a secret put in it.
local record Filled
  value: string
  --- The secret's name.
  name: string
  --- The encoded form a Basic credential was sent in, and the program's
  --- own: a server that sends the header back sends this.
  encoded?: Config.Credential
end

--- `value`, a header's, with the secret of `held` whose placeholder it
--- carries as its whole credential; nil where it carries none.
local function filled(value: string, held: {Config.Credential}): Filled?
  local scheme, given = value:match("^([^ ]+ +)([^ ]+)$")
  if scheme == nil or given == nil then scheme, given = "", value end
  local user, password: string?, string?
  if scheme:lower():find("^basic ") ~= nil then
    local decoded, _ = Codec.unbase64(given)
    if decoded ~= nil then user, password = decoded:match("^([^:]*):(.*)$") end
  end
  for _, one in ipairs(held) do
    if given == one.placeholder then return { value = scheme .. one.value, name = one.name } end
    if user ~= nil and password ~= nil and (user == one.placeholder or password == one.placeholder) then
      local before = Codec.base64(user .. ":" .. password)
      if user == one.placeholder then user = one.value end
      if password == one.placeholder then password = one.value end
      local after = Codec.base64(user .. ":" .. password)
      return { value = scheme .. after, name = one.name,
        encoded = { name = one.name, host = one.host, placeholder = before, value = after } }
    end
  end
  return nil
end

--- The headers to send of a request's `given`, the names of the secrets
--- put in, and what to hide of the reply: `held` and its encoded forms.
local function headers_to_send(given: {string: string},
                               held: {Config.Credential}): mut {string: string}, {string}, {Config.Credential}
  local out: mut {string: string} = {}
  local dropped: mut {string: boolean} = {}
  for name in (given["connection"] or ""):lower():gmatch("[^%s,]+") do
    dropped[name] = true
  end
  for name, value in pairs(given) do
    if OWN[name] ~= true and dropped[name] ~= true and name ~= "content-length" then
      out[name] = value
    end
  end
  out["accept-encoding"] = "identity"
  -- An empty value keeps cosmic.http from adding one of its own.
  for _, name in ipairs({ "user-agent", "content-type" }) do
    if out[name] == nil then out[name] = "" end
  end
  local names: mut {string} = {}
  local secrets: mut {Config.Credential} = {}
  for i, one in ipairs(held) do
    secrets[i] = one
  end
  for _, carrier in ipairs(CARRIERS) do
    local value = out[carrier]
    if value ~= nil then
      local real = filled(value, held)
      if real ~= nil then
        out[carrier] = real.value
        names[#names + 1] = real.name
        local encoded = real.encoded
        if encoded ~= nil then secrets[#secrets + 1] = encoded end
      end
    end
  end
  -- A range could cut a secret the server sends back in two, each part
  -- unlike it. A server may leave a Range unread, so the program gets all.
  if #names > 0 then out["range"] = nil end
  return out, names, secrets
end

--- `value`, a Location's or a Link's, with each `https://` URL of `host` as the
--- `http://` one the program reaches it by.
local function reachable(value: string, host: string): string
  return (value:gsub("https://([^/?#>,; ]+)", function(authority: string): string?
    local named = authority:lower()
    return if named == host or named == host .. ":443" then "http://" .. host else nil end
  end))
end

--- Reads one request from `client`, `first` being what was read of it
--- already, makes it at `to`, and sends the program the reply. The caller
--- closes `client`. What was done, for the relay's log: it holds no
--- secret, and no path.
function Credential.exchange(client: Net.Conn, first: string, to: Credential.To): string
  local sent: Sent = { conn = client, each = to.idle_ns, deadline = Clock.monotonic_ns() + to.head_ns, skip = nil }
  local input = wire.input(sent)
  input.buf = first
  local method, version = "GET", "HTTP/1.1"
  local function refused(status: integer, why: string): string
    client:set_timeout(to.head_ns)
    local told = hidden(why, to.held)
    local _ = wire.send(client, { status = status, headers = { ["Content-Type"] = "text/plain; charset=utf-8" },
      body = told .. "\n", close = true, method = method, version = version, date = Time.format_http(Clock.now_ns()) })
    return "refused: " .. told
  end
  local head, refusal = wire.read_head(input, LIMITS)
  sent.deadline = nil
  if head == nil then
    if refusal.status == 0 then
      return "refused: the program closed before its request was whole"
    end
    return refused(refusal.status, refusal.why)
  end
  method, version = head.method, head.version
  if method == "TRACE" then return refused(405, "TRACE would send the credential back") end
  if head.path:sub(1, 1) ~= "/" then return refused(400, "the request's target is no path") end
  local headers, names, secrets = headers_to_send(head.headers, to.held)
  local body: (string | Stream.Reader)? = nil
  local body_length: integer? = nil
  if head.length ~= 0 then
    body = wire.body(input, head, function()
      if head.continue then
        client:set_timeout(to.head_ns)
        local _, _ = client:write("HTTP/1.1 100 Continue\r\n\r\n")
      end
    end)
    body_length = head.length
  elseif head.headers["content-length"] ~= nil then
    body = ""
  end
  local got, why = Http.open("https://" .. to.host .. head.path .. (if head.query ~= "" then "?" .. head.query else "" end), {
    method = method, headers = headers, body = body, body_length = body_length, follow = false, dial = to.dial,
    roots = "none", ca = to.trust, classical = true, timeout_ns = Http.FOREVER, low_speed_ns = to.idle_ns,
  })
  if got == nil then return refused(502, tostring(why)) end
  local reply <close> = got
  local out: mut {string: string | {string}} = {}
  for name, value in pairs(reply.headers) do
    if OWN[name] ~= true and not (name == "content-length" and reply.status == 204) then
      if name == "location" or name == "link" then value = reachable(value, to.host) end
      out[name] = hidden(value, secrets)
    end
  end
  local bodiless = method == "HEAD" or reply.status == 204 or reply.status == 304
  local shown_body: Hidden = { source = reply, held = secrets, ready = "", tail = "", ended = false, skip = nil }
  local shown: wire.Reply = {
    status = reply.status, headers = out, close = true, method = method, version = version,
    date = reply.headers["date"] or Time.format_http(Clock.now_ns()),
    body = if bodiless then nil else shown_body end,
  }
  local fine, trouble = wire.check(shown)
  if not fine then return refused(502, "the server's reply: " .. tostring(trouble)) end
  client:set_timeout(to.idle_ns)
  local done = wire.send(client, shown)
  local cut = if done.body_failure ~= "" then done.body_failure else done.write_failure end
  return ("allowed %s over TLS, %s: status %d%s"):format(method,
    if #names > 0 then "credential " .. table.concat(names, ", ") .. " put in" else "no credential asked for" end,
    reply.status, if cut ~= "" then ", cut short: " .. hidden(cut, secrets) else "" end)
end

return Credential
