--- Internal: request execution for [`cosmic.http`]. Each hop uses a [`cosmic.net`] connection, wrapped in TLS by
--- [`cosmic.tls`] for https. HTTP/2 runs through [`cosmic.http.h2`], chosen by ALPN for https or from the first byte
--- ("prior knowledge", h2c) for http. HTTP/1.1 runs through [`cosmic.http.h1`].
---
--- An HTTP/1.1 connection whose response is read to the end is kept for a later request with the same `dial` or
--- `via`, origin, and TLS options. An HTTP/2 connection closes with its response: there is no pool yet, so two
--- requests to one server perform two handshakes. [`cosmic.http`] loads this module on the first request, so a
--- program that makes no requests does not load the networking stack.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Fields = require("cosmic.http.fields")
local H1 = require("cosmic.http.h1")
local type H2 = require("cosmic.http.h2")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.http.proxy")
local Scripts = require("cosmic.http.script")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local Upload = require("cosmic.http.upload")
local Url = require("cosmic.url")
local Waits = require("internal.cosmic.waits")
local Wasm = require("internal.cosmic.wasm")
local type wire = require("cosmic.http.wire")
local sys = require("cosmic.sys")

--- The function of [`Http.Options.dial`].
local type Dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)

local record Fetch
  --- Options that [`Fetch.open`] reads from [`Http.Options`]. [`cosmic.http`] checks them and refuses options this
  --- path does not accept before calling [`Fetch.open`]. Any table inside is a copy, not the caller's, so the caller
  --- cannot change it while the request waits.
  record Options
    --- "2" for HTTP/2, else HTTP/1.1.
    version?: string
    --- Opens each connection, in place of the network.
    dial?: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    --- The unix socket each connection goes to.
    via?: Net.Address
    --- What each connection reads as HTTP/1.1 in place of a network, one per attempt.
    mut script?: Scripts.Script
    --- The request headers [`cosmic.http`] sends: the caller's, with
    --- the Accept-Encoding that `decompress` adds.
    headers?: {string:string}
    --- Whether to follow redirects.
    follow?: boolean
    --- The maximum number of redirects to follow.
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
    --- As [`Http.Options.identity`]: the client certificate sent to an https server that requests one.
    identity?: Tls.Pair
    --- As [`Http.Options.public_only`].
    public_only?: boolean
    --- As [`Http.Options.private_hosts`].
    private_hosts?: {string}
    --- Escapes a URL as [`Http.open`] escapes one: a redirect's
    --- Location goes through it.
    escape: function(url: string): string?, string
    --- As [`Http.Options.low_speed_bytes`] and `low_speed_ns`.
    low_speed_bytes?: integer
    low_speed_ns?: integer
  end

  --- A request's body and its size, as [`Http.OpenOptions`] has them.
  record Sent
    body?: string | Stream.Reader
    length?: integer
  end

  --- Result of [`Fetch.open`]: the final response's status, headers, URL, and body. The body Reader closes the
  --- connection or returns it for reuse when done.
  record Opened
    status: integer
    headers: {string:string}
    url: string
    body: Stream.Reader
  end
end

--- Default connect timeout when `connect_timeout_ns` is nil, matching curl.
local CONNECT_NS <const> = Clock.seconds(30)

--- Default stall guard when the caller sets none, matching curl: an average of 1 byte per second over 60 s,
--- regardless of the request deadline.
local LOW_SPEED_BYTES <const> = 1
local LOW_SPEED_NS <const> = Clock.seconds(60)

--- Headers a request may add itself; a blank value omits the header.
local OWN <const>: {string: boolean} = {
  ["accept"] = true, ["accept-encoding"] = true, ["authorization"] = true, ["content-length"] = true,
  ["content-type"] = true, ["expect"] = true, ["proxy-authorization"] = true, ["proxy-connection"] = true,
  ["user-agent"] = true,
}

--- The fields a hop to another origin keeps (`if-*` too), as
--- [`Http.Options`] says. Any other might be a credential.
local CROSS_ORIGIN_KEPT <const>: {string: boolean} = {
  ["accept"] = true, ["accept-encoding"] = true, ["accept-language"] = true, ["cache-control"] = true,
  ["content-length"] = true, ["content-type"] = true, ["range"] = true, ["user-agent"] = true,
}

--- Methods retried when a connection closes before sending any response bytes: a kept one (the server closed it as the
--- request was sent), or a new one that was reset, once. Other methods may have been acted on, so the caller must retry them (RFC 9110 9.2.2).
local IDEMPOTENT <const>: {string: boolean} = {
  ["GET"] = true, ["HEAD"] = true, ["OPTIONS"] = true, ["TRACE"] = true, ["PUT"] = true, ["DELETE"] = true,
}

--- How long an idle connection is kept (matching curl), and the maximum number kept.
local IDLE_NS <const> = Clock.seconds(118)
--- Maximum idle age for reusing a connection on a non-idempotent method. Servers that drop idle connections wait
--- longer than this, so a request that cannot be retried seldom hits a closing connection.
local FRESH_NS <const> = Clock.seconds(2)
local MOST_IDLE <const> = 32
--- Same as [`H2.REFUSED_STREAM`], defined here so only HTTP/2 requests load that module.
local REFUSED_STREAM <const> = 0x7

--- Maximum bytes of a redirect response body read to keep its connection.
local MOST_SKIPPED <const> = 64 * 1024

--- Returns the Host of `parts` in HTTP/2 :authority form, including the port only when it is not the scheme's
--- default.
local function authority_of(parts: Url.Parts): string
  local port = parts.port
  if (parts.scheme == "https" and port == 443) or (parts.scheme == "http" and port == 80) then
    port = nil
  end
  return Ip.authority(parts.host, port)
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

--- Returns a TLS client for a hop offering `protocol` via ALPN. `first` is true when the hop targets the request's
--- initial origin. Only that origin (including a redirect back to it) receives `opts.identity`; other origins do not.
--- With `opts.pin`, a redirect to another origin fails, so none occurs.
local function tls_client(opts: Fetch.Options, first: boolean, protocol: string): (Tls.Client) | (nil, Failure)
  return Tls.client({
    alpn = { protocol }, roots = opts.roots, ca = opts.ca, classical = opts.classical,
    pin = if first then opts.pin else nil end, identity = if first then opts.identity else nil end,
  })
