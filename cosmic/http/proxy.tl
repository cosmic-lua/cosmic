--- Internal: chooses the proxy named by the environment for a request, or for a dial of [`Net.dial`], and tunnels through
--- it. Selection follows curl's rules: `http_proxy` (lower case only, because a CGI server sets HTTP_PROXY from a request
--- header) or `https_proxy`, then `all_proxy`. `no_proxy` lists hosts that connect directly. An http or https proxy tunnels
--- with CONNECT, and a SOCKS5 proxy uses its own request.
--- @tree

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Connection = require("internal.cosmic.connection")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Resolver = require("internal.cosmic.resolver")
local Tls = require("cosmic.tls")
local Url = require("cosmic.url")
local sys = require("cosmic.sys")
local wire = require("cosmic.http.wire")

--- Default proxy ports when none is given, matching curl.
local PORT <const>, TLS_PORT <const> = 1080, 443

--- Maximum number of 1xx responses a proxy may send before its final response.
local INTERIM_MOST <const> = 100

--- Maximum bytes in a proxy response head, and in a single line.
local HEAD_BYTES <const> = 64 * 1024

--- Grammar for a proxy's response to CONNECT: a head with no body.
local ANSWER <const>: wire.Grammar = {
  accepted = { ["HTTP/1.1"] = true, ["HTTP/1.0"] = true }, head_bytes = HEAD_BYTES, line_bytes = HEAD_BYTES,
  max_headers = 1000, body_bytes = 0, head_only = true, lengthless = nil, kind = "response",
}

--- What a SOCKS5 server's refusal means (RFC 1928 6).
local REFUSALS <const>: {integer: string} = {
  [1] = "it failed", [2] = "its rules do not allow it", [3] = "the network is unreachable", [4] = "the host is unreachable",
  [5] = "the connection was refused", [6] = "it took too long", [7] = "it takes no CONNECT", [8] = "it takes no such address",
}

local record Proxy
  --- Proxy protocol: "socks5" receives an address, and "socks5h" receives a name to resolve itself.
  enum Scheme
    "http"
    "https"
    "socks5"
    "socks5h"
  end

  --- A proxy selected from the environment.
  record Chosen
    scheme: Scheme
    host: string
    port: integer
    --- The environment variable that named the proxy, used in failures.
    variable: string
    --- Its user info, unescaped.
    user?: string
    password: string
    --- Unique string identifying this proxy.
    key: string
  end

  --- Connects to `port` of `host` by `deadline`, over TLS as `client` if that is given, and through no proxy.
  --- [`cosmic.net`] requires this module, so its callers pass [`Net.dial`] as this.
  type Dial = function(host: string, port: integer, client?: Tls.Client, deadline?: integer): (Connection.Conn) | (nil, Failure)
end

