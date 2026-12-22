--- A client of a Tailscale control server (Tailscale's own, or
--- headscale): it registers a node and receives its network map, as Go's
--- `tailscale.com/control/controlclient` does, over the "ts2021"
--- protocol.
---
---     local client = assert(Control.connect({ url = "https://controlplane.example", machine = machine }))
---     local reg = assert(client:register({ node = node, auth_key = auth_key, hostname = "worker" }))
---     if reg.auth_url ~= "" then print("visit " .. reg.auth_url) end
---     assert(client:poll({
---       node = node, disco = disco.public, hostname = "worker",
---       on_netmap = function(netmap: ControlMap.NetMap)
---         for _, peer in ipairs(netmap.peers) do print(peer.name) end
---       end,
---     }))
---
--- [`Control.connect`] learns the server's Noise key from `GET
--- /key?v=<version>` (unless given it), then asks over HTTP/1.1 to
--- switch the connection to Tailscale's control protocol (`POST
--- /ts2021`, `Upgrade: tailscale-control-protocol`), with the first
--- message of the Noise handshake ([`cosmic.tailnet.noise`]) in the
--- `X-Tailscale-Handshake` header, so the handshake costs no round trip
--- of its own. Over the secured stream the server may send an "early
--- payload" first (5 bytes `\xff\xff\xffTS`, a 4-byte length and JSON),
--- which is read and kept, and then HTTP/2 ([`cosmic.http.h2`]) carries
--- every request: `/machine/register` and `/machine/map`. The Noise key
--- is fetched only as the URL names it, so over TLS for an `https` URL:
--- it is what the handshake authenticates the server by, and a key read
--- in the clear could be anyone's. The upgrade of an `https` URL is tried
--- over TLS at its port (443) alone. Go falls back to port 80 in the
--- clear, which drops the post-quantum TLS around Noise; that is tried
--- only where [`Control.Options.cleartext_fallback`] asks, and the key
--- already fetched or given authenticates the server there. An `http` URL is tried in the clear alone. Its key
--- is fetched in the clear only from a loopback address (a server of a
--- test); for any other host the key must be given in `control_key`.
---
--- Keys are the caller's to keep: the machine key (one per machine), the
--- node key (one per registration) and the disco key, each an X25519
--- [`Key.Secret`] ([`cosmic.tailnet.key`] writes and reads their text).
--- [`Client.register`] registers a node key with an auth key, or returns
--- the URL a person must visit, which [`Client.register`] with
--- `followup` then waits on. [`Client.poll`] streams the map, calling
--- `on_netmap` with each new [`ControlMap.NetMap`] until the stream ends;
--- [`Client.update`] tells control a node's endpoints without one.
---
--- Everything here runs in a task of [`Poll.run`]: the HTTP/2 client
--- reads and writes in tasks of its own.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local ControlMap = require("cosmic.tailnet.control_map")
local Failure = require("cosmic.failure")
local H2 = require("cosmic.http.h2")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Noise = require("cosmic.tailnet.noise")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local TailKey = require("cosmic.tailnet.key")
local Time = require("cosmic.time")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")

--- The magic that opens an early payload, where an HTTP/2 frame header
--- would otherwise start.
local EARLY_MAGIC <const> = "\xff\xff\xffTS"
--- The most bytes of an early payload's JSON, as Go reads it.
local EARLY_MOST <const> = 10 * 1024 * 1024
--- The most bytes of a register response, or of a refusal's body.
local BODY_MOST <const> = 1024 * 1024
--- The most bytes of one map message on the wire. Go allows 256 MiB; a
--- map that size is past what a Lua string of JSON is worth holding.
local MESSAGE_MOST <const> = 16 * 1024 * 1024
--- The most bytes a map message decompresses to: its JSON is held whole,
--- then its Lua tables, several times larger. Ample for a tailnet of tens
--- of thousands of nodes.
-- TODO: decode a map message as it streams, for a tailnet whose map is past these bounds.
local DECODED_MOST <const> = 64 * 1024 * 1024
--- The most bytes of the HTTP/1.1 response to the upgrade or to `/key`.
local HEAD_MOST <const> = 64 * 1024
--- How long a map stream may go with no message before it is taken for
--- dead: Go's watchdog. Control sends a keep-alive about every minute.
local WATCHDOG_NS <const> = 120 * 1000000000
--- The most bytes of a c2n request's body, and of its whole answer.
local C2N_MOST <const> = 1024 * 1024
--- How long a c2n handler may run, and posting its answer back to
--- control may take, each, as Go's.
local C2N_HANDLER_NS <const> = 60 * 1000000000
local C2N_REPLY_NS <const> = 60 * 1000000000
--- The most c2n requests answered at once; one past them is dropped.
local C2N_RUNNING_MOST <const> = 16
--- The longest a rate-limited answer may ask the client to wait: Go's
--- maxRetryWindow.
local RETRY_AFTER_MOST_NS <const> = 5 * 60 * 1000000000

local ENDPOINT_TYPES <const>: {string: integer} = {
  ["local"] = 1, stun = 2, portmap = 3, stun4localport = 4, explicitconf = 5,
}

local ZERO_NODE_KEY <const> = "nodekey:" .. string.rep("0", 64)
-- TODO: tailnet lock: a node's own NLKey and its signatures, in place of the zero key.
local ZERO_NL_KEY <const> = "nlpub:" .. string.rep("0", 64)

local record Control
  --- The capability version this client sends, 152: past the versions
  --- whose map fields [`cosmic.tailnet.control_map`] reads (a peer's
  --- `HomeDERP` at 111, AllowedIPs of nil at 112), past those at which
  --- a client honors a rate-limited answer's `Retry-After` (137, 147;
  --- see [`Control.retry_after`]), and at 152, from which a peer
  --- takes WireGuard handshakes of hybrid post-quantum keys: control
  --- tells a peer of 152 or past that this node takes them, so the two
  --- handshake with ML-KEM-768. The versions between add node
  --- attributes and c2n paths that a client may ignore.
  CAPABILITY_VERSION: integer
  --- The `code` of the failure of a register that control refused in a
  --- response of status 200 with an `Error` field: 403, as for a request
  --- refused by its status. The failure's kind is "library".
  REFUSED: integer

  --- How to reach a control server: what [`Control.connect`] and
  --- [`Control.server_key`] take.
  record Options
    --- The server's URL: `https://controlplane.tailscale.com`, or
    --- `http://127.0.0.1:8080` for a server of a test. A path is not read.
    url: string
    --- This machine's key, which the server knows the machine by. Keep it:
    --- a new one is a new machine.
    machine: Key.Secret
    --- The server's Noise key, from `/key` where nil. An `http` URL to
    --- a host that is not loopback needs it: a key read in the clear
    --- could be anyone's.
    control_key?: Key.Public
    --- The TLS client of an `https` URL; [`Tls.client()`] where nil.
    tls?: Tls.Client
    --- The capability version to send; [`Control.CAPABILITY_VERSION`] where nil.
    version?: integer
    --- How long connecting may take, each attempt, in nanoseconds: 30
    --- seconds where nil.
    timeout_ns?: integer
    --- Whether [`Control.connect`] to an `https` URL with no port tries
    --- port 80 in the clear where the upgrade at port 443 fails, as Go's
    --- controlhttp does: false where nil. The Noise session there is
    --- X25519 alone, with no post-quantum TLS around it, and an attacker
    --- who blocks the upgrade at 443 can force it. The key is still
    --- fetched over TLS alone, unless `control_key` gives it.
    cleartext_fallback?: boolean
  end

  --- What [`Client.register`] takes.
  record RegisterOptions
    --- The node key to register.
    node: Key.Secret
    --- The node key this one replaces, when the node's key is rotated.
    old_node?: Key.Public
    --- A pre-authorized key from the tailnet's admin, which registers
    --- with no person: nil to have control return a URL to visit.
    auth_key?: string
    --- The node's host name, which control names it by.
    hostname: string
    --- More fields of Hostinfo (`OS`, `GoVersion`, `Tags`...), as JSON.
    hostinfo?: {string: Json.Value}
    --- The `auth_url` a register before returned: this register waits
    --- for a person to visit it.
    followup?: string
    --- Whether the node is removed once it goes offline.
    ephemeral?: boolean
    --- The longest the request waits for its response, in nanoseconds;
    --- no limit where nil (a `followup` waits on a person).
    timeout_ns?: integer
  end

  --- What [`Client.register`] returns.
  record Registration
    --- A URL a person must visit to authorize the node, "" where none is
    --- needed. Register again with `followup` set to it to wait for them.
    auth_url: string
    --- Whether the machine is authorized to join.
    machine_authorized: boolean
    --- Whether the node key has expired: register a new one.
    node_key_expired: boolean
    --- The user the node belongs to.
    user_id: integer
    --- Their login name.
    login_name: string
    --- Their display name.
    display_name: string
  end

  --- One endpoint a node may be reached at directly.
  record Endpoint
    --- `ip:port`, IPv6 in brackets.
    addr: string
    --- How it was found: "local", "stun", "portmap", "stun4localport"
    --- or "explicitconf".
    type: string
  end

  --- What [`Client.poll`] and [`Client.update`] take.
  record MapOptions
    --- The registered node key.
    node: Key.Secret
    --- The node's disco public key, which peers seal discovery messages to.
    disco: Key.Public
    --- The node's host name.
    hostname: string
    --- More fields of Hostinfo, as JSON.
    hostinfo?: {string: Json.Value}
    --- Where the node may be reached directly.
    endpoints?: {Control.Endpoint}
    --- Whether control compresses map messages with zstd: true where nil.
    compress?: boolean
    --- For `poll`: called with each new NetMap, in the poll's task.
    on_netmap?: function(ControlMap.NetMap)
    --- For `poll`: how long the stream may go with no message, keep-alives
    --- included, before it is taken for dead: 120 seconds where nil.
    watchdog_ns?: integer
    --- For `update`: the longest it waits, in nanoseconds; no limit where nil.
    timeout_ns?: integer
    --- For `poll`: answers control's requests to the node (c2n: a map
    --- message's `PingRequest` of type `c2n`, which carries an HTTP/1
    --- request). Each runs in a task of its own, killed past a minute
    --- (unanswered) or when the client closes; what it returns is posted
    --- back to control as the HTTP/1 response (a nil body is an empty
    --- one), and a handler that raises, or returns parts that do not
    --- format, answers 500. At most 16 run at once, each until its
    --- answer is posted; one past them is dropped. Nil leaves them
    --- unanswered, as Go's client does with no c2n handler.
    on_c2n?: function(request: Message.Request): Message.ResponseParts
  end

  --- A connection to a control server, from [`Control.connect`].
  interface Client
    --- The server's host, as the URL names it.
    host: string
    --- The capability version this client sends.
    version: integer
    --- The server's Noise key.
    control_key: Key.Public
    --- The node-key challenge of the early payload (`chalpub:...`),
    --- "" until and unless the server sends one.
    challenge: function(Client): string
    --- Registers `opts.node`: what control answered, or nil and a
    --- [`Failure`] for a refusal (an HTTP status but 200, its `code`, or
    --- control's `Error`, in its words, of [`Control.REFUSED`]) or a
    --- connection that failed.
    register: function(Client, opts: Control.RegisterOptions): (Control.Registration) | (nil, Failure)
    --- Streams the node's map: calls `opts.on_netmap` with each NetMap a
    --- message leaves, until the server ends the stream or the client is
    --- closed (true; `on_netmap` may close it), or until
    --- the connection fails, a message does not read, or none comes in
    --- `opts.watchdog_ns` (nil and a [`Failure`]). A status of 404 means
    --- control no longer knows the node. Raises without `on_netmap`.
    poll: function(Client, opts: Control.MapOptions): (true) | (nil, Failure)
    --- Tells control the node's endpoints and Hostinfo without a stream
    --- (a map request with `OmitPeers`), as Go's magicsock has it do
    --- when its endpoints change: true once control answered 200.
    update: function(Client, opts: Control.MapOptions): (true) | (nil, Failure)
    --- Asks control to publish the DNS record `name` of type `kind`
    --- ("TXT") with `value` for node `node` (`/machine/set-dns`), as
    --- tailscaled does for an ACME dns-01 check: true once control
    --- answered 200, nil and a [`Failure`] in control's words otherwise.
    set_dns: function(Client, node: Key.Public, name: string, kind: string, value: string,
                      timeout_ns?: integer): (true) | (nil, Failure)
    --- Sends `body`, JSON, to `path` and returns the response, for a
    --- request this module has no call of; `node_key` goes in control's
    --- load-balancing header.
    post: function(Client, path: string, body: string, node_key?: Key.Public,
                   timeout_ns?: integer): (H2.Response) | (nil, Failure)
    --- Closes the connection. Safe to call more than once.
    close: function(Client): (true) | (nil, Failure)
  end
end

Control.CAPABILITY_VERSION = 152
Control.REFUSED = 403

local function refuse(message: string): Failure
  return Failure.new("tailnet.control: " .. message)
end

--- One way to reach the server.
local record Attempt
  scheme: string
  port: integer
end

--- What a URL names: the host, the `:authority` of requests (the host
--- and any port the URL names, as Go sends its server URL's), and the
--- attempts in order, the first of them as the URL names it, then port
--- 80 in the clear for an `https` URL with no port where `fallback`.
local record Target
  host: string
  authority: string
  attempts: {Attempt}
end

local function target(url: string, fallback?: boolean): (Target) | (nil, Failure)
  local parts, why = Url.parse(url)
  if parts == nil then
    return nil, refuse("the URL " .. url .. " does not parse: " .. why.message)
  end
  local host = parts.host
  local port = parts.port
  local name = if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end
  local named = if port ~= nil then name .. ":" .. tostring(port) else name end
  if parts.scheme == "https" then
    if port ~= nil then
      return { host = host, authority = named, attempts = { { scheme = "https", port = port } } }
    end
    -- TODO: Go's controlhttp also races the attempts, falls back to a
    -- WebSocket, honours a proxy and the DERP map's control dial plan.
    local attempts: mut {Attempt} = { { scheme = "https", port = 443 } }
    if fallback == true then attempts[#attempts + 1] = { scheme = "http", port = 80 } end
    return { host = host, authority = named, attempts = attempts }
  elseif parts.scheme == "http" then
    return { host = host, authority = named, attempts = { { scheme = "http", port = port or 80 } } }
  end
  return nil, refuse("the URL's scheme is " .. parts.scheme .. ", not http or https")
end

--- The Host header of `host` at `port` by `scheme`.
local function authority(host: string, port: integer, scheme: string): string
  local name = if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end
  if (scheme == "https" and port == 443) or (scheme == "http" and port == 80) then return name end
  return name .. ":" .. tostring(port)
end

--- A connection to `host` at `attempt`, over TLS for https: its
--- addresses raced as [`Net.dial`] does, all within the timeout.
local function dial(host: string, attempt: Attempt, opts: Control.Options): (Net.Conn) | (nil, Failure)
  if attempt.port < 1 or attempt.port > 65535 then
    return nil, refuse("the server's port " .. tostring(attempt.port) .. " is not from 1 to 65535")
  end
  local client: Tls.Client? = nil
  if attempt.scheme == "https" then
    local given = opts.tls
    if given == nil then
      local made, why = Tls.client()
      if made == nil then return nil, why end
      given = made
    end
    client = given
  end
  local conn, why = Net.dial(host, attempt.port, { timeout_ns = opts.timeout_ns or Clock.seconds(30), tls = client })
  if conn == nil then return nil, Failure.within(why, "tailnet.control") end
  return conn
end

--- What a one-off HTTP/1.1 exchange returns: the response and the
--- bytes read past its head.
local record Exchanged
  response: Message.Response
  rest: string
end

--- Writes `request` and reads one response; a 1xx response's head alone.
local function exchange(conn: Net.Conn, request: string, timeout_ns: integer): (Exchanged) | (nil, Failure)
  local ok, why = conn:write(request)
  if ok == nil then return nil, why end
  local reader = Message.response_reader({ head_bytes = HEAD_MOST, body_bytes = BODY_MOST })
  local deadline = Clock.monotonic_ns() + timeout_ns
  while true do
    if Clock.monotonic_ns() > deadline then
      return nil, refuse("the server did not answer in time")
    end
    local chunk, why2 = conn:read()
    if chunk == nil then return nil, why2 end
    local read = if chunk == false then reader:finish() else reader:feed(chunk) end
    if read.status == "done" then
      local rest = if chunk == false then "" else chunk:sub(read.next) end
      return { response = assert(read.response), rest = rest }
    elseif read.status ~= "more" then
      return nil, refuse("the server's HTTP response does not read: " .. read.reason)
    end
  end
end

--- The server's Noise key, from `GET /key?v=<version>` at `host`.
local function fetch_key(host: string, attempt: Attempt, opts: Control.Options): (Key.Public) | (nil, Failure)
  local conn, why = dial(host, attempt, opts)
  if conn == nil then return nil, why end
  local version = opts.version or Control.CAPABILITY_VERSION
  local request = assert(Message.format_request({
    method = "GET", target = "/key?v=" .. tostring(version),
    headers = { Host = authority(host, attempt.port, attempt.scheme), Connection = "close" },
  }))
  local got, why2 = exchange(conn, request, opts.timeout_ns or Clock.seconds(30))
  local _, _ = conn:close()
  if got == nil then return nil, why2 end
  if got.response.status ~= 200 then
    return nil, refuse(("GET /key answered %d"):format(got.response.status))
  end
  local body = got.response.body
  local decoded = Json.decode(body)
  local o = Json.object_of(decoded)
  if o == nil then
    -- An old server sends the key alone, as bare hex.
    local bytes = Codec.unhex((body:gsub("%s+$", "")))
    if bytes ~= nil and #bytes == 32 then return Key.public("x25519", bytes) end
    return nil, refuse("GET /key answered neither JSON nor a key")
  end
  local text = o["publicKey"]
  if not text is string then
    return nil, refuse("GET /key answered no publicKey: the server is too old")
  end
  local key, why3 = TailKey.parse_public("machine", text)
  if key == nil then return nil, refuse("GET /key: " .. why3.message) end
  return key
end

--- The server's Noise key, from `GET /key?v=<version>` at the URL as it
--- names it: over TLS for an `https` URL, with no fallback to the clear,
--- since the key is what authenticates the server from then on. An
--- `http` URL to a host that is not loopback is refused without a dial:
--- give its key in `control_key` instead. Nil and
--- a [`Failure`] where the request failed, or the server sent no
--- `publicKey` (it predates ts2021). Runs in a task of [`Poll.run`] or
--- outside one.
function Control.server_key(opts: Control.Options): (Key.Public) | (nil, Failure)
  local t, why0 = target(opts.url)
  if t == nil then return nil, why0 end
  local attempt = t.attempts[1]!
  -- A key read in the clear is one anyone on the path could have sent.
  if attempt.scheme == "http" and not Url.loopback(t.host) then
    return nil, refuse("the URL " .. opts.url .. " is http to a host that is not loopback, " ..
        "so its key would come in the clear: use https, or give the server's key as control_key")
  end
  local key, why = fetch_key(t.host, attempt, opts)
  if key == nil then
    return nil, refuse(("GET /key over %s at port %d failed: %s"):format(attempt.scheme, attempt.port, why.message))
  end
  return key
end

--- What reads the secured stream ahead of HTTP/2: on the first read it
--- takes the early payload, where the server sent one, and hands HTTP/2
--- every byte after; where none came, the 9 bytes read are HTTP/2's
--- first frame header, and are handed on first.
local class EarlyReader is Stream.Reader
  --- The secured stream.
  conn: Noise.Conn
  --- Whether the first read took the early payload's place.
  mut started: boolean
  --- Bytes read that are HTTP/2's, handed on first.
  mut pending: string
  --- The early payload's node-key challenge, "" for none.
  mut challenge: string
  --- Why reading ended, for every later read.
  mut failure?: Failure
  --- Never present.
  skip?: function(EarlyReader, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if not self.started then
      self.started = true
      local head, why = Stream.read_exact(self.conn, 9)
      if head == nil then
        self.failure = why
        return nil, why
      end
      if head:sub(1, 5) == EARLY_MAGIC then
        local length = string.unpack(">I4", head, 6)
        if length > EARLY_MOST then
          local failure = refuse("an early payload of " .. String.counted(length, "byte") .. " is past the most")
          self.failure = failure
          return nil, failure
        end
        local payload, why2 = Stream.read_exact(self.conn, length)
        if payload == nil then
          self.failure = why2
          return nil, why2
        end
        local decoded = Json.decode(payload)
        local o = Json.object_of(decoded)
        if o == nil then
          local failure = refuse("the early payload is not a JSON object")
          self.failure = failure
          return nil, failure
        end
        local challenge = o["nodeKeyChallenge"]
        if challenge is string then self.challenge = challenge end
      else
        self.pending = head
      end
    end
    local failure = self.failure
    if failure ~= nil then return nil, failure end
    if self.pending ~= "" then
      local n = max_bytes or #self.pending
      local out = self.pending:sub(1, n)
      self.pending = self.pending:sub(n + 1)
      return out
    end
    return self.conn:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    return self.conn:close()
  end
end

--- The secured stream of `attempt`: the upgrade request carrying the
--- handshake's first message, the 101, and the handshake's end.
local function upgrade(host: string, attempt: Attempt, control: Key.Public, opts: Control.Options,
                       version: integer): (Noise.Conn) | (nil, Failure)
  local conn, why = dial(host, attempt, opts)
  if conn == nil then return nil, why end
  local init = Noise.initiate(opts.machine, control, version)
  local request = assert(Message.format_request({
    method = "POST", target = "/ts2021",
    headers = {
      Host = authority(host, attempt.port, attempt.scheme), Upgrade = "tailscale-control-protocol",
      Connection = "upgrade", ["X-Tailscale-Handshake"] = Codec.base64(init.message),
    },
    body = "",
  }))
  local got, why2 = exchange(conn, request, opts.timeout_ns or Clock.seconds(30))
  if got == nil then
    local _, _ = conn:close()
    return nil, why2
  end
  local response = got.response
  if response.status ~= 101 then
    local _, _ = conn:close()
    return nil, refuse(("the server answered the upgrade with %d, not 101"):format(response.status))
  end
  local next_protocol = response.headers["upgrade"] or ""
  if next_protocol:lower() ~= "tailscale-control-protocol" then
    local _, _ = conn:close()
    return nil, refuse(("the server switched to %q, not tailscale-control-protocol"):format(next_protocol))
  end
  local secured, why3 = Noise.finish(init, Stream.prepend(got.rest, conn), conn)
  if secured == nil then
    local _, _ = conn:close()
    return nil, why3
  end
  return secured
end

--- Reads a body whole, at most `most` bytes.
local function body_of(response: H2.Response, most: integer): (string) | (nil, Failure)
  local parts: mut {string} = {}
  local have = 0
  while true do
    local chunk, why = response:read()
    if chunk == nil then return nil, why end
    if chunk == false then break end
    have = have + #chunk
    if have > most then
      return nil, refuse("a response's body is past " .. String.counted(most, "byte"))
    end
    parts[#parts + 1] = chunk
  end
  return table.concat(parts)
end

--- How long `response` asks the client to wait, where it is
--- rate-limited (a 429, or a 503 with a `Retry-After`), as Go's
--- parseRateLimitError reads it; 0 where it is not.
local function retry_after(response: H2.Response): integer
  local text = response.headers["retry-after"]
  -- As Go's Header.Get, an empty field is none.
  if response.status ~= 429 and (response.status ~= 503 or text == nil or text == "") then
    return 0
  end
  local value = String.trim(text or "")
  local wait = 0
  if value:find("^%d+$") ~= nil then
    local digits = value:gsub("^0+(%d)", "%1")
    wait = if #digits > 9 then math.maxinteger else Clock.seconds(math.tointeger(tonumber(digits)) or 0) end
  else
    local at, _ = Time.parse_http(value)
    if at ~= nil then wait = at - Clock.now_ns() end
  end
  -- Go waits 5 to 10 seconds where the header gives no wait it takes.
  if wait <= 0 or wait > Clock.seconds(3600) then
    wait = Clock.seconds(5) + math.random(0, Clock.seconds(5) - 1)
  end
  return math.min(wait, RETRY_AFTER_MOST_NS)
end

--- The waits of rate-limited failures, by failure; weak, so a failure
--- dropped takes its entry with it.
local waits: mut {Failure: integer} = setmetatable({}, { __mode = "k" })

--- How long the failure `why` of a `register`, `poll` or `update`
--- asks the client to wait before asking control again, in
--- nanoseconds, as Go's client takes it: the `Retry-After` of a 429,
--- or of a 503 that has one, in seconds or an HTTP date; 5 to 10
--- seconds where it reads as neither, is not past now or is past an
--- hour; then at most 5 minutes. 0 for any other failure.
function Control.retry_after(why: Failure): integer
  return waits[why] or 0
end

--- The failure of a call control rate-limited, of kind "library",
--- its `code` `status`, which [`Control.retry_after`] gives `wait_ns`
--- for: what a stand-in for [`Control.Client`] returns in a test.
function Control.rate_limited(message: string, status: integer, wait_ns: integer): Failure
  local why = Failure.coded(message, status)
  waits[why] = wait_ns
  return why
end

--- The failure of a request control answered with `response`'s status,
--- other than 200: of kind "library", its `code` the status, and
--- rate-limited where it asks the client to wait.
local function status_refusal(what: string, response: H2.Response): Failure
  local wait = retry_after(response)
  -- The status is the failure to tell: a body that cannot be read adds no words to it.
  local body, _ = body_of(response, BODY_MOST)
  local _, _ = response:close()
  local words = String.trim(body or ""):sub(1, 200)
  local note = ""
  if response.status == 404 then
    note = " (control no longer knows the node)"
  elseif wait > 0 then
    note = (" (rate limited: ask again in %d s)"):format((wait + 999999999) // 1000000000)
  end
  local message = ("tailnet.control: %s answered %d%s: %s"):format(what, response.status, note, words)
  if wait > 0 then return Control.rate_limited(message, response.status, wait) end
  return Failure.coded(message, response.status)
end

--- The Hostinfo of `hostname` and `extra`.
local function hostinfo(hostname: string, extra?: {string: Json.Value}): {string: Json.Value}
  local out: mut {string: Json.Value} = { IPNVersion = "cosmic", Hostname = hostname }
  if extra ~= nil then
    for k, v in pairs(extra) do
      out[k] = v
    end
    out["Hostname"] = hostname
  end
  return out
end

--- What a poll holds until it ends, a to-be-closed value: its watchdog
--- and the map's response.
local class Watched
  watchdog: Poll.Task
  response: H2.Response

  function __close(self)
    self.watchdog:cancel()
    local _, _ = self.response:close()
  end
end

--- The class behind [`Control.Client`].
local class Connected is Control.Client
  --- The `:authority` of every request.
  authority: string
  --- The HTTP/2 client over the secured stream.
  h2: H2.Client
  --- What reads the secured stream ahead of HTTP/2.
  early: EarlyReader
  --- This machine's public key, 32 bytes.
  machine_public: string
  --- Whether `close` was called.
  mut closed: boolean
  --- The URL of the last PingRequest, across polls: a repeat is ignored.
  mut last_ping: string
  --- The tasks answering c2n requests, which `close` kills.
  c2n: mut {Poll.Task: boolean}
  --- The timers that kill a c2n handler past its minute, which `close` cancels.
  timers: mut {Poll.Task: boolean}

  function challenge(self): string
    return self.early.challenge
  end

  function post(self, path: string, body: string, node_key?: Key.Public,
                timeout_ns?: integer): (H2.Response) | (nil, Failure)
    return self:send(path, body, if node_key ~= nil then { node_key } else {} end, timeout_ns)
  end

  --- Internal: `post`, with a load-balancing header of each key of
  --- `lb_keys` in turn (Go's ts2021.AddLBHeader, which skips a nil one).
  --- `content_type` is "application/json" where nil, and none where "".
  function send(self, path: string, body: string, lb_keys: {Key.Public}, timeout_ns?: integer,
                content_type?: string): (H2.Response) | (nil, Failure)
    local headers: mut {string: string | {string}} = {}
    local kind = content_type or "application/json"
    if kind ~= "" then headers["content-type"] = kind end
    local lb: mut {string} = {}
    for _, k in ipairs(lb_keys) do
      lb[#lb + 1] = TailKey.public_text("node", k)
    end
    if #lb == 1 then headers["ts-lb"] = lb[1]! elseif #lb > 1 then headers["ts-lb"] = lb end
    -- Go sends every request with the scheme https, whatever the outer
    -- connection: control's HTTP/2 server sees what Go's clients send.
    return self.h2:request({
      method = "POST", path = path, authority = self.authority, scheme = "https", headers = headers, body = body,
      timeout_ns = timeout_ns,
    })
  end

  function register(self, opts: Control.RegisterOptions): (Control.Registration) | (nil, Failure)
    local request: mut {string: Json.Value} = {
      Version = self.version, NodeKey = TailKey.public_text("node", opts.node.public),
      OldNodeKey = if opts.old_node ~= nil then TailKey.public_text("node", opts.old_node) else ZERO_NODE_KEY end,
      NLKey = ZERO_NL_KEY, Hostinfo = hostinfo(opts.hostname, opts.hostinfo), Followup = opts.followup or "",
      Expiry = "0001-01-01T00:00:00Z", Timestamp = Time.format_rfc3339((Clock.now_ns() // 1000000000) * 1000000000),
    }
    if opts.ephemeral == true then request["Ephemeral"] = true end
    local auth_key = opts.auth_key
    if auth_key ~= nil then request["Auth"] = { AuthKey = auth_key } end
    -- The old node key's header, then the new one's, as Go adds them.
    local lb_keys: mut {Key.Public} = {}
    if opts.old_node ~= nil then lb_keys[#lb_keys + 1] = opts.old_node end
    lb_keys[#lb_keys + 1] = opts.node.public
    local response, why = self:send("/machine/register", assert(Json.encode(request)), lb_keys, opts.timeout_ns)
    if response == nil then return nil, why end
    if response.status ~= 200 then
      return nil, status_refusal("POST /machine/register", response)
    end
    local body, why2 = body_of(response, BODY_MOST)
    local _, _ = response:close()
    if body == nil then return nil, why2 end
    local decoded = Json.decode(body)
    local o = Json.object_of(decoded)
    if o == nil then return nil, refuse("the register response is not a JSON object") end
    local err = o["Error"]
    if err is string and err ~= "" then
      return nil, Failure.coded("tailnet.control: control refused the registration: " .. err, Control.REFUSED)
    end
    local user = Json.object_of(o["User"]) or {}
    local login = Json.object_of(o["Login"]) or {}
    local auth_url = o["AuthURL"]
    local login_name = login["LoginName"]
    local display = login["DisplayName"]
    local user_display = user["DisplayName"]
    return {
      auth_url = if auth_url is string then auth_url else "" end,
      machine_authorized = o["MachineAuthorized"] == true, node_key_expired = o["NodeKeyExpired"] == true,
      user_id = Json.integer_of(user["ID"]) or 0, login_name = if login_name is string then login_name else "" end,
      display_name = if user_display is string and user_display ~= "" then user_display
        elseif display is string then display else "" end,
    }
  end

  --- Internal: the JSON of a map request of `opts`.
  function map_request(self, opts: Control.MapOptions, stream: boolean): string
    local request: mut {string: Json.Value} = {
      Version = self.version, KeepAlive = true, NodeKey = TailKey.public_text("node", opts.node.public),
      DiscoKey = TailKey.public_text("disco", opts.disco), Hostinfo = hostinfo(opts.hostname, opts.hostinfo),
    }
    if opts.compress ~= false then request["Compress"] = "zstd" end
    if stream then request["Stream"] = true else request["OmitPeers"] = true end
    local endpoints = opts.endpoints
    if endpoints ~= nil and #endpoints > 0 then
      local addrs: mut {Json.Value} = {}
      local types: mut {Json.Value} = {}
      for _, e in ipairs(endpoints) do
        addrs[#addrs + 1] = e.addr
        types[#types + 1] = ENDPOINT_TYPES[e.type] or 0
      end
      request["Endpoints"] = addrs
      request["EndpointTypes"] = types
    end
    return assert(Json.encode(request))
  end

  --- Internal: answers the c2n request a map message's `PingRequest`
  --- carries, in a task of its own: `handler`'s response, posted to the
  --- request's URL, which Go posts to `/` where it names no path. A
  --- payload that is no HTTP/1 request is dropped, as Go drops it, and
  --- so is a request past the most running at once.
  function answer_c2n(self, ping: {string: Json.Value}, handler: function(Message.Request): Message.ResponseParts)
    local url, payload = ping["URL"], ping["Payload"]
    if not url is string or not payload is string then return end
    local parts = Url.parse(url)
    if parts == nil then return end
    local query = parts.query
    local path = (if parts.path == "" then "/" else parts.path end) .. (if query ~= nil then "?" .. query else "" end)
    local bytes = Codec.unbase64(payload)
    if bytes == nil then return end
    local reader = Message.request_reader({ body_bytes = C2N_MOST })
    local read = reader:feed(bytes)
    if read.status == "more" then read = reader:finish() end
    local request = read.request
    if read.status ~= "done" or request == nil then return end
    local running = 0
    for _ in pairs(self.c2n) do
      running = running + 1
    end
    if running >= C2N_RUNNING_MOST then return end
    local task: Poll.Task? = nil
    local timer: Poll.Task? = nil
    local function forget()
      local t, w = task, timer
      if t ~= nil then self.c2n[t] = nil end
      if w ~= nil then
        self.timers[w] = nil
        w:cancel()
      end
    end
    task = Poll.spawn(function()
      local response: string? = nil
      -- What the handler returns is formatted inside the pcall too: a
      -- value of the wrong shape answers 500, and ends no other task.
      local ok, _ = pcall(function()
        local answer = handler(request)
        response = Message.format_response({ status = answer.status, reason = answer.reason,
          protocol = answer.protocol, headers = answer.headers, fields = answer.fields, body = answer.body or "" })
      end)
      local given = response
      if not ok or given == nil or #given > C2N_MOST then
        given = assert(Message.format_response({ status = 500, body = "" }))
      end
      local w = timer
      if w ~= nil then
        self.timers[w] = nil
        w:cancel()
        timer = nil
      end
      if not self.closed then
        local posted = self:send(path, given, {}, C2N_REPLY_NS, "")
        if posted ~= nil then
          local _ = body_of(posted, BODY_MOST)
          local _, _ = posted:close()
        end
      end
      forget()
    end)
    self.c2n[task!] = true
    -- A handler past Go's minute is ended, unanswered. A `<close>` of
    -- its that raises as it is killed ends nothing more.
    timer = Poll.spawn(function()
      local slept = Clock.sleep(C2N_HANDLER_NS)
      if slept == nil then return end
      local t = task!
      timer = nil
      forget()
      local _, _ = pcall(function() t:kill() end)
    end)
    self.timers[timer!] = true
  end

  -- TODO: the map's other PingRequests (a HEAD to a URL, disco and TSMP
  -- pings), ClientVersion and health, which this poll leaves unanswered.
  function poll(self, opts: Control.MapOptions): (true) | (nil, Failure)
    local on_netmap = opts.on_netmap
    if on_netmap == nil then error("tailnet.control: poll takes on_netmap", 2) end
    local watchdog_ns = opts.watchdog_ns or WATCHDOG_NS
    -- The watchdog covers the request too, up to the response's headers,
    -- as Go's does: a server may answer PINGs and never the request.
    local response, why = self:post("/machine/map", self:map_request(opts, true), opts.node.public, watchdog_ns)
    if response == nil then
      if why.kind == "timeout" then
        return nil, refuse(("control did not answer the map request in %d ms"):format(watchdog_ns // 1000000))
      end
      return nil, why
    end
    if response.status ~= 200 then return nil, status_refusal("POST /machine/map", response) end
    local session = ControlMap.session(opts.node.public.bytes, self.machine_public)
    local last = Clock.monotonic_ns()
    local stale = false
    local watchdog = Poll.spawn(function()
      while true do
        local waited = Clock.sleep(math.max(1, last + watchdog_ns - Clock.monotonic_ns()))
        if waited == nil then return end
        if Clock.monotonic_ns() - last >= watchdog_ns then
          stale = true
          local _, _ = response:close()
          return
        end
      end
    end)
    -- Ends the watchdog and the response however the poll ends, an
    -- `on_netmap` that raises too.
    local _ <close>: Watched = { watchdog = watchdog, response = response }
    local compress = opts.compress ~= false
    local function finish(ok: true?, failure?: Failure): (true) | (nil, Failure)
      if ok == nil or failure ~= nil then
        if self.closed then return true end
        if stale then
          return nil, refuse(("no map message came in %d ms"):format(watchdog_ns // 1000000))
        end
        return nil, failure or refuse("the map stream failed")
      end
      return true
    end
    while true do
      local size_bytes, why2 = Stream.read_up_to(response, 4)
      if size_bytes == nil then return finish(nil, why2) end
      if size_bytes == "" then return finish(true) end
      if #size_bytes < 4 then
        return finish(nil, refuse("the map stream ended inside a message's length"))
      end
      local size = string.unpack("<I4", size_bytes)
      if size > MESSAGE_MOST then
        return finish(nil, refuse("a map message of " .. String.counted(size, "byte") .. " is past the most"))
      end
      local message, why3 = Stream.read_exact(response, size)
      if message == nil then return finish(nil, why3) end
      last = Clock.monotonic_ns()
      local text = message
      if compress then
        local decoded, why4 = Compress.decode("zstd", message, { max_bytes = DECODED_MOST })
        if decoded == nil then
          return finish(nil, refuse("a map message does not decompress: " .. why4.message))
        end
        text = decoded
      end
      local value, why5 = Json.decode(text, { null_value = Json.null })
      if value == nil then
        return finish(nil, refuse("a map message is not JSON: " .. why5.message))
      end
      local o = Json.object_of(value)
      if o == nil then return finish(nil, refuse("a map message is not a JSON object")) end
      -- Control asks once per URL; a repeat of the last, of any type, is
      -- ignored, as Go's isUniquePingRequest ignores it.
      local ping = Json.object_of(o["PingRequest"])
      local url = if ping ~= nil then ping["URL"] else nil end
      if ping ~= nil and url is string and url ~= "" and url ~= self.last_ping then
        self.last_ping = url
        local on_c2n = opts.on_c2n
        if ping["Types"] == "c2n" and on_c2n ~= nil then self:answer_c2n(ping, on_c2n) end
      end
      local netmap, why6 = session:apply_value(o)
      if netmap == nil then return finish(nil, why6) end
      if netmap ~= false then on_netmap(netmap) end
    end
  end

  function set_dns(self, node: Key.Public, name: string, kind: string, value: string,
                   timeout_ns?: integer): (true) | (nil, Failure)
    local request: {string: Json.Value} = {
      Version = self.version, NodeKey = TailKey.public_text("node", node), Name = name, Type = kind, Value = value,
    }
    local response, why = self:post("/machine/set-dns", assert(Json.encode(request)), node, timeout_ns)
    if response == nil then return nil, why end
    if response.status ~= 200 then
      return nil, status_refusal("POST /machine/set-dns", response)
    end
    local _, why2 = body_of(response, BODY_MOST)
    local _, _ = response:close()
    if why2 ~= nil then return nil, why2 end
    return true
  end

  function update(self, opts: Control.MapOptions): (true) | (nil, Failure)
    local response, why = self:post("/machine/map", self:map_request(opts, false), opts.node.public, opts.timeout_ns)
    if response == nil then return nil, why end
    if response.status ~= 200 then return nil, status_refusal("POST /machine/map", response) end
    local _, why2 = body_of(response, MESSAGE_MOST)
    local _, _ = response:close()
    if why2 ~= nil then return nil, why2 end
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    local running: mut {Poll.Task} = {}
    for task in pairs(self.c2n) do
      running[#running + 1] = task
    end
    local timers: mut {Poll.Task} = {}
    for task in pairs(self.timers) do
      timers[#timers + 1] = task
    end
    for _, task in ipairs(timers) do
      self.timers[task] = nil
      task:cancel()
    end
    for _, task in ipairs(running) do
      self.c2n[task] = nil
      -- A handler that closes the client is in its own task, which kill
      -- refuses: it is cancelled, and ends at its next wait.
      local killed, _ = pcall(function() task:kill() end)
      if not killed then task:cancel() end
    end
    self.h2:close()
    return true
  end
end

--- Connects to the control server `opts` names: learns its Noise key
--- (unless `opts.control_key` gives it), switches a connection to the
--- control protocol, completes the Noise handshake as `opts.machine`,
--- and starts HTTP/2 over it. Nil and a [`Failure`] naming each attempt's
--- failure. Raises outside a task of [`Poll.run`].
function Control.connect(opts: Control.Options): (Control.Client) | (nil, Failure)
  if not Poll.in_task() then error("tailnet.control: connect runs in a task of Poll.run", 2) end
  if opts.machine.alg ~= "x25519" then error("tailnet.control: the machine key is X25519", 2) end
  local t, why0 = target(opts.url, opts.cleartext_fallback)
  if t == nil then return nil, why0 end
  local host = t.host
  local version = opts.version or Control.CAPABILITY_VERSION
  local control = opts.control_key
  if control == nil then
    local key, why = Control.server_key(opts)
    if key == nil then return nil, why end
    control = key
  end
  -- A key of low order, which no server has, leaves the handshake no
  -- secret: refused here, where Noise.initiate would raise.
  if control.alg ~= "x25519" then return nil, refuse("the server's key is not X25519") end
  local _, low = opts.machine:agree(control)
  if low ~= nil then return nil, refuse("the server's key is of low order: " .. low.message) end
  local errors: mut {string} = {}
  for _, attempt in ipairs(t.attempts) do
    local secured, why = upgrade(host, attempt, control, opts, version)
    if secured ~= nil then
      local early: EarlyReader = {
        conn = secured, started = false, pending = "", challenge = "", failure = nil, skip = nil,
      }
      local client: Connected = {
        host = host, authority = t.authority, version = version, control_key = control,
        machine_public = opts.machine.public.bytes,
        h2 = H2.client(early, secured), early = early, closed = false, last_ping = "", c2n = {},
        timers = {},
      }
      return client
    end
    errors[#errors + 1] = attempt.scheme .. ": " .. why.message
  end
  return nil, refuse("no attempt reached the server (" .. table.concat(errors, "; ") .. ")")
end

return Control
