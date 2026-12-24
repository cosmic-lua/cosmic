--- What a command of the shell is, and what it is given to work with: its words, its streams, and the shell that runs it.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Rand = require("cosmic.rand")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

--- What a command asks of the shell that runs it.
local interface Host
  --- The directory that relative names start from.
  directory: function(Host): string
  --- A variable, or nil.
  get: function(Host, string): string?
  --- The variables a program is given.
  environment: function(Host): mut {string: string}
  --- What the descriptor `fd` is open to.
  descriptor: function(Host, integer): Flow.Open?
  --- Runs a shell of its own as the line `args` says, with this one's exported variables.
  shell: function(Host, args: {string}): integer
  --- Runs the command `argv` with the streams given, the shell's own for the others, and returns its status.
  start: function(Host, argv: {string}, streams: {integer: Flow.Open}, env?: {string: string}): integer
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
    return Flow.both(Flow.text(""), Flow.output(function(_: string): (true) | (nil, Failure)
      return true
    end))
  elseif op == "<" and name == "/dev/zero" then
    local zeros = ("\0"):rep(65536)
    return Flow.reader(Flow.input(function(): (string | false) | (nil, Failure) return zeros end))
  elseif op == "<" and (name == "/dev/urandom" or name == "/dev/random") then
    return Flow.reader(Flow.input(function(): (string | false) | (nil, Failure)
      return Rand.entropy(4096)
    end))
  end
  return nil
end

