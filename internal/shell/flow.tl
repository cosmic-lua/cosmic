--- The bytes that go between the commands of a shell: what they read, what they write, and the pipes that join two that run
--- beside one another as tasks of one [`Poll.run`]. A command that goes on after its reader has gone, or after Ctrl-C, is
--- ended by a [`Flow.Quit`] raised where it reads or writes, which the shell catches.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- How much a pipe holds, and how much is read of a file at a time.
local ROOM <const> = 65536
--- How much is written at once.
local HELD <const> = 16384

--- Ends the command that raises it, with `status`, and says `why` where there is something to say.
local class Quit
  status: integer
  why?: string
  --- Whether it ends the shell too, not the command alone.
  whole: boolean
end

local function quit(status: integer, why?: string): never
  local one: Quit = { status = status, why = why, whole = false }
  error(one, 0)
end

--- Ends the shell that runs here: `exit`, or what it cannot go on after.
local function leave(status: integer, why?: string): never
  local one: Quit = { status = status, why = why, whole = true }
  error(one, 0)
end

--- A wait or a system call that failed ends the command: with nothing said where it was stopped, or its reader has gone.
local function give_up(why: Failure): never
  -- A wait for a program that serves the file says EINTR when it is cancelled.
  if why.kind == "cancelled" or why.errno == sys.EINTR then leave(130) end
  if why.kind == "closed" or why.errno == sys.EPIPE then quit(141) end
  quit(1, why.message)
end

local interface Holder
  flush: function(Holder)
end

--- The outputs in which each task may hold something.
local holding: mut {Coroutine: mut {Holder: boolean}} = setmetatable({}, { __mode = "k" })

