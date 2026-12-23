--- What the sandbox relay reads from the program it confines, and how it
--- replies: an HTTP CONNECT request head, a SOCKS5 greeting, sub-negotiation
--- and request, and the server name in a TLS ClientHello. The program is
--- untrusted, so each reader is a pure function of the bytes it is given: it
--- never raises, reads nothing past a length field it has checked, and refuses
--- by naming why. It opens no socket and resolves nothing.
---
--- A reader is an object fed the bytes as they arrive (`reader:feed(chunk)`).
--- Its `feed` returns `more` until the bytes decide it, then `done` with `consumed`,
--- the count of bytes of everything fed so far that the request took (what
--- follows is the tunnel's, not the request's), or a refusal. The result is
--- final: a later feed returns it again. A prefix is refused only when every
--- longer input is refused for the same reason, and `feed` returns the same
--- for an input wherever its feeds split (internal/cosmic/relay_wire_fuzz_test.tl).
--- Total work is linear in the bytes fed: the HTTP and TLS readers keep an offset
--- and the unfinished line or record, never reading a byte twice; a SOCKS message is
--- at most 513 bytes, so its reader re-reads what it holds, which is bounded by that
--- and not by what the program sends.
---
--- A host the readers return is one of three kinds: a DNS name (labels of
--- letters, digits and inner hyphens, 63 bytes at most, 253 in all,
--- lower-cased, a trailing dot removed, and no final label that inet_aton
--- would read as a number), a dotted IPv4 address (decimal octets, no leading
--- zeros), or an IPv6 address in RFC 5952's form without brackets. The
--- readers only parse and canonicalise: whether an address may be connected
--- to is the address classifier's (cosmic.relay.address), and the relay
--- passes it every address host, mapped (`::ffff:`), NAT64, `0.0.0.0` and
--- `::` forms included. Nothing is resolved here.
---
--- The name rules refuse what some programs write. An underscore in a label
--- (which some internal DNS names hold) is refused, as are a final label of
--- digits and an IP literal in a TLS server_name (RFC 6066 forbids one, and a
--- client that connects to an address sends none). A grant names such a host
--- by its address instead.
---
--- A TLS reader judges only the first ClientHello of a connection. A second
--- one, after a HelloRetryRequest, is [`relay_wire.hello_watch`]'s to judge:
--- it must name what the first did. One in a renegotiation is encrypted, and
--- passes unread. A hello that carries an
--- Encrypted Client Hello or an encrypted-SNI extension names only a public
--- name in its server_name, so its reader returns `encrypted_sni` and no name.
--- Clients that send ECH as GREASE (Chrome and other BoringSSL-based clients
--- do, to a server that offers none) are indistinguishable from real ones, so
--- the relay's policy for that status decides whether they connect.
--- @computes

local String = require("cosmic.string")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Grant = require("cosmic.relay.grant")
local Ip = require("internal.cosmic.ip")

local record relay_wire
  --- What a reader has decided so far.
  enum Status
    "more"
    "done"
    "refused"
  end

  --- What a host is.
  enum Kind
    "name"
    "ipv4"
    "ipv6"
  end

  --- A CONNECT request head: `CONNECT host:port HTTP/1.1` and its headers.
  record Connect
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of everything fed that the head took, through its empty line,
    --- when `done`.
    consumed: integer
    --- When `refused`, why, worded to be shown to the program.
    reason?: string
    --- When `refused`, the status line's code to reply with.
    http_status?: integer
    --- When `done`, the host, in the form the module's header describes.
    host?: string
    --- When `done`, what the host is.
    kind?: Kind
    --- When `done`, the port.
    port?: integer
    --- When `done`, the value of the `Proxy-Authorization` header, or nil
    --- when there is none.
    authorization?: string
    --- When `done` for a plain HTTP request to an absolute http:// URL (as a
    --- proxy client sends one, `GET http://host:port/path HTTP/1.1`), the head
    --- to send the origin in its place: the path alone on the request line, a
    --- Host header naming the URL's host, the client's other headers but the
    --- proxy's and hop-by-hop ones, and `Connection: close`, so the one
    --- connection carries one exchange. nil for a CONNECT.
    forward?: string
  end

  --- Reads a CONNECT head from the bytes fed to it.
  interface ConnectReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(ConnectReader, chunk: string): Connect
  end

  --- Passes on what an origin sends back for a plain request, its final response
  --- head told to close the connection ([`relay_wire.response_closer`]).
  record ResponseCloser
    --- The bytes to send the program for the next bytes the origin sent:
    --- held back until a head is whole, then the head rewritten and what
    --- follows as it came. nil and a Failure for a reply that is no HTTP response.
    feed: function(ResponseCloser, chunk: string): (string) | (nil, Failure)
  end

  --- The SOCKS5 method selection, replied to with [`socks_method_reply`].
  record SocksGreeting
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of the greeting, when `done`.
    consumed: integer
    --- When `refused`, why.
    reason?: string
    --- When `done`, the method to select: 0 (no authentication) or 2
    --- (username and password). When `refused` because none offered is
    --- acceptable, 255, which [`socks_method_reply`] sends; when refused for
    --- another version, nil, and the caller closes without replying.
    method?: integer
  end

  --- Reads a SOCKS5 greeting from the bytes fed to it.
  interface SocksGreetingReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(SocksGreetingReader, chunk: string): SocksGreeting
  end

  --- A SOCKS5 username and password (RFC 1929), replied to with
  --- [`socks_auth_reply`].
  record SocksAuth
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of everything fed that the message took, when `done`.
    consumed: integer
    --- When `refused`, why.
    reason?: string
    --- The username, when `done`.
    username?: string
    --- The password, when `done`.
    password?: string
  end

  --- Reads a username and password from the bytes fed to it.
  interface SocksAuthReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(SocksAuthReader, chunk: string): SocksAuth
  end

  --- The replies a SOCKS5 server may send to a request.
  enum SocksReply
    "succeeded"
    "failure"
    "not_allowed"
    "network_unreachable"
    "host_unreachable"
    "refused"
    "ttl_expired"
    "command_not_supported"
    "address_type_not_supported"
  end

  --- A SOCKS5 CONNECT request.
  record SocksRequest
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of everything fed that the message took, when `done`.
    consumed: integer
    --- When `refused`, why, and the reply to send.
    reason?: string
    --- The reply to send.
    reply?: SocksReply
    --- When `done`, the host.
    host?: string
    --- When `done`, what the host is.
    kind?: Kind
    --- When `done`, the port.
    port?: integer
  end

  --- Reads a SOCKS5 request from the bytes fed to it.
  interface SocksRequestReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(SocksRequestReader, chunk: string): SocksRequest
  end

  --- The SOCKS5 server's choice of a method, the reply to a client's
  --- greeting.
  record SocksMethodAnswer
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of the reply, when `done`.
    consumed: integer
    --- When `refused`, why.
    reason?: string
    --- When `done`, the method chosen: 0, or 2 when the reader was made for
    --- a password, the one [`socks_client_greeting`] offers. When `refused`
    --- because the server accepts none of those offered, 255; nil for a
    --- refusal of another kind.
    method?: integer
  end

  --- Reads a SOCKS5 server's method choice from the bytes fed to it.
  interface SocksMethodReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(SocksMethodReader, chunk: string): SocksMethodAnswer
  end

  --- The SOCKS5 server's verdict on a username and password (RFC 1929),
  --- the reply to [`socks_client_auth`].
  record SocksAuthAnswer
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of the reply, when `done`.
    consumed: integer
    --- When `refused`, why.
    reason?: string
    --- When `done`, whether the server accepted the credentials; the
    --- connection is closed by the server where it did not.
    accepted?: boolean
  end

  --- Reads a SOCKS5 server's verdict on a username and password from the
  --- bytes fed to it.
  interface SocksAuthStatusReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(SocksAuthStatusReader, chunk: string): SocksAuthAnswer
  end

  --- A SOCKS5 server's reply to a CONNECT request.
  record SocksAnswer
    --- How far the bytes have decided it.
    status: Status
    --- Bytes of the reply, when `done`: what follows is the tunnel's.
    consumed: integer
    --- When `refused`, why.
    reason?: string
    --- When `done`, the reply code: 0 for success, any other a refusal,
    --- whether or not [`SocksReply`] names it.
    code?: integer
    --- When `done`, the [`SocksReply`] that `code` is, or nil for a code
    --- the protocol does not define.
    reply?: SocksReply
  end

  --- Reads a SOCKS5 server's reply to a request from the bytes fed to it.
  interface SocksAnswerReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(SocksAnswerReader, chunk: string): SocksAnswer
  end

  --- What a ClientHello says of its server name.
  enum SniStatus
    "more"
    "name"
    "no_sni"
    "encrypted_sni"
    "not_tls"
    "malformed"
  end

  --- The server name of a TLS ClientHello.
  record Hello
    --- `name`: the hello names a server, in `name`. `no_sni`: a well-formed
    --- hello with no server_name extension, or an SSLv2-format hello (its
    --- first three bytes judge it, and `consumed` is 3). `encrypted_sni`: it carries an
    --- Encrypted Client Hello (extension 0xfe0d) or an encrypted-SNI draft
    --- (0xffce, 0xff02, 0xff03), so any server_name it holds is only the
    --- public name and is not given. `not_tls`: the bytes do not begin with
    --- a ClientHello, so the relay's policy for other protocols applies, and
    --- [`hello_watch`] reads on.
    --- `malformed`, which [`hello_watch`] may judge again: a TLS record or hello that breaks its own lengths, bytes
    --- after the hello in its last record, or a name that breaks the rules
    --- above.
    status: SniStatus
    --- Bytes of everything fed that the records the hello ends in took,
    --- when `name`, `no_sni` or `encrypted_sni`.
    consumed: integer
    --- When `name`, the server name.
    name?: string
    --- When `encrypted_sni`, `not_tls` or `malformed`, why; for `no_sni`,
    --- an SSLv2-format hello says so here.
    reason?: string
  end

  --- Reads a ClientHello from the bytes fed to it.
  interface HelloReader
    --- Feeds the next bytes and returns what all fed so far say.
    feed: function(HelloReader, chunk: string): Hello
    --- What the bytes fed say once no more will come, never `more`: a
    --- hello that had begun, first in its record and its message type read,
    --- is `malformed`; anything shorter, or no hello, is `not_tls`.
    ended: function(HelloReader): Hello
  end

  --- Watches the bytes of a connection for a ClientHello behind records
  --- that a server skips, or after the first hello ([`hello_watch`]).
  record HelloWatch
    --- Feeds the next bytes: why they are refused once they show a hello,
    --- then and for each later feed, else nil.
    feed: function(HelloWatch, chunk: string): string?
    --- Whether no later byte can show a hello: feeding it more is no use.
    over: function(HelloWatch): boolean
  end
