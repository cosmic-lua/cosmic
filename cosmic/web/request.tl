--- The request a handler is given: the server's, wrapped, with the
--- canonical path, the client and the scheme resolved, and the typed
--- per-request state of [`Web.key`].

local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")
local Negotiate = require("cosmic.web.negotiate")
local Server = require("cosmic.http.server")
local Url = require("cosmic.url")
local String = require("cosmic.string")

local record Request
  --- A path as the app resolved it: what [`Request.new`] is built from.
  record Parts
    --- The canonical path.
    path: string
    --- Its decoded segments.
    segments: {string}
    --- Whether it ends in "/" after a segment.
    trailing: boolean
  end

  --- A parsed Host header: see [`Request.parse_host`].
  record HostPort
    --- The lowercase host: a name, or an IPv6 literal in brackets.
    host: string
    --- The port, or nil where the header names none.
    port?: integer
  end
end

--- A key for a typed value of the request or the app: see [`Web.key`].
function Request.key<T>(name: string): Types.Key<T>
  if type(name) ~= "string" or name == "" then
    error("web: key takes a name", 2)
  end
  return { name = name, held = setmetatable({}, { __mode = "k" }) }
end

--- The key under which a request keeps its decoded query.
local QUERY: Types.Key<Url.Query> = Request.key("query")

--- Parses a Host header `value` in full. The host must be a name of letters, digits, "." and "-" (if only digits and
--- dots, a valid IPv4 address with no leading zeros) or an IPv6 literal in brackets. An optional ":" and port of one
--- to five digits, at most 65535, may follow. Rejecting anything else prevents smuggling userinfo or a path after the
--- host (`good.com:@evil.com`).
function Request.parse_host(value: string): Request.HostPort?
  local lower = value:lower()
  local host, tail: string, string
  if lower:sub(1, 1) == "[" then
    local inner, rest = lower:match("^%[([%x:.]+)%](.*)$")
    if inner == nil or rest == nil or Ip.ipv6(inner) == nil then
      return nil
    end
    host, tail = "[" .. inner .. "]", rest
  else
    local name, after = lower:match("^([%w.%-]+)(.*)$")
    if name == nil or after == nil then return nil end
    -- What only digits and dots spell is an IPv4 address or nothing:
    -- `010.0.0.1` is no name for an allow-list to meet.
    if name:find("^[%d.]+$") ~= nil and Ip.ipv4(name) == nil then return nil end
    host, tail = name, after
  end
  if tail == "" then return { host = host } end
  local digits = tail:match("^:(%d+)$")
  if digits == nil or #digits > 5 then return nil end
  local port = math.tointeger(tonumber(digits))
  if port == nil or port > 65535 then return nil end
  return { host = host, port = port }
end

--- Returns whether the Host header `value` matches any entry in `hosts` (lowercase, as stored from
--- [`Types.AppSpec.trusted_hosts`] by [`Web.app`]). Any port matches, and `"loopback"` matches any name of this
--- machine ([`Url.loopback`]). Returns false if `value` is not a valid `host[:port]`.
function Request.trusts_host(hosts: {string}, value?: string): boolean
  local named = if value ~= nil then Request.parse_host(value) else nil end
  if named == nil then return false end
  for _, host in ipairs(hosts) do
    -- "loopback" is a rule, never the name itself: a Host of `loopback` could resolve anywhere.
    if host == "loopback" then
      if Url.loopback(named.host, { browser = true }) then return true end
    elseif host == named.host then
      return true
    end
  end
  return false
end

