--- The network of a program in a web page. A page has no sockets: its host (core/wasm/host.mjs) opens a stream where the
--- program opens `/dev/url/<url>`, and the page says what each URL leads to. [`cosmic.net`] and [`cosmic.http`] ask for these
--- kinds, so a program that dials or fetches runs there as it is:
---
--- - `tcp:<host>:<port>`, a connection to a machine the page can reach;
--- - `tls:<host>:<port>`, one whose TLS is the page's, for the requests of [`cosmic.http`] alone: it takes HTTP/1.1 requests in the clear and
---   has the browser make them, so the browser's own checks of the certificate, its redirects and its rules for other
---   origins hold;
--- - `listen:<host>:<port>:<backlog>`, a port of the page's own loopback to listen at, 0 for one the page picks: it is
---   readable while a connection waits, what it reads is the port, and `accept:<port>` takes the connection. A program of the
---   page reaches it by `tcp:` and a loopback address, and the page itself by the host's `connect`;
--- - `unix:<path>`, a service of the page at the path a daemon's socket has elsewhere. The socket file of a program of the page
---   is no such path: it is a file that names a port of the loopback ([`Pages.listen_at`]);
--- - `hidden:`, open while the terminal of the program shows nothing of what is typed ([`internal.cosmic.unseen`]); refused
---   where the program reads no terminal;
--- - `ws:` and `wss:` URLs, a WebSocket of the browser's, whose subprotocols stand after a `#`.
---
--- The native host (core/native), where a program is WebAssembly too, has the first of these and the loopback, and no `tls:`,
--- `ws:` or `wss:`; its answer to `native:` is EEXIST. A program there has its own TLS and WebSockets over `tcp:`.
---
--- A host that is an IPv6 address is in brackets. The page makes a connection as it likes and may ask the person first, so it is
--- the page that holds a host to an address. A stream stays open until it is
--- closed or the program ends.

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Mounts = require("internal.cosmic.mounts")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local type Stream = require("cosmic.stream")
local Wasm = require("internal.cosmic.wasm")
local raw_socket = require("internal.cosmic.socket")
local sys = require("cosmic.sys")

--- How often [`PageStream.wait_gone`] looks.
local LOOK_NS <const> = Clock.ms(100)

--- One stream of the page's, which [`Connection.over`] carries.
local class PageStream is Connection.Carrier
  fd: integer
  --- What it leads to, up to a query, a `#` or a `{`: what follows may hold a token.
  url: string
  mut open: boolean
  mut limit?: integer
  skip?: function(PageStream, n: integer): (true) | (nil, Failure)

  function set_timeout(self, timeout_ns: integer?)
    self.limit = timeout_ns
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while self.open do
      local data, why, errno = sys.read(self.fd, max_bytes or 65536)
      if data == "" then return false end
      if data ~= nil then return data end
      if errno ~= sys.EAGAIN then return nil, Failure.of_errno(errno, self.url .. ": " .. why) end
      local ok, late = Poll.readable(self.fd, self.limit)
      if ok == nil then return nil, late end
    end
    return nil, Failure.new("the connection is closed")
  end

  function write(self, data: string): (true) | (nil, Failure)
    local at = 1
    while self.open do
      if at > #data then return true end
      local sent, why, errno = sys.write(self.fd, data, at)
      if sent ~= nil then
        at = at + sent
      elseif errno ~= sys.EAGAIN then
        return nil, Failure.of_errno(errno, self.url .. ": " .. why)
      else
        local ok, late = Poll.writable(self.fd, self.limit)
        if ok == nil then return nil, late end
      end
    end
    return nil, Failure.new("the connection is closed")
  end

  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    Poll.closing(self.fd)
    local ok, why = sys.close(self.fd)
    if not ok then return nil, Failure.new(self.url .. ": " .. why) end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  function shutdown(self, _: Stream.Shutdown): (true) | (nil, Failure)
    return nil, Failure.of_errno(sys.ENOSYS, self.url .. ": a page closes both directions or neither")
  end

  function peer(self): (raw_socket.Address) | (nil, Failure)
    return nil, Failure.new(self.url .. " has no address here")
  end

  function address(self): (raw_socket.Address) | (nil, Failure)
    return nil, Failure.new(self.url .. " has no address here")
  end

  function peer_user(self): (integer) | (nil, Failure)
    return nil, Failure.new(self.url .. " has no user here")
  end

  function peer_process(self): (integer) | (nil, Failure)
    return nil, Failure.new(self.url .. " has no process here")
  end

  --- What poll(2) says happened to it.
  function state(self): integer
    if not self.open then return sys.POLLHUP end
    local happened, _ = sys.poll({ self.fd }, { sys.POLLIN | sys.POLLOUT }, 0)
    return if happened ~= nil then happened[1] or 0 else 0 end
  end

  function gone(self): boolean
    return (self:state() & (sys.POLLHUP | sys.POLLERR)) ~= 0
  end

  function wait_gone(self, timeout_ns?: integer): (true) | (nil, Failure)
    local ends = if timeout_ns ~= nil then Clock.monotonic_ns() + timeout_ns else nil end
    -- What is there to read would end a wait for the end, so this looks now and then.
    while not self:gone() do
      local left = if ends ~= nil then ends - Clock.monotonic_ns() else LOOK_NS end
      if left <= 0 then return nil, Failure.timeout(self.url .. ": timed out") end
      local ok, why = Clock.sleep(math.min(left, LOOK_NS))
      if ok == nil then return nil, why end
    end
    return true
  end
