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
---     {"id": "2", "connect": "/home/ann/build.sock"}
---
--- and an event ([`Machine.Event`]) has the `id` and one thing that happened, ending with the program's `exit`:
---
---     {"id": "1", "output": "YS50bAo=", "fd": 1}
---     {"id": "1", "exit": 0}
---     {"id": "1", "error": "start names no program"}
---
--- `connect` names a Unix socket where the machine is, and the machine connects to it. The connection is then like a program
--- with that `id`: `input` and `eof` go to it, a `signal` closes it, and what it sends is `output` with `fd` 1. When the
--- other end sends no more, the client gets `eof`, and can still send input. The `exit` comes when the client has sent its own `eof`
--- too, or the connection is closed. So a client reaches what listens there without a program that passes the bytes on.
---
--- A client that shows a person what programs draw is their screen ([`cosmic.draw.srv`]). Each message of a program is an
--- event with the `id` of its folder in `/dev/draw`, not one that the client chose, and `act` answers it:
---
---     {"id": "k3f9a2xq", "draw": {"kind": "tag", "text": "home.md Get"}}
---     {"id": "k3f9a2xq", "act": {"path": "page/ctl", "data": "press Newcol"}}
---
--- These are JSON as they are, without base64. The client shows what the newest `id` draws. When that program has closed its
--- files, the client gets `eof`, and when the client sends `eof`, the program reads the end.
---
--- A client can also name the services that the person signs in to, so that no program gets their tokens ([`Machine.Service`]).
---
--- A client can also give the machine a key of a person, which the programs use and are not told ([`Machine.Key`]):
---
---     {"id": "", "key": {"host": "api.example.com", "value": "sk-..."}}
---
--- A client that makes the requests of its programs itself, such as a web page, asks for the key of each one ([`Machine.Asked`]).
---
--- Bytes are base64-encoded, because a program may write any byte. Programs run in the machine's directory and with
--- its environment. The machine ends when its request stream ends. All running programs end with the machine, except
--- processes left in the background by a shell on this computer.
---
--- The streams may cross a network: `cosmic tailscale machine` serves one to a tailnet, a machine for each connection.
--- `cosmic machine --listen` serves one at a Unix socket. A machine can also give its programs sockets of its computer
--- ([`Machine.sockets`]), so that a program of one machine can start programs of another.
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
local type Draw = require("cosmic.draw.srv")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local type Factotum = require("cosmic.service.factotum")
local type MachineKeys = require("internal.cosmic.machine_keys")
local Net = require("cosmic.net")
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

  --- A request over https that the client makes itself, because its programs reach the network through the client and not
  --- through the machine. A web page is such a client: only its browser has connections. The machine that signs must not be
  --- the one that runs the programs if anything of that one, such as a saved copy of its memory, is within their reach.
  ---
  --- Programs of a machine in a page get no key: the machine only answers what the client asks about.
  ---
  --- The machine answers with a [`Machine.Signed`], or with an `error` if there is no key for the name that a header has.
  record Asked
    --- The whole address.
    url: string
    --- Its method, such as `GET`.
    method: string
    --- Its headers. The machine needs only those that can carry a key ([`Machine.Key`]).
    headers: {string: string}
    --- The body, which the machine needs only for a POST to an address of a [`Machine.Service`].
    body?: string
  end

  --- What the client does with a request that it asked about.
  record Signed
    --- The headers to send, by lowercased name, with the key in place of its name.
    headers: {string: string}
    --- The answer for the program, if the request must not be sent.
    answer?: Machine.Answer
  end

  --- An answer in place of the host's.
  record Answer
    --- The HTTP status.
    status: integer
    --- A JSON text.
    body: string
  end

  --- What a client asks of the program `id`; one of the other fields is set. Requests for a program that has ended
  --- are ignored, because the client may not know it has ended yet.
  record Request
    --- The client's name for the program.
    id: string
    --- Starts the program.
    start?: Machine.Start
    --- Connects to the Unix socket at this path, as the program `id`. A path with no `/` at its start is from the
    --- machine's directory.
    connect?: string
    --- Bytes for its standard input, in base64.
    input?: string
    --- Ends its standard input, or what a program that draws reads.
    eof?: boolean
    --- What the person did, for the program that draws as `id`: a JSON object.
    act?: {string: any}
    --- The number of a signal to send to the program and its foreground process, such as 2 for Ctrl-C.
    signal?: integer
    --- A key for the machine to keep. It is of no program, and `id` only names the request in an `error`.
    key?: Machine.Key
    --- A service that the person can sign in to, with `id` as for `key`.
    service?: Machine.Service
    --- A request to put a key into. It is of no program: `id` is only the name of the event that answers it.
    sign?: Machine.Asked
  end

  --- What happened to the program `id`: one of `output`, `eof`, `draw`, `exit`, `error`, `sign_in` and `signed` is there.
  record Event
    --- The client's name for the program; "" for a request that could not be read, or a caller that is refused.
    id: string
    --- Bytes that it wrote, in base64.
    output?: string
    --- Where it wrote them: 1 for the standard output, 2 for the standard error.
    fd?: integer
    --- The other end of a connection sends no more, or the program that drew as `id` is gone.
    eof?: boolean
    --- A message that a program draws: a JSON object.
    draw?: {string: any}
    --- The exit status when the program ends, or 128 plus the number of the signal that ended it.
    exit?: integer
    --- Why a request was refused. When a start request is refused, the program's `exit` follows, except when a
    --- program with that `id` is already running.
    error?: string
    --- What to store of a sign-in. `id` is "".
    sign_in?: Machine.SignIn
    --- What to do with the request of `sign`.
    signed?: Machine.Signed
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
  --- The variable with the paths of the sockets that the programs can connect to, or of folders with them ([`Machine.sockets`]).
  SOCKETS: string
