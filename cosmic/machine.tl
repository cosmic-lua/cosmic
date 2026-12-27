--- A cosmic machine runs programs that a client starts and speaks with by messages, wherever the machine runs. This
--- module is the kernel of one. [`Machine.serve`] reads requests from one stream and writes events to another, one
--- JSON object per line, so a client needs only a pipe. The program `cosmic machine` uses its standard streams for
--- them, in a web page as in a terminal.
---
--- A program is `cosmic` with words, such as `{"check", "a.tl"}` or `{"sh", "-i"}` for a shell that starts other
--- programs itself. The client gives each program an `id`, and may reuse that `id` once the program has ended.
---
--- A request ([`Machine.Request`]) has the `id` and one action:
---
---     {"id": "1", "start": {"words": ["sh", "-i"], "terminal": true}}
---     {"id": "1", "input": "bHMK"}
---     {"id": "1", "signal": 2}
---     {"id": "1", "eof": true}
---
--- and an event ([`Machine.Event`]) has the `id` and one thing that happened, ending with the program's `exit`:
---
---     {"id": "1", "output": "YS50bAo=", "fd": 1}
---     {"id": "1", "exit": 0}
---     {"id": "1", "error": "start names no program"}
---
--- Bytes are base64-encoded, because a program may write any byte. Programs run in the machine's directory and with
--- its environment. The machine ends when its request stream ends. All running programs end with the machine, except
--- processes left in the background by a shell on this computer.

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")

local record Machine
  --- A program to start.
  record Start
    --- The words after `cosmic`.
    words: {string}
    --- The directory that it starts in; nil for the machine's own.
    cwd?: string
    --- Variables beside those of the machine, or in their place.
    env?: {string: string}
    --- Whether a person reads what it writes: its two outputs are then one, in the order that they were written, with `fd` 1.
    terminal?: boolean
  end

  --- What a client asks of the program `id`; one of the other fields is set. Requests for a program that has ended
  --- are ignored, because the client may not know it has ended yet.
  record Request
    --- The client's name for the program.
    id: string
    --- Starts the program.
    start?: Machine.Start
    --- Bytes for its standard input, in base64.
    input?: string
    --- Ends its standard input.
    eof?: boolean
    --- The number of a signal to send to the program and its foreground process, such as 2 for Ctrl-C.
    signal?: integer
  end

  --- What happened to the program `id`: one of `output`, `exit` and `error` is there.
  record Event
    --- The client's name for the program; "" for a request that could not be read.
    id: string
    --- Bytes that it wrote, in base64.
    output?: string
    --- Where it wrote them: 1 for the standard output, 2 for the standard error.
    fd?: integer
    --- The exit status when the program ends, or 128 plus the number of the signal that ended it.
    exit?: integer
    --- Why a request was refused. When a start request is refused, the program's `exit` follows, except when a
    --- program with that `id` is already running.
    error?: string
  end
end

local REQUEST <const> = Shape.record_of("Machine.Request")

--- Maximum bytes buffered per output for a client that stops reading, beyond what is already in flight. This holds
--- back a flooding program so a signal takes effect soon.
local AHEAD <const> = 1 << 16

--- The exit status of a program that cannot start, as in a shell.
local CANNOT_START <const> = 126

--- A running program.
local record Running
  child: Child.Handle
  --- Input waiting for the program to read. It buffers all incoming data so a signal still reaches a program that
  --- does not read.
  input: Channel.Queue<string>
  --- The task that reports the program's events until it ends.
  mut telling?: Poll.Task
end

