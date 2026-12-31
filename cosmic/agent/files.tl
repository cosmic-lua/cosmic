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
---     ID/ctl       `id ID`, then the settings, one `NAME VALUE` on each line. Takes such lines, and the commands
---                  `stop`, `clear`, `allow CALL` and `deny CALL WORDS`
---     ID/cons      takes a text for the agent, and gives its answer. The service's `cons` is the same.
---     ID/body      the transcript, as Markdown
---     ID/status    `waits` for a first text, `works`, `asks ID NAME INPUT` where that call waits for `allow` or `deny`,
---                  `done`, `stopped`, or `failed` with the reason
---
--- The setting `model` says who answers. `claude/opus` is the model `opus` of the service `claude`, and `echo` is the
--- service `echo`. It is set before the first text. Another model of the same service can take its place later.
---
--- An agent service ([`cosmic.agent.service`]) answers, and works on while this program is gone. The transcript is here:
--- each message goes to the database ([`cosmic.agent.sessions`]) once it is whole, with how far the service's log was
--- read. When this program starts again, it reads the log from there, so it has what the service did meanwhile. While the
--- service cannot be reached, it is asked again each second. A service that has the conversation no more fails the answer.
---
--- TODO: answer with an API here too ([`cosmic.agent`]), once windows are files.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local type Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Sessions = require("cosmic.agent.sessions")
local Service = require("cosmic.service")
local type Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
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

--- The lines of `ctl` that are no settings.
local COMMANDS <const>: {string: boolean} = { stop = true, clear = true, allow = true, deny = true }

--- Why an answer ended that `stop` ended, as the log of a service has it.
local STOPPED <const> = "stopped"

