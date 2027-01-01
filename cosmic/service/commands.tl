--- @public
--- Commands of this computer as files, for the programs of another one or of a machine: a program starts a command, writes
--- to it and reads from it with the calls that it uses for any file. The names are those of `cmd` in Inferno.
---
---     assert(Commands.run("cmd"))
---
--- serves them at [`Service.socket`] of `cmd` until a signal ends the program. [`Commands.open`] gives the same files as a
--- part for [`cosmic.directory`]. Whoever can open them can run any command, with the rights of the program that serves
--- them.
---
--- `README` there says what each file is, and how to run a command ([`Service.readme`]).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

--- The file `README`.
local README <const> = [[
Runs commands on the computer that serves this: start one, write to it, and read from it.

# Files

    clone        each open takes a new id, and opens the `ctl` of that id
    ID/ctl       a read gives the id. A write takes the lines below
    ID/data      a read gives what the command writes to its standard output. A write goes to its standard input, which
                 ends when the last program that had `data` open to write closes it. The command must be started
    ID/stderr    a read gives what the command writes to its standard error. If nobody has it open at the start, that is
                 discarded
    ID/wait      a read waits until the command has ended, and gives one JSON object: `pid`, `ms` (how long it ran), and
                 `code`, its exit status, or `signal`, the number of the signal that ended it. What the command left
                 running in its process group is ended first
    ID/status    a JSON object: `id`, `state` ("open", "running" or "done"), `dir`, and once the command was started,
                 `pid` and `words`

Once no program has a file of an id open, the command ends and the id is gone. `status` does not count for that. So a
command ends with the program that started it, also if the connection to it is lost. A command that writes more than is
read waits, as it does at a pipe.

# The lines of ID/ctl

    dir PATH           where the command starts. Before `exec`
    env NAME=VALUE     adds to its environment, which is else that of the service. Before `exec`
    exec WORD...       starts the command. The words are divided at blanks. A JSON list can have any words, as in
                       `exec ["grep", "a b"]`. `cosmic` as the first word is the cosmic of this service, and any other
                       is looked up in the `PATH` that the command gets. The write fails if the command cannot start
    signal NUMBER      sends a signal to the command and to those that it started in its process group
    kill               ends them at once

`signal` and `kill` do nothing once the command has ended.

# Examples

Run a command, and read what it says:

    { read id; echo exec uname -a >&0; cat $id/data; } <> clone

Give it an input, and read how it ended:

    { read id; echo exec sort >&0; printf 'b\na\n' > $id/data; cat $id/data $id/wait; } <> clone
]]

--- The most bytes of each output that wait here for a reader.
local AHEAD <const> = 1 << 16

local OUTSIDE <const> = "commands: outside a task"

--- What `ID/status` gives.
local record Status
  id: string
  state: string
  dir?: string
  pid?: integer
  words?: {string}
end

--- What `ID/wait` gives.
local record Ended
  pid: integer
  ms: integer
  code?: integer
  signal?: integer
end

--- One output of a command, which its readers share: each byte goes to one of them.
local class Output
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

