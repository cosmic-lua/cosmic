--- The network of a program in a web page. A page has no sockets: its host (core/wasm/host.mjs) opens a stream where the
--- program opens `/dev/url/<url>`, and the page says what each URL leads to. [`cosmic.net`] and [`cosmic.http`] ask for these
--- kinds, so a program that dials or fetches runs there as it is:
---
--- - `tcp:<host>:<port>`, a connection to a machine the page can reach;
--- - `tls:<host>:<port>`, one whose TLS is the page's, which takes HTTP/1.1 requests in the clear and has the browser make
---   them: the browser's own checks of the certificate and its rules for other origins hold;
--- - `run:<id>:<words>` and `out:<id>`, this program run again ([`Pages.run`]);
--- - `unix:<path>`, a service of the page at the path a daemon's socket has elsewhere.

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local raw_socket = require("internal.cosmic.socket")
local sys = require("cosmic.sys")

--- One stream of the page's, which [`Connection.over`] carries.
local class PageStream is Connection.Carrier
  fd: integer
  --- What it leads to.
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
      if errno ~= sys.EAGAIN then return nil, Failure.new(self.url .. ": " .. why) end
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
        return nil, Failure.new(self.url .. ": " .. why)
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
    if not ok then return nil, Failure.new(why) end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  --- The page closes both directions or neither, so one alone stays as it is.
  function shutdown(self, _: Stream.Shutdown): (true) | (nil, Failure)
    return true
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

  function gone(self): boolean
    return not self.open
  end

  function wait_gone(self, timeout_ns?: integer): (true) | (nil, Failure)
    -- The stream says so to a read alone.
    if not self.open then return true end
    local ok, why = Clock.sleep(timeout_ns or Clock.seconds(3600))
    if ok == nil then return nil, why end
    return nil, Failure.timeout(self.url)
  end
end

local record Pages
  type PageStream = PageStream
end

local running, _ = sys.uname()
local here = running ~= nil and running.sysname == "wasi"

--- Whether this program runs in a page.
function Pages.here(): boolean
  return here
end

--- The stream `url` leads to.
function Pages.open(url: string): (PageStream) | (nil, Failure)
  local fd, why = sys.open("/dev/url/" .. url, sys.O_RDWR | sys.O_NONBLOCK, 0)
  if fd == nil then return nil, Failure.new(url .. ": " .. why) end
  return { fd = fd, url = url, open = true, limit = nil, skip = nil }
end

--- A connection by the stream of `url`.
function Pages.connect(url: string): (Connection.Conn) | (nil, Failure)
  local stream, why = Pages.open(url)
  if stream == nil then return nil, why end
  return Connection.over(stream)
end

--- How many programs this one started.
local started: mut {string: integer} = { count = 0 }

--- Has the page run this program again, as an instance of its own, with the words `argv`: the stream of its standard input and
--- of what it writes to `page:answers`, and the stream of what it prints. Closing the first ends it.
function Pages.run(argv: {string}): (PageStream, PageStream) | (nil, Failure)
  started["count"] = (started["count"] or 0) + 1
  local id = tostring(started["count"])
  local words, why = Json.encode(Json.array(argv))
  if words == nil then return nil, why end
  local talk, talk_why = Pages.open("run:" .. id .. ":" .. words)
  if talk == nil then return nil, talk_why end
  local output, output_why = Pages.open("out:" .. id)
  if output == nil then
    local _, _ = talk:close()
    return nil, output_why
  end
  return talk, output
end

return Pages