--- A text that the service was sent or is about to be, until its log has it.
local record Asked
  text: string
  answer: Service.Log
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
  mut last?: Service.Log
  mut current?: Service.Log
  --- Whether a task reads the log, how much it has read, and what of that is no whole line yet.
  mut following: boolean
  mut at: integer
  mut rest: string
  --- What of the log is in no message of the database yet: the blocks of the agent's message, and the words after them.
  mut blocks: mut {Json.Value}
  mut words: mut {string}
  --- The call that waits for `allow` or `deny`: its id, name and input.
  mut question?: string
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
    local kept, question = self.kept, self.question
    if question ~= nil then return "asks " .. question end
    if #self.asked > 0 or self.current ~= nil or (kept ~= nil and kept.owed > 0) then
      return "works"
    end
    -- The last text can have failed on its way to the service.
    local why = if self.last ~= nil and self.last!.why ~= nil then tostring(self.last!.why!) elseif kept ~= nil then kept.why else nil end
    if why ~= nil then return if why == STOPPED then why else "failed " .. why end end
    return if kept == nil then "waits" else "done" end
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
  function ask(self, text: string): Service.Log
    local asked: Asked = { text = text, answer = Service.log(), counted = false }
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
        asked.answer:finish(Failure.new(tostring(why)))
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
    local blocks: mut {Json.Value} = { table.unpack(self.blocks) }
    local words = table.concat(self.words)
    if words ~= "" then blocks[#blocks + 1] = { type = "text", text = words } end
    local block: Json.Value = { role = "assistant", content = Json.array(blocks) }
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

  --- The number of texts in `asked` that `owed` counts.
  function counted(self): integer
    local count = 0
    for _, one in ipairs(self.asked) do
      if one.counted then count = count + 1 end
    end
    return count
  end

  --- Ends the first `count` texts of `asked`, which the service dropped.
  function drop(self, count: integer)
    for _ = 1, count do
      local one = table.remove(self.asked, 1)
      if one ~= nil then one.answer:finish() end
    end
  end

  --- Whether the call `id` waits for `allow` or `deny`.
  function asks(self, id: string): boolean
    local question = self.question
    return question ~= nil and question:sub(1, #id + 1) == id .. " "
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
      self.current = nil
      for i, one in ipairs(self.asked) do
        if one.counted and one.text == words then
          -- The service answers in order. So it dropped the texts before this one, and those of an earlier run are over.
          self:drop(i - 1)
          table.remove(self.asked, 1)
          self.current = one.answer
          kept = { ...kept, owed = self:counted() + 1 }
          break
        end
      end
      if self.current == nil then
        -- An earlier run of this program sent it, or another program.
        self.current = Service.log()
        if #self.asked == 0 then self.last = self.current end
        kept = { ...kept, owed = math.max(kept.owed, 1) }
      end
      return self:commit(at, kept, { role = "user", content = words })
    elseif kind == "reply" then
      self.words[#self.words + 1] = words
      local current = self.current
      if current ~= nil then local _, _ = current:append(words) end
    elseif kind == "call" then
      self:settle()
      local input = line["input"]
      local block: Json.Value = { type = "tool_use", id = id, name = Json.string_of(line["name"]) or "",
        input = if input == nil then Json.null else input end }
      self.blocks[#self.blocks + 1] = block
    elseif kind == "question" then
      local input = line["input"]
      self.question = id .. " " .. (Json.string_of(line["name"]) or "") .. " " .. assert(Json.encode(if input == nil then Json.null else input end))
    elseif kind == "result" then
      if self:asks(id) then self.question = nil end
      local is_error = line["is_error"] == true
      local call = self:called(id)
      return self:commit(at, kept, { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = id, content = words, is_error = is_error } }) },
        { tool = if call ~= nil then call.name or "" else "" end, input = if call ~= nil then call.input or "{}" else "{}" end, text = words, is_error = is_error,
          call = id })
    elseif kind == "end" then
      local why = Json.string_of(line["why"])
      self.question = nil
      local done, undone = self:commit(at, { ...kept, owed = math.max(kept.owed - 1, 0), why = why })
      if done == nil then return nil, undone end
      local current = self.current
      self.current = nil
      -- What was stopped has an end like any other.
      if current ~= nil then
        current:finish(if why ~= nil and why ~= STOPPED then Failure.new(why) else nil end)
      end
    elseif kind ~= "" then
      self:settle()
      local block = copy(line)
      block["type"] = kind
      self.blocks[#self.blocks + 1] = block
    end
    return true
  end

  --- Reads the log until the service is gone and no text waits for its answer. Returns nil and why if an answer cannot
  --- come any more.
  function read_log(self): (true) | (nil, Failure)
    while true do
      local there, _ = self:there(self.kept!)
      local fd, unopened, errno: integer?, string?, integer? = nil, nil, 0
      if there ~= nil then fd, unopened, errno = sys.open(there .. "/log", sys.O_RDONLY) end
      if fd ~= nil then
        local _ <close> = Defer.new(function() local _, _ = sys.close(fd) end)
        while true do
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
        -- In words alone: with its errno, a reader of cons would lose what it is about.
        return nil, Failure.new(("the conversation at %s: %s"):format(self.kept!.service, unopened!))
      end
      local slept, cancelled = Clock.sleep(AGAIN)
      if slept == nil then return nil, cancelled end
    end
  end

  --- Has a task read the log.
  function follow(self)
    if self.following then return end
    self.following = true
    self:spawn(function()
      local done, why = self:read_log()
      self.following = false
      if done ~= nil or why.kind == "cancelled" then return end
      self.question = nil
      if self.kept!.owed == 0 then return end
      local _, _ = self:commit(Clock.now_ns(), { ...self.kept!, owed = 0, why = tostring(why) })
      local current, asked = self.current, self.asked
      self.current, self.asked = nil, {}
      if current ~= nil then current:finish(why) end
      for _, one in ipairs(asked) do
        one.answer:finish(why)
      end
    end)
  end

  --- Has the answer to the last text from the database, where this run of the program did not send it.
  function recall(self)
    local kept = self.kept
    if self.last ~= nil or kept == nil then return end
    local last = Service.log()
    local loaded, _ = Sessions.load(self.options.db, self.id)
    if loaded ~= nil then local _, _ = last:append(last_answer(loaded.messages)) end
    self.last = last
    if kept.owed > 0 then
      self.current = last
    else
      last:finish(if kept.why ~= nil and kept.why ~= STOPPED then Failure.new(kept.why!) else nil end)
    end
  end

  --- Has the service do the command `line`. `stop` and `clear` drop the texts that wait there.
  function command(self, name: string, line: string): (true) | (nil, Failure)
    local turn, cancelled = self.turn:acquire()
    if turn == nil then return nil, cancelled end
    local _ <close> = Defer.new(function() self.turn:release() end)
    local kept = self.kept
    if kept == nil then
      if name == "stop" or name == "clear" then return true end
      return nil, Failure.new(name .. ": no call waits")
    end
    local there, why = self:there(kept)
    if there == nil then return nil, why end
    local done, undone = Fs.write(there .. "/ctl", line .. "\n")
    if done == nil then return nil, undone end
    if name == "stop" or name == "clear" then
      self:drop(self:counted())
      return self:keep({ ...self.kept!, owed = if self.current ~= nil then 1 else 0 end })
    end
    self.question = nil
    return true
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
    return markdown(self:with_blocks(loaded.messages))
  end
end

--- The files of `one`.
local function files_of(one: Talk): {string: Service.At}
  local function shows(open: function(): (string) | (nil, Failure)): Service.At
    return Service.file({ read = open })
  end
  return {
    ctl = Service.control(function(): string
      local lines: mut {string} = {}
      for name, value in pairs(one.settings) do
        lines[#lines + 1] = name .. " " .. value .. "\n"
      end
      table.sort(lines)
      return "id " .. one.id .. "\n" .. table.concat(lines)
    end,
      function(name: string, value: string): (true) | (nil, Failure)
        if name == "id" and value == one.id then return true end
        if COMMANDS[name] == true then return one:command(name, name .. " " .. value) end
        return one:set(name, value)
      end),
    cons = Service.exchange(function(text: string): Service.Log return one:ask(text) end, function(): Service.Log?
      one:recall()
      return one.last
    end),
    body = shows(function(): (string) | (nil, Failure) return one:body() end),
    status = shows(function(): string return one:status() .. "\n" end),
  }
end

--- Returns 8 letters and digits: a letter first, and at least one digit, so that it is not a word.
local function new_id(): (string) | (nil, Failure)
  while true do
    local bytes, dry = Rand.entropy(8)
    if bytes == nil then return nil, dry end
    local id = bytes:gsub(".", function(one: string): string
      local n = one:byte()! % 36 + 1
      return ("abcdefghijklmnopqrstuvwxyz0123456789"):sub(n, n)
    end)
    if id:find("^%l.*%d") ~= nil then return id end
  end
end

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
      at = read, rest = "", blocks = {}, words = {}, question = nil, tasks = {},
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
  --- The file `name` of a conversation that begins when the file is opened.
  local function fresh(name: string): Service.At
    return Service.file({ open = function(how: Directory.How): (Directory.Open) | (nil, Failure)
      local id, dry = new_id()
      if id == nil then return nil, dry end
      local file = assert(files_of(add(id))[name]!(""))
      return assert(file.open)(how)
    end })
  end
  local function index(): string
    local lines: mut {string} = {}
    for i, id in ipairs(ids) do
      local talk = talks[id]!
      lines[i] = ("%s %s %s %s\n"):format(id, talk.settings["model"] or "-", talk:status():match("^%l+")!, talk.settings["dir"] or options.cwd)
    end
    return table.concat(lines)
  end
  local at = Service.folder({
    index = Service.file({ read = index }),
    new = Service.folder({ ctl = fresh("ctl"), cons = fresh("cons") }),
  }, {
    names = function(): {string} return ids end,
    find = function(id: string): Service.At?
      local talk = talks[id]
      return if talk ~= nil then Service.folder(files_of(talk)) else nil end
    end,
  })
  return { at = at, ends = function()
    for _, talk in pairs(talks) do
      for task in pairs(talk.tasks) do
        task:cancel()
      end
    end
  end }
end

return Files
