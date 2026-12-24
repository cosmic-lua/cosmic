--- The programs a shell starts. In a system's process they are its programs, found on `PATH`; `cosmic` is this program,
--- whatever `PATH` has. In a web page there are none but those the page runs, which it names in `COSMIC_SHELL_PAGE`.
---
--- The page is asked by streams it serves at `/dev/url/`: `exec:<id>:<json>` starts a program and gives its status,
--- `in:<id>`, `out:<id>` and `err:<id>` are its streams. A page's `exec:` that is closed ends its program.

local Child = require("cosmic.child")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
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

local machine, _ = sys.uname()
local in_wasm <const> = machine ~= nil and machine.sysname == "wasi"
--- Whether the page itself runs this shell. One that a program there started has the programs of `cosmic` alone.
local in_page <const> = in_wasm and (Env.get("COSMIC_SHELL_PAGE") or "") ~= ""

--- The machine's name.
function Programs.host(): string
  local named = Env.get("HOSTNAME")
  if named ~= nil and named ~= "" then return named end
  if in_wasm then return "cosmic" end
  local kept, _ = Fs.read("/proc/sys/kernel/hostname")
  if kept ~= nil then return (kept:gsub("%s+$", "")) end
  local said, _ = Child.run({ "/bin/hostname" }, { timeout_ns = 5000000000 })
  return if said ~= nil and said.stdout ~= "" then (said.stdout!:gsub("%s+$", "")) else "localhost" end
end

--- Whether this shell is that of a terminal in a web page.
function Programs.in_page(): boolean
  return in_page
end

--- Copies what `read` gives to `open` until its end.
local function pump(read: function(): (string | false) | (nil, Failure), open: Flow.Open?, close: function())
  -- A program whose reader has gone is told so by its own next write.
  local _ <close> = Defer.new(close)
  local output = if open ~= nil then open.output else nil end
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

function Page.read(file: Fs.File): (string | false) | (nil, Failure)
  while true do
    local data, why, errno = sys.read(file.fd, 65536)
    if data == "" then return false end
    if data ~= nil then return data end
    if errno ~= sys.EAGAIN then return nil, Failure.of_errno(errno, why) end
    local ok, late = Poll.readable(file.fd)
    if ok == nil then return nil, late end
  end
end

function Page.write(file: Fs.File, text: string): (true) | (nil, Failure)
  local at = 1
  while at <= #text do
    local sent, why, errno = sys.write(file.fd, text, at)
    if sent ~= nil then
      at = at + sent
    elseif errno ~= sys.EAGAIN then
      return nil, Failure.of_errno(errno, why)
    else
      local ok, late = Poll.writable(file.fd)
      if ok == nil then return nil, late end
    end
  end
  return true
end

local started = 0

local function start_in_page(launch: Shells.Launch): integer?
  local name = launch.argv[1] or ""
  local served = " " .. (Env.get("COSMIC_SHELL_PAGE") or "") .. " "
  if not String.contains(served, " " .. name .. " ") then return nil end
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
  local feeding = task(function()
    feed(launch.streams[0], function(text: string): (true) | (nil, Failure)
      return Page.write(into, text)
    end)
    local _, _ = into:close()
  end)
  -- What is typed after a program is stopped is the shell's again.
  local _ <close> = Defer.new(function() feeding:cancel() end)
  join({
    task(function()
      pump(function(): (string | false) | (nil, Failure) return Page.read(out) end, launch.streams[1], function()
        local _, _ = out:close()
      end)
    end),
    task(function()
      pump(function(): (string | false) | (nil, Failure) return Page.read(err) end, launch.streams[2], function()
        local _, _ = err:close()
      end)
    end),
  })
  local status = ""
  while true do
    local text, why = Page.read(run)
    if text == nil then Flow.give_up(why) end
    if text == false then break end
    status = status .. text
  end
  return math.tointeger(tonumber(status)) or 1
end

--- What starts the program `name`: the words before its arguments; nil where there is none.
local function found(name: string, launch: Shells.Launch): string?
  -- `cosmic` is this one, not another on the way.
  if name == "cosmic" then return nil end
  if name:find("/", 1, true) == nil then
    local at, _ = Proc.find(name, launch.env["PATH"] or "")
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

