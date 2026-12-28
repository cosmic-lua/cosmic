--- `cosmic mcp` asks a Model Context Protocol server ([`cosmic.mcp.client`]) what it offers, or has it run a tool,
--- read a resource or fill a prompt. It prints the response as one line of JSON.
---
--- The server is either a program started by `cosmic mcp` or a server at `--url`. For a program, `cosmic mcp` runs
--- every word after `--` and speaks to it over stdin and stdout. If the first word is a `.tl` file, or a path
--- with a slash to a folder that holds a `main.tl`, `cosmic mcp` runs it as `cosmic <file.tl>` does. Any other name
--- with no slash is found on the PATH. The program inherits stderr.
---
--- For `--url`, `cosmic mcp` speaks over Streamable HTTP. `--token-env` names an environment variable holding the
--- bearer token (never passed on the command line, where `ps` shows it). The token is sent over plain `http://` only
--- to a loopback host.
---
--- `--timeout` bounds each HTTP request, or a program's whole run; when a program ends, its process group ends with
--- it. An action word starting with `-` is read as an option. A server written with [`cosmic.mcp.server`] serves
--- either way through [`McpServer.Instance.main`].
---
--- The actions are:
--- - `discover`: what the server is.
--- - `tools`, `resources`, `templates`, `prompts`: each list, across all its pages.
--- - `call <tool> [json]`: call a tool with arguments as a JSON object.
--- - `read <uri>`: read a resource.
--- - `prompt <name> [json]`: fill a prompt with arguments as a JSON object of strings.
---
--- Each action prints the protocol's own JSON for the result, such as a tool's result as the server sends it for
--- `tools/call`.
---
--- Like `cosmic json`, it prints no summary. Exit codes: 0 for success, 1 for a tool result that is an error, 2 for a
--- refused command line, and 5 for a server that failed or refused or for a failed write. Errors go to standard error
--- as `cosmic: mcp: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.mcp")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Json = require("cosmic.json")
local McpClient = require("cosmic.mcp.client")
local McpJson = require("cosmic.mcp.json")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
local Url = require("cosmic.url")
local String = require("cosmic.string")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic mcp` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- An environment variable's value, nil when it is not set.
    env: function(name: string): string?
  end
end

--- How many words each action takes after its name: the least and the most.
local ACTIONS <const>: {string: {integer}} = {
  discover = { 0, 0 }, tools = { 0, 0 }, resources = { 0, 0 }, templates = { 0, 0 }, prompts = { 0, 0 },
  call = { 1, 2 }, read = { 1, 1 }, prompt = { 1, 2 },
}

--- What the command line asks for.
local record Request
  action: string
  words: {string}
  --- The arguments for `call` and `prompt`, empty when the line gives none. Every value is a string for `prompt`.
  mut args: {string: Json.Value}
  url?: string
  token_env?: string
  mut timeout_ns: integer
  mut program?: {string}
end

--- Returns the slot of the server's program in `argv` (the verb is at slot 1): the word after the first `--`, or nil
--- when there is none. The words from that slot on belong to the program.
function verb.program_slot(argv: {string}): integer?
  return assert(assert(assert(Verb.subcommands)["tools"]).rest)(argv, 2)
end