end

--- The connections whose TLS the browser does.
local secured: mut {Connection.Conn: boolean} = setmetatable({}, { __mode = "k" })

local record Pages
  type PageStream = PageStream

  --- True in a web page, where TLS and WebSockets are the browser's; false in the native host.
  browser: boolean

  --- Opens a WebSocket to a `wss://` or `ws://` URL, offering `protocols`, as a stream of bytes: what each binary message
  --- holds, in order, with no mark of where one ends. It is open once this returns, and has `within_ns` to become so. Nil
  --- where [`Pages.browser`] is false, as a program then dials itself; a test may set its own.
  mut web_socket?: function(url: string, protocols: {string}, within_ns: integer): (Stream.Duplex) | (nil, Failure)
end

--- The stream `url` leads to, which the page may not have opened yet.
function Pages.open(url: string): (PageStream) | (nil, Failure)
  local fd, why, errno = sys.open(Mounts.first("/dev/url/" .. url), sys.O_RDWR | sys.O_NONBLOCK, 0)
  local named = url:match("^[^?#{]*") or ""
  if fd == nil then return nil, Failure.of_errno(errno, named .. ": " .. why) end
  return { fd = fd, url = named, open = true, limit = nil, skip = nil }
end

--- A connection by the stream of `url`, once the page has made it, which it is given `within_ns` for, nil for no limit.
--- `timeout_ns` is the connection's own, of each wait after.
function Pages.connect(url: string, within_ns?: integer, timeout_ns?: integer): (Connection.Conn) | (nil, Failure)
  local stream, why = Pages.open(url)
  if stream == nil then return nil, why end
  local waiting = true
  -- Also where the task is killed as it waits.
  local _ <close> = Defer.new(function()
    if waiting then local _, _ = stream:close() end
  end)
  local made, late = Poll.writable(stream.fd, within_ns)
  -- One with something to read was made, and lost after.
  if made ~= nil and (stream:state() & (sys.POLLERR | sys.POLLIN)) == sys.POLLERR then
    -- A read says which.
    local _, refused = stream:read(1)
    made, late = nil, refused or Failure.new(stream.url .. ": refused")
  end
  if made == nil then
    local why_not = late!
    return nil, if why_not.kind == "timeout" then Failure.timeout(stream.url .. ": timed out") else why_not end
  end
  waiting = false
  local conn = Connection.over(stream, nil, timeout_ns, nil, stream.fd)
  if url:sub(1, 4) == "tls:" then secured[conn] = true end
  return conn
end

--- Returns true if the browser does the TLS of `conn`, so that a program writes to it without.
function Pages.secured(conn: Connection.Conn): boolean
  return secured[conn] == true
end

--- Returns true if this program is in a web page, and false if it is no WebAssembly or in the native host, which says so.
local function in_browser(): boolean
  if not Wasm.here then return false end
  local _, why = Pages.open("native:")
  return why == nil or why.errno ~= sys.EEXIST
