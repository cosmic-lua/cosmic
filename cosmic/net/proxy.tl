--- A proxy: a port that takes HTTP CONNECT, plain HTTP to an absolute
--- `http://` URL and SOCKS5, and reaches each target by a function it is
--- given ([`Proxy.Dial`]): over a tailnet, a WireGuard tunnel, or both
--- ([`cosmic.net.router`]), say. A browser uses it by a
--- proxy setting or the PAC file it serves, a command line by `curl -x`,
--- `ssh -o ProxyCommand` or `ALL_PROXY`, and a program by [`Proxy.through`].
---
---     local function dial(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
---       return Net.dial(host, port, { timeout_ns = timeout_ns })
---     end
---     assert(Net.serve{
---       listeners = { Net.tcp("127.0.0.1", 1080) },
---       serve = function(conn: Net.Conn) Proxy.serve(conn, { dial = dial }) end,
---     })
---
--- Each connection is read as its first byte says: 5, SOCKS5's version,
--- is SOCKS5, and any other byte HTTP. The requests are read as the
--- sandbox relay ([`cosmic.sandbox`]) reads its own, and a refusal names
--- why. `GET /proxy.pac` asked of the proxy itself, not through it, gets
--- [`Options.pac`], `GET /status` gets [`Options.status`], and
--- `GET http://<the proxy's own name>/` made through it [`Options.home`].
---
--- With [`Options.password`] every connection presents it before
--- anything else: a CONNECT or plain request as the password of a Basic
--- `Proxy-Authorization` (any user name), and SOCKS5 by RFC 1929's
--- username and password (any user name), the only method then offered.
--- The PAC file is served all the same: a browser fetches it with no
--- credential, so it is to hold none. Without a password, whoever
--- reaches the port reaches what the proxy does: listen on the loopback
--- alone.
---
--- The first two pages are served to a request whose `Host` is a numeric
--- address or `localhost`, and not to another site's page: a request by
--- any other name gets a 421, and another site's script or fetch a 403.
---
--- The target's own protocol runs end to end through the tunnel: TLS is
--- between the client and the target, and the proxy reads none of it. A
--- plain HTTP request carries one exchange, its response told to close
--- the connection.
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
  --- An address no host has (RFC 5737), which [`Proxy.carries_out`] asks for: a
  --- [`Proxy.Dial`] fails for it at once, [`Proxy.not_carried`] where it
  --- carries public hosts and else [`Proxy.outside`].
  NO_HOST: string
  --- Connects to `host` (a name or a numeric address, as the request
  --- wrote it) at `port`, waiting at most `timeout_ns`: the connection,
  --- or nil and a [`Failure`] whose message the client is shown.
  type Dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)

  --- How long each wait may last, in nanoseconds; a nil field takes its
  --- default.
  record Timeouts
    --- A request (and its credential) to be read whole, from the
    --- connection's start, and a SOCKS5 request once its credential has
    --- passed (10 seconds).
    head_ns?: integer
    --- A connection to the target to be made (15 seconds): one
    --- through a relay takes a handshake or two.
    connect_ns?: integer
    --- No byte in either direction of a tunnel (1 hour): a browser
    --- holds a connection to a page open while it is shown.
    idle_ns?: integer
  end

  --- What [`Proxy.serve`] takes.
  record Options
    --- How a target is reached: a [`cosmic.net.router`]'s `dialer`, a
    --- [`cosmic.wireguard`] tunnel's, or any other.
    dial: Dial
    --- The password every connection must present, 1 to 255 bytes (255
    --- is the most RFC 1929 carries); nil to ask for none.
    password?: string
    --- The PAC file served at `GET /proxy.pac`, with no
    --- password asked, to a client that names this proxy by a numeric
    --- address or `localhost`; nil for none.
    pac?: function(): string
    --- Where a line goes for each connection refused or failed, never
    --- holding a credential; nil for none.
    log?: function(line: string)
    --- The status page served at `GET /status`, behind
    --- the password where there is one; nil for none.
    status?: function(): string
    --- The home page served to a plain HTTP request
    --- made through the proxy for a name `own` takes (the proxy node's
    --- own, `http://laptop/`), behind the password as any request
    --- through it; nil for none.
    home?: function(): string
    --- Whether a host asked of the proxy is its own, whose `home` it
    --- serves rather than dial it; nil for none.
    own?: function(host: string): boolean
    --- What the proxy has done, counted across its connections: one
    --- [`Stats`] given to each [`Proxy.serve`]; nil to count nothing.
    stats?: Stats
    --- The waits' lengths.
    timeouts?: Timeouts
  end

  --- What a proxy has done, which [`Proxy.serve`] counts as it goes.
  record Stats
    --- Tunnels open now.
    mut open: integer
    --- Tunnels made in all.
    mut served: integer
    --- Requests refused, or whose target could not be reached, as the
    --- log tells them: not a request yet to send its password.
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
--- The `code` of [`Proxy.outside`]: below 0, as no HTTP status is, so a dial that failed on an HTTP answer of 403 is
--- not taken for it, and its host dialed on the machine's own network ([`Proxy.or_direct`]).
local OUTSIDE_CODE <const> = -403
--- The `code` of [`Proxy.not_carried`], and the HTTP status that tells it to
--- [`Proxy.through`], which no other answer of the proxy has.
local NOT_CARRIED_CODE <const> = -421
local NOT_CARRIED_STATUS <const> = 421
Proxy.NO_HOST = "192.0.2.1"

--- What a [`Proxy.Dial`] fails with for a host that is not its network's to
--- reach: [`Proxy.or_direct`] then dials it on the machine's own network.
function Proxy.outside(words: string): Failure
  return Failure.coded(words, OUTSIDE_CODE)
