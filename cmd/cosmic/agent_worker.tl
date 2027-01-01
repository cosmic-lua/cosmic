--- `cosmic agent worker`: the process that runs cosmic agent's `run` tool. The agent starts one worker per session,
--- under the tools' sandbox, when the model first calls `run`, and sends it Teal snippets one after another. The
--- worker checks each snippet with a checker that lives as long as the worker ([`Alone.keeping`]), so parts of
--- the standard library lowered for one snippet are not lowered again for the next. It runs a snippet only if the
--- checker accepts it. Each snippet is checked as `cosmic -e` checks a chunk and can reach only `cosmic.*`.
---
--- The worker reads requests, one JSON object per line, on standard input, and writes one response line for each on
--- standard output:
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
--- When the checker refuses a snippet and its errors have rewrites ([`lang.rewrite`]), the response holds "fixed":
--- `["run.tl:2:12: concat_type: `n` -> `tostring(n)`"]`. If the rewritten snippet passes the checker, it runs.
--- Otherwise, "refused" holds the remaining errors.
---
--- If a snippet that ran changed a file through Host.edit or Host.write, its response holds "changes":
--- `[{"path":"a.md","edits":[{"old":"...","new":"..."}]}, {"path":"b.md","lines":2}, {"more":3}]`. Each edit text
--- holds the changed lines with one line of context, cut to 4KB. The whole "changes" field is at most 64KB, and
--- "more" counts the entries past that limit.
---
--- "output" holds at most the last 64KB as UTF-8 (a byte that begins no character becomes U+FFFD), with "cut": true
--- when more was written. "value" holds at most 64KB of JSON, or a note when it is larger. The checker refuses
--- snippets that set globals. A snippet writes anything it keeps for the next snippet to a file. The worker ends at
--- the end of standard input.
---
--- While a snippet runs, each call it makes to the agent ([`cosmic.agent.host`]) also goes out as a line with the
--- request's `id`, `call`, `call_id` and `args`. The snippet waits for an input line with that `call_id`:
--- `{"call_id":1,"reply":...}` or `{"call_id":1,"failed":"..."}`.
---
--- A snippet that requires `mcp.<server>` gets a module of that MCP server's tools ([`cosmic.agent.mcp_module`]). On
--- the first snippet that requires it, the worker asks the agent for the server's tools, and the checker reads the
--- module's types from then on. If a server's tools cannot be listed, the worker refuses the snippet.

local Defer = require("cosmic.defer")
local Driver = require("lang.driver")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Host = require("cosmic.agent.host")
local Json = require("cosmic.json")
local McpModule = require("cosmic.agent.mcp_module")
local Nearby = require("lang.chunk_requires")
local Alone = require("lang.alone")
local Rewrite = require("lang.rewrite")
local Poll = require("cosmic.poll")
local Worker = require("cosmic.agent.worker")
local Store = require("cosmic.store")
local StandardText = require("lang.standard_text")
local String = require("cosmic.string")
local OwnRequire = require("internal.cosmic.own_require")
local sys = require("cosmic.sys")
local LibraryNames = require("internal.cosmic.library_names")

local record worker
  --- Runs `cosmic agent worker`, responding to requests on standard input until standard input ends. Returns 0 at end
  --- of input, or 5 if the worker could not start. `modules` is what a snippet may load code from ([`Worker.Options`]
  --- `modules`), or [`Worker.MODULES`] when nil.
  main: function(modules?: {string}): integer
end

--- A response line, as it is sent.
local type Answer = {string: Json.Value}

--- The worker's file descriptors: the request input, the response output, the agent's output pipe, and /dev/null.
--- Descriptors 0, 1 and 2 point to /dev/null except while a snippet runs.
local record Ends
  input: integer
  out: integer
  output: integer
  null: integer
end

