--- The programs a shell starts. In a system's process they are its programs, found on `PATH`; `cosmic` is this program,
--- whatever `PATH` has. In a web page there are none but those the page runs, which it names in `COSMIC_SHELL_PAGE`.
---
--- The page is asked by streams it serves at `/dev/url/`: `exec:<id>:<json>` starts a program and gives its status,
--- `in:<id>`, `out:<id>` and `err:<id>` are its streams. After the status stands how much the program read of its input,
--- where it ended by itself: the shell reads the rest of what was typed. A page's `exec:` that is closed ends its program.

local Child = require("cosmic.child")
local Defer = require("cosmic.defer")
local Descriptor = require("internal.shell.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Machine = require("internal.shell.machine")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type Shells = require("internal.shell.shell")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local record Programs
  --- Whether a program that has the terminal runs, which is told of Ctrl-C by the system itself.
  mut foreground: integer
  --- A stream of the page's, both ways.
  record Served
    input: Flow.Input
    output: Flow.Output
  end
end

Programs.foreground = 0

local in_wasm <const> = Machine.in_wasm()
local in_page <const> = Machine.in_page()

--- The machine's name.
function Programs.host(): string
  local named = Env.get("HOSTNAME")
  if named ~= nil and named ~= "" then return named end
  if in_wasm then return "cosmic" end
  local kept, _ = Fs.read("/proc/sys/kernel/hostname")
  if kept ~= nil then return (kept:gsub("%s+$", "")) end
  local said, _ = Child.run({ "/bin/hostname" }, { stdout = "capture", timeout_ns = 5000000000 })
  return if said ~= nil and said.stdout ~= "" then (said.stdout!:gsub("%s+$", "")) else "localhost" end
end

--- Copies what `read` gives to `open` until its end.
local function pump(read: function(): (string | false) | (nil, Failure), output: Flow.Output?, close: function())
  -- A program whose reader has gone is told so by its own next write.
  local _ <close> = Defer.new(close)
  while true do
    local text = read()
    if text == nil or text == false then return end
    if output ~= nil then
      output:write(text)
      output:flush()
    end
  end
end

--- Copies what `open` holds to `write`, until its end or until the program takes no more.
local function feed(open: Flow.Open?, write: function(string): (true) | (nil, Failure))
  local input = if open ~= nil then open.input else nil end
  while input ~= nil do
    local text = input:read()
    if text == false then return end
    local ok = write(text)
    if ok == nil then return end
  end
end

--- Starts a task of `body` that a [`Flow.Quit`] ends.
local function task(body: function()): Poll.Task
  return Poll.spawn(function()
    local ok, trouble = pcall(body)
    if not ok and Flow.quit_of(trouble) == nil then error(trouble, 0) end
  end)
end

--- Waits for `tasks`, or ends them and the command where it is stopped first.
local function join(tasks: {Poll.Task})
  for _, one in ipairs(tasks) do
    local ok, why = one:join()
    if ok == nil and not one:has_ended() then
      for _, other in ipairs(tasks) do
        other:cancel()
      end
      Flow.give_up(why)
    end
  end
end

--- A stream of the page's.
local record Page
end

function Page.open(url: string): (Fs.File) | (nil, Failure)
  local fd, why, errno = sys.open("/dev/url/" .. url, sys.O_RDWR | sys.O_NONBLOCK, 0)
  if fd == nil then return nil, Failure.of_errno(errno, why) end
  return Fs.from_fd(fd)
end

local started = 0

local function output_of(launch: Shells.Launch, fd: integer): Flow.Output?
  local open = launch.streams[fd]
  return if open ~= nil then open.output else nil end
end

--- Whether a page runs this shell, and has a program `name`.
function Programs.served(name: string): boolean
  return in_page and String.contains(" " .. Machine.page_programs() .. " ", " " .. name .. " ")
end

local function start_in_page(launch: Shells.Launch): integer?
  local name = launch.argv[1] or ""
  if not Programs.served(name) then return nil end
  started = started + 1
  local id = tostring(started)
  local env: mut {string: Json.Value} = {}
  for var, value in pairs(launch.env) do
    env[var] = value
  end
  local ttys: mut {Json.Value} = {}
  for fd = 0, 2 do
    local open = launch.streams[fd]
    ttys[#ttys + 1] = open ~= nil and open.fd == fd
  end
  local words = Json.encode({ argv = Json.array(launch.argv), cwd = launch.cwd, env = env, tty = Json.array(ttys) })!
  local run <close> = Page.open("exec:" .. id .. ":" .. words)!
  local into <close> = Page.open("in:" .. id)!
  local out <close> = Page.open("out:" .. id)!
  local err <close> = Page.open("err:" .. id)!
  -- What was typed for the program, of which it may read less.
  local typed: mut {string} = {}
  local feeding = task(function()
    feed(launch.streams[0], function(text: string): (true) | (nil, Failure)
      if ttys[1] == true then typed[#typed + 1] = text end
      return Descriptor.write(into.fd, text)
    end)
    local _, _ = into:close()
  end)
  -- What is typed after a program is stopped is the shell's again.
  local _ <close> = Defer.new(function() feeding:cancel() end)
  join({
    task(function()
      pump(function(): (string | false) | (nil, Failure) return Descriptor.read(out.fd) end, output_of(launch, 1), function()
        local _, _ = out:close()
      end)
    end),
    task(function()
      pump(function(): (string | false) | (nil, Failure) return Descriptor.read(err.fd) end, output_of(launch, 2), function()
        local _, _ = err:close()
      end)
    end),
  })
  local status = ""
  while true do
    local text, why = Descriptor.read(run.fd)
    if text == nil then Flow.give_up(why) end
    if text == false then break end
    status = status .. text
  end
  local code, read = status:match("^(%d+) ?(%d*)$")
  local input = if launch.streams[0] ~= nil then launch.streams[0]!.input else nil end
  if input ~= nil and read ~= nil and read ~= "" then
    feeding:cancel()
    local _, _ = feeding:join()
    input:back(table.concat(typed):sub(math.tointeger(tonumber(read))! + 1))
  end
  return math.tointeger(tonumber(code or "")) or 1
end

--- `path`, the value of `PATH`, with the directories that start from the shell's own told in full.
local function whole_path(path: string, cwd: string): string
  local out: mut {string} = {}
  for _, dir in ipairs(String.split(path, ":")) do
    out[#out + 1] = if dir == "" then cwd elseif dir:sub(1, 1) == "/" then dir else cwd .. "/" .. dir end
  end
  return table.concat(out, ":")
end

--- What starts the program `name`: the words before its arguments; nil where there is none.
local function found(name: string, launch: Shells.Launch): string?
  -- `cosmic` is this one, not another on the way.
  if name == "cosmic" then return nil end
  if name:find("/", 1, true) == nil then
    local at, _ = Proc.find(name, whole_path(launch.env["PATH"] or "", launch.cwd))
    return at
  end
  local path = if name:sub(1, 1) == "/" then name else launch.cwd .. "/" .. name end
  local file, _ = Fs.open_read(path)
  if file == nil then return nil end
  local head = file:read(4)
  local _, _ = file:close()
  -- A file with no mark of a program is one of the shell's own commands.
  if head == nil or head == false or (head:sub(1, 2) ~= "#!" and head:find("[^\t\n\r -~]") == nil) then
    return nil
  end
  return path
end

--- What stands between the shell's streams and those of one program, while it runs.
local class Passage
  --- The ends that the program has, which the shell lets go of once it has started.
  mut given: mut {integer}
  --- What copies what the program writes, to its end.
  pumps: mut {Poll.Task}
  --- What stops feeding the program, and gives what it did not read back to the shell.
  mut after: mut {function()}
  --- The end the program writes to, for each output.
  outputs: mut {Flow.Output: integer}
  --- The descriptor that each input is read by, which two of the program's may share.
  inputs: mut {Flow.Input: integer}

  --- The descriptor that a program is to read `input` by. What it leaves there is for the next that reads.
  function reads(self, input: Flow.Input, fd?: integer): integer
    local known = self.inputs[input]
    if known ~= nil then return known end
    local held = #input.held - input.at + 1
    if fd ~= nil and held <= 0 then return fd end
    if fd ~= nil then
      -- What the shell read ahead of a file it can give back.
      local place, _, _ = sys.lseek(fd, -held, sys.SEEK_CUR)
      if place ~= nil then
        input.held, input.at = "", 1
        return fd
      end
    end
    local ends, why = sys.pipe()
    if ends == nil then Flow.quit(126, why) end
    local reader <const>, writer <const> = ends.reader, ends.writer
    self.inputs[input] = reader
    local _, _, _ = sys.set_nonblocking(writer, true)
    local unsent = ""
    local feeding = task(function()
      while true do
        local text = input:read()
        if text == false then break end
        unsent = text
        local ok = Descriptor.write(writer, text, function(at: integer) unsent = text:sub(at) end)
        if ok == nil then return end
      end
      local _, _, _ = sys.close(writer)
    end)
    self.after[#self.after + 1] = function()
      if not feeding:has_ended() then
        feeding:cancel()
        local _, _ = feeding:join()
        local _, _, _ = sys.close(writer)
      end
      local left: mut {string} = {}
      while true do
        local text, _, errno = sys.read(reader, 65536)
        if text == "" or (text == nil and errno ~= sys.EINTR) then break end
        if text ~= nil then left[#left + 1] = text end
      end
      local _, _, _ = sys.close(reader)
      input:back(table.concat(left) .. unsent)
    end
    return reader
  end

  --- The descriptor that a program is to write to `output` by.
  function writes(self, output: Flow.Output, fd?: integer): integer
    output:flush()
    if fd ~= nil then return fd end
    local known = self.outputs[output]
    if known ~= nil then return known end
    local ends, why = sys.pipe()
    if ends == nil then Flow.quit(126, why) end
    local reader <const>, writer <const> = ends.reader, ends.writer
    local _, _, _ = sys.set_nonblocking(reader, true)
    self.given[#self.given + 1] = writer
    self.outputs[output] = writer
    local pumping = task(function()
      pump(function(): (string | false) | (nil, Failure) return Descriptor.read(reader) end, output, function()
        local _, _, _ = sys.close(reader)
      end)
    end)
    self.pumps[#self.pumps + 1] = pumping
    return writer
  end

  --- Lets go of the program's ends.
  function started(self)
    for _, fd in ipairs(self.given) do
      local _, _, _ = sys.close(fd)
    end
    self.given = {}
  end

  --- Ends what still runs, once the program has ended or could not start.
  function finish(self)
    self:started()
    for _, one in ipairs(self.pumps) do
      one:cancel()
    end
    for _, one in ipairs(self.after) do
      one()
    end
    self.after = {}
  end
end

--- `launch` through a shell of its own process, which takes the limits and then starts the program: those of this process
--- hold for every command of it.
local function held(launch: Shells.Launch): Shells.Launch
  local text: mut {string} = {}
  local function word(n: integer, unit: integer): string
    return if n == math.maxinteger or n < 0 then "unlimited" else tostring(n // unit) end
  end
  for letter, one in pairs(launch.limits) do
    local unit = if letter == "c" or letter == "f" then 512 else 1 end
    text[#text + 1] = "ulimit -S" .. letter .. " " .. word(one.soft, unit) .. "; ulimit -H" .. letter .. " " .. word(one.hard, unit) .. "; "
  end
  text[#text + 1] = 'exec "$@"'
  local argv: mut {string} = { "cosmic", "sh", "-c", table.concat(text), "sh" }
  for i, one in ipairs(launch.argv) do
    argv[#argv + 1] = if i == 1 then found(one, launch) or one else one end
  end
  return { argv = argv, cwd = launch.cwd, env = launch.env, streams = launch.streams, beside = launch.beside, limits = {} }
end

local function start(asked: Shells.Launch): integer?
  local name = asked.argv[1] or ""
  local launch = asked
  if next(asked.limits) ~= nil and (name == "cosmic" or found(name, asked) ~= nil) then
    launch = held(asked)
    name = "cosmic"
  end
  local words: mut {string} = {}
  for _, word in ipairs(launch.argv) do
    words[#words + 1] = word
  end
  local env: mut {string: string}? = nil
  local fds: mut {integer: integer | string} = {}
  local path = found(name, launch)
  if path ~= nil then
    words[1] = path
  elseif name == "cosmic" then
    table.remove(words, 1)
    local argv, own_env, own_fds = Proc.relaunch_command(words, launch.env, nil, false)
    if argv == nil then return nil end
    words = {}
    for _, word in ipairs(argv) do
      words[#words + 1] = word
    end
    local given: mut {string: string} = {}
    for var, value in pairs(own_env or launch.env) do
      given[var] = value
    end
    env = given
    for fd, to in pairs(own_fds) do
      fds[fd] = to
    end
  else
    return nil
  end
  local passage: Passage = { given = {}, pumps = {}, after = {}, inputs = {}, outputs = {} }
  local _ <close> = Defer.new(function() passage:finish() end)
  local standard: mut {integer: integer} = {}
  for fd, open in pairs(launch.streams) do
    local input, output = open.input, open.output
    local at: integer? = nil
    if input ~= nil and (output == nil or (open.fd == nil and fd == 0)) then
      at = passage:reads(input, open.fd)
    elseif output ~= nil then
      at = passage:writes(output, open.fd)
    end
    if at == nil then continue end
    if fd <= 2 then standard[fd] = at elseif fds[fd] == nil then fds[fd] = at end
  end
  local child, why = Child.start(words, {
    env = env or launch.env, cwd = launch.cwd, fds = fds, timeout_ns = Child.FOREVER, process_group = launch.beside,
    stdin = if standard[0] ~= nil then standard[0] else "null" end, stdout = if standard[1] ~= nil then standard[1] else "null" end,
    stderr = if standard[2] ~= nil then standard[2] else "null" end,
  })
  if child == nil then Flow.quit(126, why.message) end
  local handle <close> = child
  passage:started()
  -- One beside the terminal is not told of its Ctrl-C.
  local counts = if launch.beside then 0 else 1 end
  Programs.foreground = Programs.foreground + counts
  local ended, late = Child.wait_any({ handle })
  Programs.foreground = Programs.foreground - counts
  if ended == nil then Flow.give_up(late) end
  join(passage.pumps)
  local result, trouble = handle:wait()
  if result == nil then Flow.give_up(trouble) end
  if result.signal == sys.SIGINT then Flow.leave(130) end
  return Child.shell_status(result)
end

--- The names of programs that `cosmic` stands in for, by a verb of the same name, where there is none on `PATH`.
local STANDS_IN <const>: {string: boolean} = { git = true }

--- Runs a program to its end and gives its status, or nil where there is none of that name.
function Programs.launch(launch: Shells.Launch): integer?
  local name = launch.argv[1] or ""
  local asked = launch
  if in_page and (name == "vi" or name == "vim" or name == "nano") then
    -- A page has no terminal to draw on; it edits a file in a window.
    asked = { argv = { "edit", launch.argv[2] or "" }, cwd = launch.cwd, env = launch.env, streams = launch.streams, beside = launch.beside, limits = launch.limits }
  end
  if STANDS_IN[name] == true and Proc.find(name, whole_path(launch.env["PATH"] or "", launch.cwd)) == nil then
    local argv: mut {string} = { "cosmic" }
    for _, word in ipairs(launch.argv) do
      argv[#argv + 1] = word
    end
    asked = { argv = argv, cwd = launch.cwd, env = launch.env, streams = launch.streams, beside = launch.beside, limits = launch.limits }
  end
  if in_page then return start_in_page(asked) end
  if in_wasm then
    Flow.quit(126, "a shell that a program started here starts no programs; type it at the prompt")
  end
  return start(asked)
end

--- Where the program `name` is, or nil.
function Programs.find(name: string, path: string, cwd: string): string?
  if in_page then
    if STANDS_IN[name] == true then return "cosmic " .. name end
    return if Programs.served(name) then name else nil end
  end
  if name == "cosmic" then
    local own, _ = Proc.executable()
    return own
  end
  local at, _ = Proc.find(name, whole_path(path, cwd))
  return if at == nil and STANDS_IN[name] == true then "cosmic " .. name else at end
end

--- Opens the stream `url` of the page: what reads it and what writes to it; nil where there is no page, or it has none.
function Programs.page(url: string): Programs.Served?
  if not in_page then return nil end
  local file, _ = Page.open(url)
  if file == nil then return nil end
  return {
    input = Flow.input(function(): (string | false) | (nil, Failure)
      return Descriptor.read(file.fd)
    end),
    output = Flow.output(function(text: string): (true) | (nil, Failure)
      return Descriptor.write(file.fd, text)
    end),
  }
end

return Programs
