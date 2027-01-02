--- The subcommands of `cosmic agent` that run turns: `ask`, `chat` and `resume`.

local Agent = require("cosmic.agent")
local Inbox = require("cosmic.agent.inbox")
local Named = require("cmd.cosmic.agent_named")
local Attachment = require("cosmic.agent.attachment")
local Image = require("cosmic.image")
local Verb = require("cmd.cosmic.help.agent")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Resume = require("cmd.cosmic.agent_resume")
local Show = require("cosmic.agent.show")
local bare = require("internal.build.bare")
local AgentRun = require("cmd.cosmic.agent_run")
local AgentSession = require("cmd.cosmic.agent_session")
local type Run = AgentRun.Run

--- What a turn does: an agent's `prompt` or `resume`.
local type Go = function(Agent.Session): (true) | (nil, Failure)

--- What arrives during a turn ([`cosmic.agent.inbox`]).
local record Arrives
  --- Reads what has arrived.
  poll: function()
  --- Returns the texts that go to the model now.
  steering: function(): {string}
end

local record AgentTalk
end

--- Runs `go` with a session from `got` and returns its exit status.
-- The cache keeps a request's prefix for 5 minutes from when it is sent. A warm request goes out at 4.5 minutes while
-- the user is idle, for at most `--keep-warm` minutes (60 by default). Each warm request costs 0.05x of the
-- conversation's input price, whereas a miss rewrites it at 1.25x, so an hour of warm requests costs about half as
-- much as one miss.
local WARM_EVERY <const> = Clock.seconds(270)
local WARM_FOR <const> = 60

--- Returns how long `got` says to keep the cache warm while idle, in nanoseconds (0 for never), or nil and an error
--- if the value is not a whole number of minutes.
local function warm_for(got: Flags.Parsed): integer?, string
  local given = got.values["--keep-warm"]
  if given == nil then return Clock.minutes(WARM_FOR), "" end
  if not given:match("^%d+$") then
    return nil, "--keep-warm takes whole minutes, such as 60, or 0 for never: " .. given
  end
  return Clock.minutes(assert(math.tointeger(tonumber(given)))), ""
end

--- Shows `prompt` and reads the next line from `r`, keeping `s`'s cache warm for at most `keep` nanoseconds while
--- waiting. Returns nil at the end of input.
local function next_line(r: Run, s: Agent.Session, prompt: string, keep: integer): string?
  local waits = r.io.wait
  local sent = s.sent_ns
  if waits == nil or sent == nil or keep <= 0 then return r.io.read_line(prompt) end
  local clock = r.io.now or Clock.now_ns
  local idle = clock()
  -- When the next warm request is due, on `clock`: the last request was
  -- sent `Clock.now_ns() - sent` ago.
  local due = idle + WARM_EVERY - (Clock.now_ns() - sent)
  local shown = r.io.tty()
  if shown then local _, _ = bare.out(prompt) end
  while true do
    local now = clock()
    if now - idle >= keep then break end
    if due > now then
      if waits(math.min(due, idle + keep) - now) then break end
    else
      local ok, why = s:warm()
      if not ok then
        r.complain("chat: keeping the cache warm: " .. tostring(why))
        -- The complaint took the prompt's line.
        if shown then local _, _ = bare.out(prompt) end
        break
      end
      due = clock() + WARM_EVERY
    end
  end
  return r.io.read_line("")
end

--- Prints `event` as a line of JSON.
local function emit(r: Run, event: Json.Value)
  local text, why = Json.encode(event)
  AgentRun.say(r.io, text or assert(Json.encode({ type = "error", error = tostring(why) })))
end

--- Emits a turn's end event, omitting "error" when `trouble` is nil.
local function emit_end(r: Run, trouble?: Failure)
  if trouble == nil then
    emit(r, { type = "end", ok = true })
  else
    emit(r, { type = "end", ok = false, error = tostring(trouble) })
  end
end