--- Opens the file `name`, at `path`, as the redirection `op` does ("<", ">", ">>" or "<>"); nil and why it cannot.
local function open_file(host: Host, name: string, path: string, op: string): (Flow.Open) | (nil, Failure)
  local special = device(host, name, op)
  if special ~= nil then return special end
  if path == "" then return nil, Failure.system(sys.ENOENT) end
  local flags = sys.O_RDONLY
  if op == ">" then
    flags = sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC
  elseif op == ">>" then
    flags = sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND
  elseif op == "<>" then
    flags = sys.O_RDWR | sys.O_CREAT
  end
  local fd, _, errno = sys.open(path, flags, 0x1b6)
  if fd == nil then return nil, Failure.system(errno) end
  local found, _ = sys.fstat(fd)
  if found ~= nil and found.kind == "dir" then
    local _, _ = sys.close(fd)
    return nil, Failure.system(sys.EISDIR)
  end
  local file = Fs.from_fd(fd)
  local function release() local _, _ = file:close() end
  local output = Flow.output(function(text: string): (true) | (nil, Failure)
    return file:write(text)
  end)
  if op == ">" or op == ">>" then return Flow.writer(output, fd, release) end
  local open = Flow.read_file(function(count: integer): (string | false) | (nil, Failure)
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
  --- The letters in the order they were given.
  order: {string}

  function has(self, letter: string): boolean
    return (self.counts[letter] or 0) > 0
  end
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
  function misused(self, why: string): never
    self:say(why .. "\nusage: " .. self.name .. " " .. self.usage)
    Flow.quit(2)
  end

  --- Reads the options of the line. `letters` holds each that there is, one that takes a value with a ":" after it;
  --- `long` gives the letter of each long name. Where `leading` is true, the first word that is no option ends them.
  function options(self, letters: string, long?: {string: string}, leading?: boolean): Options
    local names: {string: string} = long or {}
    local counts: mut {string: integer} = {}
    local values: mut {string: string} = {}
    local every: mut {string: mut {string}} = {}
    local words: mut {string} = {}
    local order: mut {string} = {}
    local args = self.args
    local i = 1
    local function takes(letter: string): boolean
      return String.contains(letters, letter .. ":")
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
          self.out:write("usage: " .. self.name .. " " .. self.usage .. "\n")
          Flow.quit(0)
        end
        local letter = names[asked]
        if letter == nil then self:misused("no option --" .. asked) end
        if takes(letter) then
          if value == nil then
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
            if value == "" then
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
        if leading == true then
          for more = i, #args do
            words[#words + 1] = Array.at(args, more)
          end
          break
        end
      end
    end
    return { counts = counts, values = values, every = every, words = words, order = order }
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
      self:misused("`" .. text .. "` is no number")
    end
    return n * by
  end

  --- `name` from the shell's directory, which a system call takes.
  function path(self, name: string): string
    if name:sub(1, 1) == "/" then return name end
    if name == "" then return "" end
    local dir = self.host:directory()
    return (if dir == "/" then "" else dir end) .. "/" .. name
  end

  --- Opens `name` to read, "-" for its input. It says why it cannot, and returns nil.
  function open(self, name: string): Flow.Input?
    if name == "-" then return self.input end
    local opened, why = open_file(self.host, name, self:path(name), "<")
    if opened == nil then
      self:fail(name .. ": " .. why.message)
      return nil
    end
    return opened.input
  end

  --- Opens `name` to read, as [`Command.open`] does; the one who asks lets go of it.
  function begin(self, name: string): Flow.Open?
    if name == "-" then return Flow.reader(self.input) end
    local opened, why = open_file(self.host, name, self:path(name), "<")
    if opened == nil then
      self:fail(name .. ": " .. why.message)
      return nil
    end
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
      local task = Poll.spawn(function()
        local ok, trouble = pcall(body)
        if ok then return end
        quit = Flow.quit_of(trouble)
        if quit == nil then error(trouble, 0) end
      end)
      tasks[#tasks + 1] = task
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

  --- What `body` returns, or nil where it was ended after `ns`.
  function limited(self, ns: integer, body: function(): integer): integer?
    local status: integer? = nil
    local quit: Flow.Quit? = nil
    local task = Poll.spawn(function()
      local ok, trouble = pcall(function() status = body() end)
      if ok then return end
      quit = Flow.quit_of(trouble)
      if quit == nil then error(trouble, 0) end
    end)
    local ok, why = task:join(ns)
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
      local input = self:open(name)
      if input ~= nil then with(input, name) end
    end
  end

  --- All that is in the file `name`, or nil, having said why.
  function read(self, name: string): string?
    local input = self:open(name)
    if input == nil then return nil end
    return input:all()
  end

  --- Opens `name` to write, "-" for its output. It ends the command where it cannot.
  function create(self, name: string, more?: boolean): Flow.Open
    if name == "-" then return Flow.writer(self.out) end
    local opened, why = open_file(self.host, name, self:path(name), if more == true then ">>" else ">" end)
    if opened == nil then self:stop(name .. ": " .. why.message) end
    return opened
  end

  --- What is at `name`, or nil where nothing is.
  function stat(self, name: string, link?: boolean): sys.Stat?
    local path = self:path(name)
    if link == true then
      local found, _ = Fs.lstat(path)
      return found
    end
    local found, _ = Fs.stat(path)
    return found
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

  --- How wide the terminal is that the output goes to, or nil where it goes to none.
  function columns(self): integer?
    local open = self.host:descriptor(1)
    local fd = if open ~= nil and open.output == self.out then open.fd else nil end
    if fd == nil then return nil end
    -- A page's shell has a terminal, though no system says so.
    if not Proc.tty(fd) and self.host:get("COSMIC_SHELL_PAGE") == nil then return nil end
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
  open_file: function(Host, string, string, string): (Flow.Open) | (nil, Failure)
end

Commands.open_file = open_file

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
  return { name = command.name, args = args, input = command.input, out = command.out, err = command.err, host = command.host, usage = command.usage, status = 0 }
end

--- The command `name` with its words and streams.
function Commands.new(name: string, args: {string}, streams: {input: Flow.Input, out: Flow.Output, err: Flow.Output}, host: Host, usage: string): Command
  return { name = name, args = args, input = streams.input, out = streams.out, err = streams.err, host = host, usage = usage, status = 0 }
end

return Commands