end

--- The most bytes of one line, and of a whole head, a CONNECT request may
--- hold, and the most headers.
local MAX_LINE <const> = 8192
local MAX_HEAD <const> = 16384
local MAX_HEADERS <const> = 100

--- The most bytes a ClientHello message may hold, and the most records it
--- may be split across.
local MAX_HELLO <const> = 16384
local MAX_RECORDS <const> = 64

--- A byte no line holds, or one that ends a line: NUL, the other C0
--- controls but tab, and DEL.
local SPECIAL <const> = "[\0-\8\10-\31\127]"

--- The most bytes of a reason phrase a refusal's status line carries.
local MAX_PHRASE <const> = 200

--- `text` in ASCII lower case; the relay's modules share it.
function relay_wire.lower(text: string): string
  return (text:gsub("%u", string.lower))
end

local lower <const> = relay_wire.lower

--- The sixteen bytes of `text`, an IPv6 address without brackets or a zone,
--- or nil and a Failure.
local function ipv6_bytes(text: string): ({integer}) | (nil, Failure)
  local bytes = Ip.ipv6(text)
  if bytes == nil then
    if text:find("[^%x:%.]") ~= nil or text:find(":", 1, true) == nil then
      return nil, Failure.new("not an IPv6 address (a zone, or a character an address does not hold)")
    end
    return nil, Failure.new("not an IPv6 address")
  end
  return bytes
end

--- `text`, an IPv6 address without brackets or a zone, in RFC 5952's
--- form, or nil and a Failure.
local function ipv6(text: string): (string) | (nil, Failure)
  local bytes, bad = ipv6_bytes(text)
  if bytes == nil then
    return nil, bad
  end
  return Ip.ipv6_text(bytes)
end

--- A `host:port` authority taken apart.
local record Authority
  mut host: string
  mut kind: relay_wire.Kind
  mut port: integer
end

--- `text` as a `host:port` authority, or nil and a Failure.
local function authority(text: string): (Authority) | (nil, Failure)
  if text:find("@", 1, true) then
    return nil, Failure.new("userinfo is not allowed in a CONNECT target")
  end
  local out: Authority = { host = "", kind = "name", port = 0 }
  local rest: string
  if text:sub(1, 1) == "[" then
    local close = text:find("]", 1, true)
    if close == nil then
      return nil, Failure.new("unclosed [ in the CONNECT target")
    end
    local canonical, why = ipv6(text:sub(2, close - 1))
    if canonical == nil then
      return nil, why
    end
    out.host, out.kind, rest = canonical, "ipv6", text:sub(close + 1)
    if rest:sub(1, 1) ~= ":" then
      return nil, Failure.new("CONNECT target has no port after the ]")
    end
    rest = rest:sub(2)
  else
    local colon = text:find(":", 1, true)
    if colon == nil then
      return nil, Failure.new("CONNECT target has no port (host:port)")
    end
    if text:find(":", colon + 1, true) then
      return nil, Failure.new("an IPv6 address needs brackets in a CONNECT target")
    end
    local host = text:sub(1, colon - 1)
    if Ip.ipv4(host) ~= nil then
      out.host, out.kind = host, "ipv4"
    else
      local name, why = Grant.name(host)
      if name == nil then return nil, why end
      out.host, out.kind = name, "name"
    end
    rest = text:sub(colon + 1)
  end
  local port, why = Grant.port(rest)
  if port == nil then
    return nil, why
  end
  out.port = port
  return out
end

--- A reader's refusal of a CONNECT head.
local function refused(why: string, http_status: integer): relay_wire.Connect
  return { status = "refused", consumed = 0, reason = why, http_status = http_status }
end

--- The headers of a plain request that are the client's to the proxy, not
--- to the origin, by lower-case name: the relay writes its own Host and
--- Connection.
local HOP_BY_HOP <const>: {string: boolean} = {
  ["host"] = true, ["connection"] = true, ["proxy-connection"] = true, ["keep-alive"] = true,
  ["proxy-authorization"] = true, ["te"] = true, ["trailer"] = true, ["upgrade"] = true,
}

