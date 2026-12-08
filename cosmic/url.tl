--- URLs in pure Teal: percent-escaping one piece of a URL, unescaping
--- it, a request path split into the names it is safe to join under a
--- directory, and an absolute URL read into its parts.
---
--- - [`Url.escape`] and [`Url.unescape`]: percent-encoding (RFC 3986),
---   one way for a path segment, a query name and a query value.
--- - [`Url.segments`]: a path's segments, unescaped, refusing one that
---   would climb out of the directory they are joined under.
--- - [`Url.decode_query`] and [`Url.encode_query`]: a query string or an
---   urlencoded form body read into a [`Query`] of names and values, and
---   written back.
--- - [`Url.parse`]: `scheme://[userinfo@]host[:port][/path][?query][#fragment]`
---   read into a [`Parts`].
--- - [`Url.resolve`]: a reference resolved against a base, as a browser
---   follows a link, or a package format a relationship's target.
---
---     local url = "https://example.com/files/" .. Url.escape("a b.txt")
---     local parts = assert(Url.parse(url))
---     print(parts.host, parts.path) -- example.com  /files/a%20b.txt
---
--- Nothing here raises on its text: a function that fails returns `nil`
--- and why, under the module's name.

local Failure = require("cosmic.failure")
local Ip = require("cosmic.internal.ip")
local String = require("cosmic.string")

local record Url
  --- An absolute URL's parts, as [`Url.parse`] reads them. The scheme
  --- and host are lowercased; the user info, path, query and fragment
  --- are as written, still escaped.
  record Parts
    --- The scheme, lowercased: "https".
    scheme: string
    --- What comes before an `@` in the authority, as written, or nil
    --- when there is no `@`.
    mut userinfo?: string
    --- The host, lowercased: a name, an IPv4 address, or an IPv6
    --- address without its brackets ("::1").
    mut host: string
    --- The port, or nil when the URL names none (or an empty one, as
    --- "http://h:/").
    mut port?: integer
    --- The path, as written: "" when the URL has none, else starting
    --- with "/".
    path: string
    --- What follows the first `?`, up to a `#`, or nil when there is no
    --- `?`.
    mut query?: string
    --- What follows the first `#`, or nil when there is no `#`.
    mut fragment?: string
  end

  --- One name and value of a query or form, unescaped.
  record Pair
    --- The name, which may be "".
    name: string
    --- The value, "" when the piece had no `=`.
    value: string
  end

  --- A decoded query or urlencoded form: the pairs in the order sent, and
  --- each name's values in that order.
  record Query
    --- Every pair, in the order sent.
    pairs: mut {Pair}
    --- Each name's values in the order sent; every name in `pairs` is a key.
    by_name: mut {string: mut {string}}
  end

  --- What [`Url.decode_query`] is told; each field is optional.
  record QueryOptions
    --- The most pairs read; more is a refusal (1000).
    max_pairs?: integer
    --- The most bytes of text read; more is a refusal (nil: no bound, as
    --- the caller of a server bounds the head and body it hands over).
    max_bytes?: integer
    --- Read a `%` not followed by two hex digits as itself rather than
    --- refusing (false).
    lenient?: boolean
    --- Refuse a name or value that is not valid UTF-8 (true).
    utf8?: boolean
  end
end

--- What a function of this module returns when it fails: nil and a
--- [`Failure`] of `why` under its name.
local refuse <const> = Failure.refuser("url")

--- Every byte's escape, by the byte: itself for an unreserved one
--- (A-Z a-z 0-9 - . _ ~), `%` and two uppercase hex digits for any
--- other. `gsub` takes the table as its replacement, one lookup a byte.
local escape_of: mut {string:string} = {}
--- Every pair of hex digits, either case, to the byte it spells.
local byte_of_hex: mut {string:string} = {}
do
  for byte = 0, 255 do
    local ch = string.char(byte)
    if ch:find("^[A-Za-z0-9._~-]$") then
      escape_of[ch] = ch
    else
      escape_of[ch] = ("%%%02X"):format(byte)
    end
    local lower, upper = ("%02x"):format(byte), ("%02X"):format(byte)
    for _, h in ipairs({ lower:sub(1, 1), upper:sub(1, 1) }) do
      for _, l in ipairs({ lower:sub(2, 2), upper:sub(2, 2) }) do
        byte_of_hex[h .. l] = ch
      end
    end
  end
