--- @public
--- The programs that run on this computer, or in this page or app, as files. The names are those of `prog` in Inferno, as a
--- program here is a process of the system.
---
---     local files <close> = assert(Directory.serve("/prog", Programs.open()))
---
--- `README` there says what each file is ([`Service.readme`]). What `ns` calls `from` is the database of a [`cosmic.volume`], or
--- for served files the socket, the address or the URL. One with a slash at its end is a folder of sockets
--- ([`Directory.mount_services`]).
---
--- To start a program and wait for its end, see [`cosmic.service.commands`].

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local programs = require("internal.cosmic.programs")
local Service = require("cosmic.service")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

--- The file `README`.
local README <const> = [[
The programs that run here: see what each one is, and end it.

# Files

    PID/status    a JSON object: `pid`, `parent`, `group` (its process group), `state`, `dir` (its directory) and
                  `words` (what it was started with). `state` is "running", or "ended" while the program that started
                  it has not asked how it ended
    PID/ns        the directories that programs of cosmic gave it at its start, in the order in which they were put
                  there: a JSON object on each line, with `path` and `from`. `from` is a database, or the socket, the address or the URL of a
                  service, and one with a slash at its end is a folder of sockets. A database can have `snapshot`, and
                  a service `part`. What the program has mounted since is not there
    PID/ctl       a read gives the number. A write takes the lines below

PID is the number of the program (its process id).

`dir` is missing and `words` is empty if the system does not tell them, as for another user's program. `words` and `ns`
can also be empty just after the start of a program. For a program that began in a volume or in served files, or that runs
in a page or app, `dir` is the directory where it began: the system knows no later one. A byte that is no UTF-8 is U+FFFD in `status` and `ns`.

# The lines of PID/ctl

    kill             ends the program at once
    killgrp          ends all programs of its process group at once
    signal NUMBER    sends a signal to the program

# Examples

    cat */status
    grep make */status
    echo signal 15 > 4711/ctl
]]

--- What `PID/status` gives.
local record Status
  pid: integer
  parent: integer
  group: integer
  state: string
  dir?: string
  words: {string}
end

local function status(pid: integer): (string) | (nil, Failure)
  local about, why = programs.about(pid)
  if about == nil then return nil, why end
  local words: mut {string} = {}
  for i, word in ipairs(about.words) do
    words[i] = String.as_utf8(word)
  end
  local dir = programs.began(about.env) or about.dir
  local value: Status = {
    pid = pid, parent = about.parent, group = about.group, state = if about.ended then "ended" else "running" end,
    dir = if dir ~= nil then String.as_utf8(dir) else nil end, words = Json.array(words),
  }
  return assert(Json.encode_any(value)) .. "\n"
end

local function namespace(pid: integer): (string) | (nil, Failure)
  local about, why = programs.about(pid)
  if about == nil then return nil, why end
  local lines: mut {string} = {}
  for i, mounted in ipairs(programs.mounts(about.env)) do
    local part = mounted.part
    lines[i] = assert(Json.encode_any({
      ...mounted, path = String.as_utf8(mounted.path), from = String.as_utf8(mounted.from),
      part = if part ~= nil then String.as_utf8(part) else nil end,
    })) .. "\n"
  end
  return table.concat(lines)
end

--- Sends `signal` to the process `to`, or to the group of that number below 0.
local function send(to: integer, signal: integer): (true) | (nil, Failure)
  local sent, why, errno = sys.kill(to, signal)
  if not sent then return nil, Failure.of_errno(errno, why) end
  return true
end

--- Does one command of `ctl`.
local function command(pid: integer, name: string, value: string): (true) | (nil, Failure)
  if name == "kill" then
    return send(pid, sys.SIGKILL)
  elseif name == "killgrp" then
    local about, why = programs.about(pid)
    if about == nil then return nil, why end
    -- To the system, 0 and -1 are other programs than those of a group.
    if about.group <= 1 and not Wasm.here then return nil, Failure.system(sys.EPERM) end
    return send(-about.group, sys.SIGKILL)
  elseif name == "signal" then
    local number = math.tointeger(tonumber(value))
    if number == nil then return nil, Failure.new("use: signal NUMBER") end
    return send(pid, number)
  end
  return nil, Failure.new("ctl takes kill, killgrp and signal, not " .. name)
end

local record Programs
end

--- Returns what is at each path, for [`Directory.serve`], [`Directory.listen`] or [`Service.run`]. The files say what is true
--- as they are opened.
function Programs.open(): Service.At
  return Service.folder({ README = Service.readme(README) }, {
    names = function(): ({string}) | (nil, Failure)
      local names: mut {string} = {}
      local pids, why = programs.list()
      if pids == nil then return nil, why end
      for i, pid in ipairs(pids) do
        names[i] = tostring(pid)
      end
      return names
    end,
    find = function(name: string): Service.At?
      local pid = if name:find("^[1-9]%d*$") ~= nil then math.tointeger(tonumber(name)) else nil end
      if pid == nil or programs.about(pid) == nil then return nil end
      return Service.folder({
        status = Service.file({ read = function(): (string) | (nil, Failure) return status(pid) end }),
        ns = Service.file({ read = function(): (string) | (nil, Failure) return namespace(pid) end }),
        ctl = Service.control(function(): string return tostring(pid) .. "\n" end,
          function(verb: string, value: string): (true) | (nil, Failure)
            return command(pid, verb, value)
          end),
      })
    end,
  })
end

return Programs
