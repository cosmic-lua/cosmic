--- @public
--- The MCP servers cosmic agent reaches for the snippets its `run` tool runs ([`cosmic.agent.host`]): read from a
--- config, started on the first call to each, and ended with the session. A snippet calls a server's tool through the
--- agent, which holds the session to the server, so the worker's sandbox stays as it is.
---
--- The config is JSON, a server a key of `servers`:
---
---     {"servers": {
---       "notes": {"command": ["/usr/local/bin/notes-mcp", "--dir", "/home/me/notes"],
---                 "policy": {"grants": [{"path": "/home/me/notes", "letters": "r"}]}},
---       "docs":  {"url": "https://docs.example.com/mcp"},
---       "player": {"socket": "/run/user/1000/player.sock"},
---       "mine":  {"command": ["/home/me/bin/my-server"], "sandbox": "off"}
---     }}
---
--- A program is named by its absolute path, and one that lies in a directory the tools may write (the session's
--- working directory, the sandbox's home, a grant with w or c), or is reached through a link there, is not run. Each
--- starts in `/`, not in the working directory: a path among its arguments or its policy's grants is absolute too. What
--- its arguments name is not judged, so name no code in a directory the tools write. Under `--sandbox off` the tools
--- may write anywhere the user may, and the working directory alone is looked at.
---
--- A server with a `command` runs under a sandbox by default: the "system" profile, a /tmp of its own and its own
--- program, merged with the `policy` given ([`PolicyJson.decode`]'s fields: grants, connect, env, ...).
--- So it reaches no file of the user's, no host and no key of the environment but those its policy names. One that
--- calls a service with a key needs no key of its own: with `{"credential": "GH_TOKEN", "host": "api.github.com"}` among
--- its grants it holds a placeholder, and the key goes to that host alone ([`Sandbox.Credential`]). `"sandbox":
--- "off"` runs it with the agent's rights and its whole environment, the API key too: only for a server the user
--- trusts as the agent itself. A server with a `url` is reached over Streamable HTTP from the agent. One with a `socket`
--- is a program that runs already, and so can offer what it shows and does while a person uses it: the agent connects to
--- its unix socket, and the two talk as over stdio, one message a line. The program calls
--- [`McpServer.Instance.serve_stdio`] with each connection it accepts, as both the input and the output, and decides itself
--- what a call may do. The socket too is absolute, and in no directory the tools may write. The session itself then runs
--- without a sandbox of its own, and says so; its tools keep theirs. A name is
--- lower-case letters, digits and `_`, from a letter. `description` says what the server is for, which the model
--- reads. `at_start` says what holds as a session begins, such as what is open: the session keeps it, and is told the same
--- each time it goes on, whatever the config says by then. Another text there would have the provider read all of it anew.
---
--- What a server replies is untrusted input, as its tools' descriptions are: the snippet and the model read it. So is
--- the end of its standard error, which a call that gets no reply tells, with the values of the environment variables
--- its policy passes put as their names.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local type Mcp = require("cosmic.mcp")
local McpClient = require("cosmic.mcp.client")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local PolicyJson = require("cosmic.policy")
local PlantedLink = require("internal.cosmic.planted_link")
local Sandbox = require("cosmic.sandbox")
local String = require("cosmic.string")

local record AgentMcp
  --- One server of the config.
  record Server
    --- Its name, the key of `servers`.
    name: string
    --- The program and its arguments, for a server over stdio.
    command?: {string}
    --- Its endpoint, for a server over Streamable HTTP.
    url?: string
    --- The unix socket of a program that runs already.
    socket?: string
    --- What it is held to, the default merged with the config's; nil where `sandbox` is off or this agent does not start
    --- it.
    policy?: Sandbox.Policy
    --- What it is for, as the config says.
    description?: string
    --- What held of it as the session began.
    at_start?: string
  end

  --- The tools that a server said only read what is its own, as it was asked in one session.
  record Marked
    --- The session it was asked in: another one is asked anew.
    session: McpClient.Session
    --- True for each tool that only reads, by its name.
    reads: {string: boolean}
  end

  --- The servers of a session, and the sessions to those started.
  record Set
    --- The servers, by name.
    servers: {string: Server}
    --- The names, in order.
    names: {string}
    --- The real paths of the directories the session's tools may write, its working directory first: no server's
    --- program is run from one.
    written: {string}
    --- On macOS, the run's mark ([`Sandbox.mark`]), given to each server started under a policy, so that the run's
    --- end finds a process one left behind. Nil where there is none.
    mark?: string
    --- The session to each server started, by name.
    sessions: mut {string: McpClient.Session}
    --- The process of each server started over stdio, by name.
    handles: mut {string: Child.Handle}
    --- How many calls are out to each server, by name: tasks of one snippet may call a server at once, and the first
    --- out reads its standard error for all. A call cut off (the snippet's time ran out, or the user stopped the turn)
    --- may leave the server out of step, so it is ended, as is one whose call raised.
    busy: mut {string: integer}
    --- The servers whose standard error a call out reads, by name ([`draining`]): one reads at a time.
    drained: mut {string: boolean}
    --- The last part of what each server started over stdio wrote to its standard error, by name: read while a call
    --- to it is out, and told where a call gets no reply.
    tails: mut {string: string}
    --- Which tools of each server only read, by name, once that was asked ([`AgentMcp.only_reads`]).
    marked: mut {string: Marked}
  end
end

--- How long an HTTP request to a server may take.
local HTTP_TIMEOUT <const> = 120 * 1000000000

--- How long a connection to a server's socket may take.
local SOCKET_TIMEOUT <const> = Clock.seconds(10)

--- How many bytes of a server's standard error are kept, and how many a failure tells.
local TAIL <const> = 4096
local TOLD <const> = 1024

--- How long a server that gave no reply is read for what it wrote last.
local LAST_READ <const> = Clock.ms(100)
--- The policy a server with a command runs under, before its config's.
local function default_policy(): Sandbox.Policy
  return { grants = { { profile = "system" } }, setup = { tmp = true } }
end

local KEYS <const>: {string: boolean} = { command = true, url = true, socket = true, policy = true, sandbox = true, description = true, at_start = true }

--- The server `name` the config's `entry` says, or nil and why it says none.
local function server_of(name: string, entry: Json.Value): (AgentMcp.Server) | (nil, Failure)
  local about = "servers." .. name
  if not name:match("^[a-z][a-z0-9_]*$") then
    return nil, Failure.new(about .. ": a name is lower-case letters, digits and _, from a letter")
  end
  local fields, _ = Json.to_object(entry)
  if fields == nil then return nil, Failure.new(about .. ": want an object") end
  for key in pairs(fields) do
    if KEYS[key] ~= true then
      return nil, Failure.new(about .. ": no such key " .. Json.quote(key))
    end
  end
  local description, at_start = fields["description"], fields["at_start"]
  if description ~= nil and not (description is string) then
    return nil, Failure.new(about .. ".description: want a string")
  end
  if at_start ~= nil and not (at_start is string) then
    return nil, Failure.new(about .. ".at_start: want a string")
  end
  local command, url, socket = fields["command"], fields["url"], fields["socket"]
  local ways = 0
  for _, key in ipairs({ "command", "url", "socket" }) do
    if fields[key] ~= nil then ways = ways + 1 end
  end
  if ways ~= 1 then
    return nil, Failure.new(about .. ": give one of command, url and socket")
  end
  if command == nil and (fields["policy"] ~= nil or fields["sandbox"] ~= nil) then
    return nil, Failure.new(about .. ": a server that this agent does not start takes no policy and no sandbox")
  end
  if socket ~= nil then
    if not (socket is string) or socket:sub(1, 1) ~= "/" or (socket .. "/"):find("/../", 1, true) ~= nil then
      return nil, Failure.new(about .. ".socket: want the absolute path of a unix socket")
    end
    return { name = name, socket = socket, description = description, at_start = at_start }
  end
  if url ~= nil then
    if not (url is string) or (url:sub(1, 8) ~= "https://" and url:sub(1, 7) ~= "http://") then
      return nil, Failure.new(about .. ".url: want an http:// or https:// URL")
    end
    return { name = name, url = url, description = description, at_start = at_start }
  end
  local words, _ = Json.to_array(command)
  if words == nil or #words == 0 then
    return nil, Failure.new(about .. ".command: want a list of strings, the program first")
  end
  local argv: mut {string} = {}
  for _, word in ipairs(words) do
    if not (word is string) then
      return nil, Failure.new(about .. ".command: want a list of strings, the program first")
    end
    argv[#argv + 1] = word
  end
  local program = assert(argv[1])
  if program:sub(1, 1) ~= "/" or (program .. "/"):find("/../", 1, true) ~= nil then
    return nil, Failure.new(about .. ".command: the program is named by its absolute path (`command -v " .. program ..
        "` prints it), so that no directory a tool writes chooses what runs")
  end
  local sandbox = fields["sandbox"]
  if sandbox ~= nil and sandbox ~= "on" and sandbox ~= "off" then
    return nil, Failure.new(about .. ".sandbox: want \"on\" or \"off\"")
  end
  if sandbox == "off" then
    if fields["policy"] ~= nil then
      return nil, Failure.new(about .. ": a server with the sandbox off takes no policy")
    end
    return { name = name, command = argv, description = description, at_start = at_start }
  end
  local given = default_policy()
  local stated = fields["policy"]
  if stated ~= nil then
    local text, encode_why = Json.encode(stated)
    if text == nil then return nil, Failure.within(encode_why, about .. ".policy") end
    local decoded, why = PolicyJson.decode(text)
    if decoded == nil then return nil, Failure.new(about .. ".policy: " .. tostring(why)) end
    -- The server starts in /, so a relative path, meant from the working directory, would name another place.
    for _, g in ipairs(decoded.grants or {}) do
      local named: {string} = if g is Sandbox.Path then { g.path, g.from or "/" } elseif g is Sandbox.Cap then { g.at_most }
        else {} end
      for _, path in ipairs(named) do
        if path:sub(1, 1) ~= "/" then
          return nil, Failure.new(about .. ".policy: the path " .. Json.quote(path) .. " is relative: write it whole, from /")
        end
      end
    end
    given = decoded
  end
  local merged, merge_why = Sandbox.union(default_policy(), given)
  if merged == nil then return nil, Failure.within(merge_why, about .. ".policy") end
  return { name = name, command = argv, policy = merged, description = description, at_start = at_start }
end

--- The servers the config `text` names, or why it names none: a key it does not know, a name or a policy it refuses.
local function decode(text: string): ({AgentMcp.Server}) | (nil, Failure)
  local root, why = Json.decode_object(text, { null_value = Json.null })
  if root == nil then return nil, Failure.within(why, "mcp config") end
  for key in pairs(root) do
    if key ~= "servers" then
      return nil, Failure.new("mcp config: no such key " .. Json.quote(key) .. ": want servers")
    end
  end
  local entries, _ = Json.to_object(root["servers"])
  if entries == nil then
    return nil, Failure.new("mcp config: servers: want an object of servers by name")
  end
  local names: mut {string} = {}
  for name in pairs(entries) do
    names[#names + 1] = name
  end
  table.sort(names)
  local servers: mut {AgentMcp.Server} = {}
  for _, name in ipairs(names) do
    local entry = entries[name]
    assert(entry ~= nil)
    local server, server_why = server_of(name, entry)
    if server == nil then return nil, Failure.within(server_why, "mcp config") end
    servers[#servers + 1] = server
  end
  return servers
end

--- The servers of the config at `path`, or why there are none.
function AgentMcp.load(path: string): ({AgentMcp.Server}) | (nil, Failure)
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local servers, decode_why = decode(text)
  if servers == nil then return nil, Failure.within(decode_why, path) end
  return servers
end

--- The names of those of `servers` whose processes a run's mark ([`Sandbox.mark`]) does not find: each program that
--- runs with the sandbox off.
function AgentMcp.unmarked(servers: {AgentMcp.Server}): {string}
  local names: mut {string} = {}
  for _, server in ipairs(servers) do
    if server.command ~= nil and server.policy == nil then
      names[#names + 1] = server.name
    end
  end
  return names
end

--- The real path of `path`, or `path` as it is named where it is not there.
local function real_or_named(path: string): string
  local real, _ = Fs.absolute(path)
  return real or path
end

--- A set of `servers`, none started, for a session in `cwd` whose tools run under the policy `tools` (nil for none),
--- each server held to its own policy and found by `mark`, where the run has one.
function AgentMcp.new(servers: {AgentMcp.Server}, cwd: string, tools?: Sandbox.Policy, mark?: string): AgentMcp.Set
  local by_name: mut {string: AgentMcp.Server} = {}
  local names: mut {string} = {}
  for _, server in ipairs(servers) do
    by_name[server.name] = server
    names[#names + 1] = server.name
  end
  -- A run whose tools only read the working directory may follow one whose tools wrote it.
  local written: mut {string} = { real_or_named(cwd) }
  local none: {Sandbox.Path} = {}
  for _, g in ipairs(if tools ~= nil then Sandbox.paths(tools) else none end) do
    if g.letters:find("[wc]") ~= nil then
      written[#written + 1] = real_or_named(g.from or g.path)
    end
  end
  return { servers = by_name, names = names, written = written, mark = mark, sessions = {}, handles = {}, busy = {}, drained = {},
    tails = {}, marked = {} }
end

--- Why `program`, an absolute path, is not run: it lies in one of `written`, or a link there leads to it. Nil where
--- neither is so.
local function tools_wrote(program: string, written: {string}): string?
  local roots: mut {PlantedLink.Root} = {}
  for _, dir in ipairs(written) do
    roots[#roots + 1] = { real = dir, writes = true }
  end
  local walked = PlantedLink.walk(program, roots)
  if walked.refused ~= "" then return "is " .. walked.refused end
  for _, dir in ipairs(written) do
    if Fs.within(walked.real or program, dir) then
      return "lies in " .. dir .. ", which the tools may write"
    end
  end
  return nil
end

--- The session to the server `name` of `set`, started where none is.
local function session_of(set: AgentMcp.Set, name: string): (McpClient.Session) | (nil, Failure)
  local open = set.sessions[name]
  if open ~= nil then return open end
  local server = set.servers[name]
  if server == nil then
    return nil, Failure.new("no MCP server " .. Json.quote(name) .. (if #set.names > 0 then
      " (the servers: " .. table.concat(set.names, ", ") .. ")" else ": none is configured" end))
  end
  local url = server.url
  if url ~= nil then
    local session = McpClient.http(url, { timeout_ns = HTTP_TIMEOUT })
    set.sessions[name] = session
    return session
  end
  local socket = server.socket
  if socket ~= nil then
    -- Its directory too, for a socket that is not there yet: a tool could put its own there.
    local planted = tools_wrote(socket, set.written) or tools_wrote(Fs.dirname(socket), set.written)
    if planted ~= nil then
      return nil, Failure.new("the MCP server " .. name .. "'s socket " .. socket .. " " .. planted ..
          ": it is not connected to; name one in a directory the tools do not write")
    end
    local conn, why = Net.connect(Net.unix(socket), { timeout_ns = SOCKET_TIMEOUT })
    if conn == nil then return nil, Failure.within(why, "the MCP server " .. name) end
    conn:set_timeout(nil)
    local session = McpClient.stdio(conn, conn)
    set.sessions[name] = session
    return session
  end
  local argv = assert(server.command)
  local program = assert(argv[1])
  local planted = tools_wrote(program, set.written)
  if planted ~= nil then
    return nil, Failure.new("the MCP server " .. name .. "'s program " .. program .. " " .. planted ..
        ": it is not run; name one in a directory the tools do not write")
  end
  local policy, mark = server.policy, set.mark
  if policy ~= nil and mark ~= nil then
    local marked, marked_why = Sandbox.union(policy, { setup = { mark = mark } })
    if marked == nil then
      return nil, Failure.within(marked_why, "the MCP server " .. name .. "'s policy")
    end
    policy = marked
  end
  -- Its standard error is read while a call to it is out ([`draining`]), and the child queues it while its stdout is
  -- read; between calls the pipe holds what the server writes, and a server that fills it waits.
  -- It starts in /, which the tools do not write, and not where the agent works.
  local handle, why = Child.start(argv, { cwd = "/", stdin = "stream", stdout = "stream", stderr = "stream",
    policy = policy, timeout_ns = Child.FOREVER, ends_with_parent = true })
  if handle == nil then
    return nil, Failure.within(why, "starting the MCP server " .. name)
  end
  local reader, writer = handle.stdout_stream, handle.stdin_stream
  if reader == nil or writer == nil then
    local _, _ = handle:close()
    return nil, Failure.new("the MCP server " .. name .. " has no pipes")
  end
  local session = McpClient.stdio(reader, writer)
  set.sessions[name], set.handles[name], set.tails[name] = session, handle, nil
  return session
end

--- Runs `f`, reading what the server `name` of `set` writes to its standard error while it runs, its last TAIL bytes
--- kept in `set.tails`; with no `f`, reads until the stream ends or `wait_ns` passes. The child queues a streamed
--- stderr while its stdout is read, up to its capture limit; this keeps the end alone, and reads on while a call is out.
local function draining(set: AgentMcp.Set, name: string, f?: function(), wait_ns?: integer)
  local handle = set.handles[name]
  local reader = if handle ~= nil then handle.stderr_stream else nil end
  if reader == nil then
    if f ~= nil then f() end
    return
  end
  local raised: string? = nil
  Poll.within(function()
    local drain = Poll.spawn(function()
      while true do
        local chunk, _ = reader:read()
        if chunk == nil or chunk == false then return end
        local kept = (set.tails[name] or "") .. chunk
        set.tails[name] = if #kept > TAIL then kept:sub(-TAIL) else kept end
      end
    end)
    if f ~= nil then
      -- The drain ends with the call, raise or not: left running, it would write an old server's bytes over a new one's.
      local ok, err = pcall(f)
      if not ok then raised = tostring(err) end
    else
      local _, _ = drain:join(wait_ns or 0)
    end
    drain:cancel()
    local _, _ = drain:join()
  end)
  if raised ~= nil then error(raised, 0) end
end

--- `text` with each value of an environment variable `server` is given ([`Sandbox.Policy`]'s `env` grants) put as its name in
--- brackets, and each control byte but a newline and a tab taken out: what a crashed server printed may hold its key.
local function told_of(server: AgentMcp.Server?, text: string): string
  local out = text
  local policy = if server ~= nil then server.policy else nil end
  local none: {string} = {}
  for _, key in ipairs(if policy ~= nil then Sandbox.env(policy) else none end) do
    local value = Env.get(key)
    if value ~= nil and #value >= 4 then
      out = out:gsub(value:gsub("%W", "%%%0"), "[" .. key .. "]")
    end
  end
  return (String.as_utf8(out):gsub("[%z\1-\8\11-\31\127]", ""))
end

--- Why a call to the server `name` of `set` got no reply, `why`, and the end of what it wrote to its standard error,
--- read until it ends or LAST_READ passes: a server that ended has said why there. What it wrote is untrusted input.
local function unanswered(set: AgentMcp.Set, name: string, why: string): string
  -- Where a call beside it reads the server's standard error, that call keeps the tail.
  if set.drained[name] ~= true then draining(set, name, nil, LAST_READ) end
  local tail = set.tails[name]
  if tail == nil or tail == "" then return why end
  -- On lines of their own, whole: a line read cut short hides the reason a server gave, and a viewer that cuts a long
  -- line keeps the lines below it.
  -- Its secrets are put as their names before the cut, so that none is left in part where the cut falls.
  local clean = told_of(set.servers[name], tail)
  local told = clean
  local before = ""
  if #clean > TOLD then
    told = clean:sub(-TOLD)
    local newline = told:find("\n", 1, true)
    if newline ~= nil and told:sub(newline + 1) ~= "" then told = told:sub(newline + 1) end
    before = "[... " .. String.counted(#clean - #told, "byte") .. " before ...]\n"
  end
  return why .. "; the end of its standard error:\n" .. before .. String.as_utf8(told)
end

--- Ends the server `name` of `set`, where it was started: a call that failed with no reply may have left it out of
--- step, and the next starts it again.
local function ended(set: AgentMcp.Set, name: string)
  local session, handle = set.sessions[name], set.handles[name]
  set.sessions[name], set.handles[name], set.busy[name], set.tails[name] = nil, nil, nil, nil
  set.drained[name] = nil
  if session ~= nil then local _, _ = session:close() end
  if handle ~= nil then local _, _ = handle:close() end
end

--- `value`, a record or a list of records the client got, as the text of its JSON.
local function json_text(value: any): (string) | (nil, Failure)
  return Json.encode_any(value)
end

--- Runs `f`, a call out to `session`, the server `name` of `set`, counted in `set.busy`: a call out while no other
--- reads the server's standard error reads it while it runs ([`draining`]), and the server is ended where `f` raises.
--- A call that ends after its session was ended and another started (a call beside it failed) changes nothing of
--- the new one's. Calls out after the reader's ended read none until the next starts: the child queues it meanwhile.
local function out_to(set: AgentMcp.Set, name: string, session: McpClient.Session, f: function())
  set.busy[name] = (set.busy[name] or 0) + 1
  local ok, err = pcall(function()
    if set.drained[name] == true then
      f()
    else
      set.drained[name] = true
      draining(set, name, f)
      if set.sessions[name] == session then set.drained[name] = nil end
    end
  end)
  if set.sessions[name] == session then
    local left = set.busy[name] or 1
    if left > 1 then set.busy[name] = left - 1 else set.busy[name] = nil end
    if not ok then ended(set, name) end
  end
  if not ok then error(err, 0) end
end

--- The tools the server `name` of `set` offers, as JSON objects: each tool's name, description, inputSchema, ...
function AgentMcp.tools(set: AgentMcp.Set, name: string): ({Json.Value}) | (nil, Failure)
  local session, why = session_of(set, name)
  if session == nil then return nil, why end
  local tools: {Mcp.Tool}? = nil
  local tools_why: Failure? = nil
  out_to(set, name, session, function() tools, tools_why = session:tools() end)
  local listed = tools
  if listed == nil then
    local failure = assert(tools_why)
    local told = tostring(failure)
    -- A call beside it may have ended its session, and another call started a new one, which this leaves.
    if failure.code == nil and set.sessions[name] == session then
      told = unanswered(set, name, told)
      ended(set, name)
    end
    return nil, Failure.new(name .. ": " .. told)
  end
  if #listed == 0 then return Json.array({}) end
  local text, text_why = json_text(listed)
  if text == nil then return nil, text_why end
  return Json.decode_array(text, { null_value = Json.null })
end

--- Whether the server `name` of `set` marks its tool `tool` as one that only reads (`readOnlyHint`), and from no open
--- world (`openWorldHint` false): one that fetches a page sends its address, and what a snippet wrote into it. False
--- where it does not say both, or cannot be asked. The server's word is taken, as the user's config names it.
function AgentMcp.only_reads(set: AgentMcp.Set, name: string, tool: string): boolean
  local known = set.marked[name]
  if known == nil or known.session ~= set.sessions[name] then
    local tools, _ = AgentMcp.tools(set, name)
    local session = set.sessions[name]
    if tools == nil or session == nil then return false end
    local reads: mut {string: boolean} = {}
    for _, item in ipairs(tools) do
      local fields = Json.object_of(item) or {}
      local called = fields["name"]
      local hints = Json.object_of(fields["annotations"]) or {}
      if called is string then
        reads[called] = hints["readOnlyHint"] == true and hints["openWorldHint"] == false
      end
    end
    known = { session = session, reads = reads }
    set.marked[name] = known
  end
  return known.reads[tool] == true
end

--- What the MCP server `name` replied for the tool `tool` called with `arguments`, as a JSON object: its content, structuredContent
--- and isError, as the server sent them.
function AgentMcp.call(set: AgentMcp.Set, name: string, tool: string, arguments: {string: Json.Value}):
    ({string: Json.Value}) | (nil, Failure)
  local session, why = session_of(set, name)
  if session == nil then return nil, why end
  local result: Mcp.ToolResult? = nil
  local call_why: Failure? = nil
  out_to(set, name, session, function() result, call_why = session:call(tool, arguments) end)
  local answered = result
  if answered == nil then
    local failure = assert(call_why)
    local told = tostring(failure)
    -- A call beside it may have ended its session, and another call started a new one, which this leaves.
    if failure.code == nil and set.sessions[name] == session then
      told = unanswered(set, name, told)
      ended(set, name)
    end
    return nil, Failure.new(name .. "." .. tool .. ": " .. told)
  end
  local text, text_why = json_text(answered)
  if text == nil then return nil, text_why end
  return Json.decode_object(text, { null_value = Json.null })
end

--- The servers of `set`, for the model and the snippet: each one's name, how it is reached and what it is for.
function AgentMcp.listed(set: AgentMcp.Set): Json.Value
  local out: mut {Json.Value} = {}
  for _, name in ipairs(set.names) do
    local server = assert(set.servers[name])
    local row: mut {string: Json.Value} = { name = name }
    if server.description ~= nil then row["description"] = server.description end
    row["reached"] = if server.url ~= nil then "http" elseif server.socket ~= nil then "socket" elseif server.policy ~= nil then "sandboxed" else "unsandboxed" end
    out[#out + 1] = row
  end
  return Json.array(out)
end

--- Ends every server of `set` that was started.
function AgentMcp.close(set: AgentMcp.Set)
  local started: mut {string} = {}
  for name in pairs(set.sessions) do
    started[#started + 1] = name
  end
  for _, name in ipairs(started) do
    ended(set, name)
  end
end

return AgentMcp