--- Returns the words of `exec`.
local function words_of(value: string): ({string}) | (nil, Failure)
  local words: mut {string} = {}
  if value:sub(1, 1) == "[" then
    local list, why = Json.decode_array(value, { null_value = Json.null })
    if list == nil then return nil, why end
    for i, word in ipairs(list) do
      if not (word is string) then return nil, Failure.new("exec takes a list of strings") end
      words[i] = word
    end
  else
    for word in value:gmatch("%S+") do
      words[#words + 1] = word
    end
  end
  if #words == 0 then return nil, Failure.new("use: exec WORD...") end
  return words
end

local function line(value: Status | Ended): string
  return assert(Json.encode_any(value)) .. "\n"
end

--- One id, and its command once that is started.
local class Command
  id: string
  mut dir?: string
  env: mut {string: string}
  mut words?: {string}
  mut child?: Child.Handle
  mut data?: Output
  mut stderr?: Output
  --- Held during a write to the standard input.
  feeding: Poll.Lock
  mut ended?: Ended
  --- Why nobody can say how the command ended.
  mut trouble?: Failure
  --- Wakes those that wait for the end.
  over: Poll.Notifier
  --- The number of opens of the files that keep the command, and those of `data` that write and of `stderr`.
  mut users: integer
  mut writers: integer
  mut listeners: integer

  function start(self, words: {string}): (true) | (nil, Failure)
    if self.child ~= nil then
      return nil, Failure.new("this id has had its command: open clone for another one")
    end
    local all = Env.all()
    for name, value in pairs(self.env) do
      all[name] = value
    end
    local env: {string: string} = all
    local argv: {string} = words
    local fds: {integer: integer | string}? = nil
    if words[1] == "cosmic" then
      local own, own_env, own_fds = Proc.relaunch_command(table.move(words, 2, #words, 1, {}), env, nil, false)
      if own == nil then return nil, own_env end
      argv, env, fds = own, own_env!, own_fds
    else
      local found, missing = Proc.find(words[1]!, all["PATH"])
      if found == nil then return nil, Failure.within(missing, words[1]!) end
      argv = { found, table.unpack(words, 2) }
    end
    local heard = self.listeners > 0
    local child, why = Child.start(argv, {
      env = env, fds = fds, cwd = self.dir, timeout_ns = Child.FOREVER, ends_with_parent = true, capture_limit = AHEAD,
      stdin = "stream", stdout = "stream", stderr = if heard then "stream" else "null" end,
    })
    if child == nil then return nil, why end
    local started = Clock.monotonic_ns()
    self.child, self.words = child, words
    self.data = { stream = assert(child.stdout_stream), turn = Poll.lock(OUTSIDE) }
    if heard then
      self.stderr = { stream = assert(child.stderr_stream), turn = Poll.lock(OUTSIDE) }
    end
    local _ = Poll.spawn(function()
      local result, unwaited = child:wait()
      if result == nil then
        self.trouble = unwaited
      else
        self.ended = {
          pid = child.pid, ms = (Clock.monotonic_ns() - started) // 1000000, code = result.code, signal = result.signal,
        }
      end
      self.over:notify_all()
    end)
    return true
  end

  function signal(self, signal: integer): (true) | (nil, Failure)
    local child = self.child
    if child == nil then return nil, Failure.new("exec starts the command first") end
    if self.ended ~= nil then return true end
    local sent, why = child:stop(signal)
    -- It may have ended just now.
    if sent == nil and why.errno ~= sys.ESRCH and why.errno ~= 0 then return nil, why end
    return true
  end

  function take(self, name: string, value: string): (true) | (nil, Failure)
    if name == "exec" then
      local words, why = words_of(value)
      if words == nil then return nil, why end
      return self:start(words)
    elseif name == "kill" then
      return self:signal(sys.SIGKILL)
    elseif name == "signal" then
      local number = math.tointeger(tonumber(value))
      if number == nil or number < 1 or number > 64 then
        return nil, Failure.new("use: signal NUMBER, from 1 to 64")
      end
      return self:signal(number)
    elseif name == "dir" or name == "env" then
      if self.child ~= nil then return nil, Failure.new(name .. " comes before exec") end
      if name == "dir" then
        if value == "" then return nil, Failure.new("use: dir PATH") end
        self.dir = value
        return true
      end
      local variable, text = value:match("^([^=]+)=(.*)$")
      if variable == nil then return nil, Failure.new("use: env NAME=VALUE") end
      self.env[variable] = text or ""
      return true
    end
    return nil, Failure.new("ctl takes dir, env, exec, signal and kill, not " .. name)
  end

  --- Returns what the file of an output has open. A program whose read was cut off as its reply came asks again at the
  --- same offset, and has the same bytes again. `none` is why there is no output.
  function reads(self, output: function(): Output?, none: string): function(integer, integer): (string) | (nil, Failure)
    -- What came and was not given yet is in `rest`.
    local last, last_at, rest = "", -1, ""
    return function(at: integer, count: integer): (string) | (nil, Failure)
      if at == last_at then rest = last .. rest end
      if rest == "" then
        local from = output()
        if from == nil then return nil, Failure.new(none) end
        local got, why = from:read(count)
        if got == nil then return nil, why end
        rest = got
      end
      last, last_at = rest:sub(1, count), at
      rest = rest:sub(count + 1)
      return last
    end
  end

  function feed(self, bytes: string): (true) | (nil, Failure)
    local child = self.child
    local input = if child ~= nil then child.stdin_stream else nil end
    if input == nil then return nil, Failure.new("exec starts the command first") end
    local held, unheld = self.feeding:acquire()
    if held == nil then return nil, unheld end
    local _ <close> = Defer.new(function() self.feeding:release() end)
    return input:write(bytes)
  end

  --- Waits for the end of the command, and returns what `wait` gives.
  function result(self): (string) | (nil, Failure)
    while true do
      local ended, trouble = self.ended, self.trouble
      if ended ~= nil then return line(ended) end
      if trouble ~= nil then return nil, trouble end
      local woken, why = self.over:wait()
      if woken == nil then return nil, why end
    end
  end

  function status(self): string
    local child = self.child
    local state = if child == nil then "open" elseif self.ended ~= nil or self.trouble ~= nil then "done" else "running" end
    return line({
      id = self.id, state = state, dir = self.dir, pid = if child ~= nil then child.pid else nil end, words = self.words,
    })
  end

  --- Ends the command, if it still runs.
  function close(self)
    local child = self.child
    if child ~= nil then local _, _ = child:close() end
  end
end

local record Commands
end

--- Returns what is at each path, for a program that serves the files itself, in a task of [`Poll.run`]. The commands end as
--- it stops to serve them.
---
---     local files <close> = assert(Directory.serve("/cmd", Commands.open()))
function Commands.open(): Service.At
  local ids: mut {string: Command} = {}

  --- Returns `file` for one that keeps `command` while it is open. `counts` has the changes of the counts beside `users`.
  local function keeps(command: Command, mode: integer, counts: function(Directory.How, integer),
                       opens: function(): Directory.Open): Directory.File
    return { mode = mode, open = function(how: Directory.How): Directory.Open
      command.users = command.users + 1
      counts(how, 1)
      local its = opens()
      return { read = its.read, write = its.write, close = function(_: boolean): true
        counts(how, -1)
        command.users = command.users - 1
        if command.users == 0 then
          ids[command.id] = nil
          command:close()
        end
        return true
      end }
    end }
  end

  local function plain(_: Directory.How, _: integer) end

  local function ctl(command: Command): Directory.File
    local control = assert(Service.control(function(): string return command.id .. "\n" end,
      function(name: string, value: string): (true) | (nil, Failure)
        return command:take(name, value)
      end)("", ""))
    return keeps(command, 0x180, plain, function(): Directory.Open
      return assert(assert(control.open)({ reads = true, writes = true, appends = false, empties = false }))
    end)
  end

  local function files(command: Command): Service.At
    return Service.folder({
      ctl = Service.file(ctl(command)),
      data = Service.file(keeps(command, 0x180, function(how: Directory.How, by: integer)
        if not how.writes then return end
        command.writers = command.writers + by
        local child = command.child
        local input = if child ~= nil then child.stdin_stream else nil end
        if command.writers == 0 and input ~= nil then local _, _ = input:close() end
      end, function(): Directory.Open
        return {
          read = command:reads(function(): Output? return command.data end, "exec starts the command first"),
          write = function(bytes: string): (true) | (nil, Failure) return command:feed(bytes) end,
        }
      end)),
      stderr = Service.file(keeps(command, 0x100, function(_: Directory.How, by: integer)
        command.listeners = command.listeners + by
      end, function(): Directory.Open
        return { read = command:reads(function(): Output? return command.stderr end,
          "open stderr before exec, which starts the command") }
      end)),
      wait = Service.file(keeps(command, 0x100, plain, function(): Directory.Open
        return { read = function(at: integer, count: integer): (string) | (nil, Failure)
          local text, why = command:result()
          if text == nil then return nil, why end
          return text:sub(at + 1, at + count)
        end }
      end)),
      status = Service.file({ read = function(): string return command:status() end }),
    })
  end

  local clone: Directory.File = { mode = 0x180, open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
    local id, why = Rand.id()
    if id == nil then return nil, why end
    local command: Command = {
      id = id, dir = nil, env = {}, words = nil, child = nil, data = nil, stderr = nil, feeding = Poll.lock(OUTSIDE), ended = nil,
      trouble = nil, over = Poll.notifier(), users = 0, writers = 0, listeners = 0,
    }
    ids[id] = command
    return assert(ctl(command).open)(how)
  end }

  return Service.folder({ README = Service.readme(README), clone = Service.file(clone) }, {
    names = function(): {string}
      local names: mut {string} = {}
      for id in pairs(ids) do
        names[#names + 1] = id
      end
      table.sort(names)
      return names
    end,
    find = function(id: string): Service.At?
      local command = ids[id]
      return if command ~= nil then files(command) else nil end
    end,
  })
end

--- Serves the commands of this computer as the service `name` until a signal comes ([`Service.run`]). They end with it.
--- @entry a program that gives out the commands of its computer
function Commands.run(name: string): (true) | (nil, Failure)
  return Service.run(name, Commands.open)
end

return Commands
