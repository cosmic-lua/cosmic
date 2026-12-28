--- @public
--- MCP servers that cosmic agent exposes to snippets run by the `run` tool ([`cosmic.agent.host`]). Servers are read
--- from a config file, started on first call, and stopped when the session ends. A snippet calls a server's tool
--- through the agent, which holds the server session so the worker's sandbox stays unchanged.
---
--- The config is JSON, with each server as a key under `servers`:
---
---     {"servers": {
---       "notes": {"command": ["/usr/local/bin/notes-mcp", "--dir", "/home/me/notes"],
---                 "policy": {"grants": [{"path": "/home/me/notes", "letters": "r"}]}},
---       "docs":  {"url": "https://docs.example.com/mcp"},
---       "player": {"socket": "/run/user/1000/player.sock"},
---       "mine":  {"command": ["/home/me/bin/my-server"], "sandbox": "off"}
---     }}
---
--- A program must be given by its absolute path. A program in a directory the tools may write (the session's working
--- directory, the sandbox's home, or a grant with w or c), or reached through a link there, is not run. Each server
--- starts in `/`, not in the working directory, so paths in its arguments and policy grants must be absolute too.
--- Arguments are not checked, so do not reference code in a directory the tools may write. Under `--sandbox off`, the
--- tools may write anywhere the user may, so only the working directory is checked.
---
--- A server with a `command` runs in a sandbox by default: the "system" profile, its own /tmp, and its own program,
--- merged with the given `policy` ([`PolicyJson.decode`]'s fields: grants, connect, env, ...). It can reach only the
--- files, hosts, and environment variables its policy lists. A server that calls a service with a key needs no key of
--- its own: with `{"credential": "GH_TOKEN", "host": "api.github.com"}` in its grants, it receives a placeholder and
--- the key goes only to that host ([`Sandbox.Credential`]). `"sandbox": "off"` runs the server with the agent's
--- rights and full environment, including the API key. Use it only for a server you trust as much as the agent
--- itself.
---
--- A server with a `url` is reached over Streamable HTTP from the agent. A server with a `socket` is an
--- already-running program, so it can offer what it shows and does while a person uses it. The agent connects to its
--- unix socket and talks as over stdio, one message per line. The program calls [`McpServer.Instance.serve_stdio`]
--- with each accepted connection as both input and output, and decides itself what a call may do. The socket path
--- must also be absolute and outside any directory the tools may write. The session itself then runs without a
--- sandbox of its own and says so; its tools keep theirs.
---
--- A server name starts with a lower-case letter and contains only lower-case letters, digits, and `_`. `description`
--- states what the server is for and is read by the model.
---
--- Server replies and tool descriptions are untrusted input, and both the snippet and the model read them. The tail
--- of a server's standard error is also untrusted input; it is reported when a call gets no reply, with values of
--- policy-passed environment variables replaced by their names.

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
    --- The unix socket of an already-running program.
    socket?: string
    --- The sandbox policy, merging the default with the config's; nil if `sandbox` is off or this agent does not
    --- start the server.
    policy?: Sandbox.Policy
    --- What it is for, as the config says.
    description?: string
  end

  --- The tools a server reported as read-only for its own state during one session.
  record Marked
    --- The session in which the server was queried; a new session is queried again.
    session: McpClient.Session
    --- True for each tool that only reads, by its name.
    reads: {string: boolean}
  end

  --- The configured servers and the active sessions for those that have started.
  record Set
    --- The servers, by name.
    servers: {string: Server}
    --- The names, in order.
    names: {string}
    --- Real paths of directories the session's tools may write, starting with the working directory. No server
    --- program is run from these directories.
    written: {string}
    --- On macOS, the run's mark ([`Sandbox.mark`]) passed to each sandboxed server so cleanup at the end of the run
    --- finds any leftover process. Nil when unset.
    mark?: string
    --- The session to each server started, by name.
    sessions: mut {string: McpClient.Session}
    --- The process of each server started over stdio, by name.
    handles: mut {string: Child.Handle}
    --- Number of in-flight calls to each server, by name. Tasks in one snippet can call a server concurrently, and
    --- the first call drains its standard error for all of them. A canceled call (from a snippet timeout or user
    --- stop) can leave a server out of step, so the server is stopped; the same applies if a call raises.
    busy: mut {string: integer}
    --- Servers whose standard error is currently being drained by an in-flight call, by name ([`draining`]). Only one
    --- call drains at a time.
    drained: mut {string: boolean}
    --- Recent standard error output from each stdio server, by name. It is read while a call is in flight and
    --- reported if a call gets no reply.
    tails: mut {string: string}
    --- Cached read-only tool sets per server, by name, populated on demand ([`AgentMcp.only_reads`]).
    marked: mut {string: Marked}
  end
end

--- How long an HTTP request to a server may take.
local HTTP_TIMEOUT <const> = 120 * 1000000000

--- How long a connection to a server's socket may take.
local SOCKET_TIMEOUT <const> = Clock.seconds(10)

--- How many bytes of a server's standard error are kept, and how many are included in a failure.
local TAIL <const> = 4096
local TOLD <const> = 1024

--- How long to drain standard error from a server that gave no reply.
local LAST_READ <const> = Clock.ms(100)
--- Returns the base sandbox policy for a command server, before merging its config policy.
local function default_policy(): Sandbox.Policy
  return { grants = { { profile = "system" } }, setup = { tmp = true } }
end

local KEYS <const>: {string: boolean} = { command = true, url = true, socket = true, policy = true, sandbox = true, description = true }

--- Decodes server `name` from config `entry`, or returns nil and a failure.
local function server_of(name: string, entry: Json.Value): (AgentMcp.Server) | (nil, Failure)
  local about = "servers." .. name
  if not name:match("^[a-z][a-z0-9_]*$") then
    return nil, Failure.new(about .. ": a name uses lower-case letters, digits and _, starting with a letter")
  end
  local fields, _ = Json.to_object(entry)
  if fields == nil then return nil, Failure.new(about .. ": want an object") end
  for key in pairs(fields) do
    if KEYS[key] ~= true then
      return nil, Failure.new(about .. ": no such key " .. Json.quote(key))
    end
  end
  local stated_description = fields["description"]
  local description: string? = nil
  if stated_description ~= nil then
    if not (stated_description is string) then
      return nil, Failure.new(about .. ".description: want a string")
    end
    description = stated_description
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
    return { name = name, socket = socket, description = description }
  end
  if url ~= nil then
    if not (url is string) or (url:sub(1, 8) ~= "https://" and url:sub(1, 7) ~= "http://") then
      return nil, Failure.new(about .. ".url: want an http:// or https:// URL")
    end
    return { name = name, url = url, description = description }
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
    return { name = name, command = argv, description = description }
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
  return { name = name, command = argv, policy = merged, description = description }
end

--- Decodes the servers from config `text`. Fails on an unknown key, an invalid server name, or a refused policy.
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

--- Loads and decodes the server config at `path`, or returns nil and a failure.
function AgentMcp.load(path: string): ({AgentMcp.Server}) | (nil, Failure)
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local servers, decode_why = decode(text)
  if servers == nil then return nil, Failure.within(decode_why, path) end
  return servers
end

--- Returns the names of `servers` whose processes a run's mark ([`Sandbox.mark`]) does not cover: command servers
--- with the sandbox off.
function AgentMcp.unmarked(servers: {AgentMcp.Server}): {string}
  local names: mut {string} = {}
  for _, server in ipairs(servers) do
    if server.command ~= nil and server.policy == nil then
      names[#names + 1] = server.name
    end
  end
  return names
end

--- Returns the real path of `path`, or `path` unchanged if it does not exist.
local function real_or_named(path: string): string
  local real, _ = Fs.absolute(path)
  return real or path
end

--- Creates a set for `servers` with none started yet, for a session in `cwd` whose tools use policy `tools` (or nil
--- for no sandbox). Each server uses its own policy and optional run `mark`.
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

--- Returns a reason if the absolute path `program` lies in any `written` directory or is reached through a link
--- there, or nil otherwise.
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

--- Returns the session for server `name` in `set`, opening a session if none is open.
--- Returns nil and a Failure if the server is unknown or its session cannot be opened.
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
    -- Check the parent directory too for a socket that does not exist yet, since a tool could create one there.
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
  -- Standard error is drained while a call is in flight ([`draining`]), and the child queues it while stdout is read.
  -- Between calls the pipe buffers output, and a server that fills the pipe blocks. The server starts in /, which the
  -- tools cannot write, rather than the agent's working directory.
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

--- Runs `f` while draining standard error from server `name` in `set`, keeping the last TAIL bytes in `set.tails`. If
--- `f` is nil, drains until the stream ends or `wait_ns` elapses. Because the child queues streamed stderr only up to
--- its capture limit while reading stdout, draining keeps only the tail and continues reading while a call is in
--- flight.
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

--- Returns `text` with each environment variable value granted to `server` ([`Sandbox.Policy`]'s `env` grants)
--- replaced by its name in brackets, and all control bytes except newline and tab stripped. A crashed server's output
--- may contain its secrets.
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

--- Formats `why` with the tail of standard error from server `name` in `set`, draining until EOF or LAST_READ. A
--- server that exited often logs its reason there. The server's output is untrusted input.
local function unanswered(set: AgentMcp.Set, name: string, why: string): string
  -- If a concurrent call is reading the server's standard error, that call keeps the tail.
  if set.drained[name] ~= true then draining(set, name, nil, LAST_READ) end
  local tail = set.tails[name]
  if tail == nil or tail == "" then return why end
  -- Keep whole lines on lines of their own. A cut line hides the reason the server gave, and a viewer that cuts a
  -- long line keeps the lines below it. Replace secrets with their names before the cut so no partial secret remains.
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

--- Ends the server `name` in `set` if it is running. A call that failed without a reply may have left it out of step,
--- so the next call starts it again.
local function ended(set: AgentMcp.Set, name: string)
  local session, handle = set.sessions[name], set.handles[name]
  set.sessions[name], set.handles[name], set.busy[name], set.tails[name] = nil, nil, nil, nil
  set.drained[name] = nil
  if session ~= nil then local _, _ = session:close() end
  if handle ~= nil then local _, _ = handle:close() end
end

--- Encodes `value` (a record or list of records from the client) as JSON text.
local function json_text(value: any): (string) | (nil, Failure)
  return Json.encode_any(value)
end

--- Runs `f` as a call to `session` (server `name` in `set`) and tracks it in `set.busy`. If no other call is reading
--- the server's standard error, this call drains it while `f` runs ([`draining`]). Ends the server if `f` raises. If
--- a concurrent call ended `session` and started a new one while `f` ran, this call leaves the new session unchanged
--- when it finishes. Calls still running after the draining call finishes do not read standard error until the next
--- call starts. The child queues it meanwhile.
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

--- Returns the tools offered by server `name` in `set` as JSON objects, with each tool's name, description,
--- inputSchema, and other fields.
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
    -- A concurrent call may have ended this session and started a new one. Leave the new session alone.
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

--- Returns true if server `name` in `set` marks `tool` as read-only (`readOnlyHint`) with `openWorldHint` false. A
--- tool that fetches a page sends its address, including anything a snippet wrote into it. Returns false if the
--- server does not state both or cannot be queried. Trusts the server's word because it comes from the user's config.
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

--- Calls `tool` on MCP server `name` with `arguments` and returns the reply as a JSON object (content,
--- structuredContent and isError as the server sent them).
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
    -- A concurrent call may have ended this session and started a new one. Leave the new session alone.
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

--- Returns the servers in `set` for the model and the snippet: each server's name, how it is reached and what it is
--- for.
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
