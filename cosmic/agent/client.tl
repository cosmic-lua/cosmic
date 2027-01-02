--- @public
--- Talks with an agent through the files of a service ([`cosmic.agent.srv`]). The service can be another program, whose files are
--- in a folder such as `/mnt/agent`, or a part of this one, which then needs no mount and no socket:
---
---     Poll.run(function()
---       local agents <close> = assert(Files.open({ db = assert(Sessions.open("agents.db")), cwd = "/home" }))
---       local talk = assert(Client.begin(agents.at, { model = "opus" }))
---       talk.on = function(line: Client.Line)
---         if line.kind == "reply" then assert(Fs.stdout:write(line.text)) end
---       end
---       assert(talk:ask("What is in this folder?"))
---       assert(talk:ctl("model sonnet"))
---       talk:close()
---     end)
---
--- The client knows nothing of models, keys or tools, and no agent by its name. The words of `ctl` and the lines of `log` are
--- the same for every agent: `README` of the service has them.
---
--- All of it runs in tasks of [`Poll.run`]. While one task waits in [`Client.Talk.ask`], another one can send a text, a command or
--- an answer to a question.

local Defer = require("cosmic.defer")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Map = require("cosmic.map")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

local record Client
  --- A line of the file `log`.
  record Line
    --- What happened, such as `ask`, `reply`, `call` or `end`.
    kind: string
    --- The number of the text that the line is about, from 1.
    turn: integer
    --- The words of an `ask`, a `reply` or a `result`, else "".
    text: string
    --- All fields of the line, with these.
    fields: {string: Json.Value}
  end

  --- Where the files of a service are: the path of their folder, or what a service in this program has at its paths, which
  --- [`cosmic.agent.srv.open`] gives as `at`.
  type Where = string | Directory.At

  --- One conversation.
  interface Talk
    --- The id of the conversation, which is the name of its folder.
    id: string
    --- Gets each line of `log` in order, also those about the texts of other programs. Set it right after [`Client.begin`] or
    --- [`Client.open`], before the next wait: a line that comes while this is nil is lost.
    mut on?: function(line: Client.Line)
    --- Sends `text` to the agent, and waits until its answer is over and [`on`] has all lines of it. Returns nil and a Failure if
    --- the answer failed or was stopped, or if the service refuses the text. A model that works can take the text before the end of
    --- its answer, but with `later` the text waits for that end. If the answer is paused, the text
    --- goes on waiting, but one that comes after the pause ends that answer.
    ask: function(self: Talk, text: string, later?: boolean): (true) | (nil, Failure)
    --- Has the agent go on with an answer that was paused (the line `pause` in `log`), or that the end of the service cut off, and
    --- waits until it is over or paused again. Returns nil and a Failure then if it has no normal end, and if there is no such answer.
    resume: function(self: Talk): (true) | (nil, Failure)
    --- Writes `line` to `ctl`: a command such as `stop`, or a setting such as `model opus`.
    ctl: function(self: Talk, line: string): (true) | (nil, Failure)
    --- Answers the question about the call `call`, whose `id` a line `question` has. The agent gets `words`, such as the reason for
    --- a no.
    decide: function(self: Talk, call: string, allowed: boolean, words?: string): (true) | (nil, Failure)
    --- Keeps `bytes` as the file `name` of the conversation. A text with the link `![](files/NAME)` then gives the agent that image.
    keep_file: function(self: Talk, name: string, bytes: string): (true) | (nil, Failure)
    --- Reads `log` no more. The agent works on, and its service has what it does.
    close: function(self: Talk)
  end
end

--- A file of the service that is open.
local record Opened
  --- Returns the next bytes, or false at the end.
  read: function(): (string | false) | (nil, Failure)
  write: function(data: string): (true) | (nil, Failure)
  close: function(): (true) | (nil, Failure)
end

--- The files of a service, by their paths there.
local record Place
  --- Opens the file to read it, and to write it too with `writes`.
  open: function(path: string, writes: boolean): (Opened) | (nil, Failure)
  --- Replaces the file.
  replace: function(path: string, bytes: string): (true) | (nil, Failure)
end

--- The most bytes that one read asks for.
local PART <const> = 65536

--- Returns the files in the folder `folder`.
local function in_folder(folder: string): Place
  return {
    open = function(path: string, writes: boolean): (Opened) | (nil, Failure)
      local name = folder .. "/" .. path
      local fd, why, errno = sys.open(name, if writes then sys.O_RDWR else sys.O_RDONLY end)
      if fd == nil then return nil, Failure.of_errno(errno, why, name) end
      local file = Fs.from_fd(fd)
      return {
        read = function(): (string | false) | (nil, Failure) return file:read(PART) end,
        write = function(data: string): (true) | (nil, Failure) return file:write(data) end,
        close = function(): (true) | (nil, Failure) return file:close() end,
      }
    end,
    replace = function(path: string, bytes: string): (true) | (nil, Failure)
      return Fs.write(folder .. "/" .. path, bytes)
    end,
  }
