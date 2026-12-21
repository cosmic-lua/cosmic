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
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")

local record H2Fetch
  --- What [`H2Fetch.open`] reads of [`Http.Options`]; [`cosmic.http`]
  --- refuses the options this path does not take before it calls.
  record Options
    --- Request headers, name to value, as [`Http.Options.headers`].
    headers?: {string:string}
    --- Whether to follow redirects.
    follow?: boolean
    --- The most redirects followed.
    max_redirects?: integer
    --- The schemes a redirect may lead to.
    redirect_protocols?: {string}
    --- How long connecting may take, in nanoseconds.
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
    --- As [`Http.Options.decompress`]: asks for a compressed body.
    decompress?: boolean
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

--- How long connecting may take when `connect_timeout_ns` is nil, as curl's.
local CONNECT_NS <const> = 30 * 1000000000

--- The header names a request may add itself: an empty value given for
--- one drops it, as [`Http.Options.headers`] says.
local OWN <const>: {string: boolean} = {
  ["accept"] = true, ["accept-encoding"] = true, ["authorization"] = true, ["content-length"] = true,
  ["content-type"] = true, ["expect"] = true, ["proxy-authorization"] = true, ["proxy-connection"] = true,
  ["user-agent"] = true,
}

--- The fields a hop to another origin keeps (`if-*` too): any other
--- might be a credential, as [`Http.Options`] says.
local CROSS_ORIGIN_KEPT <const>: {string: boolean} = {
  ["accept"] = true, ["accept-encoding"] = true, ["accept-language"] = true, ["cache-control"] = true,
  ["content-length"] = true, ["content-type"] = true, ["range"] = true, ["user-agent"] = true,
}

--- What `decompress` asks for, as the curl path does.
local ACCEPTED <const> = "zstd, gzip, deflate"

--- Fields that are HTTP/1.1's alone, which HTTP/2 refuses (RFC 9113 8.2.2).
local CONNECTION_SPECIFIC <const>: {string: boolean} = {
  ["connection"] = true, ["keep-alive"] = true, ["proxy-connection"] = true, ["transfer-encoding"] = true,
  ["upgrade"] = true, ["host"] = true,
}

--- The proxy variables curl reads; a request to a host off this machine
--- is refused where one is set, since this path sends no request
--- through a proxy.
local PROXY_VARIABLES <const> = { "http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY" }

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
  local host = if parts.host:find(":", 1, true) ~= nil then "[" .. parts.host .. "]" else parts.host end
  local port = parts.port
  if port == nil or (parts.scheme == "https" and port == 443) or (parts.scheme == "http" and port == 80) then
    return host
  end
  return host .. ":" .. tostring(port)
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

--- Whether a proxy variable is set, which this path cannot honor.
local function proxied(): string?
  for _, name in ipairs(PROXY_VARIABLES) do
    local value = Env.get(name)
    if value ~= nil and value ~= "" then return name end
  end
  return nil
end