--- Reads the CONNECT request head from the bytes fed to it.
---
--- It is exactly `CONNECT host:port HTTP/1.1` (or `HTTP/1.0`) with CRLF
--- line endings, then header lines up to an empty line. Or it is a plain
--- HTTP request to an absolute http:// URL, which a proxy client sends for
--- http (`GET http://host:port/path HTTP/1.1`, port 80 where none is
--- written), read to the head to send the origin in its place
--- ([`relay_wire.Connect.forward`]); any other request line is refused. At
--- most 8192 bytes to a line, 16384 to the head and 100 headers; a bare LF or
--- CR, NUL or other control byte, and an obsolete line fold are refused.
--- `Proxy-Authorization` is kept; of a CONNECT, no other header is read.
function relay_wire.connect_reader(): relay_wire.ConnectReader
  --- Bytes fed before the chunk in hand (`seen`), the position of the
  --- first byte of the line being read, and what the head has said so
  --- far.
  local record Reading
    mut final?: relay_wire.Connect
    mut seen: integer
    mut line_start: integer
    mut pieces: mut {string}
    mut after_cr: boolean
    mut first: boolean
    mut count: integer
    mut authorization?: string
    mut host?: string
    mut kind?: relay_wire.Kind
    mut port?: integer
    --- Of a plain request: its request line as the origin is sent it, and
    --- the header lines passed on.
    mut forward_line?: string
    mut passed: mut {string}
  end
  local st: Reading = { passed = {}, seen = 0, line_start = 1, pieces = {}, after_cr = false, first = true, count = 0 }

  local function finish(answer: relay_wire.Connect): relay_wire.Connect
    st.final = answer
    st.pieces = {}
    return answer
  end

  local function head_refusal(): relay_wire.Connect
    return finish(refused(("request head longer than %s"):format(String.counted(MAX_HEAD, "byte")), 431))
  end

  local function line_refusal(): relay_wire.Connect
    return finish(refused(("%s longer than %s"):format(if st.first then "request line" else "header line" end,
      String.counted(MAX_LINE, "byte")), if st.first then 414 else 431 end))
  end

  --- What the request line `content` of a request that is not a CONNECT
  --- decides: a refusal, or nil once it has read an absolute http:// URL.
  local function plain_line(content: string): relay_wire.Connect?
    local method, uri, version = content:match("^([^ ]+) ([^ ]+) ([^ ]+)$")
    if method == nil or uri == nil or version == nil or not Fields.token(method) or
        lower(uri:sub(1, 7)) ~= "http://" then
      return finish(refused("plain HTTP is relayed only as a request to an absolute http:// URL " ..
          "(GET http://host:port/path HTTP/1.1, as a proxy client sends one); for anything else, CONNECT host:port", 405))
    end
    if version ~= "HTTP/1.1" and version ~= "HTTP/1.0" then
      return finish(refused("unsupported HTTP version " .. version .. " (HTTP/1.1 or HTTP/1.0)", 505))
    end
    local after = uri:sub(8)
    local cut = after:find("[/?#]")
    local written = if cut ~= nil then after:sub(1, cut - 1) else after end
    local path = if cut ~= nil then after:sub(cut) else "/" end
    if path:find("#", 1, true) then
      return finish(refused("a fragment (#) in the request's URL", 400))
    end
    if path:sub(1, 1) == "?" then path = "/" .. path end
    -- A URL may leave its port out: http's is 80.
    local has_port = if written:sub(1, 1) == "[" then written:find("]:", 1, true) ~= nil else
      written:find(":", 1, true) ~= nil end
    local found, trouble = authority(if has_port then written else written .. ":80" end)
    if found == nil then
      return finish(refused(tostring(trouble), 400))
    end
    st.host, st.kind, st.port = found.host, found.kind, found.port
    st.forward_line = method .. " " .. path .. " " .. version
    return nil
  end

  --- What a whole line, ending at position `at`, decides: a result, or
  --- nil to go on.
  local function line(content: string, at: integer): relay_wire.Connect?
    if st.first then
      st.first = false
      local method = content:match("^[^ \t]*")
      if method ~= "CONNECT" then
        return plain_line(content)
      end
      local target, version = content:match("^CONNECT ([^ ]*) ([^ ]*)$")
      if target == nil or version == nil then
        return finish(refused("malformed request line (expected CONNECT host:port HTTP/1.1)", 400))
      end
      if version ~= "HTTP/1.1" and version ~= "HTTP/1.0" then
        return finish(refused("unsupported HTTP version " .. version .. " (HTTP/1.1 or HTTP/1.0)", 505))
      end
      local found, trouble = authority(target)
      if found == nil then
        return finish(refused(tostring(trouble), 400))
      end
      st.host, st.kind, st.port = found.host, found.kind, found.port
      return nil
    end
    if content == "" then
      local forward: string? = nil
      local forward_line = st.forward_line
      if forward_line ~= nil then
        local host, port = assert(st.host), assert(st.port)
        local named = if st.kind == "ipv6" then "[" .. host .. "]" else host end
        local lines: mut {string} = { forward_line, "Host: " .. named .. (if port ~= 80 then ":" .. tostring(port) else "" end) }
        for _, kept in ipairs(st.passed) do
          lines[#lines + 1] = kept
        end
        lines[#lines + 1] = "Connection: close"
        forward = table.concat(lines, "\r\n") .. "\r\n\r\n"
      end
      return finish({ status = "done", consumed = at, host = st.host, kind = st.kind, port = st.port,
        authorization = st.authorization, forward = forward })
    end
    if content:find("^[ \t]") then
      return finish(refused("an obsolete header line fold (a line starting with whitespace)", 400))
    end
    st.count = st.count + 1
    if st.count > MAX_HEADERS then
      return finish(refused(("more than %s"):format(String.counted(MAX_HEADERS, "header")), 431))
    end
    local name, value = content:match("^([^:]*):(.*)$")
    if name == nil or value == nil then
      return finish(refused("a header line without a colon", 400))
    end
    if not Fields.token(name) then
      return finish(refused("a header name that is not a token", 400))
    end
    local named = lower(name)
    if named == "proxy-authorization" then
      if st.authorization ~= nil then
        return finish(refused("a repeated Proxy-Authorization header", 400))
      end
      st.authorization = Fields.trim(value)
    elseif st.forward_line ~= nil and HOP_BY_HOP[named] == nil then
      st.passed[#st.passed + 1] = content
    end
    return nil
  end

  return { -- checked: literal_shape
    feed = function(_: relay_wire.ConnectReader, chunk: string): relay_wire.Connect
      local final = st.final
      if final ~= nil then
        return final
      end
      local size = #chunk
      local i = 1
      while i <= size do
        -- Each byte is judged by its position alone, so that where the
        -- feeds split decides nothing: past the head's cap, then a line's
        -- end after a CR, then the byte itself.
        if st.seen + i > MAX_HEAD then
          return head_refusal()
        end
        if st.after_cr then
          if chunk:byte(i) ~= 10 then
            return finish(refused("a carriage return outside a CRLF line ending", 400))
          end
          st.after_cr = false
          local content = table.concat(st.pieces)
          st.pieces = {}
          st.line_start = st.seen + i + 1
          local answer = line(content, st.seen + i)
          if answer ~= nil then
            return answer
          end
          i = i + 1
        else
          local special = chunk:find(SPECIAL, i)
          local last = (special or (size + 1)) - 1
          if last >= i then
            local excess_at = st.line_start + MAX_LINE
            local line_hit = st.seen + last >= excess_at
            local head_hit = st.seen + last > MAX_HEAD
            if head_hit and (not line_hit or MAX_HEAD + 1 <= excess_at) then
              return head_refusal()
            end
            if line_hit then
              return line_refusal()
            end
            local piece = chunk:sub(i, last)
            st.pieces[#st.pieces + 1] = piece
            i = last + 1
          end
          if special ~= nil then
            -- A control byte is a byte of the head too: past the cap it is the
            -- cap's refusal whatever feed it arrives in, as the top of the
            -- loop gives it when it starts a feed.
            if st.seen + special > MAX_HEAD then
              return head_refusal()
            end
            local byte = String.byte_at(chunk, special)
            if byte == 13 then
              st.after_cr = true
            elseif byte == 10 then
              return finish(refused("a bare LF line ending (lines end in CRLF)", 400))
            else
              return finish(refused(("control byte 0x%02x in the request head"):format(byte), 400))
            end
            i = special + 1
          end
        end
      end
      st.seen = st.seen + size
      return { status = "more", consumed = 0 }
    end,
  }
end

--- A decimal port from 1 to 65535 with no leading zero, or nil; the relay's
--- modules share it.
function relay_wire.number_of(text: string): integer?
  if not text:find("^[1-9]%d*$") or #text > 5 then return nil end
  local port = math.tointeger(tonumber(text))
  if port == nil or port < 1 or port > 65535 then return nil end
  return port
end

--- What a plain request's origin sends back, passed on with its final response
--- head saying `Connection: close`: the origin's own Connection, Keep-Alive
--- and Proxy-Connection lines are dropped. So a client that pools proxy
--- connections never sends a later request, for another target, down the
--- connection the relay opened to this one. Interim (1xx) heads, but 101, go
--- as they came. A head longer than 16384 bytes, or one that is not
--- `HTTP/1.x NNN`, is refused; past the final head, bytes pass untouched.
function relay_wire.response_closer(): relay_wire.ResponseCloser
  local held = ""
  local done = false
  local failed: Failure? = nil
  return {
    feed = function(_: relay_wire.ResponseCloser, chunk: string): (string) | (nil, Failure)
      local why = failed
      if why ~= nil then return nil, why end
      if done then return chunk end
      -- The search starts 3 bytes back, where an end split across feeds may begin.
      local from = math.max(1, #held - 2)
      held = held .. chunk
      local out: mut {string} = {}
      while true do
        local ends = held:find("\r\n\r\n", from, true)
        if ends == nil then
          if #held > MAX_HEAD then
            failed = Failure.new(("the origin's response head is longer than %s"):format(String.counted(MAX_HEAD, "byte")))
            return nil, assert(failed)
          end
          return table.concat(out)
        end
        local head, rest = held:sub(1, ends + 3), held:sub(ends + 4)
        if ends + 3 > MAX_HEAD then
          failed = Failure.new(("the origin's response head is longer than %s"):format(String.counted(MAX_HEAD, "byte")))
          return nil, assert(failed)
        end
        local status = head:match("^HTTP/1%.[01] (%d%d%d)")
        if status == nil then
          failed = Failure.new("the origin's answer is not an HTTP/1 response")
          return nil, assert(failed)
        end
        if status:sub(1, 1) == "1" and status ~= "101" then
          out[#out + 1] = head
          held, from = rest, 1
        else
          local lines: mut {string} = {}
          for line in head:sub(1, -5):gmatch("[^\r\n]+") do
            local name = line:match("^([^:]*):")
            local named = if name ~= nil then lower(name) else "" end
            if named ~= "connection" and named ~= "keep-alive" and named ~= "proxy-connection" then
              lines[#lines + 1] = line
            end
          end
          lines[#lines + 1] = "Connection: close"
          out[#out + 1] = table.concat(lines, "\r\n") .. "\r\n\r\n" .. rest
          held, done = "", true
          return table.concat(out)
        end
      end
    end,
  }
end

--- The reply to a CONNECT that was granted and connected.
function relay_wire.connect_ok(): string
  return "HTTP/1.1 200 Connection established\r\n\r\n"
end

--- The reply to a CONNECT that was refused or failed: a status from 400
--- through 599, and `why` as the reason phrase, which the program's error
--- shows (`403 not granted: --connect api.github.com:443`). The phrase is
--- cut to visible ASCII, `?` for any other byte, and to 200 bytes. A 405
--- names the method allowed, and a 407 asks for Basic credentials of
--- `realm` ("proxy" where nil), which holds no quote. Raises on a
--- status outside 400 through 599.
function relay_wire.connect_refusal(status: integer, why: string, realm?: string): string
  if status < 400 or status > 599 then
    error("connect_refusal: status must be from 400 to 599", 2)
  end
  local phrase = why:gsub("[^\32-\126]", "?"):sub(1, MAX_PHRASE):match("^ *(.-) *$")
  if phrase == "" then
    phrase = "Refused"
  end
  local extra = ""
  if status == 405 then
    extra = "Allow: CONNECT\r\n"
  elseif status == 407 then
    extra = ("Proxy-Authenticate: Basic realm=\"%s\"\r\n"):format(realm or "proxy")
  end
  return ("HTTP/1.1 %d %s\r\n%sConnection: close\r\nContent-Length: 0\r\n\r\n"):format(status, phrase, extra)
end

--- The SOCKS5 greeting at the start of `buf`, whole.
local function read_greeting(buf: string, secret: string?): relay_wire.SocksGreeting
  if #buf < 1 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(1) ~= 5 then
    return { status = "refused", consumed = 0,
      reason = ("SOCKS version %d is not supported (only 5)"):format(String.byte_at(buf, 1)) }
  end
  if #buf < 2 then
    return { status = "more", consumed = 0 }
  end
  local count = String.byte_at(buf, 2)
  local want = if secret ~= nil then 2 else 0 end
  if count == 0 then
    return { status = "refused", consumed = 0, method = 255, reason = "no authentication method offered" }
  end
  if #buf < 2 + count then
    return { status = "more", consumed = 0 }
  end
  for i = 3, 2 + count do
    if buf:byte(i) == want then
      return { status = "done", consumed = 2 + count, method = want }
    end
  end
  return { status = "refused", consumed = 0, method = 255,
    reason = if secret ~= nil then secret .. " needs username/password authentication (method 0x02)" else
      "no-authentication (method 0x00) was not offered" end }
end

--- The reply to a greeting: the method chosen, or 255.
function relay_wire.socks_method_reply(method: integer): string
  if math.type(method) ~= "integer" or method < 0 or method > 255 then
    error("socks_method_reply: method must be an integer from 0 to 255", 2)
  end
  return "\5" .. string.char(method)
end

--- The RFC 1929 username and password at the start of `buf`, whole: both
--- from 1 to 255 bytes.
local function read_auth(buf: string): relay_wire.SocksAuth
  if #buf < 1 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(1) ~= 1 then
    return { status = "refused", consumed = 0,
      reason = ("username/password version %d is not supported (only 1)"):format(String.byte_at(buf, 1)) }
  end
  if #buf < 2 then
    return { status = "more", consumed = 0 }
  end
  local ulen = String.byte_at(buf, 2)
  if ulen == 0 then
    return { status = "refused", consumed = 0, reason = "empty username" }
  end
  if #buf < 2 + ulen + 1 then
    return { status = "more", consumed = 0 }
  end
  local plen = String.byte_at(buf, 3 + ulen)
  if plen == 0 then
    return { status = "refused", consumed = 0, reason = "empty password" }
  end
  if #buf < 3 + ulen + plen then
    return { status = "more", consumed = 0 }
  end
  return { status = "done", consumed = 3 + ulen + plen, username = buf:sub(3, 2 + ulen),
    password = buf:sub(4 + ulen, 3 + ulen + plen) }
end

--- The reply to a username and password: success, or failure, after which
--- the connection closes.
function relay_wire.socks_auth_reply(ok: boolean): string
  return if ok then "\1\0" else "\1\1" end
end

--- The code of each [`relay_wire.SocksReply`].
local SOCKS_CODES <const>: {relay_wire.SocksReply: integer} = {
  succeeded = 0,
  failure = 1,
  not_allowed = 2,
  network_unreachable = 3,
  host_unreachable = 4,
  refused = 5,
  ttl_expired = 6,
  command_not_supported = 7,
  address_type_not_supported = 8,
}

local function socks_refused(reply: relay_wire.SocksReply, why: string): relay_wire.SocksRequest
  return { status = "refused", consumed = 0, reply = reply, reason = why }
end

--- The SOCKS5 request at the start of `buf`, whole.
local function read_request(buf: string): relay_wire.SocksRequest
  local size = #buf
  if size < 1 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(1) ~= 5 then
    return socks_refused("failure", ("SOCKS version %d is not supported (only 5)"):format(String.byte_at(buf, 1)))
  end
  if size < 2 then
    return { status = "more", consumed = 0 }
  end
  local command = String.byte_at(buf, 2)
  if command ~= 1 then
    return socks_refused("command_not_supported", ("SOCKS command %d is not relayed (only CONNECT, 1)"):format(command))
  end
  if size < 3 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(3) ~= 0 then
    return socks_refused("failure", "the reserved byte of the request is not 0")
  end
  if size < 4 then
    return { status = "more", consumed = 0 }
  end
  local atyp = String.byte_at(buf, 4)
  local host: string
  local kind: relay_wire.Kind
  local at: integer
  if atyp == 1 then
    if size < 8 then
      return { status = "more", consumed = 0 }
    end
    host, kind, at = ("%d.%d.%d.%d"):format(String.byte_at(buf, 5), String.byte_at(buf, 6), String.byte_at(buf, 7), String.byte_at(buf, 8)), "ipv4", 9
  elseif atyp == 4 then
    if size < 20 then
      return { status = "more", consumed = 0 }
    end
    local g: mut {string} = {}
    for i = 0, 7 do
      g[#g + 1] = ("%x"):format((string.unpack(">I2", buf, 5 + 2 * i)))
    end
    local text, why = ipv6(table.concat(g, ":"))
    if text == nil then
      return socks_refused("failure", tostring(why))
    end
    host, kind, at = text, "ipv6", 21
  elseif atyp == 3 then
    if size < 5 then
      return { status = "more", consumed = 0 }
    end
    local length = String.byte_at(buf, 5)
    if length == 0 then
      return socks_refused("failure", "empty domain name")
    end
    if size < 5 + length then
      return { status = "more", consumed = 0 }
    end
    local name, why = Grant.name(buf:sub(6, 5 + length))
    if name == nil then
      return socks_refused("failure", tostring(why))
    end
    host, kind, at = name, "name", 6 + length
  else
    return socks_refused("address_type_not_supported", ("SOCKS address type %d is not supported"):format(atyp))
  end
  if size < at + 1 then
    return { status = "more", consumed = 0 }
  end
  local port = string.unpack(">I2", buf, at)
  if port == 0 then
    return socks_refused("failure", "port 0")
  end
  return { status = "done", consumed = at + 1, host = host, kind = kind, port = port }
end

--- The reply to a request: `which`, with the bound address 0.0.0.0:0, as
--- the relay never gives the program one.
function relay_wire.socks_reply(which: relay_wire.SocksReply): string
  local code = assert(SOCKS_CODES[which], "every reply has a code")
  return "\5" .. string.char(code) .. "\0\1\0\0\0\0\0\0"
end

--- A reader of a message of at most a few hundred bytes: it holds what it
--- is fed and reads it again, which costs at most that many bytes a feed
--- and nothing once it has decided.
local record Held<T>
  mut held: string
  mut final?: T
end

local function small_reader<T>(read: function(string): T, decided: function(T): boolean): function(string): T
  local st: Held<T> = { held = "" }
  return function(chunk: string): T
    local final = st.final
    if final ~= nil then
      return final
    end
    st.held = st.held .. chunk
    local answer = read(st.held)
    if decided(answer) then
      st.final = answer
      st.held = ""
    end
    return answer
  end
end

--- Reads the SOCKS5 greeting from the bytes fed to it and picks the method:
--- no authentication (0x00), or with `secret` given, only username and
--- password (0x02), which carries it; `secret` is what a refusal calls it
--- ("the sandbox's token"). A greeting that does not offer the method is
--- refused with method 255, and one of another version with no method, for
--- the caller to close.
function relay_wire.socks_greeting_reader(secret?: string): relay_wire.SocksGreetingReader
  local step = small_reader(function(held: string): relay_wire.SocksGreeting
    return read_greeting(held, secret)
  end, function(answer: relay_wire.SocksGreeting): boolean
    return answer.status ~= "more"
  end)
  return { feed = function(_: relay_wire.SocksGreetingReader, chunk: string): relay_wire.SocksGreeting -- checked: literal_shape
    return step(chunk)
  end }
end

--- Reads the RFC 1929 username and password from the bytes fed to it: both
--- from 1 to 255 bytes.
function relay_wire.socks_auth_reader(): relay_wire.SocksAuthReader
  local step = small_reader(read_auth, function(answer: relay_wire.SocksAuth): boolean
    return answer.status ~= "more"
  end)
  return { feed = function(_: relay_wire.SocksAuthReader, chunk: string): relay_wire.SocksAuth -- checked: literal_shape
    return step(chunk)
  end }
end

--- Reads the SOCKS5 request from the bytes fed to it: CONNECT only (BIND and
--- UDP ASSOCIATE are refused with reply `command_not_supported`), to a
--- domain name (the rules of the module's header), an IPv4 or an IPv6
--- address, and a port from 1 to 65535.
function relay_wire.socks_request_reader(): relay_wire.SocksRequestReader
  local step = small_reader(read_request, function(answer: relay_wire.SocksRequest): boolean
    return answer.status ~= "more"
  end)
  return { feed = function(_: relay_wire.SocksRequestReader, chunk: string): relay_wire.SocksRequest -- checked: literal_shape
    return step(chunk)
  end }
end

--- The greeting a SOCKS5 client opens with: version 5, offering no
--- authentication (method 0) alone, or with `with_password` username and
--- password (method 2) alone, which is what a relay with a token takes.
function relay_wire.socks_client_greeting(with_password?: boolean): string
  return if with_password == true then "\5\1\2" else "\5\1\0" end
end

--- The username and password message (RFC 1929) a client sends once the
--- server has chosen method 2. Nil and a Failure for a username or a password
--- that is empty or over 255 bytes.
--- @param user the username
--- @param password the password
--- @return the message, or nil
--- @return a Failure, when there is none
function relay_wire.socks_client_auth(user: string, password: string): (string) | (nil, Failure)
  if user == "" then return nil, Failure.new("the username is empty") end
  if password == "" then return nil, Failure.new("the password is empty") end
  if #user > 255 then return nil, Failure.new("the username is longer than 255 bytes") end
  if #password > 255 then return nil, Failure.new("the password is longer than 255 bytes") end
  return "\1" .. string.char(#user) .. user .. string.char(#password) .. password
end

--- The CONNECT request a SOCKS5 client sends for `host` and `port`: an
--- address type 1 for a dotted IPv4 literal, 4 for an IPv6 one (without
--- brackets), and otherwise 3, with `host` as the domain name for the
--- relay to resolve and judge, which is sent as it is (the relay applies
--- the name rules). Nil and a Failure for an empty host, a name over 255 bytes or
--- a port outside 1 to 65535.
--- @param host the host: a name or an address literal
--- @param port the port
--- @return the request, or nil
--- @return a Failure, when there is none
function relay_wire.socks_client_request(host: string, port: integer): (string) | (nil, Failure)
  if math.type(port) ~= "integer" or port < 1 or port > 65535 then
    return nil, Failure.new("the port is not a number from 1 to 65535")
  end
  local tail = string.pack(">I2", port)
  local four = Ip.ipv4(host)
  if four ~= nil then
    local a, b, c, d = four[1], four[2], four[3], four[4]
    if a ~= nil and b ~= nil and c ~= nil and d ~= nil then
      return "\5\1\0\1" .. string.char(a, b, c, d) .. tail
    end
  end
  local six, _ = ipv6_bytes(host)
  if six ~= nil then
    return "\5\1\0\4" .. string.char(table.unpack(six)) .. tail
  end
  if host == "" then
    return nil, Failure.new("the host is empty")
  end
  if #host > 255 then
    return nil, Failure.new("the host name is longer than 255 bytes")
  end
  return "\5\1\0\3" .. string.char(#host) .. host .. tail
end

--- The method choice at the start of `buf`, whole.
local function read_method_answer(buf: string, password: boolean): relay_wire.SocksMethodAnswer
  if #buf < 1 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(1) ~= 5 then
    return { status = "refused", consumed = 0,
      reason = ("SOCKS version %d in the answer, not 5"):format(String.byte_at(buf, 1)) }
  end
  if #buf < 2 then
    return { status = "more", consumed = 0 }
  end
  local method = String.byte_at(buf, 2)
  local offered = if password then 2 else 0 end
  if method == offered then
    return { status = "done", consumed = 2, method = method }
  elseif method == 255 then
    return { status = "refused", consumed = 0, method = 255, reason = "no authentication method offered is accepted" }
  end
  return { status = "refused", consumed = 0,
    reason = ("the method %d chosen is not one offered (only %d)"):format(method, offered) }
end

--- The verdict on a username and password at the start of `buf`, whole.
local function read_auth_answer(buf: string): relay_wire.SocksAuthAnswer
  if #buf < 1 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(1) ~= 1 then
    return { status = "refused", consumed = 0,
      reason = ("username/password version %d in the answer, not 1"):format(String.byte_at(buf, 1)) }
  end
  if #buf < 2 then
    return { status = "more", consumed = 0 }
  end
  return { status = "done", consumed = 2, accepted = buf:byte(2) == 0 }
end

--- The reply codes by number, from [`SOCKS_CODES`].
local SOCKS_REPLIES <const>: mut {integer: relay_wire.SocksReply} = {}
for name, code in pairs(SOCKS_CODES) do
  SOCKS_REPLIES[code] = name
end

--- The server's reply to a request at the start of `buf`, whole: the reply
--- code and the bound address it carries, which is read to find where the
--- tunnel begins and kept for nothing.
local function read_answer(buf: string): relay_wire.SocksAnswer
  local size = #buf
  if size < 1 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(1) ~= 5 then
    return { status = "refused", consumed = 0,
      reason = ("SOCKS version %d in the reply, not 5"):format(String.byte_at(buf, 1)) }
  end
  if size < 3 then
    return { status = "more", consumed = 0 }
  end
  if buf:byte(3) ~= 0 then
    return { status = "refused", consumed = 0, reason = "the reserved byte of the reply is not 0" }
  end
  if size < 4 then
    return { status = "more", consumed = 0 }
  end
  local atyp = String.byte_at(buf, 4)
  local width: integer
  if atyp == 1 then
    width = 4
  elseif atyp == 4 then
    width = 16
  elseif atyp == 3 then
    if size < 5 then
      return { status = "more", consumed = 0 }
    end
    width = 1 + String.byte_at(buf, 5)
  else
    return { status = "refused", consumed = 0, reason = ("SOCKS address type %d in the reply is not supported"):format(atyp) }
  end
  local total = 4 + width + 2
  if size < total then
    return { status = "more", consumed = 0 }
  end
  local code = String.byte_at(buf, 2)
  return { status = "done", consumed = total, code = code, reply = SOCKS_REPLIES[code] }
end

--- Reads the SOCKS5 server's choice of a method from the bytes fed to it:
--- done for the method [`relay_wire.socks_client_greeting`] offers (0, or 2
--- with `password`), and refused for 255 (none accepted), another method or
--- another version.
function relay_wire.socks_method_reader(password?: boolean): relay_wire.SocksMethodReader
  local with = password == true
  local step = small_reader(function(held: string): relay_wire.SocksMethodAnswer
    return read_method_answer(held, with)
  end, function(answer: relay_wire.SocksMethodAnswer): boolean
    return answer.status ~= "more"
  end)
  return { feed = function(_: relay_wire.SocksMethodReader, chunk: string): relay_wire.SocksMethodAnswer -- checked: literal_shape
    return step(chunk)
  end }
end

--- Reads the SOCKS5 server's verdict on [`relay_wire.socks_client_auth`]'s
--- message from the bytes fed to it: two bytes, version 1 and a status,
--- where 0 is acceptance and any other value a refusal. Refused for another
--- version.
function relay_wire.socks_auth_status_reader(): relay_wire.SocksAuthStatusReader
  local step = small_reader(read_auth_answer, function(answer: relay_wire.SocksAuthAnswer): boolean
    return answer.status ~= "more"
  end)
  return { feed = function(_: relay_wire.SocksAuthStatusReader, chunk: string): relay_wire.SocksAuthAnswer -- checked: literal_shape
    return step(chunk)
  end }
end

--- Reads the SOCKS5 server's reply to a request from the bytes fed to it,
--- through its bound address (an IPv4 or IPv6 address or a domain name,
--- then a port), so that what is left of what was fed is the tunnel's. A
--- reply code that is no success is a `done` result with its `code`: the
--- reader judges the message's shape, not the server's verdict. Refused for
--- another version, a nonzero reserved byte or an address type the
--- protocol does not define. The message is at most 262 bytes, so the
--- reader re-reads what it holds as the others do.
function relay_wire.socks_answer_reader(): relay_wire.SocksAnswerReader
  local step = small_reader(read_answer, function(answer: relay_wire.SocksAnswer): boolean
    return answer.status ~= "more"
  end)
  return { feed = function(_: relay_wire.SocksAnswerReader, chunk: string): relay_wire.SocksAnswer -- checked: literal_shape
    return step(chunk)
  end }
end

--- What a SOCKS5 reply code means, worded for a person: "connection not
--- allowed by ruleset" for 2, "connection refused" for 5 and so on, and
--- "unknown reply code N" for one the protocol does not define.
--- @param code the reply code
--- @return what it means
function relay_wire.socks_reply_meaning(code: integer): string
  local meanings: {integer: string} = {
    [0] = "succeeded",
    [1] = "general SOCKS server failure",
    [2] = "connection not allowed by ruleset",
    [3] = "network unreachable",
    [4] = "host unreachable",
    [5] = "connection refused",
    [6] = "TTL expired",
    [7] = "command not supported",
    [8] = "address type not supported",
  }
  return meanings[code] or ("unknown reply code %d"):format(code)
end

--- What a ClientHello says of its server: the name, or "" for none, and
--- whether an extension encrypts it.
local record ServerName
  name: string
  encrypted: boolean
end

--- The extensions that carry the server name encrypted: Encrypted Client
--- Hello and the encrypted-SNI drafts.
local ENCRYPTED <const>: {integer: boolean} = { [0xfe0d] = true, [0xffce] = true, [0xff02] = true, [0xff03] = true }

--- The server name in the body of a ClientHello message (what follows its
--- four-byte header), or nil and a Failure saying why not.
local function hello_name(body: string): (ServerName) | (nil, Failure)
  local size = #body
  if size < 35 then
    return nil, Failure.new("ClientHello shorter than its fixed fields")
  end
  local at = 35
  local session = String.byte_at(body, at)
  if session > 32 or at + session > size then
    return nil, Failure.new("ClientHello session id past its end")
  end
  at = at + 1 + session
  if at + 1 > size then
    return nil, Failure.new("ClientHello cipher suites past its end")
  end
  local suites = string.unpack(">I2", body, at)
  if suites < 2 or suites % 2 == 1 or at + 1 + suites > size then
    return nil, Failure.new("ClientHello cipher suites past its end or odd")
  end
  at = at + 2 + suites
  if at > size then
    return nil, Failure.new("ClientHello compression methods past its end")
  end
  local methods = String.byte_at(body, at)
  if methods < 1 or at + methods > size then
    return nil, Failure.new("ClientHello compression methods past its end")
  end
  at = at + 1 + methods
  if at == size + 1 then
    return { name = "", encrypted = false }
  end
  if at + 1 > size then
    return nil, Failure.new("ClientHello extensions length cut short")
  end
  if string.unpack(">I2", body, at) ~= size - at - 1 then
    return nil, Failure.new("ClientHello extensions length does not reach the end of the hello")
  end
  at = at + 2
  local seen: mut {integer: boolean} = {}
  local found = ""
  local encrypted = false
  while at <= size do
    if at + 3 > size then
      return nil, Failure.new("ClientHello extension header past its end")
    end
    local kind = string.unpack(">I2", body, at)
    local length = string.unpack(">I2", body, at + 2)
    if at + 3 + length > size then
      return nil, Failure.new("ClientHello extension past its end")
    end
    if seen[kind] == true then
      return nil, Failure.new("ClientHello repeats an extension")
    end
    seen[kind] = true
    if ENCRYPTED[kind] == true then
      encrypted = true
    end
    if kind == 0 then
      local list = body:sub(at + 4, at + 3 + length)
      if #list < 2 or string.unpack(">I2", list, 1) ~= #list - 2 or #list == 2 then
        return nil, Failure.new("server_name extension whose list length does not match")
      end
      local entry = 3
      while entry <= #list do
        if entry + 2 > #list then
          return nil, Failure.new("server_name entry past its end")
        end
        local entry_length = string.unpack(">I2", list, entry + 1)
        if entry + 2 + entry_length > #list then
          return nil, Failure.new("server_name entry past its end")
        end
        if list:byte(entry) ~= 0 then
          return nil, Failure.new("server_name entry of a type that is not host_name")
        end
        if found ~= "" then
          return nil, Failure.new("server_name names two hosts")
        end
        local name, why = Grant.name(list:sub(entry + 3, entry + 2 + entry_length))
        if name == nil then
          return nil, Failure.within(why, "server_name is not a host name")
        end
        found = name
        entry = entry + 3 + entry_length
      end
    end
    at = at + 4 + length
  end
  return { name = found, encrypted = encrypted }
end

local function malformed(why: string): relay_wire.Hello
  return { status = "malformed", consumed = 0, reason = why }
end

--- What a TLS record header says: a refusal, or the record's payload length
--- (0 while the header is not judged yet).
local record Header
  refusal?: relay_wire.Hello
  length: integer
end

--- Whether the bytes of `data` from `at` are the start of an SSLv2-format
--- ClientHello, or nil while too few are there to say: a two-byte header
--- with the top bit set and message type 1. Any version after them is
--- one: GnuTLS 3 takes any major version from 3, and s2n reads the two
--- bytes as one number (0.33 as TLS 1.2).
local function sslv2_hello(data: string, at: integer): boolean?
  local top, kind = data:byte(at), data:byte(at + 2)
  if top == nil then return nil end
  if top < 0x80 then return false end
  if kind == nil then return nil end
  return kind == 1
end

--- The bytes of a TLS record header a reader has, judged as far as they
--- go: a refusal, and the record's length once it is judged (0 until then).
--- A first record that does not begin a ClientHello, which its sixth byte
--- says, is `not_tls`: [`relay_wire.hello_watch`] reads on from it. A later
--- record that is no handshake is `malformed`.
local function record_header(data: string, pos: integer, first: boolean): Header
  local have = #data - pos + 1
  local function wrong(why: string): relay_wire.Hello
    if first then
      return { status = "not_tls", consumed = 0, reason = why }
    end
    return malformed("a ClientHello continued by " .. why)
  end
  -- A record that holds a ClientHello is TLS whatever its legacy version
  -- says (RFC 8446 tells a receiver to ignore it), so one of a version this
  -- reader does not know is refused, never passed on unread.
  local function versioned(why: string): relay_wire.Hello
    if first then
      return malformed(why)
    end
    return wrong(why)
  end
  if have < 1 then
    return { length = 0 }
  end
  local kind = String.byte_at(data, pos)
  -- An SSLv2-format ClientHello carries no server name, so it is judged as
  -- a hello without one on its first three bytes (`consumed`), never passed
  -- as not TLS. Other bytes of 0x80 or more first wait for the third: a
  -- client that sends fewer and waits for the server meets the hello's
  -- deadline.
  if first and kind >= 0x80 then
    local hello = sslv2_hello(data, pos)
    if hello == nil then return { length = 0 } end
    if hello then
      return { refusal = { status = "no_sni", consumed = 3, reason = "an SSLv2-format ClientHello" }, length = 0 }
    end
  end
  if kind ~= 22 then
    return { refusal = wrong(("a record whose first byte 0x%02x is not a TLS handshake record"):format(kind)), length = 0 }
  end
  if first then
    if have < 5 then return { length = 0 } end
    if string.unpack(">I2", data, pos + 3) == 0 then
      return { refusal = wrong("a handshake record of length 0"), length = 0 }
    end
    if have < 6 then return { length = 0 } end
    local message = String.byte_at(data, pos + 5)
    if message ~= 1 then
      return { refusal = wrong(("handshake message type %d is not a ClientHello"):format(message)), length = 0 }
    end
  end
  if have < 2 then
    return { length = 0 }
  end
  if data:byte(pos + 1) ~= 3 then
    return { refusal = versioned("a handshake record of a version that is not SSL 3 or TLS"), length = 0 }
  end
  if have < 3 then
    return { length = 0 }
  end
  if String.byte_at(data, pos + 2) > 4 then
    return { refusal = versioned("a handshake record of a version past TLS 1.3"), length = 0 }
  end
  if have < 5 then
    return { length = 0 }
  end
  local length = string.unpack(">I2", data, pos + 3)
  if length == 0 or length > 16384 then
    return { refusal = malformed("a handshake record of length " .. tostring(length)), length = 0 }
  end
  return { length = length }
end

--- Reads the TLS ClientHello from the bytes fed to it, which may arrive in
--- pieces and span handshake records (up to 64 of them, 16384 bytes of hello),
--- and finds the server name it carries, lower-cased and by the rules of
--- the module's header. The hello is judged only whole, and only the first;
--- `consumed` ends with the record its last byte is in, which must end with
--- it.
function relay_wire.hello_reader(): relay_wire.HelloReader
  --- The bytes of the record in progress (and any after it), and the
  --- bytes fed before them (`base`); the handshake bytes gathered from
  --- complete records, by piece, and the size of the message once its
  --- four-byte header is in (`total`).
  local record Reading
    mut final?: relay_wire.Hello
    mut pending: mut {string}
    mut pending_len: integer
    mut need: integer
    mut base: integer
    mut records: integer
    mut parts: mut {string}
    mut gathered: integer
    mut total?: integer
  end
  local st: Reading = { pending = {}, pending_len = 0, need = 6, base = 0, records = 0, parts = {},
    gathered = 0 }

  local function finish(answer: relay_wire.Hello): relay_wire.Hello
    st.final = answer
    st.pending, st.parts = {}, {}
    return answer
  end

  --- Takes the whole record at `data`'s `pos`, of `length` payload bytes:
  --- a result once the hello is complete or refused, else nil.
  local function take(data: string, pos: integer, length: integer): relay_wire.Hello?
    st.records = st.records + 1
    if st.records > MAX_RECORDS then
      return finish(malformed(("a ClientHello in more than %s"):format(String.counted(MAX_RECORDS, "record"))))
    end
    local part = data:sub(pos + 5, pos + 4 + length)
    st.parts[#st.parts + 1] = part
    st.gathered = st.gathered + length
    if st.total == nil then
      if st.gathered < 4 then
        return nil
      end
      local message = table.concat(st.parts)
      st.parts = { message }
      local announced = string.unpack(">I3", message, 2)
      st.total = announced
      if announced > MAX_HELLO then
        return finish(malformed(("a ClientHello of %s (at most %d)"):format(String.counted(announced, "byte"), MAX_HELLO)))
      end
    end
    local size = assert(st.total)
    if st.gathered < 4 + size then
      return nil
    end
    if st.gathered > 4 + size then
      return finish(malformed("bytes after the ClientHello in its last record"))
    end
    local server, why = hello_name(table.concat(st.parts):sub(5))
    if server == nil then
      return finish(malformed(tostring(why)))
    end
    local name, encrypted = server.name, server.encrypted
    local consumed = st.base + pos + 4 + length
    if encrypted then
      return finish({ status = "encrypted_sni", consumed = consumed,
        reason = "the hello carries an encrypted server name (Encrypted Client Hello or encrypted SNI), so its server_name is only a public name" })
    end
    if name == "" then
      return finish({ status = "no_sni", consumed = consumed })
    end
    return finish({ status = "name", consumed = consumed, name = name })
  end

  return { -- checked: literal_shape
    feed = function(_: relay_wire.HelloReader, chunk: string): relay_wire.Hello
      local final = st.final
      if final ~= nil then
        return final
      end
      st.pending[#st.pending + 1] = chunk
      st.pending_len = st.pending_len + #chunk
      if st.pending_len < st.need then
        if st.pending_len < 6 then
          local early = record_header(table.concat(st.pending), 1, st.records == 0).refusal
          if early ~= nil then
            return finish(early)
          end
        end
        return { status = "more", consumed = 0 }
      end
      local data = table.concat(st.pending)
      local size = #data
      local pos = 1
      while true do
        local header = record_header(data, pos, st.records == 0)
        local refusal = header.refusal
        if refusal ~= nil then
          return finish(refusal)
        end
        local length = header.length
        if length == 0 then
          st.need = if st.records == 0 then 6 else 5 end
          break
        end
        if size - pos + 1 < 5 + length then
          st.need = 5 + length
          break
        end
        local answer = take(data, pos, length)
        if answer ~= nil then
          return answer
        end
        pos = pos + 5 + length
      end
      st.base = st.base + pos - 1
      local rest = if pos == 1 then data else data:sub(pos) end
      st.pending, st.pending_len = { rest }, #rest
      return { status = "more", consumed = 0 }
    end,
    ended = function(_: relay_wire.HelloReader): relay_wire.Hello
      local final = st.final
      if final ~= nil then
        return final
      end
      if st.records == 0 then
        local held = table.concat(st.pending)
        if held:byte(1) ~= 22 or held:byte(6) ~= 1 then
          return finish({ status = "not_tls", consumed = 0, reason = "the bytes ended before a ClientHello began" })
        end
      end
      return finish(malformed("the bytes ended before the ClientHello did"))
    end,
  }
end

--- Whether the bytes of `data` from `at`, of which the first is 0x80 or more,
--- begin an SSLv2-format ClientHello, or nil while too few are there to say.
--- Past the three bytes of [`sslv2_hello`], its lengths fill its record.
local function sslv2_layout(data: string, at: integer): boolean?
  local kind = data:byte(at + 2)
  if kind == nil then return nil end
  if kind ~= 1 then return false end
  if #data < at + 10 then return nil end
  local record_length = string.unpack(">I2", data, at) & 0x7fff
  local ciphers = string.unpack(">I2", data, at + 5)
  local session = string.unpack(">I2", data, at + 7)
  local challenge = string.unpack(">I2", data, at + 9)
  return ciphers > 0 and ciphers % 3 == 0 and challenge <= 32 and 9 + ciphers + session + challenge == record_length
end

--- The parts of a ClientHello that say where the next one is, by how many
--- bytes each takes: the message's type and length; its version, random and
--- session id's length; the cipher suites' length; the compression methods'
--- length; the extensions' length; and an extension's type and length.
local HELLO_PARTS <const>: {integer} = { 4, 35, 2, 1, 2, 4 }

--- Reads handshake bytes for a ClientHello, a part at a time.
local record HelloShape
  --- The next part ([`HELLO_PARTS`]), its bytes so far, and how many bytes
  --- come before it.
  mut part: integer
  mut bytes: string
  mut gap: integer
  --- The bytes left of the message and of its extensions, and whether an
  --- extension that names a server was among them.
  mut left: integer
  mut list: integer
  mut named: boolean
end

local function hello_shape(): HelloShape
  return { part = 1, bytes = "", gap = 0, left = 0, list = 0, named = false }
end

--- What the whole part `shape` holds makes of the message: true for a
--- ClientHello, false for none, nil where the next part says.
---
--- Its lengths are held to no more than some server holds them to: Go reads a
--- session id of any length, Java an extension that runs past the list of
--- them, and s2n and wolfSSL a hello that bytes follow. One that names no
--- server is a hello only where its lengths fill it, as other bytes read as
--- the rest more often.
---
--- After a first hello (`later`) one that names no server is a hello
--- whatever follows its extensions: only the few handshake records of a TLS
--- client are read there, not another protocol's bytes. A client certificate
--- of TLS 1.2 so long that it goes on in a second record may still be taken
--- for a hello, where that record begins with the byte 1 (about one in 60).
local function judge_part(shape: HelloShape, later: boolean): boolean?
  local part, bytes = shape.part, shape.bytes
  shape.bytes = ""
  if part == 1 then
    -- A HelloRequest, which some server might skip.
    if bytes == "\0\0\0\0" then return nil end
    if bytes:byte(1) ~= 1 then return false end
    shape.left = string.unpack(">I3", bytes, 2)
  elseif part == 2 then
    shape.gap = String.byte_at(bytes, 35)
    shape.left = shape.left - 35 - shape.gap
  elseif part == 3 then
    shape.gap = string.unpack(">I2", bytes)
    shape.left = shape.left - 2 - shape.gap
  elseif part == 4 then
    shape.gap = String.byte_at(bytes, 1)
    shape.left = shape.left - 1 - shape.gap
    if shape.left == 0 then return true end
  elseif part == 5 then
    shape.list = string.unpack(">I2", bytes)
    shape.left = shape.left - 2 - shape.list
  else
    local kind = string.unpack(">I2", bytes)
    shape.gap = string.unpack(">I2", bytes, 3)
    shape.list = shape.list - 4 - shape.gap
    if kind == 0 or ENCRYPTED[kind] == true then shape.named = true end
    if shape.list < 0 then
      shape.left, shape.list = shape.left + shape.list, 0
    end
  end
  if shape.left < 0 then return false end
  if part >= 5 and shape.list == 0 then return later or shape.named or shape.left == 0 end
  shape.part = math.min(part + 1, #HELLO_PARTS)
  return nil
end

--- Watches for a ClientHello behind records that a server skips, from the
--- first byte of a connection that [`relay_wire.hello_reader`] called
--- `not_tls`, or for a hello in the first record itself, of one it called
--- `malformed`.
---
--- Servers differ in what they skip: s2n reads on past any record, of any
--- version and length, whose content type it does not know, so nearly any
--- bytes may stand before a hello. The watch walks the bytes as records,
--- skips each one whatever it is, and answers where the handshake records
--- among them hold a hello. It holds nothing back: a record that a server
--- skips says nothing to it, and the hello's last byte is never passed on.
--- So another protocol's bytes pass as they come, and are refused only where
--- the walk lands on ones that have a hello's lengths throughout.
---
--- The walk ends at a first byte of 0x80 or more that begins no hello: no
--- server reads on past one. After a first hello it is refused. NSS and
--- wolfSSL can be built or set to read an SSLv2-format hello whose first
--- byte is lower; it names no server, and passes.
---
--- With `first`, the hello that [`relay_wire.hello_reader`] read, it watches
--- the bytes after that one instead: a server that answered with a
--- HelloRetryRequest reads a second hello, and serves the name in that one.
--- One that is whole, well formed and names what `first` does passes, and
--- the watch reads on; any other is refused.
function relay_wire.hello_watch(first?: relay_wire.Hello): relay_wire.HelloWatch
  --- The bytes of a record's header that are too few to judge (`held`), the
  --- payload bytes still to skip (`skip`), those left of a handshake record
  --- being read (`left`), and the hello they may hold; after a first hello,
  --- the message's bytes so far (`parts`, `gathered`), and its whole size
  --- once its parts say that it is a hello (`whole`, 0 until then).
  local record Walk
    mut held: string
    mut skip: integer
    mut left: integer
    mut hello: HelloShape
    mut parts: mut {string}
    mut gathered: integer
    mut whole: integer
    mut over: boolean
    mut found?: string
  end
  local st: Walk = { held = "", skip = 0, left = 0, hello = hello_shape(), parts = {}, gathered = 0, whole = 0,
    over = false }

  local function found(why?: string): string
    local words = why or "a ClientHello after bytes that a server may skip as TLS records"
    st.found = words
    return words
  end

  --- Starts on the next handshake message.
  local function begin()
    st.hello = hello_shape()
    st.parts, st.gathered, st.whole = {}, 0, 0
  end

  --- Why the whole hello gathered may not follow `before`, or nil.
  local function differs(before: relay_wire.Hello): string?
    local server, why = hello_name(table.concat(st.parts):sub(5))
    if server == nil then return tostring(why) end
    if server.encrypted then return "it carries an encrypted server name" end
    local name = before.name or ""
    if server.name ~= name then
      return ("it names %s, and the first named %s"):format(
        if server.name == "" then "no server" else server.name end, if name == "" then "none" else name end)
    end
    return nil
  end

  --- Keeps the bytes of `data` from `at` to `last`, of a message that may be
  --- a second hello: why that one is refused, once it is whole.
  local function gather(before: relay_wire.Hello, data: string, at: integer, last: integer): string?
    st.gathered = st.gathered + last - at + 1
    if st.gathered <= 4 + MAX_HELLO then st.parts[#st.parts + 1] = data:sub(at, last) end
    if st.whole == 0 or st.gathered < st.whole then return nil end
    local why = differs(before)
    if why == nil then begin() end
    return why
  end

  --- Reads on in a handshake record at `at` of `data`: where it stopped, and
  --- why it is refused if a hello is there.
  local function read_handshake(data: string, at: integer): integer, string?
    local hello = st.hello
    local have = math.min(st.left, #data - at + 1)
    local size = assert(HELLO_PARTS[hello.part])
    local wanted = if hello.gap > 0 then hello.gap else size - #hello.bytes end
    local taken = math.min(wanted, have)
    local after = at + taken
    st.left = st.left - taken
    if hello.gap > 0 then
      hello.gap = hello.gap - taken
      return after, if first ~= nil then gather(first, data, at, after - 1) else nil end
    end
    hello.bytes = hello.bytes .. data:sub(at, after - 1)
    if #hello.bytes < size then
      return after, if first ~= nil then gather(first, data, at, after - 1) else nil end
    end
    local is_hello = judge_part(hello, first ~= nil)
    if is_hello == false then
      begin()
      st.skip, st.left = st.left, 0
      return after, nil
    end
    if first == nil then
      return after, if is_hello == true then found() else nil end
    end
    if hello.part == 1 then
      -- A HelloRequest: the next message starts here.
      begin()
      return after, nil
    end
    if is_hello == true then
      -- Only the last extension's data is still to come, if any.
      if hello.left ~= 0 then return after, "bytes follow its extensions" end
      st.whole = st.gathered + taken + hello.gap
      if st.whole > 4 + MAX_HELLO then return after, "it is too long" end
    end
    return after, gather(first, data, at, after - 1)
  end

  return {
    feed = function(_: relay_wire.HelloWatch, chunk: string): string?
      if st.found ~= nil or st.over then return st.found end
      local data = if st.held == "" then chunk else st.held .. chunk end
      st.held = ""
      local size = #data
      local at = 1
      while at <= size do
        if st.skip > 0 then
          local passed = math.min(st.skip, size - at + 1)
          st.skip = st.skip - passed
          at = at + passed
        elseif st.left > 0 then
          local why: string?
          at, why = read_handshake(data, at)
          if why ~= nil then return found(why) end
        else
          local kind = String.byte_at(data, at)
          if kind >= 0x80 and first ~= nil then
            return found("a record of no TLS type follows the first hello")
          end
          if kind >= 0x80 then
            local hello = sslv2_layout(data, at)
            if hello == nil then break end
            if hello then return found() end
            st.over = true
            return nil
          end
          if size < at + 4 then break end
          -- A run of zeros is many empty records: they are passed at once.
          local zeros = if kind == 0 then (data:find("[^\0]", at) or (size + 1)) - at else 0 end
          if zeros >= 5 then
            at = at + zeros - zeros % 5
          else
            local length = string.unpack(">I2", data, at + 3)
            -- At a change_cipher_spec s2n drops what it has of a hello, and
            -- other servers go on with it: one begun may not go on past it,
            -- nor may the first bytes of any message, which s2n may hold as
            -- the rest of a hello.
            if kind == 20 and length == 1 and (st.hello.part > 1 or st.hello.bytes ~= "") then
              return found("a change_cipher_spec record inside a ClientHello")
            end
            at = at + 5
            if kind == 22 then st.left = length else st.skip = length end
          end
        end
      end
      st.held = data:sub(at)
      return nil
    end,
    over = function(_: relay_wire.HelloWatch): boolean return st.over end,
  }
end

return relay_wire
