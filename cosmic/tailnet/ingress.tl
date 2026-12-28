--- Tailscale Funnel's node side: the listener that accepts connections from the public internet
--- ([`cosmic.tailnet.Node.listen_funnel`]), and the request a Tailscale ingress server uses to hand the node a
--- connection.
---
--- An ingress server is a peer granted the `https://tailscale.com/cap/ingress` capability by policy. It connects over
--- the tailnet to the node's peerapi port (from the node's Hostinfo) and sends `POST /v0/ingress`.
--- `Tailscale-Ingress-Src` holds the client's address, and `Tailscale-Ingress-Target` holds the name and port the
--- client requested. After the 101 response, the connection carries the client's bytes: a TLS session to the node's
--- own name. This follows Go's `ipn/ipnlocal` (`peerapi.go`, `serve.go`).

-- TODO: the rest of Go's peerapi (Taildrop's files, an exit node's DNS):
-- answered 404; waits on a program that takes files or is an exit node.

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local type Json = require("cosmic.json")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Url = require("cosmic.url")
local Waits = require("internal.cosmic.waits")

--- Checked before `accept` takes a queued connection: a call that finds one queued never waits (where cancellation is
--- normally checked), and a call whose wait just ended may be cancelled before it proceeds.
local task_cancelled = assert(Waits.cancelled, "tailnet: cosmic.poll sets cancelled as it loads")

--- Called before accept takes anything: a loop that always has
--- something queued never waits, so no other task could run to cancel it.
local give_way = assert(Waits.give_way, "tailnet: cosmic.poll sets give_way as it loads")

--- How long a peer has to send its request.
local REQUEST_NS <const> = Clock.seconds(10)
--- Default number of queued connections a listener holds before `accept` takes them.
local BACKLOG <const> = 128
--- Maximum bytes in a request's head, and in its body (the body carries nothing).
local HEAD_MOST <const> = 16 * 1024
local BODY_MOST <const> = 1024

--- The node attributes Funnel needs, as Go's `ipn.CheckFunnelAccess`
--- reads them.
local HTTPS <const> = "https"
local FUNNEL <const> = "funnel"
local FUNNEL_PORTS <const> = "https://tailscale.com/cap/funnel-ports"

