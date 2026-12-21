--- A proxy into a tailnet: one port that takes HTTP CONNECT, plain HTTP
--- to an absolute `http://` URL and SOCKS5, and reaches each target
--- through a [`cosmic.tailnet`] node of this process. A machine with no
--- Tailscale of its own (no root, no TUN device, no change to its routes
--- or DNS) reaches the tailnet through it: a browser by a proxy setting
--- or the PAC file the proxy serves, a command line by `curl -x`,
--- `ssh -o ProxyCommand` or `ALL_PROXY`. `cosmic tailnet proxy` runs one.
---
---     Poll.run(function()
---       local node = assert(Tailnet.start{ hostname = "laptop-proxy", state = dir })
---       assert(Net.serve{
---         listeners = { Net.tcp("127.0.0.1", 1080) },
---         serve = function(conn: Net.Conn)
---           Proxy.serve(conn, { dial = Proxy.tailnet(node), pac = function(): string
---             return Proxy.pac("127.0.0.1:1080", Proxy.suffix(node))
---           end })
---         end,
---       })
---     end)
---
--- Each connection is read as its first byte says: 5, SOCKS5's version,
--- is SOCKS5, and any other byte HTTP. The requests are read as the
--- sandbox relay ([`cosmic.sandbox`]) reads its own, and a refusal names
--- why. A target is a host and a port: a MagicDNS name of the
--- tailnet (`wiki.example.ts.net`, or `wiki` under the node's own
--- suffix), a Tailscale Service's name, or an address of the tailnet.
--- [`Proxy.tailnet`] dials only those: the proxy carries nothing to the
--- internet, so a browser that sends it everything reaches only the
--- tailnet. `GET /proxy.pac` asked of the proxy itself, not through it,
--- gets [`Options.pac`]: a PAC file that sends the tailnet's names and
--- addresses to the proxy and the rest direct.
---
--- With [`Options.password`] every connection presents it before
--- anything else: a CONNECT or plain request as the password of a Basic
--- `Proxy-Authorization` (any user name), and SOCKS5 by RFC 1929's
--- username and password (any user name), the only method then offered.
--- The PAC file is served all the same: a browser fetches it with no
--- credential, and it holds none, only the tailnet's suffix. Without one, whoever reaches the port acts as the node's
--- user on the tailnet: listen on the loopback alone.
---
--- The target's own protocol runs end to end through the tunnel: TLS to
--- a service's ts.net name is between the client and the service, and
--- the proxy reads none of it. A plain HTTP request carries one exchange,
--- its response told to close the connection.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local type Tailnet = require("cosmic.tailnet")
local Wire = require("internal.cosmic.relay_wire")

