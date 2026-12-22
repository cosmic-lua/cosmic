--- Internal: the HTTP/2 path of [`cosmic.http`], taken where
--- [`Http.Options.version`] is "2". No curl: the request goes over a
--- [`cosmic.net`] connection, TLS by [`cosmic.tls`] with ALPN "h2" for
--- https and HTTP/2 from the first byte ("prior knowledge", h2c) for
--- http, through the [`cosmic.http.h2`] client.
---
--- Each open makes its own connection and closes it with the response:
--- no pool yet, so two requests to one server are two handshakes.
--- [`cosmic.http`] loads this module only for a version 2 request, so a
--- program that fetches over HTTP/1.1 does not load the networking
--- stack.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local H2 = require("cosmic.http.h2")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")

local record H2Fetch
  --- What [`H2Fetch.open`] reads of [`Http.Options`], which
  --- [`cosmic.http`] checked; it refuses the options this path does not
  --- take ([`H2Fetch.untaken`]) before it calls.
  record Options
    --- The request headers [`cosmic.http`] sends: the caller's, with
    --- the Accept-Encoding that `decompress` adds.
    headers?: {string:string}
    --- Whether to follow redirects.
    follow?: boolean
    --- The most redirects followed.
    max_redirects?: integer
    --- The schemes a redirect may lead to.
    redirect_protocols?: {string}
    --- How long connecting may take, in nanoseconds; 0 for no limit.
    connect_timeout_ns?: integer
    --- How long the whole request may take, in nanoseconds; -1 for no limit.
    timeout_ns: integer
    --- As [`Http.Options.classical`].
    classical?: boolean
    --- As [`Http.Options.roots`].
    roots?: string | {string}
    --- As [`Http.Options.ca`].
    ca?: string
    --- As [`Http.Options.pin`].
    pin?: string | {string}
    --- As [`Http.Options.identity`]: the client certificate an https
    --- server that asks for one sees.
    identity?: Tls.Pair
    --- Escapes a URL as [`Http.open`] escapes one: a redirect's
    --- Location goes through it.
    escape: function(url: string): string?, string
    --- The stall guard, in nanoseconds: nil for 60 s. For tests.
    stall_ns?: integer
  end

  --- What [`H2Fetch.open`] returns: the final response's status,
  --- headers and URL, and its body, a Reader that closes the
  --- connection with it.
  record Opened
    status: integer
    headers: {string:string}
    url: string
    body: Stream.Reader
  end
end

--- The options a version 2 request heeds, here or in [`cosmic.http`].
--- Any other is refused, so one added to [`Http.Options`] is refused
--- until it is named here.
local TAKEN <const>: {string: boolean} = {
  ["body"] = true, ["ca"] = true, ["classical"] = true, ["connect_timeout_ns"] = true, ["decompress"] = true,
  ["digests"] = true, ["fail_status"] = true, ["follow"] = true, ["headers"] = true, ["identity"] = true,
  ["max_bytes"] = true, ["max_redirects"] = true, ["method"] = true, ["pin"] = true,
  ["redirect_protocols"] = true, ["roots"] = true, ["timeout_ns"] = true, ["version"] = true,
}

--- Why a version 2 request does not take `given`, an [`Http.Options`]:
--- the first by name of the options `TAKEN` does not hold, or a key that
--- is no name; "" where it takes them all.
function H2Fetch.untaken(given: any): string
  local members = Json.members(given)
  if members.layout ~= "object" then return "http: opts.version \"2\" takes only named options" end
  for _, key in ipairs(members.keys) do
    local name = tostring(key)
    if TAKEN[name] ~= true then
      return ("http: opts.version \"2\" does not take opts.%s"):format(name)
    end
  end
  return ""
end

--- How long connecting may take when `connect_timeout_ns` is nil, as curl's.
local CONNECT_NS <const> = Clock.seconds(30)

--- The connection's read limit: a server silent this long is sent a
--- PING, and one silent for twice it fails, as curl's default stall
--- guard (1 byte in 60 s) does, under any request deadline or none.
local STALL_NS <const> = Clock.seconds(60)

--- The header names a request may add itself, for which a blank value
--- sends none: core/http.c's `blank_removes`, which this list follows.
local OWN <const>: {string: boolean} = {
  ["accept"] = true, ["accept-encoding"] = true, ["authorization"] = true, ["content-length"] = true,
  ["content-type"] = true, ["expect"] = true, ["proxy-authorization"] = true, ["proxy-connection"] = true,
  ["user-agent"] = true,
}