--- What [`Request.new`] makes.
local class Made is Types.Request
  function header(self, name: string): string?
    return self.headers[name:lower()]
  end

  function bytes(self): (string) | (nil, Failure)
    local body_text = self.body_text
    if body_text ~= nil then return body_text end
    local body_failure = self.body_failure
    if body_failure ~= nil then return nil, body_failure end
    local data, why = Stream.read_all(self.raw.body)
    if data == nil then
      -- The reader is spent: a second call returns the same failure.
      self.body_failure = why
      return nil, why
    end
    self.body_text = data
    self.raw.body = Stream.from_string(data)
    return data
  end

  function text(self): (string) | (nil, Failure)
    local data, why = self:bytes()
    if data == nil then return nil, why end
    if not utf8.len(data) then return nil, Failure.new("web: the body is not valid UTF-8") end
    return data
  end

  function get<T>(self, key: Types.Key<T>): T?
    return key.held[self.slots]
  end

  function set<T>(self, key: Types.Key<T>, value: T)
    key.held[self.slots] = value
  end

  function query(self): (Url.Query) | (nil, Failure)
    local cached = self:get(QUERY)
    if cached ~= nil then return cached end
    local decoded, why = Url.decode_query(self.query_string)
    if decoded == nil then return nil, why end
    self:set(QUERY, decoded)
    return decoded
  end

  function accepts(self, offers: {string}): string?
    return Negotiate.best(self.headers["accept"], offers)
  end

  function url_for(self, name: string, params?: {string: string | integer},
                   queries?: {string:string}): (string) | (nil, Failure)
    return self.app:url_for(name, params, queries)
  end

  function base_url(self): (string) | (nil, Failure)
    if self.app.spec.trusted_hosts == nil then
      return nil, Failure.new("web: base_url needs trusted_hosts, since the Host header is the client's")
    end
    local host = self.host
    if host == nil then return nil, Failure.new("web: the request names no host") end
    local parsed = Request.parse_host(host)
    if parsed == nil then return nil, Failure.new("web: the request's host is not a host name") end
    local port = parsed.port
    return Url.origin(self.scheme, parsed.host, port)
  end
end

