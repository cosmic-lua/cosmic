--- The sandbox relay's one HTTP exchange that carries a secret: a program's
--- request to a host of a policy's `credential` grant
--- ([`cosmic.sandbox`]), made again over TLS with the secret in the place of
--- the placeholder the program holds. [`internal.cosmic.relay_server`]
--- calls it for ports 80 and 443 of such a host, whichever way the program
--- asked (a plain request to a proxy, a CONNECT or SOCKS5). At 443 it ends
--- the program's TLS, with a certificate that the program's sandbox alone
--- trusts ([`internal.cosmic.relay_certificate`]).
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
--- - The placeholder is looked for in `Authorization`, `X-Api-Key` and
---   `X-Goog-Api-Key` alone, as the whole credential. Anywhere else (a path, a body, a
---   User-Agent) a server may keep it and show it.
--- - No redirect is followed: the program gets it.
--- - TRACE, which has a server send the request back, is refused, and a
---   secret in a reply's headers or body is put as its placeholder, which is as
---   long. How a body is cut in pieces depends on no secret: a program can
---   have a server send text of its choice, and would learn a secret from a
---   cut at each right guess of its start.
--- - The form of a reply is not the program's to choose: a request header
---   that asks for one is not sent on, and a reply that is compressed, a
---   part, or in a character set that does not hold ASCII as it is, is
---   refused. A secret in base64 is found as well.
--- - A server that itself shows a part of what it was sent, or another form
---   of it (JSON escapes, hex), gives it away. The time a search takes is
---   not hidden.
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
local String = require("cosmic.string")
local Time = require("cosmic.time")
local Tls = require("cosmic.tls")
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
    --- The certificate the program's TLS is ended with, and its key.
    pair: Tls.Pair
    --- `pair`, loaded by the first exchange that needs it.
    mut certs?: Tls.Certs
    --- Connects to the host's port 443. The same function for each request
    --- to one host, so that [`cosmic.http`] keeps its connections. Nil to
    --- connect as this process does, through the proxy its environment names.
    dial?: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    --- How long the request's head may take.
    head_ns: integer
    --- How long either side may send nothing.
    idle_ns: integer
    --- Sees each request first. It may answer it, and the host then gets nothing of it.
    first?: function(asked: Credential.Asked): Credential.Answer?
  end

  --- A request of a program, before its credential is put in.
  record Asked
    method: string
    --- The path, still %-escaped, with no query.
    path: string
    --- The headers, by lowercased name. A change to them is a change to the request.
    headers: mut {string: string}
    --- Reads the body: nil if it fails or has more bytes than `most`. Who reads it has to answer.
    body: function(most: integer): string?
  end

  --- What [`Credential.put_in`] put into headers.
  record Put
    --- The names of the secrets.
    names: {string}
    --- The encoded forms they were put in.
    encoded: {Config.Credential}
  end

  --- An answer in the host's place, a JSON text.
  record Answer
    status: integer
    body: string
  end
end

--- The headers a placeholder is looked for in.
local CARRIERS <const>: {string} = { "authorization", "x-api-key", "x-goog-api-key" }

--- Whether the request header `name` asks for a reply in another form than
--- the server would give. `Content-Range` says what the request's own body is.
local function reshapes(name: string): boolean
  return (name ~= "content-range" and name:find("range", 1, true) ~= nil) or name == "a-im" or name == "accept-charset"
end

--- How the names begin of the character sets that hold ASCII as it is.
local PLAIN <const>: {string} = { "utf%-?8$", "us%-ascii$", "ascii$", "iso%-8859", "latin", "windows%-125", "cp125",
  "koi8", "euc", "gb", "big5", "shift" }

--- Why a reply to `method` of `status` and `headers` is in a form that a secret is not found in, or "".
local function unread(method: string, status: integer, headers: {string: string}): string
  if status == 206 or (headers["content-range"] ~= nil and status ~= 416) then
    return "a partial reply"
  end
  if method == "HEAD" or status == 204 or status == 304 then return "" end
  local coding = (headers["content-encoding"] or ""):lower()
  if coding ~= "" and coding ~= "identity" then return "a compressed reply" end
  for charset in (headers["content-type"] or ""):lower():gmatch("charset%s*=[%s\"']*([^%s\"';]*)") do
    local plain = charset == ""
    for _, one in ipairs(PLAIN) do
      if charset:find("^" .. one) ~= nil then plain = true end
    end
    if not plain then return "a reply in the character set " .. charset:gsub("[^%w_-]", "?") end
  end
  return ""
end

