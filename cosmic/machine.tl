--- A cosmic machine is a disk, keys and services for the programs that run with them. This module is the kernel of one, wherever the machine
--- runs: in a terminal, in a web page or in an app. `cosmic machine` is a command that calls it.
---
--- [`Machine.open`] makes the calling program the machine. The program can go on by itself, so that one program is a service with all that it
--- keeps in one file:
---
---     Poll.run(function()
---       local machine <close> = assert(Machine.open({ disk = "notes.db" }))
---       assert(Service.run("notes", notes, nil, Net.unix("/run/notes.sock")))
---     end)
---
--- Or it runs a first program, which starts others by itself or through the service `cmd` ([`cosmic.child.srv`]). That program has the terminal,
--- or what else this process reads and writes ([`Machine.console`]). Or a client shows a
--- person what programs draw, and is their screen ([`Machine.host`], [`cosmic.draw.srv`]).
---
--- To run commands of this computer from another one, or by files, see [`cosmic.child.srv`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Draw = require("cosmic.draw.srv")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local type Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Errnos = require("internal.cosmic.errnos")
local Wasm = require("internal.cosmic.wasm")
local machine_services = require("internal.cosmic.machine_services")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")

--- A machine that runs in this process, from [`Machine.open`]. Hold it in a `<close>` variable, or close it with `close`.
local class Open
  --- The services that the programs do not have, and why, such as `dump` if the disk has no room for a snapshot. A machine with a name, or with
  --- [`Machine.Options.keys`], has only `dump` and `draw` here, as it does not start without the others.
  missing: {Failure}
  --- What runs. Leave it to the calls of this class.
  services: machine_services.Services

  --- Ends the services, closes the disk, and gives this process its variables and its current directory back. Programs that were started
  --- have no disk from then on. A second close does nothing. Returns nil and a [`Failure`] if the disk did not close well.
  ---
  --- If this process runs in another machine, it loses that one's services at `/dev/machine` and `/srv` too. A program that runs there
  --- opens a machine for the rest of its run.
  function close(self): (true) | (nil, Failure)
    return self.services:close()
  end

  function __close(self)
    local _, _ = self:close()
  end
end

local record Machine
  --- A machine that runs, as [`Machine.open`] returns it.
  type Open = Open
  --- Options for [`Machine.open`].
  type Options = machine_services.Options
  --- A line that [`Machine.host`] reads. It has `act` or `keys`.
  record Act
    --- For `act`, the program's id, which each line that it draws has; "" for `keys`.
    id: string
    --- What the person did, for a program that draws: a JSON object.
    act?: any
    --- What the client asks for the keys of the machine: a JSON object.
    keys?: any
  end

  --- Takes what the client asks for the keys, each as JSON.
  type Asks = function(request: string)
end

local ACT <const> = Shape.record_of("Machine.Act")

--- How long the first program may go on once its client is gone.
local GRACE_NS <const> = Clock.seconds(5)

--- Lets `screen` show what programs draw as lines of JSON ([`Machine.host`]), which `send` takes.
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

--- Waits until `task` ends.
local function ended(task: Poll.Task)
  local _, _ = task:join()
end

--- Returns the JSON of `object`, the field `name` of a line of the client.
local function object_of(name: string, object: any): (string) | (nil, Failure)
  local text, unsaid = Json.encode_any(object)
  if text == nil then return nil, unsaid end
  if text:sub(1, 1) ~= "{" then
    return nil, Failure.new("a line of the client: " .. name .. " is a JSON object")
  end
  return text
end

--- Gives `screen` and `asks` each line of `input` ([`Machine.Act`]), until `input` ends.
local function hears(input: Stream.Reader, screen: Draw.Screen, asks?: Machine.Asks): (true) | (nil, Failure)
  local lines = Stream.lines(input, math.maxinteger)
  for line in lines:each() do
    -- It can hold a null, which its program must get.
    local act, unread = Shape.decode_into(line, ACT.spec, { null_value = Json.null })
    if act == nil then return nil, Failure.within(unread, "a line of the client") end
    if act.keys ~= nil then
      if asks == nil then
        return nil, Failure.new("a line of the client: this machine has no keys of a client")
      end
      local text, unsaid = object_of("keys", act.keys)
      if text == nil then return nil, unsaid end
      asks(text)
      continue
    end
    local text, unsaid = object_of("act", act.act)
    if text == nil then return nil, unsaid end
    screen:act(act.id, text)
  end
  local trouble = lines:failure()
  if trouble ~= nil then return nil, trouble end
  return true
end

--- Makes this process a machine, in a task of [`Poll.run`]: it mounts the disk at `/machine`, and has the services of the machine at
--- `/dev/machine` and those of its programs at `/srv`. `cosmic help machine` lists them. The programs that this process starts have them too, and
--- its keys.
---
---     local machine <close> = assert(Machine.open({ name = "lab" }))
---     for _, why in ipairs(machine.missing) do print(why) end
---     local done = assert(Child.run({ "cosmic", "sh", "-c", "pwd; ls /dev/machine" }, { timeout_ns = Clock.seconds(5) }))
---
--- With a disk, this changes the current directory to `/machine`, and the variables `HOME`, `PATH`, `PWD`, `XDG_CACHE_HOME` and `COSMIC_HOST_HOME`. The keys
--- add the variables of their proxy, and the one with the GitHub token if the person is signed in there. A `name` removes `XDG_CONFIG_HOME` and `XDG_STATE_HOME`.
--- So paths that do not start with `/` are on the disk from then on. Open one machine at a time in a process.
---
--- The disk and the services answer while the tasks of this process run. Close the machine after the programs that use it have ended.
---
--- Returns nil and a [`Failure`] if the disk cannot be opened, if `disk` and `address` are both given, or if nobody can connect at `serve`. Raises for a key that is not 32
--- bytes, as [`Volume.open`] does, and for a URL that [`Directory.mount`] does not take. A service that the machine
--- cannot give is in `missing`, but a machine with a `name` or `keys` fails without its keys or its other services.
function Machine.open(options: Machine.Options): (Machine.Open) | (nil, Failure)
  if not Poll.in_task() then error("machine: Machine.open outside a task of Poll.run", 2) end
  if options.disk ~= nil and options.address ~= nil then
    return nil, Failure.new("a machine has one disk: give `disk` or `address`")
  end
  local services = machine_services.new(options)
  local runs = false
  -- Also if the open raises, or if its task is cancelled.
  local _ <close> = Defer.new(function()
    if not runs then local _, _ = services:close() end
  end)
  local opened, why = services:open()
  if opened == nil then return nil, why end
  runs = true
  return { missing = services.missing, services = services }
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
--- `keys`, if it is given, starts what answers the client's questions for the keys of the machine, and returns what takes them. The function
--- that it gets sends an event, which is JSON. No program sees either of them. [`cosmic.factotum.page`] tells what they have:
---
---     {"id": "", "keys": {"id": "1", "add": {"host": "api.example.com", "key": "sk-..."}}}
---     {"id": "", "keys": {"id": "1", "done": true}}
---
--- When this returns, every program is gone, also one that has had no `eof`. When `input` ends, the screen is gone: each program that draws reads the end, and can store its state. The first program has 5 seconds to
--- end then, or none if nothing has drawn or opened the screen. It is the same if `input` fails. Returns nil and a [`Failure`] if the program cannot start, or if `input` fails or has
--- another line. On Linux this process can no longer be dumped or traced by its user from then on ([`sys.dumpable`]).
---
--- A read from `input` with no data ready must wait with [`Poll.wait`], as a non-blocking descriptor does, so that the programs
--- are served meanwhile. A write to `output` with no room must wait the same way.
function Machine.host(input: Stream.Reader, output: Stream.Writer, words: {string}, screen: Draw.Screen,
                      keys?: function(send: function(event: string)): Machine.Asks): (integer) | (nil, Failure)
  local _, _ = sys.dumpable(0)
  -- A client that is gone must not end this process before its program has stored its state.
  local ignored, unignored = process.ignore_sigpipe()
  if not ignored then return nil, Failure.new(unignored) end
  local argv, env, fds = first_program(words)
  if argv == nil then return nil, env end
  local turn = Poll.lock("machine: outside a task")
  local drew = false
  local function sends(text: string)
    if turn:acquire() == nil then return end
    local _ <close> = Defer.new(function() turn:release() end)
    -- A client that is gone ends `input` too.
    local _, _ = output:write(text)
  end
  shows(screen, function(text: string)
    drew = true
    sends(text)
  end)
  local asks = if keys ~= nil then keys(function(event: string) sends('{"id":"","keys":' .. event .. "}\n") end) else nil end
  local started, unstarted = Child.start(argv, {
    env = env, fds = fds, timeout_ns = Child.FOREVER, ends_with_parent = true, stdin = "null", stdout = 2, stderr = "inherit",
  })
  if started == nil then return nil, unstarted end
  local child <close> = started
  local trouble: Failure? = nil
  local hearing = Poll.spawn(function()
    local heard, why = hears(input, screen, asks)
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
