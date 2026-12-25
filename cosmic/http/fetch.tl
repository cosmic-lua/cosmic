--- Internal: the requests of [`cosmic.http`]. Each hop of a request goes
--- over a [`cosmic.net`] connection, TLS by [`cosmic.tls`]
--- for https: HTTP/2, chosen by ALPN for https and from the first byte
--- ("prior knowledge", h2c) for http, through the [`cosmic.http.h2`]
--- client; or HTTP/1.1, through [`cosmic.http.h1`].
---
--- An HTTP/1.1 connection whose response is read to its end is kept for
--- a later request with the same `dial` or `via`, origin and TLS options. An
--- HTTP/2 one closes with its response: no pool yet, so two requests to
--- one server are two handshakes. [`cosmic.http`] loads this module at the
--- first request, so that a program that makes none does not load the
--- networking stack.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Fields = require("cosmic.http.fields")
local H1 = require("cosmic.http.h1")
local type H2 = require("cosmic.http.h2")
local Ip = require("internal.cosmic.ip")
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
local Connection = require("internal.cosmic.connection")

--- The function of [`Http.Options.dial`].
local type Dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)

local record Fetch
  --- What [`Fetch.open`] reads of [`Http.Options`], which
  --- [`cosmic.http`] checked; it refuses the options this path does not
  --- take before it calls. A table in it is no caller's, which could
  --- change it while the request waits.
  record Options
    --- "2" for HTTP/2, else HTTP/1.1.
    version?: string
    --- Opens each connection, in place of the network.
    dial?: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    --- The unix socket each connection goes to.
    via?: Net.Address
    --- What each connection reads, in place of a network, as HTTP/1.1:
    --- another for each attempt.
    mut script?: Scripts.Script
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

  --- What [`Fetch.open`] returns: the final response's status,
  --- headers and URL, and its body, a Reader that closes the
  --- connection with it, or gives it back.
  record Opened
    status: integer
    headers: {string:string}
    url: string
    body: Stream.Reader
  end
end

--- How long connecting may take when `connect_timeout_ns` is nil, as curl's.
local CONNECT_NS <const> = Clock.seconds(30)

--- The stall guard where the caller sets none, as curl's: 1 byte a
--- second, averaged, over 60 s, under any request deadline or none.
local LOW_SPEED_BYTES <const> = 1
local LOW_SPEED_NS <const> = Clock.seconds(60)

--- The header names a request may add itself, for which a blank value
--- sends none.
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

--- The methods sent again when a kept connection ends with no byte of a
--- response: one the server closed as the request went. Any other may
--- have been acted on, and is the caller's to send again (RFC 9110
--- 9.2.2).
local IDEMPOTENT <const>: {string: boolean} = {
  ["GET"] = true, ["HEAD"] = true, ["OPTIONS"] = true, ["TRACE"] = true, ["PUT"] = true, ["DELETE"] = true,
}

--- How long a connection is kept with no request on it, as curl's, and
--- how many are.
local IDLE_NS <const> = Clock.seconds(118)
--- The same for a request of any other method: a server that drops idle
--- connections waits longer than this, so one that could not be sent
--- again seldom meets a connection dropped as it goes.
local FRESH_NS <const> = Clock.seconds(2)
local MOST_IDLE <const> = 32
--- [`H2.REFUSED_STREAM`], whose module only a version 2 request loads.
local REFUSED_STREAM <const> = 0x7

--- The most of a redirect's own body that is read to keep its
--- connection.
local MOST_SKIPPED <const> = 64 * 1024

--- The Host of `parts` as HTTP/2's :authority sends it: the port only
--- where it is not the scheme's own.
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

--- The TLS client of a hop that offers `protocol` by ALPN. `first` says
--- whether the hop goes to the request's first origin: only that origin
--- is shown `opts.identity`, a redirect back to it included; another origin a redirect leads
--- to does not see it. With `opts.pin` a redirect to another origin
--- fails, so there is none.
local function tls_client(opts: Fetch.Options, first: boolean, protocol: string): (Tls.Client) | (nil, Failure)
  return Tls.client({
    alpn = { protocol }, roots = opts.roots, ca = opts.ca, classical = opts.classical,
    pin = if first then opts.pin else nil end, identity = if first then opts.identity else nil end,
  })