--- The addresses to try for `host`: itself where it is numeric.
local function addresses_of(host: string, deadline: integer?): ({string}) | (nil, Failure)
  if host:match("^[%d.]+$") ~= nil or host:find(":", 1, true) ~= nil then return { host } end
  local found, why = Net.resolve(host, { timeout_ns = Clock.left(deadline) })
  if found == nil then return nil, why end
  local list: mut {string} = {}
  for _, r in ipairs(found) do
    list[#list + 1] = r.address
  end
  if #list == 0 then return nil, Failure.new("http: no address of " .. host) end
  return list
end

--- A connection to `parts`, TLS with ALPN "h2" for https, its handshake
--- done. Fails where the server's ALPN chose anything but h2.
-- TODO: race the addresses (Happy Eyeballs) once Net.dial lands; one at
-- a time, each with the whole connect limit, waits out a dead first one.
local function connect(parts: Url.Parts, opts: H2Fetch.Options, deadline: integer?): (Net.Conn) | (nil, Failure)
  local addresses, why = addresses_of(parts.host, deadline)
  if addresses == nil then return nil, why end
  local client: Tls.Client? = nil
  if parts.scheme == "https" then
    local made, unmade = Tls.client({
      alpn = { "h2" }, roots = opts.roots, ca = opts.ca, pin = opts.pin, classical = opts.classical,
    })
    if made == nil then return nil, unmade end
    client = made
  end
  local port = parts.port or (if parts.scheme == "https" then 443 else 80 end)
  local last: Failure = Failure.new("http: no address of " .. parts.host)
  for _, address in ipairs(addresses) do
    local conn, refused = Net.connect(Net.tcp(address, port), {
      timeout_ns = Clock.left(deadline), tls = client,
      server_name = if client ~= nil then parts.host else nil end,
    })
    if conn ~= nil then
      -- The connect limit given above is also the connection's read
      -- limit; the request's own deadline bounds the reads instead.
      conn:set_timeout(nil)
      if client ~= nil then
        local info = conn:tls()
        if info == nil or info.alpn ~= "h2" then
          local _, _ = conn:close()
          return nil, Failure.new(("http: %s did not choose h2 by ALPN (chose %s); opts.version \"2\" needs it")
              :format(authority_of(parts), if info ~= nil and info.alpn ~= nil then info.alpn else "none" end))
        end
      end
      return conn
    end
    last = refused
  end
  return nil, last
end

--- The request's header fields: lowercase, the connection-specific
--- dropped, an empty one the request adds itself dropped, a User-Agent
--- and a body's Content-Type added as curl adds them.
local function fields_of(given: {string:string}?, body: string?, decompress: boolean): (mut {string:string}) | (nil, Failure)
  local out: mut {string:string} = {}
  local named: mut {string: boolean} = {}
  for name, value in pairs(given or {}) do
    local lower = name:lower()
    local ok, why = Fields.sendable(name, value)
    if not ok then return nil, Failure.new(why) end
    if named[lower] ~= nil then
      return nil, Failure.new(("http: opts.headers names %s twice, in two cases"):format(lower))
    end
    named[lower] = true
    if lower == "te" and value:lower() ~= "trailers" then
      return nil, Failure.new("http: HTTP/2 sends a TE of \"trailers\" alone")
    end
    if CONNECTION_SPECIFIC[lower] == true then
      if lower ~= "connection" or value ~= "" then
        return nil, Failure.new(("http: %s is HTTP/1.1's alone and HTTP/2 does not send it"):format(name))
      end
    elseif value ~= "" or OWN[lower] ~= true then
      out[lower] = value
    end
  end
  if named["user-agent"] == nil then out["user-agent"] = "cosmic" end
  if decompress and named["accept-encoding"] == nil then out["accept-encoding"] = ACCEPTED end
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

--- One exchange on a fresh connection.
local function exchange(parts: Url.Parts, method: string, body: string?, fields: {string:string},
                        opts: H2Fetch.Options, deadline: integer?): (Exchanged) | (nil, Failure)
  local limit = opts.connect_timeout_ns or CONNECT_NS
  -- 0 turns the connect limit off, as on the curl path: the request's
  -- deadline alone bounds it.
  local connect_deadline: integer? = if limit > 0 then Clock.monotonic_ns() + limit else nil end
  if deadline ~= nil and (connect_deadline == nil or deadline < connect_deadline) then
    connect_deadline = deadline
  end
  local conn, why = connect(parts, opts, connect_deadline)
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
        "Http.get and Http.request run one of their own; Http.open and Http.download do not")
  end
  local parts, bad = Url.parse(url)
  if parts == nil then return nil, bad end
  if parts.scheme ~= "https" and parts.scheme ~= "http" then
    return nil, Failure.new("http: opts.version \"2\" takes http and https URLs, not " .. parts.scheme)
  end
  if parts.userinfo ~= nil then
    return nil, Failure.new("http: opts.version \"2\" sends no user info from the URL yet; send an Authorization header")
  end
  local deadline: integer? = if opts.timeout_ns >= 0 then Clock.monotonic_ns() + opts.timeout_ns else nil end
  local follow = opts.follow ~= false
  local most = opts.max_redirects or 10
  local allowed: mut {string: boolean} = {}
  -- [`cosmic.http`] checked the list's entries at its caller.
  for _, scheme in ipairs(opts.redirect_protocols or (if parts.scheme == "https" then { "https" } else { "http", "https" } end)) do
    allowed[scheme] = true
  end
  local fields, unsendable = fields_of(opts.headers, body, opts.decompress == true)
  if fields == nil then return nil, unsendable end
  local hops = 0
  while true do
    if not Url.loopback(parts.host, true) then
      local variable = proxied()
      if variable ~= nil then
        return nil, Failure.new(("http: opts.version \"2\" sends through no proxy, and %s is set; " ..
          "unset it or drop opts.version"):format(variable))
      end
    end
    local got, failed = exchange(parts, method, body, fields, opts, deadline)
    if got == nil then return nil, failed end
    local client, r = got.client, got.response
    local status = r.status
    local location = r.headers["location"]
    if follow and location ~= nil and (status == 301 or status == 302 or status == 303 or status == 307 or status == 308) then
      local _, _ = r:close()
      local _, _ = client:close()
      hops = hops + 1
      if hops > most then
        return nil, Failure.new(("http: the redirects went past opts.max_redirects, %d"):format(most))
      end
      local next_parts, unparsed = Url.parse(Url.resolve(shown(parts), location))
      if next_parts == nil then return nil, unparsed end
      if allowed[next_parts.scheme] ~= true then
        return nil, Failure.new(("http: a redirect to %s, a scheme opts.redirect_protocols does not allow")
            :format(next_parts.scheme))
      end
      local before = parts
      parts = next_parts
      local had = body
      method, body = redirected(status, method, body)
      if had ~= nil and body == nil then
        fields["content-type"] = nil
        fields["content-length"] = nil
      end
      if origin_of(before) ~= origin_of(parts) then
        if body ~= nil then
          return nil, Failure.new(("http: a %d to another origin, %s, would send the body again; " ..
            "follow = false and follow Location yourself"):format(status, origin_of(parts)))
        end
        for name in pairs(fields) do
          if CROSS_ORIGIN_KEPT[name] ~= true and name:sub(1, 3) ~= "if-" then fields[name] = nil end
        end
      end
    else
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
  end
end

return H2Fetch