--- The fields a hop to another origin keeps (`if-*` too), as
--- [`Http.Options`] says: core/http.c's `crosses_origin`, which this
--- list follows. Any other might be a credential.
local CROSS_ORIGIN_KEPT <const>: {string: boolean} = {
  ["accept"] = true, ["accept-encoding"] = true, ["accept-language"] = true, ["cache-control"] = true,
  ["content-length"] = true, ["content-type"] = true, ["range"] = true, ["user-agent"] = true,
}

--- The body of an opened response: reads the stream, and closes the
--- response, the client and its connection together.
local class Body is Stream.Reader
  response: H2.Response
  client: H2.Client
  mut timer?: Poll.Task
  mut timed_out: boolean
  mut closed: boolean
  skip?: function(Body, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("http: the response is closed") end
    local chunk, why = self.response:read(max_bytes)
    if chunk == nil then
      if self.timed_out then
        return nil, Failure.timeout("http: the request took longer than opts.timeout_ns")
      end
      return nil, why
    end
    -- At the end the connection and the timer go, so a caller that does
    -- not close holds no task of the run open.
    if chunk == false then self:release() end
    return chunk
  end

  --- Ends the timer and the connection; the body read so far stays.
  function release(self)
    local timer = self.timer
    self.timer = nil
    if timer ~= nil then timer:cancel() end
    local _, _ = self.client:close()
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    local _, _ = self.response:close()
    self:release()
    return true
  end
end

--- The Host of `parts` as HTTP/2's :authority sends it: the port only
--- where it is not the scheme's own.
local function authority_of(parts: Url.Parts): string
  local port = parts.port
  if (parts.scheme == "https" and port == 443) or (parts.scheme == "http" and port == 80) then
    port = nil
  end
  return Url.origin(parts.scheme, parts.host, port):sub(#parts.scheme + 4)
end

--- The path and query of `parts`, from "/".
local function path_of(parts: Url.Parts): string
  local path = if parts.path == "" then "/" else parts.path end
  local query = parts.query
  if query ~= nil then path = path .. "?" .. query end
  return path
end

--- The origin of `parts`: scheme, host and port.
local function origin_of(parts: Url.Parts): string
  return parts.scheme .. "://" .. authority_of(parts)
end

--- `parts` as a URL again, without user info or fragment.
local function shown(parts: Url.Parts): string
  return parts.scheme .. "://" .. authority_of(parts) .. path_of(parts)
end

--- The proxy variable curl would read for `scheme`, where one is set:
--- core/http.c's `env_proxy`. This path sends through no proxy, so a
--- request one would carry is refused, not sent direct.
function H2Fetch.proxied(scheme: string): string?
  local names = if scheme == "https" then { "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }
    else { "http_proxy", "all_proxy", "ALL_PROXY" } end
  for _, name in ipairs(names) do
    local value = Env.get(name)
    if value ~= nil and value ~= "" then return name end
  end
  return nil
end

--- The addresses to try for `host`: itself where it is numeric. A name
--- [`Url.loopback`] counts as this machine (`localhost`, `*.localhost`)
--- keeps only loopback addresses: the proxy check passed it as one, so a
--- DNS answer must not lead it off the machine.
local function addresses_of(host: string, deadline: integer?): ({string}) | (nil, Failure)
  if Ip.address(host) ~= nil then return { host } end
  local found, why = Net.resolve(host, { timeout_ns = Clock.left(deadline) })
  if found == nil then return nil, why end
  local local_only = Url.loopback(host, true)
  local list: mut {string} = {}
  for _, r in ipairs(found) do
    if not local_only or Ip.loopback(r.address) then list[#list + 1] = r.address end
  end
  if #list == 0 then return nil, Failure.new("http: no address of " .. host) end
  return list
end

--- A connection to `parts`, TLS with ALPN "h2" for https, its handshake
--- done. Fails where the server's ALPN chose anything but h2. Where
--- every address fails, the failure is the first that is not of an
--- address family this machine lacks: an IPv6 address refused on a host
--- without IPv6 says less than the IPv4 one after it.
-- TODO: race the addresses (Happy Eyeballs) once Net.dial lands: tried
-- one at a time under one deadline, a silent first address spends it all.
--- `first` says whether `parts` has the request's first origin: only
--- that origin is shown `opts.identity`, a redirect back to it included, as curl's `Curl_ssl_easy_config_complete`
--- does; another origin a redirect leads to does not see it. With `opts.pin`
--- a redirect to another origin fails, so there is none.
local function connect(parts: Url.Parts, opts: H2Fetch.Options, first: boolean, deadline: integer?): (Net.Conn) | (nil, Failure)
  local addresses, why = addresses_of(parts.host, deadline)
  if addresses == nil then return nil, why end
  local client: Tls.Client? = nil
  if parts.scheme == "https" then
    local made, unmade = Tls.client({
      alpn = { "h2" }, roots = opts.roots, ca = opts.ca, classical = opts.classical,
      pin = if first then opts.pin else nil end, identity = if first then opts.identity else nil end,
    })
    if made == nil then return nil, unmade end
    client = made
  end
  local port = parts.port or (if parts.scheme == "https" then 443 else 80 end)
  local told: Failure? = nil
  for _, address in ipairs(addresses) do
    local conn, refused = Net.connect(Net.tcp(address, port), {
      timeout_ns = Clock.left(deadline), tls = client,
      server_name = if client ~= nil then parts.host else nil end,
    })
    if conn ~= nil then
      -- The connect limit given above is also the connection's read
      -- limit; the stall guard takes its place, the request's own
      -- deadline bounding the whole.
      conn:set_timeout(opts.stall_ns or STALL_NS)
      local info = conn:tls()
      if client ~= nil and (info == nil or info.alpn ~= "h2") then
        local _, _ = conn:close()
        return nil, Failure.new(("http: %s did not choose h2 by ALPN (chose %s); opts.version \"2\" needs it")
            :format(authority_of(parts), if info ~= nil and info.alpn ~= nil then info.alpn else "none" end))
      end
      return conn
    end
    if told == nil or told.message:find("Address family not supported", 1, true) ~= nil then
      told = refused
    end
  end
  return nil, told or Failure.new("http: no address of " .. parts.host)
end

--- The request's header fields, lowercase. A blank value is sent empty,
--- but one for a field the request adds itself sends none, and an empty
--- Connection none either, as [`Http.Options.headers`] says; HTTP/2 holds
--- no whitespace at a value's ends (RFC 9113 8.2.1), so it is trimmed.
--- A User-Agent and a body's Content-Type are added as curl adds them.
--- [`H2.client`] refuses the fields HTTP/2 does not send.
local function fields_of(given: {string:string}?, body: string?): (mut {string:string}) | (nil, Failure)
  local out: mut {string:string} = {}
  local named: mut {string: boolean} = {}
  for name, value in pairs(given or {}) do
    local lower = name:lower()
    if named[lower] ~= nil then
      return nil, Failure.new(("http: opts.headers names %s twice, in two cases"):format(lower))
    end
    named[lower] = true
    local trimmed = Fields.trim(value)
    if trimmed ~= "" or (OWN[lower] ~= true and lower ~= "connection") then out[lower] = trimmed end
  end
  if named["user-agent"] == nil then out["user-agent"] = "cosmic" end
  if body ~= nil and named["content-type"] == nil then
    out["content-type"] = "application/x-www-form-urlencoded"
  end
  return out
end

--- The method and body after a redirect of `status`, as curl changes
--- them: a 303 becomes a GET (a HEAD stays one), and so does a POST
--- after a 301 or 302.
local function redirected(status: integer, method: string, body: string?): string, string?
  if status == 303 and method ~= "HEAD" then return "GET", nil end
  if (status == 301 or status == 302) and method == "POST" then return "GET", nil end
  return method, body
end

--- A client and a response on it, its headers in.
local record Exchanged
  client: H2.Client
  response: H2.Response
end

--- `now` plus `ns`, or nil for no limit where `ns` is below 0. Held to
--- [`Poll.MOST_NS`] (24.8 days), the longest wait a task takes.
local function deadline_of(ns: integer, now: integer): integer?
  if ns < 0 then return nil end
  return now + math.min(ns, Poll.MOST_NS)
end

--- The earlier of two deadlines, nil being none.
local function earlier(a: integer?, b: integer?): integer?
  if a == nil or (b ~= nil and b < a) then return b end
  return a
end

--- One exchange on a fresh connection.
local function exchange(parts: Url.Parts, method: string, body: string?, fields: {string:string},
                        opts: H2Fetch.Options, first: boolean, deadline: integer?): (Exchanged) | (nil, Failure)
  local limit = opts.connect_timeout_ns or CONNECT_NS
  -- 0 turns the connect limit off, as on the curl path: the request's
  -- deadline alone bounds it.
  local own = if limit > 0 then deadline_of(limit, Clock.monotonic_ns()) else nil end
  local conn, why = connect(parts, opts, first, earlier(own, deadline))
  if conn == nil then return nil, why end
  local client = H2.client(conn, conn)
  local response, refused = client:request({
    method = method, path = path_of(parts), authority = authority_of(parts), scheme = parts.scheme,
    headers = fields, body = body, timeout_ns = Clock.left(deadline),
  })
  if response == nil then
    local _, _ = client:close()
    return nil, refused
  end
  return { client = client, response = response }
end

--- Sends `method` to `url` (already escaped) over HTTP/2 and waits for
--- the final response's headers, following redirects as `opts` allows.
--- Runs in a task of [`Poll.run`].
function H2Fetch.open(url: string, method: string, body: string?, opts: H2Fetch.Options): (H2Fetch.Opened) | (nil, Failure)
  if not Poll.in_task() then
    return nil, Failure.new("http: opts.version \"2\" opens a response in a task of Poll.run; " ..
        "Http.get, Http.request and Http.download start one where they are called outside one")
  end
  local parts, bad = Url.parse(url)
  if parts == nil then return nil, bad end
  if parts.userinfo ~= nil then
    return nil, Failure.new("http: opts.version \"2\" sends no user info from the URL yet; send an Authorization header")
  end
  local deadline = deadline_of(opts.timeout_ns, Clock.monotonic_ns())
  local follow = opts.follow ~= false
  local most = opts.max_redirects or 10
  local allowed: mut {string: boolean} = {}
  for _, scheme in ipairs(opts.redirect_protocols or (if parts.scheme == "https" then { "https" } else { "http", "https" } end)) do
    allowed[scheme] = true
  end
  local fields, unsendable = fields_of(opts.headers, body)
  if fields == nil then return nil, unsendable end
  local hops = 0
  local first = origin_of(parts)
  while true do
    -- Each hop: a redirect from this machine may lead off it.
    if not Url.loopback(parts.host, true) then
      local variable = H2Fetch.proxied(parts.scheme)
      if variable ~= nil then
        return nil, Failure.new(("http: opts.version \"2\" sends through no proxy, and %s is set; " ..
          "unset it or drop opts.version"):format(variable))
      end
    end
    local got, failed = exchange(parts, method, body, fields, opts, origin_of(parts) == first, deadline)
    if got == nil then return nil, failed end
    local client, r = got.client, got.response
    local status = r.status
    local location = r.headers["location"]
    if location == "" then location = nil end
    local redirect = status == 301 or status == 302 or status == 303 or status == 307 or status == 308
    if not (follow and redirect and location ~= nil) then
      local reader: Body = { response = r, client = client, timer = nil, timed_out = false, closed = false, skip = nil }
      if deadline ~= nil then
        local left = Clock.left(deadline) or 0
        reader.timer = Poll.spawn(function()
          local slept, _ = Clock.sleep(left)
          if slept and not reader.closed then
            reader.timed_out = true
            local _, _ = client:close()
          end
        end)
      end
      return { status = status, headers = r.headers, url = shown(parts), body = reader }
    end
    local _, _ = r:close()
    local _, _ = client:close()
    hops = hops + 1
    if hops > most then
      return nil, Failure.new(("http: the redirects went past opts.max_redirects, %d"):format(most))
    end
    local escaped, unescaped = opts.escape(Url.resolve(shown(parts), location!))
    if escaped == nil then return nil, Failure.new(unescaped) end
    local next_parts, unparsed = Url.parse(escaped)
    if next_parts == nil then return nil, unparsed end
    if allowed[next_parts.scheme] ~= true then
      return nil, Failure.new(("http: a redirect to %s, a scheme opts.redirect_protocols does not allow")
          :format(next_parts.scheme))
    end
    local crossed = origin_of(parts) ~= origin_of(next_parts)
    parts = next_parts
    local had = body
    method, body = redirected(status, method, body)
    if had ~= nil and body == nil then
      fields["content-type"] = nil
      fields["content-length"] = nil
    end
    if crossed and opts.pin ~= nil then
      return nil, Failure.new("http: a redirect to another origin, whose key opts.pin does not pin")
    end
    if crossed then
      if body ~= nil then
        return nil, Failure.new(("http: a %d to another origin, %s, would send the body again; " ..
          "follow = false and follow Location yourself"):format(status, origin_of(parts)))
      end
      for name in pairs(fields) do
        if CROSS_ORIGIN_KEPT[name] ~= true and name:sub(1, 3) ~= "if-" then fields[name] = nil end
      end
    end
  end
end

return H2Fetch
