--- The descriptors a child of [`cosmic.child`] starts with: pipes, /dev/null, a terminal and what the caller gives.

local Mounts = require("internal.cosmic.mounts")
local Sinks = require("cosmic.child.sink")
local sys = require("cosmic.sys")
local raw = require("internal.cosmic.process")
local ChildOptions = require("cosmic.child.options")
local ChildHandle = require("cosmic.child.handle")
local type Options = ChildOptions.Options
local type Pipe = ChildHandle.Pipe

--- The pty [`Child.start_on_pty`] made for one start: its slave, and
--- which of the child's standard streams (0 to 2) are the slave.
local record Pty
  slave: integer
  --- The slave's path.
  name?: string
  streams: {integer:boolean}
end

--- Descriptors this process opened for one start, closed together
--- whatever happens: the child's ends always, ours only on failure.
local record Wiring
  child_ends: mut {integer}
  ours: mut {integer}
  streams: mut {Pipe}
  mut input_fd?: integer
  --- What `input_fd` is fed.
  mut input?: string
  mut feed_fd?: integer
end

local record ChildWiring
  type Options = Options
  type Pipe = Pipe
  type Pty = Pty
  type Wiring = Wiring
end

function ChildWiring.unwire(wiring: Wiring, keep_ours: boolean)
  for _, fd in ipairs(wiring.child_ends) do
    local _, _ = sys.close(fd)
  end
  if not keep_ours then
    for _, fd in ipairs(wiring.ours) do
      local _, _ = sys.close(fd)
    end
  end
end

