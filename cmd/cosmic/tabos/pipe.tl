--- A stream of bytes that JavaScript carries: a WebSocket, or the stream between this program and
--- its page. The host opens one where a program opens `/dev/url/<url>`.

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

--- One such stream.
local class Pipe is Stream.Duplex
  --- Its descriptors: the same one twice, but for a program run in a terminal.
  from: integer
  to: integer
  mut open: boolean
  mut limit?: integer
  --- What came before the first read asked, "" for nothing.
  mut early: string
  --- Never present.
  skip?: function(Pipe, n: integer): (true) | (nil, Failure)

  function set_timeout(self, timeout_ns: integer?)
    self.limit = timeout_ns
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.early ~= "" then
      local most = max_bytes or #self.early
      local data = self.early:sub(1, most)
      self.early = self.early:sub(most + 1)
      return data
    end
    while self.open do
      local data, why, errno = sys.read(self.from, max_bytes or 65536)
      if data == "" then return false end
      if data ~= nil then return data end
      if errno ~= sys.EAGAIN then return nil, Failure.new(why) end
      local ok, late = Poll.readable(self.from, self.limit)
      if ok == nil then return nil, late end
    end
    return nil, Failure.new("the stream is closed")
  end

  function write(self, data: string): (true) | (nil, Failure)
    local at = 1
    while self.open do
      if at > #data then return true end
      local sent, why, errno = sys.write(self.to, data, at)
      if sent ~= nil then
        at = at + sent
      elseif errno ~= sys.EAGAIN then
        return nil, Failure.new(why)
      else
        local ok, late = Poll.writable(self.to, self.limit)
        if ok == nil then return nil, late end
      end
    end
    return nil, Failure.new("the stream is closed")
  end

  function close(self): (true) | (nil, Failure)
    if not self.open then return true end
    self.open = false
    Poll.closing(self.from)
    local ok, why = sys.close(self.from)
    if not ok then return nil, Failure.new(why) end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end

  --- Neither kind of stream closes one direction alone.
  function shutdown(self, _how: Stream.Shutdown): (true) | (nil, Failure)
    return self:close()
  end
end

local record Pipes
  type Pipe = Pipe
end

--- Opens `url`.
function Pipes.open(url: string): (Pipe) | (nil, Failure)
  local fd, why = sys.open("/dev/url/" .. url, sys.O_RDWR | sys.O_NONBLOCK, 0)
  if fd == nil then return nil, Failure.new(why) end
  local pipe: Pipe = { from = fd, to = fd, open = true, early = "", limit = nil, skip = nil }
  return pipe
end

--- The stream to the page: standard input and output in a terminal, where no page is.
function Pipes.page(): Pipe, boolean
  local pipe = Pipes.open("page:")
  if pipe ~= nil then return pipe, true end
  local plain: Pipe = { from = 0, to = 1, open = true, early = "", limit = nil, skip = nil }
  return plain, false
end

--- Opens a WebSocket at `url` as [`cosmic.tailnet`] asks for one.
function Pipes.web_socket(url: string, protocols: {string}): (Stream.Duplex) | (nil, Failure)
  return Pipes.open(url .. "#" .. table.concat(protocols, ","))
end

--- [`web_socket`], once the other side has taken it: nil and why where that takes more than `timeout_ns`, or it refuses.
function Pipes.taken_web_socket(url: string, protocols: {string}, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
  local pipe, why = Pipes.open(url .. "#" .. table.concat(protocols, ","))
  if pipe == nil then return nil, why end
  local held: Pipe? = pipe
  local _ <close> = Defer.new(function()
    local left = held
    if left ~= nil then local _, _ = left:close() end
  end)
  -- It takes bytes once it is open, and also once it has failed, which a read then tells.
  local ok, late = Poll.writable(pipe.from, timeout_ns)
  if ok == nil then return nil, late end
  local data, refused, errno = sys.read(pipe.from, 65536)
  if data == "" then return nil, Failure.closed("it was closed at once") end
  if data == nil and errno ~= sys.EAGAIN then return nil, Failure.new(refused) end
  pipe.early = data or ""
  held = nil
  return pipe
end

return Pipes