--- What `one` is within base64 text, at each of the three places in a group
--- that it may begin, in both alphabets: the digits that its own bytes alone
--- make, as many for the placeholder. The digit at each end holds a few bits
--- of a neighbour too, and is left.
local function base64_forms(one: Config.Credential): {Config.Credential}
  local out: mut {Config.Credential} = {}
  for before = 0, 2 do
    local from = if before == 0 then 1 else before + 2 end
    local to = ((before + #one.value) * 8) // 6
    local function digits(text: string): string
      return Codec.base64(string.rep("\0", before) .. text):sub(from, to)
    end
    local value, placeholder = digits(one.value), digits(one.placeholder)
    out[#out + 1] = { name = "", host = "", value = value, placeholder = placeholder }
    local url = value:gsub("[+/]", { ["+"] = "-", ["/"] = "_" })
    if url ~= value then
      out[#out + 1] = { name = "", host = "", value = url,
        placeholder = (placeholder:gsub("[+/]", { ["+"] = "-", ["/"] = "_" })) }
    end
  end
  return out
end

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

--- `text` with each secret of `held` put as its placeholder, which is as
--- long. Each byte of each occurrence is, also where two overlap (a secret
--- that repeats itself, or two whose ends agree): the first of `held` that
--- covers a byte says what is put for it, so that a part of `text` with all
--- of the occurrences around a byte gives the same for it as the whole.
local function hidden(text: string, held: {Config.Credential}): string
  local put: mut {integer: string} = {}
  local found = false
  for _, one in ipairs(held) do
    local past = 1
    local from, to = text:find(one.value, 1, true)
    while from ~= nil and to ~= nil do
      found = true
      for i = math.max(from, past), to do
        if put[i] == nil then put[i] = one.placeholder:sub(i - from + 1, i - from + 1) end
      end
      past = to + 1
      from, to = text:find(one.value, from + 1, true)
    end
  end
  if not found then return text end
  local out: mut {string} = {}
  for i = 1, #text do
    out[i] = put[i] or text:sub(i, i)
  end
  return table.concat(out)
end

--- How many bytes at the end of `text` may be part of a secret, at most
--- `most`: those after its last space, newline or other byte no secret holds.
--- It never compares them with a secret, which would show in what is sent on.
local function open_end(text: string, most: integer): integer
  local count = 0
  while count < most and count < #text do
    local byte = text:byte(#text - count)
    if byte == nil or byte < 0x21 or byte > 0x7e then break end
    count = count + 1
  end
  return count
end

--- A reply's body with each secret put as its placeholder. It holds back
--- the end of a last word alone, so a stream of lines is not delayed.
local class Hidden is Stream.Reader
  source: Stream.Reader
  held: {Config.Credential}
  --- The most bytes held back: one fewer than the longest secret.
  most: integer
  --- Bytes that may be given.
  mut ready: string
  --- The end of what came, as it came: bytes given, a secret put as its
  --- placeholder, and then those held back. A form of a secret can end
  --- where a longer one goes on, so each read looks at the bytes that came,
  --- and not at what was put for them.
  mut tail: string
  --- How many bytes of `tail` were given.
  mut given: integer
  mut ended: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while self.ready == "" do
      if self.ended then return false end
      local piece, why = self.source:read()
      if piece == nil then return nil, why end
      if piece == false then
        self.ended = true
        self.ready = hidden(self.tail, self.held):sub(self.given + 1)
      else
        local came = self.tail .. piece
        local free = #came - open_end(came, self.most)
        self.ready = hidden(came, self.held):sub(self.given + 1, free)
        -- A secret that ends in what is held back starts at most `most` bytes before it.
        local from = math.max(free - self.most, 0)
        self.tail, self.given = came:sub(from + 1), free - from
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

--- `source`, a reply's body, with each secret of `held` put as its
--- placeholder. The size of each piece it gives depends on the pieces and
--- the words of `source`, and on no secret.
function Credential.hiding(source: Stream.Reader, held: {Config.Credential}): Stream.Reader
  local most = 0
  for _, one in ipairs(held) do
    most = math.max(most, #one.value - 1)
  end
  local reader: Hidden = { source = source, held = held, most = most, ready = "", tail = "", given = 0, ended = false, skip = nil }
  return reader
end

--- A header's value with secrets put in it.
local record Filled
  value: string
  --- The secrets' names, separated by ", ".
  names: string
  --- The encoded form a Basic credential was sent in, and the program's
  --- own: a server that sends the header back sends this.
  encoded?: Config.Credential
end

--- The schemes that a secret is put in after.
local SCHEMES <const>: {string: boolean} = {
  ["basic"] = true, ["bearer"] = true, ["token"] = true, ["bot"] = true, ["key"] = true, ["apikey"] = true,
}

--- The most bytes of the user beside a password that is a secret.
local USER_MOST <const> = 16

--- `value`, a header's, with the secrets of `held` whose placeholders it
--- carries as its whole credential; nil where it carries none. The user beside
--- a password that is a secret has at most `user_most` bytes.
local function filled(value: string, held: {Config.Credential}, user_most: integer): Filled?
  local scheme, given = value:match("^(%a[%w-]* )([^ ]+)$")
  if scheme ~= nil and SCHEMES[scheme:lower():sub(1, -2)] ~= true then return nil end
  if scheme == nil or given == nil then scheme, given = "", value end
  for _, one in ipairs(held) do
    if given == one.placeholder or given:lower() == one.given then
      return { value = scheme .. one.value, names = one.name }
    end
  end
  if scheme:lower():find("^basic ") == nil then return nil end
  local unbased, _ = Codec.unbase64(given)
  local decoded = unbased or ""
  for _, one in ipairs(held) do
    -- Such a name may hold a colon itself.
    local named = one.given
    if named ~= nil then
      local lower = decoded:lower()
      if String.starts_with(lower, named .. ":") then
        decoded = one.placeholder .. decoded:sub(#named + 1)
      end
      if String.ends_with(lower, ":" .. named) then
        decoded = decoded:sub(1, -#named - 1) .. one.placeholder
      end
    end
  end
  local user, password = decoded:match("^([^:]*):(.*)$")
  if user == nil or password == nil then return nil end
  local real_user, real_password = user, password
  local names: mut {string} = {}
  for _, one in ipairs(held) do
    if user == one.placeholder then real_user = one.value end
    if password == one.placeholder then real_password = one.value end
    if user == one.placeholder or password == one.placeholder then names[#names + 1] = one.name end
  end
  if #names == 0 or (real_user == user and #user > user_most) then return nil end
  local after = Codec.base64(real_user .. ":" .. real_password)
  return { value = scheme .. after, names = table.concat(names, ", "),
    encoded = { name = "", host = "", placeholder = Codec.base64(user .. ":" .. password), value = after } }
end

--- Puts the secrets of `held` into `headers`, by lowercased name, where they carry a placeholder. `user_most` is as for [`filled`].
function Credential.put_in(headers: mut {string: string}, held: {Config.Credential}, user_most: integer): Credential.Put
  local names: mut {string} = {}
  local encoded: mut {Config.Credential} = {}
  for _, carrier in ipairs(CARRIERS) do
    local value = headers[carrier]
    if value ~= nil then
      local real = filled(value, held, user_most)
      if real ~= nil then
        headers[carrier] = real.value
        names[#names + 1] = real.names
        local form = real.encoded
        if form ~= nil then encoded[#encoded + 1] = form end
      end
    end
  end
  return { names = names, encoded = encoded }
end

--- The headers to send of a request's `given`, the names of the secrets
--- put in, and the encoded forms they were put in.
local function headers_to_send(given: {string: string},
                               held: {Config.Credential}): mut {string: string}, {string}, {Config.Credential}
  local out: mut {string: string} = {}
  local dropped: mut {string: boolean} = {}
  for name in (given["connection"] or ""):lower():gmatch("[^%s,]+") do
    dropped[name] = true
  end
  for name, value in pairs(given) do
    if OWN[name] ~= true and dropped[name] ~= true and name ~= "content-length" and not (#held > 0 and reshapes(name)) then
      out[name] = value
    end
  end
  out["accept-encoding"] = "identity"
  local accept = out["accept"]
  if accept ~= nil then
    out["accept"] = accept:gsub("%s*;%s*[cC][hH][aA][rR][sS][eE][tT]%s*=[^;,]*", "")
  end
  -- An empty value keeps cosmic.http from adding one of its own.
  for _, name in ipairs({ "user-agent", "content-type" }) do
    if out[name] == nil then out[name] = "" end
  end
  local put = Credential.put_in(out, held, USER_MOST)
  return out, put.names, put.encoded
end

--- `value`, a Location's or a Link's, with each `https://` URL of `host` as the
--- `http://` one the program reaches it by.
local function reachable(value: string, host: string): string
  return (value:gsub("https://([^/?#>,; ]+)", function(authority: string): string?
    local named = authority:lower()
    return if named == host or named == host .. ":443" then "http://" .. host else nil end
  end))
end

--- Ends the TLS of `client`, a program's connection to `to`: "" or why not.
local function secured(client: Net.Conn, to: Credential.To): string
  local certs = to.certs
  if certs == nil then
    -- The program's TLS crosses no network, so one of any age will do.
    certs = Tls.certs(Tls.static({ to.pair }), { alpn = { "http/1.1" }, classical = true })
    to.certs = certs
  end
  client:set_timeout(to.head_ns)
  local done, why = client:serve_tls(certs)
  return if done then "" else why.message end
end

--- Reads one request from `client`, `first` being what was read of it
--- already, makes it at `to`, and sends the program the reply. The caller
--- closes `client`. With `secure`, the program speaks TLS, which is ended
--- here. What was done, for the relay's log: it holds no secret, and no
--- path.
function Credential.exchange(client: Net.Conn, first: string, to: Credential.To, secure: boolean): string
  if secure then
    if first ~= "" then
      return "refused: the program sent data before the connection was confirmed"
    end
    local untold = secured(client, to)
    if untold ~= "" then
      return "refused: the program's TLS failed (it must trust the certificates in SSL_CERT_FILE): " ..
        untold
    end
  end
  local sent: Sent = { conn = client, each = to.idle_ns, deadline = Clock.monotonic_ns() + to.head_ns, skip = nil }
  local input = wire.input(sent)
  input.buf = first
  local method, version = "GET", "HTTP/1.1"
  -- What to hide of the reply: the secrets, and the encoded forms they are sent in.
  local secrets: mut {Config.Credential} = {}
  for _, one in ipairs(to.held) do
    secrets[#secrets + 1] = one
  end
  local function answered(status: integer, kind: string, text: string)
    client:set_timeout(to.head_ns)
    local _ = wire.send(client, { status = status, headers = { ["Content-Type"] = kind }, body = text, close = true,
      method = method, version = version, date = Time.format_http(Clock.now_ns()) })
  end
  local function refused(status: integer, why: string): string
    local told = hidden(why, secrets)
    answered(status, "text/plain; charset=utf-8", told .. "\n")
    return "refused: " .. told
  end
  local head, refusal = wire.read_head(input, LIMITS)
  sent.deadline = nil
  if head == nil then
    if refusal.status == 0 then
      return "refused: the program closed before its request was complete"
    end
    return refused(refusal.status, refusal.why)
  end
  method, version = head.method, head.version
  if method == "TRACE" then return refused(405, "TRACE would send the credential back") end
  if head.path:sub(1, 1) ~= "/" then return refused(400, "the request target is not a path") end
  if method == "HEAD" and head.length ~= 0 then
    return refused(400, "a HEAD request has no body")
  end
  local function continues()
    if head.continue then
      client:set_timeout(to.head_ns)
      local _, _ = client:write("HTTP/1.1 100 Continue\r\n\r\n")
    end
  end
  local given = head.headers
  local first_look = to.first
  if first_look ~= nil then
    local copy: mut {string: string} = {}
    for name, value in pairs(given) do
      copy[name] = value
    end
    local asked: Credential.Asked = { method = method, path = head.path, headers = copy, body = function(most: integer): string?
      if head.length == 0 then return "" end
      local text, more = Stream.read_at_most(wire.body(input, head, continues), most)
      return if text == nil or more then nil else text end
    end }
    local answer = first_look(asked)
    if answer ~= nil then
      answered(answer.status, "application/json", answer.body)
      return ("answered %s: status %d"):format(method, answer.status)
    end
    given = asked.headers
  end
  local headers, names, encoded = headers_to_send(given, to.held)
  for _, form in ipairs(encoded) do
    secrets[#secrets + 1] = form
  end
  for _, one in ipairs(to.held) do
    -- After the whole header's own form, which these are within.
    for _, form in ipairs(base64_forms(one)) do
      secrets[#secrets + 1] = form
    end
  end
  local body: (string | Stream.Reader)? = nil
  local body_length: integer? = nil
  if head.length ~= 0 then
    body = wire.body(input, head, continues)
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
  local form = if #to.held > 0 then unread(method, reply.status, reply.headers) else "" end
  if form ~= "" then
    return refused(502, "the server sent " .. form .. ", so the relay cannot find and hide secrets")
  end
  local out: mut {string: string | {string}} = {}
  for name, value in pairs(reply.headers) do
    if OWN[name] ~= true and name ~= "accept-ranges" and not (name == "content-length" and reply.status == 204) then
      if name == "set-cookie" then
        -- cosmic.http puts each cookie of a reply on a line of its own.
        local cookies: mut {string} = {}
        for cookie in value:gmatch("[^\n]+") do
          cookies[#cookies + 1] = hidden(cookie, secrets)
        end
        out[name] = cookies
        continue
      end
      if not secure and (name == "location" or name == "link") then
        value = reachable(value, to.host)
      end
      out[name] = hidden(value, secrets)
    end
  end
  -- To a HEAD, wire.send gives the head this body would have, and no body.
  local bodiless = reply.status == 204 or reply.status == 304
  local shown: wire.Reply = {
    status = reply.status, headers = out, close = true, method = method, version = version,
    date = Time.format_http(Clock.now_ns()),
    body = if bodiless then nil else Credential.hiding(reply, secrets) end,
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
