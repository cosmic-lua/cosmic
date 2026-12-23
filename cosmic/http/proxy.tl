--- Internal: the proxy that the environment names for a request, and a
--- way through it. curl's rules choose one: `http_proxy` (lower case
--- alone, as a CGI server sets HTTP_PROXY from a request's header) or
--- `https_proxy`, else `all_proxy`, and `no_proxy` for the hosts that go
--- direct. An http or https proxy tunnels by CONNECT, and a SOCKS5 one
--- by its own request.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Url = require("cosmic.url")
local wire = require("cosmic.http.wire")
local Net = require("cosmic.net")

--- The ports of a proxy that names none, as curl's.
local PORT <const>, TLS_PORT <const> = 1080, 443

--- The most answers of 1xx that a proxy gives before its own.
local INTERIM_MOST <const> = 100

--- The most bytes of the head of a proxy's answer, and of one line.
local HEAD_BYTES <const> = 64 * 1024

--- What a proxy's answer to CONNECT may be: a head, and no body.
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
  --- How a proxy is spoken to; "socks5" is given an address, and
  --- "socks5h" the name to look up itself.
  enum Scheme
    "http"
    "https"
    "socks5"
    "socks5h"
  end

  --- A proxy of the environment's.
  record Chosen
    scheme: Scheme
    host: string
    port: integer
    --- The variable that names it, for a failure.
    variable: string
    --- Its user info, unescaped.
    user?: string
    password: string
    --- All of it as one text, which no other proxy has.
    key: string
  end
end