end

--- `text` with every byte but the unreserved ones (A-Z a-z 0-9 `-` `.`
--- `_` `~`) written as `%` and two uppercase hex digits. What it
--- returns is safe as a path segment, a query name or a query value:
--- a `/`, `?`, `&`, `=`, `#`, `+`, space or `%` in `text` is escaped
--- too, so it reads back as itself and never as part of the URL's
--- structure. [`Http.open`] escapes the bytes a URL never holds
--- literally (a space, a control byte, a byte past ASCII, ...) in the
--- URL it is given, but leaves a reserved byte, and a `%` before two
--- hex digits, as written, as part of that structure: a name that may
--- hold one goes in through this.
--- @param text string Any bytes
--- @return string The escaped text
function Url.escape(text: string): string
  return (text:gsub(".", escape_of))
end

--- `text` with each `%` and two hex digits, of either case, replaced by
--- the byte they spell; `offset` is added to a byte position named in a
--- refusal, for text taken from inside a longer string.
local function unescape(text: string, offset: integer): (string) | (nil, Failure)
  local at = text:find("%", 1, true)
  while at ~= nil do
    if not text:find("^%x%x", at + 1) then
      return refuse(("'%%' at byte %d is not followed by two hex digits"):format(at + offset))
    end
    at = text:find("%", at + 3, true)
  end
  return (text:gsub("%%(%x%x)", byte_of_hex))
end

--- The bytes percent-escaped `text` spells: each `%` and two hex digits,
--- of either case, becomes the byte they name, which may be any byte
--- (a NUL, a `/`). A `+` is left as it is: reading it as a space is a
--- form's rule, not a URL's. A `%` not followed by two hex digits
--- makes it return `nil` and why, naming its byte.
--- @param text string The escaped text
--- @return string | nil The bytes it spells
--- @return Failure | nil Why it was refused
function Url.unescape(text: string): (string) | (nil, Failure)
  return unescape(text, 0)
end

