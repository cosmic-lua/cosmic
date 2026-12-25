--- `cosmic agent worker`: the process that runs cosmic agent's `run` tool. The agent starts one a session, under the
--- sandbox its tools are held to, when the model first calls `run`, and sends it one snippet of Teal after another. It
--- checks each with a checker that lives as long as it does ([`Pipeline.kept_alone`]), so what a snippet lowers of the
--- standard library is not lowered again for the next, and runs the snippet only where the checker passes it: a snippet
--- is checked as `cosmic -e` checks a chunk, and reaches only `cosmic.*`.
---
--- It reads requests, one JSON object a line, on standard input, and responds to each with one response line on standard output:
---
---     {"id":1,"code":"print(1)"}
---     {"id":1,"ok":true,"output":"1\n"}
---
--- A response line holds the request's `id` and one of:
---
---     "refused": ["run.tl:1:7: ..."]   the checker's lines; the snippet did not run
---     "ok": true, "output": "..."      it ran: what it wrote to standard output and
---                                      standard error, together; "value", the JSON
---                                      of what it returned, where it returned one
---     "ok": false, "output", "error"   it raised `error`, after writing `output`
---     "error": "..."                   the request could not be read
---
--- Where the checker refuses a snippet and its errors have rewrites ([`lang.rewrite`]), the response holds "fixed":
--- `["run.tl:2:12: concat_type: `n` -> `tostring(n)`"]`. The rewritten snippet runs where the checker passes it; where it
--- does not, "refused" holds the errors it has left.
---
--- A response of a snippet that ran may hold "changes", where it changed a file through Host.edit or Host.write:
--- `[{"path":"a.md","edits":[{"old":"...","new":"..."}]}, {"path":"b.md","lines":2}, {"more":3}]`, each text the
--- lines it changes with one of context, cut to 4KB, the whole at most 64KB, and "more" the count past that.
---
--- "output" is at most 64KB, its last part, as UTF-8 (a byte that begins no character is U+FFFD), and "cut": true
--- says where more was written; "value" is at most 64KB of JSON, and a note where it is more. A snippet sets no
--- global, which the checker refuses; what it keeps for the next it writes to a file. It ends at the end of standard
--- input.
---
--- While a snippet runs, each call it makes of the agent ([`cosmic.agent.host`]) goes out as a line too, the request's
--- `id` beside `call`, `call_id` and `args`, and the snippet waits for the line in with that `call_id`:
--- `{"call_id":1,"reply":...}`, or `{"call_id":1,"failed":"..."}`.
---
--- A snippet that requires `mcp.<server>` gets the module of that MCP server's tools ([`cosmic.agent.mcp_module`]): at
--- the first snippet that requires it, the worker asks the agent for the server's tools, and the checker reads the
--- module's types from then on. A server whose tools cannot be listed refuses the snippet.

local Defer = require("cosmic.defer")
local Driver = require("internal.build.driver")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Host = require("cosmic.agent.host")
local Json = require("cosmic.json")
local McpModule = require("cosmic.agent.mcp_module")
local Nearby = require("internal.build.chunk_requires")
local Pipeline = require("internal.build.pipeline")
local Rewrite = require("lang.rewrite")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Worker = require("cosmic.agent.worker")
local Sandbox = require("cosmic.sandbox")
local Store = require("cosmic.store")
local StandardText = require("internal.build.standard_text")
local String = require("cosmic.string")
local standalone = require("internal.build.standalone")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")
local LibraryNames = require("internal.cosmic.library_names")

local record worker
  --- `cosmic agent worker`: responds to requests on standard input until it ends. 0 at its end, 5 where it could not start.
  --- `modules` is what a snippet may load code from ([`Worker.Options`] `modules`), [`Worker.MODULES`] where nil.
  --- What its sandbox holds read-only, each path a request's `held` names, is told as held where a write there is
  --- refused ([`Policy.held_why`]).
  main: function(modules?: {string}): integer
end

--- A response line, as it is sent.
local type Answer = {string: Json.Value}

--- Where a snippet's output goes while it runs.
local record Capture
  --- Runs `f` with descriptors 1 and 2 pointed at the agent's output pipe, between the marks of the request `id`
  --- ([`Worker.mark`]): what `f` returns.
  run: function(Capture, id: integer, f: function(): Answer): Answer
end

--- The most bytes of the JSON of what a snippet returned a response line holds: well within the line of 1MB the agent reads a
--- response line in, escaped.
local MAX_OUTPUT <const> = Worker.OUTPUT_BYTES

--- The name each snippet is checked and run as.
local SNIPPET <const> = "run.tl"

--- The most rounds of the checker's rewrites a refused snippet is given ([`lang.rewrite`]).
local ROUNDS <const> = 4

--- The most bytes of an error, or of the checker's lines, a response line holds: more tells a reader nothing, and the
--- agent ends a worker whose line is over the 1MB it reads.
local MAX_TOLD <const> = 16 * 1024