--- What a command writes. It holds a little of it until [`Output.flush`], which the shell calls when the command ends, or
--- until its task waits for something to read ([`Flow.rest`]).
local class Output is Holder
  put: function(string): (true) | (nil, Failure)
  mut held: mut {string}
  mut size: integer

  function write(self, text: string)
    if text == "" then return end
    if self.size == 0 then
      local task = coroutine.running()
      local mine = holding[task] or {}
      mine[self] = true
      holding[task] = mine
    end
    self.held[#self.held + 1] = text
    self.size = self.size + #text
    if self.size >= HELD then self:flush() end
  end

  function flush(self)
    if self.size == 0 then return end
    local text = table.concat(self.held)
    self.held = {}
    self.size = 0
    local ok, why = self.put(text)
    if ok == nil then give_up(why) end
  end
end

--- What a command reads. What is taken from the source and not asked for stays, for the next that reads here.
local class Input
  --- The next bytes, or false at the end.
  fill: function(): (string | false) | (nil, Failure)
  mut held: string
  mut at: integer
  mut ended: boolean

  --- Takes more from the source; false once there is none.
  function more(self): boolean
    if self.ended then return false end
    local text, why = self.fill()
    if text == nil then give_up(why) end
    if text == false then
      self.ended = true
      return false
    end
    self.held = if self.at > #self.held then text else self.held:sub(self.at) .. text end
    self.at = 1
    return true
  end

  --- Takes at least `count` bytes more from the source, and keeps them behind what is held; false once there is none.
  function grow(self, count: integer): boolean
    local parts: mut {string} = { self.held:sub(self.at) }
    local size = 0
    while size < count and not self.ended do
      local text, why = self.fill()
      if text == nil then give_up(why) end
      if text == false then
        self.ended = true
      else
        parts[#parts + 1] = text
        size = size + #text
      end
    end
    self.held = table.concat(parts)
    self.at = 1
    return size > 0
  end

  --- Whatever comes next, or false at the end.
  function read(self): string | false
    while self.at > #self.held do
      if not self:more() then return false end
    end
    local text = if self.at == 1 then self.held else self.held:sub(self.at) end
    self.held = ""
    self.at = 1
    return text
  end

  --- Up to `count` bytes, fewer only at the end.
  function take(self, count: integer): string
    local parts: mut {string} = {}
    local left = count
    while left > 0 do
      local text = self:read()
      if text == false then break end
      if #text > left then
        self.held = text
        self.at = left + 1
        text = text:sub(1, left)
      end
      parts[#parts + 1] = text
      left = left - #text
    end
    return table.concat(parts)
  end

  --- The text up to `mark`, and whether the mark was there; false at the end.
  function upto(self, mark: string): string | false, boolean
    local stop = self.held:find(mark, self.at, true)
    if stop ~= nil then
      local text = self.held:sub(self.at, stop - 1)
      self.at = stop + #mark
      return text, true
    end
    local parts: mut {string} = {}
    while true do
      if self.at <= #self.held then parts[#parts + 1] = self.held:sub(self.at) end
      self.held = ""
      self.at = 1
      if not self:more() then
        if #parts == 0 then return false, false end
        return table.concat(parts), false
      end
      stop = self.held:find(mark, 1, true)
      if stop ~= nil then
        parts[#parts + 1] = self.held:sub(1, stop - 1)
        self.at = stop + #mark
        return table.concat(parts), true
      end
    end
  end

  --- Gives back `text`, which was taken last, to whoever reads next.
  function back(self, text: string)
    if text == "" then return end
    self.held = text .. self.held:sub(self.at)
    self.at = 1
  end

  --- The next line without its end, and whether it had one; false at the end.
  function line(self): string | false, boolean
    return self:upto("\n")
  end

  function all(self): string
    local parts: mut {string} = {}
    while true do
      local text = self:read()
      if text == false then return table.concat(parts) end
      parts[#parts + 1] = text
    end
  end
end

--- A descriptor of the shell's: what several commands may share, let go once the last of them has.
local class Open
  input?: Input
  output?: Output
  --- The descriptor of the system it stands for, for a program that is given it as it is.
  fd?: integer
  --- Closes it, and says why what was written there may not all be kept.
  release?: function(): Failure?
  mut users: integer
  --- What `release` said.
  mut lost?: Failure

  function hold(self): Open
    self.users = self.users + 1
    return self
  end

  function drop(self)
    self.users = self.users - 1
    if self.users > 0 or self.release == nil then return end
    self.lost = self.release()
    -- What was read ahead of it is of no use to anyone.
    if self.input ~= nil then self.input.held, self.input.at = "", 1 end
    -- What a command that failed had still to write is not written by the next one, when its descriptor may be another's.
    if self.output ~= nil then self.output.held, self.output.size = {}, 0 end
  end
end

--- The two ends of a pipe.
local record Pipe
  from: Open
  to: Open
end

--- Hands on what the task that runs now has written and still holds, before it waits for more to read: so what comes out of
--- `tail -f log | grep word` is there as soon as it can be.
local function rest()
  local task = coroutine.running()
  local mine = holding[task]
  if mine == nil then return end
  for output in pairs(mine) do
    mine[output] = nil
    output:flush()
  end
end

local record Flow
  type Pipe = Pipe
  type Quit = Quit
  type Input = Input
  type Output = Output
  type Open = Open
  quit: function(status: integer, why?: string): never
  leave: function(status: integer, why?: string): never
  give_up: function(Failure): never
  rest: function()
end

--- What `trouble`, which a command raised, ended it with, or nil where it is an error.
function Flow.quit_of(trouble: any): Quit?
  if trouble is Quit then return trouble end
  return nil
end

--- Starts a task of `body` that a [`Flow.Quit`] ends, which `ended` is given.
function Flow.spawn(body: function(), ended?: function(Flow.Quit)): Poll.Task
  return Poll.spawn(function()
    local ok, trouble = pcall(body)
    if ok then return end
    local quit_by = Flow.quit_of(trouble)
    if quit_by == nil then error(trouble, 0) end
    if ended ~= nil then ended(quit_by) end
  end)
end

Flow.quit = quit
Flow.leave = leave
Flow.give_up = give_up
Flow.rest = rest

--- What Ctrl-C ends a command with.
function Flow.stopped(): Flow.Quit
  return { status = 130, why = nil, whole = true }
end

function Flow.input(fill: function(): (string | false) | (nil, Failure)): Flow.Input
  return { fill = fill, held = "", at = 1, ended = false }
end

--- An input that holds `text`.
function Flow.text(text: string): Flow.Input
  local left: string | false = if text == "" then false else text end
  return Flow.input(function(): (string | false) | (nil, Failure)
    local now = left
    left = false
    return now
  end)
end

function Flow.output(put: function(string): (true) | (nil, Failure)): Flow.Output
  return { put = put, held = {}, size = 0 }
end

function Flow.reader(input: Flow.Input, fd?: integer, release?: function(): Failure?): Flow.Open
  return { input = input, output = nil, fd = fd, release = release, users = 1, lost = nil }
end

function Flow.writer(output: Flow.Output, fd?: integer, release?: function(): Failure?): Flow.Open
  return { input = nil, output = output, fd = fd, release = release, users = 1, lost = nil }
end

--- One read and written both ways.
function Flow.both(input: Flow.Input, output: Flow.Output, fd?: integer, release?: function(): Failure?): Flow.Open
  return { input = input, output = output, fd = fd, release = release, users = 1, lost = nil }
end

--- An open file for reading, closed when it is let go.
function Flow.read_file(read: function(integer): (string | false) | (nil, Failure), fd?: integer, release?: function(): Failure?): Flow.Open
  return Flow.reader(Flow.input(function(): (string | false) | (nil, Failure) return read(ROOM) end), fd, release)
end

local function unread_pipe(): nil, Failure
  return nil, Failure.closed("nothing reads this pipe")
end

--- The two ends of a new pipe. One that writes waits while it is full, and one that reads while it is empty.
function Flow.pipe(): Flow.Pipe
  local parts: mut {string} = {}
  local first = 1
  local size = 0
  local unread, unwritten = false, false
  local come, gone = Poll.notifier(), Poll.notifier()
  local function fill(): (string | false) | (nil, Failure)
    while size == 0 do
      if unwritten then return false end
      rest()
      -- The one that writes may have gone on meanwhile.
      if size == 0 and not unwritten then
        local ok, why = come:wait()
        if ok == nil then return nil, why end
      end
    end
    local text = table.concat(parts, "", first)
    parts, first, size = {}, 1, 0
    gone:notify_all()
    return text
  end
  local function put(text: string): (true) | (nil, Failure)
    while size >= ROOM and not unread do
      local ok, why = gone:wait()
      if ok == nil then return nil, why end
    end
    if unread then return unread_pipe() end
    parts[#parts + 1] = text
    size = size + #text
    come:notify_all()
    return true
  end
  local from = Flow.reader(Flow.input(fill), nil, function(): Failure?
    unread = true
    gone:notify_all()
    return nil
  end)
  local to = Flow.writer(Flow.output(put), nil, function(): Failure?
    unwritten = true
    come:notify_all()
    return nil
  end)
  return { from = from, to = to }
end

local last_turn = 0

--- Lets the other tasks run, and Ctrl-C be seen, where a while has passed since they last did. For a loop that may not wait.
function Flow.breathe()
  local now = Clock.monotonic_ns()
  if now - last_turn < 20000000 then return end
  local ok, why = Clock.sleep(0)
  last_turn = Clock.monotonic_ns()
  if ok == nil then give_up(why) end
end

return Flow
