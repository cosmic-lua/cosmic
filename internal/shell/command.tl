--- What a command of the shell is, and what it is given to work with: its words, its streams, and the shell that runs it.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.shell.descriptor")
local type Environment = require("internal.shell.environment")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Machine = require("internal.shell.machine")
local Mounts = require("internal.cosmic.mounts")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")

--- What a command asks of the shell that runs it.
local interface Host
  --- Makes the process ready to make a file for the shell: with its `umask`.
  ready: function(Host)
  --- The directory that relative names start from.
  directory: function(Host): string
  --- The path that a system call takes for `name`, which starts from that directory if it is relative.
  place: function(Host, name: string): string
  --- The mounts of the shell, if it has changed its own.
  mut names?: Environment.Names
  --- A variable, or nil.
  get: function(Host, string): string?
  --- The variables a program is given.
  environment: function(Host): mut {string: string}
  --- What the descriptor `fd` is open to.
  descriptor: function(Host, integer): Flow.Open?
  --- Runs a shell of its own as the line `args` says, with this one's exported variables.
  shell: function(Host, args: {string}): integer
  --- Runs the command `argv` with the streams given, the shell's own for the others, and returns its status.
  start: function(Host, argv: {string}, streams: {integer: Flow.Open}, env?: {string: string}, directory?: string): integer
end

--- The files that every shell has, whether the system does or not.
local function device(host: Host, name: string, op: string): Flow.Open?
  local fd = math.tointeger(tonumber(name:match("^/dev/fd/(%d+)$") or ""))
  if name == "/dev/stdin" then
    fd = 0
  elseif name == "/dev/stdout" then
    fd = 1
  elseif name == "/dev/stderr" then
    fd = 2
  end
  if fd ~= nil then
    local open = host:descriptor(fd)
    if open == nil then return nil end
    return open:hold()
  end
  if name == "/dev/null" then
    -- A program is given the system's own.
    local own, _, _ = sys.open(name, sys.O_RDWR, 0)
    return Flow.both(Flow.text(""), Flow.output(function(_: string): (true) | (nil, Failure)
      return true
    end), own, if own ~= nil then function(): Failure?
      local _, _, _ = sys.close(own)
      return nil
    end else nil end)
  elseif op == "<" and name == "/dev/zero" then
    local zeros = ("\0"):rep(65536)
    return Flow.reader(Flow.input(function(): (string | false) | (nil, Failure)
      Flow.breathe()
      return zeros
    end))
  elseif op == "<" and (name == "/dev/urandom" or name == "/dev/random") then
    return Flow.reader(Flow.input(function(): (string | false) | (nil, Failure)
      return Rand.entropy(4096)
    end))
  end
  return nil
end

--- What opening a named pipe to write gives while nothing reads it, on Linux and macOS alike.
local ENXIO <const> = 6

--- How many files [`Command.stats`] asks for at the same time.
local TOGETHER <const> = 16

--- How often a redirection opened each named pipe to write, by its device and inode.
local writers: mut {string: integer} = {}

local function pipe_of(there: sys.Stat): string
  return tostring(there.dev) .. ":" .. tostring(there.ino)
end

--- Closes `file`: why what was written to it may not all be kept, nil where it is.
local function closed(file: Fs.File): Failure?
  local _, why = file:close()
  return why
end

--- An output to `file`, and what closes it. A write that failed ended its command, which said so: the close then says
--- nothing.
local function writing(file: Fs.File): Flow.Output, function(): Failure?
  local told = false
  local output = Flow.output(function(text: string): (true) | (nil, Failure)
    local ok, why = file:write(text)
    if ok == nil then
      told = true
      return nil, why
    end
    return true
  end)
  return output, function(): Failure?
    local lost = closed(file)
    return if told then nil else lost end
  end
end