end

Machine.PORT = 2676
Machine.CAPABILITY = "cosmic.as/cap/machine"
Machine.SOCKETS = "COSMIC_SOCKETS"

--- Returns the name of the socket at `path`: the name of the file without `.sock`.
function Machine.socket_name(path: string): string
  local file = path:match("[^/]*$") or ""
  return file:match("^(.+)%.sock$") or file
end

--- Returns the paths of the Unix sockets that this machine gives its programs, by name ([`Machine.socket_name`]). In a
--- folder that was given, these are the files whose names end with `.sock`, also those that came there later. What
--- listens at a socket is the choice of whoever started the machine. For a socket with the name `computer`, at which
--- `cosmic machine --listen` serves:
---
---     local path = assert(Machine.sockets()["computer"], "this machine has no socket named computer")
---     local conn <close> = assert(Net.connect(Net.unix(path)))
---     local status = assert(Machine.call(conn, conn, {
---       start = { words = { "sh", "-c", "uname" } },
---       output = function(_: integer, bytes: string): (true) | (nil, Failure) return Stream.to_fd(1):write(bytes) end,
---     }))
--- @entry the programs of a machine
function Machine.sockets(): mut {string: string}
  local out: mut {string: string} = {}
  for path in (Env.read("COSMIC_SOCKETS") or ""):gmatch("[^:]+") do
    local stat, _ = Fs.stat(path)
    if stat ~= nil and stat.kind == "dir" then
      local files, _ = Fs.list(path)
      for _, name in ipairs(files or {}) do
        if name:sub(-5) == ".sock" and #name > 5 then
          out[Machine.socket_name(name)] = path .. "/" .. name
        end
      end
    else
      out[Machine.socket_name(path)] = path
    end
  end
  return out
end

local EVENT <const> = Shape.record_of("Machine.Event")

local REQUEST <const> = Shape.record_of("Machine.Request")

--- Maximum bytes buffered per output for a client that stops reading, beyond what is already in flight. This holds
--- back a flooding program so a signal takes effect soon.
local AHEAD <const> = 1 << 16

--- The exit status of a program that cannot start, as in a shell.
local CANNOT_START <const> = 126