end

--- What a [`Proxy.Dial`] that carries public hosts fails with for an
--- address that is neither its network's, nor public, nor local.
function Proxy.not_carried(words: string): Failure
  return Failure.coded(words, NOT_CARRIED_CODE)
end

--- One connection's settings, each chosen.
local record Run
  dial: Proxy.Dial
  --- What a request is held to, the password among it.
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

--- Whether `why` is [`Proxy.outside`]'s.
function Proxy.is_outside(why: Failure): boolean
  return why.kind == "library" and why.code == OUTSIDE_CODE
end

--- The refusal that tells of a dial to `host` that failed with `why`.
local function failed(why: Failure): Front.Refusal
  local words = tostring(why)
  if Proxy.is_outside(why) then return Front.refusal(words, 403, "not_allowed") end
  if why.kind == "library" and why.code == NOT_CARRIED_CODE then
    return Front.refusal(words, NOT_CARRIED_STATUS, "not_allowed")
  end
  if why.kind == "timeout" then return Front.unreached(words, Poll.TIMEOUT) end
  return Front.unreached(words, if why.errno ~= 0 then sys.errno_message(why.errno) else "" end)
end

--- The failure of a dial that another proxy answered with `status` and
--- `reason`, whose words alone say the cause. The client chose the
--- host's name, which must not pass for one: a cause is all that is past
--- the last ": ", and holds a space, as no host does.
local function answered(status: string, reason: string): Failure
  if status == "504" then return Failure.timeout(reason) end
  local cause = (reason:match("^.*: (.*)$") or reason):lower()
  for _, errno in ipairs({ sys.ECONNREFUSED, sys.ENETUNREACH, sys.EHOSTUNREACH }) do
    if cause == sys.errno_message(errno):lower() then return Failure.system(errno, nil, reason) end
  end
  return Failure.new(reason)
end

--- A reply of the proxy's own page, `body` of type `kind`.
local function page_reply(kind: string, body: string): string
  return ("HTTP/1.1 200 OK\r\nContent-Type: %s\r\n" ..
    "Content-Length: %d\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n" ..
    "Cross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n%s"):format(kind, #body, body)
end

--- The reply asking a browser for the password before the status page,
--- which it asks of the proxy as of a server, not through it.
local STATUS_AUTH_REPLY <const> = "HTTP/1.1 401 Unauthorized\r\n" ..
  "WWW-Authenticate: Basic realm=\"" .. REALM .. "\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"

--- The whole head of a request whose first bytes, `seen`, are read: read
--- on until its empty line, at most CHUNK bytes, before `deadline`; nil
--- where it does not end so.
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

--- Whether `host`, a Host header, names this machine by number or as
--- `localhost`: no name a page elsewhere could rebind.
local function local_host(host?: string): boolean
  if host == nil then return false end
  local name = host:lower():match("^%[([%x:.]+)%]") or host:lower():gsub(":%d+$", "")
  return name == "localhost" or Ip.address(name) ~= nil
end

--- The value of the header `name` (lower case) in `head`; nil where it
--- has none.
local function header_of(head: string, name: string): string?
  for line in head:gmatch("([^\r\n]*)\r\n") do
    if line == "" then break end
    local key, value = line:match("^([^:]+):%s*(.-)%s*$")
    if key ~= nil and Wire.lower(key) == name then return value end
  end
  return nil
end

--- Answers `conn` with `reply`, waiting at most `ns`, and ends it.
local function answer(conn: Net.Conn, reply: string, ns: integer)
  local _ = send(conn, reply, ns)
  Front.close_refused(conn)
end

--- Answers a request for one of the proxy's own pages, asked of it and not
--- through it, whose first bytes are `seen`: whether it was one.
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
  -- A page of another site must not read these, by a name rebound to
  -- this address or by a script tag: the PAC file is a script, and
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

--- How long the head of another proxy's answer may be.
local ANSWER_MOST <const> = 4096

--- Dials through another process's proxy at `address`, by HTTP CONNECT:
--- the unix socket one listens at with no password, say. `password` is
--- the one it asks for, where it does. A host it refuses to reach fails
--- with [`Proxy.outside`].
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

--- Whether `dial`, or the proxy that [`Proxy.through`] made it of, carries
--- public hosts, as one of a tailnet with an exit node does; nil and a
--- [`Failure`] where it does not answer. It is asked for an address that
--- no host has, and dials nothing.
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

--- `dial`, and for a host it says is outside ([`Proxy.outside`]), the machine's
--- own network: for a program that sends its every connection to one
--- proxy. `direct` stands in for [`Net.dial`] in a test.
function Proxy.or_direct(dial: Proxy.Dial, direct?: Proxy.Dial): Proxy.Dial
  local beside = direct or function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    return Net.dial(host, port, { timeout_ns = timeout_ns })
  end
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local conn, why = dial(host, port, timeout_ns)
    if conn ~= nil then return conn end
    if not Proxy.is_outside(why) then return nil, why end
    return beside(host, port, timeout_ns)
  end
end

--- The settings `opts` asks for, each chosen.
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
    dial = opts.dial, pac = opts.pac, status = opts.status, home = opts.home, own = opts.own, stats = stats,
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

--- Joins `conn`, a client that speaks its own protocol and no proxy's, to
--- `port` of `host` by `opts.dial` until both have ended what they send;
--- the caller closes `conn`. Of `opts` it reads `dial`, `log`, `stats`
--- and `timeouts`: it asks for no password.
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
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    Front.refuse(conn, protocol, failed(why), run.terms)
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