--- Calls `asks` and returns its result, turning any raised error into a failure so a client mistake does not stop the
--- machine.
local function tried(asks: function(): (true) | (nil, Failure)): (true) | (nil, Failure)
  local troubles: mut {Failure} = {}
  local ran, raised = pcall(function()
    local done, why = asks()
    if done == nil then troubles[#troubles + 1] = why end
  end)
  if not ran then return nil, Failure.new(tostring(raised)) end
  local trouble = troubles[1]
  if trouble ~= nil then return nil, trouble end
  return true
end

local class Kernel
  output: Stream.Writer
  --- Held while writing an output line.
  turn: Poll.Lock
  running: mut {string: Running}
  --- The task that reports the last refused request, after earlier ones.
  mut refusing?: Poll.Task

  function tell(self, event: Machine.Event)
    local text = assert(Json.encode_any(event))
    if self.turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- A disconnected client ends the request stream too.
    local _, _ = self.output:write(text .. "\n")
  end

  --- Reports everything program `id` writes to `fd` until the stream ends.
  function follow(self, id: string, fd: integer, stream: Stream.Reader)
    while true do
      local bytes = stream:read()
      if bytes == nil or bytes == false then return end
      self:tell({ id = id, output = Codec.base64(bytes), fd = fd })
    end
  end

  --- Reports why a request was refused without blocking, so incoming requests keep being read.
  function refuse(self, id: string, why: Failure, exit?: integer)
    self.refusing = Poll.spawn(function()
      self:tell({ id = id, error = why.message })
      if exit ~= nil then self:tell({ id = id, exit = exit }) end
    end)
  end

  function start(self, id: string, start: Machine.Start): (true) | (nil, Failure)
    if #start.words == 0 then return nil, Failure.new("start names no program") end
    local env = Env.all()
    for name, value in pairs(start.env or {}) do
      env[name] = value
    end
    local argv, own_env, fds = Proc.relaunch_command(start.words, env, nil, false)
    if argv == nil then return nil, own_env end
    local terminal = start.terminal == true
    local child, why = Child.start(argv, {
      env = own_env, fds = fds, cwd = start.cwd, timeout_ns = Child.FOREVER, ends_with_parent = true, capture_limit = AHEAD,
      stdin = "stream", stdout = "stream", stderr = if terminal then "stdout" else "stream" end,
    })
    if child == nil then return nil, why end
    local one: Running = { child = child, input = Channel.new({ capacity = math.maxinteger }), telling = nil }
    self.running[id] = one
    one.telling = Poll.spawn(function() self:attend(id, one) end)
    return true
  end

  --- Feeds input to the program, reports its output, and reports how it exits.
  function attend(self, id: string, one: Running)
    local child <close> = one.child
    local feeding = Poll.spawn(function()
      local stdin = assert(child.stdin_stream)
      while true do
        local bytes = one.input:receive()
        if bytes == nil or bytes == false then break end
        if stdin:write(bytes) == nil then break end
      end
      local _, _ = stdin:close()
    end)
    local stdout, stderr = assert(child.stdout_stream), child.stderr_stream
    local told: mut {Poll.Task} = { Poll.spawn(function() self:follow(id, 1, stdout) end) }
    if stderr ~= nil then
      told[#told + 1] = Poll.spawn(function() self:follow(id, 2, stderr) end)
    end
    local result, why = child:wait()
    feeding:cancel()
    one.input:close()
    for _, task in ipairs(told) do
      local _, _ = task:join()
    end
    self.running[id] = nil
    if result == nil then
      self:tell({ id = id, error = why.message })
      self:tell({ id = id, exit = 1 })
    else
      self:tell({ id = id, exit = Child.shell_status(result) })
    end
  end

  function take(self, request: Machine.Request): (true) | (nil, Failure)
    local start, input, signal, eof = request.start, request.input, request.signal, request.eof
    local one = self.running[request.id]
    local asked = 0
    for _, there in ipairs({ start ~= nil, input ~= nil, signal ~= nil, eof == true }) do
      if there then asked = asked + 1 end
    end
    if asked ~= 1 then
      return nil, Failure.new("a request has one of start, input, signal and eof")
    end
    if start ~= nil then
      if one ~= nil then return nil, Failure.new("a program with this id is already running") end
      local started, why = tried(function(): (true) | (nil, Failure)
        return self:start(request.id, start)
      end)
      if started == nil then self:refuse(request.id, why, CANNOT_START) end
    elseif input ~= nil then
      local bytes, why = Codec.unbase64(input)
      if bytes == nil then return nil, why end
      if one ~= nil then local _, _ = one.input:send(bytes) end
    elseif signal ~= nil then
      -- A program that has just ended receives no signal.
      if one ~= nil then
        return tried(function(): (true) | (nil, Failure)
          local _, _ = one.child:stop(signal)
          return true
        end)
      end
    elseif one ~= nil then
      one.input:close()
    end
    return true
  end
end

--- Waits until `task` ends, if it is not nil.
local function ended(task?: Poll.Task)
  if task ~= nil then
    local _, _ = task:join()
  end
end

--- Serves requests from `input` and writes events to `output` until `input` ends. It then stops all running programs
--- and returns once every event is written. Returns nil and a [`Failure`] if `input` fails, such as when a
--- [`Poll.run`] task is cancelled.
---
--- A read from `input` with no data ready must wait with [`Poll.wait`], as a non-blocking descriptor does, so running
--- programs are read meanwhile. A write to `output` with no room must wait the same way.
function Machine.serve(input: Stream.Reader, output: Stream.Writer): (true) | (nil, Failure)
  local lines = Stream.lines(input, math.maxinteger)
  Poll.within(function()
    local kernel: Kernel = { output = output, turn = Poll.lock("machine: outside a task"), running = {}, refusing = nil }
    for line in lines:each() do
      local request, unread = Shape.decode_into(line, REQUEST.spec)
      if request == nil then
        kernel:refuse("", unread)
      else
        local taken, why = kernel:take(request)
        if taken == nil then kernel:refuse(request.id, why) end
      end
    end
    Poll.shielded(function()
      for _, one in pairs(kernel.running) do
        local _, _ = one.child:close()
        ended(one.telling)
      end
      ended(kernel.refusing)
    end)
  end)
  local trouble = lines:failure()
  if trouble ~= nil then return nil, trouble end
  return true
end

return Machine