local record Proxy
  --- Connects to `host` (a name or a numeric address, as the request
  --- wrote it) at `port`, waiting at most `timeout_ns`: the connection,
  --- or nil and a [`Failure`] whose message the client is shown.
  type Dial = function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)

  --- What [`Proxy.tailnet`] dials through: a [`cosmic.tailnet`] node, or
  --- a test's stand-in.
  interface Node
    --- The address of a name of the tailnet, as [`Tailnet.Node.lookup`].
    lookup: function(Node, name: string): string?
    --- Connects over the tailnet, as [`Tailnet.Node.dial`].
    dial: function(Node, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
  end

  --- How long each wait may last, in nanoseconds; a nil field takes its
  --- default.
  record Timeouts
    --- A request (and its credential) to be read whole (10 seconds).
    head?: integer
    --- A connection to the target to be made (15 seconds): a peer
    --- reached first through DERP takes a handshake or two.
    connect?: integer
    --- No byte in either direction of a tunnel (1 hour): a browser
    --- holds a connection to a page open while it is shown.
    idle?: integer
  end

  --- What [`Proxy.serve`] takes.
  record Options
    --- How a target is reached: [`Proxy.tailnet`] of a node.
    dial: Dial
    --- The password every connection must present, 1 to 255 bytes (255
    --- is the most RFC 1929 carries); nil to ask for none.
    password?: string
    --- The PAC file served at `GET /proxy.pac` ([`Proxy.pac`]), with no
    --- password asked; nil for none.
    pac?: function(): string
    --- Where a line goes for each connection refused or failed, never
    --- holding a credential; nil for none.
    log?: function(line: string)
    --- The waits' lengths.
    timeouts?: Timeouts
  end
end

local HEAD_NS <const> = Clock.seconds(10)
local CONNECT_NS <const> = Clock.seconds(15)
local IDLE_NS <const> = Clock.hours(1)
--- The most bytes read at once, and the most a request may take.
local CHUNK <const> = 16384
--- What a refusal of [`Proxy.tailnet`] says, which [`failed`] looks for.
local OUTSIDE <const> = "the proxy reaches the tailnet alone"
--- The ranges of Tailscale's addresses, as [`cosmic.tailnet`] reads them.
local TAILSCALE_V4 <const> = assert(Ip.prefix("100.64.0.0/10"))
local TAILSCALE_V6 <const> = assert(Ip.prefix("fd7a:115c:a1e0::/48"))
--- Of those, 4via6: a subnet router's way to the hosts of its routes,
--- which the node does not take (see the TODO below).
local VIA6 <const> = assert(Ip.prefix("fd7a:115c:a1e0:b1a::/64"))

--- `host:port`, an IPv6 host in brackets.
local function target(host: string, port: integer): string
  if host:find(":", 1, true) then host = "[" .. host .. "]" end
  return host .. ":" .. tostring(port)
end

--- Whether `address`, a numeric address, is one of the tailnet's.
local function on_tailnet(address: string): boolean
  local bytes = Packet.address(address)
  if bytes == nil then return false end
  return Ip.contains(TAILSCALE_V4, bytes) or (Ip.contains(TAILSCALE_V6, bytes) and not Ip.contains(VIA6, bytes))
end

-- TODO: subnet routes (a peer's advertised ranges, and their 4via6
-- addresses) and names the tailnet's own DNS servers answer (split DNS)
-- are refused; waits on [`cosmic.tailnet`] taking subnet routes and
-- resolving through those servers (its own TODOs).

--- Dials through `node` the targets of its tailnet alone: a name its map
--- holds ([`Tailnet.Node.lookup`]) or a numeric address in Tailscale's
--- ranges (100.64.0.0/10, fd7a:115c:a1e0::/48, but 4via6). Any other is refused
--- with a [`Failure`] saying so, before a packet is sent.
function Proxy.tailnet(node: Proxy.Node): Proxy.Dial
  return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local address = node:lookup(host)
    if address == nil then
      return nil, Failure.new(host .. " is no name of the tailnet (" .. OUTSIDE .. ")")
    end
    if not on_tailnet(address) then
      return nil, Failure.new(address .. " is no address of the tailnet (" .. OUTSIDE .. ")")
    end
    return node:dial(address, port, { timeout_ns = timeout_ns })
  end
end

--- The MagicDNS suffix of `node`'s tailnet (`example.ts.net`): its own
--- name past the first label, or the name where it has one label alone,
--- as [`Tailnet.Node.lookup`] reads it. "" before its first map.
function Proxy.suffix(node: Tailnet.Node): string
  local map = node:netmap()
  if map == nil then return "" end
  local own = map.self.name:lower():gsub("^%.+", ""):gsub("%.+$", "")
  return own:match("^[^.]+%.(.+)$") or own
end

--- A PAC file that sends to the proxy at `proxy` (`127.0.0.1:1080`) a
--- request to a name under `suffix` (`example.ts.net`; none where "")
--- or to an address of the tailnet, written as a number, and every
--- other request direct. It never resolves a name: a browser's
--- `isInNet` would look up every host it is asked of.
function Proxy.pac(proxy: string, suffix: string): string
  local lines: mut {string} = {
    "function FindProxyForURL(url, host) {",
    "  host = host.toLowerCase().replace(/\\.$/, \"\");",
  }
  if suffix ~= "" then
    local quoted = suffix:lower():gsub("[^%w.-]", "")
    lines[#lines + 1] = ("  if (host === %q || dnsDomainIs(host, %q)) return %q;"):format(quoted, "." .. quoted,
      "PROXY " .. proxy)
  end
  lines[#lines + 1] = ("  if (/^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.[0-9]+\\.[0-9]+$/.test(host)) return %q;")
    :format("PROXY " .. proxy)
  lines[#lines + 1] = ("  if (/^\\[?fd7a:115c:a1e0:/.test(host)) return %q;"):format("PROXY " .. proxy)
  lines[#lines + 1] = "  return \"DIRECT\";"
  lines[#lines + 1] = "}"
  return table.concat(lines, "\n") .. "\n"
end

--- One connection's settings, each chosen.
local record Run
  dial: Proxy.Dial
  digest?: string
  pac?: function(): string
  log: function(line: string)
  head: integer
  connect: integer
  idle: integer
end

--- Whether `given` is the password, compared in constant time: both are
--- hashed to a fixed length, and every byte of the digests is compared.
local function is_password(run: Run, given: string): boolean
  local want = assert(run.digest)
  local have = Hash.sha256(given)
  local diff = 0
  for i = 1, #want do
    diff = diff | (String.byte_at(have, i) ~ String.byte_at(want, i))
  end
  return diff == 0
end

--- The password of a Basic `Proxy-Authorization` value, or nil.
local function basic_password(authorization?: string): string?
  if authorization == nil then return nil end
  local scheme, rest = authorization:match("^(%S+)%s+(.-)%s*$")
  if scheme == nil or rest == nil or Wire.lower(scheme) ~= "basic" then return nil end
  local decoded, _ = Codec.unbase64(rest)
  if decoded == nil then return nil end
  return decoded:match("^[^:]*:(.*)$")
end

--- `conn`'s next bytes before `deadline`: the bytes, or nil and why ("" at
--- the end).
local function read_before(conn: Net.Conn, deadline: integer): string?, string
  local left = deadline - Clock.monotonic_ns()
  if left <= 0 then return nil, Poll.TIMEOUT end
  conn:set_timeout(left)
  local data, why = conn:read(CHUNK)
  if data == nil then return nil, why.message end
  if data == false then return nil, "" end
  return data, ""
end

--- Sends `text`, waiting at most `ns`: whether it went.
local function send(conn: Net.Conn, text: string, ns: integer): boolean
  conn:set_timeout(ns)
  local ok, _ = conn:write(text)
  return ok == true
end

--- Carries bytes both ways between `client` and `far` until both have
--- ended what they send, one fails, or no byte moves either way for
--- `run.idle`. A side that ends is passed on as a half-close. `first`
--- goes to `far` first; `answer`, where given, rewrites what `far` sends.
local function carry(run: Run, client: Net.Conn, far: Net.Conn, first: string, answer?: Wire.ResponseCloser)
  local stamp = Clock.monotonic_ns()
  local over = false
  local function pump(from: Net.Conn, to: Net.Conn, rewrite?: Wire.ResponseCloser)
    while not over do
      local left = run.idle - (Clock.monotonic_ns() - stamp)
      if left <= 0 then
        over = true
        return
      end
      from:set_timeout(left)
      local data, why = from:read(CHUNK)
      if over then return end
      if data == false then
        local _, _ = to:shutdown("write")
        return
      end
      if data == nil then
        if why.kind ~= "timeout" then
          over = true
          return
        end
      else
        local out: string = data
        if rewrite ~= nil then
          local rewritten, _ = rewrite:feed(data)
          if rewritten == nil then
            over = true
            return
          end
          out = rewritten
        end
        stamp = Clock.monotonic_ns()
        if out ~= "" and not send(to, out, run.idle) then
          over = true
          return
        end
      end
    end
  end
  if first ~= "" and not send(far, first, run.idle) then return end
  local down = Poll.spawn(function()
    pump(far, client, answer)
    -- One side failing ends the other's wait, a write to the far side too.
    if over then
      local _, _ = client:close()
      local _, _ = far:close()
    end
  end)
  pump(client, far)
  if over then
    local _, _ = far:close()
    local _, _ = client:close()
  end
  local _, _ = down:join()
end

--- Ends a refused connection after its reply: the client's side is shut
--- and what it still sends read for a moment, so the reply is not lost to
--- a reset that unread bytes make.
local function close_refused(conn: Net.Conn)
  local _, _ = conn:shutdown("write")
  conn:set_timeout(Clock.ms(200))
  for _ = 1, 2 do
    local data, _ = conn:read(CHUNK)
    if data == nil or data == false then break end
  end
end

--- The status of a CONNECT reply, and the SOCKS5 reply, for a dial that
--- failed with `why`.
local function failed(why: Failure): integer, Wire.SocksReply
  local words = Wire.lower(tostring(why))
  -- First: Proxy.tailnet's words name the host the client asked for,
  -- which may hold any of the words below.
  if words:find(OUTSIDE, 1, true) ~= nil then return 403, "not_allowed" end
  if why.message == Poll.TIMEOUT or words:find("timed out", 1, true) ~= nil then
    return 504, "ttl_expired"
  end
  if words:find("refused", 1, true) ~= nil then return 502, "refused" end
  return 502, "host_unreachable"
end

--- The PAC file's reply.
local function pac_reply(body: string): string
  return ("HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig\r\n" ..
    "Content-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n%s"):format(#body, body)
end

--- The reply refusing a request with no (or a wrong) credential.
local AUTH_REPLY <const> = "HTTP/1.1 407 Proxy Authentication Required\r\n" ..
  "Proxy-Authenticate: Basic realm=\"cosmic tailnet proxy\"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"

--- Serves an HTTP connection whose first bytes are `first`.
local function serve_http(run: Run, conn: Net.Conn, first: string)
  local deadline = Clock.monotonic_ns() + run.head
  local reader = Wire.connect_reader()
  local all = ""
  local pending = first
  local request: Wire.Connect
  while true do
    local data: string?
    local why = ""
    if pending ~= "" then
      data, pending = pending, ""
    else
      data, why = read_before(conn, deadline)
    end
    if data == nil then
      if why == Poll.TIMEOUT then
        local _ = send(conn, Wire.connect_refusal(408, "request not received within " .. String.counted(run.head // Clock.seconds(1), "second")),
          Clock.seconds(1))
        close_refused(conn)
      end
      return
    end
    all = all .. data
    request = reader:feed(data)
    if request.status ~= "more" then break end
  end
  if request.status == "refused" then
    -- The proxy's own page: asked of it, not through it.
    if run.pac ~= nil and all:find("^GET /proxy%.pac[ ?]") ~= nil then
      local _ = send(conn, pac_reply(assert(run.pac)()), Clock.seconds(5))
      close_refused(conn)
      return
    end
    local status = assert(request.http_status)
    run.log("refused a request: " .. assert(request.reason))
    if status ~= 0 then
      local _ = send(conn, Wire.connect_refusal(status, assert(request.reason)), Clock.seconds(1))
    end
    close_refused(conn)
    return
  end
  if run.digest ~= nil then
    local password = basic_password(request.authorization)
    if password == nil or not is_password(run, password) then
      run.log("refused a request with no or a wrong credential")
      local _ = send(conn, AUTH_REPLY, Clock.seconds(1))
      close_refused(conn)
      return
    end
  end
  local host, port = assert(request.host), assert(request.port)
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    local status = failed(why)
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    local _ = send(conn, Wire.connect_refusal(status, tostring(why)), Clock.seconds(1))
    close_refused(conn)
    return
  end
  local leftover = all:sub(request.consumed + 1)
  local forward = request.forward
  if forward ~= nil then
    carry(run, conn, far, forward .. leftover, Wire.response_closer())
  else
    if not send(conn, Wire.connect_ok(), run.idle) then
      local _, _ = far:close()
      return
    end
    carry(run, conn, far, leftover)
  end
  local _, _ = far:close()
end

--- The bytes a client sent past the message read so far.
local record Pending
  mut rest: string
end

--- Reads from `conn` into a reader fed by `feed` until it decides, before
--- `deadline`: what it decided, `pending.rest` then the bytes after it; or
--- nil where the client closed or the wait ran out. `pending.rest` is fed
--- first.
local function decide<T>(conn: Net.Conn, deadline: integer, pending: Pending, feed: function(string): T,
                         status: function(T): Wire.Status, consumed: function(T): integer): T?
  local held = ""
  local rest = pending.rest
  pending.rest = ""
  while true do
    local data: string
    if rest ~= "" then
      data, rest = rest, ""
    else
      local got, _ = read_before(conn, deadline)
      if got == nil then return nil end
      data = got
    end
    held = held .. data
    local answer = feed(data)
    if status(answer) ~= "more" then
      pending.rest = held:sub(consumed(answer) + 1)
      return answer
    end
    if #held > CHUNK then return nil end
  end
end

--- Serves a SOCKS5 connection whose first bytes are `first`.
local function serve_socks(run: Run, conn: Net.Conn, first: string)
  local deadline = Clock.monotonic_ns() + run.head
  local wants_password = run.digest ~= nil
  local greeting = Wire.socks_greeting_reader(wants_password)
  local pending: Pending = { rest = first }
  local greeted = decide(conn, deadline, pending, function(chunk: string): Wire.SocksGreeting
    return greeting:feed(chunk)
  end, function(g: Wire.SocksGreeting): Wire.Status return g.status end,
    function(g: Wire.SocksGreeting): integer return g.consumed end)
  if greeted == nil then return end
  if greeted.status == "refused" then
    run.log(if greeted.method == 255 and wants_password then
      "refused a SOCKS5 client that offered no username/password authentication" else
      "refused a SOCKS5 greeting: " .. assert(greeted.reason) end)
    if greeted.method == 255 then
      local _ = send(conn, Wire.socks_method_reply(255), Clock.seconds(1))
    end
    close_refused(conn)
    return
  end
  if not send(conn, Wire.socks_method_reply(assert(greeted.method)), run.head) then return end
  if wants_password then
    local auth = Wire.socks_auth_reader()
    local given = decide(conn, deadline, pending, function(chunk: string): Wire.SocksAuth
      return auth:feed(chunk)
    end, function(a: Wire.SocksAuth): Wire.Status return a.status end,
      function(a: Wire.SocksAuth): integer return a.consumed end)
    if given == nil then return end
    if given.status == "refused" or not is_password(run, assert(given.password)) then
      run.log("refused a SOCKS5 client with no or a wrong credential")
      local _ = send(conn, Wire.socks_auth_reply(false), Clock.seconds(1))
      close_refused(conn)
      return
    end
    if not send(conn, Wire.socks_auth_reply(true), run.head) then return end
  end
  local reader = Wire.socks_request_reader()
  local request = decide(conn, deadline, pending, function(chunk: string): Wire.SocksRequest
    return reader:feed(chunk)
  end, function(r: Wire.SocksRequest): Wire.Status return r.status end,
    function(r: Wire.SocksRequest): integer return r.consumed end)
  if request == nil then return end
  if request.status == "refused" then
    run.log("refused a SOCKS5 request: " .. assert(request.reason))
    local _ = send(conn, Wire.socks_reply(assert(request.reply)), Clock.seconds(1))
    close_refused(conn)
    return
  end
  local host, port = assert(request.host), assert(request.port)
  local far, why = run.dial(host, port, run.connect)
  if far == nil then
    local _, reply = failed(why)
    run.log(("%s: %s"):format(target(host, port), tostring(why)))
    local _ = send(conn, Wire.socks_reply(reply), Clock.seconds(1))
    close_refused(conn)
    return
  end
  if send(conn, Wire.socks_reply("succeeded"), run.idle) then
    carry(run, conn, far, pending.rest)
  end
  local _, _ = far:close()
end

--- Serves one client connection, as the module's header says, until its
--- tunnel ends; the caller closes `conn` ([`Net.serve`] does). Raises
--- where `opts.password` is empty or longer than 255 bytes.
function Proxy.serve(conn: Net.Conn, opts: Proxy.Options)
  local password = opts.password
  if password ~= nil and (#password == 0 or #password > 255) then
    error("tailnet proxy: a password is 1 to 255 bytes", 2)
  end
  local t = opts.timeouts or {}
  local run: Run = {
    dial = opts.dial, pac = opts.pac, log = opts.log or function(_: string) end,
    digest = if password ~= nil then Hash.sha256(password) else nil end,
    head = t.head or HEAD_NS, connect = t.connect or CONNECT_NS, idle = t.idle or IDLE_NS,
  }
  local first, _ = read_before(conn, Clock.monotonic_ns() + run.head)
  if first == nil then return end
  if first:byte(1) == 5 then
    serve_socks(run, conn, first)
  else
    serve_http(run, conn, first)
  end
end

return Proxy
