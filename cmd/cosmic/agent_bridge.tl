--- `cosmic agent bridge`: a small HTTP server that lets the Claude Code or the Antigravity of this computer be the
--- agent in a window of the page at use.cosmic.as. It gives the page at http://localhost:PORT, and starts a process of
--- one of them for each agent that the page asks for. It passes the lines of the process on, and gives the process only
--- those lines of the page that cannot give it a tool of this computer. doc/guides/bridge.md describes the protocol.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Cookies = require("cosmic.web.cookies")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local bare = require("internal.build.bare")

--- Claude Code without its own tools and commands. Such a command, for example `/config`, can change the settings of
--- this computer. It would still read a file that a message names as `@/path`, so `Read` is denied too. The server
--- `machine` of MCP is the page: its messages are lines like all others.
local CLAUDE <const>: {string} = { "-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose", "--include-partial-messages",
  "--setting-sources=user", "--tools=", "--disable-slash-commands", "--strict-mcp-config", '--settings={"permissions":{"deny":["Read"]}}', "--allowedTools=mcp__machine__*",
  '--mcp-config={"mcpServers":{"machine":{"type":"sdk","name":"machine"}}}' }
--- The fields of a request for an agent, and the options that they become.
local OPTIONS <const>: {string: string} = { model = "model", effort = "effort", resume = "resume", system = "system-prompt" }

--- The first line for Claude Code: the tools of the server `machine` are at the other end of this pipe.
local INITIALIZE <const> = '{"type":"control_request","request_id":"start","request":{"subtype":"initialize","sdkMcpServers":["machine"]}}'
local INTERRUPT <const> = '{"type":"control_request","request_id":"stop","request":{"subtype":"interrupt"}}'

--- A request of Antigravity for the tools of the page, and what the page answered.
local record Call
  mut answer: string?
end

--- One process of Claude Code or Antigravity.
local record Agent
  process: Child.Handle
  --- The lines that it wrote and the page has not seen, and the number of lines before them.
  lines: mut {string}
  mut before: integer
  mut ended: boolean
  --- The last lines that it wrote to its standard error.
  mut why: string
  --- When the page last asked for its lines.
  mut asked: integer
  --- The secret in the address where Antigravity asks for the tools, or "" for Claude Code.
  secret: string
  --- The requests that wait for the page.
  calls: mut {string: Call}
end

local function reply(status: integer, body?: string): Server.Reply
  return { status = status, body = body, headers = { ["Content-Type"] = "text/plain; charset=utf-8" } }
end
local function json(value: Json.Value): Server.Reply
  return { status = 200, body = assert(Json.encode(value)), headers = { ["Content-Type"] = "application/json" } }
end

--- Returns the id of a conversation that the page gave, or "" if it is not one. Claude Code would also take the path of
--- a file.
local function conversation(value: Json.Value?): string
  return (Json.string_of(value) or ""):match("^[%x-]+$") or ""
end

