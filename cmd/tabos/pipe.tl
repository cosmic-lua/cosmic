--- A stream of bytes that JavaScript carries: a WebSocket, or the stream between this program and
--- its page. The host opens one where a program opens `/dev/url/<url>`.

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
  --- Never present.
  skip?: function(Pipe, n: integer): (true) | (nil, Failure)

  function set_timeout(self, timeout_ns: integer?)
    self.limit = timeout_ns
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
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
  local pipe: Pipe = { from = fd, to = fd, open = true, limit = nil, skip = nil }
  return pipe
end

--- The stream to the page: standard input and output in a terminal, where no page is.
function Pipes.page(): Pipe, boolean
  local pipe = Pipes.open("page:")
  if pipe ~= nil then return pipe, true end
  local plain: Pipe = { from = 0, to = 1, open = true, limit = nil, skip = nil }
  return plain, false
end

--- Opens a WebSocket at `url` as [`cosmic.tailnet`] asks for one.
function Pipes.web_socket(url: string, protocols: {string}): (Stream.Duplex) | (nil, Failure)
  return Pipes.open(url .. "#" .. table.concat(protocols, ","))
end

return Pipes