--- A running program, or a connection.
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

  --- Connects to the Unix socket `path` as the program `id`.
  function connect(self, id: string, path: string): (true) | (nil, Failure)
    local conn, why = Net.connect(Net.unix(path))
    if conn == nil then return nil, why end
    local input: Channel.Queue<string> = Channel.new({ capacity = math.maxinteger })
    local closed = false
    local function close()
      closed = true
      input:close()
      local _, _ = conn:close()
    end
    local one: Running = { stop = function(_: integer) close() end, close = close, input = input, telling = nil }
    self.running[id] = one
    one.telling = Poll.spawn(function()
      local _ <close> = Defer.new(close)
      local lost: Failure? = nil
      local feeding = Poll.spawn(function()
        while true do
          local bytes = one.input:receive()
          if bytes == nil or bytes == false then break end
          local put, broken = conn:write(bytes)
          if put == nil then
            if not closed then lost = lost or broken end
            return
          end
        end
        local _, _ = conn:shutdown("write")
      end)
      while true do
        local bytes, broken = conn:read()
        if bytes == nil and not closed then lost = lost or broken end
        if bytes == nil or bytes == false then break end
        self:tell({ id = id, output = Codec.base64(bytes), fd = 1 })
      end
      if lost == nil and not closed then
        self:tell({ id = id, eof = true })
        local _, _ = feeding:join()
      end
      feeding:cancel()
      input:close()
      self.running[id] = nil
      local trouble = lost
      if trouble ~= nil then self:tell({ id = id, error = trouble.message }) end
      self:tell({ id = id, exit = if trouble ~= nil then 1 else 0 end })
    end)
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
    end, if own == nil then nil else function(host: string): (string | false) | (nil, Failure) return own:find(host) end end,
      if own == nil then nil else own.puts end)
    if opened == nil then return nil, why end
    self.keys = opened
    return opened
  end

  function take(self, request: Machine.Request): (true) | (nil, Failure)
    local start, connect, input, signal, eof = request.start, request.connect, request.input, request.signal, request.eof
    local act, screen = request.act, self.screen
    local key, service, sign = request.key, request.service, request.sign
    local one = self.running[request.id]
    local asked = 0
    for _, there in ipairs({ start ~= nil, connect ~= nil, input ~= nil, signal ~= nil, eof == true, act ~= nil, key ~= nil, service ~= nil, sign ~= nil }) do
      if there then asked = asked + 1 end
    end
    if asked ~= 1 then
      return nil, Failure.new("a request has one of start, connect, input, signal, eof, act, key, service and sign")
    end
    if start ~= nil or connect ~= nil then
      if one ~= nil then return nil, Failure.new("a program with this id is already running") end
      local started, why = tried(function(): (true) | (nil, Failure)
        if start ~= nil then return self:start(request.id, start) end
        return self:connect(request.id, connect!)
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
      if screen ~= nil then screen:act(request.id, assert(Json.encode_any(act))) end
    elseif key ~= nil or service ~= nil then
      return tried(function(): (true) | (nil, Failure)
        local keys, why = self:opened()
        if keys == nil then return nil, why end
        if key ~= nil then return keys:keep(key.host, key.value) end
        local its = service!
        return keys:serve({ name = its.name, host = its.host, code = its.code, token = its.token, how = its.how, state = its.state })
      end)
    elseif sign ~= nil then
      local keys, why = self:opened()
      if keys == nil then return nil, why end
      -- It may wait for the service, and other requests go on meanwhile.
      keys:runs(function()
        local ok, unsigned = tried(function(): (true) | (nil, Failure)
          local signed, bad = keys:sign({ url = sign.url, method = sign.method, headers = sign.headers, body = sign.body })
          if signed == nil then return nil, bad end
          local answer = signed.answer
          self:tell({ id = request.id, signed = { headers = signed.headers,
            answer = if answer ~= nil then { status = answer.status, body = answer.body } else nil end } })
          return true
        end)
        if ok == nil then self:tell({ id = request.id, error = unsigned.message }) end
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
--- `screen` is what the programs have at `/dev/draw`, if the client shows a person what they draw. It belongs to this client alone.
---
--- On Linux this process can no longer be dumped or traced by its user from then on ([`sys.dumpable`]).
function Machine.serve(input: Stream.Reader, output: Stream.Writer, own?: Factotum.Keys, screen?: Draw.Screen): (true) | (nil, Failure)
  -- Before any program starts: on Linux one of the same user could otherwise open this process's memory or its input by
  -- /proc, and take a key that the client sends.
  local _, _ = sys.dumpable(0)
  local lines = Stream.lines(input, math.maxinteger)
  Poll.within(function()
    local kernel: Kernel = { output = output, turn = Poll.lock("machine: outside a task"), running = {}, keys = nil, own = own, screen = screen, refusing = nil }
    if screen ~= nil then
      screen.draws = function(id: string, drawn: {string})
        local events: mut {string} = {}
        for i, line in ipairs(drawn) do
          -- The line is JSON already, and can be long.
          events[i] = '{"id":"' .. id .. '","draw":' .. line .. "}\n"
        end
        kernel:send(table.concat(events))
      end
      screen.gone = function(id: string) kernel:tell({ id = id, eof = true }) end
    end
    -- If this task is killed, only this ends the keys, whose tasks would go on.
    local _ <close> = Defer.new(function()
      local keys = kernel.keys
      if keys ~= nil then keys:drop() end
    end)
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
