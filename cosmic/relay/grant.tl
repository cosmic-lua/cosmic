--- Parses a policy's `connect` target using one shared grammar. [`cosmic.sandbox`] validates `connect` entries with
--- this grammar, the sandbox starter plans the relay from it, and the relay matches requests against it.
---
--- A target has the form `host:port`. The host is one of:
---
--- - a DNS name: labels of letters, digits and inner hyphens, at most 63 bytes per label and 253 bytes in total, with
---   no final label that `inet_aton` would read as a number. Names are lower-cased and a trailing dot is removed, so
---   `API.Example.com.` and `api.example.com` are the same grant;
--- - an IPv4 address of four decimal octets with no leading zero;
--- - an IPv6 address in brackets (`[::1]`), in any spelling the strict grammar accepts, normalized to RFC 5952 form;
--- - `*`, which grants every name (never an address, private or numeric: those need a grant that names them).
---
--- The port is a decimal number from 1 to 65535 with no leading zero, or `*` for any port. A pattern such as
--- `*.example.com` is refused because the relay matches whole names, so that grant would open nothing. Every host
--- accepted here except `*` can be carried as a request host by the relay's CONNECT and SOCKS readers.
---
--- A tailnet target (`tag:db:5432` or `user:will@example.com:*`) is parsed by [`Grant.tailnet`] instead. It names
--- tailnet nodes whose addresses the sandbox grants at startup.
---
--- The name grammar belongs to this module alone, and the numeric grammar is the strict address grammar used across
--- cosmic. The relay's readers and address checks use both, so any host the policy accepts is parsed the same way
--- everywhere. Every function in this module is pure and never raises.
---
---     local target = assert(Grant.parse("API.Example.com.:443"))
---     print(target.kind, target.text) -- name  api.example.com:443
--- @tree
--- @computes

local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")

local record Grant
  --- What a target's host is.
  enum Kind
    "any"
    "name"
    "ipv4"
    "ipv6"
  end

  --- A parsed `connect` target.
  record Target
    --- What the host is.
    kind: Kind
    --- The host in its canonical form: "*" for `any`, a name lower-cased
    --- without a trailing dot, four decimal octets, or an IPv6 address in
    --- RFC 5952's form without brackets.
    host: string
    --- For an address, its bytes (4 or 16); nil otherwise.
    bytes?: {integer}
    --- The port, 0 for any.
    port: integer
    --- The target in its canonical text: `host:port` with an IPv6 host in
    --- brackets and "*" for a port of any.
    text: string
  end

  --- What a tailnet target names.
  enum TailnetKind
    --- The nodes of the tailnet that carry an ACL tag.
    "tag"
    --- The nodes a user of the tailnet owns, untagged.
    "user"
  end

  --- A parsed `connect` target that names nodes of the machine's tailnet: `tag:<tag>:<port>` or
  --- `user:<login>:<port>`. It opens nothing itself. When the sandbox starts, it asks tailscaled which nodes the
  --- target names and grants their addresses ([`cosmic.sandbox.tailnet`]).
  record Tailnet
    --- What it names.
    kind: TailnetKind
    --- For "tag", the tag with its prefix (`tag:db`), as the tailnet
    --- policy writes it; for "user", the login name, lower-cased
    --- (`will@example.com`).
    name: string
    --- The port, 0 for any.
    port: integer
    --- The target in its canonical text.
    text: string
  end
end

--- The longest DNS name, and its longest label, in bytes.
local MAX_NAME <const> = 253
local MAX_LABEL <const> = 63