--- A listener for connections from the public internet, returned by [`cosmic.tailnet.Node.listen_funnel`]. Each
--- connection's peer is the client on the internet, as reported by the ingress server.
local class FunnelListener is Net.Acceptor
  --- `0.0.0.0` and the port. This table is the `listener` of each connection accepted here, and of no connection that
  --- the node's other listeners accept.
  address: Net.Address
  --- Internal: the port.
  port: integer
  --- Internal: how long `accept` waits by default.
  limit?: integer
  --- Internal: how many connections wait at most.
  backlog: integer
  --- Internal: the connections that wait, oldest first.
  mut queue: mut {Net.Conn}
  --- Internal: why Funnel may not be used at the port, as the node's last map says.
  mut failure?: Failure
  --- Internal: whether it still listens.
  mut open: boolean
  --- Internal: what the node does once it closes.
  on_close: function()
  --- Internal: the tasks waiting in `accept`.
  waiters: Poll.Waiters

  --- Returns the next connection, waiting up to `wait_ns` (nil uses the listener's own limit), including the wait for
  --- the node to come up. A cancelled task fails with "cancelled" even if a connection is queued, leaving that
  --- connection for the next call.
  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    Poll.checked_ns(wait_ns, "tailnet", "wait_ns", 2)
    local limit = wait_ns or self.limit
    give_way()
    local deadline = Clock.deadline(limit)
    while true do
      if task_cancelled() then return nil, Failure.cancelled(Poll.CANCELLED) end
      if not self.open then return nil, Failure.closed("tailnet: the listener is closed") end
      if #self.queue > 0 then return table.remove(self.queue, 1)! end
      local failure = self.failure
      if failure ~= nil then return nil, failure end
      local ok, why = self.waiters:wait(Clock.left(deadline))
      if ok == nil then return nil, why end
    end
  end

  --- Internal: whether it takes one more connection now.
  function room(self): boolean
    return self.open and self.failure == nil and #self.queue < self.backlog
  end

  --- Internal: queues `conn` for `accept`, with the client at `client`.
  function offer(self, conn: Net.Conn, client: Net.Address)
    conn:set_timeout(self.limit)
    local named = Connection.over(conn, self.address, self.limit, client)
    self.queue[#self.queue + 1] = named
    self.waiters:wake()
  end

  --- Stops listening and closes any connections not yet accepted. Safe to call more than once.
  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    local waiting = self.queue
    self.queue = {}
    for _, conn in ipairs(waiting) do
      local _, _ = conn:close()
    end
    self.waiters:wake()
    self.on_close()
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Ingress
  type Listener = FunnelListener

  --- Node state used to judge an incoming request.
  record Host
    --- Whether the policy grants the peer the ingress capability.
    granted: boolean
    --- Whether the address `bytes` is one of the node's own.
    owns: function(bytes: string): boolean
    --- Whether the address `bytes` is a Tailscale address.
    tailnet: function(bytes: string): boolean
    --- The node's ts.net name; nil where it has none.
    domain?: string
    --- The Funnel listener open at a port.
    listener: function(port: integer): Ingress.Listener?
  end

  --- What a request asks for.
  record Ask
    --- The client on the internet.
    client: Net.Address
    --- The listener its connection goes to.
    to: Ingress.Listener
  end

  --- Why a request is refused.
  record Refusal
    --- The status of the response.
    status: integer
    --- Its body, and what the node logs.
    reason: string
  end

  --- The capability a peer needs to hand the node a connection.
  CAPABILITY: string
  --- Maximum number of requests read at a time.
  MOST: integer
end

Ingress.CAPABILITY = "https://tailscale.com/cap/ingress"
Ingress.MOST = 64

--- Returns a listener at `port`. `on_close` runs once when it closes.
function Ingress.listener(port: integer, timeout_ns: integer?, backlog: integer?, on_close: function()): Ingress.Listener
  return {
    address = Net.tcp("0.0.0.0", port), port = port, limit = timeout_ns, backlog = backlog or BACKLOG, queue = {},
    failure = nil, open = true, on_close = on_close,
    waiters = Poll.waiters("tailnet: a wait on a node runs only in a task of Poll.run"),
  }
end

--- Returns whether `port` is in the port list `text` (such as `443,8443,10000-10010`).
local function lists(text: string, port: integer): boolean
  for part in text:gmatch("[^,]+") do
    local first, last = part:match("^(%d+)%-(%d+)$")
    if first == nil then
      first = part:match("^%d+$")
      last = first
    end
    local low, high = math.tointeger(tonumber(first or "")), math.tointeger(tonumber(last or ""))
    if low ~= nil and high ~= nil and port >= low and port <= high then return true end
  end
  return false
end

--- Returns true if a node with attributes `cap_map` may use Funnel at `port`: HTTPS is on, the policy grants
--- `funnel`, and the policy lists `port`. Otherwise returns nil and a [`Failure`] stating what is missing.
function Ingress.access(cap_map: {string: Json.Value}, port: integer): (true) | (nil, Failure)
  if cap_map[HTTPS] == nil then
    return nil, Failure.new("tailnet: Funnel needs HTTPS certificates: turn them on in the admin console (DNS, " ..
        "HTTPS Certificates)")
  end
  if cap_map[FUNNEL] == nil then
    return nil, Failure.new("tailnet: the node may not use Funnel: give it the `funnel` node attribute in the " ..
        "tailnet policy file (nodeAttrs)")
  end
  local allowed = ""
  for name in pairs(cap_map) do
    local query = if name:sub(1, #FUNNEL_PORTS + 1) == FUNNEL_PORTS .. "?" then name:sub(#FUNNEL_PORTS + 2) else nil end
    local read = if query ~= nil then Url.decode_query(query) else nil end
    local ports = if read ~= nil then Url.query_first(read, "ports") else nil end
    if ports ~= nil then
      if lists(ports, port) then return true end
      allowed = ports
    end
  end
  return nil, Failure.new(("tailnet: port %d is not open to Funnel%s"):format(port,
    if allowed == "" then "" else ": the policy allows " .. allowed end))
end

--- Returns the port a node with address `bytes` tries first for its peerapi. It is the same on every start so a peer
--- with a stale map can still reach it.
function Ingress.port_of(bytes: string): integer
  return 0x8000 | string.unpack(">I2", bytes, #bytes - 1)
end

--- Returns what `request` asks of `host`, or nil and why it is refused.
function Ingress.judge(request: Message.Request, host: Ingress.Host): (Ingress.Ask) | (nil, Ingress.Refusal)
  local headers = request.headers
  -- A page in a peer's browser reaches nothing here, by name or address.
  local named = headers["host"] or ""
  local at = Ip.endpoint(named)
  if headers["referer"] ~= nil or headers["origin"] ~= nil or
      not (named == "peer" or (at ~= nil and host.owns(string.char(table.unpack(at))))) then
    return nil, { status = 403, reason = "invalid peerapi request" }
  end
  if request.target:match("^[^?]*") ~= "/v0/ingress" then
    return nil, { status = 404, reason = "not found" }
  end
  if request.method ~= "POST" then return nil, { status = 405, reason = "only POST allowed" } end
  local bytes, port = Ip.endpoint(headers["tailscale-ingress-src"] or "")
  if bytes == nil then
    return nil, { status = 400, reason = "Tailscale-Ingress-Src header invalid; want ip:port" }
  end
  bytes = Ip.unmapped(bytes)
  local source = Ip.text(bytes)
  -- A program may look up a connection's peer on the tailnet or trust this machine's own addresses. No client on the
  -- internet is either.
  if Ip.loopback(source) or host.tailnet(string.char(table.unpack(bytes))) then
    return nil, { status = 400, reason = "Tailscale-Ingress-Src is not an internet address" }
  end
  local name, digits = (headers["tailscale-ingress-target"] or ""):match("^([^:]+):(%d+)$")
  local wanted = math.tointeger(tonumber(digits or ""))
  if name == nil or wanted == nil then
    return nil, { status = 400, reason = "Tailscale-Ingress-Target header invalid; want host:port" }
  end
  local to = if name:lower() == host.domain then host.listener(wanted) else nil end
  if to == nil then return nil, { status = 403, reason = "denied" } end
  if not to:room() then return nil, { status = 503, reason = "too many connections wait" } end
  return { client = Net.tcp(source, port), to = to }
end

--- Reads the request from `conn` within `timeout_ns`. Returns nil and a reason on failure.
local function request_of(conn: Net.Conn, timeout_ns: integer): (Message.Request) | (nil, string)
  local deadline = Clock.monotonic_ns() + timeout_ns
  local reader = Message.request_reader({ head_bytes = HEAD_MOST, body_bytes = BODY_MOST })
  while true do
    conn:set_timeout(math.max(0, deadline - Clock.monotonic_ns()))
    local chunk, why = conn:read()
    if chunk == nil then return nil, why.message end
    if chunk == false then return nil, "the connection ended in its request" end
    local read = reader:feed(chunk)
    if read.status == "refused" then return nil, read.reason end
    local request = read.request
    if read.status == "done" and request ~= nil then
      -- Extra bytes would belong to a client session that has not started yet.
      if read.next <= #chunk then return nil, "bytes past the request" end
      return request
    end
  end
end

--- Serves `conn`, a peer's connection to the node's peerapi. Hands it to the requested Funnel listener, or responds
--- with a refusal and closes it. Returns a log message if the request was refused, or "" otherwise.
function Ingress.serve(conn: Net.Conn, host: Ingress.Host): string
  local refusal: Ingress.Refusal? = nil
  if not host.granted then
    refusal = { status = 403, reason = "denied; no ingress cap" }
  else
    local request, why = request_of(conn, REQUEST_NS)
    if request == nil then
      refusal = { status = 400, reason = why }
    else
      local ask, refused = Ingress.judge(request, host)
      if ask == nil then
        refusal = refused
      elseif conn:write("HTTP/1.1 101 Switching Protocols\r\n\r\n") and ask.to.open then
        ask.to:offer(conn, ask.client)
        return ""
      else
        local _, _ = conn:close()
        return ""
      end
    end
  end
  local response = Message.format_response({
    status = refusal!.status, headers = { ["Content-Type"] = "text/plain; charset=utf-8", Connection = "close" },
    body = refusal!.reason .. "\n",
  })
  local _, _ = conn:write(assert(response))
  local _, _ = conn:close()
  return if host.granted then refusal!.reason else "" end
end

return Ingress