local function start(launch: Shells.Launch): integer?
  local name = launch.argv[1] or ""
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
  local streams = launch.streams
  local input, output, errors = streams[0], streams[1], streams[2]
  -- A program is given a descriptor as it is, where there is one and the shell holds nothing it read from it.
  local from = if input ~= nil then input.input else nil end
  local as_is = input ~= nil and input.fd ~= nil and from ~= nil and from.at > #from.held
  local same = errors ~= nil and output ~= nil and errors.output == output.output
  for fd, open in pairs(streams) do
    if fd > 2 and open.fd ~= nil and fds[fd] == nil then fds[fd] = open.fd end
  end
  local child, why = Child.start(words, {
    env = env or launch.env, cwd = launch.cwd, fds = fds, timeout_ns = Child.FOREVER, process_group = false,
    stdin = if input == nil then "null" elseif as_is and input.fd ~= nil then input.fd else "stream" end,
    stdout = if output == nil then "null" elseif output.fd ~= nil then output.fd else "stream" end,
    stderr = if errors == nil then "null" elseif errors.fd ~= nil then errors.fd elseif same then "stdout" else "stream" end,
  })
  if child == nil then Flow.quit(126, name .. ": " .. why.message) end
  local handle <close> = child
  local tasks: mut {Poll.Task} = {}
  local into, out, err = handle.stdin_stream, handle.stdout_stream, handle.stderr_stream
  local feeding = if into == nil then nil else task(function()
    feed(input, function(text: string): (true) | (nil, Failure) return into:write(text) end)
    local _, _ = into:close()
  end) end
  if out ~= nil then
    tasks[#tasks + 1] = task(function()
      pump(function(): (string | false) | (nil, Failure) return out:read() end, output, function()
        local _, _ = out:close()
      end)
    end)
  end
  if err ~= nil then
    tasks[#tasks + 1] = task(function()
      pump(function(): (string | false) | (nil, Failure) return err:read() end, errors, function()
        local _, _ = err:close()
      end)
    end)
  end
  Programs.foreground = Programs.foreground + 1
  local ended, late = Child.wait_any({ handle })
  Programs.foreground = Programs.foreground - 1
  if feeding ~= nil then feeding:cancel() end
  if ended == nil then
    for _, one in ipairs(tasks) do
      one:cancel()
    end
    Flow.give_up(late)
  end
  join(tasks)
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
  if STANDS_IN[name] == true and Proc.find(name, launch.env["PATH"] or "") == nil then
    local argv: mut {string} = { "cosmic" }
    for _, word in ipairs(launch.argv) do
      argv[#argv + 1] = word
    end
    asked = { argv = argv, cwd = launch.cwd, env = launch.env, streams = launch.streams }
  end
  if in_page then return start_in_page(asked) end
  if in_wasm then
    Flow.quit(126, name .. ": a shell that a program started here starts no programs; type it at the prompt")
  end
  return start(asked)
end

--- Where the program `name` is, or nil.
function Programs.find(name: string, path: string): string?
  if in_page then
    local served = " " .. (Env.get("COSMIC_SHELL_PAGE") or "") .. " "
    if STANDS_IN[name] == true then return "cosmic " .. name end
    return if String.contains(served, " " .. name .. " ") then name else nil end
  end
  if name == "cosmic" then
    local own, _ = Proc.executable()
    return own
  end
  local at, _ = Proc.find(name, path)
  return if at == nil and STANDS_IN[name] == true then "cosmic " .. name else at end
end

--- Opens the stream `url` of the page: what reads it and what writes to it; nil where there is no page, or it has none.
function Programs.page(url: string): Programs.Served?
  if not in_page then return nil end
  local file, _ = Page.open(url)
  if file == nil then return nil end
  return {
    input = Flow.input(function(): (string | false) | (nil, Failure) return Page.read(file) end),
    output = Flow.output(function(text: string): (true) | (nil, Failure)
      return Page.write(file, text)
    end),
  }
end

return Programs