end

--- Returns the request's header fields with lowercase names. A blank value is sent empty, except for headers the
--- request adds itself or an empty Connection header, which are omitted as [`Http.Options.headers`] describes. Values
--- are trimmed because HTTP/2 forbids leading or trailing whitespace (RFC 9113 8.2.1). Adds default User-Agent and
--- body Content-Type headers matching curl. [`H2.client`] refuses fields that HTTP/2 forbids.
local function fields_of(given: {string:string}?, body: (string | Stream.Reader)?): (mut {string:string}) | (nil, Failure)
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

--- Returns the method after a `status` redirect (matching curl) and whether to keep the request body. A 303 becomes
--- GET (except HEAD, which stays HEAD), and a POST after 301 or 302 becomes GET.
local function redirected(status: integer, method: string): string, boolean
  if status == 303 then return if method == "HEAD" then "HEAD" else "GET" end, false end
  if (status == 301 or status == 302) and method == "POST" then return "GET", false end
  return method, true
end

--- Default schemes allowed for redirects when the caller sets none: https does not redirect to http.
local HTTPS_ALONE <const>: {string} = { "https" }
local EITHER <const>: {string} = { "http", "https" }

--- Whether `list` holds `scheme`.
local function listed(list: {string}, scheme: string): boolean
  for _, one in ipairs(list) do
    if one == scheme then return true end
  end
  return false
end

--- One hop: where it goes and what it sends.
local record Hop
  mut parts: Url.Parts
  --- What [`authority_of`] and [`origin_of`] make of `parts`.
  mut authority: string
  mut origin: string
  mut method: string
  mut sent: Fetch.Sent
  --- The header fields, by lowercased name.
  mut fields: mut {string:string}
  --- Whether `parts` has the request's first origin.
  mut first: boolean
  --- When the whole request ends.
  deadline?: integer
end

--- The URL of `hop`, without user info.
local function shown(hop: Hop): string
  local fragment = hop.parts.fragment
  return hop.origin .. path_of(hop.parts) .. (if fragment ~= nil then "#" .. fragment else "" end)
end

--- Returns `now` plus `ns`, or nil for no limit if `ns` is below 0. Caps `ns` at [`Poll.MOST_NS`] (24.8 days), the
--- longest wait a task takes.
local function deadline_of(ns: integer, now: integer): integer?
  if ns < 0 then return nil end
  return now + math.min(ns, Poll.MOST_NS)
end

--- Returns the connect deadline: the earlier of the limit in `opts` and the request `deadline`. A limit of 0 means no
--- limit, matching curl. In a page, there is no default limit unless `opts` sets one, because the page may prompt the
--- user first.
local function connect_deadline(opts: Fetch.Options, deadline: integer?): integer?
  local limit = opts.connect_timeout_ns or (if Wasm.here then 0 else CONNECT_NS end)
  local own = if limit > 0 then deadline_of(limit, Clock.monotonic_ns()) else nil end
  if own == nil or (deadline ~= nil and deadline < own) then return deadline end
  return own
end

--- Key for a kept connection: a request reuses a connection only when every field matches.
local record Use
  --- Whether this is an HTTP/2 connection.
  h2: boolean
  --- Who opened it: the caller's `dial`, or the path of a unix socket.
  dial?: Dial
  socket?: string
  --- The proxy's key, "" for none.
  proxy: string
  --- Whether the address was required to be public.
  public: boolean
  origin: string
  roots: string
  ca: string
  pin: string
  classical: boolean
  identity?: Tls.Pair
end

--- A connection with no request on it, since `since`.
local record Idle
  conn: Net.Conn
  --- HTTP/1.1 parser kept from the last response for reuse on the next.
  parser?: wire.Parser
  --- The paused client of an HTTP/2 connection.
  client?: H2.Client
  use: Use
  since: integer
  --- The run that dialed the connection ([`Waits.run`]); nil for a system socket, which serves any run.
  run?: integer
end

--- The kept connections, the longest idle first.
local idle: mut {Idle} = {}

--- Encodes `value` (nil, a string, or a list of strings) as a unique string key.
local function flat(value: (string | {string})?): string
  if value == nil then return "" end
  if value is string then return "=" .. value end
  return "[" .. table.concat(value, "\n")
end

--- Returns the roots from `opts`, encoded with [`flat`]. When `opts` names none, uses the environment.
local function roots_of(opts: Fetch.Options): string
  if opts.roots == nil then return "default " .. (Env.get("COSMIC_CA_ROOTS") or "") end
  return flat(opts.roots)
end

--- Normalizes `host` to a canonical string: lowercase with no trailing dot, or an IP address in its shortest form
--- without brackets.
local function plain(host: string): string
  local bytes = Ip.address(host:match("^%[(.*)%]$") or host)
  if bytes ~= nil then return Ip.text(bytes) end
  return (host:lower():gsub("%.$", ""))
end

--- Returns whether `hop` is restricted to public addresses: true under `opts.public_only`, except for hosts in
--- `opts.private_hosts`. A script connects to nothing.
local function public_alone(hop: Hop, opts: Fetch.Options): boolean
  if opts.public_only ~= true or opts.script ~= nil then return false end
  local host = plain(hop.parts.host)
  for _, named in ipairs(opts.private_hosts or {}) do
    if plain(named) == host then return false end
  end
  return true
end