local OF_HTTPS <const>: {string} = { "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }
local OF_HTTP <const>: {string} = { "http_proxy", "all_proxy", "ALL_PROXY" }

--- Returns the proxy environment variable names for `scheme`, in priority order.
local function names_for(scheme: string): {string}
  return if scheme == "https" then OF_HTTPS else OF_HTTP end
end

--- Returns the first non-empty variable of `env` in `names` and its value, or nil.
local function first_set(names: {string}, env: function(string): string?): (string, string) | (nil)
  for _, name in ipairs(names) do
    local value = env(name)
    if value ~= nil and value ~= "" then return name, value end
  end
  return nil
end

--- Returns whether `no_proxy` sends `host` direct. `no_proxy` is `*` for every host, or a comma- or space-separated
--- list of names (each matching every name under it), addresses, and networks (`10.0.0.0/8`).
local function direct(host: string, env: function(string): string?): boolean
  local _, list = first_set({ "no_proxy", "NO_PROXY" }, env)
  if list == nil then return false end
  if list == "*" then return true end
  local address = Ip.address(host)
  local bytes = if address ~= nil then string.char(table.unpack(Ip.unmapped(address))) else "" end
  local name = host:lower():gsub("%.$", "")
  for listed in list:gmatch("[^%s,]+") do
    if address ~= nil then
      local prefix = Ip.prefix(Ip.unmap_text((listed:gsub("[%[%]]", ""))))
      if prefix ~= nil and Ip.contains(prefix, bytes) then return true end
    else
      local above = listed:lower():gsub("^%.", ""):gsub("%.$", "")
      if above ~= "" and (name == above or name:sub(-#above - 1) == "." .. above) then
        return true
      end
    end
  end
  return false
end

--- Returns whether `host` is this machine. Requests to this machine do not go through a proxy elsewhere. Unspecified
--- addresses reach it too, however spelled.
local function here(host: string): boolean
  return Url.loopback(host, { browser = true }) or Ip.unspecified(host)
end

--- Returns the proxy for a request to `host` with `scheme`, or nil and "" when none applies. When the environment
--- names an invalid proxy, returns nil and a reason. The environment value, which may hold a password, never appears
--- in an error. `env` reads a variable, [`Env.get`] if nil.
function Proxy.of(scheme: string, host: string, env?: function(string): string?): Proxy.Chosen?, string
  local get = env or Env.get
  local variable, value = first_set(names_for(scheme), get)
  if variable == nil or direct(host, get) then return nil, "" end
  local text = if value:find("://", 1, true) == nil then "http://" .. value else value end
  local parts, _ = Url.parse(text)
  -- A path, query, or fragment may be a password containing /, ?, or #, which means the part before it is not a host.
  if parts == nil or (parts.path ~= "" and parts.path ~= "/") or parts.query ~= nil or parts.fragment ~= nil then
    -- Where the proxy cannot be read, nothing says it is on this machine.
    if here(host) then return nil, "" end
    return nil, ("%s does not hold a proxy URL such as http://proxy.example:3128"):format(variable)
  end
  if here(host) and not here(parts.host) then return nil, "" end
  local kind: Proxy.Scheme
  if parts.scheme == "http" then
    kind = "http"
  elseif parts.scheme == "https" then
    kind = "https"
  elseif parts.scheme == "socks5" then
    kind = "socks5"
  elseif parts.scheme == "socks5h" then
    kind = "socks5h"
  else
    return nil, ("%s uses unsupported proxy scheme %q; use http, https, socks5 or socks5h"):format(variable, parts.scheme)
  end
  local user: string? = nil
  local password = ""
  local info = parts.userinfo
  if info ~= nil then
    local name, rest = info:match("^([^:]*):?(.*)$")
    local named, _ = Url.unescape(name or "")
    local secret, _ = Url.unescape(rest or "")
    if named == nil or secret == nil then
      return nil, ("the user or password in %s has a %% not followed by two hex digits; use %%25 instead"):format(variable)
    end
    user, password = named, secret
  end
  local port = parts.port or (if kind == "https" then TLS_PORT else PORT end)
  if port == 0 then return nil, ("%s names port 0, which no proxy has"):format(variable) end
  local key = ("%s://%s%s:%d"):format(kind, if info ~= nil then info .. "@" else "" end, parts.host, port)
  return { scheme = kind, host = parts.host, port = port, variable = variable, user = user, password = password, key = key }, ""
end

--- Returns the Proxy-Authorization header value for `proxy`, or nil if it names no user.
function Proxy.authorization(proxy: Proxy.Chosen): string?
  local user = proxy.user
  if user == nil then return nil end
  return "Basic " .. Codec.base64(user .. ":" .. proxy.password)
end

--- Sets `conn`'s timeout so each wait ends by `deadline`.
local function hold(conn: Connection.Conn, deadline: integer?)
  local left = Clock.left(deadline)
  conn:set_timeout(if left ~= nil then math.max(1, left) else nil end)
end

--- How much of the reason of a proxy a failure tells.
local PHRASE_MOST <const> = 200

--- Tunnels `conn` through the http or https `proxy` to `host` and `port`.
local function connected(conn: Connection.Conn, proxy: Proxy.Chosen, host: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  local target = Ip.authority(host, port)
  local lines: mut {wire.Line} = { { name = "Host", value = target }, { name = "User-Agent", value = "cosmic" } }
  local authorization = Proxy.authorization(proxy)
  if authorization ~= nil then
    lines[#lines + 1] = { name = "Proxy-Authorization", value = authorization }
  end
  local head, unwritable = wire.request_head("CONNECT", target, lines)
  if head == nil then return nil, unwritable end
  hold(conn, deadline)
  local wrote, unsent = conn:write(head)
  if not wrote then return nil, unsent end
  local parser: wire.Parser = wire.parser(ANSWER)
  local chunk, from = "", 1
  local interim = 0
  while true do
    local step = parser:feed(chunk, from)
    from = step.next
    if step.step == "more" then
      hold(conn, deadline)
      -- A byte at a time: the bytes after the answer are the host's, which may speak first, and the caller reads them.
      local more, why = conn:read(1)
      if more == nil then return nil, why end
      if more == false then return nil, Failure.new("it closed the connection with no answer") end
      chunk, from = more, 1
    elseif step.step == "head" then
      local status = parser:message()!.second
      if status:sub(1, 1) == "2" then return true end
      if status:sub(1, 1) ~= "1" then
        local phrase = parser:message()!.third:gsub("[^\32-\126]", "?"):sub(1, PHRASE_MOST)
        local said = ("it answered %s"):format(status) .. (if phrase ~= "" then " " .. phrase else "" end)
        if status == "403" then return nil, Failure.broken(sys.EACCES, said) end
        return nil, Failure.new(said .. (if status == "407" then ", which asks for a user and password in " .. proxy.variable else "" end))
      end
      interim = interim + 1
      if interim > INTERIM_MOST then return nil, Failure.new("it sent too many 1xx answers") end
    elseif step.step == "done" then
      parser = wire.parser(ANSWER)
    else
      return nil, Failure.new("a malformed answer: " .. step.reason)
    end
  end
end

--- Reads the next `n` bytes from `conn`, and no more.
local function exactly(conn: Connection.Conn, n: integer, deadline: integer?): (string) | (nil, Failure)
  local got = ""
  while #got < n do
    hold(conn, deadline)
    local chunk, why = conn:read(n - #got)
    if chunk == nil then return nil, why end
    if chunk == false then return nil, Failure.new("it closed the connection within its answer") end
    got = got .. chunk
  end
  return got
end

--- Returns the first locally resolved address of `host`, as "socks5" requires.
local function looked_up(host: string, deadline: integer?): (string) | (nil, Failure)
  if Url.loopback(host, { browser = true }) then return "127.0.0.1" end
  local left = Clock.left(deadline)
  local found, why = Resolver.addresses(host, { timeout_ns = if left ~= nil then math.max(1, left) else nil end })
  if found == nil then return nil, why end
  local first = found[1]
  if first == nil then return nil, Failure.new(host .. " has no address") end
  return first.address
end

--- Connects `conn` to `host` and `port` through the SOCKS5 `proxy` (RFC 1928, with RFC 1929 user and password).
local function socks(conn: Connection.Conn, proxy: Proxy.Chosen, host: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  local user, password = proxy.user, proxy.password
  if user ~= nil and (#user == 0 or #user > 255 or #password > 255) then
    return nil, Failure.new("SOCKS5 takes a user and a password of up to 255 bytes")
  end
  if proxy.scheme == "socks5" and Ip.address(host) == nil then
    local address, unfound = looked_up(host, deadline)
    if address == nil then return nil, unfound end
    host = address
  end
  hold(conn, deadline)
  local offered, unsent = conn:write(if user ~= nil then "\5\2\0\2" else "\5\1\0" end)
  if not offered then return nil, unsent end
  local method, unheard = exactly(conn, 2, deadline)
  if method == nil then return nil, unheard end
  if method == "\5\2" and user ~= nil then
    local told, untold = conn:write(string.pack("Bs1s1", 1, user, password))
    if not told then return nil, untold end
    local verdict, silent = exactly(conn, 2, deadline)
    if verdict == nil then return nil, silent end
    if verdict:byte(2) ~= 0 then
      return nil, Failure.new("it refused the user and password in " .. proxy.variable)
    end
  elseif method == "\5\255" then
    return nil, Failure.new("it accepts none of the offered authentication methods")
  elseif method ~= "\5\0" then
    return nil, Failure.new("it does not speak SOCKS5")
  end
  local bytes = Ip.address(host)
  local where: string
  if bytes ~= nil then
    where = (if #bytes == 4 then "\1" else "\4" end) .. string.char(table.unpack(bytes))
  elseif #host <= 255 then
    where = "\3" .. string.pack("s1", host)
  else
    return nil, Failure.new("SOCKS5 takes a host name of up to 255 bytes")
  end
  local asked, unasked = conn:write("\5\1\0" .. where .. string.pack(">I2", port))
  if not asked then return nil, unasked end
  local answer, unanswered = exactly(conn, 5, deadline)
  if answer == nil then return nil, unanswered end
  local version, code, _, kind, first = answer:byte(1, 5)
  if version ~= 5 then return nil, Failure.new("it does not speak SOCKS5") end
  if code ~= 0 then
    return nil, Failure.new(REFUSALS[code or 0] or ("it refused with code " .. tostring(code)))
  end
  -- The address the proxy connects from (one byte is already read) and its port.
  local rest = if kind == 1 then 3 elseif kind == 4 then 15 elseif kind == 3 then first or 0 else -1 end
  if rest < 0 then return nil, Failure.new("it does not speak SOCKS5") end
  local bound, cut = exactly(conn, rest + 2, deadline)
  if bound == nil then return nil, cut end
  return true
end

--- Returns whether a request in the clear goes to `proxy` with the full URL as its target, instead of through a
--- tunnel.
function Proxy.forwards(proxy: Proxy.Chosen): boolean
  return proxy.scheme == "http" or proxy.scheme == "https"
end

--- Tunnels `conn`, a connection to `proxy`, to `host` and `port` by `deadline`. The errno of the failure is EACCES if
--- the proxy forbids the host (403).
function Proxy.tunnel(conn: Connection.Conn, proxy: Proxy.Chosen, host: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  if Proxy.forwards(proxy) then return connected(conn, proxy, host, port, deadline) end
  return socks(conn, proxy, host, port, deadline)
end

--- A connection to a proxy that is closed at the end of its block, unless the caller has it by then.
local class Opening
  mut conn?: Connection.Conn

  function __close(self)
    local conn = self.conn
    if conn ~= nil then local _, _ = conn:abort() end
  end
end

--- Returns the prefix of a failure message for `proxy`.
local function where(proxy: Proxy.Chosen): string
  return ("the proxy at %s port %d, which %s names"):format(proxy.host, proxy.port, proxy.variable)
end

--- Connects to `proxy` itself by `deadline`, with no tunnel. TLS to an https proxy uses the trust settings of `trust`,
--- or the defaults if nil. Returns nil and a [`Failure`] that names the proxy and its variable if it cannot be reached.
function Proxy.near(proxy: Proxy.Chosen, dial: Proxy.Dial, deadline?: integer, trust?: Tls.ClientOptions): (Connection.Conn) | (nil, Failure)
  local client: Tls.Client? = nil
  if proxy.scheme == "https" then
    local made, unmade = Tls.client({ ...(trust or {}), alpn = { "http/1.1" } })
    if made == nil then return nil, Failure.within(unmade, where(proxy)) end
    client = made
  end
  local conn, why = dial(proxy.host, proxy.port, client, deadline)
  if conn == nil then return nil, Failure.within(why, where(proxy)) end
  return conn
end

--- Connects to `host` and `port` through `proxy` by `deadline`. Parameters and failures are as in [`Proxy.near`]. The
--- timeout of the connection is what was left until `deadline`, so the caller sets its own.
function Proxy.reach(proxy: Proxy.Chosen, host: string, port: integer, dial: Proxy.Dial, deadline?: integer, trust?: Tls.ClientOptions): (Connection.Conn) | (nil, Failure)
  local conn, why = Proxy.near(proxy, dial, deadline, trust)
  if conn == nil then return nil, why end
  local opening <close>: Opening = { conn = conn }
  local open, shut = Proxy.tunnel(conn, proxy, host, port, deadline)
  if not open then return nil, Failure.within(shut, where(proxy)) end
  opening.conn = nil
  -- The host's TLS goes inside the proxy's.
  return if conn:tls() ~= nil then Connection.over(conn) else conn end
end

return Proxy
