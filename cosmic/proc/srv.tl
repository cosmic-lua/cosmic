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
--- To start a program and wait for its end, see [`cosmic.child.srv`].

local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local programs = require("internal.cosmic.programs")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

--- The file `README`.
local README <const> = [[
The programs that run here: see what each one is, end it, and keep how it begins again.

# Files

    PID/status    a JSON object: `pid`, `parent`, `group` (its process group), `state`, `dir` (its directory) and
                  `words` (what it was started with). `state` is "running", or "ended" while the program that started
                  it has not asked how it ended
    PID/ns        the directories that programs of cosmic gave it at its start, in the order in which they were put
                  there: a JSON object on each line, with `path` and `from`. `from` is a database, or the socket, the address or the URL of a
                  service, and one with a slash at its end is a folder of sockets. A database can have `snapshot`, and
                  a service `part`. What the program has mounted since is not there
    PID/ctl       a read gives the number. A write takes the lines below
    PID/resume    how the program begins again after all programs ended, as when a page loads anew: a JSON object with
                  `dir` (the directory to start in) and `argv` (the words). A write replaces it, and an empty one
                  removes it
    resume/LABEL  the same record by its label, for the program that starts it

PID is the number of the program (its process id), or `self` for the one that reads or writes. A listing leaves `self` out.
There is no `self` for a program whose number the system does not tell, as one on another computer.

`dir` is missing and `words` is empty if the system does not tell them, as for another user's program. `words` and `ns`
can also be empty just after the start of a program. For a program that began in a volume or in served files, or that runs
in a page or app, `dir` is the directory where it began: the system knows no later one. A byte that is no UTF-8 is U+FFFD in `status` and `ns`.

# How a program begins again

A program that starts others can give each a label of its own, such as the id of a window, in the variable COSMIC_RESUME. The
program, or one that it starts, writes the record once it has something to go on with. The words must go on with that, and
not do it again. The record stays when the programs end. The starter then reads resume/LABEL and starts what it says, or
removes it once the program has ended for good (`: > resume/LABEL`). A program without a label has no starter that would
begin it again, so a write fails.

# The lines of PID/ctl

    kill             ends the program at once
    killgrp          ends all programs of its process group at once
    signal NUMBER    sends a signal to the program

# Examples

    cat [0-9]*/status
    grep make [0-9]*/status
    echo signal 15 > 4711/ctl
    echo '{"dir":"/home","argv":["edit","notes"]}' > self/resume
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
  --- The variable with the label by which its starter finds how a program begins again. A program that starts others which
  --- are no part of its own work unsets it for them.
  LABEL: string
end

Programs.LABEL = "COSMIC_RESUME"

--- The schema of the records.
local STEPS <const>: {Sqlite.Migration} = {
  "CREATE TABLE records (label TEXT PRIMARY KEY, record TEXT NOT NULL) WITHOUT ROWID;",
}

--- The record in `text`, as it is kept.
local function record_in(text: string): (string) | (nil, Failure)
  local fields, why = Json.decode_object(text)
  if fields == nil then return nil, why end
  local dir, argv = Json.string_of(fields["dir"]), Json.array_of(fields["argv"])
  if dir == nil or dir:sub(1, 1) ~= "/" or argv == nil or #argv == 0 then
    return nil, Failure.new('use: {"dir": "/PATH", "argv": ["PROGRAM", ...]}')
  end
  for _, word in ipairs(argv) do
    if Json.string_of(word) == nil then return nil, Failure.new("each of argv must be a string") end
  end
  return assert(Json.encode({ dir = dir, argv = argv })) .. "\n"
end

--- How programs begin again, by their labels, in a database.
local class Records
  mut db?: Sqlite.Handle

  --- The database, which is made when it is first needed.
  function opened(self): (Sqlite.Handle) | (nil, Failure)
    local there = self.db
    if there ~= nil then return there end
    local folder, absent = Fs.state_dir("cosmic")
    if folder == nil then return nil, absent end
    local made, unmade = Fs.mkdirs(folder, 0x1c0)
    if made == nil then return nil, unmade end
    local db, why = Sqlite.open(folder .. "/resume.db", { writable = true, mode = 0x180 })
    if db == nil then return nil, why end
    local ready, unready = db:migrate(STEPS)
    if ready == nil then
      local _, _ = db:close()
      return nil, unready
    end
    self.db = db
    return db
  end

  function labels(self): ({string}) | (nil, Failure)
    local db, why = self:opened()
    if db == nil then return nil, why end
    local rows, unread = db:rows("SELECT label FROM records ORDER BY label")
    if rows == nil then return nil, unread end
    local out: mut {string} = {}
    for i, row in ipairs(rows) do
      out[i] = row:text(1)
    end
    return out
  end

  function read(self, label: string): (string) | (nil, Failure)
    local db, why = self:opened()
    if db == nil then return nil, why end
    local row, unread = db:one("SELECT record FROM records WHERE label = ?1", { label })
    if row ~= nil then return row:text(1) end
    return nil, unread or Failure.system(sys.ENOENT, label)
  end

  function write(self, label: string, text: string): (true) | (nil, Failure)
    local db, why = self:opened()
    if db == nil then return nil, why end
    if text:find("^%s*$") ~= nil then
      return db:run("DELETE FROM records WHERE label = ?1", { label })
    end
    local kept, bad = record_in(text)
    if kept == nil then return nil, bad end
    return db:run("INSERT OR REPLACE INTO records (label, record) VALUES (?1, ?2)", { label, kept })
  end

  --- The file with the record of `label`.
  function file(self, label: string): Service.At
    return Service.file({
      read = function(): (string) | (nil, Failure) return self:read(label) end,
      write = function(text: string): (true) | (nil, Failure) return self:write(label, text) end,
    })
  end
end

--- The label that the starter of the program `pid` gave it.
local function label_of(pid: integer): (string) | (nil, Failure)
  local about, why = programs.about(pid)
  if about == nil then return nil, why end
  for _, one in ipairs(about.env) do
    local label = one:match("^" .. Programs.LABEL .. "=(.*)$")
    if label ~= nil and FileTree.is_name(label) then return label end
  end
  return nil, Failure.new("its starter gave it no " .. Programs.LABEL .. ", so nothing would begin it again")
end

--- Returns what is at each path, for [`Directory.serve`], [`Directory.listen`] or [`Service.run`]. The files say what is true
--- as they are opened.
function Programs.open(): Service.At
  local records: Records = { db = nil }
  local all = Service.folder({
    README = Service.readme(README),
    resume = Service.folder({}, {
      names = function(): ({string}) | (nil, Failure) return records:labels() end,
      find = function(label: string): Service.At return records:file(label) end,
    }),
  }, {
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
        resume = Service.file({
          read = function(): (string) | (nil, Failure)
            local label, why = label_of(pid)
            if label == nil then return nil, why end
            return records:read(label)
          end,
          write = function(text: string): (true) | (nil, Failure)
            local label, why = label_of(pid)
            if label == nil then return nil, why end
            return records:write(label, text)
          end,
        }),
      })
    end,
  })
  return function(path: string, user: string): Directory.File?
    local rest = if path == "self" then "" else path:match("^self(/.*)$") end
    if rest == nil then return all(path, user) end
    return if user:find("^%d+$") ~= nil then all(user .. rest, user) else nil end
  end
end

return Programs
