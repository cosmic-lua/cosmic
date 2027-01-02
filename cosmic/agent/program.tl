--- @public
--- A program that an agent talks to over its standard streams, such as the Claude Code of [`cosmic.agent.claude_code`].
--- It runs on this computer:
---
---     local program = assert(Program.here({ "cat" }))
---     assert(program:write("hello\n"))
---     print(program:read()) -- hello
---     assert(program:close())

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Mounts = require("internal.cosmic.mounts")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")

local record Program
  --- One that runs. It reads the standard output, and `close` ends the program.
  interface Running is Stream.Reader
    --- Writes `bytes` to its standard input.
    write: function(Running, bytes: string): (true) | (nil, Failure)
    --- Returns the last words that it wrote to its standard error, once its output has ended.
    last_words: function(Running): string
  end

  --- Starts the program `words[1]`, found in the PATH, with the arguments after it.
  type Start = function(words: {string}): (Running) | (nil, Failure)
end

--- How much of a program's standard error is kept, in bytes.
local TAIL <const> = 4096

--- A child of this process.
local class Here is Program.Running
  child: Child.Handle
  --- Called after the end of the child.
  mut ended?: function()

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    return assert(self.child.stdout_stream):read(max_bytes)
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    return assert(self.child.stdin_stream):write(bytes)
  end

  function last_words(self): string
    local tail = ""
    while true do
      local more = assert(self.child.stderr_stream):read()
      if more == nil or more == false then return tail end
      tail = (tail .. more):sub(-TAIL)
    end
  end

  function close(self): (true) | (nil, Failure)
    local _, _ = self.child:close()
    local ended = self.ended
    self.ended = nil
    if ended ~= nil then ended() end
    return true
  end
end

--- Starts a program on this computer. It is not one of cosmic, so it finds no files on the disk of a `cosmic machine`. If HOME or the
--- current directory is there, the program has the home folder of the computer instead, with its sign-in and its settings.
--- `more` has variables that it gets beside those of this process. If it starts, `close` calls `ended` once it is gone.
function Program.here(words: {string}, more?: {string: string}, ended?: function()): (Program.Running) | (nil, Failure)
  local path, missing = Proc.find(words[1]!)
  if path == nil then return nil, missing end
  local env = Env.all()
  for name, value in pairs(more or {}) do
    env[name] = value
  end
  local cwd: string? = nil
  local home, mounted = Env.get("COSMIC_HOST_HOME"), Mounts.now
  if home ~= nil and mounted ~= nil then
    local now = env["HOME"]
    if now ~= nil and mounted.within(now) then env["HOME"] = home end
    local there = Fs.stat(home)
    if mounted.within() and there ~= nil and there.kind == "dir" then cwd = home end
  end
  local child, why = Child.start({ path, table.unpack(words, 2) }, { env = env, cwd = cwd, stdin = "stream", stdout = "stream", stderr = "stream",
    timeout_ns = Child.FOREVER, ends_with_parent = true })
  if child == nil then return nil, why end
  local running: Here = { child = child, ended = ended, skip = nil }
  return running
end

--- Returns what starts the command `name` of the product `product` on this computer. Returns nil and why if it cannot start here. `model` is one of its
--- models, and `env` reads an environment variable.
function Program.find(name: string, product: string, model: string, env: function(string): string?): (Program.Start) | (nil, Failure)
  if env("COSMIC_AGENT_HELD") == "1" then
    return nil, Failure.new(product .. " cannot run in the sandbox of this session: name its model, as in --model " .. model .. ", and the session starts without that sandbox")
  end
  if Proc.find(name) == nil then
    return nil, Failure.new(product .. " is not here: there is no " .. name .. " in the PATH")
  end
  return Program.here
end

return Program