--- Creates a pipe with the read end in this process and the write end for the child's `child_fd`. Records the stream
--- for the caller to read when `streamed` is true, or for this process to copy to `sink`.
local function capture(wiring: Wiring, child_fd: integer, streamed?: boolean, sink?: integer): integer?, string
  local ends, trouble = sys.pipe()
  if ends == nil then return nil, trouble end
  wiring.child_ends[#wiring.child_ends + 1] = ends.writer
  wiring.ours[#wiring.ours + 1] = ends.reader
  local nonblocking, nonblocking_trouble = sys.set_nonblocking(ends.reader, true)
  if not nonblocking then return nil, nonblocking_trouble end
  local to_file = if sink ~= nil then Sinks.new(sink) else nil end
  wiring.streams[#wiring.streams + 1] = {
    fd = ends.reader, child_fd = child_fd, chunks = {}, queue = {}, size = 0, truncated = false,
    streamed = streamed == true, head = 1, tail = 0, reader_closed = false, consuming = false, sink = to_file,
  }
  return ends.writer, ""
end

local function null(wiring: Wiring, flags: integer): integer?, string
  local fd, trouble = sys.open(Mounts.first("/dev/null"), flags)
  if fd == nil then return nil, trouble end
  wiring.child_ends[#wiring.child_ends + 1] = fd
  return fd, ""
end

--- Returns the descriptor for the child's output `child_fd` according to `how`: a pipe to capture or stream,
--- /dev/null, or a given descriptor. Returns nil and "" to inherit this process's descriptor, or nil and a reason on
--- failure.
local function wire_output(wiring: Wiring, child_fd: integer,
                           how: integer | string): integer?, string
  if how == "capture" or how == "stream" then
    return capture(wiring, child_fd, how == "stream")
  elseif how == "null" then
    return null(wiring, sys.O_WRONLY)
  end
  local mounted = Mounts.now
  local fd = if how is integer then how else child_fd end
  if mounted ~= nil and mounted.holds(fd) then
    -- The child has no such descriptor: it writes a pipe, and a wait on it writes the file.
    local sink, trouble = sys.dup(fd)
    if sink == nil then return nil, trouble end
    wiring.ours[#wiring.ours + 1] = sink
    return capture(wiring, child_fd, false, sink)
  end
  if how is integer then return how, "" end
  return nil, ""
end

--- Resolves the options into the descriptor each child slot copies:
--- nil to inherit, or a descriptor number.
function ChildWiring.wire(opts: Options, wiring: Wiring, pty?: Pty): {integer:integer}?, string
  local slots: mut {integer:integer} = {}
  local stdin = ChildOptions.descriptor(opts.stdin, "stdin", ChildOptions.STDIN_WORDS)
  local input = opts.input
  if input == nil and (pty == nil or pty.streams[0] ~= true) and (stdin == "inherit" or stdin is integer) then
    local mounted = Mounts.now
    local from = if stdin is integer then stdin else 0 end
    if mounted ~= nil and mounted.holds(from) then
      local rest, trouble = mounted.rest(from)
      if rest == nil then return nil, trouble end
      input = rest
    end
  end
  if pty ~= nil and pty.streams[0] == true then
    slots[0] = pty.slave
  elseif input ~= nil or stdin == "stream" then
    local ends, trouble = sys.pipe()
    if ends == nil then return nil, trouble end
    wiring.child_ends[#wiring.child_ends + 1] = ends.reader
    wiring.ours[#wiring.ours + 1] = ends.writer
    slots[0] = ends.reader
    -- A write to a child that has gone fails with EPIPE rather than
    -- ending this process, whoever writes it: this module feeding
    -- `input`, or the caller writing to `h.stdin_stream`.
    local ignored, ignore_trouble = raw.ignore_sigpipe()
    if not ignored then return nil, ignore_trouble end
    local nonblocking, nonblocking_trouble = sys.set_nonblocking(ends.writer, true)
    if not nonblocking then return nil, nonblocking_trouble end
    if input ~= nil then
      wiring.input_fd, wiring.input = ends.writer, input
    else
      wiring.feed_fd = ends.writer
    end
  elseif stdin == "null" then
    local fd, trouble = null(wiring, sys.O_RDONLY)
    if fd == nil then return nil, trouble end
    slots[0] = fd
  elseif stdin is integer then
    slots[0] = stdin
  end
  if pty ~= nil and pty.streams[1] == true then
    slots[1] = pty.slave
  else
    local out, out_trouble = wire_output(wiring, 1, ChildOptions.descriptor(opts.stdout, "stdout", ChildOptions.STDOUT_WORDS))
    if out_trouble ~= "" then return nil, out_trouble end
    if out ~= nil then slots[1] = out end
  end
  if pty ~= nil and pty.streams[2] == true then
    slots[2] = pty.slave
  else
    local stderr = ChildOptions.descriptor(opts.stderr, "stderr", ChildOptions.STDERR_WORDS)
    local mounted = Mounts.now
    local to_out = if opts.stdout is integer then opts.stdout else 1 end
    local to_err = if stderr is integer then stderr else 2 end
    local shared = mounted ~= nil and (stderr is integer or stderr == "inherit") and slots[1] ~= nil and mounted.same(to_out, to_err)
    if stderr == "stdout" or shared then
      slots[2] = slots[1] or 1
    else
      local err, err_trouble = wire_output(wiring, 2, stderr)
      if err_trouble ~= "" then return nil, err_trouble end
      if err ~= nil then slots[2] = err end
    end
  end
  local fds = opts.fds
  if fds ~= nil then
    local numbers: mut {integer} = {}
    for number in pairs(fds) do
      numbers[#numbers + 1] = number
    end
    table.sort(numbers)
    for _, number in ipairs(numbers) do
      local value = fds[number]
      local mounted = Mounts.now
      if value is integer and mounted ~= nil and mounted.holds(value) then
        return nil, "fds[" .. tostring(number) .. "] is a file of a mounted volume, which only this process has open"
      elseif value is integer then
        slots[number] = value
      else
        local fd, trouble = capture(wiring, number)
        if fd == nil then return nil, trouble end
        slots[number] = fd
      end
    end
  end
  return slots, ""
end

return ChildWiring