--- Runs `f` with descriptors 1 and 2 pointed at the output pipe, between the marks for request `id`
--- ([`Worker.mark`]), and returns what `f` returns. Descriptor 0 stays /dev/null so neither the snippet nor a program
--- it starts can read requests. The agent reads the pipe while the snippet runs and keeps only its end, so unbounded
--- output does not fill a file.
local function captured(ends: Ends, id: integer, f: function(): Answer): Answer
  local _, _ = Fs.from_fd(ends.output):write(Worker.mark("start", id))
  local _, _ = sys.dup2(ends.output, 1)
  local _, _ = sys.dup2(ends.output, 2)
  local answer = f()
  local _, _ = sys.dup2(ends.null, 1)
  local _, _ = sys.dup2(ends.null, 2)
  local _, _ = Fs.from_fd(ends.output):write(Worker.mark("end", id))
  return answer
end

--- Maximum JSON byte length for a snippet's return value in a response line. Kept well below the agent's 1MB response
--- line limit, even after escaping.
local MAX_OUTPUT <const> = Worker.OUTPUT_BYTES

--- The name each snippet is checked and run as.
local SNIPPET <const> = "run.tl"

--- Maximum rounds of checker rewrites for a refused snippet ([`lang.rewrite`]).
local ROUNDS <const> = 4

--- Maximum bytes of an error or checker lines in a response line. More tells a reader nothing, and the agent ends a
--- worker whose line exceeds its 1MB read limit.
local MAX_TOLD <const> = 16 * 1024

