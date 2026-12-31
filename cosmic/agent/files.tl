--- @public
--- Conversations with agents as files. A program serves them, at `/mnt/agent` say, for windows, programs and other
--- agents:
---
---     local db = assert(Sessions.open("/home/agents.db"))
---     local agents <close> = assert(Files.open({ db = db, cwd = "/home", service = function(name: string): string
---       return "/n/" .. name
---     end }))
---     local served <close> = assert(Directory.serve("/mnt/agent", agents.at))
---
--- The files:
---
---     index        a line for each conversation: its id, model, status and directory
---     new/         to open a file here begins a conversation, and opens that file of it
---     ID/ctl       `id ID`, then the settings, one `NAME VALUE` on each line. Takes such lines, and `stop`.
---     ID/cons      takes a text for the agent, and gives its answer, as that of [`cosmic.agent.service`] does
---     ID/body      the transcript, as Markdown
---     ID/status    waits (for a first text), works, done or failed, with the reason
---
--- The setting `model` says who answers. `claude/opus` is the model `opus` of the service `claude`, and `echo` is the
--- service `echo`. It is set before the first text. Another model of the same service can take its place later.
---
--- An agent service ([`cosmic.agent.service`]) answers, and works on while this program is gone. The transcript is here: each message goes to the
--- database ([`cosmic.agent.sessions`]) once it is whole, with how far the service's log was read. When this program
--- starts again, it reads the log from there, so it has what the service did meanwhile. While the service cannot be
--- reached, it is asked again each second. A service that ended and forgot the conversation fails the answer.
---
--- TODO: answer with an API here too ([`cosmic.agent`]), once windows are files.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Sessions = require("cosmic.agent.sessions")
local type Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local TalkFiles = require("internal.cosmic.talk_files")
local Time = require("cosmic.time")

--- The conversations of a program, as [`Files.open`] gives them.
local class Set
  --- What is at a path, for [`Directory.serve`].
  at: function(path: string): Directory.File?
  --- Ends the tasks that read the logs.
  ends: function()

  --- Reads no log any more. The agents work on, and the next [`Files.open`] has what they did.
  function close(self)
    self.ends()
  end

  function __close(self)
    self:close()
  end
end

local record Files
  --- What [`Files.open`] takes.
  record Options
    --- Where the conversations are kept ([`Sessions.open`]).
    db: Sqlite.Handle
    --- The directory of a conversation that has no setting `dir`.
    cwd: string
    --- Returns the directory with the files of an agent service, such as `/n/claude` for `claude`.
    service: function(name: string): (string) | (nil, Failure)
  end

  type Set = Set
end

--- How long until a service that is not there is asked again.
local AGAIN <const> = Clock.seconds(1)

--- A text that the service was sent or is about to be, until its log has it.
local record Asked
  text: string
  answer: TalkFiles.Growing
  --- Whether `owed` counts it.
  mut counted: boolean
end

--- The service of `model`, and the model's name there; "" for none.
local function parts_of(model: string): string, string
  local service, rest = model:match("^([^/]+)/?(.*)$")
  return service or "", rest or ""
end

local function copy<V is Some>(of: {string: V}): mut {string: V}
  local out: mut {string: V} = {}
  for name, value in pairs(of) do
    out[name] = value
  end
  return out
end