--- Opens the named pipe `there`, whose other end another task of this process may open: so it waits as a task does.
local function open_fifo(path: string, flags: integer, there: sys.Stat): (Flow.Open) | (nil, Failure)
  local pipe = pipe_of(there)
  local before = writers[pipe] or 0
  while true do
    local fd, why, errno = sys.open(path, flags | sys.O_NONBLOCK, 0)
    if fd ~= nil then
      local file = Fs.from_fd(fd)
      local function release(): Failure? return closed(file) end
      if (flags & sys.O_WRONLY) ~= 0 then
        writers[pipe] = (writers[pipe] or 0) + 1
        return Flow.writer(Flow.output(function(text: string): (true) | (nil, Failure)
          return Descriptor.write(fd, text)
        end), nil, release)
      end
      -- With no writer it is at its end, and nothing says so but that a read returns at once.
      local first: string? = nil
      local pause = 1000000
      while first == nil do
        local data, _, refused = sys.read(fd, 65536)
        if data == nil and refused == sys.EAGAIN then break end
        if data ~= nil and data ~= "" then first = data end
        -- One that came and went with no word leaves it readable for good, but not on macOS. There one that
        -- a redirection of this shell opened is known by the count, and another is missed.
        if first ~= nil or (writers[pipe] or 0) ~= before then break end
        local come, late = Poll.readable(fd, pause)
        if come ~= nil then break end
        if late.kind ~= "timeout" then
          local _ = release()
          Flow.give_up(late)
        end
        pause = math.min(pause * 2, 50000000)
      end
      local input = Flow.input(function(): (string | false) | (nil, Failure)
        Flow.rest()
        return Descriptor.read(fd, Machine.pipe_wait())
      end)
      input:back(first or "")
      return Flow.reader(input, nil, release)
    end
    if errno ~= ENXIO then return nil, Failure.of_errno(errno, why) end
    local ok, late = Clock.sleep(5000000)
    if ok == nil then Flow.give_up(late) end
  end
end

--- The most bytes that [`at_once`] gives: what the server of a disk sends with its answer to an open.
local AT_ONCE <const> = 65536

--- Returns all that is in the file at `path` if another program serves it and it is short: to ask for that is one question,
--- and to open it, read it and close it is four. Returns false for any other file, and nil and why if it cannot be read.
local function at_once(path: string): (string | false) | (nil, Failure)
  local mounted = Mounts.now
  if mounted == nil then return false end
  local text, why, errno = mounted.whole(path, AT_ONCE, true)
  if text ~= nil then
    if #text < AT_ONCE then return text end
    return false
  end
  if why == "" then return false end
  local refused = Failure.of_errno(errno, why)
  -- The command was stopped while the program that serves the file had not answered.
  if errno == sys.EINTR then Flow.give_up(refused) end
  return nil, refused
end

--- Opens the file `name`, at `path`, as the redirection `op` does ("<", ">", ">>", "<>", or ">!" for a file that must be
--- new); nil and why it cannot. With `once`, the file is read once from its start to its end, so it need not stay open.
local function open_file(host: Host, name: string, path: string, op: string, once?: boolean): (Flow.Open) | (nil, Failure)
  local special = device(host, name, op)
  if special ~= nil then return special end
  if path == "" then return nil, Failure.system(sys.ENOENT) end
  host:ready()
  if once == true then
    local text, refused = at_once(path)
    if text == nil then return nil, refused end
    if text ~= false then return Flow.reader(Flow.text(text)) end
  end
  local flags = sys.O_RDONLY
  if op == ">!" then
    flags = sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL
  elseif op == ">" then
    flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC
  elseif op == ">>" then
    flags = sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND
  elseif op == "<>" then
    flags = sys.O_RDWR | sys.O_CREAT
  end
  -- No program serves a named pipe, and to ask it what is there can be a wait.
  local there: sys.Stat? = nil
  if op ~= "<>" and not volume_calls.serves(path) then
    local found, _ = sys.stat(path)
    there = found
  end
  if there ~= nil and there.kind == "fifo" then
    return open_fifo(path, if op == "<" then sys.O_RDONLY else sys.O_WRONLY end, there)
  end
  local fd, why, errno = sys.open(path, flags, 0x1b6)
  if fd == nil then
    local refused = Failure.of_errno(errno, why)
    -- The command was stopped while the program that serves the file had not answered.
    if errno == sys.EINTR then Flow.give_up(refused) end
    return nil, refused
  end
  local found, _ = sys.fstat(fd)
  if found ~= nil and found.kind == "dir" then
    local _, _ = sys.close(fd)
    return nil, Failure.system(sys.EISDIR)
  end
  if found ~= nil and found.kind == "fifo" then
    writers[pipe_of(found)] = (writers[pipe_of(found)] or 0) + 1
  end
  local file = Fs.from_fd(fd)
  local output, release = writing(file)
  if op == ">" or op == ">>" or op == ">!" then return Flow.writer(output, fd, release) end
  -- A read of a file that says no size, as one of events that a program serves, can wait.
  local waits = found ~= nil and found.size == 0
  local open = Flow.read_file(function(count: integer): (string | false) | (nil, Failure)
    if waits then Flow.rest() end
    return file:read(count)
  end, fd, release)
  if op == "<" then return open end
  return Flow.both(open.input or Flow.text(""), output, fd, release)
