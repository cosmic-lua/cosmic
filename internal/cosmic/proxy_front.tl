--- The front of a server that programs use as their proxy: it reads one
--- connection's HTTP CONNECT, plain HTTP request to an absolute URL or
--- SOCKS5 request, holds it to a password where there is one, and says
--- where the program asks to go or why the request is refused. The
--- sandbox's relay ([`internal.cosmic.relay_server`]) and the tailnet's
--- proxy ([`cosmic.tailnet.proxy`]) each read through it. What a target
--- may be, how it is reached and how the bytes are carried are theirs.
---
--- What it reads is untrusted, by [`internal.cosmic.relay_wire`]'s
--- readers, each within a wait and a count of bytes. With a password, no
--- target is handed to the caller before the program has given it: a
--- CONNECT or a plain request as the password of a Basic
--- `Proxy-Authorization`, SOCKS5 by RFC 1929's username and password, the
--- only method then taken; the user name is any. It is compared in
--- constant time, and no reason a refusal gives holds any of it.
---
---     -- the caller closes conn, whatever this decides:
---     local asked = Front.read(conn, protocol, first, deadline, terms)
---     local refused = asked.refused
---     if refused ~= nil then
---       log(refused.reason)
---       Front.refuse(conn, protocol, refused, terms)
---       return
---     end
---     -- reach asked.host at asked.port, then:
---     Front.accept(conn, protocol, terms.head_ns)

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local Wire = require("internal.cosmic.relay_wire")

local record Front
  --- How a connection speaks: an HTTP request, CONNECT or plain, or SOCKS5.
  enum Protocol
    "connect"
    "socks5"
  end

  --- What a server asks of a request.
  record Terms
    --- The SHA-256 of the password every request gives, or nil for none.
    digest?: string
    --- What the password is, for a refusal ("the sandbox's token").
    secret: string
    --- The realm a 407 names.
    realm: string
    --- Whose cap `cap` is, for a refusal ("the relay").
    server: string
    --- How long the program is given to send its request, or with a
    --- password a SOCKS5 greeting and the password. A late refusal names
    --- it; the `deadline` of [`Front.read`] is what enforces it.
    first_ns: integer
    --- The wait for a SOCKS5 request once its password has passed, and for
    --- each reply to be taken.
    head_ns: integer
    --- The most bytes a request may take.
    cap: integer
  end

  --- What kind of refusal one is.
  enum Cause
    --- The client ended its side, or went away, before the request was whole.
    "closed"
    --- An HTTP request with no password that can be read where one is
    --- needed: what a client sends first that waits to be asked.
    "unauthenticated"
    --- Any other.
    "request"
  end

  --- Why a request is refused, and what its program is told.
  record Refusal
    cause: Cause
    --- The reason, which holds no password.
    reason: string
    --- The HTTP status of the reply.
    http: integer
    --- The SOCKS5 reply code.
    socks: Wire.SocksReply
    --- Whether the program is still owed a reply: not where it has had one
    --- in SOCKS5's negotiation, nor where it has closed.
    owed: boolean
  end

  --- What a connection asked for. The host, its kind and the port say
  --- nothing where `refused` is set.
  record Asked
    refused?: Refusal
    host: string
    kind: Wire.Kind
    port: integer
    --- The bytes sent after the request. Of an HTTP request that
    --- [`Wire.connect_reader`] refuses, every byte read; of any other
    --- refused, "".
    rest: string
    --- For a plain HTTP request, the head to send its target in place of
    --- the program's: it gets no reply that it was accepted.
    forward?: string
  end
end

--- The most bytes read at once.
local CHUNK <const> = 16384

--- Why a program that ended its side early is refused.
local CLOSED <const> = "the program closed before its request was whole"