end

--- Returns the files that `at` has in this program.
local function in_program(at: Directory.At): Place
  local function found(path: string): (Directory.File) | (nil, Failure)
    local file = at(path, "")
    if file == nil then return nil, Failure.system(sys.ENOENT, path) end
    return file
  end
  return {
    open = function(path: string, writes: boolean): (Opened) | (nil, Failure)
      local file, missing = found(path)
      if file == nil then return nil, missing end
      local opens = file.open
      if opens == nil then return nil, Failure.new("the service cannot open it here", path) end
      local open, why = opens({ reads = true, writes = writes, appends = false, empties = false })
      if open == nil then return nil, why end
      local function reads(from: integer): (string) | (nil, Failure)
        if open.next ~= nil then return open.next!(PART) end
        if open.read ~= nil then return open.read!(from, PART) end
        return ""
      end
      local offset = 0
      return {
        read = function(): (string | false) | (nil, Failure)
          local part, unread = reads(offset)
          if part == nil then return nil, unread end
          offset = offset + #part
          if part == "" then return false end
          return part
        end,
        write = function(data: string): (true) | (nil, Failure)
          local write = open.write
          if write == nil then return nil, Failure.system(sys.EACCES, path) end
          return write(data)
        end,
        close = function(): (true) | (nil, Failure)
          local close = open.close
          if close == nil then return true end
          return close(true)
        end,
      }
    end,
    replace = function(path: string, bytes: string): (true) | (nil, Failure)
      local file, missing = found(path)
      if file == nil then return nil, missing end
      local write = file.write
      if write == nil then return nil, Failure.system(sys.EACCES, path) end
      return write(bytes)
    end,
  }
end

--- How an answer ended.
local record Awaited
  mut over: boolean
  --- Why it has no normal end.
  mut why?: Failure
end

local class State is Client.Talk
  id: string
  mut on?: function(line: Client.Line)
  place: Place
  --- The file `log`, and the start of a line whose end has not been read.
  log: Opened
  mut rest: string
  --- One task reads the log at a time.
  reading: Poll.Lock
  --- The file `event`, and the task that waits there.
  event: Opened
  mut follower?: Poll.Task
  --- The answer that [`resume`] waits for, and what tells that it has ended.
  mut awaited?: Awaited
  ended: Poll.Notifier
  --- Whether the service tells nothing more.
  mut broken: boolean

  --- Gives [`on`] the lines that the log has and that were not read yet.
  function catch_up(self): (true) | (nil, Failure)
    local locked, cancelled = self.reading:acquire()
    if locked == nil then return nil, cancelled end
    local _released <close> = Defer.new(function() self.reading:release() end)
    while true do
      local part, why = self.log.read()
      if part == nil then return nil, why end
      if part == false then return true end
      local text = self.rest .. part
      local from = 1
      while true do
        local ends = text:find("\n", from, true)
        if ends == nil then break end
        self:tell(text:sub(from, ends - 1))
        from = ends + 1
      end
      self.rest = text:sub(from)
    end
  end

  function tell(self, text: string)
    local fields, _ = Json.decode_object(text, { null_value = Json.null })
    -- The log of an older cosmic can have a line that was cut.
    if fields == nil then return end
    local on, kind = self.on, Json.string_of(fields["kind"]) or ""
    if on ~= nil then
      on({ kind = kind, turn = Json.integer_of(fields["turn"]) or 0, text = Json.string_of(fields["text"]) or "", fields = fields })
    end
    if kind ~= "end" and kind ~= "pause" then return end
    local why = if kind == "pause" then "the answer is paused again" else Json.string_of(fields["why"]) end
    local awaited = self.awaited
    if awaited == nil then return end
    awaited.over, awaited.why = true, if why ~= nil then Failure.new(why) else nil end
    self.awaited = nil
    self.ended:notify_all()
  end

  --- Reads the log each time that the service says that something changed, until that ends.
  function follow(self)
    while true do
      local read, _ = self:catch_up()
      if read == nil then return end
      local told, _ = self.event.read()
      if told == nil or told == false then return end
    end
  end

  --- Writes `text` to the file at `path`, and returns why the service refuses it.
  function put(self, path: string, text: string): (true) | (nil, Failure)
    local file, unopened = self.place.open(path, true)
    if file == nil then return nil, unopened end
    local written, why = file.write(text)
    local closed, unclosed = file.close()
    if written == nil then return nil, why end
    if closed == nil then return nil, unclosed end
    return true
  end

  function ask(self, text: string, later?: boolean): (true) | (nil, Failure)
    -- A file that got no text gives the answer to the one before.
    if text == "" then return nil, Failure.new("the text is empty") end
    local cons, unopened = self.place.open(self.id .. (if later == true then "/later" else "/cons" end), true)
    if cons == nil then return nil, unopened end
    local _closes <close> = Defer.new(function() local _, _ = cons.close() end)
    local written, unwritten = cons.write(text)
    if written == nil then return nil, unwritten end
    local trouble: Failure? = nil
    while true do
      local part, why = cons.read()
      if part == nil then trouble = why end
      if part == nil or part == false then break end
    end
    local read, unread = self:catch_up()
    if trouble ~= nil then return nil, trouble end
    if read == nil then return nil, unread end
    return true
  end

  function resume(self): (true) | (nil, Failure)
    -- What ended before is then read.
    local read, unread = self:catch_up()
    if read == nil then return nil, unread end
    local awaited: Awaited = { over = false, why = nil }
    self.awaited = awaited
    local done, why = self:ctl("resume")
    if done == nil then
      self.awaited = nil
      return nil, why
    end
    while not awaited.over do
      if self.follower == nil or self.broken then
        return nil, Failure.new("the log of the service has ended")
      end
      local woken, cancelled = self.ended:wait()
      if woken == nil then return nil, cancelled end
    end
    local trouble = awaited.why
    if trouble ~= nil then return nil, trouble end
    return true
  end

  function ctl(self, line: string): (true) | (nil, Failure)
    return self:put(self.id .. "/ctl", line .. "\n")
  end

  function decide(self, call: string, allowed: boolean, words?: string): (true) | (nil, Failure)
    -- A new line in the words would begin another command.
    local said = (words or ""):gsub("%s+", " ")
    return self:put("confirm", (if allowed then "allow " else "deny " end) .. self.id .. " " .. call .. " " .. said .. "\n")
  end

  function keep_file(self, name: string, bytes: string): (true) | (nil, Failure)
    return self.place.replace(self.id .. "/files/" .. name, bytes)
  end

  function close(self)
    local follower = self.follower
    self.follower = nil
    self.ended:notify_all()
    if follower == nil then return end
    Poll.shielded(function()
      follower:cancel()
      local _, _ = follower:join()
    end)
    local _, _ = self.event.close()
    local _, _ = self.log.close()
  end