--- Returns true if `label` (a name's final label) can be read as a number by a resolver: all digits, or `0x` followed
--- by hex digits (the `inet_aton` forms).
local function numeric(label: string): boolean
  return label:find("^%d+$") ~= nil or label:find("^0x%x*$") ~= nil
end

--- Returns `text` as a canonical DNS name (lower-case, trailing dot removed), or nil and a [`Failure`] explaining why
--- it is invalid. A valid name consists of labels of letters, digits and inner hyphens, at most 63 bytes each and 253
--- bytes in total, whose final label is not a number.
function Grant.name(text: string): (string) | (nil, Failure)
  if type(text) ~= "string" then return nil, Failure.new("a host name is text") end
  if text:sub(-1) == "." then
    text = text:sub(1, -2)
  end
  if text == "" then
    return nil, Failure.new("empty host name")
  end
  if #text > MAX_NAME then
    return nil, Failure.new("host name longer than 253 bytes")
  end
  text = text:gsub("%u", string.lower)
  local last = ""
  for label in (text .. "."):gmatch("([^.]*)%.") do
    if label == "" then
      return nil, Failure.new("host name with an empty label")
    end
    if #label > MAX_LABEL then
      return nil, Failure.new("host name label longer than 63 bytes")
    end
    if not label:find("^[a-z0-9][a-z0-9-]*$") or label:sub(-1) == "-" then
      return nil, Failure.new("host name label that is not letters, digits and inner hyphens")
    end
    last = label
  end
  if numeric(last) then
    return nil, Failure.new("host name whose last label is a number (write an IPv4 address in four parts)")
  end
  return text
end

--- Parses a decimal port from 1 to 65535 with no leading zero, or returns nil and a [`Failure`] explaining why it is
--- invalid.
function Grant.port(text: string): (integer) | (nil, Failure)
  if type(text) ~= "string" then return nil, Failure.new("a port is text") end
  local why = "port is not a decimal number from 1 to 65535 without leading zeros"
  if not text:find("^[1-9]%d*$") or #text > 5 then
    return nil, Failure.new(why)
  end
  local port = math.tointeger(tonumber(text))
  if port == nil or port > 65535 then
    return nil, Failure.new(why)
  end
  return port
end

--- `host:port` in its canonical text.
local function text_of(kind: Grant.Kind, host: string, port: integer): string
  if kind == "ipv6" then host = "[" .. host .. "]" end
  return host .. ":" .. (if port == 0 then "*" else tostring(port) end)
end

--- Parses a `connect` target `text` (`host:port`), or returns nil and a [`Failure`] naming the first error without
--- repeating the target. The host is a DNS name, an IPv4 address, an IPv6 address in brackets or "*", followed by ":"
--- and a port or "*" (see the module's header).
function Grant.parse(text: string): (Grant.Target) | (nil, Failure)
  if type(text) ~= "string" then return nil, Failure.new("a target is text") end
  local host, at = text:match("^(.+):([^:]+)$")
  if host == nil or at == nil then return nil, Failure.new("not host:port") end
  local port = 0
  if at ~= "*" then
    local number, why = Grant.port(at)
    if number == nil then return nil, why end
    port = number
  end
  local inner = host:match("^%[(.*)%]$")
  if inner ~= nil then
    local bytes = (inner:find(":", 1, true) and Ip.address(inner)) or nil
    if bytes == nil or #bytes ~= 16 then
      return nil, Failure.new("brackets hold an IPv6 address and nothing else")
    end
    local canonical = Ip.ipv6_text(bytes)
    return { kind = "ipv6", host = canonical, bytes = bytes, port = port,
      text = text_of("ipv6", canonical, port) }
  end
  if host:find(":", 1, true) then
    return nil, Failure.new("an IPv6 host is written in brackets")
  end
  if host == "*" then
    return { kind = "any", host = "*", port = port, text = text_of("any", "*", port) }
  end
  if host:find("*", 1, true) then
    return nil, Failure.new("a host is a whole name or \"*\", not a pattern")
  end
  if host:find("[%[%]]") then
    return nil, Failure.new("brackets hold an IPv6 address and nothing else")
  end
  local bytes = Ip.address(host)
  if bytes ~= nil then
    return { kind = "ipv4", host = host, bytes = bytes, port = port,
      text = text_of("ipv4", host, port) }
  end
  local name, why = Grant.name(host)
  if name == nil then return nil, why end
  return { kind = "name", host = name, port = port, text = text_of("name", name, port) }
end

--- The most bytes of a tag's name or a login name.
local MAX_TAILNET_NAME <const> = 256

--- Parses a tailnet `connect` target `text`, or returns nil and a [`Failure`] explaining why it is invalid. A tailnet
--- target is either `tag:` followed by a letter and letters, digits and hyphens (as an ACL tag is written), or
--- `user:` followed by a login name (`will@example.com`, `alice@github`), then ":" and a port or "*". Returns `false`
--- if `text` is neither kind (`tag:443` is a host named `tag`), so the caller parses it with [`Grant.parse`] instead.
function Grant.tailnet(text: string): (Grant.Tailnet | false) | (nil, Failure)
  if type(text) ~= "string" then return false end
  -- A host named `tag` or `user` (`tag:443`) is a name, for Grant.parse:
  -- a tailnet target has a name between two colons.
  local kind = text:match("^(%a+):.*:[^:]*$") or ""
  if kind ~= "tag" and kind ~= "user" then return false end
  local name, at = text:match("^%a+:(.*):([^:]+)$")
  if name == nil or at == nil then
    return nil, Failure.new(kind .. ": is " .. kind .. ":<name>:<port>")
  end
  local port = 0
  if at ~= "*" then
    local number, why = Grant.port(at)
    if number == nil then return nil, why end
    port = number
  end
  if #name > MAX_TAILNET_NAME then
    return nil, Failure.new("a " .. kind .. " is at most 256 bytes")
  end
  local shown = if port == 0 then "*" else tostring(port) end
  if kind == "tag" then
    if name:match("^%a[%w%-]*$") == nil then
      return nil, Failure.new("a tag is a letter, then letters, digits and hyphens (tag:db)")
    end
    return { kind = "tag", name = "tag:" .. name, port = port, text = "tag:" .. name .. ":" .. shown }
  end
  local login = name:lower()
  if login:match("^[%w._%%+%-]+@[%w._%-]+$") == nil then
    return nil, Failure.new("a user is a login name, such as will@example.com or alice@github")
  end
  return { kind = "user", name = login, port = port, text = "user:" .. login .. ":" .. shown }
end

return Grant