--- Returns the last entry of a comma-separated forwarding header, or nil if none exists. That entry is the one added
--- by the proxy next to the app; earlier entries can be written by the client.
local function last_entry(value: string?): string?
  if value == nil then return nil end
  -- Found from the end: `([^,]*)$` retries at every byte of a long entry.
  local comma = value:reverse():find(",", 1, true)
  local entry: string
  if comma == nil then
    entry = String.trim(value)
  else
    entry = String.trim(value:sub(#value - comma + 2))
  end
  if entry == "" then return nil end
  return entry
end

--- Returns the bytes of the numeric address `host` ([`Ip.address`]), or nil if `host` is not an address. An
--- IPv4-mapped IPv6 address (`::ffff:192.0.2.1`, as a listener on `::` reports an IPv4 peer) returns its 4 IPv4 bytes
--- so it matches IPv4 prefixes.
local function mapped_bytes(host: string): string?
  local bytes = Ip.address(host)
  return if bytes ~= nil then string.char(table.unpack(Ip.unmapped(bytes))) else nil end
end

--- Whether `host`, a numeric address, lies in a prefix of `proxies`.
local function proxy_address(proxies: Types.Proxies, host: string): boolean
  local bytes = mapped_bytes(host)
  if bytes == nil then return false end
  for _, prefix in ipairs(proxies.prefixes) do
    if Ip.contains(prefix, bytes) then return true end
  end
  return false
end

--- What "loopback" stands for in a `trusted_proxy`.
local LOOPBACK <const>: {string} = { "127.0.0.0/8", "::1/128" }

--- Returns the prefix named by `entry` (an address or "address/bits"), or nil and a reason.
local function proxy_prefix(entry: string): Ip.Prefix?, string
  if entry:find("%", 1, true) then return nil, "names a zone, which a proxy's address cannot" end
  local address, bits_text = entry:match("^([^/]*)/(%d+)$")
  local spelled = Ip.address(address or entry)
  if spelled == nil then return nil, "is no address, prefix, \"loopback\" or \"unix\"" end
  local bytes = assert(mapped_bytes(address or entry))
  -- An IPv4 address mapped into IPv6 is matched as IPv4 ([`mapped_bytes`]),
  -- so a prefix of the mapped range is the IPv4 prefix it spells.
  local shift = #spelled * 8 - #bytes * 8
  local bits = #bytes * 8
  if bits_text ~= nil then
    local given = math.tointeger(tonumber(bits_text))
    if given == nil or given > #spelled * 8 then
      return nil, "has a prefix longer than its address"
    end
    if given < shift then
      return nil, "is an IPv4-mapped prefix shorter than /96, which spans more than IPv4: name the IPv4 prefix"
    end
    bits = given - shift
    if Ip.mask(bytes, bits) ~= bytes then return nil, "has bits set past its prefix" end
  end
  return { bytes = bytes, bits = bits }, ""
end

--- Parses an app's [`Types.AppSpec.trusted_proxy`] `list` into trusted proxies. Returns `false` if `list` is nil,
--- `false` or empty. Returns nil and a Failure if `list` is not a list (a Lua caller may pass `true`) or holds an
--- entry that does not match any supported form.
function Request.proxies(list: ({string} | boolean)?): (Types.Proxies | false) | (nil, Failure)
  if list == nil or list == false then return false end
  if type(list) ~= "table" then
    return nil, Failure.new(("web: trusted_proxy lists the proxy's peers, such as { \"loopback\" }, " ..
      "{ \"10.0.0.2\" }, { \"10.0.0.0/8\" } or { \"unix\" }, not %s"):format(tostring(list)))
  end
  local unix = false
  local prefixes: mut {Ip.Prefix} = {}
  for _, entry in ipairs(list) do
    if type(entry) ~= "string" then
      return nil, Failure.new(("web: trusted_proxy: %s is no address, prefix, \"loopback\" or \"unix\""):format(tostring(entry)))
    elseif entry == "unix" then
      unix = true
    else
      local texts: {string} = if entry == "loopback" then LOOPBACK else { entry } end
      for _, spelled in ipairs(texts) do
        local prefix, why = proxy_prefix(spelled)
        if prefix == nil then
          return nil, Failure.new(("web: trusted_proxy: %q %s"):format(entry, why))
        end
        prefixes[#prefixes + 1] = prefix
      end
    end
  end
  if not unix and #prefixes == 0 then return false end
  return { unix = unix, prefixes = prefixes }
end

--- Whether `raw` came from one of `proxies`: a TCP peer at one of their addresses, or a connection to a unix-socket
--- listener when `proxies` includes "unix".
local function from_proxy(proxies: Types.Proxies, raw: Server.Request): boolean
  local peer = raw.peer
  if peer ~= nil and peer.kind == "tcp" then
    local host = peer.host
    return host ~= nil and proxy_address(proxies, host)
  end
  local listener = raw.listener
  return proxies.unix and listener ~= nil and listener.kind == "unix"
end

--- Returns the client address from `X-Forwarded-For`'s `value` behind `proxies`: the right-most entry that is not a
--- proxy address. Each proxy appends the address that reached it, so anything left of the first non-proxy is
--- untrusted. An IPv6 entry is lower-cased so one client has one spelling. Returns nil (so the client is the peer) if
--- an entry to the right of that one is not a bare address (a port, brackets, a zone or junk). Also returns nil if
--- every entry is a proxy address, because the client could still have written the left-most entry.
local function forwarded_client(proxies: Types.Proxies, value: string?): string?
  if value == nil then return nil end
  local entries: mut {string} = {}
  local from = 1
  while true do
    local comma = value:find(",", from, true)
    entries[#entries + 1] = String.trim(value:sub(from, (comma or (#value + 1)) - 1))
    if comma == nil then break end
    from = comma + 1
  end
  for i = #entries, 1, -1 do
    local entry = assert(entries[i])
    if mapped_bytes(entry) == nil then return nil end
    if not proxy_address(proxies, entry) then return entry:lower() end
  end
  return nil
end

--- Returns the host for `raw`, as [`Request.new`] sets `host`: its Host header, or the last `X-Forwarded-Host` entry
--- if `raw` came through one of the app's `proxies`. Returns nil if neither header sets a host. The server's
--- [`Server.ServeSpec.body_limit`] reads it before the request is made.
function Request.host_of(app: Types.App, raw: Server.Request): string?
  local host = raw.headers["host"]
  local proxies = app.proxies
  if proxies ~= nil and from_proxy(proxies, raw) then
    host = last_entry(raw.headers["x-forwarded-host"]) or host
  end
  return host
end

--- Wraps `raw`, the server's request, for `app`, with the path `parts`
--- the app made canonical.
function Request.new(app: Types.App, raw: Server.Request, parts: Request.Parts): Types.Request
  local headers = raw.headers
  local scheme = if raw.tls ~= nil then "https" else "http" end
  local host = Request.host_of(app, raw)
  local client: Types.Client? = nil
  local peer = raw.peer
  local peer_host = if peer ~= nil then peer.host else nil end
  if peer ~= nil and peer.kind == "tcp" and peer_host ~= nil then
    client = { host = peer_host, port = peer.port }
  end
  local proxies = app.proxies
  if proxies ~= nil and from_proxy(proxies, raw) then
    local proto = last_entry(headers["x-forwarded-proto"])
    if proto ~= nil and proto:lower() == "https" then scheme = "https" end
    local from = forwarded_client(proxies, headers["x-forwarded-for"])
    if from ~= nil then client = { host = from } end
  end
  local request: Made = {
    raw = raw, method = raw.method, path = parts.path, segments = parts.segments,
    query_string = raw.query, headers = headers, params = {}, mount_path = "", app = app,
    state = {}, client = client, scheme = scheme, host = host, trailing = parts.trailing,
    slots = {}, bodies = {}, cleanups = {}, route = nil, outcome = nil, body_text = nil, body_failure = nil,
  }
  return request
end

return Request
