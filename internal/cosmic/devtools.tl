--- The pipe to Chromium that [`cosmic.browser`] drives it by: the DevTools protocol, which is JSON-RPC with events, each
--- message ended by a NUL.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local type Stream = require("cosmic.stream")

--- An object of JSON.
local type Object = {string: Json.Value}

--- The object in `object` that has the name `name`, empty where there is none.
local function part(object: Object, name: string): Object
  return Json.object_of(object[name]) or {}
end

--- The text there, "" where there is none.
local function text(object: Object, name: string): string
  return Json.string_of(object[name]) or ""
end

--- A command of the DevTools protocol.
local record Command
  name: string
  with: Object
end

--- A command that waits for its reply.
local record Call
  mut result?: Object
  mut trouble?: Failure
end

--- What became of a page whose process crashed.
local enum Crash
  "crashed"
  "loading"
end

--- The pipe to Chromium. One task writes its commands, so that a cancel or a kill of the task that asks cuts none in two,
--- and one hears its replies and events.
local class Link
  child: Child.Handle
  --- The commands to write, and what tells of one.
  mut going: mut {string}
  more: Poll.Notifier
  mut writing?: Poll.Task
  --- Told of each thing that comes, for what waits to look again.
  news: Poll.Notifier
  --- Where Chromium keeps its files.
  folder: string
  calls: mut {integer: Call}
  mut last: integer
  --- Why there is no more to hear, once there is not.
  mut ended: Failure?
  --- The sessions whose process crashed, and "loading" for one that loads its page again. Chromium answers other
  --- commands there only once it has.
  crashed: mut {string: Crash}
  --- Takes an event: the session it is of, its name and what it says. It may not wait.
  mut heard: function(session: string, event: string, says: Object)

  --- Why `session` gets no more replies, or nil while it does.
  function lost(self, session: string): Failure?
    if self.ended == nil and self.crashed[session] == "crashed" then
      return Failure.new("browser: the page crashed")
    end
    return self.ended
  end

  --- Sends a command, and gives what its reply will come to.
  function post(self, session: string, command: string, with: Object): (Call) | (nil, Failure)
    local id = self.last + 1
    self.last = id
    local message: mut {string: Json.Value} = { id = id, method = command, params = with }
    if session ~= "" then message["sessionId"] = session end
    local line, unfit = Json.encode(message)
    if line == nil then return nil, unfit end
    local lost = self:lost(session)
    if lost ~= nil then return nil, lost end
    local call: Call = {}
    self.calls[id] = call
    self.going[#self.going + 1] = line .. "\0"
    self.more:notify_all()
    return call
  end

  --- Writes what [`post`] leaves, until the pipe is closed.
  function write(self, input: Stream.Writer)
    while true do
      local some = table.concat(self.going)
      self.going = {}
      if some == "" then
        if self.more:wait() == nil then return end
      elseif input:write(some) == nil then
        return
      end
    end
  end

  --- Waits until `ready` gives something, or says that `what` did not come before `deadline`, or that `session` is lost.
  function await<T is Some>(self, session: string, deadline: integer, what: string, ready: function(): T?): (T) | (nil, Failure)
    while true do
      local it = ready()
      if it ~= nil then return it end
      local lost = self:lost(session)
      if lost ~= nil then return nil, lost end
      local left = deadline - Clock.monotonic_ns()
      if left <= 0 then return nil, Failure.timeout("browser: " .. what .. " took too long") end
      local told, why = self.news:wait(left)
      if told == nil and why.kind ~= "timeout" then return nil, why end
    end
  end

  --- Sends a command and waits for its reply.
  function ask(self, session: string, command: string, with: Object, deadline: integer): (Object) | (nil, Failure)
    local call, why = self:post(session, command, with)
    if call == nil then return nil, why end
    local done, late = self:await(session, deadline, command, function(): Call?
      return if call.result ~= nil or call.trouble ~= nil then call else nil end
    end)
    if done == nil then return nil, late end
    local result, trouble = done.result, done.trouble
    if trouble ~= nil then return nil, Failure.within(trouble, "browser: " .. command) end
    if result == nil then return nil, Failure.new("browser: " .. command .. ": no reply") end
    return result
  end

  --- Asks as [`ask`] does, for a command that loads the page of `session`, which Chromium takes after a crash too. The
  --- page is back once Chromium has begun to load it, also where that load then fails.
  function load(self, session: string, command: string, with: Object, deadline: integer): (Object) | (nil, Failure)
    if self.crashed[session] ~= nil then self.crashed[session] = "loading" end
    local result, why = self:ask(session, command, with, deadline)
    local waiting = self.crashed[session] == "loading"
    if result == nil then
      if waiting then self.crashed[session] = "crashed" end
      return nil, why
    end
    if waiting then self.crashed[session] = nil end
    return result
  end

  --- Takes one message of Chromium.
  function take(self, line: string)
    local message = Json.decode_object(line, { null_value = Json.null, lone_surrogates = true })
    if message == nil then return end
    local id = Json.integer_of(message["id"])
    if id == nil then
      if message["method"] == "Inspector.targetCrashed" then
        self.crashed[text(message, "sessionId")] = "crashed"
      elseif message["method"] == "Inspector.targetReloadedAfterCrash" then
        self.crashed[text(message, "sessionId")] = nil
      end
      self.heard(text(message, "sessionId"), text(message, "method"),
        part(message, "params"))
    else
      local call = self.calls[id]
      self.calls[id] = nil
      if call ~= nil then
        local refused = Json.object_of(message["error"])
        if refused ~= nil then
          call.trouble = Failure.coded(text(refused, "message"), Json.integer_of(refused["code"]) or 0)
        else
          call.result = part(message, "result")
        end
      end
    end
    self.news:notify_all()
  end

  --- Hears Chromium until it ends.
  function listen(self, output: Stream.Reader)
    local parts: mut {string} = {}
    while true do
      local some = output:read()
      if some == nil or some == false then break end
      local at = 1
      while true do
        local stop = some:find("\0", at, true)
        if stop == nil then break end
        parts[#parts + 1] = some:sub(at, stop - 1)
        self:take(table.concat(parts))
        parts, at = {}, stop + 1
      end
      parts[#parts + 1] = some:sub(at)
    end
    local result = self.child:wait(Clock.seconds(2))
    local said = if result ~= nil then (result.stderr or ""):match("^%s*(.-)%s*$") or "" else "" end
    self.ended = Failure.new("browser: Chromium ended" .. (if said == "" then "" else ":\n" .. said:sub(1, 2000) end))
    self.news:notify_all()
    local writing = self.writing
    if writing ~= nil then writing:cancel() end
  end

  --- Ends Chromium, and removes its files. The two tasks end by themselves, as the pipe does.
  function close(self)
    local _, _ = self.child:close()
    local _, _ = Fs.remove_tree(self.folder)
  end
end

local record devtools
  type Object = Object
  type Command = Command
  type Link = Link
  mut part: function(object: Object, name: string): Object
  mut text: function(object: Object, name: string): string
end

devtools.part = part
devtools.text = text

--- What Chromium is started with, besides the directory of its files: no window, the pipe, and none of what it does by
--- itself for a person (updates, first-run pages, sync, slower timers in a page that is not in front).
local SWITCHES: {string} = {
  "--headless", "--remote-debugging-pipe", "--no-first-run", "--no-default-browser-check", "--no-startup-window",
  "--disable-background-networking", "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows",
  "--disable-breakpad", "--disable-client-side-phishing-detection", "--disable-component-update", "--disable-default-apps",
  "--disable-extensions", "--disable-renderer-backgrounding", "--disable-sync", "--hide-scrollbars", "--mute-audio",
  "--password-store=basic", "--use-mock-keychain",
}

--- Starts `program` with `args` too, in a task of [`Poll.run`], and hears it from then on.
function devtools.start(program: string, args: {string}): (Link) | (nil, Failure)
  local folder, unmade = Fs.mkdtemp("cosmic-browser-")
  if folder == nil then return nil, unmade end
  -- Chromium reads its commands from descriptor 3 and writes to 4. The shell puts the two streams of the child there.
  local argv: mut {string} = { "/bin/sh", "-c", "exec \"$0\" \"$@\" 3<&0 4>&1 </dev/null >/dev/null", program }
  for _, list in ipairs({ SWITCHES, args, { "--user-data-dir=" .. folder } }) do
    for _, switch in ipairs(list) do
      argv[#argv + 1] = switch
    end
  end
  -- Chromium makes a socket in its temporary directory, whose path is to be short. So that directory is this one, by
  -- its shortest name, and what is left in it goes with it.
  local env = Env.all()
  env["TMPDIR"] = "."
  local child, why = Child.start(argv, {
    cwd = folder, env = env,
    stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Child.FOREVER, ends_with_parent = true,
  })
  if child == nil then
    local _, _ = Fs.remove_tree(folder)
    return nil, why
  end
  local link: Link = {
    child = child, going = {}, more = Poll.notifier(), news = Poll.notifier(), folder = folder, writing = nil, calls = {}, last = 0, ended = nil, crashed = {},
    heard = function(_: string, _: string, _: Object) end,
  }
  local input, output = assert(child.stdin_stream), assert(child.stdout_stream)
  link.writing = Poll.spawn(function() link:write(input) end)
  Poll.spawn(function() link:listen(output) end)
  return link
end

return devtools