end

--- The options a line gave a command.
local class Options
  --- How often each was given, by its letter.
  counts: {string: integer}
  --- The value of each that takes one: the last given.
  values: {string: string}
  --- Every value of each, in order.
  every: {string: {string}}
  --- The words that are no option.
  words: {string}
  --- For each word before a `--`, how many options were given before it.
  before: {integer}
  --- The letters in the order they were given.
  order: {string}

  function has(self, letter: string): boolean
    return (self.counts[letter] or 0) > 0
  end
end

--- What [`Command.ahead`] gives where it does not ask.
local function unasked(_: integer): sys.Stat?
  return nil
end

local class Command
  name: string
  args: {string}
  input: Flow.Input
  out: Flow.Output
  err: Flow.Output
  host: Host
  --- The line of its help.
  usage: string
  --- What its status is unless it says another: 1 once [`Command.fail`] was called.
  mut status: integer
  --- The files it opened, which are closed once it has ended.
  opened: mut {Flow.Open}

  --- Says `text` on the error stream, after the command's name.
  function say(self, text: string)
    self.out:flush()
    self.err:write(self.name .. ": " .. text .. "\n")
    self.err:flush()
  end

  --- Says what went wrong, and goes on.
  function fail(self, why: string | Failure)
    self:say(if why is string then why else tostring(why) end)
    if self.status == 0 then self.status = 1 end
  end

  --- Ends the command with a status, saying why.
  function stop(self, why: string, status?: integer): never
    self:say(why)
    Flow.quit(status or 1)
  end

  --- Ends a command whose line is wrong.
  --- The line that says how it is used.
  function use(self): string
    return "usage: " .. self.name .. (if self.usage == "" then "" else " " .. self.usage end)
  end

  function misused(self, why: string): never
    self:say(why .. "\n" .. self:use())
    Flow.quit(2)
  end

  --- Reads the options of the line. `letters` holds each that there is, one that takes a value with a ":" after it, and
  --- one whose value may be left away, which stands in the same word where it does not, with "::";
  --- `long` gives the letter of each long name. Where `leading` is true, the first word that is no option ends them.
  function options(self, letters: string, long?: {string: string}, leading?: boolean): Options
    local names: {string: string} = long or {}
    local counts: mut {string: integer} = {}
    local values: mut {string: string} = {}
    local every: mut {string: mut {string}} = {}
    local words: mut {string} = {}
    local order: mut {string} = {}
    local before: mut {integer} = {}
    local args = self.args
    local i = 1
    local function takes(letter: string): boolean
      return String.contains(letters, letter .. ":")
    end
    local function may_take(letter: string): boolean
      return String.contains(letters, letter .. "::")
    end
    local function given(letter: string, value?: string)
      counts[letter] = (counts[letter] or 0) + 1
      order[#order + 1] = letter
      if value ~= nil then
        values[letter] = value
        local list = every[letter] or {}
        list[#list + 1] = value
        every[letter] = list
      end
    end
    while i <= #args do
      local word = Array.at(args, i)
      i = i + 1
      if word == "--" then
        for at = i, #args do
          words[#words + 1] = Array.at(args, at)
        end
        break
      elseif word:sub(1, 2) == "--" then
        local name, value = word:match("^%-%-([^=]+)=(.*)$")
        local asked = name or word:sub(3)
        if asked == "help" and names["help"] == nil then
          self.out:write(self:use() .. "\n")
          Flow.quit(0)
        end
        local letter = names[asked]
        if letter == nil then self:misused("no option --" .. asked) end
        if takes(letter) then
          if value == nil and may_take(letter) then
            value = ""
          elseif value == nil then
            value = args[i]
            i = i + 1
            if value == nil then self:misused("--" .. asked .. " takes a value") end
          end
          given(letter, value)
        else
          if value ~= nil then self:misused("--" .. asked .. " takes no value") end
          given(letter)
        end
      elseif word:sub(1, 1) == "-" and #word > 1 then
        local at = 2
        while at <= #word do
          local letter = word:sub(at, at)
          at = at + 1
          if letter == ":" or not String.contains(letters, letter) then
            self:misused("no option -" .. letter)
          end
          if takes(letter) then
            local value: string? = word:sub(at)
            if value == "" and not may_take(letter) then
              value = args[i]
              i = i + 1
            end
            if value == nil then self:misused("-" .. letter .. " takes a value") end
            given(letter, value)
            break
          end
          given(letter)
        end
      else
        words[#words + 1] = word
        before[#before + 1] = #order
        if leading == true then
          for more = i, #args do
            words[#words + 1] = Array.at(args, more)
          end
          break
        end
      end
    end
    return { counts = counts, values = values, every = every, words = words, before = before, order = order }
  end

  --- The number an option was given, `otherwise` where it was not.
  function count(self, options: Options, letter: string, otherwise: integer): integer
    local text = options.values[letter]
    if text == nil then return otherwise end
    return self:size(text)
  end

  --- A number, with `k`, `M` or `G` after it for its multiples.
  function size(self, text: string): integer
    local digits, unit = text:match("^([-+]?%d+)([a-zA-Z]*)$")
    local n = math.tointeger(tonumber(digits or ""))
    local times: {string: integer} = { [""] = 1, b = 512, c = 1, w = 2, k = 1024, K = 1024, KB = 1000, kB = 1000, m = 1048576, M = 1048576, MB = 1000000, g = 1073741824, G = 1073741824, GB = 1000000000 }
    local by = times[unit or ""]
    if n == nil or by == nil or n > (1 << 40) or n < -(1 << 40) then
      self:misused("`" .. text .. "` is not a number")
    end
    return n * by
  end

  --- `name` from the shell's directory, which a system call takes.
  function path(self, name: string): string
    return if name == "" then "" else self.host:place(name) end
  end

  --- Opens `name` to read, "-" for its input. It says why it cannot, and returns nil. With `follows`, what is added to the
  --- file later can be read too.
  function open(self, name: string, follows?: boolean): Flow.Input?
    local opened = self:begin(name, follows)
    return if opened ~= nil then opened.input else nil end
  end

  --- Closes what the command opened and did not let go of. It says what was not kept of what it wrote, and returns whether
  --- all was.
  function close(self): boolean
    local kept = true
    for _, one in ipairs(self.opened) do
      if one.users > 0 then one:drop() end
      local lost = one.lost
      if lost ~= nil then
        -- Nothing is said of what Ctrl-C ended.
        if lost.errno ~= sys.EINTR then self:say(lost.message) end
        kept = false
      end
    end
    return kept
  end

  --- Opens `name` to read, as [`Command.open`] does; one that opens many lets go of each.
  function begin(self, name: string, follows?: boolean): Flow.Open?
    if name == "-" then return Flow.reader(self.input) end
    local opened, why = open_file(self.host, name, self:path(name), "<", follows ~= true)
    if opened == nil then
      self:fail(name .. ": " .. why.message)
      return nil
    end
    self.opened[#self.opened + 1] = opened
    return opened
  end

  --- `name` in the directory `dir`.
  function join(self, dir: string, name: string): string
    if dir == "" then return name end
    return if dir:sub(-1) == "/" then dir .. name else dir .. "/" .. name end
  end

  --- The names in the directory `name`, in order, or nil, having said why.
  function names(self, name: string): {string}?
    local names, why = Fs.list(self:path(name))
    if names == nil then
      self:fail(name .. ": " .. why.message)
      return nil
    end
    return names
  end

  --- The names in the directory `name` with the kind of each, or nil, having said why. It says nothing of one that is no
  --- directory where that is only `supposed`.
  function kinds(self, name: string, supposed?: boolean): {string: sys.Kind}?
    local kinds, why, errno = sys.readdir(self:path(name))
    if kinds == nil then
      if supposed == true and errno == sys.ENOTDIR then return nil end
      self:fail(name .. ": " .. why)
      return nil
    end
    return kinds
  end

  --- Waits, unless the command is stopped.
  function pause(self, ns: integer)
    self.out:flush()
    local ok, why = Clock.sleep(ns)
    if ok == nil then Flow.give_up(why) end
  end

  --- Runs `count` tasks of `body` beside one another, until all have ended.
  function together(self, count: integer, body: function())
    local tasks: mut {Poll.Task} = {}
    local why: Failure? = nil
    local quit: Flow.Quit? = nil
    for _ = 1, count do
      tasks[#tasks + 1] = Flow.spawn(body, function(by: Flow.Quit) quit = by end)
    end
    for _, task in ipairs(tasks) do
      local ok, trouble = task:join()
      if (ok == nil or quit ~= nil) and why == nil then
        why = trouble or Failure.cancelled()
        for _, other in ipairs(tasks) do
          other:cancel()
        end
      end
    end
    if quit ~= nil then error(quit, 0) end
    if why ~= nil then Flow.give_up(why) end
  end

  --- Returns what is at each of `names`, as [`Command.stat`] has it; one that is not there is left out. It asks for some at
  --- the same time, so that files of a program far away take a few waits and not one for each.
  function stats(self, names: {string}, link: boolean): {string: sys.Stat}
    local found: mut {string: sys.Stat} = {}
    local next_one = 0
    self:together(math.min(#names, TOGETHER), function()
      while next_one < #names do
        next_one = next_one + 1
        local name = names[next_one]!
        local at = self:stat(name, link)
        if at ~= nil then found[name] = at end
      end
    end)
    return found
  end

  --- Returns what gives the status of the `i`th of `names` in the directory `dir`, called for each in turn: where a
  --- program serves them it asks for a few at the same time, as [`Command.stats`] does, but not for all, as the first can be
  --- enough. It gives nil for one that is not there, and for each of the system's, which answers the caller at once.
  function ahead(self, dir: string, names: {string}, link: boolean): function(i: integer): sys.Stat?
    if #names < 2 or not volume_calls.serves(self:path(self:join(dir, names[1]!))) then
      return unasked
    end
    local found: {string: sys.Stat} = {}
    return function(i: integer): sys.Stat?
      if i % TOGETHER == 1 then
        local paths: mut {string} = {}
        for next_one = i, math.min(i + TOGETHER - 1, #names) do
          paths[#paths + 1] = self:join(dir, names[next_one]!)
        end
        found = self:stats(paths, link)
      end
      return found[self:join(dir, names[i]!)]
    end
  end

  --- What `body` returns, or nil where it was ended after `ns`.
  function limited(self, ns: integer, body: function(): integer): integer?
    local status: integer? = nil
    local quit: Flow.Quit? = nil
    local task = Flow.spawn(function() status = body() end, function(by: Flow.Quit) quit = by end)
    -- The longest wait there is, of 24 days, is as good as one without an end.
    local ok, why = task:join(if ns > 2147483647000000 then nil else ns end)
    if ok ~= nil then
      if quit ~= nil then error(quit, 0) end
      return status
    end
    task:cancel()
    local _, _ = task:join()
    if why.kind ~= "timeout" then Flow.give_up(why) end
    return nil
  end

  --- Its inputs in turn: each of `names`, or its own input where there are none.
  function each(self, names: {string}, with: function(Flow.Input, string))
    if #names == 0 then
      with(self.input, "-")
      return
    end
    for _, name in ipairs(names) do
      local open = self:begin(name)
      if open ~= nil then
        with(open.input!, name)
        open:drop()
      end
    end
  end

  --- All that is in the file `name`, or nil, having said why.
  function read(self, name: string): string?
    local open = self:begin(name)
    if open == nil then return nil end
    local text = open.input!:all()
    open:drop()
    return text
  end

  --- Opens `name` to write, "-" for its output. It says why it cannot, and returns nil.
  function try_create(self, name: string, more?: boolean): Flow.Open?
    if name == "-" then return Flow.writer(self.out) end
    local opened, why = open_file(self.host, name, self:path(name), if more == true then ">>" else ">" end)
    if opened == nil then
      self:fail(name .. ": " .. why.message)
      return nil
    end
    self.opened[#self.opened + 1] = opened
    return opened
  end

  --- Opens `name` to write, as [`Command.try_create`] does; it ends the command where it cannot.
  function create(self, name: string, more?: boolean): Flow.Open
    local opened = self:try_create(name, more)
    if opened == nil then Flow.quit(1) end
    return opened
  end

  --- Opens `name` to write from byte `seek`, and leaves what is before; what is after stays where `keeps`. It ends the
  --- command where it cannot.
  function amend(self, name: string, seek: integer, keeps: boolean): Flow.Open
    local fd, why, errno = sys.open(self:path(name), sys.O_WRONLY | sys.O_CREAT, 0x1b6)
    if fd == nil then self:stop(name .. ": " .. Failure.of_errno(errno, why).message) end
    local output, release = writing(Fs.from_fd(fd))
    local open = Flow.writer(output, fd, release)
    self.opened[#self.opened + 1] = open
    local found, _ = sys.fstat(fd)
    if not keeps and found ~= nil and found.kind == "file" then
      local done, _, refused = sys.ftruncate(fd, seek)
      if not done then self:stop(name .. ": " .. sys.errno_message(refused)) end
    end
    if seek > 0 then
      local place, _, refused = sys.lseek(fd, seek, sys.SEEK_SET)
      if place == nil then self:stop(name .. ": " .. sys.errno_message(refused)) end
    end
    return open
  end

  --- What is at `name`, or nil where nothing is.
  function stat(self, name: string, link?: boolean): sys.Stat?
    local found, _, _ = self:look(name, link)
    return found
  end

  --- What `at`, which is at `name`, leads to: itself where it is no link, and nil where it leads to nothing.
  function behind(self, name: string, at: sys.Stat?): sys.Stat?
    return if at ~= nil and at.kind == "link" then self:stat(name) else at end
  end

  --- Returns what is at `name`. Returns nil, the reason and an errno if it finds nothing there, or if a server does not answer.
  function look(self, name: string, link?: boolean): (sys.Stat) | (nil, string, integer)
    local ask = if link == true then sys.lstat else sys.stat end
    local found, why, errno = ask(self:path(name))
    if found ~= nil then return found end
    -- The command was stopped while the server had not answered.
    if errno == sys.EINTR then Flow.give_up(Failure.of_errno(errno, why)) end
    return nil, why, errno
  end

  --- The files `names`, open together, or its own input where there are none; one that cannot be opened is left out.
  function inputs(self, names: {string}): {Flow.Input}
    if #names == 0 then return { self.input } end
    local out: mut {Flow.Input} = {}
    for _, name in ipairs(names) do
      local input = self:open(name)
      if input ~= nil then out[#out + 1] = input end
    end
    return out
  end

  --- Whether `name` is the file that the command prints to, which would then grow without end. It says so.
  function feeds_itself(self, name: string): boolean
    local open = self.host:descriptor(1)
    local fd = if open ~= nil and open.output == self.out then open.fd else nil end
    if fd == nil then return false end
    local mounted = Mounts.now
    -- A file that a program serves is never one of the system's, and to ask for it can be a wait.
    if name ~= "-" and (mounted == nil or not mounted.holds(fd)) and volume_calls.serves(self:path(name)) then
      return false
    end
    local to, _ = sys.fstat(fd)
    if to == nil or to.kind ~= "file" or to.size == 0 then return false end
    local from: sys.Stat? = nil
    if name == "-" or name == "/dev/stdin" then
      local given = self.host:descriptor(0)
      if given ~= nil and given.input == self.input and given.fd ~= nil then
        local at, _, _ = sys.lseek(given.fd!, 0, sys.SEEK_CUR)
        local found, _ = sys.fstat(given.fd!)
        local left = #self.input.held - self.input.at + 1
        -- At its end there is nothing that could feed it.
        if found ~= nil and at ~= nil and at - left < found.size then from = found end
      end
    else
      from = self:stat(name)
    end
    if from == nil or from.dev ~= to.dev or from.ino ~= to.ino then
      return false
    end
    self:fail(name .. ": input file is output file")
    return true
  end

  function is_dir(self, name: string): boolean
    local found = self:stat(name)
    return found ~= nil and found.kind == "dir"
  end

  --- Handles what a call that changes something returned: says why it failed.
  function did(self, name: string, ok: boolean?, why: Failure?): boolean
    if ok ~= nil then return true end
    self:fail(name .. ": " .. (if why ~= nil then why.message else "failed" end))
    return false
  end

  --- Has `name`, which takes the place of a file that was as `at`, belong to the one it belonged to.
  function give(self, name: string, at: sys.Stat)
    local now = self:stat(name)
    if now == nil or (now.uid == at.uid and now.gid == at.gid) then return end
    local done, _, _ = sys.chown(self:path(name), at.uid, at.gid)
    -- A change of owner takes the set-user bit away.
    if done then local _, _, _ = sys.chmod(self:path(name), at.mode & 0xfff) end
  end

  --- How wide the terminal is that the output goes to, or nil where it goes to none.
  function columns(self): integer?
    local open = self.host:descriptor(1)
    local fd = if open ~= nil and open.output == self.out then open.fd else nil end
    if fd == nil then return nil end
    -- A page's shell has a terminal where it began, though no system says so.
    if not Proc.tty(fd) and not (Machine.in_page() and fd <= 2) then return nil end
    local said = math.tointeger(tonumber(self.host:get("COLUMNS") or ""))
    if said ~= nil and said > 0 then return said end
    local size, _ = sys.winsize(fd)
    return if size ~= nil and size.columns > 0 then size.columns else 80 end
  end

  --- Whether the person says yes to `question`.
  function agreed(self, question: string): boolean
    self.out:flush()
    self.err:write(self.name .. ": " .. question .. " ")
    self.err:flush()
    local line = self.input:line()
    return line ~= false and line:find("^%s*[yY]") ~= nil
  end

  --- The words after the last `/` of `name`.
  function base(self, name: string): string
    local bare = name:gsub("/+$", "")
    if bare == "" then return if name == "" then "" else "/" end end
    return bare:match("[^/]*$") or bare
  end
end

local record Applet
  --- What follows its name on a line.
  usage: string
  --- One line of what it does.
  about: string
  run: function(Command): integer
end

local type Applets = {string: Applet}

local record Commands
  type Host = Host
  type Input = Flow.Input
  type Output = Flow.Output
  type Options = Options
  type Command = Command
  type Applet = Applet
  type Applets = Applets
  open_file: function(Host, string, string, string, once?: boolean): (Flow.Open) | (nil, Failure)
  at_once: function(string): (string | false) | (nil, Failure)
end

Commands.open_file = open_file
Commands.at_once = at_once

--- The words of `list` after the first `count`.
function Commands.after(list: {string}, count: integer): mut {string}
  local out: mut {string} = {}
  for i, word in ipairs(list) do
    if i > count then out[#out + 1] = word end
  end
  return out
end

--- `command` with other words.
function Commands.with(command: Command, args: {string}): Command
  return { name = command.name, args = args, input = command.input, out = command.out, err = command.err, host = command.host, usage = command.usage, status = 0, opened = command.opened }
end

--- The command `name` with its words and streams.
function Commands.new(name: string, args: {string}, streams: {input: Flow.Input, out: Flow.Output, err: Flow.Output}, host: Host, usage: string): Command
  return { name = name, args = args, input = streams.input, out = streams.out, err = streams.err, host = host, usage = usage, status = 0, opened = {} }
end

return Commands