end

--- Returns the files at `where`.
local function place_of(where: Client.Where): Place
  return if where is string then in_folder(where) else in_program(where) end
end

--- Returns the conversation `id` of `place`. With `new`, its log is read from the start, else from its end.
local function talk_of(place: Place, id: string, new: boolean): (Client.Talk) | (nil, Failure)
  -- Before the log: a line that comes between the two is then told.
  local event, untold = place.open(id .. "/event", false)
  if event == nil then return nil, untold end
  local log, unread = place.open(id .. "/log", false)
  if log == nil then
    local _, _ = event.close()
    return nil, unread
  end
  local talk: State = { id = id, on = nil, place = place, log = log, rest = "", reading = Poll.lock("a client is used outside a task"), event = event, follower = nil, awaited = nil, ended = Poll.notifier(), broken = false }
  if not new then
    local read, why = talk:catch_up()
    if read == nil then
      local _, _ = event.close()
      local _, _ = log.close()
      return nil, why
    end
  end
  talk.follower = Poll.spawn(function()
    talk:follow()
    talk.broken = true
    talk.ended:notify_all()
  end)
  return talk
end

--- Begins a conversation with the service at `where`, with the settings `settings` of `ctl` by their names. Returns nil and a
--- Failure if the service refuses one of them.
function Client.begin(where: Client.Where, settings?: {string: string}): (Client.Talk) | (nil, Failure)
  local place = place_of(where)
  local ctl, unopened = place.open("clone", true)
  if ctl == nil then return nil, unopened end
  local _closes <close> = Defer.new(function() local _, _ = ctl.close() end)
  local given = settings or {}
  for _, name in ipairs(Map.sorted_keys(given)) do
    local set, unset = ctl.write(name .. " " .. given[name]! .. "\n")
    if set == nil then return nil, unset end
  end
  local said, why = ctl.read()
  if said == nil then return nil, why end
  local id = if said == false then nil else said:match("^(%w+)\n") end
  if id == nil then return nil, Failure.new("the service gave no id for a new conversation") end
  return talk_of(place, id, true)
end

--- Goes on with the conversation `id` of the service at `where`. [`Client.Talk.on`] gets the lines that come from then on.
function Client.open(where: Client.Where, id: string): (Client.Talk) | (nil, Failure)
  return talk_of(place_of(where), id, false)
end

return Client