end

Pages.browser = in_browser()

if Pages.browser then
  Pages.web_socket = function(url: string, protocols: {string}, within_ns: integer): (Stream.Duplex) | (nil, Failure)
    return Pages.connect(url .. "#" .. table.concat(protocols, ","), within_ns)
  end
end

--- Listens at `port` of the page's loopback, and gives the descriptor to wait on, and the port.
function Pages.listen(host: string, port: integer, backlog: integer): (integer, integer) | (nil, Failure)
  local where = Ip.authority(host, port)
  local fd, why, errno = sys.open(Mounts.first("/dev/url/listen:" .. where .. ":" .. tostring(backlog)), sys.O_RDWR | sys.O_NONBLOCK, 0)
  if fd == nil then return nil, Failure.of_errno(errno, where .. ": " .. why) end
  local taken, _ = sys.read(fd, 16)
  local got = if taken ~= nil then math.tointeger(tonumber(taken)) else nil end
  if got == nil then
    local _, _ = sys.close(fd)
    return nil, Failure.new(where .. ": the page named no port")
  end
  return fd, got
end

--- The next connection to the listener at `address`, which has `port` of the page's loopback; a [`Failure`] with EAGAIN
--- where none waits.
function Pages.accept(port: integer, address: raw_socket.Address, timeout_ns?: integer): (Connection.Conn) | (nil, Failure)
  local stream, why = Pages.open("accept:" .. tostring(port))
  if stream == nil then return nil, why end
  -- Whoever connects is in this page, and has no address of its own.
  local peer: raw_socket.Address = if address.kind == "tcp" then { kind = "tcp", host = "127.0.0.1", port = 0 } else { kind = "unix", path = "" } end
  return Connection.over(stream, address, timeout_ns, peer, stream.fd)
end

--- Says what a socket file of a program is: these words, the port and a newline are all that is in it.
local SOCKET_FILE <const> = "listens at port "

--- The port of the listener whose file is at `path`, or nil and an errno: ENOTSOCK if something else is there.
function Pages.port_at(path: string): (integer) | (nil, integer)
  local there, _, missing = sys.stat(path)
  if there == nil then return nil, missing end
  if there.kind ~= "file" or there.size > 64 then return nil, raw_socket.ENOTSOCK end
  local fd, _, unread = sys.open(path, sys.O_RDONLY)
  if fd == nil then return nil, unread end
  local text, _, errno = sys.read(fd, 64)
  local _, _ = sys.close(fd)
  if text == nil then return nil, errno end
  local port = if text:sub(1, #SOCKET_FILE) == SOCKET_FILE then math.tointeger(tonumber(text:sub(#SOCKET_FILE + 1))) else nil end
  if port == nil then return nil, raw_socket.ENOTSOCK end
  return port
end

--- Listens at a file that this makes at `path`, and gives the descriptor to wait on, and the port. The port is past those
--- that an address can name, and is drawn by chance, so a file that a program left behind leads to no other listener.
function Pages.listen_at(path: string, backlog: integer, mode?: integer): (integer, integer) | (nil, Failure)
  local drawn, undrawn = Rand.entropy(4)
  if drawn == nil then return nil, undrawn end
  local fd, port = Pages.listen("127.0.0.1", (string.unpack("<I4", drawn) & 0x7fffffff) | (1 << 16), backlog)
  if fd == nil then return nil, port end
  local file, why, errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, mode or 0x1ff)
  if file ~= nil then
    local written, unwritten, number = sys.write(file, SOCKET_FILE .. tostring(port) .. "\n")
    local _, _ = sys.close(file)
    if written ~= nil then return fd, port end
    why, errno = unwritten, number
    local _, _ = sys.unlink(path)
  end
  local _, _ = sys.close(fd)
  return nil, Failure.of_errno(errno, why)
end

--- Removes the file at `path`, unless it is no longer that of the listener at `port`.
function Pages.forget(path: string, port: integer)
  local there, _ = sys.lstat(path)
  -- A link that has the name is somebody else's.
  if there ~= nil and there.kind == "file" and Pages.port_at(path) == port then
    local _, _ = sys.unlink(path)
  end
end

return Pages
