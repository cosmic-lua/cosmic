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
--- A client that shows a person what programs draw is their screen ([`cosmic.draw.srv`]). Each message of a program is an
--- event with the `id` of its folder in those files, not one that the client chose, and `act` answers it:
---
---     {"id": "k3f9a2xq", "draw": {"kind": "tag", "text": "home.md Get"}}
---     {"id": "k3f9a2xq", "act": {"path": "page/ctl", "data": "press Newcol"}}
---
--- These are JSON as they are, without base64. The client decides which `id` it shows. When a program that drew has closed its
--- files, the client gets `eof`, and when the client sends `eof`, the program reads the end.
---
--- A client can also name the services that the person signs in to, so that no program gets their tokens ([`Machine.Service`]).
---
--- A client can also give the machine a key of a person, which the programs use and are not told ([`Machine.Key`]):
---
---     {"id": "", "key": {"host": "api.example.com", "value": "sk-..."}}
---
--- A web page makes the requests of its programs itself, and puts the keys in with [`cosmic.factotum.page`].
---
--- Bytes are base64-encoded, because a program may write any byte. Programs run in the machine's directory and with
--- its environment. The machine ends when its request stream ends. All running programs end with the machine, except
--- processes left in the background by a shell on this computer.
---
--- A machine with a first program has no such client. The program has the terminal, or what else this process reads and writes:
--- [`Machine.console`]. If a client shows what programs draw, it needs only `draw`, `act` and `eof`: [`Machine.host`] starts the first program then.
---
--- To run commands of this computer from another one, or by files, see [`cosmic.child.srv`].

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local type Draw = require("cosmic.draw.srv")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local type Factotum = require("cosmic.factotum.srv")
local type MachineKeys = require("internal.cosmic.machine_keys")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local type Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Errnos = require("internal.cosmic.errnos")
local Wasm = require("internal.cosmic.wasm")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")

local record Machine
  --- What the person did, for a program that draws: a line that [`Machine.host`] reads.
  record Act
    --- The program's id, which each line that it draws has.
    id: string
    --- A JSON object.
    act: any
  end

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

  --- A service that a person signs in to with a program of the machine, by a flow of OAuth. If the program asks `token` for a
  --- token, the machine keeps the token as the key for `host` ([`Machine.Key`]) and gives the program `key:HOST` in its place.
  --- The machine also keeps the device code (RFC 8628), and gives `code:USER_CODE` in its place. It renews the token before the
  --- token ends. If the person is not signed in, a GET or HEAD request to `host` that has the name of the token goes there
  --- without it, and another one gets the status 401 with a message that ends with `how`.
  ---
  --- The requests to the hosts of `code` and `token` go through the machine as those to a host with a key do, so a program must
  --- trust the machine's certificates.
  record Service
    --- What a person calls it.
    name: string
    --- The host that takes the token, at port 443.
    host: string
    --- The address that gives a device code: an `https:` URL with no port and no query.
    code: string
    --- The address that gives a token, in the same form.
    token: string
    --- A sentence for the person that says how to sign in, such as "To sign in, open the app GitHub.". Nil for none.
    how?: string
    --- What the machine last told the client to keep ([`Machine.SignIn`]).
    state?: string
  end

  --- The sign-in to a service has changed. The client stores it, and gives it back to the next machine: `state` in
  --- [`Machine.Service`], after `key` in a [`Machine.Key`]. Both are secret.
  record SignIn
    --- The host of the service.
    host: string
    --- What the machine knows of the sign-in, as text.
    state: string
    --- The key for the host now; nil for none.
    key?: string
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
    --- Ends its standard input, or what a program that draws reads.
    eof?: boolean
    --- What the person did, for the program that draws as `id`: a JSON object.
    act?: any
    --- The number of a signal to send to the program and its foreground process, such as 2 for Ctrl-C.
    signal?: integer
    --- A key for the machine to keep. It is of no program, and `id` only names the request in an `error`.
    key?: Machine.Key
    --- A service that the person can sign in to, with `id` as for `key`.
    service?: Machine.Service
  end

  --- What happened to the program `id`: one of `output`, `eof`, `draw`, `exit`, `error` and `sign_in` is there.
  record Event
    --- The client's name for the program; "" for a request that could not be read, or a caller that is refused.
    id: string
    --- Bytes that it wrote, in base64.
    output?: string
    --- Where it wrote them: 1 for the standard output, 2 for the standard error.
    fd?: integer
    --- The program that drew as `id` is gone.
    eof?: boolean
    --- A message that a program draws: a JSON object.
    draw?: any
    --- The exit status when the program ends, or 128 plus the number of the signal that ended it.
    exit?: integer
    --- Why a request was refused. When a start request is refused, the program's `exit` follows, except when a
    --- program with that `id` is already running.
    error?: string
    --- What to store of a sign-in. `id` is "".
    sign_in?: Machine.SignIn
  end