--- The words of the answer to the last text in `messages`.
local function last_answer(messages: {Json.Value}): string
  local out: mut {string} = {}
  for _, message in ipairs(Sessions.messages(messages)) do
    for _, part in ipairs(message.parts) do
      if part.kind == "text" then
        if message.role == "user" then out = {} else out[#out + 1] = part.text end
      end
    end
  end
  return table.concat(out)
end

--- `text` as a block of code that is `kind`, between marks that it does not hold.
local function fenced(kind: string, text: string): string
  local marks = "```"
  while text:find(marks, 1, true) ~= nil do
    marks = marks .. "`"
  end
  return marks .. kind .. "\n" .. text .. (if text:sub(-1) == "\n" or text == "" then "" else "\n" end) .. marks
end

--- The transcript `messages` as Markdown: what the person said is quoted.
local function markdown(messages: {Json.Value}): string
  local out: mut {string} = {}
  for _, message in ipairs(Sessions.messages(messages)) do
    for _, part in ipairs(message.parts) do
      if part.kind == "text" and message.role == "user" then
        out[#out + 1] = "> " .. part.text:gsub("\n", "\n> ")
      elseif part.kind == "text" then
        out[#out + 1] = part.text
      elseif part.kind == "tool_use" then
        out[#out + 1] = fenced("call", (part.name or "") .. " " .. (part.input or ""))
      elseif part.kind == "tool_result" then
        out[#out + 1] = fenced(if part.is_error == true then "error" else "result" end, part.text)
      end
    end
  end
  return if #out == 0 then "" else table.concat(out, "\n\n") .. "\n" end
end

local class Talk
  id: string
  options: Files.Options
  settings: mut {string: string}
  --- What the database has of it; nil before the first text.
  mut kept?: Sessions.Served
  --- One task sends at a time.
  turn: Poll.Lock
  mut asked: mut {Asked}
  --- The answer to the last text, and that of the text that the service answers now.
  mut last?: TalkFiles.Growing
  mut current?: TalkFiles.Growing
  --- Whether a task reads the log, how much it has read, and what of that is no whole line yet.
  mut following: boolean
  mut at: integer
  mut rest: string
  --- What of the log is in no message of the database yet: the blocks of the agent's message, and the words after them.
  mut blocks: mut {Json.Value}
  mut words: mut {string}
  tasks: mut {Poll.Task: boolean}

  function spawn(self, does: function()): Poll.Task
    local mine: Poll.Task? = nil
    local task = Poll.spawn(function()
      local _ <close> = Defer.new(function()
        local ended = mine
        if ended ~= nil then self.tasks[ended] = nil end
      end)
      does()
    end)
    mine = task
    self.tasks[task] = true
    return task
  end

  function status(self): string
    local kept = self.kept
    if #self.asked > 0 or (kept ~= nil and kept.owed > 0) then return "works" end
    if self.last ~= nil and self.last!.why ~= nil then return "failed " .. self.last!.why! end
    if kept == nil then return "waits" end
    return if kept.why == nil then "done" else "failed " .. kept.why! end
  end

  --- Keeps `changed` in the database.
  function keep(self, changed: Sessions.Served): (true) | (nil, Failure)
    local done, why = Sessions.serve(self.options.db, changed)
    if done == nil then return nil, why end
    self.kept = changed
    return true
  end

  --- The directory of the conversation at its service.
  function there(self, kept: Sessions.Served): (string) | (nil, Failure)
    local directory, why = self.options.service(kept.service)
    if directory == nil then return nil, why end
    return directory .. "/" .. kept.talk
  end

  --- Begins the conversation at the service that the settings name.
  function begin(self): (Sessions.Served) | (nil, Failure)
    local model = self.settings["model"]
    if model == nil then
      return nil, Failure.new("nobody answers yet: write `model NAME` to ctl, such as `model claude/opus`")
    end
    local service, its_model = parts_of(model)
    local directory, unknown = self.options.service(service)
    if directory == nil then return nil, unknown end
    local ctl, unread = Fs.read(directory .. "/new/ctl")
    if ctl == nil then return nil, Failure.within(unread, "the agent service " .. service) end
    local talk = ctl:match("^id (%S+)")
    if talk == nil then
      return nil, Failure.new("the agent service " .. service .. " gave the new conversation no id")
    end
    local lines: mut {string} = {}
    for name, value in pairs(self.settings) do
      if name ~= "model" then lines[#lines + 1] = name .. " " .. value .. "\n" end
    end
    if its_model ~= "" then lines[#lines + 1] = "model " .. its_model .. "\n" end
    if #lines > 0 then
      local set, unset = Fs.write(directory .. "/" .. talk .. "/ctl", table.concat(lines))
      if set == nil then return nil, unset end
    end
    local made: Sessions.Served = { id = self.id, service = service, talk = talk, read = 0, owed = 0, why = nil, settings = copy(self.settings) }
    local db = self.options.db
    local started, why = db:transact(function(): (true) | (nil, Failure)
      local id, unmade = Sessions.start(db, self.settings["dir"] or self.options.cwd, model, Clock.now_ns() // Clock.seconds(1), self.id)
      if id == nil then return nil, unmade end
      return self:keep(made)
    end)
    if not started then return nil, why end
    return made
  end

  --- Sends a text to the service, and has a task follow its log.
  function send(self, asked: Asked): (true) | (nil, Failure)
    local kept = self.kept
    if kept == nil then
      local begun, why = self:begin()
      if begun == nil then return nil, why end
      kept = begun
    end
    local there, unknown = self:there(kept)
    if there == nil then return nil, unknown end
    -- Before the text goes: if this program ends now, the next one looks for the answer.
    local counted, uncounted = self:keep({ ...self.kept!, owed = self.kept!.owed + 1 })
    if counted == nil then return nil, uncounted end
    asked.counted = true
    local sent, unsent = Fs.write(there .. "/cons", asked.text)
    if sent == nil then
      local _, _ = self:keep({ ...self.kept!, owed = self.kept!.owed - 1, why = tostring(unsent) })
      return nil, unsent
    end
    self:follow()
    return true
  end

  --- Has the service answer `text`. When it returns, the service has the text, or the answer failed.
  function ask(self, text: string): TalkFiles.Growing
    local asked: Asked = { text = text, answer = TalkFiles.growing(), counted = false }
    self.last = asked.answer
    self.asked[#self.asked + 1] = asked
    local sending = self:spawn(function()
      if self.turn:acquire() == nil then return end
      local _ <close> = Defer.new(function() self.turn:release() end)
      -- Shielded: a text that is half sent when this program ends is neither the service's nor failed.
      local why: Failure? = nil
      Poll.shielded(function()
        local _, unsent = self:send(asked)
        why = unsent
      end)
      if why ~= nil then
        for i, one in ipairs(self.asked) do
          if one == asked then
            table.remove(self.asked, i)
            break
          end
        end
        asked.answer:finish(tostring(why))
      end
    end)
    local _, _ = sending:join()
    return asked.answer
  end

  --- Puts the words so far with the blocks of the agent's message.
  function settle(self)
    local words = table.concat(self.words)
    self.words = {}
    if words ~= "" then self.blocks[#self.blocks + 1] = { type = "text", text = words } end
  end

  --- Keeps the agent's message so far, then `message`, and `changed`, all or nothing.
  function commit(self, at: integer, changed: Sessions.Served, message?: Json.Value, output?: Sessions.Output): (true) | (nil, Failure)
    self:settle()
    local blocks = self.blocks
    local db, model = self.options.db, changed.settings["model"] or changed.service
    local kept, why = db:transact(function(): (true) | (nil, Failure)
      if #blocks > 0 then
        local added, unadded = Sessions.add(db, self.id, { role = "assistant", content = Json.array(blocks) }, model, at)
        if added == nil then return nil, unadded end
      end
      if message ~= nil then
        local added, unadded = Sessions.add(db, self.id, message, model, at)
        if added == nil then return nil, unadded end
      end
      if output ~= nil then
        local stored, unstored = Sessions.output(db, self.id, output)
        if stored == nil then return nil, unstored end
      end
      return Sessions.serve(db, changed)
    end)
    if not kept then return nil, why end
    self.blocks, self.kept = {}, changed
    return true
  end

  --- `messages`, then the agent's message so far.
  function with_blocks(self, messages: {Json.Value}): {Json.Value}
    local all: mut {Json.Value} = { table.unpack(messages) }
    local block: Json.Value = { role = "assistant", content = Json.array(self.blocks) }
    all[#all + 1] = block
    return all
  end

  --- The call `id` of the agent's messages, for what it gave.
  function called(self, id: string): Sessions.Part?
    local loaded, _ = Sessions.load(self.options.db, self.id)
    for _, message in ipairs(Sessions.messages(self:with_blocks(if loaded ~= nil then loaded.messages else {} end))) do
      for _, part in ipairs(message.parts) do
        if part.kind == "tool_use" and part.call == id then return part end
      end
    end
    return nil
  end

  --- Takes a line of the log. `read` is how much of the log ends with it.
  function take(self, text: string, read: integer): (true) | (nil, Failure)
    local line, garbled = Json.decode_object(text)
    if line == nil then return nil, garbled end
    local kind, words = Json.string_of(line["kind"]) or "", Json.string_of(line["text"]) or ""
    local said, _ = Time.parse_rfc3339(Json.string_of(line["at"]) or "")
    local at = said or Clock.now_ns()
    local id = Json.string_of(line["id"]) or ""
    local kept: Sessions.Served = { ...self.kept!, read = read }
    if kind == "ask" then
      local before = self.current
      if before ~= nil then before:finish() end
      local next_one = self.asked[1]
      if next_one ~= nil and next_one.text == words then
        table.remove(self.asked, 1)
        self.current = next_one.answer
        -- What an earlier run counted and could not send any more is over: the service answers in order.
        local owed = 1
        for _, one in ipairs(self.asked) do
          if one.counted then owed = owed + 1 end
        end
        kept = { ...kept, owed = owed }
      else
        -- An earlier run of this program sent it.
        self.current = TalkFiles.growing()
        if next_one == nil then self.last = self.current end
      end
      return self:commit(at, kept, { role = "user", content = words })
    elseif kind == "reply" then
      self.words[#self.words + 1] = words
      local current = self.current
      if current ~= nil then current:add(words) end
    elseif kind == "call" then
      self:settle()
      local input = line["input"]
      local block: Json.Value = { type = "tool_use", id = id, name = Json.string_of(line["name"]) or "",
        input = if input == nil then Json.null else input end }
      self.blocks[#self.blocks + 1] = block
    elseif kind == "result" then
      local is_error = line["is_error"] == true
      local call = self:called(id)
      return self:commit(at, kept, { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = id, content = words, is_error = is_error } }) },
        { tool = if call ~= nil then call.name or "" else "" end, input = if call ~= nil then call.input or "{}" else "{}" end, text = words, is_error = is_error,
          call = id })
    elseif kind == "end" then
      local why = Json.string_of(line["why"])
      local done, undone = self:commit(at, { ...kept, owed = math.max(kept.owed - 1, 0), why = why })
      if done == nil then return nil, undone end
      local current = self.current
      self.current = nil
      if current ~= nil then current:finish(why) end
    elseif kind ~= "" then
      self:settle()
      local block = copy(line)
      block["type"] = kind
      self.blocks[#self.blocks + 1] = block
    end
    return true
  end

  --- Reads the log until each text has its answer. Returns nil and why if that cannot come any more.
  function read_log(self): (true) | (nil, Failure)
    while self.kept!.owed > 0 do
      local there, _ = self:there(self.kept!)
      local fd, unopened, errno: integer?, string?, integer? = nil, nil, 0
      if there ~= nil then fd, unopened, errno = sys.open(there .. "/log", sys.O_RDONLY) end
      if fd ~= nil then
        local _ <close> = Defer.new(function() local _, _ = sys.close(fd) end)
        while self.kept!.owed > 0 do
          local more, unread, read_errno = sys.pread(fd, 65536, self.at)
          if more == nil then
            unopened, errno = unread, read_errno
            break
          end
          if more == "" then return nil, Failure.new("the log of the agent service ended") end
          self.at = self.at + #more
          local text = self.rest .. more
          local from = 1
          while true do
            local ends = text:find("\n", from, true)
            if ends == nil then break end
            local taken, untaken = self:take(text:sub(from, ends - 1), self.at - #text + ends)
            if taken == nil then return nil, untaken end
            from = ends + 1
          end
          self.rest = text:sub(from)
        end
      end
      if self.kept!.owed == 0 then return true end
      -- With an errno, the service answered: it does not have the conversation. Without, it is not there now.
      if errno == sys.EINTR then return nil, Failure.cancelled() end
      if errno ~= 0 then
        return nil, Failure.of_errno(errno!, unopened!, "the conversation at " .. self.kept!.service)
      end
      local slept, cancelled = Clock.sleep(AGAIN)
      if slept == nil then return nil, cancelled end
    end
    return true
  end

  --- Has a task read the log until each text has its answer.
  function follow(self)
    if self.following or self.kept!.owed == 0 then return end
    self.following = true
    self:spawn(function()
      local done, why = self:read_log()
      self.following = false
      if done ~= nil or why.kind == "cancelled" then return end
      local words = tostring(why)
      local _, _ = self:commit(Clock.now_ns(), { ...self.kept!, owed = 0, why = words })
      local current, asked = self.current, self.asked
      self.current, self.asked = nil, {}
      if current ~= nil then current:finish(words) end
      for _, one in ipairs(asked) do
        one.answer:finish(words)
      end
    end)
  end

  --- Has the answer to the last text from the database, where this run of the program did not send it.
  function recall(self)
    local kept = self.kept
    if self.last ~= nil or kept == nil then return end
    local last = TalkFiles.growing()
    local loaded, _ = Sessions.load(self.options.db, self.id)
    if loaded ~= nil then last:add(last_answer(loaded.messages)) end
    self.last = last
    if kept.owed == 0 then last:finish(kept.why) else self.current = last end
  end

  function stop(self): (true) | (nil, Failure)
    local kept = self.kept
    if kept == nil or kept.owed == 0 then return true end
    local there, why = self:there(kept)
    if there == nil then return nil, why end
    return Fs.write(there .. "/ctl", "stop\n")
  end

  function set(self, name: string, value: string): (true) | (nil, Failure)
    local kept = self.kept
    if kept ~= nil then
      local theirs = value
      if name == "model" then
        local service, its_model = parts_of(value)
        if service ~= kept.service then
          return nil, Failure.new(("%s answers this conversation: begin a new one for %s"):format(kept.service, value))
        end
        theirs = its_model
      end
      local there, unknown = self:there(kept)
      if there == nil then return nil, unknown end
      local told, untold = Fs.write(there .. "/ctl", name .. " " .. theirs .. "\n")
      if told == nil then return nil, untold end
    end
    if value == "" then self.settings[name] = nil else self.settings[name] = value end
    if self.kept ~= nil then return self:keep({ ...self.kept!, settings = copy(self.settings) }) end
    return true
  end

  function body(self): (string) | (nil, Failure)
    if self.kept == nil then return "" end
    local loaded, why = Sessions.load(self.options.db, self.id)
    if loaded == nil then return nil, why end
    self:settle()
    return markdown(self:with_blocks(loaded.messages))
  end
end

local FILES <const>: {string: TalkFiles.Opens<Talk>} = {
  ctl = function(one: Talk): Directory.Open
    return TalkFiles.ctl(one.id, one.settings, function(): (true) | (nil, Failure)
      return one:stop()
    end,
      function(name: string, value: string): (true) | (nil, Failure) return one:set(name, value) end)
  end,
  cons = function(one: Talk): Directory.Open
    one:recall()
    return TalkFiles.cons(one.last, function(text: string): TalkFiles.Growing
      return one:ask(text)
    end)
  end,
  body = function(one: Talk): (Directory.Open) | (nil, Failure)
    local text, why = one:body()
    if text == nil then return nil, why end
    return TalkFiles.still(text)
  end,
  status = function(one: Talk): Directory.Open return TalkFiles.still(one:status() .. "\n") end,
}

--- Returns the conversations of `options.db`, in a task of [`Poll.run`], and reads on where an agent still works.
function Files.open(options: Files.Options): (Files.Set) | (nil, Failure)
  local served, why = Sessions.served(options.db)
  if served == nil then return nil, why end
  local talks: mut {string: Talk} = {}
  local ids: mut {string} = {}
  local function add(id: string, kept?: Sessions.Served): Talk
    local read = if kept ~= nil then kept.read else 0 end
    local made: Talk = {
      id = id, options = options, settings = if kept ~= nil then copy(kept.settings) else {} end, kept = kept,
      turn = Poll.lock("a conversation is used outside a task"), asked = {}, last = nil, current = nil, following = false,
      at = read, rest = "", blocks = {}, words = {}, tasks = {},
    }
    talks[id] = made
    ids[#ids + 1] = id
    return made
  end
  for _, kept in ipairs(served) do
    local talk = add(kept.id, kept)
    if kept.owed > 0 then
      talk:recall()
      talk:follow()
    end
  end
  local spec: TalkFiles.Spec<Talk> = {
    ids = function(): {string} return ids end,
    find = function(id: string): Talk? return talks[id] end,
    begin = function(): (Talk) | (nil, Failure)
      local id, dry = TalkFiles.new_id()
      if id == nil then return nil, dry end
      return add(id)
    end,
    files = FILES,
    beside = { index = { read = function(): string
      local lines: mut {string} = {}
      for i, id in ipairs(ids) do
        local talk = talks[id]!
        lines[i] = ("%s %s %s %s\n"):format(id, talk.settings["model"] or "-", talk:status():match("^%l+")!, talk.settings["dir"] or options.cwd)
      end
      return table.concat(lines)
    end } },
  }
  return { at = TalkFiles.tree(spec), ends = function()
    for _, talk in pairs(talks) do
      for task in pairs(talk.tasks) do
        task:cancel()
      end
    end
  end }
end

return Files
