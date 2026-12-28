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
--- A client can also give the machine a key of a person, which the programs use and are not told ([`Machine.Key`]):
---
---     {"id": "", "key": {"host": "api.example.com", "value": "sk-..."}}
---
--- Bytes are base64, as a program may write any. The programs run in the directory of the machine and with its
--- environment. All of them end with it, but for what a shell of this computer left in the background, and it ends where
--- its requests do.
---
--- The streams may cross a network: `cosmic tailscale machine` serves one to a tailnet, a machine for each connection.
--- [`Machine.call`] is a client that runs one program, at the other end of a [`cosmic.net.Conn`] say:
---
---     local conn <close> = assert(node:dial("hub", Machine.PORT))
---     local status = assert(Machine.call(conn, conn, {
---       start = { words = { "sh", "-c", "uname" } },
---       output = function(_: integer, bytes: string): (true) | (nil, Failure) return Stream.to_fd(1):write(bytes) end,
---     }))

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local type MachineKeys = require("internal.cosmic.machine_keys")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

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

  --- A key of a person for one host. The machine keeps it in its memory, for as long as it runs. A program sends
  --- `key:HOST` in its place, over https, in an `Authorization`, `X-Api-Key` or `X-Goog-Api-Key` header: as the whole
  --- value, after a scheme (`Bearer`), or as the user or password of a `Basic` header (for a password, the user is at most
  --- 16 bytes). The machine puts the key in. A reply that shows the key has `*` for each byte of it.
  ---
  --- Programs that start after the first of these requests reach https hosts through the machine, by the variables that
  --- name a proxy and trusted certificates. The machine reads and makes again all of their requests to a host with a key: they
  --- are HTTP/1.1, with no WebSocket and no part of a body (a range), and a compressed reply is refused.
  ---
  --- The key is in no file and no environment, and on Linux other processes of the same user cannot read the machine's memory
  --- or input. What runs as root can, and the client, which had the key first, has to look after itself.
  record Key
    --- The host's name, at port 443.
    host: string
    --- The key; nil to forget the one that is there.
    value?: string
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
    --- A key for the machine to keep. It is of no program, and `id` only names the request in an `error`.
    key?: Machine.Key
  end

  --- What happened to the program `id`: one of `output`, `exit` and `error` is there.
  record Event
    --- The client's name for the program; "" for a request that could not be read, or a caller that is refused.
    id: string
    --- Bytes that it wrote, in base64.
    output?: string
    --- Where it wrote them: 1 for the standard output, 2 for the standard error.
    fd?: integer
    --- It has ended, with this status; 128 and the number of the signal that ended it.
    exit?: integer
    --- Why a request was refused. Where that was a start, the `exit` of the program follows, but for one whose `id` runs.
    error?: string
  end

  --- What [`Machine.call`] runs, and where its bytes go.
  record Call
    --- The program.
    start: Machine.Start
    --- What the program reads; nil for nothing. A read must wait as one of [`Machine.serve`] does.
    input?: Stream.Reader
    --- Takes what the program writes to `fd`, and why the machine refused a request, as a line of `fd` 2. A failure ends the call.
    output: function(fd: integer, bytes: string): (true) | (nil, Failure)
    --- Signals to send the program, by number.
    signals?: Channel.Queue<integer>
  end

  --- The port of a tailnet node that `cosmic tailscale machine` serves at, where it is given none.
  PORT: integer
  --- The capability that the tailnet's policy must grant whoever runs programs there.
  CAPABILITY: string
end

Machine.PORT = 2676
Machine.CAPABILITY = "cosmic.as/cap/machine"

local EVENT <const> = Shape.record_of("Machine.Event")

local REQUEST <const> = Shape.record_of("Machine.Request")

--- How many bytes of a program wait for a client that does not read, at each output, beside what is on its way: a program
--- that floods it is held back, and a signal shows soon.
local AHEAD <const> = 1 << 16

--- The status of a program that could not be started, as a shell has it.
local CANNOT_START <const> = 126

--- A program that runs.
local record Running
  child: Child.Handle
  --- What it is still to read. It holds all that comes, so that a signal passes a program that does not read.
  input: Channel.Queue<string>
  --- What tells of it, to its end.
  mut telling?: Poll.Task
end

--- What `asks` answers, with what it raises as a failure too: a client's mistake ends no machine.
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
  --- Held while a line goes out.
  turn: Poll.Lock
  running: mut {string: Running}
  --- The keys, once the client has named one.
  mut keys?: MachineKeys.Keys
  --- What tells of the last request that was refused, after those before it.
  mut refusing?: Poll.Task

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

  --- Tells why a request was refused, with no wait: requests are read meanwhile.
  function refuse(self, id: string, why: Failure, exit?: integer)
    self.refusing = Poll.spawn(function()
      self:tell({ id = id, error = why.message })
      if exit ~= nil then self:tell({ id = id, exit = exit }) end
    end)
  end

  function start(self, id: string, start: Machine.Start): (true) | (nil, Failure)
    if #start.words == 0 then return nil, Failure.new("start names no program") end
    local env = Env.all()
    local keys = self.keys
    if keys ~= nil then
      for name, value in pairs(keys.env) do
        env[name] = value
      end
    end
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

  function keep(self, key: Machine.Key): (true) | (nil, Failure)
    local keys = self.keys
    if keys == nil then
      local opened, why = require("internal.cosmic.machine_keys").open()
      if opened == nil then return nil, why end
      keys = opened
      self.keys = opened
    end
    return keys:keep(key.host, key.value)
  end

  function take(self, request: Machine.Request): (true) | (nil, Failure)
    local start, input, signal, eof, key = request.start, request.input, request.signal, request.eof, request.key
    local one = self.running[request.id]
    local asked = 0
    for _, there in ipairs({ start ~= nil, input ~= nil, signal ~= nil, eof == true, key ~= nil }) do
      if there then asked = asked + 1 end
    end
    if asked ~= 1 then
      return nil, Failure.new("a request has one of start, input, signal, eof and key")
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
      -- One that has just ended hears none.
      if one ~= nil then
        return tried(function(): (true) | (nil, Failure)
          local _, _ = one.child:stop(signal)
          return true
        end)
      end
    elseif key ~= nil then
      return tried(function(): (true) | (nil, Failure)
        return self:keep(key)
      end)
    elseif one ~= nil then
      one.input:close()
    end
    return true
  end
