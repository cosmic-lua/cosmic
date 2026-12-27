--- A cosmic machine: programs that a client starts and speaks with by messages, wherever the machine runs. This is the
--- kernel of one. [`Machine.serve`] reads requests from one stream and writes what happens to another, a JSON object a
--- line, so a client needs no more than a pipe: the program `cosmic machine` has its standard streams for them, in a web
--- page as in a terminal.
---
--- A program is `cosmic` with words: `{"check", "a.tl"}` or `{"sh", "-i"}`, a shell, which starts others by itself. The
--- client names each by an `id` of its own, and may use the name again once that one has ended.
---
--- A request ([`Machine.Request`]) has the `id` and one thing to do:
---
---     {"id": "1", "start": {"words": ["sh", "-i"], "terminal": true}}
---     {"id": "1", "input": "bHMK"}
---     {"id": "1", "signal": 2}
---     {"id": "1", "eof": true}
---
--- and an event ([`Machine.Event`]) has the `id` and one thing that happened, the last of a program its `exit`:
---
---     {"id": "1", "output": "YS50bAo=", "fd": 1}
---     {"id": "1", "exit": 0}
---     {"id": "1", "error": "start names no program"}
---
--- Bytes are base64, as a program may write any. The programs run in the directory of the machine and with its
--- environment. All of them end with it, and it ends where its requests do.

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

  --- What a client asks of the program `id`: one of the other fields is there. What is asked of a program that has
  --- ended is passed over, as the client may not have heard of that yet.
  record Request
    --- The client's name for the program.
    id: string
    --- Starts the program.
    start?: Machine.Start
    --- Bytes for its standard input, in base64.
    input?: string
    --- Ends its standard input.
    eof?: boolean
    --- The number of a signal to send it, and what it runs in the foreground: 2 for Ctrl-C.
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
    --- It has ended, with this status; 128 and the number of the signal that ended it.
    exit?: integer
    --- Why a request was refused.
    error?: string
  end
end

local REQUEST <const> = Shape.record_of("Machine.Request")

--- The longest line of a request.
local LINE_MOST <const> = 16 << 20

--- A program that runs.
local record Running
  child: Child.Handle
  --- What it is still to read. It holds all that comes, so that a signal passes a program that does not read.
  input: Channel.Queue<string>
end

local class Kernel
  output: Stream.Writer
  --- Held while a line goes out.
  turn: Poll.Lock
  running: mut {string: Running}

  function tell(self, event: Machine.Event)
    local text = assert(Json.encode_any(event))
    if self.turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- A client that has gone ends the requests too.
    local _, _ = self.output:write(text .. "\n")
  end

  --- Tells what the program `id` writes to `fd`, to its end.
  function follow(self, id: string, fd: integer, stream: Stream.Reader)
    while true do
      local bytes = stream:read()
      if bytes == nil or bytes == false then return end
      self:tell({ id = id, output = Codec.base64(bytes), fd = fd })
    end
  end

  function start(self, id: string, start: Machine.Start): (true) | (nil, Failure)
    if self.running[id] ~= nil then return nil, Failure.new("a program of this id runs") end
    if #start.words == 0 then return nil, Failure.new("start names no program") end
    local env = Env.all()
    for name, value in pairs(start.env or {}) do
      env[name] = value
    end
    local argv, own_env, fds = Proc.relaunch_command(start.words, env, nil, false)
    if argv == nil then return nil, own_env end
    local terminal = start.terminal == true
    local child, why = Child.start(argv, {
      env = own_env, fds = fds, cwd = start.cwd, timeout_ns = Child.FOREVER, ends_with_parent = true,
      stdin = "stream", stdout = "stream", stderr = if terminal then "stdout" else "stream" end,
    })
    if child == nil then return nil, why end
    local one: Running = { child = child, input = Channel.new({ capacity = math.maxinteger }) }
    self.running[id] = one
    Poll.spawn(function() self:attend(id, one) end)
    return true
  end

  --- Feeds the program, tells what it writes and at last how it ended.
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
    local start, input, signal = request.start, request.input, request.signal
    if start ~= nil then return self:start(request.id, start) end
    local one = self.running[request.id]
    if input ~= nil then
      local bytes, why = Codec.unbase64(input)
      if bytes == nil then return nil, why end
      if one ~= nil then local _, _ = one.input:send(bytes) end
    elseif signal ~= nil then
      if one ~= nil then local _, _ = one.child:stop(signal) end
    elseif request.eof == true then
      if one ~= nil then one.input:close() end
    else
      return nil, Failure.new("a request has one of start, input, signal and eof")
    end
    return true
  end
end

--- Serves the machine to the client that writes requests to `input` and reads events from `output`, until `input` ends;
--- then ends what still runs. Nil and a [`Failure`] where `input` fails. Call it in no task of [`Poll.run`]. A read of
--- `input` that finds nothing must wait by [`Poll.wait`], as one of a descriptor in non-blocking mode does: the programs
--- are heard meanwhile.
function Machine.serve(input: Stream.Reader, output: Stream.Writer): (true) | (nil, Failure)
  local lines = Stream.lines(input, LINE_MOST)
  Poll.within(function()
    local kernel: Kernel = { output = output, turn = Poll.lock("machine: outside a task"), running = {} }
    for line in lines:each() do
      local request, unread = Shape.decode_into(line, REQUEST.spec)
      if request == nil then
        kernel:tell({ id = "", error = unread.message })
      else
        local taken, why = kernel:take(request)
        if taken == nil then kernel:tell({ id = request.id, error = why.message }) end
      end
    end
    for _, one in pairs(kernel.running) do
      local _, _ = one.child:close()
    end
  end)
  local trouble = lines:failure()
  if trouble ~= nil then return nil, trouble end
  return true
end

return Machine
