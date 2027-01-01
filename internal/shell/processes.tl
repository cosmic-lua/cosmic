--- The programs that `ps` lists and `kill` reaches: those of `/prog` ([`cosmic.proc.srv`]) if the shell has it, which can be
--- the files of another computer, and if not those that the system of this one tells.

local Failure = require("cosmic.failure")
local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local programs = require("internal.cosmic.programs")
local sys = require("cosmic.sys")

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

--- Returns the number of each program, in order, and whether they are files of `/prog`. Returns nil and a Failure if the
--- programs cannot be listed.
local function list(command: Command): ({integer}, boolean) | (nil, Failure)
  local pids: mut {integer} = {}
  local names, why = Fs.list(command:path(AT))
  if names == nil then
    if why.errno == sys.EINTR then Flow.give_up(why) end
    -- A `/prog` that does not answer is not one that is missing: the numbers of this system can be other programs.
    if why.errno ~= sys.ENOENT then return nil, why end
    local own, unlisted = programs.list()
    if own == nil then return nil, unlisted end
    for i, pid in ipairs(own) do
      pids[i] = pid
    end
  else
    for _, name in ipairs(names) do
      if name:find("^[1-9]%d*$") ~= nil then pids[#pids + 1] = math.tointeger(tonumber(name))! end
    end
  end
  table.sort(pids)
  return pids, names ~= nil
end

--- Returns what the file `status` of the program `pid` says, or what this system does if `files` is false. Returns nil and a Failure
--- if there is no such program.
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

--- Sends the signal `number` to the program `id`, or to the process group `-id` if `id` is below 0. Returns nil and a Failure if it
--- cannot be sent, with ESRCH if there is no such program or group.
function Processes.signal(command: Command, id: integer, number: integer): (true) | (nil, Failure)
  local place, why = Fs.stat(command:path(AT))
  -- 0 is the group of this process, and -1 all that this process may signal: no file says these.
  if id == 0 or id == -1 or id == sys.getpid() or (place == nil and why!.errno == sys.ENOENT) then
    local sent, unsent, errno = sys.kill(id, number)
    if not sent then return nil, Failure.of_errno(errno, unsent) end
    return true
  end
  if place == nil then return nil, why end
  local pid, verb = id, "signal"
  if id < 0 then
    local all, unlisted = Processes.all(command)
    if all == nil then return nil, unlisted end
    pid, verb = 0, "signalgrp"
    for _, one in ipairs(all) do
      if one.group == -id then pid = one.pid end
    end
    if pid == 0 then return nil, Failure.system(sys.ESRCH) end
  end
  local told, untold = Fs.write(command:path(AT .. "/" .. tostring(pid) .. "/ctl"), verb .. " " .. tostring(number) .. "\n")
  if told == nil then
    return nil, if untold.errno == sys.ENOENT then Failure.system(sys.ESRCH) else untold end
  end
  return true
end

return Processes