--- `ns` in words: whole seconds, or milliseconds below one.
function Front.span(ns: integer): string
  if ns >= Clock.seconds(1) then
    return String.counted(ns // Clock.seconds(1), "second")
  end
  return String.counted(ns // Clock.ms(1), "millisecond")
end

--- `host:port`, an IPv6 host in brackets.
function Front.target(host: string, port: integer): string
  if host:find(":", 1, true) then host = "[" .. host .. "]" end
  return host .. ":" .. tostring(port)
end

--- How a connection whose first byte is `first`'s speaks: SOCKS5's
--- version is 5, and an HTTP method begins with a letter.
function Front.protocol(first: string): Front.Protocol
  return if first:byte(1) == 5 then "socks5" else "connect" end
end

--- `conn`'s next bytes before `deadline`, at most `most`: the bytes, or nil
--- and why ("" at the end).
function Front.read_before(conn: Net.Conn, deadline: integer, most: integer): string?, string
  local left = deadline - Clock.monotonic_ns()
  if left <= 0 then return nil, Poll.TIMEOUT end
  conn:set_timeout(left)
  local data, why = conn:read(most)
  if data == nil then return nil, why.message end
  if data == false then return nil, "" end
  return data, ""
end

--- Sends `text` to `conn`, waiting at most `ns`: whether it went.
function Front.send(conn: Net.Conn, text: string, ns: integer): boolean
  conn:set_timeout(ns)
  local ok, _ = conn:write(text)
  return ok == true
end

--- Ends a refused connection after its reply: the program's side is shut
--- and what it still sends read for a moment, so that the reply is not
--- lost to a reset that unread bytes make. The caller closes `conn`.
function Front.close_refused(conn: Net.Conn)
  local _, _ = conn:shutdown("write")
  conn:set_timeout(Clock.ms(200))
  for _ = 1, 2 do
    local data, _ = conn:read(CHUNK)
    if data == nil or data == false then break end
  end
end

--- Whether `given` is the password whose SHA-256 is `digest`, compared in
--- constant time: both are of one length, and every byte is compared.
function Front.matches(digest: string, given: string): boolean
  local have = Hash.sha256(given)
  local diff = #have ~ #digest
  for i = 1, #digest do
    local given_byte, wanted_byte = have:byte(i), digest:byte(i)
    -- Digests of unequal length differ already, in `diff`.
    if given_byte == nil or wanted_byte == nil then return false end
    diff = diff | (given_byte ~ wanted_byte)
  end
  return diff == 0
end

--- The password of a Basic `Proxy-Authorization` (or `Authorization`)
--- value, or nil and why not (a reason that holds none of the value).
function Front.basic_password(authorization: string?): string?, string
  if authorization == nil then return nil, "no Proxy-Authorization" end
  local scheme, rest = authorization:match("^(%S+)%s+(.*)$")
  if scheme == nil or rest == nil or Wire.lower(scheme) ~= "basic" then
    return nil, "Proxy-Authorization is not Basic"
  end
  local decoded, _ = Codec.unbase64(String.trim(rest))
  if decoded == nil then return nil, "Proxy-Authorization is not base64" end
  local password = decoded:match("^[^:]*:(.*)$")
  if password == nil then return nil, "Proxy-Authorization is not user:password" end
  return password, ""
end

--- The refusal, owed a reply, of a request for `reason`.
function Front.refusal(reason: string, http: integer, socks: Wire.SocksReply): Front.Refusal
  return { cause = "request", reason = reason, http = http, socks = socks, owed = true }
end

--- The refusal, worded `reason`, that tells of a connection that failed as
--- `why` says. `why` names no host the program chose, whose words would
--- choose the reply.
function Front.unreached(reason: string, why: string): Front.Refusal
  local lowered = Wire.lower(why)
  if why == Poll.TIMEOUT or lowered:find("timed out", 1, true) ~= nil then
    return Front.refusal(reason, 504, "ttl_expired")
  elseif lowered:find("refused", 1, true) ~= nil then
    return Front.refusal(reason, 502, "refused")
  elseif lowered:find("unreachable", 1, true) ~= nil then
    return Front.refusal(reason, 502, "network_unreachable")
  end
  return Front.refusal(reason, 502, "host_unreachable")
end

--- A request that is refused.
local function refused(refusal: Front.Refusal, rest: string): Front.Asked
  return { refused = refusal, host = "", kind = "name", port = 0, rest = rest }
end

--- A request whose program closed before it was whole.
local function closed(): Front.Asked
  return refused({ cause = "closed", reason = CLOSED, http = 400, socks = "failure", owed = false }, "")
end

--- The bytes a connection has sent, as its messages are read one after
--- another.
local record Incoming
  conn: Net.Conn
  --- When the wait ends.
  mut deadline: integer
  --- Those read and past the last message decided.
  mut rest: string
end

--- Why no message was decided.
local enum Undecided
  "late"
  "closed"
  "long"
end

--- Feeds `feed` what `from` sends until it decides a message, which
--- `consumed` of its bytes were, and leaves in `from.rest` those after it,
--- or every byte where it refused; or says why it was not decided, `long`
--- being `cap` bytes or more that decide nothing.
local function decide(from: Incoming, cap: integer, feed: function(chunk: string): (Wire.Status, integer)): Undecided?
  local held = ""
  local pending = from.rest
  from.rest = ""
  while true do
    local data: string
    if pending ~= "" then
      data, pending = pending, ""
    else
      local got, why = Front.read_before(from.conn, from.deadline, CHUNK)
      if got == nil then return if why == Poll.TIMEOUT then "late" else "closed" end end
      data = got
    end
    held = held .. data
    local status, consumed = feed(data)
    if status ~= "more" then
      from.rest = if status == "done" then held:sub(consumed + 1) else held end
      return nil
    end
    if #held >= cap then return "long" end
  end
end

--- The HTTP request `from` sends.
local function read_connect(from: Incoming, terms: Front.Terms, authenticated: function()): Front.Asked
  local digest = terms.digest
  local reader = Wire.connect_reader()
  local head: Wire.Connect = { status = "more", consumed = 0 }
  local undecided = decide(from, terms.cap, function(chunk: string): (Wire.Status, integer)
    head = reader:feed(chunk)
    return head.status, head.consumed
  end)
  if undecided == "closed" then return closed() end
  if undecided == "late" then
    return refused(Front.refusal(("%s not received within %s"):format(
      if digest ~= nil then "request and credential" else "request" end, Front.span(terms.first_ns)), 408, "failure"), "")
  end
  if undecided == "long" or (head.status == "done" and head.consumed > terms.cap) then
    return refused(Front.refusal(("request head longer than %s (%s's cap)"):format(String.counted(terms.cap, "byte"),
      terms.server), 431, "failure"), "")
  end
  if head.status == "refused" then
    return refused(Front.refusal(assert(head.reason), assert(head.http_status), "failure"), from.rest)
  end
  if digest ~= nil then
    local password, why = Front.basic_password(head.authorization)
    if password == nil then
      return refused({ cause = "unauthenticated", reason = "not authenticated: " .. why, http = 407, socks = "failure",
        owed = true }, "")
    end
    if not Front.matches(digest, password) then
      return refused(Front.refusal("not authenticated: the password is not " .. terms.secret, 407, "failure"), "")
    end
    authenticated()
  end
  local host, kind, port = head.host, head.kind, head.port
  if host == nil or kind == nil or port == nil then
    return refused(Front.refusal("the request names no target", 400, "failure"), "")
  end
  return { host = host, kind = kind, port = port, rest = from.rest, forward = head.forward }
end

--- The SOCKS5 request `from` sends, its negotiation answered on the way.
local function read_socks(from: Incoming, terms: Front.Terms, authenticated: function()): Front.Asked
  local conn, digest = from.conn, terms.digest
  --- A refusal; `owed` where the request itself is what is refused.
  local function no(why: string, reply: Wire.SocksReply, owed: boolean): Front.Asked
    return refused({ cause = "request", reason = why, http = 400, socks = reply, owed = owed }, "")
  end
  local function late(what: string, ns: integer): Front.Asked
    return no(("%s not received within %s"):format(what, Front.span(ns)), "ttl_expired", false)
  end
  local first_words = if digest ~= nil then "greeting and credential" else "request" end
  local greeting = Wire.socks_greeting_reader(if digest ~= nil then terms.secret else nil end)
  local greeted: Wire.SocksGreeting = { status = "more", consumed = 0 }
  local ungreeted = decide(from, terms.cap, function(chunk: string): (Wire.Status, integer)
    greeted = greeting:feed(chunk)
    return greeted.status, greeted.consumed
  end)
  if ungreeted == "late" then return late(first_words, terms.first_ns) end
  if ungreeted == "closed" then return closed() end
  if ungreeted == "long" then
    return no("greeting longer than " .. terms.server .. "'s cap", "failure", false)
  end
  if greeted.status == "refused" then
    if greeted.method == 255 then
      local _ = Front.send(conn, Wire.socks_method_reply(255), terms.head_ns)
    end
    return no(assert(greeted.reason), "failure", false)
  end
  -- Whatever the greeting reader chose, a server with a password serves
  -- nothing but a program that has sent it.
  if digest ~= nil and greeted.method ~= 2 then
    local _ = Front.send(conn, Wire.socks_method_reply(255), terms.head_ns)
    return no("not authenticated: " .. terms.server .. " takes only username/password authentication", "failure", false)
  end
  if not Front.send(conn, Wire.socks_method_reply(assert(greeted.method)), terms.head_ns) then
    return closed()
  end
  local wait_ns = terms.first_ns
  if digest ~= nil then
    local reader = Wire.socks_auth_reader()
    local given: Wire.SocksAuth = { status = "more", consumed = 0 }
    -- Its two lengths, of a byte each, bound the message: the cap does not.
    local ungiven = decide(from, math.maxinteger, function(chunk: string): (Wire.Status, integer)
      given = reader:feed(chunk)
      return given.status, given.consumed
    end)
    if ungiven == "late" then return late(first_words, terms.first_ns) end
    if ungiven ~= nil then return closed() end
    if given.status == "refused" or not Front.matches(digest, assert(given.password)) then
      local _ = Front.send(conn, Wire.socks_auth_reply(false), terms.head_ns)
      return no("not authenticated: " .. (given.reason or ("the password is not " .. terms.secret)), "failure", false)
    end
    if not Front.send(conn, Wire.socks_auth_reply(true), terms.head_ns) then return closed() end
    authenticated()
    wait_ns = terms.head_ns
    from.deadline = Clock.monotonic_ns() + wait_ns
  end
  local reader = Wire.socks_request_reader()
  local request: Wire.SocksRequest = { status = "more", consumed = 0 }
  local unasked = decide(from, terms.cap, function(chunk: string): (Wire.Status, integer)
    request = reader:feed(chunk)
    return request.status, request.consumed
  end)
  if unasked == "late" then return late("request", wait_ns) end
  if unasked == "closed" then return closed() end
  if unasked == "long" then
    return no("request longer than " .. terms.server .. "'s cap", "failure", true)
  end
  if request.status == "refused" then
    return no(assert(request.reason), assert(request.reply), true)
  end
  local host, kind, port = request.host, request.kind, request.port
  if host == nil or kind == nil or port == nil then
    return no("the request names no target", "failure", true)
  end
  return { host = host, kind = kind, port = port, rest = from.rest }
end

--- Reads what `conn` asks for as `protocol` says, `first` being what was
--- read of it already, before `deadline`; a SOCKS5 request that gives a
--- password has `terms.head_ns` more once it has passed. Nothing is
--- replied but SOCKS5's negotiation: the caller refuses
--- ([`Front.refuse`]) or accepts ([`Front.accept`]). `authenticated` is
--- called once, where there is a password, as soon as it has passed.
function Front.read(conn: Net.Conn, protocol: Front.Protocol, first: string, deadline: integer, terms: Front.Terms,
                    authenticated?: function()): Front.Asked
  local from: Incoming = { conn = conn, deadline = deadline, rest = first }
  local passed = authenticated or function() end
  if protocol == "socks5" then return read_socks(from, terms, passed) end
  return read_connect(from, terms, passed)
end

--- Tells the program why it is refused, where it is owed a reply, and ends
--- what is sent to it ([`Front.close_refused`]). The caller closes `conn`.
function Front.refuse(conn: Net.Conn, protocol: Front.Protocol, why: Front.Refusal, terms: Front.Terms)
  if why.owed then
    local phrase = if why.http == 407 then "Proxy Authentication Required" else why.reason end
    local reply = if protocol == "connect" then Wire.connect_refusal(why.http, phrase, terms.realm) else
      Wire.socks_reply(why.socks) end
    local _ = Front.send(conn, reply, terms.head_ns)
  end
  Front.close_refused(conn)
end

--- Tells the program that its target is reached, waiting at most `ns`:
--- whether it was told. A plain request ([`Front.Asked.forward`]) is not to be.
function Front.accept(conn: Net.Conn, protocol: Front.Protocol, ns: integer): boolean
  return Front.send(conn, if protocol == "connect" then Wire.connect_ok() else Wire.socks_reply("succeeded") end, ns)
end

return Front