--- Returns `text`, or its prefix and total byte count when `text` exceeds MAX_TOLD.
local function told_within(text: string): string
  if #text <= MAX_TOLD then return text end
  return String.cut(text, MAX_TOLD) .. "... (cut: " .. String.counted(#text, "byte") .. " in all)"
end

--- Returns `lines` for a response line: as many as fit in MAX_TOLD (at least the first), followed by a count of any
--- omitted lines.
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

--- Returns the string form of a snippet's `value`. A `__tostring` metamethod is snippet code, so an error it raises
--- is caught rather than ending the worker.
local function text_of(value: any): string
  local ok, text = pcall(tostring, value)
  if not ok then return "(a " .. type(value) .. " whose __tostring raised an error)" end
  return String.as_utf8(text)
end

--- Returns a snippet's `value` for a response line: its JSON if within MAX_OUTPUT, otherwise its truncated text.
local function value_of(value: any): Json.Value
  if type(value) == "function" then
    return "returned a function without calling it. Snippet lines run directly; do not wrap them in `return function`"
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

--- Line channel between the worker and the agent. Requests and call replies arrive as lines on `input`. Response
--- lines and calls go out on `out`.
local record Channel
  input: integer
  out: integer
  --- What was read of `input` past the last line taken.
  mut pending: string
  --- The id of the running snippet's request, sent with each of its calls.
  mut id: Json.Value
  --- The id the next call is sent with, which its reply carries.
  mut next_call: integer
  --- Replies read for waiting calls, keyed by call id. A reply for a cancelled call stays here until the next
  --- request.
  mut replies: mut {integer: {string: Json.Value}}
  --- Whether a call is currently reading the input for all waiting calls. Only one reads at a time.
  mut reading: boolean
  --- Reason the input cannot be read, once it has ended.
  mut ended?: string
  --- Notifier that waiting calls in a run's tasks wait on ([`Poll.notifier`]). Set to nil when no call is waiting, so
  --- each run creates its own.
  mut arrived?: Poll.Notifier
  --- How many calls wait for their replies.
  mut waiting: integer
  --- The files the request's snippet changed through Host.edit and Host.write, in order.
  mut changes: mut {Host.Change}
end

-- Maximum bytes of an edit's old or new text in a response after trimming shared leading and trailing lines. The
-- agent shows only a few lines of each.
local CHANGE_BYTES <const> = 4096

-- Maximum bytes of changes in a response. Past this limit, changes are only counted so the line stays well below the
-- agent's 1MB read limit.
local CHANGES_BYTES <const> = 64 * 1024

--- Splits `text` into lines at each newline: "a\n" becomes "a" and "".
local function lines_in(text: string): {string}
  local out: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = line
  end
  return out
end

--- Returns `old` and `new` with shared leading and trailing lines removed, keeping one line of context on each end,
--- each cut to CHANGE_BYTES at a UTF-8 character boundary.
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

--- Encodes `changes` as JSON for a response: `{path, edits = {{old, new}}}` or `{path, lines}`, with each edit text
--- [`trimmed`]. The total stays within CHANGES_BYTES, with `{more = n}` last for the n entries past the limit.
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

--- Maximum bytes for a call line, well below the agent's 1MB read limit.
local MAX_CALL <const> = 512 * 1024

--- Returns the next line from `channel`'s input, or nil at end of input.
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

--- Returns the reply to `call` on `channel`, or nil and an error message. One waiting call reads the input at a time
--- and delivers each reply to the call it belongs to. Inside a [`Poll.run`] task, the reader waits for input as a
--- task so other tasks can send calls and wait to be woken.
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
      -- However the read ends, including if the task is closed while waiting, wake the next waiting call to read.
      local _ <close> = Defer.new(function()
        channel.reading = false
        if arrived ~= nil then arrived:notify_all() end
      end)
      -- In a task, wait for input as a task on each read so a long reply does not stall other tasks.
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
          channel.ended = "the agent's reply is not a JSON object with a call_id: " .. tostring(reply_why)
        else
          channel.replies[id] = reply
        end
      end
    end
  end
end

--- Returns a transport that sends snippet calls ([`cosmic.agent.host`]) to the agent over `channel`. Each call goes
--- out as `{"id":1,"call":"history", "call_id":1,"args":{...}}` and expects `{"call_id":1,"reply":...}` or
--- `{"call_id":1,"failed":"..."}` back. Calls from tasks in one [`Poll.run`] go out together, and the agent replies
--- to each as it can.
local function transport_of(channel: Channel): Host.Transport
  return function(name: string, args: Json.Value): (Json.Value) | (nil, Failure)
    local call = channel.next_call
    channel.next_call = call + 1
    local text, why = Json.encode({ id = channel.id, call = name, call_id = call, args = args })
    if text == nil then return nil, Failure.new("host: " .. name .. ": " .. tostring(why)) end
    if #text > MAX_CALL then
      return nil, Failure.new("host: " .. name .. ": the call is " .. String.counted(#text, "byte") ..
          ", exceeding the " .. String.counted(MAX_CALL, "byte") .. " call limit")
    end
    local sent, _ = Fs.from_fd(channel.out):write(text .. "\n")
    if not sent then
      return nil, Failure.new("host: " .. name .. ": the agent cannot be reached")
    end
    if Poll.in_task() and channel.arrived == nil then channel.arrived = Poll.notifier() end
    channel.waiting = channel.waiting + 1
    -- Also runs when the task is closed while waiting (if another task in the run raised), so the next run finds no
    -- stale notifier.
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

--- Loaded MCP server modules, keyed by module name ("mcp.notes"): the Teal source for the checker and the table
--- `require` returns.
local record Modules
  teal: mut {string: string}
  values: mut {string: {string: Call}}
end

--- What a snippet may load code from, and the checker that knows what it loaded.
local record Loading
  --- Whether it may require the standard library's modules (`cosmic.*`).
  cosmic: boolean
  --- The trees whose modules it may require ([`lang.chunk_requires`]).
  roots: {string}
  --- The modules the worker binds in a snippet that reads them, each as its name and module: those of [`PRELUDE`]
  --- that the checker does not bind, and then those that the host named ([`Worker.named`]).
  named: {{string}}
  --- The first of them, without those of the host.
  own: {{string}}
  --- The modules of those trees the checker read, by module ([`Alone.Options.nearby`]).
  found: mut {string: Alone.Nearby}
  --- Provider for MCP server modules and the standard library, without the snippet's trees. [`Host.check`] reads this
  --- alongside its own trees so its reads do not change `found`.
  carried: Driver.Provider
  options: Alone.Options
  mut kept: Alone.Kept
end

--- Runtime function for an MCP server tool. The snippet's checker sees it with the tool's own types.
local type Call = function(arguments?: {string: Json.Value}): Json.Value

--- Converts `result` into the table a snippet reads as a [`Host.Result`].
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

--- Shapes `arguments` according to the tool's `input` schema ([`McpModule.shaped`]).
local function sent_as(input: {string: Json.Value}, arguments?: {string: Json.Value}): {string: Json.Value}?
  if arguments == nil then return nil end
  return Json.object_of(McpModule.shaped(input, arguments)) or arguments
end

--- Returns the module table of functions for `made`, each calling its tool on `server`.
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
        -- Re-raise so the error reports the snippet's line, not this file's.
        if not ok then error((tostring(why):gsub("^[^:\n]+:%d+: ", "")), 2) end
        return result_value(result)
      end
    end
  end
  return out
end

--- Builds a module for each MCP server required by `code` that `modules` does not yet have
--- ([`cosmic.agent.mcp_module`]), using the tools the server currently lists, so the snippet's `require` returns it.
--- Returns nil on success, or an error line explaining why a server's module could not be built, which refuses the
--- snippet.
local function provide(modules: Modules, code: string): string?
  if code:find("mcp.", 1, true) == nil then return nil end
  local read, _ = Alone.requires(SNIPPET, code)
  local required = read
  if required == nil then
    -- If the parser refuses the text, a rewrite may still fix it ([`checked_fixed`]), so fall back to matching
    -- require calls directly.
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

--- Modules a snippet may use without calling require, each paired with its binding name. Standard library modules
--- such as `Fs` and `Json` are bound by the checker ([`Alone.implied`]). When a snippet reads a field of one of
--- these modules ([`Host.edit`], [`Fs.read`]), the worker prepends the require on the snippet's first line so checker
--- line numbers stay unchanged. Fs and Shell are bound this way even when the snippet may load no other standard
--- library modules (`--modules none`). When it may, the checker binds them with the rest. They can also write, rename
--- and remove files within what the sandbox allows, like Host.write, without reporting changes to the agent.
local PRELUDE <const>: {{string}} = { { "Host", "cosmic.agent.host" }, { "Fs", "cosmic.fs" }, { "Shell", "cosmic.shell" } }

--- Modules a snippet may always require regardless of its module settings: the agent's own and the file modules.
local ALWAYS <const>: {string: boolean} = { ["cosmic.agent.host"] = true, ["cosmic.fs"] = true, ["cosmic.shell"] = true }

--- Returns whether `code` binds `name` itself as a local (`local Json = ...`, `local A, Json = ...`) or a local
--- function.
local function binds(code: string, name: string): boolean
  for names in code:gmatch("%f[%w_]local%s+([%w_,%s]-)%s*[=<:\n]") do
    if (", " .. names .. ","):find("[,%s]" .. name .. "%s*,") ~= nil then return true end
  end
  return code:find("%f[%w_]local%s+function%s+" .. name .. "%f[^%w_]") ~= nil
end

--- Returns a single-line string of require statements for each module of `named` whose field `code` reads and does
--- not bind itself (or every one it reads when `whole` is true). Returns "" when it reads none.
local function prelude_of(named: {{string}}, code: string, whole?: boolean): string
  local bound: mut {string} = {}
  for _, entry in ipairs(named) do
    local name, module = entry[1] or "", entry[2] or ""
    if code:find("%f[%w_]" .. name .. "%s*[%.:]") ~= nil and (whole == true or not binds(code, name)) then
      bound[#bound + 1] = "local " .. name .. " = require(\"" .. module .. "\") "
    end
  end
  -- A snippet starting with `(`, even after a comment, would be read as a call to the last require. `do end` ends the
  -- prelude first.
  if #bound > 0 then bound[#bound + 1] = "do end " end
  return table.concat(bound)
end

--- Checks `code` with its prelude ([`prelude_of`]) of `named`. If the snippet binds a prelude name, tries the prelude
--- without it, then the full prelude. If both fail, returns the first failure. Otherwise, if checking with
--- the prelude fails and the snippet alone passes, returns the result for the snippet alone. If both fail, returns
--- the failure with the prelude, unless it names a prelude declaration (`declared at 1:C`, C within the prelude).
--- Error locations refer to the snippet itself.
local function prelude_check(loading: Loading, named: {{string}}, code: string): Alone.Made
  local kept, cosmic = loading.kept, loading.cosmic
  local prelude = prelude_of(named, code)
  local whole = prelude_of(named, code, true)
  -- [`binds`] does not skip comments or strings. If it mistakes one for a binding and the snippet fails, try the full
  -- prelude.
  if whole ~= prelude then
    local fewer = kept:check(prelude .. code, not cosmic)
    if fewer.code ~= nil then return fewer end
    local all = kept:check(whole .. code, not cosmic)
    if all.code ~= nil then return all end
    return Alone.moved_back(fewer, SNIPPET, 1, 0, #prelude)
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
  return Alone.moved_back(made, SNIPPET, 1, 0, #prelude)
end

--- Checks `code` with the modules it has without a require ([`prelude_check`]). If a module of the host has a fault, a
--- snippet with that name only in a string or a comment still passes, such as one that repairs the module.
local function snippet_check(loading: Loading, code: string): Alone.Made
  local made = prelude_check(loading, loading.named, code)
  if made.code ~= nil or prelude_of(loading.named, code, true) == prelude_of(loading.own, code, true) then
    return made
  end
  local without = prelude_check(loading, loading.own, code)
  return if without.code ~= nil then without else made end
end

--- Checks `code` with `loading` ([`snippet_check`]). If the check fails and the checker's error rewrites
--- ([`lang.rewrite`]) change `code`, returns the result for the rewritten snippet and lines describing those changes.
--- The model receives those lines either way: a passing rewrite runs, and a failing rewrite reports the errors that
--- remain so the next snippet need not fix what the rewrites already did. Rewrites add no lines, so remaining error
--- line numbers match the snippet as written.
local function checked_fixed(loading: Loading, code: string): Alone.Made, {string}
  local rewritten = Rewrite.fixed(code, function(text: string): Alone.Made
    return snippet_check(loading, text)
  end, function(checked: Alone.Made): {Rewrite.Edit}
    return if checked.code ~= nil then {} else checked.edits or {} end
  end, ROUNDS)
  return rewritten.checked, Rewrite.told(SNIPPET, rewritten.made)
end

--- Returns true if `line` is a reply to a call rather than a request: a JSON object with a top-level `call_id` and no
--- `code`. Either word can appear deeper in the value (such as a column named `code`), so `line` is decoded instead
--- of searched.
local function stale(line: string): boolean
  if line:find("\"call_id\"", 1, true) == nil then return false end
  local message, _ = Json.decode_object(line)
  return message ~= nil and message["call_id"] ~= nil and message["code"] == nil
end

--- Returns true if a snippet with `loading` may require `name`. Host, Fs, Shell, and MCP server modules are always
--- allowed. Other standard library modules (`cosmic.*`, `internal.cosmic.*`) are allowed when `loading` allows them,
--- and modules from `loading`'s trees are allowed when found.
local function may_require(loading: Loading, name: string): boolean
  if ALWAYS[name] == true or name:find("^mcp%.[%w_]+$") ~= nil then return true end
  if name == "cosmic" or LibraryNames.has(name) then return loading.cosmic end
  return #loading.roots > 0 and Nearby.find(loading.roots, name) ~= nil
end

--- Returns a list of sources that snippets may load code from, formatted for error messages.
local function loads_of(loading: Loading): string
  local words: mut {string} = { "Host", "Fs", "Shell", "the MCP servers' modules" }
  if loading.cosmic then words[#words + 1] = "the standard library (cosmic.*)" end
  for _, root in ipairs(loading.roots) do
    words[#words + 1] = "the modules of " .. (if root == "." then "the working directory" else root end)
  end
  return table.concat(words, ", ")
end

--- Returns the trees that snippets may load modules from, formatted for error messages.
local function loads_of_trees(loading: Loading): string
  local words: mut {string} = {}
  for _, root in ipairs(loading.roots) do
    words[#words + 1] = if root == "." then "the working directory" else root end
  end
  return table.concat(words, " or ")
end

--- Returns the note appended to a missing-module error for each tree in `loading` that this worker cannot list. A
--- tree the sandbox does not grant looks empty, which hides the real cause. The working directory is always granted,
--- so an unreadable tree inside it is blocked by its own permissions, and no --grant is named for it.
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

--- Returns error lines for each module required by `code`, or by a tree module it reaches, that `loading` does not
--- allow. Returns {} when all required modules are allowed.
local function unloadable(loading: Loading, code: string): {string}
  local told: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local pending: mut {{string}} = { { SNIPPET, code } }
  while #pending > 0 do
    local item = assert(table.remove(pending))
    local file = assert(item[1])
    local required, _ = Alone.requires(file, assert(item[2]))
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

--- Returns a line for each `cosmic.*` module required by `code` whose file in `loading`'s trees (cosmic's own
--- checkout) differs from the copy this binary carries. A snippet is checked and run against the binary's copy, so an
--- error notes this so edits in the tree are not mistaken for what the snippet saw.
local function shadowed(loading: Loading, code: string): {string}
  local told: mut {string} = {}
  if #loading.roots == 0 or not loading.cosmic then return told end
  local required, _ = Alone.requires(SNIPPET, code)
  for _, name in ipairs(required or {}) do
    if name == "cosmic" or LibraryNames.has(name) then
      local mine = Nearby.file(loading.roots, name)
      -- The source the binary was built from, not the declarations the checker reads. A module the binary lacks has
      -- no copy.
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

--- Returns a note for each module file that caused `made` to fail and is named in `code`, such as when a snippet
--- tries to edit the file. The module is read before the snippet runs, so the edit has not happened yet.
local function read_before(made: Alone.Made, code: string): {string}
  local told: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, one in ipairs(made.told) do
    local file = one.file
    if file ~= SNIPPET and seen[file] ~= true and code:find(file:match("[^/]*$") or file, 1, true) ~= nil then
      seen[file] = true
      told[#told + 1] = file .. " is checked as it was before this snippet, which did not run. If this snippet edits the " ..
        "file, edit it in a snippet that does not require the module, then require it in the next"
    end
  end
  return told
end

--- Rebuilds `loading`'s checker when a previously read tree module has changed on disk, or when `code` requires a
--- tree module not yet read. A module that was missing earlier may exist now.
local function refresh(loading: Loading, code: string)
  if #loading.roots == 0 then return end
  local moved = Nearby.moved(loading.roots, loading.found)
  if not moved then
    local required, _ = Alone.requires(SNIPPET, prelude_of(loading.named, code, true) .. code)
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
    loading.kept = Alone.keeping(SNIPPET, loading.options)
  end
end

--- Returns the function used by [`Host.check`] to check a file's Teal text. It returns the checker's error lines
--- (including those from required tree modules), or none when the file passes. It loads the same modules as a
--- snippet, but checks as `cosmic fix` does: unused names fail (unlike in snippets), and `_test.tl` files are checked
--- as tests. It reads the trees fresh into its own map each time so the snippet checker still detects changes on
--- disk. Passing files are formatted as `cosmic fix` formats them, since a tree check fails on unformatted files. The
--- formatter loads on the first file.
local function checks_of(loading: Loading): Host.Checks
  return function(path: string, text: string): {string}
    local given = loading.options
    local found: mut {string: Alone.Nearby} = {}
    local near = Nearby.provider(loading.roots, found)
    local carried = loading.carried
    local trees = #loading.roots > 0
    -- Trees belonging to cosmic's own checkout (the source this tool was built from). As in `cosmic fix`, `cosmic.*`
    -- modules come from the tree there, so a file is checked against the stdlib beside it rather than the built-in
    -- copy.
    local own = Nearby.own(loading.roots, Store.meta("built_from"))
    local strict: Alone.Options = { globals = given.globals, types = given.types, project = given.project,
      lax = false, contracts = true, nearby = found, standard = function(module: string): Driver.Source?
        -- Only the stdlib's names: the tree's other modules go through `near`, which records them as found.
        local stdlib = module == "cosmic" or LibraryNames.has(module)
        if #own > 0 and stdlib then
          local mine = Nearby.file(own, module)
          if mine ~= nil then return Driver.source(module, mine.file, mine.text, "tl") end
        end
        -- Any other tree module uses the file on disk, as `cosmic fix` does, even if the binary carries a module of
        -- that name from its own build checkout (which `near` would leave to the binary). `mcp.*` modules still come
        -- from the server, as in snippets.
        local server = module:find("^mcp%.") ~= nil
        local mine = if trees and not stdlib and not server then Nearby.file(loading.roots, module) else nil end
        if mine ~= nil then
          found[module] = mine
          return Driver.source(module, mine.file, mine.text, "tl")
        end
        return carried(module) or (if trees then near(module) else nil end)
      end }
    local made = Alone.checked(path, text, strict, path:sub(-8) == "_test.tl")
    if made.code ~= nil then
      require("internal.build.fix").format_file(path, text)
      return {}
    end
    -- A file with syntax errors may report only those errors. Also report modules it uses without requiring them:
    -- snippets do not need those requires, so the model omits them in files and would otherwise learn of them a
    -- request later.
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
    lines[#lines + 1] = path .. ": a file must require each cosmic.* module it uses. If you meant these, add at the top: " .. table.concat(wanted, ", ")
    return lines
  end
end

--- Formats `value` raised by a snippet. For a cross-mount rename (`a.tl: rename to /home/b.tl: ...`), such as between
--- two grants, appends what to do instead.
local function raised(value: any): string
  local said = text_of(value)
  local ending = ": " .. sys.errno_message(sys.EXDEV)
  if said:sub(-#ending) ~= ending or said:find(": rename to ", 1, true) == nil then return said end
  return said .. ": cannot rename across mounts. If the sandbox allows writing both paths, write the file at the new " ..
    "path and remove the old one"
end

--- Returns the response line for the request in `line`. Checks the request with `kept`, sends its output to the
--- output of `ends`, and sends its calls on `channel`. Creates the MCP modules a snippet requires in `modules`, which
--- `kept` reads.
local function answer_to(loading: Loading, modules: Modules, ends: Ends, channel: Channel, line: string): Answer
  local request, why = Json.decode_object(line)
  if request == nil then
    return failed(Json.null, "the request is not a JSON object: " .. tostring(why))
  end
  local given = request["id"]
  local id: Json.Value = if given == nil then Json.null else given end
  local code = request["code"]
  if not (code is string) then return failed(id, "the request has no code") end
  channel.id = id
  -- Reset call state for each request so leftovers from a cancelled call or closed task in the previous request are
  -- discarded.
  channel.replies, channel.reading, channel.arrived, channel.waiting = {}, false, nil, 0
  channel.changes = {}
  -- Reconnect for each request so a snippet that connects Host itself affects only its own run.
  Host.connect(transport_of(channel), function(change: Host.Change)
    channel.changes[#channel.changes + 1] = change
  end, checks_of(loading))
  local trouble = provide(modules, code)
  if trouble ~= nil then return { id = id, refused = lines_within({ trouble }) } end
  local refusals = unloadable(loading, code)
  if #refusals > 0 then return { id = id, refused = lines_within(refusals) } end
  refresh(loading, code)
  local made, fixed = checked_fixed(loading, code)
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
  -- Give each snippet its own copy of the module tables so overwriting a function does not affect later snippets.
  local values: mut {string: {string: Call}} = {}
  for module, functions in pairs(modules.values) do
    local copy: mut {string: Call} = {}
    for name, call in pairs(functions) do
      copy[name] = call
    end
    values[module] = copy
  end
  local nearby: mut {string: OwnRequire.Near} = {}
  for name, near_lua in pairs(made.nearby or {}) do
    local near = loading.found[name]
    if near ~= nil then nearby[name] = { file = near.file, code = near_lua } end
  end
  local globals, unmade = OwnRequire.globals(values, nearby, function(name: string): boolean
    return may_require(loading, name)
  end)
  if globals == nil then return failed(id, unmade) end
  local chunk, load_trouble = OwnRequire.load(SNIPPET, lua, globals)
  if chunk == nil then return failed(id, load_trouble) end
  local ran: mut {string: Json.Value} = {}
  -- The agent sends each request an integer id, which marks its output.
  local answer = captured(ends, if id is integer then id else 0 end, function(): Answer
    local done, value = pcall(function(): any return (chunk()) end)
    if not done then return { ok = false, error = told_within(raised(value)) } end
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

--- Duplicates standard input for requests, standard output for responses, and standard error for snippet output
--- ([`Worker.mark`]). Descriptors 0, 1, and 2 stay on /dev/null, except 1 and 2 while a snippet runs.
local function ends_of(): Ends?, string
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
  return { input = input, out = out, output = output, null = null }, ""
end

function worker.main(given?: {string}): integer
  local options, why = Alone.options()
  if options == nil then
    local _, _ = Fs.stderr:write("cosmic: agent worker: " .. why .. "\n")
    return 5
  end
  local ends, ends_why = ends_of()
  if ends == nil then
    local _, _ = Fs.stderr:write("cosmic: agent worker: " .. ends_why .. "\n")
    return 5
  end
  local input, out = ends.input, ends.out
  -- The checker reads an MCP server's module where the binary has none of its name.
  local modules: Modules = { teal = {}, values = {} }
  local standard = options.standard or Alone.carried()
  local made = Driver.stubs(modules.teal)
  local loads = given or Worker.MODULES
  local roots: mut {string} = {}
  local added: mut {{string}} = {}
  local cosmic = false
  for _, word in ipairs(loads) do
    local name, module = Worker.named(word)
    if word == "cosmic" then
      cosmic = true
    elseif name ~= nil then
      added[#added + 1] = { name, module }
    else
      roots[#roots + 1] = word
    end
  end
  local own: mut {{string}} = {}
  for _, entry in ipairs(PRELUDE) do
    if entry[1] == "Host" or not cosmic then own[#own + 1] = entry end
  end
  local named: mut {{string}} = { table.unpack(own) }
  for _, entry in ipairs(added) do
    named[#named + 1] = entry
  end
  local found: mut {string: Alone.Nearby} = {}
  local near = Nearby.provider(roots, found)
  -- The checker always reads the standard library regardless of what a snippet may load, because Host's declarations
  -- depend on it.
  local carried = function(module: string): Driver.Source?
    return made(module) or standard(module)
  end
  options.standard = function(module: string): Driver.Source?
    return carried(module) or (if #roots > 0 then near(module) else nil end)
  end
  options.nearby = found
  -- A snippet runs once and no one reads it after: an unused name is no reason to refuse it.
  options.lax = true
  local loading: Loading = { cosmic = cosmic, roots = roots, named = named, own = own, found = found, carried = carried,
    options = options, kept = Alone.keeping(SNIPPET, options) }
  local channel: Channel = { input = input, out = out, pending = "", id = Json.null, next_call = 1, replies = {},
    reading = false, waiting = 0, changes = {} }
  Host.connect(transport_of(channel), function(change: Host.Change)
    channel.changes[#channel.changes + 1] = change
  end, checks_of(loading))
  while true do
    local line = line_of(channel)
    if line == nil then break end
    -- Drop replies to calls from snippets that already ended (left behind by a task); they are not requests.
    if not stale(line) then
      local answer = answer_to(loading, modules, ends, channel, line)
      local text, encode_why = Json.encode(answer)
      if text == nil then
        local id = answer["id"]
        text = assert(Json.encode(failed(if id == nil then Json.null else id end, tostring(encode_why))))
      end
      -- If writing a response fails, exit the worker so the agent sees EOF instead of waiting.
      local sent, _ = Fs.from_fd(out):write(text .. "\n")
      if not sent then break end
    end
  end
  return 0
end

return worker