end

--- The request's header fields, lowercase. A blank value is sent empty,
--- but one for a field the request adds itself sends none, and an empty
--- Connection none either, as [`Http.Options.headers`] says; HTTP/2 holds
--- no whitespace at a value's ends (RFC 9113 8.2.1), so it is trimmed.
--- A User-Agent and a body's Content-Type are added as curl adds them.
--- [`H2.client`] refuses the fields HTTP/2 does not send.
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

--- The method after a redirect of `status`, as curl changes it, and
--- whether the body goes with it: a 303 becomes a GET (a HEAD stays
--- one), and so does a POST after a 301 or 302.
local function redirected(status: integer, method: string): string, boolean
  if status == 303 then return if method == "HEAD" then "HEAD" else "GET" end, false end
  if (status == 301 or status == 302) and method == "POST" then return "GET", false end
  return method, true
end

--- The schemes a redirect may lead to where the caller names none: https
--- goes to no http.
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

--- `now` plus `ns`, or nil for no limit where `ns` is below 0. Held to
--- [`Poll.MOST_NS`] (24.8 days), the longest wait a task takes.
local function deadline_of(ns: integer, now: integer): integer?
  if ns < 0 then return nil end
  return now + math.min(ns, Poll.MOST_NS)
end

--- When connecting ends: at `opts`' limit, or `deadline`, the
--- request's own, if earlier. A limit of 0 is none, as curl's. In a page
--- there is none but `opts`', as the page may ask the person first.
local function connect_deadline(opts: Fetch.Options, deadline: integer?): integer?
  local limit = opts.connect_timeout_ns or (if Wasm.here then 0 else CONNECT_NS end)
  local own = if limit > 0 then deadline_of(limit, Clock.monotonic_ns()) else nil end
  if own == nil or (deadline ~= nil and deadline < own) then return deadline end
  return own
end

--- What a kept connection is for: a request takes one only where all of
--- it is its own.
local record Use
  --- Whether it is an HTTP/2 one.
  h2: boolean
  --- Who opened it: the caller's `dial`, or the path of a unix socket.
  dial?: Dial
  socket?: string
  --- The proxy's key, "" for none.
  proxy: string
  --- Whether its address was held to be a public one.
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
  --- The parser of its last response, for the next: of HTTP/1.1 alone.
  parser?: wire.Parser
  --- The paused client of an HTTP/2 one.
  client?: H2.Client
  use: Use
  since: integer
  --- The run that dialed it ([`Waits.run`]); nil for a socket of the
  --- system's, which serves any.
  run?: integer
end

--- The kept connections, the longest idle first.
local idle: mut {Idle} = {}

--- `value`, one text or several, as one that no other gives.
local function flat(value: (string | {string})?): string
  if value == nil then return "" end
  if value is string then return "=" .. value end
  return "[" .. table.concat(value, "\n")
end

--- The roots of `opts`, as [`flat`] has them. Those of a request that
--- names none follow the environment.
local function roots_of(opts: Fetch.Options): string
  if opts.roots == nil then return "default " .. (Env.get("COSMIC_CA_ROOTS") or "") end
  return flat(opts.roots)
end

--- `host` as one text for each way to write it: lower case, with no dot
--- at its end, an address in its shortest form without brackets.
local function plain(host: string): string
  local bytes = Ip.address(host:match("^%[(.*)%]$") or host)
  if bytes ~= nil then return Ip.text(bytes) end
  return (host:lower():gsub("%.$", ""))
end

--- Whether `hop` may go to a public address alone: under
--- `opts.public_only`, but to a host `opts.private_hosts` names. A script
--- connects to nothing.
local function public_alone(hop: Hop, opts: Fetch.Options): boolean
  if opts.public_only ~= true or opts.script ~= nil then return false end
  local host = plain(hop.parts.host)
  for _, named in ipairs(opts.private_hosts or {}) do
    if plain(named) == host then return false end
  end
  return true
end

--- The use of the connections of `hop`, through `proxy`. Whom it trusts
--- is of the origin's TLS and of the proxy's; a pin and an identity are
--- the origin's alone.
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
    -- A copy, which the caller's writes to its table do not reach.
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