--- Returns the request for `action` from `parsed`, or nil and why it is refused.
local function arguments(action: string, parsed: Flags.Parsed): Request?, string
  local words = parsed.words
  local counts = assert(ACTIONS[action], "each action says how many words it takes")
  local least, most = assert(counts[1]), assert(counts[2])
  if #words < least or #words > most then
    local wanted = if least == most then String.counted(least, "word") else
      ("%d or %s"):format(least, String.counted(most, "word")) end
    return nil, action .. " takes " .. wanted .. " after it, not " .. tostring(#words)
  end
  local request: Request = { action = action, words = words, args = {}, url = parsed.values["--url"],
    token_env = parsed.values["--token-env"], timeout_ns = Clock.seconds(30) }
  local timeout = parsed.values["--timeout"]
  if timeout ~= nil then
    local seconds = tonumber(timeout)
    if seconds == nil or not timeout:match("^%d+%.?%d*$") or seconds <= 0 or seconds > 86400 then
      return nil, "--timeout takes seconds, above 0 and at most 86400, not " .. bare.shown(timeout)
    end
    request.timeout_ns = Clock.seconds(seconds)
  end
  local program = parsed.rest or {}
  if #program > 0 then request.program = program end
  local url = request.url
  if url ~= nil and url:match("^%a[%w+.-]*://[^/?#]*@") ~= nil then
    return nil, "--url holds credentials, which an error would print: pass the token with --token-env"
  end
  if request.url ~= nil and request.program ~= nil then
    return nil, "--url and a program are two servers: give one"
  elseif request.url == nil and request.program == nil then
    return nil, "name the server: --url URL, or a program after --"
  elseif request.token_env ~= nil and request.url == nil then
    return nil, "--token-env is for --url"
  end
  -- Read here, so that a bad one is refused before a server is started.
  local given = if action == "call" or action == "prompt" then words[2] else nil end
  if given ~= nil then
    local args, why = Json.decode_object(given)
    if args == nil then return nil, "the arguments must be a JSON object: " .. tostring(why) end
    for k, v in pairs(args) do
      if action == "prompt" and not v is string then
        return nil, "the prompt's argument " .. k .. " must be a string"
      end
    end
    request.args = args
  end
  return request, ""
end

--- Returns the session `request` names, or nil and a failure.
local function session_of(to: verb.Io, request: Request): (McpClient.Session) | (nil, Failure)
  local url = request.url
  if url ~= nil then
    local headers: mut {string: string} = {}
    local name = request.token_env
    if name ~= nil then
      local parts, unread = Url.parse(url)
      if parts == nil then return nil, Failure.new("--url " .. unread.message) end
      if parts.scheme == "http" and not Net.loopback(parts.host) then
        return nil, Failure.new("--token-env sends the token in the clear over http:// to " .. parts.host ..
            ": use https://, or a loopback host")
      end
      local token = to.env(name)
      if token == nil or token == "" then
        return nil, Failure.new("--token-env " .. name .. ": $" .. name .. " is not set")
      end
      headers["Authorization"] = "Bearer " .. token
    end
    return McpClient.http(url, { timeout_ns = request.timeout_ns, headers = headers })
  end
  local program = assert(request.program)
  local argv: mut {string} = {}
  local env: mut {string: string} = Env.all()
  local fds: mut {integer: integer | string} = {}
  local first = assert(program[1])
  if first:match("%.tl$") ~= nil or (first:find("/", 1, true) ~= nil and
      require("internal.build.program_folder").main_of(first) ~= nil) then
    local relaunch, _ = Proc.relaunch()
    if relaunch ~= nil then
      for _, word in ipairs(relaunch.argv) do
        argv[#argv + 1] = word
      end
      for k, v in pairs(relaunch.env) do
        env[k] = v
      end
      for number, fd in pairs(relaunch.fds) do
        fds[number] = fd
      end
    else
      local exe, why = Proc.executable()
      if exe == nil then
        return nil, Failure.new("finding this program to run " .. first .. ": " .. tostring(why))
      end
      argv[1] = exe
    end
  end
  local interpreted = #argv > 0
  for _, word in ipairs(program) do
    argv[#argv + 1] = word
  end
  -- Child refuses an empty name, which [`Proc.find`] raises for.
  if not interpreted and first ~= "" then
    local found, absent = Proc.find(first)
    if found == nil then
      return nil, Failure.new("no program " .. first .. " to run on the PATH: " .. tostring(absent))
    end
    argv[1] = found
  end
  return McpClient.spawn(argv, { env = env, fds = fds, stderr = "inherit", process_group = true,
    timeout_ns = request.timeout_ns })
end

--- Runs `request`'s action on `session`. Returns the JSON to print and whether it is a tool error, or nil and a
--- failure.
local function asked(session: McpClient.Session, request: Request): (Json.Value, boolean) | (nil, Failure)
  local action, words = request.action, request.words
  if action == "discover" then
    local d, why = session:discover()
    if d == nil then return nil, why end
    return McpJson.discovery(d), false
  elseif action == "tools" then
    local tools, why = session:tools()
    if tools == nil then return nil, why end
    return McpJson.list(tools, McpJson.tool), false
  elseif action == "resources" then
    local resources, why = session:resources()
    if resources == nil then return nil, why end
    return McpJson.list(resources, McpJson.resource), false
  elseif action == "templates" then
    local templates, why = session:templates()
    if templates == nil then return nil, why end
    return McpJson.list(templates, McpJson.template), false
  elseif action == "prompts" then
    local prompts, why = session:prompts()
    if prompts == nil then return nil, why end
    return McpJson.list(prompts, McpJson.prompt), false
  elseif action == "read" then
    local contents, why = session:read(assert(words[1]))
    if contents == nil then return nil, why end
    return McpJson.list(contents, McpJson.contents), false
  elseif action == "call" then
    local result, why = session:call(assert(words[1]), request.args)
    if result == nil then return nil, why end
    return McpJson.tool_result(result), result.isError == true
  end
  local args: mut {string: string} = {}
  for k, v in pairs(request.args) do
    if v is string then args[k] = v end
  end
  local result, why = session:prompt(assert(words[1]), args)
  if result == nil then return nil, why end
  return McpJson.prompt_result(result), false
end

local standard: verb.Io = { out = bare.out, err = bare.err, env = Env.get }

--- Runs the action Flags.dispatch parsed (`read`), asks the server, and prints its response. Returns the exit code: 0
--- for success, 1 for a tool error, 2 for a refused command line, or 5 for a server that failed or refused or for a
--- failed write.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("mcp", to.err)
  local action = assert(read.path[1], "mcp runs an action alone")
  local request, trouble = arguments(action, read.line)
  if request == nil then
    return Flags.refuser(Verb, "cosmic mcp", complain)(trouble, action)
  end
  local session, failed = session_of(to, request)
  if session == nil then
    complain((tostring(failed):gsub("^mcp: ", "")))
    return bare.undone
  end
  local value, flag_or_why = asked(session, request)
  local closed, close_why = session:close()
  if value == nil then
    local why = tostring(flag_or_why):gsub("^mcp: ", "")
    -- A refused request's reason ends with its status ([`McpClient.http`]), in brackets after the server's own words.
    if request.url ~= nil and request.token_env == nil and why:find("HTTP 401%)?$") ~= nil then
      why = why .. "; the server requires a token: put it in an environment variable and name it with --token-env"
    end
    complain(why)
    if not closed then complain((tostring(close_why):gsub("^mcp: ", ""))) end
    return bare.undone
  end
  local tool_error = flag_or_why == true
  local written = bare.print_json(to.out, complain, value)
  if written ~= bare.ok then return written end
  if not closed then
    complain(tostring(close_why))
    return bare.undone
  end
  return if tool_error then bare.failed else bare.ok end
end

--- Runs `cosmic mcp <action> ...` and returns the exit code, as [`run_read`] describes. `argv` is the command line,
--- with `mcp` at slot 1. `io` controls output and environment reads, defaulting to the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("mcp", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `mcp` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree, so it is never stale-checked.
verb.spec = {
  name = "mcp",
  guide = "more quick tools",
  tests = { "cmd.cosmic.mcp_test", "cmd.cosmic.mcp_tool_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  program_slot = verb.program_slot,
  exits = "`mcp` prints the server's reply as one line of JSON, and nothing after; it exits 0 when it gets a reply, 1 when a tool returns an error, 2 when it refuses its command line, and 5 when the server fails or refuses or a write fails.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/mcp_test.tl)",
}

return verb