--- Runs `go` on `s` with `on` receiving its events while signals are held; Ctrl-C stops the turn. `arrives` gives what
--- the user sends during the turn. Restores `s`'s `on`, `steering` and `stopping` afterward.
local function turn(r: Run, s: Agent.Session, on: function(event: Agent.Event), go: Go, arrives?: Arrives): (true) | (nil, Failure)
  local held_signals = r.io.hold()
  local was_on, was_steering, was_stopping = s.on, s.steering, s.stopping
  s.on = on
  s.steering = if arrives ~= nil then arrives.steering else nil end
  s.stopping = function(): boolean
    -- Nothing else reads while a request or a tool runs, and a tool may wait for an answer.
    if arrives ~= nil then arrives.poll() end
    return held_signals.caught() ~= 0
  end
  local ok, why = go(s)
  s.on, s.steering, s.stopping = was_on, was_steering, was_stopping
  local lost = s.on_failed
  if lost ~= nil then
    r.io.err("cosmic: agent: an event could not be shown: " .. lost)
    s.on_failed = nil
  end
  -- Any signal other than Ctrl-C ends the run on release, so close the worker and MCP servers first.
  local caught = held_signals.caught()
  if caught ~= 0 and caught ~= 2 then s:close() end
  held_signals.release()
  if not ok then return nil, why end
  return true
end

--- Resumes the unfinished turn of `s`.
local function resuming(s: Agent.Session): (true) | (nil, Failure)
  return s:resume()
end

--- Formats a run call's `code` as `cosmic fix` formats a Teal file for display, or returns nil if the formatter
--- refuses it. Loads the fix module on the first call so turns with no run call never load it.
local function laid_out(code: string): string?
  local laid = require("internal.build.fix").format_text(code, "run.tl").text
  if laid == nil then return nil end
  return (laid:gsub("\n+$", ""))
end

local function prompting(text: string, attachments?: {Attachment.Item}): Go
  return function(s: Agent.Session): (true) | (nil, Failure)
    return s:prompt(text, attachments)
  end
end