--- Returns the words that start Claude Code, or nil and a Failure if `claude` is not in the PATH or an option has a NUL
--- byte.
local function claude(options: {string: Json.Value}): ({string}) | (nil, Failure)
  local program, missing = Proc.find("claude")
  if program == nil then return nil, missing end
  local words: mut {string} = { program, table.unpack(CLAUDE) }
  for field, option in pairs(OPTIONS) do
    local value = if field == "resume" then conversation(options[field]) else Json.string_of(options[field]) or "" end
    if value:find("\0", 1, true) ~= nil then return nil, Failure.new(field .. " has a NUL byte") end
    if value ~= "" then words[#words + 1] = "--" .. option .. "=" .. value end
  end
  return words
end

--- Returns the line for Claude Code that a program of the page sent, or nil if it is of another kind. Other lines can
--- start a program on this computer (`mcp_set_servers`) or change the settings.
local function for_claude(line: {string: Json.Value}): string?
  local kind = line["type"]
  if kind == "user" and line["message"] ~= nil then
    return assert(Json.encode({ type = "user", message = line["message"]! }))
  end
  if kind == "control_response" and line["response"] ~= nil then
    return assert(Json.encode({ type = "control_response", response = line["response"]! }))
  end
  if kind == "control_request" and (Json.object_of(line["request"]) or {})["subtype"] == "interrupt" then
    return INTERRUPT
  end
  return nil
end

--- The requests that a program of the page can send to Antigravity.
local METHODS <const>: {string: boolean} = { initialize = true, ["session/new"] = true, ["session/resume"] = true, ["session/set_model"] = true,
  ["session/prompt"] = true, ["session/cancel"] = true }

--- An answer that `wait` gives. The headers go before it waits, because `Measure` counts the time until they arrive:
--- that is the time of the bridge, and the rest is that of the agent.
local class Lines is Stream.Reader
  wait: function(): Json.Value
  mut text?: Stream.Reader

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local text = self.text or Stream.from_string(assert(Json.encode(self.wait())))
    self.text = text
    return text:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local ENDED <const> = "the agent ended. The terminal of the bridge shows why"

--- A bridge that listens at `port`.
local class Bridge
  port: integer
  --- The address of the page, which `site` gives.
  site: string
  --- The address of this bridge.
  origin: string
  --- The name of the cookie of a session.
  cookie: string
  --- The file with the hashes of the keys that can sign in, one on each line, and the folder of that file.
  key: string
  folder: string
  --- The empty folder that Claude Code runs in, and the folder that Antigravity runs in. The latter holds only the
  --- files that describe its agents.
  claude_folder: string
  antigravity_folder: string
  --- The code with which a new key can sign in. After that, the key needs no code.
  code: string
  agents: mut {string: Agent}
  sessions: mut {string: boolean}
  --- The numbers of agents and of requests for tools so far.
  mut started: integer
  mut called: integer
  --- Tells the requests that wait that an agent wrote a line or ended. Set when the server starts.
  mut news?: Poll.Notifier

  --- Wakes the requests that wait.
  function tell(self)
    assert(self.news):notify_all()
  end

  --- Returns the words that start Antigravity as an agent named `name`. A file describes this agent: it has the system
  --- prompt and none of Antigravity's own tools for files, commands and the web. Returns nil and a Failure if `agy` is not
  --- in the PATH.
  function antigravity(self, options: {string: Json.Value}, name: string): ({string}) | (nil, Failure)
    local program, missing = Proc.find("agy")
    if program == nil then return nil, missing end
    assert(Fs.mkdirs(self.antigravity_folder .. "/.agents/agents"))
    assert(Fs.write(self.antigravity_folder .. "/.agents/agents/" .. name .. ".md", "---\nname: " .. name ..
        "\ndescription: Has only the tools of the page.\nexcludeDefaultComponents: true\n---\n" .. (Json.string_of(options["system"]) or "")))
    return { program, "acp", "--agent", name }
  end

  --- Returns the line for Antigravity that a program of the page sent, or nil if it is of another kind. The page cannot
  --- choose the folder or the servers of a conversation, because a server can be a program on this computer. Its words
  --- are only text, because other parts can name a file.
  function for_antigravity(self, agent: Agent, line: {string: Json.Value}): string?
    local out: mut {string: Json.Value} = { jsonrpc = "2.0" }
    for _, name in ipairs({ "id", "method", "params", "result", "error" }) do
      if line[name] ~= nil then out[name] = line[name]! end
    end
    local method = Json.string_of(line["method"])
    if method == nil then
      return if line["result"] ~= nil or line["error"] ~= nil then assert(Json.encode(out)) else nil end
    end
    if METHODS[method] ~= true then return nil end
    local given = Json.object_of(line["params"]) or {}
    if method == "session/new" or method == "session/resume" then
      local params: mut {string: Json.Value} = { cwd = self.antigravity_folder,
        mcpServers = Json.array({ { type = "http", name = "machine", url = self.origin .. "/tools/" .. agent.secret, headers = Json.array({}) } }) }
      if method == "session/resume" then
        params["sessionId"] = conversation(given["sessionId"])
      end
      out["params"] = params
    elseif method == "session/prompt" then
      local parts: mut {Json.Value} = {}
      for _, part in ipairs(Json.array_of(given["prompt"]) or {}) do
        parts[#parts + 1] = { type = "text", text = Json.string_of((Json.object_of(part) or {})["text"]) or "" }
      end
      out["params"] = { sessionId = conversation(given["sessionId"]), prompt = Json.array(parts) }
    end
    return assert(Json.encode(out))
  end

  --- Starts an agent, and returns what the page needs to know of it. `options` can hold only the fields of `OPTIONS`,
  --- so the page cannot give Claude Code a tool of this computer. Returns nil and a Failure if the program does not start.
  function start(self, options: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    for id, agent in pairs(self.agents) do
      -- The page of this agent has been closed for a long time.
      if Clock.monotonic_ns() - agent.asked > Clock.hours(1) then
        self.agents[id] = nil
        local _, _ = agent.process:stop()
      end
    end
    self.started = self.started + 1
    local id, other = tostring(self.started), options["program"] == "antigravity"
    local name = "bridge-" .. tostring(self.port) .. "-" .. id
    local words, missing: {string}?, Failure? = nil, nil
    if other then
      words, missing = self:antigravity(options, name)
    else
      words, missing = claude(options)
    end
    if words == nil then return nil, missing end
    local folder = if other then self.antigravity_folder else self.claude_folder end
    assert(Fs.mkdirs(folder))
    local process, why = Child.start(words, { cwd = folder, stdin = "stream", stdout = "stream", stderr = "stream", timeout_ns = Child.FOREVER, ends_with_parent = true })
    if process == nil then
      if other then
        local _, _ = Fs.remove(self.antigravity_folder .. "/.agents/agents/" .. name .. ".md")
      end
      return nil, why
    end
    -- If it has ended, the page learns it with the last lines.
    if not other then local _, _ = assert(process.stdin_stream):write(INITIALIZE .. "\n") end
    local secret = if other then assert(Oauth.random(32)) else "" end
    local agent: Agent = { process = process, lines = {}, before = 0, ended = false, why = "", asked = Clock.monotonic_ns(), secret = secret, calls = {} }
    self.agents[id] = agent
    local errors = Poll.spawn(function()
      while true do
        local piece, _ = assert(process.stderr_stream):read(4096)
        if piece == nil or piece == false then break end
        -- The page shows the end of it too.
        local _, _ = Fs.stderr:write(piece)
        agent.why = (agent.why .. piece):sub(-2000)
      end
    end)
    Poll.spawn(function()
      for line in Stream.lines(assert(process.stdout_stream), 1 << 30):each() do
        -- One line that JSON cannot hold would fail the answer for all agents.
        local text = String.as_utf8(line)
        agent.lines[#agent.lines + 1] = text
        self:tell()
      end
      local _, _ = process:wait()
      -- A process that the agent started can hold the other end for longer.
      local _, _ = errors:join(Clock.seconds(1))
      agent.ended = true
      if other then
        local _, _ = Fs.remove(self.antigravity_folder .. "/.agents/agents/" .. name .. ".md")
      end
      self:tell()
    end)
    return { id = id, program = if other then "antigravity" else "claude" end }
  end

  --- Gives the page the request `body` of Antigravity for its tools, and returns what the page answers.
  function call(self, secret: string, body: string): Server.Reply
    local id: string? = nil
    for one, agent in pairs(self.agents) do
      if agent.secret ~= "" and Hash.equal(agent.secret, secret) then id = one end
    end
    local agent = self.agents[id or ""]
    if agent == nil then return reply(404) end
    self.called = self.called + 1
    local number = tostring(self.called)
    local mine: Call = { answer = nil }
    agent.calls[number] = mine
    agent.lines[#agent.lines + 1] = '{"mcp":' .. number .. ',"message":' .. body .. "}"
    self:tell()
    while mine.answer == nil and not agent.ended and self.agents[id or ""] == agent do
      local _, _ = assert(self.news):wait(Clock.seconds(20))
    end
    agent.calls[number] = nil
    local answer = mine.answer
    if answer == nil then return reply(404) end
    if answer == "" then return reply(202) end
    return { status = 200, body = answer, headers = { ["Content-Type"] = "application/json" } }
  end

  --- Returns the lines of each agent in `seen` after the number of lines there. If there are none, waits for them, for
  --- 20 seconds at most.
  function wait(self, seen: {string: integer}): Json.Value
    for id, number in pairs(seen) do
      local agent = self.agents[id]
      if agent ~= nil then
        agent.asked = Clock.monotonic_ns()
        -- The page has these lines, so nothing needs them now.
        while agent.before < number and #agent.lines > 0 do
          table.remove(agent.lines, 1)
          agent.before = agent.before + 1
        end
      end
    end
    local until_ns = Clock.monotonic_ns() + Clock.seconds(20)
    while true do
      local out: mut {string: Json.Value} = {}
      local some = false
      for id in pairs(seen) do
        local agent = self.agents[id]
        local lines: {string} = if agent ~= nil then agent.lines else {} end
        local ended = agent == nil or agent.ended
        some = some or #lines > 0 or ended
        out[id] = { lines = Json.array(table.move(lines, 1, #lines, 1, {})), ended = ended, why = if agent ~= nil and ended then String.trim(String.as_utf8(agent.why)) else "" end }
      end
      local left = until_ns - Clock.monotonic_ns()
      if some or left <= 0 then return out end
      local _, _ = assert(self.news):wait(left)
    end
  end

  --- Signs a page or an app in with `key`, which comes from a passkey or from the app. The first time, a key needs
  --- `code`.
  function sign_in(self, key: string, code: string): Server.Reply
    local hash = Hash.hex_sha256(key)
    local kept, _ = Fs.read(self.key)
    local known = false
    for one in (kept or ""):gmatch("%x+") do
      known = Hash.equal(one, hash) or known
    end
    if not known then
      if not Hash.equal(code, self.code) then return reply(403) end
      assert(Fs.mkdirs(self.folder))
      assert(Fs.save(self.key, if kept ~= nil then kept .. "\n" .. hash else hash end))
    end
    local session = assert(Oauth.random(32))
    self.sessions[session] = true
    return { status = 204, headers = { ["Set-Cookie"] = assert(Cookies.format(self.cookie, session, { same_site = "Strict" })) } }
  end

  --- Returns the file of the site at `target`.
  function give(self, target: string): Server.Reply
    local got, why = Http.request("GET", self.site .. target, { timeout_ns = Clock.seconds(60), follow = false, max_bytes = 1 << 28 })
    if got == nil then return reply(502, self.site .. " did not answer: " .. tostring(why)) end
    local headers: mut {string: string | {string}} = {}
    for name, value in pairs(got.headers) do
      if not (name == "connection" or name == "content-length" or name == "date" or name == "server" or name == "transfer-encoding") then
        headers[name] = value
      end
    end
    return { status = got.status, body = got.body, headers = headers }
  end

  --- Answers one request.
  function handle(self, request: Server.Request): Server.Reply
    local method, path = request.method, request.path
    if request.headers["host"] ~= "localhost:" .. tostring(self.port) then
      return { status = 302, headers = { ["Location"] = self.origin .. "/" } }
    end
    local id, number = path:match("^/agents/(%d+)/?(%d*)$")
    local secret = path:match("^/tools/(.+)$")
    -- Antigravity looks here for a sign-in to the tools. There is none.
    if method == "GET" and (secret ~= nil or path:find("^/%.well%-known/oauth") ~= nil) then
      return reply(404)
    end
    if method == "GET" and path ~= "/agents" then return self:give(request.target) end
    if path ~= "/sign-in" and path ~= "/agents" and id == nil and secret == nil then
      return reply(404)
    end
    local body, unread = Stream.read_all(request.body)
    if body == nil then return reply(400, tostring(unread)) end
    -- Antigravity has no session of the sign-in. It knows the secret that the bridge made for it.
    if secret ~= nil then
      local message = Json.decode_object(body)
      if method ~= "POST" or message == nil then
        return reply(if method ~= "POST" then 405 else 400 end)
      end
      return self:call(secret, assert(Json.encode(message)))
    end
    local given = Json.decode_object(if body ~= "" and id == nil then body else "{}" end)
    if given == nil then return reply(400, "the body is not a JSON object") end
    if method == "POST" and path == "/sign-in" then
      return self:sign_in(Json.string_of(given["key"]) or "", Json.string_of(given["code"]) or "")
    end
    -- The browser also sends the cookie for a page of another port of localhost, and says so in this header.
    local from_page = request.headers["sec-fetch-site"] == "same-origin" and self.sessions[Cookies.parse(request.headers["cookie"])[self.cookie] or ""] == true
    if not from_page then
      return reply(401, "Sign in at " .. self.origin .. "/sign-in")
    end
    if method == "GET" then
      local seen: mut {string: integer} = {}
      for name, lines in request.query:gmatch("(%d+)=(%d+)") do
        seen[name] = math.tointeger(tonumber(lines)) or 0
      end
      if next(seen) == nil then
        return json({ programs = { claude = Proc.find("claude") ~= nil, antigravity = Proc.find("agy") ~= nil } })
      end
      local lines: Lines = { wait = function(): Json.Value return self:wait(seen) end, text = nil, skip = nil }
      return { status = 200, body = lines, headers = { ["Content-Type"] = "application/json" } }
    elseif method == "POST" and id == nil then
      local made, why = self:start(given)
      if made == nil then return reply(500, tostring(why)) end
      return json(made)
    end
    local agent = self.agents[id or ""]
    if agent == nil then
      return reply(404, ENDED)
    end
    if number ~= nil and number ~= "" then
      local waiting = agent.calls[number]
      if waiting == nil then return reply(404) end
      waiting.answer = body
      self:tell()
    elseif method == "DELETE" then
      self.agents[id or ""] = nil
      self:tell()
      local _, _ = agent.process:stop()
    else
      local sent, _ = Json.decode_object(body)
      local line: string? = nil
      if sent ~= nil then
        line = if agent.secret ~= "" then self:for_antigravity(agent, sent) else for_claude(sent) end
      end
      if line == nil then return reply(400, "the bridge does not pass on such a line") end
      local ok, _ = assert(agent.process.stdin_stream):write(line .. "\n")
      if ok == nil then
        return reply(404, ENDED)
      end
    end
    return reply(204)
  end

end

local record agent_bridge
end

--- Serves the page of `site` and its agents at `port` of this computer until a signal ends the bridge. Prints where to
--- sign in once it listens. Returns 0, or 5 after telling `complain` why the bridge cannot listen.
function agent_bridge.main(port: integer, site: string, complain: function(line: string)): integer
  local home = Env.get("HOME") or ""
  if home == "" then
    complain("bridge: HOME is not set, and the bridge keeps its sign-in there")
    return bare.undone
  end
  local origin <const>, folder <const> = "http://localhost:" .. tostring(port), home .. "/.use-bridge"
  local bridge: Bridge = {
    port = port, site = (site:gsub("/+$", "")), origin = origin, cookie = "bridge-" .. tostring(port),
    folder = folder, key = folder .. "/key", claude_folder = folder .. "/work", antigravity_folder = folder .. "/antigravity",
    code = assert(Oauth.random(16)), agents = {}, sessions = {}, started = 0, called = 0, news = nil,
  }
  local served, why = Server.serve({
    listeners = { Net.tcp("127.0.0.1", port) },
    limits = { body_bytes = 1 << 30 },
    grace_ns = Clock.seconds(1),
    on_start = function(): (true) | (nil, Failure)
      bridge.news = Poll.notifier()
      return true
    end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      local sign_in <const> = origin .. "/sign-in"
      local _, _ = Fs.stdout:write(sign_in .. (if Fs.stat(bridge.key) == nil then "#" .. bridge.code else "" end) ..
          "\nFor a new app: " .. bridge.code .. "\nFor a new passkey: " .. sign_in .. "#" .. bridge.code .. "\n")
    end,
    handle = function(request: Server.Request): Server.Reply return bridge:handle(request) end,
  })
  if served == nil then
    complain("bridge: " .. tostring(why))
    return bare.undone
  end
  return 0
end

return agent_bridge