--- Whether the connection of `entry` is still open with nothing to read.
--- A byte that came with no request asking for it, such as a 408 before
--- the server closed, would be read as the next request's response. One
--- of an earlier run is not good: what carried it, a stack or a relay,
--- may have ended with that run, and looks quiet.
--- TODO: read the frames that came to a paused HTTP/2 client, and keep
--- its connection where they are a PING or a WINDOW_UPDATE.
local function quiet(entry: Idle): boolean
  local run = entry.run
  if run ~= nil and run ~= this_run() then return false end
  local conn = entry.conn
  local ran, still = pcall(conn.quiet, conn)
  return ran and still == true
end

--- A connection taken from the pool, closed unless it is found good: a
--- task killed as it asks leaves none open.
local class Asked
  mut conn?: Net.Conn

  function __close(self)
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:abort() end
  end
end

--- Closes a kept connection, of a run that ended perhaps.
local function discard(conn: Net.Conn)
  local _, _ = pcall(function() local _, _ = conn:close() end)
end

--- Keeps `conn`, idle from now, for a request of the same `use` in the
--- run of `run`, the one that dialed it (nil for any): another run may
--- read the end of its response.
local function keep(conn: Net.Conn, use: Use, run: integer?, parser?: wire.Parser, client?: H2.Client)
  local entry: Idle = { conn = conn, parser = parser, client = client, use = use, since = Clock.monotonic_ns(), run = run }
  idle[#idle + 1] = entry
  if #idle > MOST_IDLE then discard(table.remove(idle, 1)!.conn) end
end

--- An HTTP/2 connection with requests on it, which others of the same
--- use join.
local record Shared
  client: H2.Client
  conn: Net.Conn
  use: Use
  --- The run its requests are of.
  run: integer
  --- How many requests hold it.
  mut users: integer
  --- Whether each stream so far ended as it should: a connection of
  --- which one did not, dead perhaps, is given to no more requests.
  mut sound: boolean
end

--- An HTTP/2 connection being made, which others of the same use wait
--- for.
local record Opening
  use: Use
  run: integer
  --- Woken once it is made, or failed.
  over: Poll.Notifier
  mut made: boolean
end

local shared: mut {Shared} = {}
local openings: mut {Opening} = {}

-- The connections dialed in a run that ended serve no other.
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

--- Takes a kept connection that serves `use`, idle for no longer than
--- `within`, and is still good, the one idle for the least time first;
--- nil where there is none. One idle for longer is closed, as the
--- connection made in its place is kept too.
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

--- A call of the caller's `dial` in a task of its own, ended with the
--- request that waits for it.
local class Dialing
  mut task?: Poll.Task
  mut conn?: Net.Conn
  mut why?: Failure
  --- The request waits no more: a connection that comes is closed.
  mut over: boolean

  function __close(self)
    self.over = true
    local task = self.task
    if task ~= nil then task:cancel() end
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:abort() end
  end
end

--- Has `call` hold a connection of `dial`'s to `host`, or why it has
--- none, by `deadline`.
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

--- The proxy `hop` goes through, nil for none; a reason where the one
--- the environment names cannot be used, or the host is a number that is
--- no address in full: `127.1` and `0x7f000001` reach this machine by the
--- system's reading, and look like a name to every rule here.
local function proxy_of(hop: Hop, opts: Fetch.Options): Proxy.Chosen?, string
  if opts.dial ~= nil or opts.via ~= nil or opts.script ~= nil then return nil, "" end
  -- The page goes its own way.
  if Wasm.here then return nil, "" end
  local host = hop.parts.host
  if Ip.partial(host) then
    return nil, ("http: the URL's host %q is no name, and no address in full, as 127.0.0.1"):format(host)
  end
  local proxy, unread = Proxy.of(hop.parts.scheme, hop.parts.host)
  if proxy == nil then return nil, unread end
  if public_alone(hop, opts) then
    return nil, ("http: opts.public_only cannot hold %s to a public address through the proxy that %s names, " ..
      "which makes the connection itself: name the host in no_proxy to go to it directly, or in opts.private_hosts to let the proxy choose"):format(host, proxy.variable)
  end
  return proxy, ""
end

--- A connection of the network's to `host`, the addresses of its name
--- raced, over TLS as `client` where there is one, and the public ones
--- alone where `public`.
local function networked(host: string, port: integer, client: Tls.Client?, deadline: integer?, public: boolean): (Net.Conn) | (nil, Failure)
  if port == 0 then return nil, Failure.new(host .. " port 0: there is no such port") end
  -- A name of this machine's leads nowhere else, whatever DNS says. A page has names of its own.
  local addresses = if not Wasm.here and Url.loopback(host, { browser = true }) and Ip.address(host) == nil then { "127.0.0.1", "::1" } else nil end
  return Net.dial(host, port, { connect_ns = Clock.left(deadline), addresses = addresses, tls = client, public_only = public })
end

--- Secures `conn` as `client`, of the server `name`, by `deadline`.
local function secured(conn: Net.Conn, client: Tls.Client, name: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  local left = Clock.left(deadline)
  conn:set_timeout(if left ~= nil then math.min(left, Poll.MOST_NS) else nil end)
  local done, why = conn:start_tls(client, name)
  if done then return true end
  return nil, Failure.within(why, ("http: the connection to %s port %d failed"):format(name, port))
end

--- Has `call` hold a connection through `proxy` to `host` and `port`,
--- or to `proxy` itself where `forwarded`, or why it has none.
local function proxied(call: Dialing, proxy: Proxy.Chosen, host: string, port: integer, forwarded: boolean, opts: Fetch.Options,
                       deadline: integer?)
  local where = ("http: the proxy at %s port %d, which %s names"):format(proxy.host, proxy.port, proxy.variable)
  local client: Tls.Client? = nil
  if proxy.scheme == "https" then
    -- Trusted as the origin is, and shown no identity.
    local made, unmade = Tls.client({ alpn = { "http/1.1" }, roots = opts.roots, ca = opts.ca, classical = opts.classical })
    if made == nil then
      call.why = Failure.within(unmade, where)
      return
    end
    client = made
  end
  local conn, why = networked(proxy.host, proxy.port, client, deadline, false)
  if conn == nil then
    call.why = Failure.within(why, where)
    return
  end
  call.conn = conn
  local failed: Failure? = nil
  if not forwarded then
    local open, shut = Proxy.tunnel(conn, proxy, host, port, deadline)
    if not open then
      failed = shut
    elseif conn:tls() ~= nil then
      -- The origin's TLS goes inside the proxy's.
      call.conn = Connection.over(conn)
    end
  end
  if failed ~= nil then
    local _, _ = conn:abort()
    call.conn, call.why = nil, Failure.within(failed, where)
  end
end

--- Whether the browser is to make the request of `hop`, with its own TLS: over https in a page, where `opts` asks nothing
--- of the TLS or the address that the browser does not do. Anything else goes as elsewhere, by [`Net.dial`].
local function by_browser(hop: Hop, opts: Fetch.Options): boolean
  return Wasm.here and hop.parts.scheme == "https" and opts.dial == nil and opts.via == nil and opts.script == nil and
    opts.roots == nil and opts.ca == nil and not (hop.first and (opts.pin ~= nil or opts.identity ~= nil)) and
    not public_alone(hop, opts)
end

--- A connection to `hop` over `opts.dial`, `opts.via`, `opts.script` or
--- the network, through `proxy` there, and TLS for https, its handshake
--- done and `protocol` offered by ALPN, by `deadline`.
local function reached(hop: Hop, opts: Fetch.Options, proxy: Proxy.Chosen?, protocol: string, deadline: integer?): (Net.Conn) | (nil, Failure)
  local parts = hop.parts
  local host = parts.host
  local port = parts.port or (if parts.scheme == "https" then 443 else 80 end)
  if by_browser(hop, opts) then
    return Pages.connect("tls:" .. Ip.authority(host, port), Clock.left(deadline))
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
    where = ""
    proxied(call, proxy, host, port, client == nil and protocol ~= "h2" and Proxy.forwards(proxy), opts, deadline)
  else
    -- Its failure names the host and the port.
    where = "http: cannot connect"
    call.conn, call.why = networked(host, port, client, deadline, public_alone(hop, opts))
  end
  local conn = call.conn
  if conn == nil then
    local why = call.why or Failure.new("no connection")
    return nil, if where ~= "" then Failure.within(why, where) else why end
  end
  if client ~= nil and (proxy ~= nil or dial ~= nil or via ~= nil or script ~= nil) then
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

--- Ends the connection of `held` at once: it waits for nothing.
local function cut(held: Shared)
  held.client:abort_connection()
  local _, _ = held.conn:abort()
end

--- Cuts the connection of a task killed as it pauses or closes it.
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

  --- Lets go of it: `complete` says whether the request's stream ended as
  --- it should. The last request to go keeps a connection still good for
  --- a later one, and closes any other.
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
    -- In a killed task's handler, or a coroutine that is no task, no wait
    -- for the client's own tasks can go on.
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

  --- Lets go of it as the request's task is killed, waiting for nothing.
  function drop(self)
    if self.over then return end
    self.over = true
    local held = self.held
    held.users, held.sound = held.users - 1, false
    strike(shared, held)
    if held.users == 0 then cut(held) end
  end
end

--- Lets go of the lease of a request whose task is killed.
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

--- A connection of `use` that takes one more request at once: one with
--- requests on it, unless `alone`, else one kept idle; nil where there
--- is none whose server was heard from within `within`.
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

--- A new HTTP/2 connection to `hop`, which later requests of `use` may
--- join.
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
  -- The limit of the connecting gives way to the stall guard, the
  -- request's own deadline bounding the whole.
  conn:set_timeout(nil)
  -- Loaded here, so that a request with `dial` does not load HTTP/2.
  local client = require("cosmic.http.h2").client(conn, conn)
  local held: Shared = { client = client, conn = conn, use = use, run = run, users = 0, sound = true }
  shared[#shared + 1] = held
  opening.made = true
  return lease_of(held)
end

--- Waits until `by` for a connection of `use` that another request makes
--- now. True once it is made; false where that failed or there is none,
--- and why the wait failed, if it did.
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

--- The body of an HTTP/2 response: reads the stream, and lets go of its
--- connection as it ends or closes.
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
    -- At the end the connection and the timer go, so a caller that does
    -- not close holds no task of the run open.
    if chunk == false then
      self.ended = true
      self:release()
    end
    return chunk
  end

  --- Ends the timer, and the stream where it has not ended.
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

--- Sends `request` on the connection of `lease`, which it lets go of
--- where that fails, as where its task is killed. With a failure, whether
--- the request may go again on another connection: the server says that it
--- did not act on it, or the connection ended and `again` holds.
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

--- Sends `hop` over HTTP/2, on a connection that others of its use
--- share, or a new one.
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
  -- A streamed body, read once, could not go again where a kept
  -- connection fails. And one with a body joins no connection in use: two
  -- bodies there share one window, so a server slow to read the one
  -- would hold up the other. A request with none needs no window.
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

--- Has `fields` send the user info of `parts`, if any, as Basic
--- credentials, unless the caller names an Authorization of its own.
--- Returns nil, or why it cannot: a malformed escape in the user info.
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

--- The header lines of `hop`: a Host unless the caller names one, what
--- curl adds, and the caller's, their names as `names` spells them.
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
  -- Of the run that dialed the connection of the request.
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
    -- A page's stream takes a write whole, and has no part of one to offer.
    body_first = scripted or (Wasm.here and not Poll.in_task()),
    give_back = function(conn: Net.Conn, parser: wire.Parser)
      if scripted then
        local _, _ = conn:close()
      else
        keep(conn, use, run, parser)
      end
    end,
  }
  while true do
    -- A streamed body, read once, could not go again where a kept
    -- connection fails.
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
    if kept == nil or not unanswered or not again then return nil, why end
  end
end

--- Closes a redirect's body, read to its end first where that keeps its
--- connection and `size`, what is left of it, is short. A body of any
--- other connection may have no end.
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

--- Sends `method` to `url` (already escaped) and waits for the final
--- response's headers, following redirects as `opts` allows. Over
--- HTTP/2 or `opts.dial` it runs in a task of [`Poll.run`]; over `opts.via`
--- or `opts.script` anywhere.
function Fetch.open(url: string, method: string, sent: Fetch.Sent, opts: Fetch.Options): (Fetch.Opened) | (nil, Failure)
  local h1 = opts.version ~= "2"
  if not h1 and not Poll.in_task() then
    return nil, Failure.new("http: opts.version \"2\" opens a response in a task of Poll.run; " ..
        "Http.get, Http.request and Http.download start one where they are called outside one")
  end
  -- A URL that names no scheme is http's, and one to three slashes
  -- follow one that is named, as curl reads them.
  if url:find("^https?://[^/]") == nil then
    local named, slashes, rest = url:match("^(%a[%w+.-]*):(/+)(.*)$")
    url = if named ~= nil and slashes ~= nil and rest ~= nil then (if #slashes <= 3 then named .. "://" .. rest else url end) else "http://" .. url end
  end
  -- Resolved against itself for its dot segments, as curl sends it and as
  -- a redirect's is.
  local parts, bad = Url.parse(if url:find("/.", 1, true) ~= nil then Url.resolve(url, url) else url end)
  if parts == nil then return nil, bad end
  if parts.scheme ~= "http" and parts.scheme ~= "https" then
    return nil, Failure.new(("http: the URL's scheme is %q, neither http nor https"):format(parts.scheme))
  end
  local follow = opts.follow ~= false
  local most = opts.max_redirects or 10
  local allowed = opts.redirect_protocols or (if parts.scheme == "https" then HTTPS_ALONE else EITHER end)
  -- What an http request would never read is refused all the same.
  if parts.scheme == "http" and (opts.roots ~= nil or opts.ca ~= nil) then
    local _, untrusting = Tls.client({ roots = opts.roots, ca = opts.ca })
    if untrusting ~= nil then return nil, untrusting end
  end
  local fields, unsendable = fields_of(opts.headers, sent.body)
  if fields == nil then return nil, unsendable end
  -- The names the caller gave, as spelled, a blank value's among them:
  -- none is added for one of those.
  local names: mut {string:string} = {}
  for name in pairs(opts.headers or {}) do
    names[name:lower()] = name
  end
  if names["content-length"] ~= nil or names["transfer-encoding"] ~= nil then
    return nil, Failure.new("http: the request writes Content-Length and Transfer-Encoding itself; " ..
        "opts.body_length says how long a Stream.Reader opts.body is")
  end
  local unsigned = sign(parts, fields, names)
  if unsigned ~= nil then return nil, unsigned end
  local hops = 0
  local authority = authority_of(parts)
  local first = parts.scheme .. "://" .. authority
  local hop: Hop = { parts = parts, authority = authority, origin = first, method = method, sent = sent, fields = fields, first = true,
    deadline = deadline_of(opts.timeout_ns, Clock.monotonic_ns()) }
  while true do
    local got: H1.Answer? = nil
    local failed: Failure? = nil
    if h1 then
      got, failed = over_h1(hop, opts, names)
    else
      got, failed = over_h2(hop, opts)
    end
    if got == nil then
      return nil, failed
    end
    local status, location = got.status, got.location
    if location == "" then location = nil end
    local redirect = status >= 300 and status < 400 and status ~= 304
    if not (follow and redirect and location ~= nil) then
      return { status = status, headers = got.headers, url = shown(hop), body = got.body }
    end
    skip(got.body, got.left)
    -- A body that failed fails the request, though a redirect answered it.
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
        return nil, Failure.new("http: a redirect would send the request's body again, which a streamed opts.body cannot be")
      end
      if crossed then
        return nil, Failure.new(("http: a redirect to another origin would send the request's body there, to %s; " ..
          "follow = false and follow Location yourself"):format(origin))
      end
    end
    if crossed then
      for name in pairs(fields) do
        if CROSS_ORIGIN_KEPT[name] ~= true and name:sub(1, 3) ~= "if-" then fields[name] = nil end
      end
      -- The caller's own is gone, and no longer bars the Location's.
      names["authorization"] = nil
    end
    local still_unsigned = sign(next_parts, fields, names)
    if still_unsigned ~= nil then return nil, still_unsigned end
  end
end

return Fetch