--- Loads every value given for `flag`, using `open` for files and `parse` for standard input (`-`). Standard input
--- may be read at most once and not when already used (`taken` or by the prompt). Returns the list, whether standard
--- input is now taken, and no error code; or nil, whether standard input is taken, and the refusal exit code.
local function load_inputs<T is Some>(r: Run, got: Flags.Parsed, flag: string, wants: boolean, taken: boolean,
                                      parse: function(string): (T) | (nil, Failure),
                                      open: function(string): (T) | (nil, Failure),
                                      noun: string): {T}?, boolean, integer
  local found: mut {T} = {}
  for _, path in ipairs(got.all[flag] or {}) do
    local item: T? = nil
    local why: Failure? = nil
    if path == "-" then
      -- Standard input can be read only once, and the prompt gets it first.
      if wants or taken then
        r.complain("ask: " .. flag .. " -: standard input is already used by the prompt or another file; name a file")
        return nil, taken, bare.refused
      end
      if r.io.tty() then
        r.complain("ask: " .. flag .. " -: standard input is a terminal: pipe " .. noun .. " in, or name a file")
        return nil, taken, bare.refused
      end
      taken = true
      local bytes, bytes_why = r.io.read_all()
      if bytes == nil then
        r.complain("ask: " .. flag .. " -: " .. bytes_why)
        return nil, taken, bare.undone
      end
      item, why = parse(bytes)
      if why ~= nil then why = Failure.about(why, "standard input") end
    else
      item, why = open(path)
    end
    if item == nil then
      r.complain("ask: " .. flag .. " " .. tostring(why))
      return nil, taken, bare.undone
    end
    found[#found + 1] = item
  end
  return found, taken, 0
end

function AgentTalk.ask(r: Run, got: Flags.Parsed): integer
  local json = got.set["--json"] == true
  local events = if json then Show.json(AgentRun.liner(r.io)) else Show.text(AgentRun.liner(r.io), r.io.err, laid_out) end
  local function last(s: Agent.Session, go: Go): integer
    local ok, trouble = turn(r, s, events, go)
    if s.paused then return AgentRun.AGAIN end
    if json then emit_end(r, trouble) end
    if not ok then
      -- A spent turn is over: resuming finds nothing to finish, so continue with a new prompt.
      local next_step = if s.spent then
        "; continue with `cosmic agent ask --session " .. (s.id or "") .. " 'go on'` and a larger --budget" else
        "" end
      r.complain("ask: " .. tostring(trouble) .. next_step)
      return if s.spent or s.stopped then bare.failed else bare.undone end
    end
    return bare.ok
  end
  -- The prompt is in the session.
  if r.again_id ~= nil then
    return AgentSession.with_session(r, "ask", got, function(s: Agent.Session): integer
      return last(s, resuming)
    end)
  end
  -- A word `-` stands for all of standard input, read once.
  local wants = #got.words == 0
  for _, word in ipairs(got.words) do
    if word == "-" then wants = true end
  end
  local input = ""
  if wants then
    -- A terminal would wait for an end of input it was never told to give.
    if r.io.tty() then
      r.complain("ask: standard input is a terminal: give the prompt as words, or pipe it in")
      return bare.undone
    end
    local read, read_why = r.io.read_all()
    if read == nil then
      r.complain("ask: " .. read_why)
      return bare.undone
    end
    input = read
    if input:match("^%s*$") then
      r.complain("ask: standard input is empty")
      return bare.undone
    end
  end
  local words: mut {string} = {}
  for _, word in ipairs(got.words) do
    words[#words + 1] = if word == "-" then input else word end
  end
  local text = if #got.words == 0 then input else table.concat(words, " ") end
  if text:match("^%s*$") then
    r.complain("ask: give a prompt, as words or on standard input; " .. Flags.usage(Verb, "cosmic agent", { "ask" }))
    return bare.refused
  end
  -- Read images and audio clips before starting a session so a bad file leaves no session.
  local images, taken, refusal = load_inputs(r, got, "--image", wants, false, function(data: string): (Attachment.Item) | (nil, Failure)
    return Attachment.new(data, "image")
  end, function(path: string): (Attachment.Item) | (nil, Failure)
    return Attachment.from_file(path, "image")
  end, "an image")
  if images == nil then return refusal end
  local clips, _, clips_refusal = load_inputs(r, got, "--audio", wants, taken, function(data: string): (Attachment.Item) | (nil, Failure)
    return Attachment.new(data, "audio")
  end, function(path: string): (Attachment.Item) | (nil, Failure)
    return Attachment.from_file(path, "audio")
  end, "a clip")
  if clips == nil then return clips_refusal end
  local attachments: mut {Attachment.Item} = {}
  for _, flag in ipairs({ "--image", "--audio" }) do
    local list = if flag == "--image" then images else clips end
    local fits, fit_why = Attachment.check(list)
    if not fits then
      r.complain("ask: " .. flag .. ": " .. tostring(fit_why))
      return bare.undone
    end
    for _, item in ipairs(list) do
      attachments[#attachments + 1] = item
    end
  end
  return AgentSession.with_session(r, "ask", got, function(s: Agent.Session): integer
    if json then emit(r, { type = "session", id = s.id or "" }) end
    -- Finish any turn left unfinished by the last run first, rather than leaving it for a later start that would not
    -- know the prompt.
    if s:unfinished() then
      local pausing = s.pausing
      s.pausing = nil
      local ok, trouble = turn(r, s, events, resuming)
      s.pausing = pausing
      if json then emit_end(r, trouble) end
      if not ok then
        r.complain("ask: the unfinished turn: " .. tostring(trouble))
        if s.stopped then return bare.failed end
      end
    end
    return last(s, prompting(text, attachments))
  end, false, attachments)
end

--- Returns whether a file exists at `path`.
local function exists(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists
end

--- Returns whether `line` names an existing picture or one that [`pictures_in`] will report as unreadable.
local function takes_picture(line: string): boolean
  for _, path in ipairs(Named.pictures(line)) do
    if exists(path) or path:sub(1, 1) == "/" then return true end
  end
  return false
end

--- Returns the existing pictures named in a chat `line` and reports each on standard error. A name with no matching
--- file is treated as a prompt word, except for an absolute path (as written when a file is dropped on a terminal),
--- whose read error is reported too. A damaged image is skipped because the provider would refuse it on every later
--- prompt.
local function pictures_in(r: Run, line: string): {Attachment.Item}
  local items: mut {Attachment.Item} = {}
  for _, path in ipairs(Named.pictures(line)) do
    if not exists(path) and path:sub(1, 1) ~= "/" then continue end
    local item, why = Attachment.from_file(path, "image")
    if item ~= nil then
      local pixels, damage = Image.decode(item.data)
      if pixels == nil then item, why = nil, Failure.about(damage, path) end
    end
    if item == nil then
      r.complain("chat: sending prompt without picture: " .. tostring(why))
    else
      r.io.err("cosmic: agent: attached picture " .. bare.escape(path))
      items[#items + 1] = item
    end
  end
  return items
end

--- Handles `line` when it is `/auto`, `/auto on` or `/auto off`, and returns whether it matched. For `/auto` with
--- other words, tells the user and never sends it to the model.
local function switches_auto(r: Run, got: Flags.Parsed, line: string): boolean
  local rest = line:match("^/auto$") or line:match("^/auto%s+(.*)$")
  if rest == nil then return false end
  local word = if rest == "/auto" then "" else String.trim(rest) end
  if not AgentRun.answers(r, got) then
    r.io.err("cosmic: agent: auto mode judges the hosts that the sandbox refuses, and this chat has none to judge")
    return true
  end
  if word ~= "on" and word ~= "off" and word ~= "" then
    r.io.err("cosmic: agent: /auto takes on, off, or no argument to toggle it")
    return true
  end
  local on = if word == "on" then true elseif word == "off" then false else not AgentRun.auto_on(r, got) end
  r.auto = on
  local tell = r.tell_auto
  if tell ~= nil then tell(on) end
  local unasked = "pushes, pull requests and MCP calls run without asking"
  r.io.err("cosmic: agent: auto mode is " .. (if on then "on: a small model judges each new host, path to read, push, pull request and MCP call"
    elseif AgentRun.asks(r, got) then "off: you are asked about each new host and path, and " .. unasked
    else "off: each new host stays closed, and " .. unasked end))
  return true
end

--- Switches `s` to model `name` for its next turn. Returns "" or the reason it cannot.
local function changes_model(r: Run, got: Flags.Parsed, s: Agent.Session, name: string): string
  local on, stop = AgentSession.backend(r, AgentSession.naming_model(r, got, name))
  if on == nil then return stop.why end
  local budget = s.budget
  if budget ~= nil and budget.cost ~= nil and not on.provider.reports_cost and Agent.cost(on.model, {}) == nil then
    return "pricing is unknown for " .. on.model .. ", so --budget cost cannot be tracked"
  end
  local ends = s.provider.close
  if ends ~= nil then ends() end
  s.model, s.provider, s.sign, s.base_url = on.model, on.provider, on.sign, on.base_url
  s.effort = got.values["--effort"] or Agent.effort(on.model)
  -- The cache that is kept warm is the other model's.
  s.sent_ns = nil
  return ""
end

--- Handles `line` when it is `/model` or `/model NAME`, and returns whether it matched.
local function switches_model(r: Run, got: Flags.Parsed, s: Agent.Session, line: string): boolean
  local name = if line:match("^/model%s*$") ~= nil then "" else line:match("^/model%s+(.*)$") end
  if name == nil then return false end
  name = String.trim(name)
  if name == "" then
    r.io.err("cosmic: agent: " .. s.model .. " answers, by " .. s.provider.name ..
        " (/model NAME switches models; cosmic agent model lists them)")
    return true
  end
  local why = changes_model(r, got, s, name)
  r.io.err("cosmic: agent: " .. (if why ~= "" then "/model: " .. why else "this chat now uses " .. s.model .. ", by " .. s.provider.name end))
  return true
end

function AgentTalk.chat(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("chat: takes no words; type the prompts; " .. Flags.usage(Verb, "cosmic agent", { "chat" }))
    return bare.refused
  end
  local keep, keep_why = warm_for(got)
  if keep == nil then
    r.complain("chat: " .. keep_why)
    return bare.refused
  end
  local events = Show.text(AgentRun.liner(r.io), r.io.err, laid_out)
  return AgentSession.with_session(r, "chat", got, function(s: Agent.Session): integer
    if r.io.env(Resume.TELLS) ~= nil then
      Resume.tell(assert(s.id))
    elseif Resume.wanted(r.io.env, r.chats and r.from == nil) then
      Resume.keep(got, r.io.env, AgentRun.cwd(r), assert(s.id), r.complain)
      -- What the tools start is no part of how this chat begins again.
      local _, _ = sys.unsetenv(Resume.LABEL)
    end
    local inbox: Inbox.Queue<string> = Inbox.new()
    -- Reads what the user types while the model works.
    local function poll()
      if not r.io.tty() then return end
      while true do
        local line = r.io.typed()
        if line == nil then return end
        local asker = r.asker
        if asker == nil or not asker:answer(line) then
          if switches_auto(r, got, line) then continue end
          local waits = line:match("^/later (.*)$")
          local text = waits or line
          if text:match("^/clear%s*$") ~= nil then
            inbox:add(text, "clear")
          elseif text == "/exit" or text:match("^/model%f[^%w]") ~= nil then
            inbox:add(text, "setting")
          elseif waits ~= nil then
            inbox:add(text, "later")
          elseif takes_picture(line) then
            -- Only text lines can steer.
            r.io.err("cosmic: agent: a line with a picture waits for the turn to end")
            inbox:add(line, "later")
          elseif not line:match("^%s*$") then
            inbox:add(line, "steer")
          end
        end
      end
    end
    local arrives: Arrives = { poll = poll, steering = function(): {string}
      poll()
      return inbox:steering()
    end }
    -- Returns whether a path was opened for the next start of the session.
    local function opened(): boolean
      local pausing = s.pausing
      return pausing ~= nil and pausing()
    end
    -- Leaves the turn so the session can restart with the granted path.
    local function leave(): integer
      poll()
      while true do
        local line = inbox:next()
        if line == nil then return AgentRun.AGAIN end
        if line == "/exit" then return bare.ok end
        r.io.err("cosmic: agent: not sent, type it again: " .. line)
      end
    end
    if s:unfinished() then
      local ok, trouble = turn(r, s, events, resuming, arrives)
      if s.paused then return leave() end
      if not ok then r.complain("chat: the unfinished turn: " .. tostring(trouble)) end
      if opened() then return leave() end
    end
    while true do
      local line: string? = inbox:next()
      if line == nil then
        line = next_line(r, s, "> ", keep)
        local asker = r.asker
        -- What a snippet left running may prompt between turns. A line typed earlier is not an answer to it.
        if asker ~= nil and line ~= nil and asker:answer(line) then continue end
      end
      if line == nil or line == "/exit" then return bare.ok end
      if switches_auto(r, got, line) or switches_model(r, got, s, line) then continue end
      if line:match("^/clear%s*$") ~= nil then
        local anew, why = s:clear()
        if anew == nil then
          r.complain("chat: /clear: " .. tostring(why))
        else
          r.io.err("cosmic: agent: the agent begins anew; what was said stays in session " .. tostring(s.id))
        end
        continue
      end
      if not line:match("^%s*$") then
        local pictures = pictures_in(r, line)
        local ok, trouble = turn(r, s, events, prompting(line, pictures), arrives)
        if s.paused then return leave() end
        if not ok then
          r.complain("chat: " .. tostring(trouble) .. (if #pictures == 0 or tostring(trouble):find("HTTP 40[04]") == nil then "" else
            "; if the model does not support pictures, start a new chat because this one resends the picture with every prompt" end))
        end
        if opened() then return leave() end
      end
    end
  end)
end

function AgentTalk.resume(r: Run, got: Flags.Parsed): integer
  if #got.words > 0 then
    r.complain("resume: takes no words; " .. Flags.usage(Verb, "cosmic agent", { "resume" }))
    return bare.refused
  end
  return AgentSession.with_session(r, "resume", got, function(s: Agent.Session): integer
    if not s:unfinished() then
      r.complain("resume: session " .. tostring(s.id) .. " has no unfinished turn")
      return bare.ok
    end
    local ok, trouble = turn(r, s, Show.text(AgentRun.liner(r.io), r.io.err, laid_out), resuming)
    if s.paused then return AgentRun.AGAIN end
    if not ok then
      r.complain("resume: " .. tostring(trouble))
      return if s.spent or s.stopped then bare.failed else bare.undone end
    end
    return bare.ok
  end, true)
end

return AgentTalk