--- The segments of a URL's `path`, unescaped, for a server to find a
--- file or route by: the path is split on `/` before anything is
--- unescaped, so an escaped `/` (`%2F`) never splits one. An empty
--- segment (from `//` or a trailing `/`) and a `.` are dropped, so for
--- "/" it returns `{}`. A segment that is `..` (`%2e%2e` included), or that
--- holds a `/` or a NUL once unescaped, makes it return `nil` and why,
--- as does a path that does not start with `/` or a malformed escape.
---
--- So `root .. "/" .. table.concat(segments, "/")` names a path under
--- `root` that cannot climb out of it by its name -- though a symbolic
--- link inside `root` still can. Hand it the path alone, without the
--- query: a `?` here is part of a segment.
--- @param path string A path, still escaped, starting with "/"
--- @return {string} | nil Its segments, unescaped
--- @return Failure | nil Why it was refused
function Url.segments(path: string): ({string}) | (nil, Failure)
  if path:sub(1, 1) ~= "/" then
    return refuse("the path does not start with '/'")
  end
  local out: mut {string} = {}
  local at = 2
  while at <= #path do
    local slash = path:find("/", at, true) or #path + 1
    if slash > at then
      local piece, why = unescape(path:sub(at, slash - 1), at - 1)
      if piece == nil then
        return nil, why
      end
      if piece == ".." then
        return refuse(("the segment at byte %d is '..', which climbs out of the path"):format(at))
      elseif piece:find("/", 1, true) then
        return refuse(("the segment at byte %d holds an escaped '/'"):format(at))
      elseif piece:find("\0", 1, true) then
        return refuse(("the segment at byte %d holds a NUL"):format(at))
      elseif piece ~= "." then
        out[#out + 1] = piece
      end
    end
    at = slash + 1
  end
  return out
end

--- Reads `piece`, which starts at byte `at` of the whole text, as a name
--- or a value: `+` as a space, then escapes. In `lenient` mode a stray `%`
--- stays.
local function decode_piece(piece: string, at: integer, lenient: boolean): (string) | (nil, Failure)
  piece = (piece:gsub("%+", " "))
  if lenient then
    return (piece:gsub("%%(%x%x)", byte_of_hex))
  end
  return unescape(piece, at - 1)
end

--- `text` as a query string or an urlencoded form body
--- (`application/x-www-form-urlencoded`, which share a grammar): split on
--- `&` alone (a `;` is data, as an intermediary that splits on `&` would
--- read it), each piece on its first `=`, a `+` read as a space and then
--- each escape unescaped. Pairs keep the order sent, and an empty piece
--- (`a=1&&b=2`) is skipped and not counted. A piece without `=` is a name
--- with the value "", and one that starts with `=` a pair named "".
---
--- Returns `nil` and why when a `%` is not followed by two hex digits
--- (naming its byte in `text`, as [`Url.segments`] does; `lenient` keeps
--- it as a `%` instead), when a decoded name or value is not valid UTF-8
--- (naming the pair; `utf8 = false` allows any bytes), or when the text
--- is past `max_bytes` or holds more than `max_pairs` pairs (1000). A
--- decoded NUL is allowed through, as in [`Url.unescape`].
--- @param text string A query string, without its `?`, or a form body
--- @param opts QueryOptions | nil Limits and leniency
--- @return Query | nil The pairs, in order and by name
--- @return Failure | nil Why it was refused
function Url.decode_query(text: string, opts?: Url.QueryOptions): (Url.Query) | (nil, Failure)
  local max_pairs = opts and opts.max_pairs or 1000
  local max_bytes = opts and opts.max_bytes
  local lenient = opts ~= nil and opts.lenient == true
  local check_utf8 = opts == nil or opts.utf8 ~= false
  if max_bytes ~= nil and #text > max_bytes then
    return refuse(("the query is longer than max_bytes (%d)"):format(max_bytes))
  end
  local pairs_: mut {Url.Pair} = {}
  local by_name: mut {string: mut {string}} = {}
  local at = 1
  while at <= #text + 1 do
    local amp = text:find("&", at, true) or #text + 1
    if amp > at then
      if #pairs_ >= max_pairs then
        return refuse(("the query holds more pairs than max_pairs (%d)"):format(max_pairs))
      end
      local piece = text:sub(at, amp - 1)
      local eq = piece:find("=", 1, true)
      local raw_name, raw_value = piece, ""
      if eq ~= nil then
        raw_name, raw_value = piece:sub(1, eq - 1), piece:sub(eq + 1)
      end
      local name, why = decode_piece(raw_name, at, lenient)
      if name == nil then
        return nil, why
      end
      local value, value_why = decode_piece(raw_value, at + (eq or 0), lenient)
      if value == nil then
        return nil, value_why
      end
      if check_utf8 and (not utf8.len(name) or not utf8.len(value)) then
        return refuse(("the name or value of pair %d is not valid UTF-8"):format(#pairs_ + 1))
      end
      pairs_[#pairs_ + 1] = { name = name, value = value }
      local values = by_name[name]
      if values == nil then
        by_name[name] = { value }
      else
        values[#values + 1] = value
      end
    end
    at = amp + 1
  end
  return { pairs = pairs_, by_name = by_name }
end

--- The first value sent for `name` in `query`, or nil when none was.
--- @param query Query A decoded query
--- @param name string The name
--- @return string | nil Its first value
function Url.query_first(query: Url.Query, name: string): string?
  local values = query.by_name[name]
  return values and values[1]
end

--- The last value sent for `name` in `query`, or nil when none was; a
--- scalar field takes this one or [`Url.query_first`] by its own rule.
--- @param query Query A decoded query
--- @param name string The name
--- @return string | nil Its last value
function Url.query_last(query: Url.Query, name: string): string?
  local values = query.by_name[name]
  return values and values[#values]
end

--- Every value sent for `name` in `query`, in order; `{}` when none was.
--- The list is a copy.
--- @param query Query A decoded query
--- @param name string The name
--- @return {string} Its values
function Url.query_all(query: Url.Query, name: string): {string}
  local out: mut {string} = {}
  for i, v in ipairs(query.by_name[name] or {}) do
    out[i] = v
  end
  return out
end

--- `list` written as a query string or urlencoded body, `name=value`
--- joined by `&`, a space as `+` and every byte but the unreserved ones
--- ([`Url.escape`]) percent-escaped, so that [`Url.decode_query`] reads
--- back the same pairs.
--- @param list {Pair} The pairs, in the order to write
--- @return string The encoded text
function Url.encode_query(list: {Url.Pair}): string
  local out: mut {string} = {}
  for i, pair in ipairs(list) do
    local name = Url.escape(pair.name):gsub("%%20", "+")
    local value = Url.escape(pair.value):gsub("%%20", "+")
    out[i] = name .. "=" .. value
  end
  return table.concat(out, "&")
end

--- Why `text` is no URL when it holds a space or control byte, which a
--- URL holds only escaped, naming the first; "" when it holds none.
local function unescaped_byte(text: string): string
  local at = text:find("[\0-\32\127]")
  if at == nil then
    return ""
  end
  local byte = String.byte_at(text, at)
  local what = if byte == 32 then "a space" elseif byte == 0 then "a NUL" else
    ("control byte 0x%02x"):format(byte) end
  return ("url: the URL holds %s at byte %d; escape a path segment or query value with Url.escape"):
    format(what, at)
end

--- Sets `parts`' host, lowercased, and port from an authority past its
--- user info; false and why when it is malformed.
local function read_host(parts: Url.Parts, text: string): (true) | (false, Failure)
  local function bad(why: string): (false, Failure)
    return false, Failure.new("url: " .. why)
  end
  local host, rest: string, string
  if text:sub(1, 1) == "[" then
    local inner, tail = text:match("^%[([^%]]*)%](.*)$")
    if inner == nil or tail == nil then
      return bad("an IPv6 host is missing its closing ']'")
    end
    host, rest = inner, tail
    -- A zone (`%25eth0`, RFC 6874) is not taken: no caller here dials a
    -- link-local address by its interface.
    if Ip.ipv6(host) == nil then
      return bad("the host in brackets is not an IPv6 address")
    end
  else
    local colon = text:find(":", 1, true)
    if colon == nil then
      host, rest = text, ""
    else
      host, rest = text:sub(1, colon - 1), text:sub(colon)
    end
    if rest:find(":", 2, true) then
      return bad("the host holds more than one ':'; an IPv6 address goes in brackets, as http://[::1]/")
    end
    if host == "" then
      return bad("the URL names no host")
    end
    if host:find("[%[%]]") then
      return bad("the host holds a bracket outside an IPv6 address")
    end
    -- RFC 3986's reg-name, less its escapes: a byte outside it, as a
    -- non-ASCII one, or an escape, which a browser decodes, would make
    -- this host differ from the one a browser reaches.
    if host:find("[^%w%-._~!$&'()*+,;=]") then
      return bad("the host holds a byte other than a letter, a digit or one of -._~!$&'()*+,;=; " ..
          "a name not in ASCII goes as its punycode (xn--)")
    end
  end
  parts.host = host:lower()
  if rest == "" or rest == ":" then
    return true
  end
  if rest:sub(1, 1) ~= ":" then
    return bad("an IPv6 host's ']' is followed by something other than ':' and a port")
  end
  local digits = rest:sub(2)
  if digits:find("%D") then
    return bad("the port holds a byte other than a digit")
  end
  local value = (digits:gsub("^0+", ""))
  local port = math.tointeger(tonumber(value)) or 0
  if #value > 5 or port > 65535 then
    return bad("the port is not a number from 0 to 65535")
  end
  parts.port = port
  return true
end

--- The index of the last byte of `text` before its first match of the
--- pattern `stop` at or after `from`; `#text` when there is none.
local function last_before(text: string, stop: string, from: integer): integer
  local found = text:find(stop, from)
  if found == nil then
    return #text
  end
  return found - 1
end

--- A URI reference's five parts (RFC 3986, appendix B): each nil where
--- the reference has none, the path "" where it is empty.
local record Reference
  scheme?: string
  authority?: string
  path: string
  query?: string
  fragment?: string
end

local function split_reference(text: string): Reference
  local rest = text
  local fragment: string? = nil
  local hash = rest:find("#", 1, true)
  if hash ~= nil then
    fragment = rest:sub(hash + 1)
    rest = rest:sub(1, hash - 1)
  end
  local query: string? = nil
  local mark = rest:find("?", 1, true)
  if mark ~= nil then
    query = rest:sub(mark + 1)
    rest = rest:sub(1, mark - 1)
  end
  local scheme = rest:match("^(%a[%w+.%-]*):")
  if scheme ~= nil then rest = rest:sub(#scheme + 2) end
  local authority: string? = nil
  if rest:sub(1, 2) == "//" then
    local slash = rest:find("/", 3, true)
    if slash == nil then
      authority = rest:sub(3)
      rest = ""
    else
      authority = rest:sub(3, slash - 1)
      rest = rest:sub(slash)
    end
  end
  return { scheme = scheme, authority = authority, path = rest, query = query, fragment = fragment }
end

--- `path` with its `.` and `..` segments taken out (RFC 3986, 5.2.4):
--- a `..` removes the segment before it, and never climbs past the root.
--- One forward scan: each step moves a position, never copies the rest of
--- the path, so a path of n dot segments costs O(n), not O(n^2).
local function remove_dot_segments(path: string): string
  local n = #path
  local i = 1
  local out: mut {string} = {}
  while i <= n do
    local rest = n - i + 1
    if path:sub(i, i + 2) == "../" then
      i = i + 3
    elseif path:sub(i, i + 1) == "./" then
      i = i + 2
    elseif path:sub(i, i + 2) == "/./" then
      i = i + 2
    elseif rest == 2 and path:sub(i) == "/." then
      out[#out + 1] = "/"
      i = n + 1
    elseif path:sub(i, i + 3) == "/../" then
      out[#out] = nil
      i = i + 3
    elseif rest == 3 and path:sub(i) == "/.." then
      out[#out] = nil
      out[#out + 1] = "/"
      i = n + 1
    elseif rest <= 2 and (path:sub(i) == "." or path:sub(i) == "..") then
      i = n + 1
    else
      local _, last = path:find("^/?[^/]*", i)
      local stop = last or n
      out[#out + 1] = path:sub(i, stop)
      i = stop + 1
    end
  end
  return table.concat(out)
end

--- `ref` resolved against `base`, as RFC 3986 (section 5.2) says: a
--- reference with a scheme stands alone; one with an authority (`//h`)
--- keeps the base's scheme; an absolute path replaces the base's path;
--- and a relative path replaces the base's last segment, its `.` and
--- `..` segments then taken out. Neither need be an absolute URL: a base
--- that is a path alone (`/xl/workbook.xml`) resolves paths, as a
--- package format resolves a part's relationships. Such a base starts
--- with `/`: one that does not resolves as the RFC says, so `..` past its
--- first segment resolves to a path from the root (`/b.xml`), and a path
--- whose first segment holds a `:` reads back as a scheme. Nothing is
--- escaped or unescaped, and nothing is refused.
---
---     Url.resolve("https://a.example/b/c", "../d?x") -- https://a.example/d?x
---     Url.resolve("/xl/workbook.xml", "worksheets/sheet1.xml") -- /xl/worksheets/sheet1.xml
function Url.resolve(base: string, ref: string): string
  local b = split_reference(base)
  local r = split_reference(ref)
  local scheme, authority, path, query: string?, string?, string, string? = nil, nil, "", nil
  if r.scheme ~= nil then
    scheme, authority, path, query = r.scheme, r.authority, remove_dot_segments(r.path), r.query
  elseif r.authority ~= nil then
    scheme, authority, path, query = b.scheme, r.authority, remove_dot_segments(r.path), r.query
  elseif r.path == "" then
    scheme, authority, path = b.scheme, b.authority, b.path
    query = if r.query ~= nil then r.query else b.query end
  elseif r.path:sub(1, 1) == "/" then
    scheme, authority, path, query = b.scheme, b.authority, remove_dot_segments(r.path), r.query
  else
    local merged: string
    if b.authority ~= nil and b.path == "" then
      merged = "/" .. r.path
    else
      merged = (b.path:match("^(.*/)") or "") .. r.path
    end
    scheme, authority, path, query = b.scheme, b.authority, remove_dot_segments(merged), r.query
  end
  local out: mut {string} = {}
  if scheme ~= nil then out[#out + 1] = scheme .. ":" end
  if authority ~= nil then out[#out + 1] = "//" .. authority end
  out[#out + 1] = path
  if query ~= nil then out[#out + 1] = "?" .. query end
  if r.fragment ~= nil then out[#out + 1] = "#" .. r.fragment end
  return table.concat(out)
end

--- The origin `scheme://host[:port]` of a URL's parts: an IPv6 host
--- (one holding ":") goes in brackets, and a port is written when given.
--- What [`Url.parse`] reads, this writes back; it checks nothing it is given.
---
---     assert(Url.origin("https", "::1", 8443) == "https://[::1]:8443")
---     local parts = assert(Url.parse("http://Example.com/a"))
---     assert(Url.origin(parts.scheme, parts.host, parts.port) == "http://example.com")
--- @param scheme string The scheme, "https"
--- @param host string The host: a name, an IPv4 address, or an IPv6 address with or without its brackets
--- @param port integer | nil The port, or nil for none
--- @return string The origin
function Url.origin(scheme: string, host: string, port?: integer): string
  if host:find(":", 1, true) ~= nil and host:sub(1, 1) ~= "[" then host = "[" .. host .. "]" end
  return scheme .. "://" .. host .. (if port ~= nil then ":" .. tostring(port) else "" end)
end

--- Whether `parts` name a URL whose bytes no one between may read or
--- change: https, or http to this machine. This machine is a loopback
--- address in any numeric spelling (127/8, `::1`, `0:0:0:0:0:0:0:1`,
--- `::ffff:127.0.0.1`). Where `browser`, it is also `localhost` and a
--- name under `.localhost`, as a browser counts them (it never asks DNS
--- for them): for a URL a browser goes to, a redirect or an origin. A
--- URL this program fetches itself leaves `browser` off, as a name could
--- be resolved anywhere. The one rule of login, OAuth and passkey code.
---
---     assert(Url.secure(assert(Url.parse("http://127.0.0.1:8080/cb"))))
---     assert(not Url.secure(assert(Url.parse("http://localhost/cb"))))
---     assert(Url.secure(assert(Url.parse("http://localhost/cb")), true))
--- @param parts Parts The URL's parts, from [`Url.parse`]
--- @param browser boolean | nil Whether `localhost` counts
--- @return boolean Whether it is https or http to this machine
function Url.secure(parts: Url.Parts, browser?: boolean): boolean
  if parts.scheme == "https" then return true end
  if parts.scheme ~= "http" then return false end
  return Url.loopback(parts.host, browser)
end

--- Whether `host` names this machine, by [`Url.secure`]'s rule: a
--- loopback address in any numeric spelling, with or without the
--- brackets of a URL or a Host header (`[::1]`), and where `browser`,
--- `localhost` and a name under `.localhost`. The one loopback rule of
--- URLs and of Host-header checks.
---
---     assert(Url.loopback("127.0.0.2") and Url.loopback("[::ffff:127.0.0.1]"))
---     assert(not Url.loopback("localhost") and Url.loopback("localhost", true))
--- @param host string A host: a name, an address, or an IPv6 address in brackets
--- @param browser boolean | nil Whether `localhost` counts
--- @return boolean Whether it names this machine
function Url.loopback(host: string, browser?: boolean): boolean
  -- Brackets hold only an IPv6 address (`[127.0.0.1]` is no host).
  local inner = host:match("^%[(.*:.*)%]$")
  if Ip.loopback(inner or host) then return true end
  if browser ~= true or host:find("[%[%]:]") ~= nil then return false end
  local name = (host:lower():gsub("%.$", ""))
  return name == "localhost" or name:sub(-10) == ".localhost"
end

--- An absolute URL, `scheme://[userinfo@]host[:port][/path][?query][#fragment]`,
--- read into its [`Parts`]: the scheme and host lowercased, an IPv6
--- host taken out of its brackets, the port a number from 0 to 65535,
--- and the user info, path, query and fragment as written, still
--- escaped ([`Url.segments`] reads a path, [`Url.unescape`] a piece).
--- Returns `nil` and why for anything else: a relative reference, a URL
--- without `//` (`mailto:`), one that names no host (`file:///`), more
--- than one `@`, a `\` in the authority (which a browser reads as `/`),
--- a host byte outside RFC 3986's reg-name or an escape in the host (a
--- name not in ASCII goes as its punycode), a malformed port or IPv6 host (one with a zone, as
--- `[fe80::1%25eth0]`, included), or a space or control byte anywhere,
--- which a URL holds only escaped ([`Url.escape`]).
--- @param text string The URL
--- @return Parts | nil Its parts
--- @return Failure | nil Why it was refused
function Url.parse(text: string): (Url.Parts) | (nil, Failure)
  local unescaped = unescaped_byte(text)
  if unescaped ~= "" then
    return nil, Failure.new(unescaped)
  end
  local _, scheme_end, scheme = text:find("^(%a[%w+.-]*)://")
  if scheme == nil or scheme_end == nil then
    return refuse("the URL does not start with a scheme and '://', as https://example.com/ does")
  end
  local authority_end = last_before(text, "[/?#]", scheme_end + 1)
  local authority = text:sub(scheme_end + 1, authority_end)
  local path_end = last_before(text, "[?#]", authority_end + 1)
  local path = text:sub(authority_end + 1, path_end)
  local parts: Url.Parts = { scheme = scheme:lower(), host = "", path = path }
  -- A browser reads `\` in an http(s) authority as `/`, so it would end
  -- the authority where this does not.
  if authority:find("\\", 1, true) then
    return refuse("the authority holds a '\\', which a browser reads as '/'; escape it with Url.escape")
  end
  local hostport = authority
  local at = authority:find("@", 1, true)
  if at ~= nil then
    if authority:find("@", at + 1, true) then
      return refuse("the authority holds more than one '@'; escape the user info with Url.escape")
    end
    parts.userinfo, hostport = authority:sub(1, at - 1), authority:sub(at + 1)
  end
  local ok, why = read_host(parts, hostport)
  if not ok then
    return nil, why
  end
  local rest = text:sub(path_end + 1)
  local hash = rest:find("#", 1, true)
  if hash ~= nil then
    parts.fragment, rest = rest:sub(hash + 1), rest:sub(1, hash - 1)
  end
  if rest ~= "" then
    parts.query = rest:sub(2)
  end
  return parts
end

return Url
