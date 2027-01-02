--- Programs that offer what they do as files at a socket. [`cosmic.directory`] asks one function what is at a path. This
--- module has the parts that most of these functions are made of, and runs the program that serves them.
---
---     local README <const> = [[
---     The time, and a tick for each second.
---
---         ctl     the time zone
---         ticks   a line for each second so far
---         event   a read waits for the next tick
---     ]]
---     local function clock(): Service.At
---       local ticks = Service.log()
---       return Service.folder({
---         README = Service.readme(README),
---         ctl = Service.control(function(): string return "zone UTC\n" end, {
---           zone = function(value: string): (true) | (nil, Failure)
---             if value ~= "UTC" then return nil, Failure.new("use: zone UTC") end
---             return true
---           end,
---         }),
---         ticks = Service.file(ticks:file()),
---         event = Service.file(ticks:event("ticks")),
---       })
---     end
---     assert(Service.run("clock", clock))
---
--- Each part is a [`Service.At`], the function that [`Directory.serve`] and [`Directory.listen`] take. So a part can be
--- tested alone, and one part can be a folder in another.
---
--- - [`Service.folder`] is a folder with fixed names, and others that it finds when it is asked.
--- - [`Service.readme`] is the file `README`, which says what a service is for and how to use it.
--- - [`Service.log`] is a text that only grows. Its file ends as any file does.
--- - [`Service.event`] is the file that waits until such a text has grown. No other file of a log waits.
--- - [`Service.lines`] is a file whose reads wait for the next line of any kind.
--- - [`Service.changes`] has the file that waits for the next change of the entries in a folder.
--- - [`Service.control`] is a file of commands and settings, one on each line.
--- - [`Service.posts`] is a file to which each program adds one text, such as a comment.
--- - [`Service.exchange`] is a file that takes a text and then gives the answer to it.
--- - [`Service.files`] is a folder of files that programs write.
--- - [`cosmic.service.collection`] is a folder of entries that are kept in a database.
--- - [`cosmic.service.entries`] says how a program makes, deletes and watches the entries of a folder, and tests it. It is
---   the same in each service.
--- - [`cosmic.service.conversations`] says which files a service with conversations has, and tests them.
--- - [`Service.run`] serves them at a socket with a name until a signal ends the program.
---
--- A module that serves one subject as files is named `cosmic.X.srv`. `cosmic.X` is the library for that subject, if there
--- is one:
---
--- - [`cosmic.proc.srv`] has the programs that run here as files.
--- - [`cosmic.child.srv`] has the commands of this computer as files.
--- - [`cosmic.draw.srv`] has the screen, for programs that draw on it, as files.
--- - [`cosmic.volume.srv`] has the files of a volume as they were at earlier times.
--- - [`cosmic.net.srv`] has the network as files.
--- - [`cosmic.fs.srv`] has all files of a program, for other computers.
--- - [`cosmic.net.unix.srv`] has the Unix sockets of this computer as files.
--- - [`cosmic.factotum.srv`] keeps the keys of a person, which programs can add and not read.
--- - [`cosmic.agent.srv`] has conversations with agents as files.
--- - [`cosmic.agent.claude_code.srv`] has the Claude Code of this computer as files.
--- - [`cosmic.tailscale.srv`] has a tailnet as files.
---
--- `cosmic serve` runs those of `claude`, `agent`, `cmd` and `unix` from a terminal. Any other program that serves calls
--- [`Service.run`].
---
--- [`cosmic.agent.service`] is not one of these modules: a program that answers texts uses it to serve itself.

local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

--- The file of [`Service.lines`].
local function lines_of(opens: function(): (function(): (string) | (nil, Failure))): Directory.File
  return { mode = 0x124, open = function(_: Directory.How): Directory.Open
    local waits = opens()
    -- What is still to be given, and what the last read gave, at which offset.
    local left, gave, gave_at = "", "", -1
    -- One read waits for the next line, and another one of the same open for what that leaves of it.
    local turn = Poll.lock("a file whose reads wait is read outside a task")
    return { read = function(at: integer, count: integer): (string) | (nil, Failure)
      -- A read that was cancelled as the reply came did not get it, and its offset did not move.
      if at == gave_at then left = gave .. left end
      gave, gave_at = "", -1
      local mine, cancelled = turn:acquire()
      if mine == nil then return nil, cancelled end
      local _ <close> = Defer.new(function() turn:release() end)
      if left == "" then
        local line, why = waits()
        if line == nil then return nil, why end
        left = line
      end
      gave, gave_at = left:sub(1, count), at
      left = left:sub(count + 1)
      return gave
    end }
  end }
