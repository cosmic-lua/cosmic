--- The programs a shell starts. In a system's process they are its programs, found on `PATH`; `cosmic` is this program,
--- whatever `PATH` has. A web page has some of its own, which it names in `COSMIC_SHELL_PAGE`.

local Child = require("cosmic.child")
local Defer = require("cosmic.defer")
local Descriptor = require("internal.shell.descriptor")
local Env = require("cosmic.env")
local Environment = require("internal.shell.environment")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Machine = require("internal.shell.machine")
local Mounts = require("internal.cosmic.mounts")
local Pages = require("internal.cosmic.page_stream")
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

--- Whether a page runs this shell, and has a program `name`.
function Programs.served(name: string): boolean
  return in_page and String.contains(" " .. Machine.page_programs() .. " ", " " .. name .. " ")
end

--- `path`, the value of `PATH`, with the directories that start from the shell's own told in full.
local function whole_path(path: string, cwd: string, names: Environment.Names?): string
  local out: mut {string} = {}
  for _, dir in ipairs(String.split(path, ":")) do
    out[#out + 1] = Environment.reached(names, if dir == "" then cwd elseif dir:sub(1, 1) == "/" then dir else cwd .. "/" .. dir end)
  end
  return table.concat(out, ":")
end

--- The names of programs that `cosmic` stands in for, by a verb of the same name, where there is none on `PATH`.
local STANDS_IN <const>: {string: boolean} = { git = true }

--- Where `path`, a value of `PATH`, has the program `name` for one that starts in `cwd`, or nil. One of the system that `cosmic`
--- stands in for is passed over in a directory of a volume, whose files it does not see.
local function on_path(name: string, path: string, cwd: string, names: Environment.Names?): string?
  if name == "" then return nil end
  local at, _ = Proc.find(name, whole_path(path, cwd, names))
  local mounted = Mounts.now
  if at ~= nil and STANDS_IN[name] == true and mounted ~= nil and mounted.within(Environment.reached(names, cwd)) and not mounted.within(at) then
    return nil
  end
  return if at ~= nil then Environment.shown(at) else nil end
end

--- What an SQLite database begins with.
local DATABASE <const> = "SQLite format 3\0"

--- What starts the program `name`: the words before its arguments; nil where there is none.
local function found(name: string, launch: Shells.Launch): string?
  -- `cosmic` is this one, not another on the way.
  if name == "cosmic" then return nil end
  if Programs.served(name) then return "/bin/" .. name end
  local path = if name:sub(1, 1) == "/" then name else launch.cwd .. "/" .. name end
  if name:find("/", 1, true) == nil then
    local at = on_path(name, launch.env["PATH"] or "", launch.cwd, launch.names)
    if at == nil or not in_wasm then return at end
    path = at
  end
  local file, _ = Fs.open_read(Environment.reached(launch.names, path))
  if file == nil then return nil end
  local start, _ = file:read(#DATABASE)
  local _, _ = file:close()
  -- What a build in a web page writes: a program there is its database alone.
  if start == DATABASE then return path end
  local head = if start == nil or start == false then "" else start:sub(1, 6) end
  -- What the page does itself (program.js of the desktop).
  if in_wasm and head == "#!page" then return path end
  -- A file with no mark of a program is one of the shell's own commands. So is a script in a web page, which has no other
  -- program to read it.
  if head == "" or ((in_wasm or head:sub(1, 2) ~= "#!") and head:find("[^\t\n\r -~]") == nil) then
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
    local feeding = Flow.spawn(function()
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
    local pumping = Flow.spawn(function()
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
  return { argv = argv, cwd = launch.cwd, names = launch.names, env = launch.env, streams = launch.streams, beside = launch.beside, limits = {}, last = launch.last, yields = launch.yields }
end

--- Has the program take the place of this process, the shell, which has nothing to do after it: the program then ends where
--- the shell is ended, and in WebAssembly no shell holds its memory beside it. `standard` has the descriptors for its input,
--- output and errors, and `fds` the others. In a system's process it returns only by ending the command, as a start that
--- fails does. In WebAssembly it returns if it cannot, and the shell then starts the program and waits for it: `standard`
--- must be the shell's own there, and the page refuses a program that it runs itself, and while a signal waits for the shell.
local function become(words: {string}, env: {string: string}, cwd: string, standard: {integer: integer}, fds: {integer: integer}, yields: function())
  if in_wasm then
    if next(fds) ~= nil then return end
    for fd = 0, 2 do
      if standard[fd] ~= fd then return end
    end
    local there, _, _ = sys.chdir(cwd)
    if there then
      local _ = Proc.exec(words, { env = env })
    end
    return
  end
  local given: mut {integer: integer} = {}
  for number, fd in pairs(fds) do
    given[number] = fd
  end
  for number = 0, 2 do
    local fd = standard[number]
    if fd == nil then
      local null, why, errno = sys.open("/dev/null", sys.O_RDWR)
      if null == nil then Flow.quit(126, tostring(Failure.of_errno(errno, why, "/dev/null"))) end
      fd = null
    end
    given[number] = fd
  end
  local there, why, errno = sys.chdir(cwd)
  if not there then Flow.quit(126, tostring(Failure.of_errno(errno, why, cwd))) end
  yields()
  Flow.quit(126, Proc.exec(words, { env = env, fds = given }).message)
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
  local fds: mut {integer: integer} = {}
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
      if to is integer then fds[fd] = to end
    end
  else
    return nil
  end
  local passage: Passage = { given = {}, pumps = {}, after = {}, inputs = {}, outputs = {} }
  local _ <close> = Defer.new(function() passage:finish() end)
  local standard: mut {integer: integer} = {}
  local mounted = Mounts.now
  -- Whether the shell still has to close such a file, which gives a service what was written.
  local keeps = false
  for fd, open in pairs(launch.streams) do
    local input, output = open.input, open.output
    -- Only this process has a file of a mounted volume open, so the program has no such descriptor. [`Child.start`] gives it
    -- pipes for the first three.
    if open.fd ~= nil and mounted ~= nil and mounted.holds(open.fd) then
      keeps = true
      if fd > 2 then continue end
    end
    local at: integer? = nil
    if input ~= nil and (output == nil or (open.fd == nil and fd == 0)) then
      at = passage:reads(input, open.fd)
    elseif output ~= nil then
      at = passage:writes(output, open.fd)
    end
    if at == nil then continue end
    if fd <= 2 then standard[fd] = at elseif fds[fd] == nil then fds[fd] = at end
  end
  local yields = launch.yields
  for _, open in pairs(launch.streams) do
    -- The shell has yet to say that a write was lost.
    if open.lost ~= nil then yields = nil end
  end
  if yields ~= nil and launch.names == nil and not keeps and not in_page and #passage.pumps == 0 and #passage.after == 0 then
    become(words, env or launch.env, launch.cwd, standard, fds, yields)
  end
  local child, why = Child.start(words, {
    -- One that stands in the shell's place ends with it all the same.
    ends_with_parent = launch.last and not in_wasm,
    env = env or launch.env, cwd = Environment.reached(launch.names, launch.cwd), fds = fds, timeout_ns = Child.FOREVER, process_group = launch.beside,
    stdin = if standard[0] ~= nil then standard[0] else "null" end, stdout = if standard[1] ~= nil then standard[1] else "null" end,
    stderr = if standard[2] ~= nil then standard[2] else "null" end,
  })
  if child == nil then Flow.quit(126, (why.message:gsub("/%.cosmic%-names/%d+", ""))) end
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

--- Runs a program to its end and gives its status, or nil where there is none of that name.
function Programs.launch(launch: Shells.Launch): integer?
  local name = launch.argv[1] or ""
  local asked = launch
  if in_page and (name == "vi" or name == "vim" or name == "nano") then
    -- A page has no terminal to draw on; it edits a file in a window.
    asked = { argv = { "edit", launch.argv[2] or "" }, cwd = launch.cwd, names = launch.names, env = launch.env, streams = launch.streams, beside = launch.beside, limits = launch.limits, last = launch.last, yields = launch.yields }
  end
  if STANDS_IN[name] == true and on_path(name, launch.env["PATH"] or "", launch.cwd, launch.names) == nil then
    local argv: mut {string} = { "cosmic" }
    for _, word in ipairs(launch.argv) do
      argv[#argv + 1] = word
    end
    asked = { argv = argv, cwd = launch.cwd, names = launch.names, env = launch.env, streams = launch.streams, beside = launch.beside, limits = launch.limits, last = launch.last, yields = launch.yields }
  end
  return start(asked)
end

--- Where the program `name` is, or nil.
function Programs.find(name: string, path: string, cwd: string, names?: Environment.Names): string?
  if Programs.served(name) then return name end
  if name == "cosmic" then
    local own, _ = Proc.executable()
    return own
  end
  local at = on_path(name, path, cwd, names)
  return if at == nil and STANDS_IN[name] == true then "cosmic " .. name else at end
end

--- Opens the stream `url` of the page: what reads it and what writes to it; nil where there is no page, or it has none.
function Programs.page(url: string): Programs.Served?
  if not in_page then return nil end
  local file, _ = Pages.open(url)
  if file == nil then return nil end
  return {
    input = Flow.input(function(): (string | false) | (nil, Failure)
      Flow.rest()
      return Descriptor.read(file.fd)
    end),
    output = Flow.output(function(text: string): (true) | (nil, Failure)
      return Descriptor.write(file.fd, text)
    end),
  }
end

return Programs
