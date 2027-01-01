--- The programs that `ps` lists and `kill` reaches: those of `/prog` ([`cosmic.proc.srv`]) if the shell has it, which can be
--- the files of another computer, and if not those that the system of this one tells.

local Failure = require("cosmic.failure")
local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local programs = require("internal.cosmic.programs")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

local type Command = Commands.Command

--- One program.
local record Process
  pid: integer
  group: integer
  --- Its user and what the system calls it, if the system tells them.
  user?: string
  name?: string
  --- What it was started with; empty if the system does not tell it.
  words: {string}
end

local record Processes
  type Process = Process
end

--- The directory with the programs.
local AT <const> = "/prog"

--- Returns whether the shell has the files of [`cosmic.proc.srv`] at `/prog`, which another directory there is not. Returns nil and a
--- Failure if they do not answer: a number of theirs can be another program on this system.
local function served(command: Command): (boolean) | (nil, Failure)
  local readme, why = Fs.stat(command:path(AT .. "/README"))
  if readme ~= nil then return true end
  if why.errno == sys.ENOENT or why.errno == sys.ENOTDIR then return false end
  return nil, why
end

--- Returns the number of each program, in order, and whether they are files of `/prog`. Returns nil and a Failure if the
--- programs cannot be listed.
local function list(command: Command): ({integer}, boolean) | (nil, Failure)
  local files, why = served(command)
  if files == nil then return nil, why end
  local pids: mut {integer} = {}
  if files then
    local names, unread = Fs.list(command:path(AT))
    if names == nil then return nil, unread end
    for _, name in ipairs(names) do
      if name:find("^[1-9]%d*$") ~= nil then pids[#pids + 1] = math.tointeger(tonumber(name))! end
    end
  else
    local own, unlisted = programs.list()
    if own == nil then return nil, unlisted end
    for i, pid in ipairs(own) do
      pids[i] = pid
    end
  end
  table.sort(pids)
  return pids, files
end

--- Returns the program `pid`: from its file `status` if `files` is true, and from this system if not. Returns nil and a Failure if
--- there is no such program.
local function read(command: Command, pid: integer, files: boolean): (Process) | (nil, Failure)
  if not files then
    local own, unknown = programs.status(pid)
    if own == nil then return nil, unknown end
    return { pid = pid, group = own.group, user = own.user, name = own.name, words = own.words }
  end
  local text, why = Fs.read(command:path(AT .. "/" .. tostring(pid) .. "/status"))
  if text == nil then return nil, why end
  local fields, unread = Json.decode_object(text)
  if fields == nil then return nil, unread end
  local words: mut {string} = {}
  for i, word in ipairs(Json.array_of(fields["words"]) or {}) do
    words[i] = Json.string_of(word) or ""
  end
  return {
    pid = pid, group = Json.integer_of(fields["group"]) or 0, user = Json.string_of(fields["user"]),
    name = Json.string_of(fields["name"]), words = words,
  }
end

--- Returns each program, in the order of their numbers, or nil and a Failure if the programs cannot be listed. One that ends
--- meanwhile is left out.
function Processes.all(command: Command): ({Process}) | (nil, Failure)
  local pids, files = list(command)
  if pids == nil then return nil, files end
  local all: mut {Process} = {}
  for _, pid in ipairs(pids) do
    local one, why = read(command, pid, files)
    if one ~= nil then
      all[#all + 1] = one
    elseif why!.errno == sys.EINTR then
      Flow.give_up(why!)
    end
  end
  return all
end

--- Sends the signal `number` to the program `id` of this system, or to a group as [`Processes.signal`] does.
local function send(id: integer, number: integer): (true) | (nil, Failure)
  local sent, why, errno = sys.kill(id, number)
  if not sent then return nil, Failure.of_errno(errno, why) end
  return true
end

--- Sends the signal `number` to the program `id`. If `id` is below 0, sends it to the process group `-id`; if it is 0, to the group of
--- this process; and if it is -1, to all that this process may signal. Returns nil and a Failure if the signal cannot be sent, with
--- ESRCH if there is no such program or group.
function Processes.signal(command: Command, id: integer, number: integer): (true) | (nil, Failure)
  local own = sys.getpid()
  -- These numbers come from this process, not from a listing, so they are never those of another computer.
  if id == own or id == -own or id == -1 then return send(id, number) end
  if id <= 0 then
    local about, unknown = programs.about(own)
    if about == nil then return nil, unknown end
    if id == 0 or id == -about.group then
      -- To the system, -1 is every program and not group 1.
      if about.group <= 1 and not Wasm.here then return nil, Failure.system(sys.EPERM) end
      return send(-about.group, number)
    end
  end
  local files, why = served(command)
  if files == nil then return nil, why end
  if not files then return send(id, number) end
  --- Writes to `ctl` of the program `pid`.
  local function tell(pid: integer, verb: string): (true) | (nil, Failure)
    local told, untold = Fs.write(command:path(AT .. "/" .. tostring(pid) .. "/ctl"), verb .. " " .. tostring(number) .. "\n")
    if told ~= nil then return true end
    return nil, if untold.errno == sys.ENOENT then Failure.system(sys.ESRCH) else untold end
  end
  if id > 0 then return tell(id, "signal") end
  local all, unlisted = Processes.all(command)
  if all == nil then return nil, unlisted end
  for _, one in ipairs(all) do
    if one.group == -id then
      local told, untold = tell(one.pid, "signalgrp")
      -- If this one has ended, the group can have others.
      if told ~= nil then return true end
      if untold.errno ~= sys.ESRCH then return nil, untold end
    end
  end
  return nil, Failure.system(sys.ESRCH)
end

return Processes