end

--- The file of [`Service.event`].
local function growth(file: string, size: function(): integer, more: function(at: integer): (boolean) | (nil, Failure)): Directory.File
  return lines_of(function(): (function(): (string) | (nil, Failure))
    -- The size that this reader knows.
    local known = size()
    return function(): (string) | (nil, Failure)
      local grown, why = more(known)
      if grown == nil then return nil, why end
      if not grown then return "" end
      known = size()
      return assert(Json.encode({ file = file, size = known })) .. "\n"
    end
  end)
end

--- A text that only grows. Many can read it at the same time, each at its own pace.
local class Log
  --- The text in the pieces that it came in.
  pieces: mut {string}
  --- The offset of the first byte of each piece.
  starts: mut {integer}
  --- The number of its bytes.
  mut size: integer
  --- Whether it has ended.
  mut over: boolean
  --- Why it failed, if it did.
  mut why?: Failure
  --- Wakes the readers that wait.
  grown: Poll.Notifier

  --- Adds `text`, and wakes the readers that wait. Raises if the log has ended.
  function append(self, text: string)
    if self.over then error("service: a log that has ended takes no more", 2) end
    if text == "" then return end
    self.pieces[#self.pieces + 1] = text
    self.starts[#self.starts + 1] = self.size
    self.size = self.size + #text
    self.grown:notify_all()
  end

  --- Ends the log. A reader that has all of it then finds its end, or fails with `why`. A second call does nothing.
  function finish(self, why?: Failure)
    if self.over then return end
    self.over, self.why = true, why
    self.grown:notify_all()
  end

  --- Returns at most `count` bytes from the offset `at`. At the end it waits for more, and returns "" once the log has
  --- ended. Returns nil and a Failure if the log failed, or if the wait is cancelled.
  function read(self, at: integer, count: integer): (string) | (nil, Failure)
    local there, why = self:more(at)
    if there == nil then return nil, why end
    return self:part(at, count)
  end

  --- Waits until the log has more than `at` bytes, and returns true. Returns false once it has ended without them. Returns
  --- nil and a Failure if the log failed, or if the wait is cancelled.
  function more(self, at: integer): (boolean) | (nil, Failure)
    while at >= self.size do
      if self.over then
        local why = self.why
        if why ~= nil then return nil, why end
        return false
      end
      local woken, why = self.grown:wait()
      if woken == nil then return nil, why end
    end
    return true
  end

  --- Returns at most `count` bytes from the offset `at` of what is there now, "" at the end.
  function part(self, at: integer, count: integer): string
    if at >= self.size then return "" end
    -- The last piece that starts at `at` or before it.
    local low, high = 1, #self.starts
    while low < high do
      local middle = (low + high + 1) // 2
      if self.starts[middle]! <= at then low = middle else high = middle - 1 end
    end
    local out: mut {string} = {}
    local left = count
    local skip = at - self.starts[low]!
    for i = low, #self.pieces do
      if left <= 0 then break end
      local part = self.pieces[i]!:sub(skip + 1, skip + left)
      out[#out + 1] = part
      left, skip = left - #part, 0
    end
    return table.concat(out)
  end

  --- Returns the log as a file that ends where the log ends now.
  function file(self): Directory.File
    return { mode = 0x124, size = function(): integer return self.size end, open = function(_: Directory.How): Directory.Open
      return { read = function(at: integer, count: integer): string return self:part(at, count) end }
    end }
  end

  --- Returns the file `event` for the log, which is the file `name` ([`Service.event`]). It ends once the log has ended,
  --- and fails if the log did.
  function event(self, name: string): Directory.File
    return growth(name, function(): integer return self.size end, function(at: integer): (boolean) | (nil, Failure)
      return self:more(at)
    end)
  end
end

--- Where one program is in a text that it reads piece by piece. Its offsets count what it wrote too, so they do not say.
local class Cursor
  --- The number of bytes that it was given.
  mut given: integer
  --- The offset of its last read, and how much that gave.
  mut at?: integer
  mut size: integer
  --- The number of the text, which a read that waited can find changed.
  mut text: integer

  --- Returns where a read at the offset `at` goes on, and the number of the text. A read at the same offset as the last did
  --- not get what that gave, because it was cancelled as the reply came, and has it again.
  function start(self, at: integer): integer, integer
    if self.at == at then self.given = self.given - self.size end
    self:forget()
    return self.given, self.text
  end

  --- Says that the read at the offset `at`, which went on at `from` in the text `text`, gives `size` bytes.
  function gives(self, text: integer, from: integer, at: integer, size: integer)
    if text ~= self.text then return end
    self.at, self.size, self.given = at, size, from + size
  end

  --- Says that the offsets begin anew, as after a write. The next read has nothing again.
  function forget(self)
    self.at, self.size = nil, 0
  end

  --- Goes to the start of another text.
  function reset(self)
    self:forget()
    self.given, self.text = 0, self.text + 1
  end
end

local function new_cursor(): Cursor
  return { given = 0, at = nil, size = 0, text = 0 }
end

--- One line of a file `event`, and the one after it. A reader holds the last line that it had, so the lines that all readers
--- have had are let go.
local record Change
  --- The line, with its end.
  line: string
  --- The change after it, or nil if there is none yet.
  mut next?: Change
end

--- What happened to the entries of a folder, for the file `event` beside them.
local class Changes
  --- The newest change. It has an empty line before the first one.
  mut last: Change
  --- Wakes the reads that wait for the next change.
  happened: Poll.Notifier

  --- Says that `op` was done to the entry `id`. The names of `op` are in [`cosmic.service.entries`]. `more` has more fields
  --- for the line.
  function tell(self, id: string, op: string, more?: {string: Json.Value})
    local rest = if more ~= nil and next(more) ~= nil then "," .. assert(Json.encode(more)):sub(2) else "}" end
    local change: Change = { line = ('{"id":%s,"op":%s%s\n'):format(Json.quote(id), Json.quote(op), rest), next = nil }
    self.last.next = change
    self.last = change
    self.happened:notify_all()
  end

  --- Returns the file `event`. Each program that opens it gets the changes from then on, and a read waits for the next one.
  function event(self): Directory.File
    return lines_of(function(): (function(): (string) | (nil, Failure))
      local seen = self.last
      return function(): (string) | (nil, Failure)
        while true do
          local after = seen.next
          if after ~= nil then
            seen = after
            return after.line
          end
          local woken, why = self.happened:wait()
          if woken == nil then return nil, why end
        end
      end
    end)
  end
end

local record Service
  --- Says what is at a path within a part, "" for the part itself, for the caller `user` ([`Directory.At`]). Returns nil if
  --- nothing is there.
  type At = Directory.At

  --- A text that only grows, as [`Service.log`] makes it.
  type Log = Log

  --- What happened to the entries of a folder, as [`Service.changes`] makes it.
  type Changes = Changes

  --- One change of them.
  type Change = Change

  --- Does one line of a file of commands ([`Service.control`]). `value` is the rest of the line, with no blanks around it, and
  --- `name` is its first word. A Failure says how to write the line, such as `use: dir PATH`.
  type Take = function(value: string, name: string): (true) | (nil, Failure)

  --- The entries of a folder that change while it is served.
  record Others
    --- Returns their names, for a listing.
    names: function(): ({string}) | (nil, Failure)
    --- Returns the entry `name`, or nil if there is none. It can find one that `names` leaves out.
    find: function(name: string): At?
    --- Deletes the entry `name`, as `rm -r` asks for. Without it, no entry can be deleted.
    remove?: function(name: string): (true) | (nil, Failure)
  end

  --- Where a `cosmic machine` has the sockets of what it gives itself, such as `keys`, and the folder `host` with what the computer has: `/dev/machine`.
  --- The services that programs of the machine run are in [`Service.sockets`].
  MACHINE: string

  --- Where the files of [`Service.files`] are kept.
  record FileStore
    --- Returns their names, for a listing.
    names: function(): ({string}) | (nil, Failure)
    --- Returns the bytes of the file `name`, or false if there is none.
    read: function(name: string): (string | false) | (nil, Failure)
    --- Keeps `bytes` as the file `name`, in place of what it had.
    write: function(name: string, bytes: string): (true) | (nil, Failure)
  end
end

Service.MACHINE = "/dev/machine"

--- Where the sockets of the services are in a `cosmic machine` on a computer. They are at `/srv` too, after the computer's own files there.
local POSTED <const> = Service.MACHINE .. "/srv"

--- Returns the part that is the one file `file`.
function Service.file(file: Directory.File): Service.At
  return function(path: string): Directory.File?
    return if path == "" then file else nil end
  end
end

--- Returns the file `README` for the top of a service, with `text`. Each service has one, for people and agents, so that it
--- explains itself wherever it is mounted. The first line says in one sentence what the service is for, so
--- `head -n 1 /mnt/*/README` lists what a program has. The rest says what each file is, which lines `ctl` takes, and has
--- two or three examples. Its paths begin at the top of the service, because the text does not know where that is mounted.
function Service.readme(text: string): Service.At
  return Service.file({ mode = 0x124, size = function(): integer return #text end, open = function(_: Directory.How): Directory.Open
    return { read = function(at: integer, count: integer): string
      return text:sub(at + 1, at + count)
    end }
  end })
end

--- Returns a folder. `entries` are the parts in it by their names, and `others` are those that come and go.
---
---     Service.folder({ version = Service.file({ read = function(): string return "1\n" end }) })
function Service.folder(entries: {string: Service.At}, others?: Service.Others): Service.At
  local fixed: mut {string} = {}
  for name in pairs(entries) do
    fixed[#fixed + 1] = name
  end
  table.sort(fixed)
  local remove = if others ~= nil then others.remove else nil end
  local folder: Directory.File = { remove = if remove ~= nil then function(name: string): (true) | (nil, Failure)
    if entries[name] ~= nil then return nil, Failure.system(sys.EPERM, name) end
    return remove(name)
  end else nil end, names = function(): ({string}) | (nil, Failure)
    local names = table.move(fixed, 1, #fixed, 1, {})
    if others ~= nil then
      local more, why = others.names()
      if more == nil then return nil, why end
      table.move(more, 1, #more, #names + 1, names)
    end
    return names
  end }
  return function(path: string, user: string): Directory.File?
    if path == "" then return folder end
    local name, rest = path:match("^([^/]+)/?(.*)$")
    if name == nil then return nil end
    local entry = entries[name]
    if entry == nil and others ~= nil then entry = others.find(name) end
    if entry == nil then return nil end
    return entry(rest or "", user)
  end
end

--- Returns a folder that takes a file with any name, whole once the writer closes it. [`Directory`] makes no files, so a
--- name that nobody wrote is there for a program that asks for it, but not in the listing, and a read of it fails.
function Service.files(kept: Service.FileStore): Service.At
  return Service.folder({}, {
    names = kept.names,
    find = function(name: string): Service.At
      return Service.file({
        read = function(): (string) | (nil, Failure)
          local bytes, why = kept.read(name)
          if bytes == nil then return nil, why end
          if bytes == false then return nil, Failure.system(sys.ENOENT, name) end
          return bytes
        end,
        write = function(bytes: string): (true) | (nil, Failure) return kept.write(name, bytes) end,
      })
    end,
  })
end

--- Returns a new, empty log, in a task of [`Poll.run`].
function Service.log(): Service.Log
  local log: Log = { pieces = {}, starts = {}, size = 0, over = false, why = nil, grown = Poll.notifier() }
  return log
end

--- Returns the changes of the entries in a folder, with none in them, in a task of [`Poll.run`].
function Service.changes(): Service.Changes
  local changes: Changes = { last = { line = "", next = nil }, happened = Poll.notifier() }
  return changes
end

--- Returns the file `event` that says when the file `file` beside it has grown. That file only grows, and never waits. A
--- read of `event` waits until the file is larger than it was when `event` was opened, or than the line before said. It then
--- gives a JSON object {file, size} on a line. So a reader opens `event`, reads the file to its end, and reads it on from there
--- after each line of `event`. It misses nothing, and a line can be about bytes that it has.
---
--- `size` returns the number of bytes now. `more` waits until there are more than `at`, and returns true, or false if no
--- more will come, where `event` ends.
function Service.event(file: string, size: function(): integer, more: function(at: integer): (boolean) | (nil, Failure)): Directory.File
  return growth(file, size, more)
end

--- Returns a file whose reads wait for the next line, for an `event` that tells more than the growth of one file. `opens` is
--- called for each open, and returns what waits for the next line of that reader. That returns the line with its end, or
--- "" where the file ends.
function Service.lines(opens: function(): (function(): (string) | (nil, Failure))): Directory.File
  return lines_of(opens)
end

--- Returns what reads the text of `says`, which it asks for once, and what makes the next read ask again.
local function reader_of(says: function(): (string) | (nil, Failure)): function(at: integer, count: integer): (string) | (nil, Failure), function()
  local text: string? = nil
  local cursor = new_cursor()
  return function(at: integer, count: integer): (string) | (nil, Failure)
    local now = text
    if now == nil then
      local said, why = says()
      if said == nil then return nil, why end
      now = said
    end
    text = now
    local from, which = cursor:start(at)
    local part = now:sub(from + 1, from + count)
    cursor:gives(which, from, at, #part)
    return part
  end, function()
    text = nil
    cursor:reset()
  end
end

--- Returns why a file of commands that takes those in `takes` refuses a line. It names the ones that it takes. It does not
--- have the word that was written, which can be a secret, such as a key, that nobody else should read.
local function no_such(takes: {string: Service.Take}): Failure
  local names: mut {string} = {}
  for name in pairs(takes) do
    names[#names + 1] = name
  end
  table.sort(names)
  local last = table.remove(names) or "no command"
  return Failure.new("no such command. Use " .. (if #names > 0 then table.concat(names, ", ") .. " or " else "" end) .. last)
end

--- Returns a file of settings and commands. A read gives the text of `says`, or fails as it does. Each line that is written
--- begins with a name in `takes`, and calls the function there. A name that is not there is refused with those that are. The
--- write fails with the first Failure, and the lines after that one are not taken. Each write has whole lines, as
--- `echo model opus > ctl` writes them.
function Service.control(says: function(): (string) | (nil, Failure), takes: {string: Service.Take}): Service.At
  return Service.file({ mode = 0x180, open = function(_: Directory.How): Directory.Open
    local read, anew = reader_of(says)
    return {
      read = read,
      write = function(data: string): (true) | (nil, Failure)
        anew()
        for line in data:gmatch("[^\n]+") do
          local name, value = line:match("^%s*(%S+)%s*(.-)%s*$")
          if name ~= nil then
            local take = takes[name]
            if take == nil then return nil, no_such(takes) end
            local taken, why = take(value or "", name)
            if taken == nil then return nil, why end
          end
        end
        return true
      end,
    }
  end })
end

--- Returns a command for [`Service.control`] that has no words after it, such as `stop`. A line with words is refused, and
--- `does` is not called. Otherwise `does` gets the name.
function Service.bare(does: function(name: string): (true) | (nil, Failure)): Service.Take
  return function(value: string, name: string): (true) | (nil, Failure)
    if value ~= "" then
      return nil, Failure.new(name .. " takes nothing after it, and nothing was done")
    end
    return does(name)
  end
end

--- Returns a file to which each program adds one text, such as the comments on something. A read gives the text of `says`,
--- or fails as it does. All that a program writes until it closes the file is one text, in any number of writes, with `>`
--- and with `>>`. `takes` then gets it, and a Failure of `takes` fails the close. A program that ends before that has added
--- nothing.
function Service.posts(says: function(): (string) | (nil, Failure), takes: function(text: string): (true) | (nil, Failure)): Service.At
  return Service.file({ mode = 0x180, open = function(_: Directory.How): Directory.Open
    local pieces: mut {string} = {}
    local read, anew = reader_of(says)
    return {
      read = read,
      write = function(data: string): true
        pieces[#pieces + 1] = data
        anew()
        return true
      end,
      close = function(whole: boolean): (true) | (nil, Failure)
        if not whole or #pieces == 0 then return true end
        return takes(table.concat(pieces))
      end,
    }
  end })
end

--- Returns a file that takes a text and gives an answer. What a program writes is one text, which is whole when the
--- program reads from the file or closes it. A program that ends before that has asked nothing. `asks` then takes the text, and returns the log that will have the answer.
--- The program reads that log to its end, and can then write the next text. A program that has written nothing reads
--- the log that `last` returns, or nothing if there is none.
function Service.exchange(asks: function(text: string): (Service.Log) | (nil, Failure), last: function(): Service.Log?): Service.At
  return Service.file({ mode = 0x180, open = function(_: Directory.How): Directory.Open
    local pieces: mut {string} = {}
    local answer: Service.Log? = nil
    local cursor = new_cursor()
    local function ask(): (true) | (nil, Failure)
      if #pieces == 0 then return true end
      local text = table.concat(pieces)
      pieces = {}
      cursor:forget()
      local log, why = asks(text)
      if log == nil then
        -- What it reads after that is no answer to an earlier text.
        local none = Service.log()
        none:finish()
        answer = none
        cursor:reset()
        return nil, why
      end
      answer = log
      cursor:reset()
      return true
    end
    return {
      read = function(at: integer, count: integer): (string) | (nil, Failure)
        local asked, unasked = ask()
        if asked == nil then return nil, unasked end
        local log = answer or last()
        if log == nil then return "" end
        answer = log
        local from, which = cursor:start(at)
        local part, why = log:read(from, count)
        if part == nil then return nil, why end
        cursor:gives(which, from, at, #part)
        return part
      end,
      write = function(data: string): true
        if data ~= "" then pieces[#pieces + 1] = data end
        return true
      end,
      close = function(whole: boolean): (true) | (nil, Failure)
        if not whole then return true end
        return ask()
      end,
    }
  end })
end

--- Returns the folder with the sockets of the services:
---
--- - `/srv` in a web page or its app;
--- - `/dev/machine/srv` in another `cosmic machine`, whose programs find them in `/srv` too;
--- - else `srv` in the folder `cosmic` of [`Fs.state_dir`], which is `~/.local/state/cosmic`.
---
--- Makes the folder. Returns nil and a Failure if it cannot be made.
function Service.sockets(): (string) | (nil, Failure)
  if not Wasm.here and Fs.stat(POSTED) ~= nil then return POSTED end
  local folder = "/srv"
  if not Wasm.here then
    local state, why = Fs.state_dir("cosmic")
    if state == nil then return nil, why end
    folder = state .. "/srv"
  end
  local made, unmade = Fs.mkdirs(folder, 0x1c0)
  if made == nil then return nil, unmade end
  return folder
end

--- Returns the path of the socket for the service `name` in [`Service.sockets`]: `NAME` in a `cosmic machine`, a
--- web page or its app, and else `NAME.sock`.
function Service.socket(name: string): (string) | (nil, Failure)
  local folder, why = Service.sockets()
  if folder == nil then return nil, why end
  return folder .. "/" .. name .. (if Wasm.here or folder == POSTED then "" else ".sock" end)
end

--- Listens at `address`, or else at [`Service.socket`] of `name`, and serves what `make` returns until SIGHUP, SIGINT or
--- SIGTERM comes. It then closes the socket and returns true. Returns nil and a Failure if `make` does, or if it cannot listen, such as when
--- another service already listens there. `make` runs in a task of [`Poll.run`]. `ends` is called last, to end the tasks
--- that the service started, and this call waits until they have ended.
function Service.run(name: string, make: function(): (Service.At) | (nil, Failure), ends?: function(), address?: Net.Address): (true) | (nil, Failure)
  local trouble: Failure? = nil
  Poll.within(function()
    local guard, unguarded = Signal.guard()
    if guard == nil then
      trouble = unguarded
      return
    end
    local _held <close> = guard
    local at = address
    if at == nil then
      local path, why = Service.socket(name)
      if path == nil then
        trouble = why
        return
      end
      at = Net.unix(path)
    end
    -- Before `make`: it can change what a program that serves here already has.
    local listener, why = Net.listen(at, { stale = "replace" })
    if listener == nil then
      trouble = why
      return
    end
    local served = false
    local _closes <close> = Defer.new(function()
      if not served then local _, _ = listener:close() end
    end)
    local part, unmade = make()
    if part == nil then
      trouble = unmade
      return
    end
    served = true
    do
      local files = Directory.serve_connections(listener, function(_: Net.Conn): Directory.At
        return part
      end, { on_error = function(_: string)
      end })
      local signal, unwaited = guard:wait()
      if signal == nil and unwaited.kind ~= "cancelled" then trouble = unwaited end
      files:close()
    end
    if ends ~= nil then ends() end
    local _, _ = guard:release()
  end)
  local why = trouble
  if why ~= nil then return nil, why end
  return true
end

return Service