end

local ACT <const> = Shape.record_of("Machine.Act")

local REQUEST <const> = Shape.record_of("Machine.Request")

--- Maximum bytes buffered per output for a client that stops reading, beyond what is already in flight. This holds
--- back a flooding program so a signal takes effect soon.
local AHEAD <const> = 1 << 16

--- How long the first program may go on once its client is gone.
local GRACE_NS <const> = Clock.seconds(5)

--- The exit status of a program that cannot start, as in a shell.
local CANNOT_START <const> = 126

--- A running program.
local record Running
  --- Sends it a signal.
  stop: function(signal: integer)
  --- Ends it at once.
  close: function()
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

--- Lets `screen` show what programs draw as lines of [`Machine.Event`], which `send` takes.
local function shows(screen: Draw.Screen, send: function(lines: string))
  screen.draws = function(id: string, drawn: {string})
    local events: mut {string} = {}
    for i, line in ipairs(drawn) do
      -- The line is JSON already, and can be long.
      events[i] = '{"id":"' .. id .. '","draw":' .. line .. "}\n"
    end
    send(table.concat(events))
  end
  screen.gone = function(id: string) send('{"id":"' .. id .. '","eof":true}\n') end
end

local class Kernel
  output: Stream.Writer
  --- Held while writing an output line.
  turn: Poll.Lock
  running: mut {string: Running}
  --- The keys, once the client has named one.
  mut keys?: MachineKeys.Keys
  --- The keys that this process has a proxy for, if any.
  own?: Factotum.Keys
  --- The screen that the client is, if the programs have one.
  screen?: Draw.Screen
  --- The task that reports the last refused request, after earlier ones.
  mut refusing?: Poll.Task

  function tell(self, event: Machine.Event) self:send(assert(Json.encode_any(event)) .. "\n") end

  --- Writes whole lines.
  function send(self, text: string)
    if self.turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() self.turn:release() end)
    -- A disconnected client ends the request stream too.
    local _, _ = self.output:write(text)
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
    local one: Running = { stop = function(signal: integer) local _, _ = child:stop(signal) end,
      close = function() local _, _ = child:close() end,
      input = Channel.new({ capacity = math.maxinteger }), telling = nil }
    self.running[id] = one
    one.telling = Poll.spawn(function() self:attend(id, one, child) end)
    return true
  end

  --- Feeds input to the program, reports its output, and reports how it exits.
  function attend(self, id: string, one: Running, handle: Child.Handle)
    local child <close> = handle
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

  --- The keys, which the first call opens.
  function opened(self): (MachineKeys.Keys) | (nil, Failure)
    local keys = self.keys
    if keys ~= nil then return keys end
    local own = self.own
    local opened, why = require("internal.cosmic.machine_keys").open(function(host: string, state: string, key?: string)
      self:tell({ id = "", sign_in = { host = host, state = state, key = key } })
    end, if own == nil then nil else function(host: string): (MachineKeys.Found | false) | (nil, Failure) return own:found(host) end end,
      if own == nil then nil else own.puts end)
    if opened == nil then return nil, why end
    self.keys = opened
    return opened
  end

  function take(self, request: Machine.Request): (true) | (nil, Failure)
    local start, input, signal, eof = request.start, request.input, request.signal, request.eof
    local act, screen = request.act, self.screen
    local key, service = request.key, request.service
    local one = self.running[request.id]
    local asked = 0
    for _, there in ipairs({ start ~= nil, input ~= nil, signal ~= nil, eof == true, act ~= nil, key ~= nil, service ~= nil }) do
      if there then asked = asked + 1 end
    end
    if asked ~= 1 then
      return nil, Failure.new("a request has one of start, input, signal, eof, act, key and service")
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
          one.stop(signal)
          return true
        end)
      end
    elseif act ~= nil then
      local text, unsaid = Json.encode_any(act)
      if text == nil then return nil, unsaid end
      if text:sub(1, 1) ~= "{" then return nil, Failure.new("an act is a JSON object") end
      if screen ~= nil then screen:act(request.id, text) end
    elseif key ~= nil or service ~= nil then
      return tried(function(): (true) | (nil, Failure)
        local keys, why = self:opened()
        if keys == nil then return nil, why end
        if key ~= nil then return keys:keep(key.host, key.value) end
        local its = service!
        return keys:serve({ name = its.name, host = its.host, code = its.code, token = its.token, how = its.how, state = its.state })
      end)
    elseif one ~= nil then
      one.input:close()
    elseif screen ~= nil then
      screen:leave(request.id)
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
---
--- `own` are keys of the person whose proxy this process has in its environment ([`Factotum.Keys.proxy`]). The programs
--- of a client that names a key can then use those keys too, and the key of the client comes first.
---
--- `screen` is what the programs have as the service `draw`, if the client shows a person what they draw. It belongs to this client alone.
---
--- This process ignores SIGPIPE from then on. On Linux its user can no longer dump or trace it either ([`sys.dumpable`]).
function Machine.serve(input: Stream.Reader, output: Stream.Writer, own?: Factotum.Keys, screen?: Draw.Screen): (true) | (nil, Failure)
  -- Before any program starts: on Linux one of the same user could otherwise open this process's memory or its input by
  -- /proc, and take a key that the client sends.
  local _, _ = sys.dumpable(0)
  -- A client that is gone must not end this process before what it serves is closed.
  local ignored, unignored = process.ignore_sigpipe()
  if not ignored then return nil, Failure.new(unignored) end
  local lines = Stream.lines(input, math.maxinteger)
  Poll.within(function()
    local kernel: Kernel = { output = output, turn = Poll.lock("machine: outside a task"), running = {}, keys = nil, own = own, screen = screen, refusing = nil }
    if screen ~= nil then shows(screen, function(text: string) kernel:send(text) end) end
    -- If this task is killed, only this ends the keys, whose tasks would go on.
    local _ <close> = Defer.new(function()
      local keys = kernel.keys
      if keys ~= nil then keys:drop() end
    end)
    for line in lines:each() do
      -- An `act` can hold a null, which its program must get.
      local request, unread = Shape.decode_into(line, REQUEST.spec, { null_value = Json.null })
      if request == nil then
        kernel:refuse("", unread)
      else
        local taken, why = kernel:take(request)
        if taken == nil then kernel:refuse(request.id, why) end
      end
    end
    Poll.shielded(function()
      for _, one in pairs(kernel.running) do
        one.close()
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

--- Gives `screen` each line of `input` ([`Machine.Act`]), until `input` ends.
local function hears(input: Stream.Reader, screen: Draw.Screen): (true) | (nil, Failure)
  local lines = Stream.lines(input, math.maxinteger)
  for line in lines:each() do
    -- It can hold a null, which its program must get.
    local act, unread = Shape.decode_into(line, ACT.spec, { null_value = Json.null })
    if act == nil then return nil, Failure.within(unread, "a line of the client") end
    local text, unsaid = Json.encode_any(act.act)
    if text == nil then return nil, unsaid end
    if text:sub(1, 1) ~= "{" then
      return nil, Failure.new("a line of the client: act is a JSON object")
    end
    screen:act(act.id, text)
  end
  local trouble = lines:failure()
  if trouble ~= nil then return nil, trouble end
  return true
end

--- Returns how to start the first program of `words`, for [`Child.start`]: its command line, environment and descriptors. A first
--- word with a `/` that names an executable file and does not end in `.tl`, such as a program of `cosmic build`, is the program itself. All other words are
--- those after `cosmic`.
local function first_program(words: {string}): ({string}, {string: string}?, {integer: integer | string}?) | (nil, Failure)
  local first = words[1]
  if first ~= nil and first:find("/", 1, true) ~= nil and first:sub(-3) ~= ".tl" then
    local there, _ = sys.stat(first)
    if there ~= nil and there.kind == "file" and (there.mode & 0x49) ~= 0 then
      return words, nil, nil
    end
  end
  local argv, env, fds = Proc.relaunch_command(words, Env.all(), nil, false)
  if argv == nil then return nil, env end
  return argv, env, fds
end

--- Whether this process has a controlling terminal, also if none of its standard streams is one: a program can open `/dev/tty`.
local function at_terminal(): boolean
  -- No host of wasm sends Ctrl-C to a group: it signals this program alone.
  if Wasm.here then return false end
  local fd, _, errno = sys.open("/dev/tty", sys.O_RDONLY)
  if fd ~= nil then
    local _, _ = sys.close(fd)
    return true
  end
  -- A sandbox can refuse the path to a program that has a terminal.
  return Errnos.name(errno) ~= "ENXIO" and (sys.isatty(0) or sys.isatty(1) or sys.isatty(2))
end

--- Runs `words`, those of [`Machine.host`], with the standard input, output and error of this process, and returns how the program ended. This
--- process reads nothing of the input meanwhile.
---
--- If this process was started from a terminal, the program is in the process group of this process, so that it can read what a person types. The
--- terminal itself sends Ctrl-C to both, so this passes on SIGTERM and SIGHUP but no SIGINT, and to the program alone. Without a terminal, each
--- signal that `guard` catches goes to the program and its process group, and the programs that it leaves in that group get SIGTERM after it, and 5 seconds to end.
---
--- This waits until the program has ended, however long that takes after a signal. The guard stays open, and needs `ends_waits = false` ([`Signal.guard`]):
--- else the first signal also ends what this process does for its programs. Returns nil
--- and a [`Failure`] if the program cannot start, or if the task of [`Poll.run`] is cancelled. On Linux this process can no longer be
--- dumped or traced by its user from then on ([`sys.dumpable`]).
function Machine.console(words: {string}, guard: Signal.Guard): (Child.Result) | (nil, Failure)
  local _, _ = sys.dumpable(0)
  local argv, env, fds = first_program(words)
  if argv == nil then return nil, env end
  -- A terminal stops a program of another group that reads it.
  local terminal = at_terminal()
  local started, unstarted = Child.start(argv, {
    env = env, fds = fds, timeout_ns = Child.FOREVER, grace_ns = GRACE_NS, ends_with_parent = true, process_group = not terminal,
    stdin = "inherit", stdout = "inherit", stderr = "inherit",
  })
  if started == nil then return nil, unstarted end
  local child <close> = started
  local passing = Poll.spawn(function()
    while true do
      local signal = guard:wait()
      if signal == nil then return end
      -- It may have ended just now.
      if not terminal or signal ~= sys.SIGINT then local _, _ = child:stop(signal) end
    end
  end)
  local result, unwaited = child:wait()
  Poll.shielded(function()
    passing:cancel()
    ended(passing)
  end)
  if result == nil then return nil, unwaited end
  return result
end

--- Hosts `cosmic` with `words` for a client that shows a person what is drawn at `screen`, and returns its exit
--- status, as a shell has it. If the first word has a `/`, does not end in `.tl` and names an executable file, such as a program of `cosmic build`, it is that
--- program and not `cosmic`. The program reads nothing from its standard input, and what it writes goes to the standard
--- error of this process. It starts others by itself, or through the service `cmd` ([`cosmic.child.srv`]).
---
--- `output` gets a line for each message that a program draws, and one when such a program is gone. Each line of `input` is what the
--- person did ([`Machine.Act`]):
---
---     {"id": "k3f9a2xq", "draw": {"kind": "tag", "text": "home.md Get"}}
---     {"id": "k3f9a2xq", "act": {"path": "page/ctl", "data": "press Newcol"}}
---     {"id": "k3f9a2xq", "eof": true}
---
--- When this returns, every program is gone, also one that has had no `eof`. When `input` ends, the screen is gone: each program that draws reads the end, and can store its state. The first program has 5 seconds to
--- end then, or none if nothing has drawn or opened the screen. It is the same if `input` fails. Returns nil and a [`Failure`] if the program cannot start, or if `input` fails or has
--- another line. The streams must wait as those of [`Machine.serve`] do. On Linux this process can no longer be dumped or traced by its
--- user from then on ([`sys.dumpable`]).
function Machine.host(input: Stream.Reader, output: Stream.Writer, words: {string}, screen: Draw.Screen): (integer) | (nil, Failure)
  local _, _ = sys.dumpable(0)
  -- A client that is gone must not end this process before its program has stored its state.
  local ignored, unignored = process.ignore_sigpipe()
  if not ignored then return nil, Failure.new(unignored) end
  local argv, env, fds = first_program(words)
  if argv == nil then return nil, env end
  local turn = Poll.lock("machine: outside a task")
  local drew = false
  shows(screen, function(text: string)
    drew = true
    if turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() turn:release() end)
    -- A client that is gone ends `input` too.
    local _, _ = output:write(text)
  end)
  local started, unstarted = Child.start(argv, {
    env = env, fds = fds, timeout_ns = Child.FOREVER, ends_with_parent = true, stdin = "null", stdout = 2, stderr = "inherit",
  })
  if started == nil then return nil, unstarted end
  local child <close> = started
  local trouble: Failure? = nil
  local hearing = Poll.spawn(function()
    local heard, why = hears(input, screen)
    if heard == nil then trouble = why end
    local draws = drew or next(screen.acts) ~= nil
    screen:close()
    if draws then local _, _ = Clock.sleep(GRACE_NS) end
    local _, _ = child:stop(sys.SIGKILL)
  end)
  local result, why = child:wait()
  -- Before the cancel, which is a failure of the read.
  local unheard = trouble
  Poll.shielded(function()
    hearing:cancel()
    ended(hearing)
  end)
  if unheard ~= nil then return nil, unheard end
  if result == nil then return nil, why end
  return Child.shell_status(result)
end

return Machine