--- `text`, or its start and how long it was where it is over MAX_TOLD.
local function told_within(text: string): string
  if #text <= MAX_TOLD then return text end
  return String.cut(text, MAX_TOLD) .. "... (cut: " .. String.counted(#text, "byte") .. " in all)"
end

--- `lines` as a response line holds them: as many as MAX_TOLD has room for, the first of them at least, and how many
--- more there were.
local function lines_within(lines: {string}): Json.Value
  local out: mut {Json.Value} = {}
  local spent = 0
  for i, line in ipairs(lines) do
    if i > 1 and spent + #line > MAX_TOLD then
      out[#out + 1] = "(" .. String.counted(#lines - i + 1, "more line") .. ")"
      break
    end
    spent = spent + #line
    out[#out + 1] = told_within(line)
  end
  return Json.array(out)
end

local function failed(id: Json.Value, why: string): Answer
  return { id = id, error = told_within(why) }
end

--- What `value`, of a snippet, prints as. Its `__tostring` is the snippet's own code: one that raises ends no worker.
local function text_of(value: any): string
  local ok, text = pcall(tostring, value)
  if not ok then return "(a " .. type(value) .. " whose __tostring raised an error)" end
  return String.as_utf8(text)
end

--- What a snippet returned, as a response line holds it: its JSON where that is within MAX_OUTPUT, else its text, cut.
local function value_of(value: any): Json.Value
  if type(value) == "function" then
    return "a function, which was not called: a snippet's own lines run, with no `return function` around them"
  end
  local text, _ = Json.encode_any(value)
  if text ~= nil and #text <= MAX_OUTPUT then
    local decoded, _ = Json.decode(text, { null_value = Json.null })
    if decoded ~= nil then return decoded end
  end
  if text ~= nil and #text > MAX_OUTPUT then
    return "(" .. String.counted(#text, "byte") .. " of JSON, more than an answer holds: write it to a file)"
  end
  return Worker.tail(text_of(value))
end

--- The lines between the worker and the agent: the requests and the replies to calls come in on `input`, a line each,
--- and the response lines and calls go out on `out`.
local record Channel
  input: integer
  out: integer
  --- What was read of `input` past the last line taken.
  mut pending: string
  --- The id of the request whose snippet runs, which each of its calls carries.
  mut id: Json.Value
  --- The id the next call is sent with, which its reply carries.
  mut next_call: integer
  --- The replies read for calls that wait, by their call's id; one for a call that was cancelled stays until the next
  --- request.
  mut replies: mut {integer: {string: Json.Value}}
  --- Whether a call reads the input for all that wait: one reads at a time.
  mut reading: boolean
  --- Why the input can be read no more, once it cannot.
  mut ended?: string
  --- What the calls that wait wait on, in tasks of a run ([`Poll.notifier`]): nil once none waits, so that each run
  --- makes its own.
  mut arrived?: Poll.Notifier
  --- How many calls wait for their replies.
  mut waiting: integer
  --- The files the request's snippet changed through Host.edit and Host.write, in order.
  mut changes: mut {Host.Change}
end

-- The most bytes of an edit's old or new text an answer carries, once the lines both begin and end with are trimmed:
-- the agent shows a few lines of each.
local CHANGE_BYTES <const> = 4096

-- The most bytes of changes an answer carries: past them, a change is only counted, so the line stays far below the
-- 1MB the agent reads.
local CHANGES_BYTES <const> = 64 * 1024

--- The lines of `text`, split at each newline: "a\n" is "a" and "".
local function lines_in(text: string): {string}
  local out: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = line
  end
  return out
end

--- `old` and `new` with the lines both begin and end with taken off, but one of each kept for context, each cut to
--- CHANGE_BYTES at a character's end, as UTF-8.
local function trimmed(old: string, new: string): (string, string)
  local a, b = lines_in(old), lines_in(new)
  local head = 0
  while head < #a and head < #b and a[head + 1] == b[head + 1] do head = head + 1 end
  local tail = 0
  while tail < #a - head and tail < #b - head and a[#a - tail] == b[#b - tail] do
    tail = tail + 1
  end
  local from = math.max(head, 1)
  local function part(lines: {string}): string
    local kept: mut {string} = {}
    for i = from, math.min(#lines - tail + 1, #lines) do
      kept[#kept + 1] = lines[i]!
    end
    return String.cut(String.as_utf8(table.concat(kept, "\n")), CHANGE_BYTES)
  end
  return part(a), part(b)
end

--- `changes` as JSON for the answer: `{path, edits = {{old, new}}}` or `{path, lines}`, each text [`trimmed`], the
--- whole at most CHANGES_BYTES, and `{more = n}` last for the n past it.
local function changes_of(changes: {Host.Change}): Json.Value
  local out: mut {Json.Value} = {}
  local spent, more = 0, 0
  for _, c in ipairs(changes) do
    local path = String.as_utf8(c.path)
    local edits = c.edits
    local size = #path + 32
    local entry: Json.Value
    if edits ~= nil then
      local list: mut {Json.Value} = {}
      for _, r in ipairs(edits) do
        local old, new = trimmed(r.old, r.new)
        size = size + #old + #new + 32
        list[#list + 1] = { old = old, new = new }
      end
      entry = { path = path, edits = Json.array(list) }
    else
      entry = { path = path, lines = c.lines or 0 }
    end
    if spent + size > CHANGES_BYTES then
      more = more + 1
    else
      spent = spent + size
      out[#out + 1] = entry
    end
  end
  if more > 0 then out[#out + 1] = { more = more } end
  return Json.array(out)
end

--- The most bytes of a call's line: well within the line of 1MB the agent reads.
local MAX_CALL <const> = 512 * 1024

--- The next line of `channel`'s input, nil at its end.
local function line_of(channel: Channel): string?
  while true do
    local nl = channel.pending:find("\n", 1, true)
    if nl ~= nil then
      local line = channel.pending:sub(1, nl - 1)
      channel.pending = channel.pending:sub(nl + 1)
      return line
    end
    local chunk, _ = Fs.from_fd(channel.input):read(65536)
    if chunk == nil or chunk == false then return nil end
    channel.pending = channel.pending .. chunk
  end
end

--- The reply to the call `call` on `channel`, or why there is none. One waiting call reads the input at a time, and
--- hands each reply it reads to the call it is for; in a task of a run ([`Poll.run`]) it waits for the input as a
--- task, so the other tasks send their calls meanwhile, and those wait to be woken.
local function reply_of(channel: Channel, call: integer): ({string: Json.Value}) | (nil, string)
  while true do
    local got = channel.replies[call]
    if got ~= nil then
      channel.replies[call] = nil
      return got
    end
    local ended = channel.ended
    if ended ~= nil then return nil, ended end
    local arrived = channel.arrived
    if channel.reading and arrived ~= nil then
      local woken, why = arrived:wait()
      if not woken then return nil, tostring(why) end
    else
      channel.reading = true
      -- However the read ends, a task closed as it waits included, the next that waits reads.
      local _ <close> = Defer.new(function()
        channel.reading = false
        if arrived ~= nil then arrived:notify_all() end
      end)
      -- In a task, each read waits for the input as a task, so that a long reply stalls no other task.
      if Poll.in_task() then
        while channel.pending:find("\n", 1, true) == nil do
          local ready, why = Poll.readable(channel.input)
          if not ready then return nil, tostring(why) end
          local chunk, _ = Fs.from_fd(channel.input):read(65536)
          if chunk == nil or chunk == false then break end
          channel.pending = channel.pending .. chunk
        end
      end
      local line = line_of(channel)
      if line == nil then
        channel.ended = "the agent ended"
      else
        local reply, reply_why = Json.decode_object(line, { null_value = Json.null })
        local id = if reply ~= nil then reply["call_id"] else nil end
        if reply == nil or not (id is integer) then
          channel.ended = "the agent's reply is no JSON object of a call's id: " .. tostring(reply_why)
        else
          channel.replies[id] = reply
        end
      end
    end
  end
end

--- How a snippet's calls ([`cosmic.agent.host`]) reach the agent on `channel`: a line `{"id":1,"call":"history",
--- "call_id":1,"args":{...}}` out, and the reply, `{"call_id":1,"reply":...}` or `{"call_id":1,"failed":"..."}`, in.
--- Calls made from tasks of one run ([`Poll.run`]) are out at once, and the agent replies to each as it can.
local function transport_of(channel: Channel): Host.Transport
  return function(name: string, args: Json.Value): (Json.Value) | (nil, Failure)
    local call = channel.next_call
    channel.next_call = call + 1
    local text, why = Json.encode({ id = channel.id, call = name, call_id = call, args = args })
    if text == nil then return nil, Failure.new("host: " .. name .. ": " .. tostring(why)) end
    if #text > MAX_CALL then
      return nil, Failure.new("host: " .. name .. ": the call is " .. String.counted(#text, "byte") ..
          ", more than the " .. String.counted(MAX_CALL, "byte") .. " a call may be")
    end
    local sent, _ = Fs.from_fd(channel.out):write(text .. "\n")
    if not sent then
      return nil, Failure.new("host: " .. name .. ": the agent cannot be reached")
    end
    if Poll.in_task() and channel.arrived == nil then channel.arrived = Poll.notifier() end
    channel.waiting = channel.waiting + 1
    -- Run too where the call's task is closed as it waits (another task of its run raised), so the next run finds none.
    local _ <close> = Defer.new(function()
      channel.waiting = channel.waiting - 1
      if channel.waiting == 0 then channel.arrived = nil end
    end)
    local reply, reply_why = reply_of(channel, call)
    if reply == nil then return nil, Failure.new("host: " .. name .. ": " .. reply_why) end
    local trouble = reply["failed"]
    if trouble ~= nil then
      return nil, Failure.new("host: " .. name .. ": " .. tostring(trouble))
    end
    local value = reply["reply"]
    if value == nil then return Json.null end
    return value
  end
end

--- The module of each MCP server a snippet required, by its name ("mcp.notes"): the Teal the checker reads of it, and
--- the table `require` returns.
local record Modules
  teal: mut {string: string}
  values: mut {string: {string: Call}}
end

--- What a snippet may load code from, and the checker that knows what it loaded.
local record Loading
  --- Whether it may require the standard library's modules (`cosmic.*`).
  cosmic: boolean
  --- The trees whose modules it may require ([`internal.build.chunk_requires`]).
  roots: {string}
  --- The modules of those trees the checker read, by module ([`Pipeline.Options.nearby`]).
  found: mut {string: Pipeline.Nearby}
  --- The MCP servers' modules and the standard library, without the trees: what [`Host.check`] reads beside trees of
  --- its own, so its reads leave `found` as the snippets' checker left it.
  carried: Driver.Provider
  options: Pipeline.Options
  mut kept: Pipeline.Kept
end

--- A function of an MCP server's module, as it runs: what the snippet's checker reads as the tool's own types.
local type Call = function(arguments?: {string: Json.Value}): Json.Value

--- `result` as the table a snippet reads as a [`Host.Result`].
local function result_value(result: Host.Result): Json.Value
  local content: mut {Json.Value} = {}
  for i, block in ipairs(result.content) do
    content[i] = block
  end
  local out: mut {string: Json.Value} = { text = result.text, content = Json.array(content) }
  local structured = result.structured
  if structured ~= nil then out["structured"] = structured end
  return out
end

--- `arguments` as `input`, a tool's schema, says to send them ([`McpModule.shaped`]).
local function sent_as(input: {string: Json.Value}, arguments?: {string: Json.Value}): {string: Json.Value}?
  if arguments == nil then return nil end
  return Json.object_of(McpModule.shaped(input, arguments)) or arguments
end

--- The table of the functions of `made`, each calling its tool of `server`.
local function value_of_module(server: string, made: McpModule.Made): {string: Call}
  local out: mut {string: Call} = {}
  for _, f in ipairs(made.functions) do
    local tool, input = f.tool, f.input
    if f.structured then
      out[f.name] = function(arguments?: {string: Json.Value}): Json.Value
        return Host.structured(server, tool, sent_as(input, arguments))
      end
    else
      out[f.name] = function(arguments?: {string: Json.Value}): Json.Value
        local result: Host.Result = { text = "", content = {} }
        local ok, why = pcall(function()
          result = Host.tool(server, tool, sent_as(input, arguments))
        end)
        -- Raised again, the failure names the snippet's line, not this file's.
        if not ok then error((tostring(why):gsub("^[^:\n]+:%d+: ", "")), 2) end
        return result_value(result)
      end
    end
  end
  return out
end

--- Makes the module of each MCP server `code` requires that `modules` lacks ([`cosmic.agent.mcp_module`]), of the tools
--- the server lists now, so the snippet's `require` returns it. Returns nil, or the line of why a server's could not be made, which
--- refuses the snippet.
local function provide(modules: Modules, code: string): string?
  if code:find("mcp.", 1, true) == nil then return nil end
  local read, _ = Pipeline.requires(SNIPPET, code)
  local required = read
  if required == nil then
    -- The parser refuses the text, which a rewrite may mend ([`checked_fixed`]): what looks like a require is one.
    local found: mut {string} = {}
    for module in code:gmatch("require%s*%(?%s*[\"'](mcp%.[%w_]+)[\"']") do
      found[#found + 1] = module
    end
    required = found
  end
  for _, module in ipairs(required) do
    local server = module:match("^mcp%.([%w_]+)$")
    if server ~= nil and modules.teal[module] == nil then
      local tools: {{string: Json.Value}} = {}
      local listed, why = pcall(function() tools = Host.tools(server) end)
      if not listed then
        return SNIPPET .. ": require(" .. Json.quote(module) .. "): " .. (tostring(why):gsub("^[^:\n]+:%d+: ", ""))
      end
      local made = McpModule.made(server, tools)
      modules.teal[module] = made.checked
      modules.values[module] = value_of_module(server, made)
    end
  end
  return nil
end

--- The modules a snippet may use with no require that are the agent's own, each by the name it is given (the standard
--- library's, `Fs` and `Json` among them, are bound by the checker: [`Pipeline.implied`]): where a snippet reads a field of one
--- ([`Host.edit`], [`Fs.read`]), the require goes before its first line, on that line, so the lines the checker tells of
--- stay the snippet's own. Fs and Shell, a snippet's file calls, are bound so even where it may load no other module of
--- the standard library (`--modules none`); where it may, the checker binds them as it binds the rest. They write,
--- rename and remove files too, within what the sandbox lets a snippet write, as Host.write does, but tell the agent
--- no change.
local PRELUDE <const>: {{string}} = { { "Host", "cosmic.agent.host" }, { "Fs", "cosmic.fs" }, { "Shell", "cosmic.shell" } }

--- The modules a snippet may require whatever its modules: the agent's own, and those it reads files with.
local ALWAYS <const>: {string: boolean} = { ["cosmic.agent.host"] = true, ["cosmic.fs"] = true, ["cosmic.shell"] = true }

--- Whether `code` binds `name` itself, as a local (`local Json = ...`, `local A, Json = ...`) or a local function.
local function binds(code: string, name: string): boolean
  for names in code:gmatch("%f[%w_]local%s+([%w_,%s]-)%s*[=<:\n]") do
    if (", " .. names .. ","):find("[,%s]" .. name .. "%s*,") ~= nil then return true end
  end
  return code:find("%f[%w_]local%s+function%s+" .. name .. "%f[^%w_]") ~= nil
end

--- The requires of each [`PRELUDE`] module `code` reads a field of and does not bind itself (each it reads, where
--- `whole`), on one line: "" where it reads none.
local function prelude_of(code: string, whole?: boolean, cosmic?: boolean): string
  local bound: mut {string} = {}
  for _, entry in ipairs(PRELUDE) do
    local name, module = entry[1] or "", entry[2] or ""
    -- Host is the agent's own; Fs and Shell are bound here only where the checker binds no module of the standard
    -- library.
    local let = name == "Host" or cosmic == false
    if let and code:find("%f[%w_]" .. name .. "%s*[%.:]") ~= nil and (whole == true or not binds(code, name)) then
      bound[#bound + 1] = "local " .. name .. " = require(\"" .. module .. "\") "
    end
  end
  -- A snippet that begins with `(`, past a comment even, would be read as a call of the last require: `do end` ends
  -- the prelude first.
  if #bound > 0 then bound[#bound + 1] = "do end " end
  return table.concat(bound)
end

--- What `kept` made of `code` and its prelude ([`prelude_of`]). Where the snippet binds a name of the prelude itself,
--- the prelude without it, else the whole one, else the refusal of the first. Otherwise, where that is refused and the
--- snippet alone is not, the snippet alone; where both are, the refusal of the one with the prelude, unless it tells
--- of a name the prelude declares (`declared at 1:C`, C within the prelude). A refusal is told at the snippet's own places.
local function snippet_check(kept: Pipeline.Kept, code: string, cosmic: boolean): Pipeline.Alone
  local prelude = prelude_of(code, false, cosmic)
  local whole = prelude_of(code, true, cosmic)
  -- [`binds`] reads no comment or string apart: where it takes one for a binding and the snippet is refused for it,
  -- the whole prelude is tried.
  if whole ~= prelude then
    local fewer = kept:check(prelude .. code, not cosmic)
    if fewer.code ~= nil then return fewer end
    local all = kept:check(whole .. code, not cosmic)
    if all.code ~= nil then return all end
    return Pipeline.moved_back(fewer, SNIPPET, 1, 0, #prelude)
  end
  if prelude == "" then return kept:check(code, not cosmic) end
  local made = kept:check(prelude .. code, not cosmic)
  if made.code ~= nil then return made end
  local alone = kept:check(code, not cosmic)
  if alone.code ~= nil then return alone end
  for _, line in ipairs(made.lines) do
    for column in line:gmatch("declared at 1:(%d+)") do
      local at = math.tointeger(tonumber(column)) or 0
      if at <= #prelude then return alone end
    end
  end
  return Pipeline.moved_back(made, SNIPPET, 1, 0, #prelude)
end

--- What `kept` made of `code` ([`snippet_check`]), and, where it refused the snippet and the checker's rewrites of
--- its errors ([`lang.rewrite`]) change it, what it made of the rewritten one and the lines that tell what they
--- changed. The model is told them either way: a rewritten snippet the checker passes runs, and one it still refuses is
--- told with the errors the rewrites leave, so that the next snippet need not put right what they did. A rewrite adds no
--- line, so a line of what is left is the line of the snippet as written.
local function checked_fixed(kept: Pipeline.Kept, code: string, cosmic: boolean): Pipeline.Alone, {string}
  local rewritten = Rewrite.fixed(code, function(text: string): Pipeline.Alone
    return snippet_check(kept, text, cosmic)
  end, function(checked: Pipeline.Alone): {Rewrite.Edit}
    return if checked.code ~= nil then {} else checked.edits or {} end
  end, ROUNDS)
  return rewritten.checked, Rewrite.told(SNIPPET, rewritten.made)
end

--- Whether `line` is a reply to a call, not a request: an object with a `call_id` and no `code` at its top. A reply
--- may hold either word deeper in its value (a column named `code`), so the line is decoded, not searched.
local function stale(line: string): boolean
  if line:find("\"call_id\"", 1, true) == nil then return false end
  local message, _ = Json.decode_object(line)
  return message ~= nil and message["call_id"] ~= nil and message["code"] == nil
end

--- Whether a snippet loading as `loading` says may require `name`: Host, Fs, Shell and an MCP server's module always,
--- any other module of the standard library (`cosmic.*`, `internal.cosmic.*`) where it may load it, and a module of one of its trees.
local function may_require(loading: Loading, name: string): boolean
  if ALWAYS[name] == true or name:find("^mcp%.[%w_]+$") ~= nil then return true end
  if name == "cosmic" or LibraryNames.has(name) then return loading.cosmic end
  return #loading.roots > 0 and Nearby.find(loading.roots, name) ~= nil
end

--- What snippets may load code from, as a refusal says it.
local function loads_of(loading: Loading): string
  local words: mut {string} = { "Host", "Fs", "Shell", "the MCP servers' modules" }
  if loading.cosmic then words[#words + 1] = "the standard library (cosmic.*)" end
  for _, root in ipairs(loading.roots) do
    words[#words + 1] = "the modules of " .. (if root == "." then "the working directory" else root end)
  end
  return table.concat(words, ", ")
end

--- The trees snippets may load modules of, as a refusal says them.
local function loads_of_trees(loading: Loading): string
  local words: mut {string} = {}
  for _, root in ipairs(loading.roots) do
    words[#words + 1] = if root == "." then "the working directory" else root end
  end
  return table.concat(words, " or ")
end

--- What a refusal of a missing module adds for each of `loading`'s trees this worker cannot list: one the sandbox
--- does not grant reads as holding no module at all, which is not what is wrong. The working directory is always
--- granted, so a tree in it that cannot be read is held back by its own mode, and no --grant is named for it.
local function unreadable_trees(loading: Loading): string
  local words: mut {string} = {}
  local here, _ = Fs.absolute(".")
  for _, root in ipairs(loading.roots) do
    local listed, why = Fs.list(root)
    if listed == nil then
      local at, _ = Fs.absolute(root)
      local inside = here ~= nil and at ~= nil and (at == here or at:sub(1, #here + 1) == here .. "/")
      words[#words + 1] = "; " .. (if root == "." then "the working directory" else root end) ..
        " cannot be read here (" .. tostring(why) .. ")" ..
        (if inside then "" else ": grant it with --grant " .. root .. ":r" end)
    end
  end
  return table.concat(words)
end

--- The lines refusing each module `code`, or a module of a tree it reaches, requires and `loading` lets it load none
--- of; {} where it lets each.
local function unloadable(loading: Loading, code: string): {string}
  local told: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local pending: mut {{string}} = { { SNIPPET, code } }
  while #pending > 0 do
    local item = assert(table.remove(pending))
    local file = assert(item[1])
    local required, _ = Pipeline.requires(file, assert(item[2]))
    for _, name in ipairs(required or {}) do
      if seen[file .. " " .. name] == nil then
        seen[file .. " " .. name] = true
        local tree_name = name ~= "cosmic" and not LibraryNames.has(name) and name:find("^mcp%.") == nil
        local mine = if tree_name and #loading.roots > 0 then Nearby.file(loading.roots, name) else nil end
        if not may_require(loading, name) and mine ~= nil then
          -- In cosmic's own checkout: Nearby.find leaves a module the binary carries to the binary.
          told[#told + 1] = file .. ": require(" .. Json.quote(name) .. "): " .. mine.file .. " is in the tree, but " ..
            "this binary carries a module of that name, which a snippet may not require; Host.check(" ..
            Json.quote(mine.file) .. ") checks the tree's file"
        elseif not may_require(loading, name) and tree_name and #loading.roots > 0 then
          local stem = name:gsub("%.", "/")
          told[#told + 1] = file .. ": require(" .. Json.quote(name) .. "): no module of that name: neither " .. stem ..
            ".tl nor " .. stem .. "/init.tl is in " .. loads_of_trees(loading) .. "; write it first, or check the name" ..
            unreadable_trees(loading)
        elseif not may_require(loading, name) then
          told[#told + 1] = file .. ": require(" .. Json.quote(name) .. "): a snippet here loads code only from " ..
            loads_of(loading) .. " (cosmic agent --modules)"
        elseif #loading.roots > 0 then
          local near = Nearby.find(loading.roots, name)
          if near ~= nil then pending[#pending + 1] = { near.file, near.text } end
        end
      end
    end
  end
  return told
end

--- A line for each `cosmic.*` module `code` requires whose file in one of `loading`'s trees (cosmic's own checkout)
--- differs from the copy this binary carries, which is the one a snippet is checked against and runs: a refusal that
--- reads the binary's copy says so, so an edit of the tree's file is not taken for one the snippet saw.
local function shadowed(loading: Loading, code: string): {string}
  local told: mut {string} = {}
  if #loading.roots == 0 or not loading.cosmic then return told end
  local required, _ = Pipeline.requires(SNIPPET, code)
  for _, name in ipairs(required or {}) do
    if name == "cosmic" or LibraryNames.has(name) then
      local mine = Nearby.file(loading.roots, name)
      -- The source the binary was built from, not the declarations the checker reads; a module it lacks has no copy.
      local carried = StandardText.source(name)
      if mine ~= nil and carried ~= nil and carried ~= mine.text then
        told[#told + 1] = SNIPPET .. ": require(" .. Json.quote(name) .. ") reads this binary's copy of " .. name ..
          ", not " .. mine.file .. ", which differs: a snippet runs the standard library the tool was built with; " ..
          "Host.check(" .. Json.quote(mine.file) .. ") checks a file against the tree's copy"
      end
    end
  end
  return told
end

--- A line for each file of a module that `made` refuses `code` for and that `code` names, as one that mends the file does:
--- the module is read before the snippet runs, so the mend has not been made.
local function read_before(made: Pipeline.Alone, code: string): {string}
  local told: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, one in ipairs(made.told) do
    local file = one.file
    if file ~= SNIPPET and seen[file] ~= true and code:find(file:match("[^/]*$") or file, 1, true) ~= nil then
      seen[file] = true
      told[#told + 1] = file .. " is checked as it was before this snippet, which did not run: where the snippet changes the " ..
        "file, make the change in a snippet that does not require the module, and require it in the next"
    end
  end
  return told
end

--- Makes `loading`'s checker anew where a module of its trees it read has changed on disk, or where `code` requires
--- one it has not read: a module the checker found missing before may be there now.
local function refresh(loading: Loading, code: string)
  if #loading.roots == 0 then return end
  local moved = Nearby.moved(loading.roots, loading.found)
  if not moved then
    local required, _ = Pipeline.requires(SNIPPET, code)
    for _, name in ipairs(required or {}) do
      if loading.found[name] == nil and Nearby.find(loading.roots, name) ~= nil then
        moved = true
      end
    end
  end
  if moved then
    for name in pairs(loading.found) do
      loading.found[name] = nil
    end
    loading.kept = Pipeline.kept_alone(SNIPPET, loading.options)
  end
end

--- What checks the Teal text of a file the snippet names ([`Host.check`]): the checker's lines, none where it
--- passes, the lines of each module of the trees it requires among them. It reads what a snippet may load, as `cosmic
--- fix` checks a file of a tree, so an unused name is refused, where a snippet's is not; a `_test.tl` file is checked
--- as a test. It reads the trees anew each time, into a map of its own, so the snippets' checker still sees what
--- changed since it read them. A file that passes is laid out as `cosmic fix` lays it out, since a check of its
--- tree refuses one that is not; the formatter is loaded at the first file.
local function checks_of(loading: Loading): Host.Checks
  return function(path: string, text: string): {string}
    local given = loading.options
    local found: mut {string: Pipeline.Nearby} = {}
    local near = Nearby.provider(loading.roots, found)
    local carried = loading.carried
    local trees = #loading.roots > 0
    -- The trees that are cosmic's own to this tool (it was built from them): there, as `cosmic fix` reads it, a
    -- `cosmic.*` module is read from the tree, so a file is checked against the stdlib it is beside, not the one built.
    local own = Nearby.own(loading.roots, Store.meta("built_from"))
    local strict: Pipeline.Options = { globals = given.globals, types = given.types, project = given.project,
      lax = false, contracts = true, nearby = found, standard = function(module: string): Driver.Source?
        -- Only the stdlib's names: the tree's other modules go through `near`, which records them as found.
        local stdlib = module == "cosmic" or LibraryNames.has(module)
        if #own > 0 and stdlib then
          local mine = Nearby.file(own, module)
          if mine ~= nil then return Driver.source(module, mine.file, mine.text, "tl") end
        end
        -- Any other module of the trees is the tree's file, as `cosmic fix` reads it, though the binary carries one of
        -- its name (a tree module of the checkout the tool was built from), which `near` leaves to the binary.
        -- An `mcp.*` module stays the server's, as a snippet runs it.
        local server = module:find("^mcp%.") ~= nil
        local mine = if trees and not stdlib and not server then Nearby.file(loading.roots, module) else nil end
        if mine ~= nil then
          found[module] = mine
          return Driver.source(module, mine.file, mine.text, "tl")
        end
        return carried(module) or (if trees then near(module) else nil end)
      end }
    local made = Pipeline.checked_alone(path, text, strict, path:sub(-8) == "_test.tl")
    if made.code ~= nil then
      require("internal.build.fix").format_file(path, text)
      return {}
    end
    -- A text whose grammar is refused may be told of that alone. The modules it uses and does not require are told with it:
    -- a snippet needs no such require, so the model forgets them in a file, and would learn of them a request later.
    local grammar = false
    for _, line in ipairs(made.told) do
      local problem = line.problem
      if line.file == path and problem ~= nil and problem.stage == "syntax" then grammar = true end
    end
    if not grammar then return made.lines end
    local wanted: mut {string} = {}
    for _, pair in ipairs(made.implicit or {}) do
      local name, module = assert(pair[1]), assert(pair[2])
      local line = "local " .. name .. " = require(\"" .. module .. "\")"
      if carried(module) ~= nil then
        wanted[#wanted + 1] = "`" .. line .. "`"
      end
    end
    if #wanted == 0 then return made.lines end
    local lines: mut {string} = {}
    for _, line in ipairs(made.lines) do
      lines[#lines + 1] = line
    end
    lines[#lines + 1] = path .. ": a file requires each cosmic.* module it uses: where it means these, add at its top " .. table.concat(wanted, ", ")
    return lines
  end
end

--- The error a write that the sandbox refuses gives: EROFS on Linux (30, with no name in [`cosmic.sys`]), whose root holds
--- a path read-only by its mount, and EPERM on macOS. EACCES is none: a file's own mode refuses a read by it too.
local REFUSED <const> = if Sandbox.on_macos() then sys.EPERM else 30 end

--- What `value`, which a snippet raised, says: where that is a file and why a write of it was refused, as a call of Fs
--- fails (`cosmic/x.tl: Read-only file system`), and the sandbox holds the file read-only beneath one of `held`, which
--- name holds it and the --grant that reopens it too, as Host.write says ([`Policy.held_why`]). A rename into or out of
--- what a mount holds fails as one between two file systems does, and still does under a grant of that name alone, so
--- what to do instead is said of each such rename.
local function raised(value: any, held: {string}): string
  local said = text_of(value)
  local why = Failure.system(REFUSED)
  local before, crosses: string?, boolean = nil, false
  for _, errno in ipairs({ REFUSED, sys.EXDEV }) do
    local ending = ": " .. sys.errno_message(errno)
    if said:sub(-#ending) == ending then
      before, crosses = said:sub(1, -#ending - 1), errno == sys.EXDEV
    end
  end
  if before == nil then return said end
  -- What stands before a path (`error("write: " .. why)`, which adds its line too) is no part of it, though a name may
  -- hold a colon, or the words of a rename: better no hint than that of another path.
  local from, to = before:match("^(.-): rename to (.*)$")
  local paths = { ((from or before):gsub("^.*: ", "")) }
  if to ~= nil then
    if to:find(": rename to ", 1, true) ~= nil then return said end
    paths = { paths[1]!, to }
  end
  -- The policy module is loaded only for a refused write; where it cannot be, the failure is told as it is.
  local copies = crosses and to ~= nil
  local ok, holds = pcall(function(): string
    local policy = require("cosmic.agent.policy")
    local told = ""
    for _, path in ipairs(paths) do
      local name = policy.held_why(".", path, why, held)
      if name ~= nil then
        if told:find(name, 1, true) == nil then told = told .. ": " .. name end
        -- What no grant reopens takes no copy either, and an --uncap lifts the hold, so the rename itself works.
        if name:find("running the agent with --grant ", 1, true) == nil then copies = false end
      end
    end
    return told
  end)
  if not ok then return said end
  if not copies then return said .. holds end
  -- One that names no hold may still be of a path no write reaches (/usr).
  return said .. holds .. (if holds == "" then ": no rename crosses mounts: where the sandbox lets you write both paths"
    else "; with a grant of one name alone, a rename into or out of it still fails" end) ..
    ": write the file at its new path and remove the old one"
end

--- The response line to the request `line` holds, checked by `kept` and run within `capture`, its calls sent on `channel`;
--- the MCP modules a snippet requires are made into `modules`, which `kept` reads.
local function answer_to(loading: Loading, modules: Modules, capture: Capture, channel: Channel, line: string): Answer
  local request, why = Json.decode_object(line)
  if request == nil then
    return failed(Json.null, "the request is no JSON object: " .. tostring(why))
  end
  local given = request["id"]
  local id: Json.Value = if given == nil then Json.null else given end
  local code = request["code"]
  if not (code is string) then return failed(id, "the request has no code") end
  channel.id = id
  -- Each request starts the calls' state anew: what a cancelled call or a closed task of the last one left goes.
  channel.replies, channel.reading, channel.arrived, channel.waiting = {}, false, nil, 0
  channel.changes = {}
  -- What the sandbox holds read-only, so a write refused there is told as held, and one a grant reopened is not.
  local held: mut {string} = {}
  local named, _ = Json.to_array(request["held"])
  for _, path in ipairs(named or {}) do
    if path is string then held[#held + 1] = path end
  end
  -- Connected anew for each request: a snippet that connects Host itself changes only its own run.
  Host.connect(transport_of(channel), function(change: Host.Change)
    channel.changes[#channel.changes + 1] = change
  end, checks_of(loading), held)
  local trouble = provide(modules, code)
  if trouble ~= nil then return { id = id, refused = lines_within({ trouble }) } end
  local refusals = unloadable(loading, code)
  if #refusals > 0 then return { id = id, refused = lines_within(refusals) } end
  refresh(loading, code)
  local made, fixed = checked_fixed(loading.kept, code, loading.cosmic)
  local lua = made.code
  if lua == nil then
    local lines: mut {string} = {}
    for _, said in ipairs(made.lines) do
      lines[#lines + 1] = said
    end
    for _, said in ipairs(shadowed(loading, code)) do
      lines[#lines + 1] = said
    end
    for _, said in ipairs(read_before(made, code)) do
      lines[#lines + 1] = said
    end
    local refusal: mut {string: Json.Value} = { id = id, refused = lines_within(lines) }
    if #fixed > 0 then refusal["fixed"] = lines_within(fixed) end
    return refusal
  end
  -- Each snippet gets tables of its own, so one that sets a function changes it for none after.
  local values: mut {string: {string: Call}} = {}
  for module, functions in pairs(modules.values) do
    local copy: mut {string: Call} = {}
    for name, call in pairs(functions) do
      copy[name] = call
    end
    values[module] = copy
  end
  local nearby: mut {string: standalone.Near} = {}
  for name, near_lua in pairs(made.nearby or {}) do
    local near = loading.found[name]
    if near ~= nil then nearby[name] = { file = near.file, code = near_lua } end
  end
  local chunk, load_trouble = standalone.loaded_with(SNIPPET, lua, values, nearby, function(name: string): boolean
    return may_require(loading, name)
  end)
  if chunk == nil then return failed(id, load_trouble) end
  local ran: mut {string: Json.Value} = {}
  -- The agent sends each request an integer id, which marks its output.
  local answer = capture:run(if id is integer then id else 0 end, function(): Answer
    local done, value = pcall(function(): any return (chunk()) end)
    if not done then return { ok = false, error = told_within(raised(value, held)) } end
    if value == nil then return { ok = true } end
    return { ok = true, value = value_of(value) }
  end)
  for k, v in pairs(answer) do
    ran[k] = v
  end
  ran["id"] = id
  if #fixed > 0 then ran["fixed"] = lines_within(fixed) end
  if #channel.changes > 0 then ran["changes"] = changes_of(channel.changes) end
  return ran
end

--- A capture through `output`, the pipe the agent reads a snippet's output on, with `null` the descriptor 0, 1 and 2
--- point at but while a snippet runs: then 1 and 2 are `output`, and 0 stays /dev/null, so neither the snippet nor a
--- program it starts reads the requests. The agent reads the pipe while the snippet runs, keeping its end alone, so no
--- file holds what a snippet prints without end.
local function capture_on(output: integer, null: integer): Capture
  return {
    run = function(_self: Capture, id: integer, f: function(): Answer): Answer
      local _, _ = Fs.from_fd(output):write(Worker.mark("start", id))
      local _, _ = sys.dup2(output, 1)
      local _, _ = sys.dup2(output, 2)
      local answer = f()
      local _, _ = sys.dup2(null, 1)
      local _, _ = sys.dup2(null, 2)
      local _, _ = Fs.from_fd(output):write(Worker.mark("end", id))
      return answer
    end,
  }
end

--- A capture in a page, whose worker has an instance of its own: what a snippet prints goes to the agent as it is, for the
--- requests and the answers go by a stream of their own.
local function capture_in_page(): Capture
  return {
    run = function(_self: Capture, id: integer, f: function(): Answer): Answer
      local _, _ = Fs.stderr:write(Worker.mark("start", id))
      local answer = f()
      local _, _ = Fs.stderr:write(Worker.mark("end", id))
      return answer
    end,
  }
end

--- What the worker reads its requests from and writes its answers to, and the capture of what a snippet prints.
local record Ends
  input: integer
  out: integer
  capture: Capture
end

local function ends_in_page(): Ends?, string
  local asks, why = Pages.open("page:requests")
  if asks == nil then return nil, tostring(why) end
  -- The page has not opened it yet, and an answer written before it has would be lost, and end the worker.
  local ready, late = Poll.writable(asks.fd)
  if not ready then return nil, tostring(late) end
  if asks:gone() then return nil, "no agent in this page started it" end
  return { input = asks.fd, out = asks.fd, capture = capture_in_page() }, ""
end

--- The requests come in on a copy of standard input, the response lines go out on a copy of standard output, and a
--- snippet's output on a copy of standard error ([`Worker.mark`]); descriptors 0, 1 and 2 are /dev/null, but 1
--- and 2 while a snippet runs.
local function ends_of_copies(): Ends?, string
  local input, input_why = sys.dup(0)
  local out, out_why = sys.dup(1)
  local output, output_why = sys.dup(2)
  local null, null_why = sys.open("/dev/null", sys.O_RDWR)
  if input == nil or out == nil or output == nil or null == nil then
    return nil, (input_why or "") .. (out_why or "") .. (output_why or "") .. (null_why or "")
  end
  local _, _ = sys.dup2(null, 0)
  local _, _ = sys.dup2(null, 1)
  local _, _ = sys.dup2(null, 2)
  return { input = input, out = out, capture = capture_on(output, null) }, ""
end

--- [`Ends`] where this worker runs.
local function ends_of(): Ends?, string
  if Wasm.here then return ends_in_page() end
  return ends_of_copies()
end

function worker.main(given?: {string}): integer
  local options, why = Pipeline.alone()
  if options == nil then
    local _, _ = Fs.stderr:write("cosmic: agent worker: " .. why .. "\n")
    return 5
  end
  local ends, ends_why = ends_of()
  if ends == nil then
    local _, _ = Fs.stderr:write("cosmic: agent worker: " .. ends_why .. "\n")
    return 5
  end
  local input, out, capture = ends.input, ends.out, ends.capture
  -- The checker reads an MCP server's module where the binary has none of its name.
  local modules: Modules = { teal = {}, values = {} }
  local standard = options.standard or Pipeline.carried()
  local made = Driver.stubs(modules.teal)
  local loads = given or Worker.MODULES
  local roots: mut {string} = {}
  local cosmic = false
  for _, word in ipairs(loads) do
    if word == "cosmic" then cosmic = true else roots[#roots + 1] = word end
  end
  local found: mut {string: Pipeline.Nearby} = {}
  local near = Nearby.provider(roots, found)
  -- The checker reads the standard library whatever a snippet may load: Host's declarations are made of it.
  local carried = function(module: string): Driver.Source?
    return made(module) or standard(module)
  end
  options.standard = function(module: string): Driver.Source?
    return carried(module) or (if #roots > 0 then near(module) else nil end)
  end
  options.nearby = found
  -- A snippet runs once and no one reads it after: an unused name is no reason to refuse it.
  options.lax = true
  local loading: Loading = { cosmic = cosmic, roots = roots, found = found, carried = carried, options = options,
    kept = Pipeline.kept_alone(SNIPPET, options) }
  local channel: Channel = { input = input, out = out, pending = "", id = Json.null, next_call = 1, replies = {},
    reading = false, waiting = 0, changes = {} }
  Host.connect(transport_of(channel), function(change: Host.Change)
    channel.changes[#channel.changes + 1] = change
  end, checks_of(loading), {})
  while true do
    local line = line_of(channel)
    if line == nil then break end
    -- A reply to a call whose snippet ended already (one a task of it left) is no request, and is let go.
    if not stale(line) then
      local answer = answer_to(loading, modules, capture, channel, line)
      local text, encode_why = Json.encode(answer)
      if text == nil then
        local id = answer["id"]
        text = assert(Json.encode(failed(if id == nil then Json.null else id end, tostring(encode_why))))
      end
      -- A response line that cannot go out ends the worker, so the agent reads the end, not a wait.
      local sent, _ = Fs.from_fd(out):write(text .. "\n")
      if not sent then break end
    end
  end
  return 0
end

return worker