--- Returns the connection pool key for `hop` through `proxy`. Trust settings apply to both origin and proxy TLS; pin
--- and identity apply to the origin alone.
local function use_of(hop: Hop, opts: Fetch.Options, proxy: Proxy.Chosen?, h2: boolean): Use
  local origin = hop.origin
  local dial, via = opts.dial, opts.via
  local socket = via and via.path
  local through = if proxy ~= nil then proxy.key else "" end
  local public = public_alone(hop, opts)
  local secure = hop.parts.scheme == "https"
  if not secure and (proxy == nil or proxy.scheme ~= "https") then
    return { h2 = h2, dial = dial, socket = socket, proxy = through, public = public, origin = origin, roots = "", ca = "", pin = "", classical = false, identity = nil }
  end
  local shown_pair = if secure and hop.first then opts.identity else nil end
  return {
    h2 = h2, dial = dial, socket = socket, proxy = through, public = public, origin = origin, roots = roots_of(opts), ca = opts.ca or "",
    pin = if secure and hop.first then flat(opts.pin) else "" end, classical = opts.classical == true,
    -- Copy so writes to the caller's table do not affect it.
    identity = if shown_pair ~= nil then { cert = shown_pair.cert, key = shown_pair.key } else nil end,
  }
end

--- Whether a connection kept for `a` serves `b`.
local function same_use(a: Use, b: Use): boolean
  local x, y = a.identity, b.identity
  if x == nil or y == nil then
    if x ~= nil or y ~= nil then return false end
  elseif x.cert ~= y.cert or x.key ~= y.key then
    return false
  end
  return a.h2 == b.h2 and a.dial == b.dial and a.socket == b.socket and a.proxy == b.proxy and a.public == b.public and a.origin == b.origin and a.roots == b.roots and a.ca == b.ca and a.pin == b.pin and
    a.classical == b.classical
end

--- The run in progress, by number.
local function this_run(): integer
  local run = Waits.run
  return if run ~= nil then run() else 0 end
end

--- Returns whether the connection in `entry` is still open with no unread data. Any unsolicited byte, such as a 408
--- before the server closes, would be read as the next request's response. A connection from an earlier run is
--- unusable: its transport (a stack or relay) may have ended with that run while still looking quiet. TODO: read the
--- frames that came to a paused HTTP/2 client, and keep its connection where they are a PING or a WINDOW_UPDATE.
local function quiet(entry: Idle): boolean
  local run = entry.run
  if run ~= nil and run ~= this_run() then return false end
  local conn = entry.conn
  local ran, still = pcall(conn.quiet, conn)
  return ran and still == true
end

--- Guard for a pooled connection being checked: closes it unless accepted, so a task killed while checking leaves no
--- connection open.
local class Asked
  mut conn?: Net.Conn

  function __close(self)
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:abort() end
  end
end

--- Closes a kept connection, which may belong to an ended run.
local function discard(conn: Net.Conn)
  local _, _ = pcall(function() local _, _ = conn:close() end)
end

