--- A proxy port that accepts HTTP CONNECT, plain HTTP to an absolute `http://` URL, and SOCKS5. It reaches each
--- target through a [`Proxy.Dial`] function, such as over a tailnet, a WireGuard tunnel, or both
--- ([`cosmic.net.router`]). A browser uses the proxy through its proxy settings or the PAC file the proxy serves. A
--- command line uses `curl -x`, `ssh -o ProxyCommand`, or `ALL_PROXY`, and a program uses
--- [`Proxy.through`], or [`Net.dial`] if its environment names the proxy.
---
---     local function dial(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
---       -- The environment can name this very proxy.
---       return Net.dial(host, port, { timeout_ns = timeout_ns, proxy = false })
---     end
---     assert(Net.serve{
---       listeners = { Net.tcp("127.0.0.1", 1080) },
---       serve = function(conn: Net.Conn) Proxy.serve(conn, { dial = dial }) end,
---     })
---
--- The first byte of a connection selects the protocol: 5 (SOCKS5's version) selects SOCKS5, and any other byte
--- selects HTTP. The proxy reads requests the same way the sandbox relay ([`cosmic.sandbox`]) does, and every refusal
--- states why. A direct `GET /proxy.pac` to the proxy returns [`Options.pac`], and `GET /status` returns
--- [`Options.status`]. A `GET http://<the proxy's own name>/` through the proxy returns [`Options.home`].
---
--- When [`Options.password`] is set, every connection must present it first. CONNECT and plain HTTP requests send it
--- as the password in Basic `Proxy-Authorization` with any user name. SOCKS5 uses RFC 1929 username and password
--- authentication with any user name, which is the only method offered. The proxy still serves the PAC file without a
--- password because browsers fetch it with no credential, so keep credentials out of the PAC file. Without a
--- password, anyone who reaches the port can reach everything the proxy can, so listen on loopback only.
---
--- The proxy serves `/proxy.pac` and `/status` only when `Host` is a numeric address or `localhost`, and never to
--- another site's page. Any other `Host` gets a 421, and a script or fetch from another site gets a 403.
---
--- The target's protocol runs end to end through the tunnel. TLS stays between the client and the target, and the
--- proxy never reads it. A plain HTTP request carries one exchange, and the proxy marks the response to close the
--- connection.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Front = require("internal.cosmic.proxy_front")
local Hash = require("cosmic.hash")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Tunnel = require("internal.cosmic.tunnel")
local Wire = require("internal.cosmic.relay_wire")

local record Proxy
  --- An address that no host uses (RFC 5737), requested by [`Proxy.carries_out`]. A [`Proxy.Dial`] fails for it at
  --- once: with [`Proxy.not_carried`] if it carries public hosts, or [`Proxy.outside`] otherwise.
  NO_HOST: string
  --- Connects to `host` (a name or numeric address, as written in the request) at `port`, waiting at most
  --- `timeout_ns`. Returns the connection, or nil and a [`Failure`] whose message is shown to the client.
  type Dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)

  --- How long each wait may last, in nanoseconds; a nil field takes its
  --- default.
  record Timeouts
    --- Time limit to read a full request and its credential from the start of the connection, and to read a SOCKS5
    --- request after its credential passes (10 seconds).
    head_ns?: integer
    --- Time limit to connect to the target (15 seconds). A connection through a relay takes a handshake or two.
    connect_ns?: integer
    --- Idle limit with no bytes in either direction of a tunnel (1 hour). A browser holds a connection open while a
    --- page is shown.
    idle_ns?: integer
  end

  --- What [`Proxy.serve`] takes.
  record Options
    --- How a target is reached: a [`cosmic.net.router`]'s `dialer`, a
    --- [`cosmic.wireguard`] tunnel's, or any other.
    dial: Dial
    --- How the target of a plain HTTP request is reached; nil for `dial`.
    dial_plain?: Dial
    --- The password every connection must present, 1 to 255 bytes (255
    --- is the most RFC 1929 carries); nil to ask for none.
    password?: string
    --- The PAC file served at `GET /proxy.pac`, with no
    --- password asked, to a client that names this proxy by a numeric
    --- address or `localhost`; nil for none.
    pac?: function(): string
    --- Called with a log line for each refused or failed connection, never containing a credential; nil for none.
    log?: function(line: string)
    --- The status page served at `GET /status`, behind
    --- the password where there is one; nil for none.
    status?: function(): string
    --- The home page served to a plain HTTP request through the proxy for a host `own` accepts (such as
    --- `http://laptop/`). Protected by the password like any other proxied request; nil for none.
    home?: function(): string
    --- Reports whether `host` is the proxy's own name, so the proxy serves `home` instead of dialing it; nil for
    --- none.
    own?: function(host: string): boolean
    --- Counters updated across connections. Pass the same [`Stats`] to each [`Proxy.serve`] call, or nil to count
    --- nothing.
    stats?: Stats
    --- The waits' lengths.
    timeouts?: Timeouts
  end

  --- Counters that [`Proxy.serve`] updates as it runs.
  record Stats
    --- Tunnels open now.
    mut open: integer
    --- Tunnels made in all.
    mut served: integer
    --- Requests refused or whose target could not be reached, matching what is logged. Excludes requests that have
    --- not yet sent a password.
    mut refused: integer
    --- Bytes carried from clients to targets.
    mut up: integer
    --- Bytes carried from targets back to clients.
    mut down: integer
  end
end

local HEAD_NS <const> = Clock.seconds(10)
local CONNECT_NS <const> = Clock.seconds(15)
local IDLE_NS <const> = Clock.hours(1)
--- The most bytes read at once, and the most a request may take.
local CHUNK <const> = 16384
--- The realm of the password asked for.
local REALM <const> = "cosmic proxy"
local target <const> = Ip.authority
local send <const> = Front.send
--- The `code` of [`Proxy.outside`]. It is below 0, unlike any HTTP status. That keeps [`Proxy.or_direct`] from
--- mistaking an HTTP 403 dial failure for [`Proxy.outside`] and dialing the host on the machine's own network.
local OUTSIDE_CODE <const> = -403
--- The `code` of [`Proxy.not_carried`] and the HTTP status that signals it to [`Proxy.through`]. No other proxy
--- response uses this status.
local NOT_CARRIED_CODE <const> = -421
local NOT_CARRIED_STATUS <const> = 421
Proxy.NO_HOST = "192.0.2.1"

--- Returns the failure a [`Proxy.Dial`] uses for a host outside its network. [`Proxy.or_direct`] then dials that host
--- on the machine's own network.
function Proxy.outside(words: string): Failure
  return Failure.coded(words, OUTSIDE_CODE)
end

--- Returns the failure a [`Proxy.Dial`] that carries public hosts uses for an address that is neither its network's,
--- public, nor local.
function Proxy.not_carried(words: string): Failure
  return Failure.coded(words, NOT_CARRIED_CODE)
end

--- Resolved settings for one connection.
local record Run
  dial: Proxy.Dial
  dial_plain: Proxy.Dial
  --- Request limits and credentials, including the password.
  terms: Front.Terms
  pac?: function(): string
  status?: function(): string
  home?: function(): string
  own?: function(host: string): boolean
  stats: Proxy.Stats
  log: function(line: string)
  connect: integer
  idle: integer
end

--- Carries bytes both ways between `client` and `far` ([`Tunnel.run`]),
--- counted in `run.stats`. `first` goes to `far` first; `answer`, where
--- given, rewrites what `far` sends.
local function carry(run: Run, client: Net.Conn, far: Net.Conn, first: string, answer?: Wire.ResponseCloser)
  local stats = run.stats
  stats.open, stats.served = stats.open + 1, stats.served + 1
  local _ <close> = Defer.new(function() stats.open = stats.open - 1 end)
  local _ = Tunnel.run({
    conn = client, name = "from the client", first = first,
    filter = Tunnel.through(nil, function(count: integer) stats.up = stats.up + count end),
  }, {
    conn = far, name = "from the far side",
    filter = Tunnel.through(answer, function(count: integer) stats.down = stats.down + count end),
  }, run.idle)
end

--- Returns true if `why` was created by [`Proxy.outside`].
function Proxy.is_outside(why: Failure): boolean
  return why.kind == "library" and why.code == OUTSIDE_CODE
end

--- Returns the refusal for a dial to `host` that fails with `why`.
local function failed(why: Failure): Front.Refusal
  local words = tostring(why)
  if Proxy.is_outside(why) then return Front.refusal(words, 403, "not_allowed") end
  if why.kind == "library" and why.code == NOT_CARRIED_CODE then
    return Front.refusal(words, NOT_CARRIED_STATUS, "not_allowed")
  end
  if why.kind == "timeout" then return Front.unreached(words, Poll.TIMEOUT) end
  return Front.unreached(words, if why.errno ~= 0 then sys.errno_message(why.errno) else "" end)
end

--- Converts another proxy's `status` and `reason` into a dial failure. Only the text after the last ": " is matched
--- as a cause, so a client-chosen host name cannot pass for one (a cause holds a space, and no host name does).
local function answered(status: string, reason: string): Failure
  if status == "504" then return Failure.timeout(reason) end
  local cause = (reason:match("^.*: (.*)$") or reason):lower()
  for _, errno in ipairs({ sys.ECONNREFUSED, sys.ENETUNREACH, sys.EHOSTUNREACH }) do
    if cause == sys.errno_message(errno):lower() then return Failure.system(errno, nil, reason) end
  end
  return Failure.new(reason)
end

--- Returns an HTTP response for the proxy's own page, with `body` of type `kind`.
local function page_reply(kind: string, body: string): string
  return ("HTTP/1.1 200 OK\r\nContent-Type: %s\r\n" ..
    "Content-Length: %d\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n" ..
    "Cross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n%s"):format(kind, #body, body)
end

--- The reply that asks a browser for the password before serving the status page, which is requested from the proxy
--- directly.
local STATUS_AUTH_REPLY <const> = "HTTP/1.1 401 Unauthorized\r\n" ..
  "WWW-Authenticate: Basic realm=\"" .. REALM .. "\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"

--- Reads the rest of a request head after `seen` until the empty line, up to CHUNK bytes, before `deadline`. Returns
--- nil if it does not end in time or within that limit.
local function read_head(conn: Net.Conn, seen: string, deadline: integer): string?
  local head = seen
  while head:find("\r\n\r\n", 1, true) == nil do
    if #head > CHUNK then return nil end
    local data, _ = Front.read_before(conn, deadline, CHUNK)
    if data == nil then return nil end
    head = head .. data
  end
  return head
end

--- Returns true if the Host header `host` is a numeric address or `localhost`, rejecting names that another site
--- could rebind.
local function local_host(host?: string): boolean
  if host == nil then return false end
  local name = host:lower():match("^%[([%x:.]+)%]") or host:lower():gsub(":%d+$", "")
  return name == "localhost" or Ip.address(name) ~= nil
end

--- Returns the value of header `name` (lower case) in `head`, or nil if absent.
local function header_of(head: string, name: string): string?
  for line in head:gmatch("([^\r\n]*)\r\n") do
    if line == "" then break end
    local key, value = line:match("^([^:]+):%s*(.-)%s*$")
    if key ~= nil and Wire.lower(key) == name then return value end
  end
  return nil
end

--- Writes `reply` to `conn`, waiting at most `ns`, and closes it.
local function answer(conn: Net.Conn, reply: string, ns: integer)
  local _ = send(conn, reply, ns)
  Front.close_refused(conn)
end

--- Handles a direct request for one of the proxy's own pages, given its first bytes `seen`. Returns true if the
--- request was for one of those pages.
local function serve_page(run: Run, conn: Net.Conn, seen: string, deadline: integer): boolean
  local page = seen:match("^GET (/[%w._-]*)[ ?]")
  local pac, report = run.pac, run.status
  if not ((page == "/proxy.pac" and pac ~= nil) or (page == "/status" and report ~= nil)) then
    return false
  end
  local head = read_head(conn, seen, deadline)
  if head == nil then
    run.log("refused a proxy page request: headers did not finish in time or exceeded 16 KB")
    answer(conn, Wire.connect_refusal(431, "request headers did not finish in time or exceeded 16 KB"), Clock.seconds(1))
    return true
  end
  -- Another site must not read these pages through a rebound host name or a script tag. The PAC file is a script and
  -- names the network.
  if not local_host(header_of(head, "host")) then
    run.log("refused a proxy page requested using another host's name")
    answer(conn, Wire.connect_refusal(421, "request this page by address or localhost"), Clock.seconds(1))
    return true
  end
  -- A link followed to it is read by the person alone.
  local site = header_of(head, "sec-fetch-site")
  local followed = header_of(head, "sec-fetch-mode") == "navigate" and header_of(head, "sec-fetch-dest") == "document"
  if (site == "cross-site" or site == "same-site") and not followed then
    run.log("refused a proxy page request from another site")
    answer(conn, Wire.connect_refusal(403, "this page cannot be loaded from another site"), Clock.seconds(1))
    return true
  end
  if page == "/proxy.pac" then
    answer(conn, page_reply("application/x-ns-proxy-autoconfig", pac!()), Clock.seconds(5))
    return true
  end
  local digest = run.terms.digest
  if digest ~= nil then
    local given, _ = Front.basic_password(header_of(head, "authorization"))
    if given == nil or not Front.matches(digest, given) then
      if given ~= nil then run.log("refused the status page: wrong credential") end
      answer(conn, STATUS_AUTH_REPLY, Clock.seconds(1))
      return true
    end
  end
  answer(conn, page_reply("text/plain; charset=utf-8", report!()), Clock.seconds(5))
  return true
end

--- Maximum length of another proxy's response head.
local ANSWER_MOST <const> = 4096

--- Returns a dialer that connects through another proxy at `address` using HTTP CONNECT, such as a unix socket with
--- no password. Pass `password` if that proxy requires one. A host the proxy refuses fails with [`Proxy.outside`].
function Proxy.through(address: Net.Address, password?: string): Proxy.Dial
  local credential = if password ~= nil then
    "Proxy-Authorization: Basic " .. Codec.base64("cosmic:" .. password) .. "\r\n" else "" end
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local deadline = Clock.monotonic_ns() + timeout_ns
    local conn, gone = Net.connect(address, { timeout_ns = timeout_ns })
    if conn == nil then return nil, Failure.within(gone, "the proxy") end
    local function failed_by(why: Failure): (Net.Conn) | (nil, Failure)
      local _, _ = conn:close()
      return nil, why
    end
    local function fail(why: string): (Net.Conn) | (nil, Failure)
      return failed_by(Failure.new(why))
    end
    local named = target(host, port)
    if named:find("[%c ]") ~= nil then
      return fail("invalid host name: contains a space or control character")
    end
    if not send(conn, ("CONNECT %s HTTP/1.1\r\nHost: %s\r\n%s\r\n"):format(named, named, credential), timeout_ns) then
      return fail("the proxy closed the connection")
    end
    -- A byte at a time: what follows the head is the target's, for the caller to read.
    local head = ""
    while head:sub(-4) ~= "\r\n\r\n" do
      local left = deadline - Clock.monotonic_ns()
      if left <= 0 then return failed_by(Failure.timeout(Poll.TIMEOUT)) end
      conn:set_timeout(left)
      local byte, why = conn:read(1)
      if byte == nil then return failed_by(why) end
      if byte == false or #head > ANSWER_MOST then
        return fail("the proxy gave no response")
      end
      head = head .. byte
    end
    local status, reason = head:match("^HTTP/1%.%d (%d%d%d) ?([^\r]*)")
    if status == nil then return fail("the proxy gave no response") end
    if status == "403" then
      return failed_by(Proxy.outside(if reason ~= "" then reason! else host .. ": not reachable through the proxy" end))
    end
    if status == tostring(NOT_CARRIED_STATUS) then
      return failed_by(Proxy.not_carried(reason!))
    end
    if status ~= "200" then return failed_by(answered(status, reason!)) end
    conn:set_timeout(nil)
    return conn
  end
end

--- Reports whether `dial` (or the proxy behind [`Proxy.through`]) carries public hosts, such as a tailnet with an
--- exit node. Returns nil and a [`Failure`] if it does not respond. Probes with an address no host has, so nothing is
--- dialed.
function Proxy.carries_out(dial: Proxy.Dial, timeout_ns: integer): (boolean) | (nil, Failure)
  local conn, why = dial(Proxy.NO_HOST, 9, timeout_ns)
  if conn ~= nil then
    local _, _ = conn:close()
    return true
  end
  if Proxy.is_outside(why) then return false end
  if why.kind == "library" and why.code == NOT_CARRIED_CODE then return true end
  return nil, why
end

--- Returns a dialer that tries `dial` first and falls back to the machine's own network when `dial` fails with
--- [`Proxy.outside`], for programs that send every connection through one proxy. It uses no proxy that the environment
--- names. `direct` replaces [`Net.dial`] in
--- tests.
function Proxy.or_direct(dial: Proxy.Dial, direct?: Proxy.Dial): Proxy.Dial
  local beside = direct or function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    -- The environment can name the very proxy that dials here.
    return Net.dial(host, port, { timeout_ns = timeout_ns, proxy = false })
  end
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local conn, why = dial(host, port, timeout_ns)
    if conn ~= nil then return conn end
    if not Proxy.is_outside(why) then return nil, why end
    return beside(host, port, timeout_ns)
  end
end

--- Returns the resolved settings from `opts`, with defaults applied.
local function chosen(opts: Proxy.Options): Run
  local password = opts.password
  if password ~= nil and (#password == 0 or #password > 255) then
    error("net.proxy: password must be 1 to 255 bytes", 3)
  end
  local t = opts.timeouts or {}
  local stats: Proxy.Stats = opts.stats or { open = 0, served = 0, refused = 0, up = 0, down = 0 }
  local log = opts.log
  local head = t.head_ns or HEAD_NS
  return {
    dial = opts.dial, dial_plain = opts.dial_plain or opts.dial, pac = opts.pac, status = opts.status, home = opts.home, own = opts.own, stats = stats,
    -- Every line the proxy logs is of a refusal or a failure.
    log = function(line: string)
      stats.refused = stats.refused + 1
      if log ~= nil then log(line) end
    end,
    terms = {
      digest = if password ~= nil then Hash.sha256(password) else nil end, secret = "the proxy's password",
      realm = REALM, server = "the proxy", first_ns = head, head_ns = head, cap = CHUNK,
    },
    connect = t.connect_ns or CONNECT_NS, idle = t.idle_ns or IDLE_NS,
  }
end

--- Forwards `conn` (a client speaking its own protocol, not a proxy protocol) to `host` at `port` using `opts.dial`
--- until both sides finish sending. The caller closes `conn`. Reads only `dial`, `log`, `stats`, and `timeouts` from
--- `opts`, and requires no password.
function Proxy.forward(conn: Net.Conn, host: string, port: integer, opts: Proxy.Options)
  local run = chosen(opts)
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    return
  end
  carry(run, conn, far, "")
  local _, _ = far:close()
end

--- Serves one client connection, as the module's header says, until its
--- tunnel ends; the caller closes `conn` ([`Net.serve`] does). Raises
--- where `opts.password` is empty or longer than 255 bytes.
function Proxy.serve(conn: Net.Conn, opts: Proxy.Options)
  local run = chosen(opts)
  local deadline = Clock.monotonic_ns() + run.terms.first_ns
  local first, _ = Front.read_before(conn, deadline, CHUNK)
  if first == nil then return end
  local protocol = Front.protocol(first)
  local asked = Front.read(conn, protocol, first, deadline, run.terms)
  local refused = asked.refused
  if refused ~= nil then
    if refused.cause == "closed" then return end
    if protocol == "connect" and refused.cause == "request" and serve_page(run, conn, asked.rest, deadline) then
      return
    end
    -- A client sends its credential once asked: no news until it is wrong.
    if refused.cause ~= "unauthenticated" then
      run.log(("refused %s request: %s"):format(if protocol == "socks5" then "a SOCKS5" else "a" end, refused.reason))
    end
    Front.refuse(conn, protocol, refused, run.terms)
    return
  end
  local host, port, forward = asked.host, asked.port, asked.forward
  local home, own = run.home, run.own
  if forward ~= nil and home ~= nil and own ~= nil and own(host) then
    -- `/` alone: a browser asks for an icon too, and each page pings every peer.
    answer(conn, if port == 80 and forward:find("^GET / HTTP/") ~= nil then
      page_reply("text/html; charset=utf-8", home()) else
      Wire.connect_refusal(404, "the proxy's own host serves only its home page") end, Clock.seconds(5))
    return
  end
  local dial = if forward ~= nil then run.dial_plain else run.dial end
  local far, why = dial(host, port, run.connect)
  if far == nil then
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    Front.refuse(conn, protocol, failed(why), run.terms, forward ~= nil and forward:sub(1, 5) ~= "HEAD ")
    return
  end
  if forward ~= nil then
    carry(run, conn, far, forward .. asked.rest, Wire.response_closer())
  elseif Front.accept(conn, protocol, run.idle) then
    carry(run, conn, far, asked.rest)
  end
  local _, _ = far:close()
end

return Proxy