end

--- Waits until `task`, where there is one, has ended.
local function ended(task?: Poll.Task)
  if task ~= nil then
    local _, _ = task:join()
  end
end

--- Serves the machine to the client that writes requests to `input` and reads events from `output`, until `input` ends;
--- then ends what still runs, and returns once all is told. Nil and a [`Failure`] where `input` fails, as it does in a
--- task of [`Poll.run`] that is cancelled. A read of
--- `input` that finds nothing must wait by [`Poll.wait`], as one of a descriptor in non-blocking mode does: the programs
--- are heard meanwhile. So must a write to `output` that finds no room.
--- On Linux this process can no longer be dumped or traced by its user from then on ([`sys.dumpable`]).
function Machine.serve(input: Stream.Reader, output: Stream.Writer): (true) | (nil, Failure)
  -- Before any program starts: on Linux one of the same user could otherwise open this process's memory or its input by
  -- /proc, and take a key that the client sends.
  local _, _ = sys.dumpable(0)
  local lines = Stream.lines(input, math.maxinteger)
  Poll.within(function()
    local kernel: Kernel = { output = output, turn = Poll.lock("machine: outside a task"), running = {}, keys = nil, refusing = nil }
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
      local keys = kernel.keys
      if keys ~= nil then keys:close() end
    end)
  end)
  local trouble = lines:failure()
  if trouble ~= nil then return nil, trouble end
  return true
end

--- Runs one program on the machine whose requests go to `requests` and whose events come from `events`, and returns its
--- status, as a shell has it. Nil and a [`Failure`] where the machine refuses the caller, the events end or fail before the program does, or `call.output`
--- or `call.input` fails; the program ends once the caller closes the streams.
function Machine.call(events: Stream.Reader, requests: Stream.Writer, call: Machine.Call): (integer) | (nil, Failure)
  local ID <const> = "1"
  local status: integer? = nil
  local trouble: Failure? = nil
  local function hear()
    local lines = Stream.lines(events, math.maxinteger)
    while status == nil and trouble == nil do
      local line, lost = lines:next()
      if line == nil then
        trouble = trouble or lost
        break
      end
      if line == false then
        trouble = Failure.new("the machine ended before the program did")
        break
      end
      local event, unread = Shape.decode_into(line, EVENT.spec)
      if event == nil then
        trouble = Failure.within(unread, "no machine answers there")
        break
      end
      local output, refused = event.output, event.error
      if event.id ~= ID and refused ~= nil then
        trouble = Failure.new(refused)
        break
      end
      local put, unput: true?, Failure? = true, nil
      if output ~= nil then
        local bytes, garbled = Codec.unbase64(output)
        if bytes == nil then
          trouble = garbled
          break
        end
        put, unput = call.output(event.fd or 1, bytes)
      elseif refused ~= nil then
        put, unput = call.output(2, "cosmic: machine: " .. refused .. "\n")
      end
      if put == nil then trouble = trouble or unput end
      status = event.exit
    end
  end
  Poll.within(function()
    local hearing = Poll.spawn(hear)
    local turn = Poll.lock("machine: outside a task")
    -- One that cannot be sent has a stream that is over, and the events say so.
    local function ask(request: Machine.Request): boolean
      local text = assert(Json.encode_any(request))
      if turn:acquire() == nil then return false end
      local _ <close> = Defer.new(function() turn:release() end)
      return requests:write(text .. "\n") ~= nil
    end
    local asking = Poll.spawn(function()
      if not ask({ id = ID, start = call.start }) then return end
      local input = call.input
      while input ~= nil do
        local bytes, why = input:read()
        if bytes == nil then
          -- As its end, the program would take what came for the whole. After the program, this is the read's own cancel.
          if status == nil and trouble == nil then
            trouble = Failure.within(why, "the program's input")
            hearing:cancel()
          end
          return
        end
        if bytes == false then break end
        if not ask({ id = ID, input = Codec.base64(bytes) }) then return end
      end
      local _ = ask({ id = ID, eof = true })
    end)
    local signalling = Poll.spawn(function()
      local signals = call.signals
      while signals ~= nil do
        local signal = signals:receive()
        if signal == nil or signal == false or not ask({ id = ID, signal = signal }) then return end
      end
    end)
    local _, _ = hearing:join()
    Poll.shielded(function()
      for _, task in ipairs({ hearing, asking, signalling }) do
        task:cancel()
        ended(task)
      end
    end)
  end)
  local why = trouble
  if why ~= nil then return nil, why end
  return assert(status)
end

return Machine