--- Stores `conn` as idle for a future request with the same `use` in `run` (nil for any run). `run` is the run that
--- dialed `conn`, because another run may finish reading its response.
local function keep(conn: Net.Conn, use: Use, run: integer?, parser?: wire.Parser, client?: H2.Client)
  local entry: Idle = { conn = conn, parser = parser, client = client, use = use, since = Clock.monotonic_ns(), run = run }
  idle[#idle + 1] = entry
  if #idle > MOST_IDLE then discard(table.remove(idle, 1)!.conn) end
end

--- An active HTTP/2 connection shared by requests with the same use.
local record Shared
  client: H2.Client
  conn: Net.Conn
  use: Use
  --- The run its requests belong to.
  run: integer
  --- How many requests hold it.
  mut users: integer
  --- Whether every stream so far ended cleanly. A connection with a failed stream may be dead and is not given to new
  --- requests.
  mut sound: boolean
end

--- An HTTP/2 connection being opened that other requests with the same use wait for.
local record Opening
  use: Use
  run: integer
  --- Notified once the connection succeeds or fails.
  over: Poll.Notifier
  mut made: boolean
end

local shared: mut {Shared} = {}
local openings: mut {Opening} = {}

-- Connections dialed in an ended run cannot serve other runs.
Waits.run_ended = function(run: integer)
  for i = #shared, 1, -1 do
    if shared[i]!.run == run then discard(table.remove(shared, i)!.conn) end
  end
  for i = #openings, 1, -1 do
    if openings[i]!.run == run then table.remove(openings, i) end
  end
  for i = #idle, 1, -1 do
    if idle[i]!.run == run then discard(table.remove(idle, i)!.conn) end
  end
end

--- Takes the most recently used kept connection matching `use` that has been idle for at most `within` and is still
--- usable, or returns nil if none exists. One idle for longer is closed, because the replacement connection will be
--- kept too.
local function take(use: Use, within: integer): Idle?
  local now = Clock.monotonic_ns()
  while idle[1] ~= nil and now - idle[1]!.since > IDLE_NS do
    discard(table.remove(idle, 1)!.conn)
  end
  local i = #idle
  while i >= 1 do
    local entry = idle[i]!
    if same_use(entry.use, use) then
      table.remove(idle, i)
      local asked <close>: Asked = { conn = entry.conn }
      if now - entry.since <= within and quiet(entry) then
        asked.conn = nil
        return entry
      end
      asked.conn = nil
      discard(entry.conn)
      -- Other tasks may have run and changed the list.
      i = #idle
    else
      i = i - 1
    end
  end
  return nil
end

--- A call to the caller's `dial` in its own task, cancelled when the waiting request ends.
local class Dialing
  mut task?: Poll.Task
  mut conn?: Net.Conn
  mut why?: Failure
  --- True once the request stops waiting; any connection that arrives is closed.
  mut over: boolean

  function __close(self)
    self.over = true
    local task = self.task
    if task ~= nil then task:cancel() end
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:abort() end
  end
end

--- Runs `dial` to `host` by `deadline`, storing the resulting connection or failure in `call`.
local function dialed(call: Dialing, dial: Dial, host: string, port: integer, deadline: integer?)
  local task = Poll.spawn(function()
    local ran, raised = pcall(function()
      local conn, why = dial(host, port)
      if type(conn) ~= "table" then
        call.why = why
      elseif call.over then
        local _, _ = conn:close()
      else
        call.conn = conn
      end
    end)
    if not ran then call.why = Failure.new("the dial raised: " .. tostring(raised)) end
  end)
  call.task = task
  local joined, cut = task:join(Clock.left(deadline))
  if call.conn == nil and call.why == nil then
    call.why = if joined then Failure.new("the dial returned no connection") else cut end
  end
end

--- Returns the proxy for `hop` (nil for none) and a reason if the environment's proxy is unusable or the host is a
--- partial numeric address. Forms like `127.1` and `0x7f000001` reach this machine when the system reads them, but
--- look like hostnames to every rule here.
local function proxy_of(hop: Hop, opts: Fetch.Options): Proxy.Chosen?, string
  if opts.dial ~= nil or opts.via ~= nil or opts.script ~= nil then return nil, "" end
  local host = hop.parts.host
  if Ip.partial(host) then
    return nil, ("http: the URL's host %q is neither a name nor a full address like 127.0.0.1"):format(host)
  end
  local proxy, unread = Proxy.of(hop.parts.scheme, hop.parts.host)
  if proxy == nil then return nil, if unread ~= "" then "http: " .. unread else "" end end
  if public_alone(hop, opts) then
    return nil, ("http: opts.public_only cannot hold %s to a public address through the proxy that %s names, " ..
      "which makes the connection itself: name the host in no_proxy to go to it directly, or in opts.private_hosts to let the proxy choose"):format(host, proxy.variable)
  end
  return proxy, ""
end

--- Opens a network connection to `host`, racing its resolved addresses. Uses `client` for TLS when given, and
--- restricts to public addresses when `public` is true.
local function networked(host: string, port: integer, client: Tls.Client?, deadline: integer?, public: boolean): (Net.Conn) | (nil, Failure)
  if port == 0 then return nil, Failure.new(host .. " port 0: there is no such port") end
  -- Loopback hostnames always resolve to this machine, regardless of DNS.
  local addresses = if Url.loopback(host, { browser = true }) and Ip.address(host) == nil then { "127.0.0.1", "::1" } else nil end
  -- The caller has chosen the proxy, or none.
  return Net.dial(host, port, { connect_ns = Clock.left(deadline), addresses = addresses, tls = client, public_only = public, proxy = false })
end

--- Starts TLS on `conn` using `client` for server `name`, before `deadline`.
local function secured(conn: Net.Conn, client: Tls.Client, name: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  local left = Clock.left(deadline)
  conn:set_timeout(if left ~= nil then math.min(left, Poll.MOST_NS) else nil end)
  local done, why = conn:start_tls(client, name)
  if done then return true end
  return nil, Failure.within(why, ("http: the connection to %s port %d failed"):format(name, port))
end

--- Returns a connection through `proxy` to `host` and `port`, or to `proxy` itself if `forwarded` is true. TLS to the proxy
--- uses the origin's trust settings, without a client identity.
local function proxied(proxy: Proxy.Chosen, host: string, port: integer, forwarded: boolean, opts: Fetch.Options,
                       deadline: integer?): (Net.Conn) | (nil, Failure)
  local function dial(to: string, at: integer, client?: Tls.Client, by?: integer): (Net.Conn) | (nil, Failure)
    return networked(to, at, client, by, false)
  end
  local trust: Tls.ClientOptions = { roots = opts.roots, ca = opts.ca, classical = opts.classical }
  if forwarded then return Proxy.near(proxy, dial, deadline, trust) end
  return Proxy.reach(proxy, host, port, dial, deadline, trust)
end

--- Reports whether the browser handles `hop` with its own TLS: an HTTPS request in a page when `opts` needs no TLS or
--- address behavior the browser lacks. All other requests use [`Net.dial`].
local function by_browser(hop: Hop, opts: Fetch.Options): boolean
  return Wasm.here and hop.parts.scheme == "https" and opts.dial == nil and opts.via == nil and opts.script == nil and
    opts.roots == nil and opts.ca == nil and not (hop.first and (opts.pin ~= nil or opts.identity ~= nil)) and
    not public_alone(hop, opts)
end

--- Opens a connection to `hop` over `opts.dial`, `opts.via`, `opts.script`, or the network (through `proxy` if set)
--- before `deadline`. For HTTPS, completes the TLS handshake offering `protocol` via ALPN.
local function reached(hop: Hop, opts: Fetch.Options, proxy: Proxy.Chosen?, protocol: string, deadline: integer?): (Net.Conn) | (nil, Failure)
  local parts = hop.parts
  local host = parts.host
  local port = parts.port or (if parts.scheme == "https" then 443 else 80 end)
  local function browsed(): (Net.Conn) | (nil, Failure)
    return Pages.connect("tls:" .. Ip.authority(host, port), Clock.left(deadline))
  end
  local browses = by_browser(hop, opts)
  if browses and proxy == nil then
    local conn, why = browsed()
    -- A host that is no browser, such as the native one, has no `tls:`, and leaves TLS to this program.
    if conn ~= nil then return conn end
    if why.errno ~= sys.ENOENT then return nil, why end
  end
  local client: Tls.Client? = nil
  if parts.scheme == "https" then
    local made, unmade = tls_client(opts, hop.first, protocol)
    if made == nil then return nil, unmade end
    client = made
  end
  local call <close>: Dialing = { task = nil, conn = nil, why = nil, over = false }
  local dial, via, script = opts.dial, opts.via, opts.script
  local where: string
  if script ~= nil then
    where = ("http: cannot dial %s port %d"):format(host, port)
    call.conn, call.why = Scripts.connect(script)
  elseif via ~= nil then
    -- Its failure names the path.
    where = "http: cannot connect to unix socket"
    call.conn, call.why = Net.connect(via, { timeout_ns = Clock.left(deadline) })
  elseif dial ~= nil then
    where = ("http: cannot dial %s port %d"):format(host, port)
    dialed(call, dial, host, port, deadline)
  elseif proxy ~= nil then
    where = "http"
    call.conn, call.why = proxied(proxy, host, port, client == nil and protocol ~= "h2" and Proxy.forwards(proxy), opts, deadline)
    local why = call.why
    if browses and why ~= nil and why.errno == sys.EACCES then
      -- The machine of a page takes the hosts of its tailnet and those with a key, and leaves the others to the browser. A policy can
      -- also keep this program from the proxy.
      local conn, unbrowsed = browsed()
      if conn ~= nil then
        call.conn = nil
        return conn
      end
      if unbrowsed.errno ~= sys.ENOENT then call.why = unbrowsed end
    end
  else
    -- Its failure names the host and the port.
    where = "http: cannot connect"
    call.conn, call.why = networked(host, port, client, deadline, public_alone(hop, opts))
  end
  local conn = call.conn
  if conn == nil then
    local why = call.why or Failure.new("no connection")
    return nil, Failure.within(why, where)
  end
  if client ~= nil and (proxy ~= nil or dial ~= nil or via ~= nil or script ~= nil) and not Pages.secured(conn) then
    if conn:tls() ~= nil then
      return nil, Failure.new(("http: opts.dial returned a connection to %s port %d already over TLS"):format(host, port))
    end
    local done, why = secured(conn, client, host, port, deadline)
    if not done then return nil, why end
  end
  call.conn = nil
  return conn
end

--- Takes `one` out of `list`.
local function strike<T>(list: mut {T}, one: T)
  for i, held in ipairs(list) do
    if held == one then
      table.remove(list, i)
      return
    end
  end
end

--- Aborts the connection of `held` immediately, without waiting.
local function cut(held: Shared)
  held.client:abort_connection()
  local _, _ = held.conn:abort()
end

--- Aborts the connection if the task is killed while pausing or closing it.
local class Ending
  mut held?: Shared

  function __close(self)
    local held = self.held
    if held ~= nil then cut(held) end
  end
end

-- Set as cosmic.poll loads.
local parks <const> = assert(Waits.parks)

--- One request's hold on a connection others may share.
local class Lease
  held: Shared
  mut over: boolean

  --- Releases the lease. `complete` tells whether the request's stream finished cleanly. The last request to release
  --- keeps a usable connection for reuse and closes any other.
  function done(self, complete: boolean)
    if self.over then return end
    self.over = true
    local held = self.held
    held.users = held.users - 1
    if not complete then held.sound = false end
    if held.users > 0 and held.sound then return end
    strike(shared, held)
    if held.users > 0 then return end
    local client = held.client
    -- Cannot wait for the client's tasks inside a killed task's handler or a non-task coroutine.
    if not parks() then
      cut(held)
      return
    end
    local ending <close>: Ending = { held = held }
    if held.sound and client:pause() then
      keep(held.conn, held.use, if held.use.dial ~= nil then held.run else nil end, nil, client)
    else
      client:close()
    end
    ending.held = nil
  end

  --- Releases the lease when the request's task is killed, without waiting.
  function drop(self)
    if self.over then return end
    self.over = true
    local held = self.held
    held.users, held.sound = held.users - 1, false
    strike(shared, held)
    if held.users == 0 then cut(held) end
  end
end

--- Releases a request's lease if its task is killed.
local class Dropping
  mut lease?: Lease

  function __close(self)
    local lease = self.lease
    if lease ~= nil then lease:drop() end
  end
end

--- Holds the connection of `held` for one request.
local function lease_of(held: Shared): Lease
  held.users = held.users + 1
  return { held = held, over = false }
end

--- Returns a lease on a connection matching `use` that can take another request now. Prefers an active shared
--- connection unless `alone` is true, then an idle kept connection. Returns nil if none has heard from its server
--- within `within`.
local function joined(use: Use, within: integer, alone: boolean): Lease?
  local run, now = this_run(), Clock.monotonic_ns()
  for _, held in ipairs(shared) do
    if not alone and held.run == run and now - held.client:heard_ns() <= within and held.client:free() and same_use(held.use, use) then
      return lease_of(held)
    end
  end
  local kept = take(use, within)
  local client = kept and kept.client
  if kept == nil or client == nil then return nil end
  kept.conn:set_timeout(nil)
  client:resume()
  local held: Shared = { client = client, conn = kept.conn, use = use, run = run, users = 0, sound = true }
  shared[#shared + 1] = held
  return lease_of(held)
end

--- Opens a new HTTP/2 connection to `hop` that later requests matching `use` can share.
local function begun(hop: Hop, opts: Fetch.Options, proxy: Proxy.Chosen?, use: Use, by: integer?): (Lease) | (nil, Failure)
  local run = this_run()
  local opening: Opening = { use = use, run = run, over = Poll.notifier(), made = false }
  openings[#openings + 1] = opening
  local _mark <close> = Defer.new(function()
    strike(openings, opening)
    opening.over:notify_all()
  end)
  local conn, why = reached(hop, opts, proxy, "h2", by)
  if conn == nil then return nil, why end
  local info = conn:tls()
  if hop.parts.scheme == "https" and (info == nil or info.alpn ~= "h2") then
    local _, _ = conn:close()
    return nil, Failure.new(("http: %s did not choose h2 by ALPN (chose %s); opts.version \"2\" needs it")
        :format(hop.authority, if info ~= nil and info.alpn ~= nil then info.alpn else "none" end))
  end
  -- The stall guard and the request's deadline replace the connect timeout.
  conn:set_timeout(nil)
  -- Loaded here, so that a request with `dial` does not load HTTP/2.
  local client = require("cosmic.http.h2").client(conn, conn)
  local held: Shared = { client = client, conn = conn, use = use, run = run, users = 0, sound = true }
  shared[#shared + 1] = held
  opening.made = true
  return lease_of(held)
end

--- Waits until `by` for an in-progress connection matching `use`. Returns true when it succeeds, or false if none is
--- opening, the connection failed, or the wait failed (with the wait's failure).
local function awaited(use: Use, by: integer?): boolean, Failure?
  local run = this_run()
  for _, opening in ipairs(openings) do
    if opening.run == run and same_use(opening.use, use) then
      local over, why = opening.over:wait(Clock.left(by))
      if over then return opening.made, nil end
      return false, Failure.within(why, "http: cannot connect to " .. use.origin)
    end
  end
  return false, nil
end

--- Body of an HTTP/2 response. Reads the stream and releases its connection when the stream ends or closes.
local class Body is Stream.Reader
  response: H2.Response
  lease: Lease
  mut timer?: Poll.Task
  mut timed_out: boolean
  mut ended: boolean
  mut closed: boolean
  skip?: function(Body, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.new("http: the response is closed") end
    if self.ended then return false end
    local chunk, why = self.response:read(max_bytes)
    if chunk == nil then
      if self.timed_out then
        return nil, Failure.timeout("http: the request took longer than opts.timeout_ns")
      end
      return nil, why
    end
    -- Releases the connection and timer at EOF so a caller that does not close leaves no task running.
    if chunk == false then
      self.ended = true
      self:release()
    end
    return chunk
  end

  --- Cancels the timer and closes the stream if it has not ended.
  function release(self)
    local timer = self.timer
    self.timer = nil
    if timer ~= nil then timer:cancel() end
    local complete = self.response:complete()
    local _, _ = self.response:close()
    self.lease:done(complete)
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    self:release()
    return true
  end
end

--- Sends `request` on `lease`'s connection, releasing `lease` on failure or if the task is killed. On failure, also
--- returns whether the request can be retried on another connection: either the server refused it before acting on
--- it, or the connection ended and `again` is true.
local function asked_on(lease: Lease, request: H2.Request, again: boolean): H2.Response?, Failure?, boolean
  local failed <close>: Dropping = { lease = lease }
  local client = lease.held.client
  local before = client.next_id
  local response, why = client:request(request)
  failed.lease = nil
  if response == nil then
    -- One refused before it was sent leaves the connection as it was.
    if client.next_id == before then
      lease:done(true)
      return nil, why, why.kind == "library" and why.code == REFUSED_STREAM
    end
    local resend = (why.kind == "library" and why.code == REFUSED_STREAM) or (again and client:failure() ~= nil)
    lease:done(false)
    return nil, why, resend
  end
  return response, nil, false
end

--- Sends `hop` over HTTP/2 using a shared connection for its use or a new one.
local function over_h2(hop: Hop, opts: Fetch.Options): (H1.Answer) | (nil, Failure)
  local parts, deadline = hop.parts, hop.deadline
  local body, length = hop.sent.body, hop.sent.length
  local upload = if body ~= nil and not (body is string) then Upload.body(body, length) else nil end
  if length ~= nil then hop.fields["content-length"] = tostring(length) end
  local proxy, unread = proxy_of(hop, opts)
  if unread ~= "" then return nil, Failure.new(unread) end
  local use = use_of(hop, opts, proxy, true)
  local again = IDEMPOTENT[hop.method] == true
  local lease: Lease? = nil
  local by = connect_deadline(opts, deadline)
  -- A streamed body can only be read once, so it cannot retry if a kept connection fails. A request with a body also
  -- skips in-use connections: two bodies share one window, so a server slow to read one would stall the other. A
  -- request with no body needs no window.
  if upload == nil then
    local within = if again then IDLE_NS else FRESH_NS end
    local alone = body ~= nil and body ~= ""
    lease = joined(use, within, alone)
    while lease == nil and not alone do
      local made, late = awaited(use, by)
      if late ~= nil then return nil, late end
      if not made then break end
      lease = joined(use, within, alone)
    end
  end
  local function request(): H2.Request
    return {
      method = hop.method, path = path_of(parts), authority = hop.authority, scheme = parts.scheme,
      headers = hop.fields, body = upload or body, timeout_ns = Clock.left(deadline),
      low_speed_bytes = opts.low_speed_bytes or LOW_SPEED_BYTES, low_speed_ns = opts.low_speed_ns or LOW_SPEED_NS,
    }
  end
  local response: H2.Response? = nil
  if lease ~= nil then
    local got, refused, resend = asked_on(lease, request(), again)
    if got == nil and not resend then return nil, refused! end
    response = got
  end
  if lease == nil or response == nil then
    local made, why = begun(hop, opts, proxy, use, if lease == nil then by else connect_deadline(opts, deadline) end)
    if made == nil then return nil, why end
    lease = made
    local got, refused, _ = asked_on(made, request(), false)
    if got == nil and again and upload == nil and refused!.errno == sys.ECONNRESET then
      made, why = begun(hop, opts, proxy, use, connect_deadline(opts, deadline))
      if made == nil then return nil, why end
      lease = made
      got, refused, _ = asked_on(made, request(), false)
    end
    if got == nil then return nil, refused! end
    response = got
  end
  local reader: Body = { response = response, lease = lease, timer = nil, timed_out = false, ended = false, closed = false, skip = nil }
  if deadline ~= nil then
    local left = Clock.left(deadline) or 0
    reader.timer = Poll.spawn(function()
      local slept, _ = Clock.sleep(left)
      if slept and not reader.closed then
        reader.timed_out = true
        reader.response:stop(Failure.timeout("http: the request took longer than opts.timeout_ns"))
        reader.lease:done(false)
      end
    end)
  end
  -- A redirect's body ends with its stream, whatever its length.
  local left = Fields.length(response.headers["content-length"] or "") or math.maxinteger
  return { status = response.status, headers = response.headers, location = response.headers["location"], body = reader, left = left,
    unsent = if upload ~= nil then function(): Failure? return response:unsent() end else nil end }
end

--- Adds Basic credentials from `parts`'s user info to `fields`, unless the caller set an Authorization header.
--- Returns nil, or a failure if the user info has a malformed percent-escape.
local function sign(parts: Url.Parts, fields: mut {string:string}, names: {string:string}): Failure?
  local info = parts.userinfo
  if info == nil or names["authorization"] ~= nil then return nil end
  local user, password = info:match("^([^:]*):?(.*)$")
  local named, _ = Url.unescape(user or "")
  local secret, _ = Url.unescape(password or "")
  if named == nil or secret == nil then
    return Failure.new("http: the user or the password in the URL holds a %, not followed by two hex digits; %25 is one")
  end
  fields["authorization"] = "Basic " .. Codec.base64(named .. ":" .. secret)
  return nil
end

--- The names [`fields_of`] adds, as they are sent.
local SPELLED <const>: {string:string} = { ["content-type"] = "Content-Type", ["user-agent"] = "User-Agent" }

--- Returns the header lines for `hop`: a Host header unless the caller set one, curl's defaults, and the caller's
--- headers spelled as in `names`.
local function lines_of(hop: Hop, names: {string:string}): mut {wire.Line}
  local fields = hop.fields
  local lines: mut {wire.Line} = {}
  if fields["host"] == nil then lines[1] = { name = "Host", value = hop.authority } end
  if fields["accept"] == nil and names["accept"] == nil then
    lines[#lines + 1] = { name = "Accept", value = "*/*" }
  end
  local sorted: mut {string} = {}
  for name in pairs(fields) do
    sorted[#sorted + 1] = name
  end
  table.sort(sorted)
  for _, name in ipairs(sorted) do
    local spelled = names[name] or SPELLED[name] or (name:gsub("%f[%w]%l", string.upper))
    lines[#lines + 1] = { name = spelled, value = fields[name]! }
  end
  return lines
end

--- Sends `hop` over HTTP/1.1, on a kept connection or a new one.
local function over_h1(hop: Hop, opts: Fetch.Options, names: {string:string}): (H1.Answer) | (nil, Failure)
  local proxy, unread = proxy_of(hop, opts)
  if unread ~= "" then return nil, Failure.new(unread) end
  local use = use_of(hop, opts, proxy, false)
  local connection = hop.fields["connection"]
  local scripted = opts.script ~= nil
  local parts, sent = hop.parts, hop.sent
  local port = parts.port or (if parts.scheme == "https" then 443 else 80 end)
  local body = sent.body
  local streamed = body ~= nil and not (body is string)
  -- The run that dialed the request's connection.
  local dials = opts.dial ~= nil
  local run: integer? = nil
  local target, lines = path_of(parts), lines_of(hop, names)
  if proxy ~= nil and parts.scheme == "http" and Proxy.forwards(proxy) then
    target = hop.origin .. target
    local authorization = Proxy.authorization(proxy)
    if authorization ~= nil and hop.fields["proxy-authorization"] == nil then
      lines[#lines + 1] = { name = "Proxy-Authorization", value = authorization }
    end
  end
  local request: H1.Request = {
    method = hop.method, target = target, fields = lines,
    body = body, length = sent.length, host = parts.host, port = port, closing = Fields.lists(connection, "close"),
    limits = { deadline = hop.deadline, low_speed_bytes = opts.low_speed_bytes or LOW_SPEED_BYTES,
      low_speed_ns = opts.low_speed_ns or LOW_SPEED_NS },
    body_first = scripted,
    give_back = function(conn: Net.Conn, parser: wire.Parser)
      if scripted then
        local _, _ = conn:close()
      else
        keep(conn, use, run, parser)
      end
    end,
  }
  -- Whether a new connection was reset.
  local reset = false
  while true do
    -- A streamed body can only be read once, so it cannot retry if a connection fails.
    local again = IDEMPOTENT[hop.method] == true
    local kept = if streamed or scripted then nil else take(use, if again then IDLE_NS else FRESH_NS end) end
    local conn: Net.Conn
    if kept ~= nil then
      conn, run = kept.conn, kept.run
    else
      local made, why = reached(hop, opts, proxy, "http/1.1", connect_deadline(opts, hop.deadline))
      if made == nil then return nil, why end
      conn, run = made, if dials then this_run() else nil end
    end
    local answer, why, unanswered = H1.send(conn, request, kept and kept.parser)
    if answer ~= nil then return answer end
    if not unanswered or not again then return nil, why end
    if kept == nil then
      if reset or streamed or scripted or why.errno ~= sys.ECONNRESET then return nil, why end
      reset = true
    end
  end
end

--- Closes a redirect's body. Drains it first when that keeps the connection reusable and the remaining `size` is
--- short. A body on any other connection may have no end.
local function skip(body: Stream.Reader, size: integer?)
  local _held <close> = Defer.new(function() local _, _ = body:close() end)
  if size == nil or (size > MOST_SKIPPED and size ~= math.maxinteger) then return end
  local left = MOST_SKIPPED
  while left > 0 do
    local chunk, _ = body:read()
    if chunk == nil or chunk == false then break end
    left = left - #chunk
  end
end

--- The body of a reply that the server names by a strong ETag. If its connection is reset, the server is asked for the rest
--- of the same one (RFC 9110 13.1.5), each time that some more of it came.
local class Rejoined is Stream.Reader
  mut source: Stream.Reader
  --- Returns the body from the byte `at` on, or nil if the server does not give it.
  rest: function(at: integer): Stream.Reader?
  --- How many bytes were read.
  mut at: integer
  --- Whether any came from `source`.
  mut moved: boolean
  skip?: function(Rejoined, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while true do
      local chunk, why = self.source:read(max_bytes)
      if chunk == false then return false end
      if chunk ~= nil then
        self.at, self.moved = self.at + #chunk, true
        return chunk
      end
      if why.errno ~= sys.ECONNRESET or not self.moved then return nil, why end
      local rest = self.rest(self.at)
      if rest == nil then return nil, why end
      local _, _ = self.source:close()
      self.source, self.moved = rest, false
    end
  end

  function close(self): (true) | (nil, Failure)
    return self.source:close()
  end
end

--- Returns the body of `got`, the final reply to `hop`, which `send` sends: one that goes on over another connection, if
--- the reply can be asked for in parts.
local function rejoined(got: H1.Answer, hop: Hop, send: function(Hop): (H1.Answer) | (nil, Failure)): Stream.Reader
  local tag, size = got.headers["etag"] or "", Fields.length(got.headers["content-length"] or "")
  if hop.method ~= "GET" or got.status ~= 200 or tag:sub(1, 1) ~= '"' or size == nil or hop.fields["range"] ~= nil then
    return got.body
  end
  local function rest(at: integer): Stream.Reader?
    local fields: mut {string:string} = {}
    for name, value in pairs(hop.fields) do
      fields[name] = value
    end
    fields["range"], fields["if-range"] = ("bytes=%d-"):format(at), tag
    local more, _ = send({ parts = hop.parts, authority = hop.authority, origin = hop.origin, method = "GET", sent = hop.sent,
      fields = fields, first = hop.first, deadline = hop.deadline })
    if more == nil then return nil end
    if more.status == 206 and more.headers["etag"] == tag and
        more.headers["content-range"] == ("bytes %d-%d/%d"):format(at, size - 1, size) then
      return more.body
    end
    local _, _ = more.body:close()
    return nil
  end
  local body: Rejoined = { source = got.body, rest = rest, at = 0, moved = true, skip = nil }
  return body
end

--- Sends `method` to `url` (already escaped) and waits for the final response's headers, following redirects as
--- `opts` allows. HTTP/2 and `opts.dial` require a task in [`Poll.run`]. `opts.via` and `opts.script` work anywhere.
function Fetch.open(url: string, method: string, sent: Fetch.Sent, opts: Fetch.Options): (Fetch.Opened) | (nil, Failure)
  local h1 = opts.version ~= "2"
  if not h1 and not Poll.in_task() then
    return nil, Failure.new("http: opts.version \"2\" opens a response only in a Poll.run task; " ..
        "Http.get, Http.request and Http.download start a task when called outside one")
  end
  -- Defaults a missing scheme to http and accepts one to three slashes after a scheme, matching curl.
  if url:find("^https?://[^/]") == nil then
    local named, slashes, rest = url:match("^(%a[%w+.-]*):(/+)(.*)$")
    url = if named ~= nil and slashes ~= nil and rest ~= nil then (if #slashes <= 3 then named .. "://" .. rest else url end) else "http://" .. url end
  end
  -- Resolves the URL against itself to normalize dot segments, matching curl and redirect handling.
  local parts, bad = Url.parse(if url:find("/.", 1, true) ~= nil then Url.resolve(url, url) else url end)
  if parts == nil then return nil, bad end
  if parts.scheme ~= "http" and parts.scheme ~= "https" then
    return nil, Failure.new(("http: the URL's scheme is %q, neither http nor https"):format(parts.scheme))
  end
  local follow = opts.follow ~= false
  local most = opts.max_redirects or 10
  local allowed = opts.redirect_protocols or (if parts.scheme == "https" then HTTPS_ALONE else EITHER end)
  -- Validates TLS trust options even on plain http requests.
  if parts.scheme == "http" and (opts.roots ~= nil or opts.ca ~= nil) then
    local _, untrusting = Tls.client({ roots = opts.roots, ca = opts.ca })
    if untrusting ~= nil then return nil, untrusting end
  end
  local fields, unsendable = fields_of(opts.headers, sent.body)
  if fields == nil then return nil, unsendable end
  -- Caller-supplied header names as spelled, including blank values, so default headers are not added for them.
  local names: mut {string:string} = {}
  for name in pairs(opts.headers or {}) do
    names[name:lower()] = name
  end
  if names["content-length"] ~= nil or names["transfer-encoding"] ~= nil then
    return nil, Failure.new("http: the request writes Content-Length and Transfer-Encoding itself; " ..
        "use opts.body_length to set the length of a Stream.Reader opts.body")
  end
  local unsigned = sign(parts, fields, names)
  if unsigned ~= nil then return nil, unsigned end
  local hops = 0
  local authority = authority_of(parts)
  local first = parts.scheme .. "://" .. authority
  local hop: Hop = { parts = parts, authority = authority, origin = first, method = method, sent = sent, fields = fields, first = true,
    deadline = deadline_of(opts.timeout_ns, Clock.monotonic_ns()) }
  local function send(to: Hop): (H1.Answer) | (nil, Failure)
    if h1 then return over_h1(to, opts, names) end
    return over_h2(to, opts)
  end
  while true do
    local got, failed = send(hop)
    if got == nil then
      return nil, failed
    end
    local status, location = got.status, got.location
    if location == "" then location = nil end
    local redirect = status >= 300 and status < 400 and status ~= 304
    if not (follow and redirect and location ~= nil) then
      return { status = status, headers = got.headers, url = shown(hop), body = if opts.script == nil then rejoined(got, hop, send) else got.body end }
    end
    skip(got.body, got.left)
    -- A failed request body fails the request even if the server sent a redirect.
    local unsent = got.unsent
    local broken = unsent and unsent()
    if broken ~= nil then return nil, broken end
    hops = hops + 1
    if hops > most then
      return nil, Failure.new(("http: the redirects went past opts.max_redirects, %d"):format(most))
    end
    local escaped, unescaped = opts.escape(Url.resolve(shown(hop), location))
    if escaped == nil then return nil, Failure.new(unescaped) end
    local next_parts, unparsed = Url.parse(escaped)
    if next_parts == nil then return nil, unparsed end
    if not listed(allowed, next_parts.scheme) then
      return nil, Failure.new(("http: a redirect to %s, a scheme opts.redirect_protocols does not allow")
          :format(next_parts.scheme))
    end
    local origin = origin_of(next_parts)
    local crossed = hop.origin ~= origin
    if crossed and opts.pin ~= nil then
      return nil, Failure.new("http: a redirect to another origin, whose key opts.pin does not pin")
    end
    hop.parts, hop.first, hop.origin, hop.authority = next_parts, origin == first, origin, authority_of(next_parts)
    local again: boolean
    hop.method, again = redirected(status, hop.method)
    local body = hop.sent.body
    if body ~= nil and not again then
      hop.sent = {}
      fields["content-type"] = nil
      fields["content-length"] = nil
    elseif body ~= nil and body ~= "" then
      if not (body is string) then
        return nil, Failure.new("http: a redirect cannot resend a streamed opts.body")
      end
      if crossed then
        return nil, Failure.new(("http: a redirect to another origin would send the request's body there, to %s; " ..
          "set follow = false and follow Location yourself"):format(origin))
      end
    end
    if crossed then
      for name in pairs(fields) do
        if CROSS_ORIGIN_KEPT[name] ~= true and name:sub(1, 3) ~= "if-" then fields[name] = nil end
      end
      -- Clears the caller's Authorization header so credentials in Location can apply.
      names["authorization"] = nil
    end
    local still_unsigned = sign(next_parts, fields, names)
    if still_unsigned ~= nil then return nil, still_unsigned end
  end
end

return Fetch
