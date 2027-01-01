--- Internal: a stream that several programs read as one file, each byte of it going to one of them
--- ([`cosmic.child.srv`], [`cosmic.net.unix.srv`]).

local Defer = require("cosmic.defer")
local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")

local class SharedStream
  stream: Stream.Reader
  --- Held during a read.
  turn: Poll.Lock

  function read(self, count: integer): (string) | (nil, Failure)
    local held, unheld = self.turn:acquire()
    if held == nil then return nil, unheld end
    local _ <close> = Defer.new(function() self.turn:release() end)
    local got, why = self.stream:read(count)
    if got == nil then return nil, why end
    return if got == false then "" else got end
  end
end

--- A stream that a task reads before anyone asks, so that a reader far away gets in one reply all that came since the last.
local class Ahead is Stream.Reader
  --- What came and was not read yet.
  mut pieces: mut {string}
  mut size: integer
  --- How much of the first piece was read.
  mut from: integer
  --- Whether nothing more comes, and why if the stream failed.
  mut over: boolean
  mut why?: Failure
  came: Poll.Notifier
  left: Poll.Notifier
  mut task?: Poll.Task

  function fill(self, stream: Stream.Reader, most: integer)
    while true do
      while self.size >= most do
        if self.left:wait() == nil then return end
      end
      local got, why = stream:read()
      if got == nil then self.why = why end
      if got == nil or got == false then break end
      self.pieces[#self.pieces + 1] = got
      self.size = self.size + #got
      self.came:notify_all()
    end
    self.over = true
    self.came:notify_all()
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    while self.size == 0 do
      local why = self.why
      if why ~= nil then return nil, why end
      if self.over then return false end
      local woken, unwoken = self.came:wait()
      if woken == nil then return nil, unwoken end
    end
    local most = max_bytes or math.maxinteger
    local first = self.pieces[1]!
    local got = ""
    if #first - self.from >= most then
      -- No more than this piece, so that a small read does not copy all of them.
      got = first:sub(self.from + 1, self.from + most)
      self.from = self.from + #got
      if self.from == #first then
        table.remove(self.pieces, 1)
        self.from = 0
      end
    else
      local all = table.concat(self.pieces):sub(self.from + 1)
      got = all:sub(1, most)
      local rest = all:sub(#got + 1)
      self.pieces, self.from = if rest == "" then {} else { rest } end, 0
    end
    self.size = self.size - #got
    self.left:notify_all()
    return got
  end

  --- Ends the task. The stream stays open.
  function close(self): (true) | (nil, Failure)
    local task = self.task
    if task ~= nil then task:cancel() end
    return true
  end
end

local record shared_stream
  type SharedStream = SharedStream
end

--- Returns `stream` for several readers, in a task of [`Poll.run`].
function shared_stream.new(stream: Stream.Reader): SharedStream
  return { stream = stream, turn = Poll.lock("a stream that programs share, outside a task") }
end

--- Returns a stream with the bytes of `stream`, of which a task reads about `most` ahead until its `close`.
function shared_stream.ahead(stream: Stream.Reader, most: integer): Stream.Reader
  local made: Ahead = { skip = nil, pieces = {}, size = 0, from = 0, over = false, why = nil, came = Poll.notifier(), left = Poll.notifier(), task = nil }
  made.task = Poll.spawn(function() made:fill(stream, most) end)
  return made
end

--- Returns the `read` of one open file ([`Directory.Open`]) of what `stream` returns: a function that returns nil and a
--- Failure while there is none. A program whose read was cut off as its reply came asks again at the same offset, and has the same
--- bytes again.
function shared_stream.reads(stream: function(): (SharedStream) | (nil, Failure)): function(integer, integer): (string) | (nil, Failure)
  -- What came and was not given yet is in `rest`.
  local last, last_at, rest = "", -1, ""
  return function(at: integer, count: integer): (string) | (nil, Failure)
    if at == last_at then rest = last .. rest end
    if rest == "" then
      local from, none = stream()
      if from == nil then return nil, none end
      local got, why = from:read(count)
      if got == nil then return nil, why end
      rest = got
    end
    last, last_at = rest:sub(1, count), at
    rest = rest:sub(count + 1)
    return last
  end
end

return shared_stream
