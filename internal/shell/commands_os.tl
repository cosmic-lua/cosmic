--- `os`, which runs a command on the computer whose commands are files ([`cosmic.service.commands`]), as in Inferno.

local Commands = require("internal.shell.command")
local Defer = require("cosmic.defer")
local Flow = require("internal.shell.flow")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

local type Command = Commands.Command

--- The status when the command did not start, or when nobody can say how it ended.
local NOT_STARTED <const> = 126

local function os_command(command: Command): integer
  local options = command:options("m:d:n", nil, true)
  if #options.words == 0 then command:misused("give a command") end
  local at = options.values["m"] or "/cmd"

  --- Opens the file `name` of the commands. It ends this command if the file cannot be opened.
  local function open(name: string, op: string): Flow.Open
    local path = command:join(at, name)
    local opened, why = Commands.open_file(command.host, path, command:path(path), op)
    if opened == nil then
      if name == "clone" and why.errno == sys.ENOENT then
        command:stop("no commands at " .. at .. "; -m DIR says where they are", NOT_STARTED)
      end
      command:stop(path .. ": " .. why.message, NOT_STARTED)
    end
    command.opened[#command.opened + 1] = opened
    return opened
  end

  -- The remote command ends when these files are closed, which the shell does however this one ends.
  local ctl = open("clone", "<>")
  local function tell(line: string)
    local told, why = ctl.output!.put(line .. "\n")
    if told == nil then command:stop(why.message, NOT_STARTED) end
  end
  local id = ctl.input!:line()
  if id == false then command:stop(at .. "/clone gives no id", NOT_STARTED) end
  local stderr = open(id .. "/stderr", "<")
  local dir = options.values["d"]
  if dir ~= nil then tell("dir " .. dir) end
  local words, _ = Json.encode(options.words)
  if words == nil then
    command:stop("a word is not UTF-8, which the commands do not take", NOT_STARTED)
  end
  local started, unstarted = ctl.output!.put("exec " .. words .. "\n")
  if started == nil then
    command:stop(options.words[1]! .. (if dir ~= nil then " in " .. dir else "" end) .. ": " .. unstarted.message,
      if unstarted.errno == sys.ENOENT then 127 else NOT_STARTED end)
  end
  local stdin = open(id .. "/data", ">")
  local stdout = open(id .. "/data", "<")

  local quit: Flow.Quit? = nil
  --- Starts a task beside this one. What ends it, such as a reader that has gone, ends the remote command too.
  local function beside(body: function()): Poll.Task
    return Flow.spawn(body, function(by: Flow.Quit)
      if quit == nil then quit = by end
      local _, _ = ctl.output!.put("kill\n")
    end)
  end
  local function copy(from: Flow.Open, to: Flow.Output)
    while true do
      local text = from.input!:read()
      if text == false then return end
      to:write(text)
      to:flush()
    end
  end
  local feeder = beside(function()
    while not options:has("n") do
      local text = command.input:read()
      if text == false then break end
      -- The command has closed its input or has ended, which is no fault. If the connection is lost, the reads say so.
      local fed, _ = stdin.output!.put(text)
      if fed == nil then break end
    end
    stdin:drop()
  end)
  local errors = beside(function() copy(stderr, command.err) end)
  local _ <close> = Defer.new(function()
    feeder:cancel()
    errors:cancel()
  end)

  copy(stdout, command.out)
  local joined, stopped = errors:join()
  if joined == nil then Flow.give_up(stopped) end
  local ended = open(id .. "/wait", "<").input!:all()
  if quit ~= nil then error(quit, 0) end
  local how, unread = Json.decode_object(ended)
  if how == nil then command:stop(unread.message, NOT_STARTED) end
  local code, signal = how["code"], how["signal"]
  if code is integer then return code end
  if signal is integer then return 128 + signal end
  command:stop("cannot tell how the command ended: " .. ended, NOT_STARTED)
end

local Os: Commands.Applets = {
  os = { usage = "[-n] [-m DIR] [-d DIR] COMMAND [WORD]...", about = "run a command through the files at /cmd, or for another computer at the DIR of -m; -d is where it starts, and -n gives it no input", run = os_command },
}

return Os