local OF_HTTPS <const>: {string} = { "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }
local OF_HTTP <const>: {string} = { "http_proxy", "all_proxy", "ALL_PROXY" }

--- The names of the variables that hold a proxy for `scheme`, the first
--- set first.
local function names_for(scheme: string): {string}
  return if scheme == "https" then OF_HTTPS else OF_HTTP end
end

--- The first of `names` that is set, not empty, and its value.
local function first_set(names: {string}): (string, string) | (nil)
  for _, name in ipairs(names) do
    local value = Env.get(name)
    if value ~= nil and value ~= "" then return name, value end
  end
  return nil
end

--- The variable that names a proxy for `scheme`, whatever `no_proxy` says; nil for none.
function Proxy.variable(scheme: string): string?
  local name = first_set(names_for(scheme))
  return name
end

--- Whether `no_proxy` sends `host` direct: a list, with commas or
--- blanks between, of names, each with every name under it, and of
--- addresses and networks (`10.0.0.0/8`); or `*` for every host.
local function direct(host: string): boolean
  local _, list = first_set({ "no_proxy", "NO_PROXY" })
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

--- Whether `host` is this machine: a proxy elsewhere is not given a
--- request to it. The wildcard addresses reach it too, however spelled.
local function here(host: string): boolean
  if Url.loopback(host, { browser = true }) then return true end
  local bytes = Ip.address(host)
  if bytes == nil then return false end
  for _, byte in ipairs(Ip.unmapped(bytes)) do
    if byte ~= 0 then return false end
  end
  return true
end

--- The proxy that a request to `host` with `scheme` goes through, nil for
--- none; false and why where the environment names one that is none. The
--- value, which may hold a password, is in no failure.
function Proxy.of(scheme: string, host: string): Proxy.Chosen?, string
  local variable, value = first_set(names_for(scheme))
  if variable == nil or direct(host) then return nil, "" end
  local text = if value:find("://", 1, true) == nil then "http://" .. value else value end
  local parts, _ = Url.parse(text)
  -- A path, a query or a fragment may be a password that holds the /, ?
  -- or # which starts it, and what is before it no host.
  if parts == nil or (parts.path ~= "" and parts.path ~= "/") or parts.query ~= nil or parts.fragment ~= nil then
    -- Where the proxy cannot be read, nothing says it is on this machine.
    if here(host) then return nil, "" end
    return nil, ("http: %s holds no URL of a proxy, as http://proxy.example:3128"):format(variable)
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
    return nil, ("http: %s names a proxy of the scheme %q; http, https, socks5 and socks5h are taken"):format(variable, parts.scheme)
  end
  local user: string? = nil
  local password = ""
  local info = parts.userinfo
  if info ~= nil then
    local name, rest = info:match("^([^:]*):?(.*)$")
    local named, _ = Url.unescape(name or "")
    local secret, _ = Url.unescape(rest or "")
    if named == nil or secret == nil then
      return nil, ("http: the user or the password in %s holds a %%, not followed by two hex digits; %%25 is one"):format(variable)
    end
    user, password = named, secret
  end
  local port = parts.port or (if kind == "https" then TLS_PORT else PORT end)
  if port == 0 then return nil, ("http: %s names port 0, which no proxy has"):format(variable) end
  local key = ("%s://%s%s:%d"):format(kind, if info ~= nil then info .. "@" else "" end, parts.host, port)
  return { scheme = kind, host = parts.host, port = port, variable = variable, user = user, password = password, key = key }, ""
end

--- The Proxy-Authorization of `proxy`; nil where it names no user.
function Proxy.authorization(proxy: Proxy.Chosen): string?
  local user = proxy.user
  if user == nil then return nil end
  return "Basic " .. Codec.base64(user .. ":" .. proxy.password)
end

--- `host` and `port` as one authority, an IPv6 address in brackets.
local function at(host: string, port: integer): string
  return (if host:find(":", 1, true) ~= nil then "[" .. host .. "]" else host end) .. ":" .. tostring(port)
end

--- Has each wait of `conn` end by `deadline`.
local function hold(conn: Net.Conn, deadline: integer?)
  local left = Clock.left(deadline)
  conn:set_timeout(if left ~= nil then math.max(1, left) else nil end)
end

--- Has the http or https `proxy` at the end of `conn` tunnel to `host` and `port`.
local function connected(conn: Net.Conn, proxy: Proxy.Chosen, host: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  local target = at(host, port)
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
      local more, why = conn:read()
      if more == nil then return nil, why end
      if more == false then return nil, Failure.new("it closed the connection with no answer") end
      chunk, from = more, 1
    elseif step.step == "head" then
      local status = parser:message()!.second
      if status:sub(1, 1) == "2" then
        -- The server speaks after the client in what goes through here,
        -- so these are bytes of the proxy's own.
        if from <= #chunk then return nil, Failure.new("it sent bytes after its answer") end
        return true
      end
      if status:sub(1, 1) ~= "1" then
        return nil, Failure.new(("it answered %s"):format(status) ..
            (if status == "407" then ", which asks for a user and password in " .. proxy.variable else "" end))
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

--- The next `n` bytes of `conn`, and none after.
local function exactly(conn: Net.Conn, n: integer, deadline: integer?): (string) | (nil, Failure)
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

--- The first address of `host`, looked up here, as "socks5" has it.
local function looked_up(host: string, deadline: integer?): (string) | (nil, Failure)
  if Url.loopback(host, { browser = true }) then return "127.0.0.1" end
  local left = Clock.left(deadline)
  local found, why = Net.resolve(host, { timeout_ns = if left ~= nil then math.max(1, left) else nil end })
  if found == nil then return nil, why end
  local first = found[1]
  if first == nil then return nil, Failure.new(host .. " has no address") end
  return first.address
end

--- Has the SOCKS5 `proxy` at the end of `conn` connect to `host` and
--- `port` (RFC 1928, with RFC 1929's user and password).
local function socks(conn: Net.Conn, proxy: Proxy.Chosen, host: string, port: integer, deadline: integer?): (true) | (nil, Failure)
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
    return nil, Failure.new("it takes none of the ways to sign in that are offered")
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
    return nil, Failure.new(REFUSALS[code or 0] or "it refused, by the code " .. tostring(code))
  end
  -- The address it connects from, of which one byte is read, and its port.
  local rest = if kind == 1 then 3 elseif kind == 4 then 15 elseif kind == 3 then first or 0 else -1 end
  if rest < 0 then return nil, Failure.new("it does not speak SOCKS5") end
  local bound, cut = exactly(conn, rest + 2, deadline)
  if bound == nil then return nil, cut end
  return true
end

--- Whether a request in the clear goes to `proxy` itself, with the whole
--- URL as its target, and not through a tunnel.
function Proxy.forwards(proxy: Proxy.Chosen): boolean
  return proxy.scheme == "http" or proxy.scheme == "https"
end

--- Makes `conn`, a connection to `proxy`, one to `host` and `port`, by
--- `deadline`.
function Proxy.tunnel(conn: Net.Conn, proxy: Proxy.Chosen, host: string, port: integer, deadline: integer?): (true) | (nil, Failure)
  if Proxy.forwards(proxy) then return connected(conn, proxy, host, port, deadline) end
  return socks(conn, proxy, host, port, deadline)
end

return Proxy
