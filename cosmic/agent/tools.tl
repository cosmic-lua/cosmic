--- @public
--- `cosmic agent` has one tool, run. It checks and runs a cosmic program (a snippet) in the session's worker
--- (`cosmic docs cosmic.agent.worker`) under the session's sandbox. The model has no other built-in tool. It reads,
--- edits, and writes files, and runs programs where the session allows, through the snippet's Host
--- (`cosmic docs cosmic.agent.host`). This provides one environment instead of a separate tool for each action.
---
---     run    code, title?, timeout?, output_bytes?
---       what it printed, its start and end past 4KB, and the JSON of
---       what it returned; a refused snippet's result is the checker's
---       lines; 120 seconds unless the model says, after which the
---       worker ends
---
--- Each call's full output is kept in sessions.db (`cosmic docs cosmic.agent.sessions`). When a call's output is cut,
--- the model receives the id of the full output. It can then pull back only what it needs in a run snippet, using
--- Host.output or Host.history (a read-only query with substr() or FTS5 MATCH and snippet() over every session's
--- outputs).
---
--- A tool is a [`Tools.Tool`] value. An agent offers the list in `tools` ([`Tools.all`] by default), and a program
--- can add its own tools for the model or for code to call ([`Host.use`]).
---
---     local agent = Agent.new({ sign = sign, cwd = cwd, tools = Tools.all() })
---
--- A tool that fails says why to the model, which goes on from there.

local AgentMcp = require("cosmic.agent.mcp")
local Attachment = require("cosmic.agent.attachment")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local AgentGithub = require("cosmic.agent.github")
local type AgentEdit = require("cosmic.edit")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Poll = require("cosmic.poll")
local RunText = require("cosmic.agent.run_text")
local Sandbox = require("cosmic.sandbox")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Worker = require("cosmic.agent.worker")

local record Tools
  --- A JSON object.
  type Object = {string: Json.Value}

  --- Who may call a tool: the model, code (a snippet of run, by [`Host.use`]), or both.
  enum Callers
    "model"
    "code"
    "both"
  end

  --- What a tool returns: the text the model reads, and whether it is
  --- an error.
  record Result
    --- What the model reads.
    text: string
    --- Whether it is an error.
    is_error: boolean
    --- The full output when `text` holds less of it. The sessions database keeps it, and the model gets its id.
    mut raw?: string
    --- The files a snippet of run changed through Host.edit and Host.write, in order, for a person to see. The model
    --- does not read them. A stopped or timed-out snippet returns none.
    mut changes?: {Change}
    --- The reply a snippet of run gave through [`Host.reply`] when it finished. The turn ends with it as the model's
    --- reply, without another request to the model.
    mut answer?: string
    --- The images a snippet of run showed the model through [`Host.show`]. The model reads them with the text.
    mut images?: {Attachment.Item}
  end

  --- A file a snippet changed: an edit's replacements (the changed lines with one line of context, each cut to 4KB)
  --- or the number of lines a write wrote. It is for a person to see, not a record of every write.
  record Change
    --- The file, as the snippet named it.
    path: string
    --- An edit's replacements; nil for a write.
    edits?: {AgentEdit.Replacement}
    --- How many lines a write wrote; nil for an edit.
    lines?: integer
    --- How many more changes the answer had no room for, held in a final Change with no path.
    more?: integer
  end

  --- Where a tool runs: the working directory, the sessions database, and the current session's id (nil if none). The
  --- sandbox does not wrap custom tools. A custom tool that reads or writes a path makes it absolute from
  --- `context.cwd` and acts through `Sandbox.dir(context.policy, path, action, context.cwd)`. That call checks the
  --- path and opens its directory without following links, so the program cannot swap a link in between.
  record Context
    --- The working directory for relative paths.
    cwd: string
    --- The sessions database, for a snippet's history and output calls; nil for none.
    db?: Sqlite.Handle
    --- The session's id: `?1` to a history query.
    session?: string
    --- The sandbox policy for tools (cosmic.agent.policy); nil for none.
    policy?: Sandbox.Policy
    --- The worker run sends its snippets to (cosmic.agent.worker); nil for none.
    worker?: Worker.Set
    --- The MCP servers a snippet may call (cosmic.agent.mcp); nil for none.
    mcp?: AgentMcp.Set
    --- The GitHub forge (cosmic.agent.github) for git.push and github.pr. It pushes the working directory's branches
    --- to origin and opens pull requests; nil if there is no GitHub credential.
    github?: AgentGithub.Forge
    --- Requests access to an absolute `path` with `letters` from `rwxc` and waits for the decision. Returns a reason
    --- string if denied, or nil if granted from the next tool call on. Nil if the sandbox stays as it is.
    request?: function(path: string, letters: string): string?
    --- Returns whether the user stopped the turn. A waiting tool checks this and stops waiting when it returns true.
    stopped?: function(): boolean
    --- When the turn's time budget expires ([`Clock.monotonic_ns`]). A waiting command stops then. Nil for no limit.
    deadline_ns?: integer
    --- Whether a snippet of run may run programs ([`Worker.Options`] `commands`, by Host.bash). Nil is false. A run
    --- whose setting differs from its worker's starts a new worker.
    commands?: boolean
    --- What a snippet of run may load code from ([`Worker.Options`] `modules`); nil is [`Worker.MODULES`].
    modules?: {string}
    --- The tools the agent offers; every tool ([`Tools.all`]) where nil.
    --- A tool's hints name only tools offered.
    tools?: {Tool}
    --- Called before a snippet makes an agent call (the agent's `before`, as a call by code). Returning nil allows
    --- the call. Returning a string blocks it and raises that string in the snippet. Raising also blocks the call.
    --- `name` is history, git.push, github.pr, mcp.servers, mcp.tools, mcp.call, access.request, or a
    --- [`Tools.for_code`] tool called through [`Host.use`]. `input` holds the unchecked arguments (or `{}` if not an
    --- object): `{query}` for history, `{branch}` for git.push, `{branch, title, body?, base?, draft?}` for
    --- github.pr, and `{server?, tool?, arguments?}` for mcp. Calls may arrive concurrently from a snippet's tasks
    --- while its time runs.
    guard?: function(name: string, input: Object): string?
    --- Called after a snippet's agent call runs, before the snippet reads the result (the agent's `after`). It
    --- receives the result as JSON text (JSON-escaped) or the failure as an error result. The snippet reads the
    --- returned result as JSON if valid, or as a string otherwise. An error result raises in the snippet. `raw` is
    --- ignored. Raising fails the call.
    amend?: function(name: string, input: Object, result: Result): Result
    --- The answer a snippet gave to the user through [`Host.reply`], if any. The turn ends with it.
    mut answered?: string
    --- Returns why the model cannot see `images` for this call, or nil if it can. Nil if images are always allowed.
    unseen?: function(images: {Attachment.Item}): string?
    --- The images a snippet gave by [`Host.show`].
    mut images?: {Attachment.Item}
  end

  --- A path a call touches, and how: one of [`Sandbox.permits`]'s actions.
  --- A call that does more than one thing to a path touches it once for each.
  record Touch
    --- The absolute path without `.` or `..` and without following links. Check it with [`Sandbox.permits`], which
    --- follows them.
    path: string
    --- "read", "write", "run", "create" or "remove".
    action: string
  end

  --- A tool definition: its metadata for the model and its implementation. Create one to add a custom tool to an
  --- agent.
  ---
  ---     local now: Tools.Tool = { name = "now", snippet = "Say the time", guidelines = {},
  ---       description = "The time, in seconds since 1970.", schema = Mcp.object_schema({}),
  ---       run = function(_: Tools.Object, _: Tools.Context): Tools.Result
  ---         return { text = tostring(Clock.now_ns() // Clock.seconds(1)), is_error = false }
  ---       end }
  record Tool
    --- The tool name the model uses. Must be unique among an agent's tools and at most 64 characters of letters,
    --- digits, `_`, and `-` (as required by the API).
    name: string
    --- Its line in the system prompt's list of tools.
    snippet: string
    --- What it adds to the system prompt's rules.
    guidelines: {string}
    --- What the model reads of it in the request.
    description: string
    --- The JSON schema of its input, such as an [`Mcp.object_schema`]. Its text must be the same in each process, or the
    --- model's prompt cache misses. `pairs` gives another order in each process, so sort a list that is built with it.
    schema: Object
    --- Runs the tool in `context`. Never raises; returns an error result on failure.
    run: function(input: Object, context: Context): Result
    --- Returns the paths a call with `input` touches relative to `cwd`, for a hook to check ([`Check.paths`]). Nil if
    --- the tool touches no paths the hook can see.
    paths?: function(input: Object, cwd: string): {Touch}
    --- Who may call the tool; defaults to "model" when nil. Code calls a tool from a snippet of run with
    --- `Host.use(name, input)` under the same `before` and `after` hooks as model calls. A code-only tool is not
    --- offered to the model and appears only in the system prompt. A call by code runs in the agent outside the
    --- snippet's sandbox, so the tool must check its own paths ([`Sandbox.permits`]), as read does. It shares the
    --- snippet's time limits (`stopped`, `deadline_ns`), has no worker, and may be called concurrently by a snippet's
    --- tasks. Host call names (history, git.push, ...) are refused to code.
    callers?: Callers
  end
end

local function ok(text: string): Tools.Result
  return { text = text, is_error = false }
end

local function fail(text: string): Tools.Result
  return { text = text, is_error = true }
end

--- Returns the first tool in `tools` named `name`, or nil.
function Tools.find(tools: {Tools.Tool}, name: string): Tools.Tool?
  for _, t in ipairs(tools) do
    if t.name == name then return t end
  end
  return nil
end

--- Returns whether the model may call `t` ([`Tools.Callers`]).
function Tools.for_model(t: Tools.Tool): boolean
  return t.callers ~= "code"
end

--- Returns whether code (a snippet of run) may call `t` ([`Tools.Callers`]).
function Tools.for_code(t: Tools.Tool): boolean
  return t.callers == "code" or t.callers == "both"
end

local function count(input: Tools.Object, name: string): integer?, string
  local v = input[name]
  if v == nil then return nil, "" end
  local n = Json.integer_of(v)
  if n ~= nil then return n, "" end
  return nil, name .. " must be an integer"
end

local function text_of(input: Tools.Object, name: string): string?, string
  local v = input[name]
  if v is string then return v, "" end
  return nil, name .. " must be a string"
end

--- Maximum bytes of a snippet's output that run gives the model; a snippet prints what it needs. Each byte shown is
--- written to the prompt cache once and read again on every later request of the turn. The full output stays in
--- sessions.db, which Host.output reads.
local RUN_BYTES <const> = 4 * 1024
--- How long a snippet may run, in seconds, unless the model says.
local RUN_SECONDS <const> = 120

--- The most bytes of a snippet's output the model may ask run for.
local RUN_MOST <const> = 64 * 1024

--- Returns output trimmed to about `most` bytes and whether it was trimmed. If `text` fits, returns all of `text`.
--- Otherwise, returns the first quarter of `start` and the last three quarters of `ending` (each cut near a line
--- boundary), joined by a line stating how many of the `total` bytes were omitted. `start` and `ending` equal `text`
--- unless the worker already cut it.
local function run_shown(text: string, start: string, ending: string, total: integer, most: integer): string, boolean
  if #text <= most and start == text then return text, false end
  local head = String.cut(start, most // 4)
  local nl = head:match("^.*()\n")
  if nl ~= nil and nl > #head // 2 then head = head:sub(1, nl) end
  local from = math.max(#ending - (most - most // 4) + 1, 1)
  local next_line = ending:find("\n", from, true)
  if next_line ~= nil and next_line < #ending and next_line - from < most // 8 then
    from = next_line + 1
  end
  while from <= #ending and ((ending:byte(from) or 0) & 0xC0) == 0x80 do from = from + 1 end
  local shown_end = ending:sub(from)
  return head .. (if head:sub(-1) == "\n" then "" else "\n" end) .. "[... " ..
    String.counted(math.max(total - #head - #shown_end, 1), "byte") .. " cut ...]\n" .. shown_end, true
end

--- Returns the parameter values for a history query on `statement`: `?1` is `session` if present, and all other
--- parameters are NULL.
local function session_values(statement: Sqlite.Statement, session?: string): {Sqlite.Param}
  local values: mut {Sqlite.Param} = {}
  for index = 1, statement:parameters() do
    values[index] = if index == 1 and session ~= nil then session else Sqlite.NULL end
  end
  return values
end

--- Reopens the sessions database of `context` read-only so a query cannot modify it, or returns nil and an error
--- message.
local function reader_of(context: Tools.Context, limit_ns?: integer): (Sqlite.Handle) | (nil, string)
  local db = context.db
  if db == nil then return nil, "no sessions are kept here" end
  local files, files_why = db:rows("SELECT file FROM pragma_database_list WHERE name = 'main'")
  if files == nil then return nil, tostring(files_why) end
  local main = files[1]
  local file = if main ~= nil then main:text(1) else "" end
  if file == "" then return nil, "the sessions database has no file to read" end
  -- Restrict to queries: a read-only open protects only the main database, while ATTACH, VACUUM INTO, and temp tables
  -- would still write.
  local reader, open_why = Sqlite.open(file, { reads_only = true })
  if reader == nil then return nil, tostring(open_why) end
  -- A query that exceeds its time limit or is stopped by Ctrl-C (the turn holds a guard) fails instead of blocking
  -- the agent.
  reader:time_limit(limit_ns)
  return reader
end

--- Maximum JSON bytes for rows returned by a snippet's history call. Stays well within the worker's 1MB response line
--- limit if the snippet returns them.
local MAX_REPLY <const> = 512 * 1024

--- Returns a failure stating that an answer of `bytes` exceeds the reply limit.
local function too_long(bytes: integer): Failure
  return Failure.new("the answer is " .. String.counted(bytes, "byte") .. ", more than the " ..
      String.counted(MAX_REPLY, "byte") .. " a reply holds")
end

--- Returns the rows of `query` on `db` as column objects for a snippet's history call, with `?1` bound to `session`.
--- Stops between rows when `over` returns true (time expired or the user stopped the turn). A step that exceeds the
--- time limit on `db` or is stopped by Ctrl-C fails ([`Sqlite.Handle.time_limit`]).
local function objects_of(db: Sqlite.Handle, query: string, session: string?, over: function(): boolean):
    (Json.Value) | (nil, Failure)
  local statement, why = db:prepare(query)
  if statement == nil then return nil, why end
  local names: mut {string} = {}
  for _, name in ipairs(statement:names()) do
    names[#names + 1] = String.as_utf8(name)
  end
  local found, query_why = statement:query(session_values(statement, session))
  if found == nil then
    statement:close()
    return nil, query_why
  end
  local rows: mut {Json.Value} = {}
  local bytes = 2
  local function refused(trouble: string): (nil, Failure)
    local _, _ = found:close()
    statement:close()
    return nil, Failure.new(trouble)
  end
  local function too_many(): (nil, Failure)
    return refused("the rows are more than the " .. String.counted(MAX_REPLY, "byte") .. " of JSON a reply holds, " ..
        "after " .. String.counted(#rows, "row") .. ": narrow the query (LIMIT/OFFSET for rows, " ..
        "substr(text, start, length) for a long text)")
  end
  while true do
    if over() then
      return refused("the snippet's time ran out, or the turn was stopped, as the query ran")
    end
    local cells, step_why = found:next()
    if cells == nil then return refused(tostring(step_why)) end
    if cells == false then break end
    local row: mut {string: Json.Value} = {}
    for i, name in ipairs(names) do
      local kind = cells:kind(i)
      if kind == "null" then
        row[name] = Json.null
      elseif kind == "integer" then
        row[name] = cells:integer(i)
      elseif kind == "number" then
        local x = cells:number(i)
        if x ~= x or x == math.huge or x == -math.huge then
          return refused("column " .. Json.quote(name) .. " is " .. tostring(x) .. ", which JSON holds no number " ..
              "for: CAST it AS TEXT, or test it in the query")
        end
        row[name] = x
      else
        local cell = cells:bytes(i)
        if #cell > MAX_REPLY then return too_many() end
        row[name] = String.as_utf8(cell)
      end
    end
    local text, encode_why = Json.encode(row)
    if text == nil then return refused(tostring(encode_why)) end
    bytes = bytes + #text + 1
    if bytes > MAX_REPLY then return too_many() end
    rows[#rows + 1] = row
  end
  statement:close()
  return Json.array(rows)
end

--- The verbs of cosmic a snippet may run ([`Host.uses`], [`Host.test`]), with commands or without.
local VERBS <const>: {string: boolean} = { uses = true, test = true, build = true, fix = true }

--- Runs `cosmic <verb> <args>` for a snippet in `context` ([`Worker.program`]) and returns the result as Host.Ran. It
--- runs in the session's directory under its policy, allows only this program, and uses the snippet's remaining time.
local function ran_cosmic(context: Tools.Context, _: string, given: {string: Json.Value}, budget: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local verb = given["verb"]
  if not (verb is string) or VERBS[verb] ~= true then
    return nil, Failure.new("the call names no verb a snippet may run: uses, test, fix or build")
  end
  local words: mut {string} = { verb }
  local listed, _ = Json.to_array(given["args"])
  for _, word in ipairs(listed or {}) do
    if not (word is string) then return nil, Failure.new("an argument is not a string") end
    if verb == "build" then return nil, Failure.new("cosmic build takes no arguments here") end
    -- A word is a name or a path in the tree, not a flag or a path outside it. uses takes --json and --unused before
    -- its words. fix takes --rename alone.
    local last = words[#words]!
    local leading = #words == 1 or (verb == "uses" and (last == "--json" or last == "--unused"))
    local flag = leading and ((verb == "uses" and (word == "--unused" or word == "--json")) or
      (verb == "fix" and #words == 1 and word == "--rename"))
    if (not flag and word:sub(1, 1) == "-") or word:sub(1, 1) == "/" or word == ".." or word:find("^%.%./") ~= nil or
        word:find("/%.%./") ~= nil or word:find("/%.%.$") ~= nil then
      return nil, Failure.new("cosmic " .. verb .. ": " .. word .. " is not a name or path in the tree")
    end
    words[#words + 1] = word
  end
  if verb == "fix" and not (#words == 3 and words[2] == "--rename") then
    return nil, Failure.new("cosmic fix runs here only as fix --rename Old=new (Host.rename)")
  end
  local set = context.worker
  if set == nil then return nil, Failure.new("no worker runs snippets here") end
  local res, why = Worker.program(set, words, context.cwd, context.policy, budget.program_left())
  if res == nil then return nil, Failure.new("cosmic " .. verb .. ": " .. tostring(why)) end
  local out: mut {string: Json.Value} = { output = String.as_utf8(res.stdout or ""), cut = res.truncated, ok = res.ok,
    timed_out = res.timed_out }
  local code, signal = res.code, res.signal
  if code ~= nil then out["code"] = code end
  if signal ~= nil then out["signal"] = signal end
  return out
end

--- Returns a failure if `context`'s policy lets the snippet only read the working directory (--sandbox read),
--- refusing `name` because it changes the repository or what it is shared as. Returns nil if the policy allows
--- writing.
local function read_alone(context: Tools.Context, name: string): Failure?
  local policy = context.policy
  if policy == nil then return nil end
  if Sandbox.allows(policy, context.cwd, "w").ok then return nil end
  return Failure.new(name .. ": the sandbox allows only reading the working directory")
end

--- Returns a reader for a push that inspects the repository at `cwd` in a child process of this program under
--- `policy`, like the snippets in `set`. Because `policy` holds the process, a command that writes to `.git` cannot
--- expose anything it could not already read. The process ends after `timeout_ns`.
function Tools.reads(set: Worker.Set?, cwd: string, policy: Sandbox.Policy?, timeout_ns: integer): AgentGithub.Reads
  return function(asked: AgentGithub.Asked): (AgentGithub.Found) | (nil, Failure)
    if set == nil then return nil, Failure.new("no worker runs snippets here") end
    local text, encode_why = Json.encode({ head = asked.head or Json.null, old = asked.old or Json.null,
      tells = asked.tells == true, packs = asked.packs == true, haves = Json.array(asked.haves or {}) })
    if text == nil then return nil, encode_why end
    local res, why = Worker.program(set, { "agent", "outgoing" }, cwd, policy, timeout_ns, text)
    if res == nil then return nil, why end
    if res.timed_out then return nil, Failure.new("the repository was not read in time") end
    if res.truncated then return nil, Failure.new("the push is too large") end
    if not res.ok then
      return nil, Failure.new(String.cut(String.trim(String.as_utf8(res.stderr or "")), 2000))
    end
    local out = res.stdout or ""
    local stop = out:find("\n", 1, true)
    local answer, answer_why = Json.decode_object(out:sub(1, (stop or 1) - 1))
    if answer == nil or stop == nil then
      return nil, Failure.new("the repository's reader did not return JSON: " .. tostring(answer_why))
    end
    local head = Json.string_of(answer["head"])
    if head == nil then return nil, Failure.new("the repository's reader named no commit") end
    return { head = head, default = Json.string_of(answer["default"]), given = Json.string_of(answer["given"]),
      unread = Json.string_of(answer["unread"]), pack = if asked.packs == true then out:sub(stop + 1) else nil end }
  end
end

--- Runs `git.push` or `github.pr` for a snippet of `context` in the agent's own process, which alone holds the GitHub
--- credential. Returns the pushed branch and its commit, or the pull request's number and page. Fails if no
--- credential is set, or if the policy does not let the snippet write the working directory (--sandbox read).
local function served_github(context: Tools.Context, name: string, given: Tools.Object, _: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local forge = context.github
  if forge == nil then
    return nil, Failure.new(name .. ": no GitHub credential is set: the agent's user sets GITHUB_TOKEN, or " ..
        "GITHUB_APP_CLIENT_ID and GITHUB_APP_KEY_FILE, or signs in with `cosmic keys add github`")
  end
  local read_only = read_alone(context, name)
  if read_only ~= nil then return nil, read_only end
  local reads = Tools.reads(context.worker, context.cwd, context.policy, forge.timeout_ns)
  local branch = given["branch"]
  if not (branch is string) then return nil, Failure.new(name .. ": the call names no branch") end
  if name == "git.push" then
    local pushed, why = AgentGithub.push(forge, reads, branch)
    if pushed == nil then return nil, why end
    return { branch = pushed.branch, oid = pushed.oid }
  end
  local title, body, base, draft = given["title"], given["body"], given["base"], given["draft"]
  if not (title is string) then return nil, Failure.new("github.pr: the call has no title") end
  if body ~= nil and not (body is string) then
    return nil, Failure.new("github.pr: the body is not a string")
  end
  if base ~= nil and not (base is string) then
    return nil, Failure.new("github.pr: the base is not a string")
  end
  if draft ~= nil and not (draft is boolean) then
    return nil, Failure.new("github.pr: draft is not a boolean")
  end
  local pull, why = AgentGithub.pull(forge, reads, { branch = branch, title = title,
    body = if body is string then body else nil end, base = if base is string then base else nil end,
    draft = if draft is boolean then draft else nil end })
  if pull == nil then return nil, why end
  return { number = pull.number, url = pull.url }
end

--- Requests opening a path in the sandbox. Returns true, or nil and why it stays closed.
local function served_request(context: Tools.Context, _: string, given: Tools.Object, _: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local request = context.request
  if request == nil then
    return nil, Failure.new("nobody can open the sandbox of this session: tell the user, who can start it with --grant <path>:<rwxc>")
  end
  local path, letters = given["path"], given["letters"]
  if not (path is string) or path == "" then return nil, Failure.new("the call names no path") end
  if not (letters is string) then return nil, Failure.new("the call has no letters of rwxc") end
  local refused = request(if path:sub(1, 1) == "/" then path else context.cwd .. "/" .. path end, letters)
  if refused ~= nil then return nil, Failure.new(refused) end
  return true
end

--- Returns the rows of a snippet's read-only query of sessions.db.
local function served_history(context: Tools.Context, _: string, given: Tools.Object, budget: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local query = given["query"]
  if not (query is string) then return nil, Failure.new("the call has no query") end
  local reader, open_why = reader_of(context, budget.left())
  if reader == nil then return nil, Failure.new(open_why) end
  local rows, why = objects_of(reader, query, context.session, budget.over)
  local _, _ = reader:close()
  if rows == nil then return nil, why end
  return rows
end

--- Runs `mcp.tools` or `mcp.call` against the MCP servers of `context` and returns the result.
local function served_mcp(context: Tools.Context, name: string, given: Tools.Object, _: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local set = context.mcp
  if set == nil then
    return nil, Failure.new("no MCP server is configured: see `cosmic help agent`")
  end
  local server = given["server"]
  if not (server is string) then return nil, Failure.new("the call names no server") end
  local answer: Json.Value
  if name == "mcp.tools" then
    local tools, why = AgentMcp.tools(set, server)
    if tools == nil then return nil, why end
    answer = tools
  else
    local tool = given["tool"]
    if not (tool is string) then return nil, Failure.new("the call names no tool") end
    local stated = given["arguments"]
    local none: {string: Json.Value} = {}
    local arguments, _ = Json.to_object(if stated == nil then none else stated end)
    if arguments == nil then return nil, Failure.new("the call's arguments are not an object") end
    local result, why = AgentMcp.call(set, server, tool, arguments)
    if result == nil then return nil, why end
    answer = result
  end
  local text, encode_why = Json.encode(answer)
  if text == nil then
    return nil, Failure.new("the answer is not JSON: " .. tostring(encode_why))
  end
  if #text > MAX_REPLY then return nil, too_long(#text) end
  return answer
end

--- Returns the MCP servers of `context`, by name.
local function served_servers(context: Tools.Context, _: string, _: Tools.Object, _: Worker.Budget): (Json.Value) | (nil, Failure)
  local set = context.mcp
  return if set == nil then Json.array({}) else AgentMcp.listed(set) end
end

--- Serves the host call `name` with its input within the snippet's time budget.
local type Served = function(context: Tools.Context, name: string, given: Tools.Object, budget: Worker.Budget):
    (Json.Value) | (nil, Failure)

--- The calls a snippet may make to the agent, keyed by the name its guard and amend see, with each call's handler.
local SERVED <const>: {string: Served} = {
  ["history"] = served_history, ["cosmic"] = ran_cosmic,
  ["git.push"] = served_github, ["github.pr"] = served_github,
  ["mcp.servers"] = served_servers, ["mcp.tools"] = served_mcp, ["mcp.call"] = served_mcp,
  ["access.request"] = served_request,
}

--- Returns a failure if `context`'s guard refuses the call `name` with `given`, or nil if it allows it. A guard that
--- raises also refuses the call.
local function blocked(context: Tools.Context, name: string, given: Tools.Object): Failure?
  local guard = context.guard
  if guard == nil then return nil end
  local ran, reason = pcall(guard, name, given)
  if not ran then
    return Failure.new("Blocked: the agent's before hook failed: " .. tostring(reason))
  end
  return if reason ~= nil then Failure.new("Blocked: " .. tostring(reason)) else nil end
end

--- Returns the text of `result` for the call `name` with `given`, modified by `context`'s amend if set, or nil and a
--- failure on error. An amend that raises or returns no text makes the call fail.
local function amended(context: Tools.Context, name: string, given: Tools.Object, result: Tools.Result):
    (string) | (nil, Failure)
  local made = result
  local amend = context.amend
  if amend ~= nil then
    local ran, by_amend = pcall(amend, name, given, result)
    if not ran then
      return nil, Failure.new("the agent's after hook failed: " .. tostring(by_amend))
    end
    made = by_amend
  end
  local text = made.text
  if not (text is string) then
    return nil, Failure.new((if amend ~= nil then "the agent's after hook" else name end) .. " did not return text")
  end
  if made.is_error then return nil, Failure.new(text) end
  if #text > MAX_REPLY then return nil, too_long(#text) end
  return text
end

--- Runs a code-callable tool ([`Tools.for_code`]) for a snippet of `context` using `args`, `{name, input}`
--- ([`Host.use`]). Returns the tool's text, or its error result as a failure. The call passes through the guard
--- before and the amend after under the tool's own name, just like model calls.
local function used(context: Tools.Context, args: Json.Value, budget: Worker.Budget): (Json.Value) | (nil, Failure)
  local fields, _ = Json.to_object(args)
  local given: {string: Json.Value} = fields or {}
  local named = given["name"]
  if not (named is string) then return nil, Failure.new("the call names no tool") end
  local t = Tools.find(context.tools or {}, named)
  -- Host call names are reserved: a hook given that name could not tell a tool from the host call.
  if t ~= nil and Tools.for_code(t) and SERVED[named] ~= nil then
    return nil, Failure.new("the tool " .. named .. " has the name of a host call, so code cannot call it by Host.use")
  end
  if t == nil or not Tools.for_code(t) then
    local callable: mut {string} = {}
    for _, other in ipairs(context.tools or {}) do
      if Tools.for_code(other) then callable[#callable + 1] = other.name end
    end
    return nil, Failure.new("no tool " .. Json.quote(String.as_utf8(named)) .. " is one code may call; " ..
        (if #callable == 0 then "none is" else "these are: " .. table.concat(callable, ", ") end))
  end
  local none: {string: Json.Value} = {}
  local stated = given["input"]
  local input, _ = Json.to_object(if stated == nil then none else stated end)
  if input == nil then return nil, Failure.new("the call's input is not an object") end
  local refused = blocked(context, named, input)
  if refused ~= nil then return nil, refused end
  -- The tool runs in the agent outside the snippet's sandbox, under the snippet's time limit and with no worker. The
  -- calling snippet holds the worker until the tool returns.
  local left = budget.left()
  local deadline = context.deadline_ns
  if left ~= nil then
    local by_snippet = Clock.monotonic_ns() + left
    if deadline == nil or by_snippet < deadline then deadline = by_snippet end
  end
  local scoped: Tools.Context = { ...context, stopped = budget.over, deadline_ns = deadline, worker = nil }
  local tool_ran, answered = pcall(t.run, input, scoped)
  local result: Tools.Result = if tool_ran then answered else
    { text = "the tool " .. named .. " failed: " .. tostring(answered), is_error = true } end
  return amended(context, named, input, result)
end

--- The maximum number of images one snippet can show.
local IMAGES_MOST <const> = 4

--- Keeps the image that `args` holds in base64, `{data}`, for the model to read with the result of the snippet of `context`.
local function showing(context: Tools.Context, args: Json.Value): (Json.Value) | (nil, Failure)
  local fields, _ = Json.to_object(args)
  local given = fields and fields["data"]
  if not (given is string) then return nil, Failure.new("the call holds no image") end
  local bytes, no_base64 = Codec.unbase64(given)
  if bytes == nil then return nil, no_base64 end
  local item, no_image = Attachment.new(bytes, "image")
  if item == nil then return nil, no_image end
  local images: mut {Attachment.Item} = {}
  for _, one in ipairs(context.images or {}) do
    images[#images + 1] = one
  end
  if #images == IMAGES_MOST then
    return nil, Failure.new("a snippet shows at most " .. String.counted(IMAGES_MOST, "image"))
  end
  images[#images + 1] = item
  local unseen = context.unseen
  local why = if unseen ~= nil then unseen(images) else nil end
  if why ~= nil then return nil, Failure.new(why) end
  context.images = images
  return true
end

--- Returns a handler for calls a snippet of `context` makes to the agent: those in `SERVED` and use (a tool call via
--- [`Host.use`]). Each call goes to the guard first and to the amend after, whether it fails or not; use passes the
--- tool's own name. An answer or a shown image changes nothing and is only kept, and program_left only tells a time,
--- so neither hook runs for them. Any other call name is refused before either hook runs.
local function served(context: Tools.Context): Worker.Serve
  return function(name: string, args: Json.Value, budget: Worker.Budget): (Json.Value) | (nil, Failure)
    if name == "use" then return used(context, args, budget) end
    if name == "answer" then
      local fields, _ = Json.to_object(args)
      local text = fields and fields["text"]
      if not (text is string) or text:match("^%s*$") ~= nil then
        return nil, Failure.new("the answer is blank: give the reply's text")
      end
      context.answered = text
      return true
    end
    if name == "show" then return showing(context, args) end
    if name == "program_left" then return budget.program_left() or Json.null end
    local serve = SERVED[name]
    if serve == nil then
      local names: mut {string} = {}
      for known in pairs(SERVED) do
        names[#names + 1] = known
      end
      table.sort(names)
      return nil, Failure.new("the agent serves no call " .. Json.quote(String.as_utf8(name)) .. ": it serves " ..
          table.concat(names, ", ") .. ", use, show and answer")
    end
    local fields, _ = Json.to_object(args)
    local given: {string: Json.Value} = fields or {}
    local refused = blocked(context, name, given)
    if refused ~= nil then return nil, refused end
    local answer, why = serve(context, name, given, budget)
    if context.amend == nil then
      if answer == nil then return nil, why end
      return answer
    end
    local result: Tools.Result = { text = tostring(why), is_error = true }
    if answer ~= nil then
      local encoded, encode_why = Json.encode(answer)
      if encoded == nil then
        return nil, Failure.new("the answer is not JSON: " .. tostring(encode_why))
      end
      result = { text = encoded, is_error = false }
    end
    local text, amend_why = amended(context, name, given, result)
    if text == nil then return nil, amend_why end
    local value, _ = Json.decode(text, { null_value = Json.null })
    return if value == nil then text else value end
  end
end

--- Returns the changes listed in a worker response (`{path, edits = {{old, new}}}` or `{path, lines}`), or nil if
--- there are none.
local function changes_in(given?: Json.Value): {Tools.Change}?
  local list, _ = Json.to_array(given)
  if list == nil or #list == 0 then return nil end
  local out: mut {Tools.Change} = {}
  for _, item in ipairs(list) do
    local c, _ = Json.to_object(item)
    local path = c and c["path"]
    local more = c and c["more"]
    if more is integer then
      out[#out + 1] = { path = "", more = more }
    elseif c ~= nil and path is string then
      local edits, _ = Json.to_array(c["edits"])
      if edits ~= nil then
        local made: mut {AgentEdit.Replacement} = {}
        for _, e in ipairs(edits) do
          local r, _ = Json.to_object(e)
          local old, new = r and r["old"], r and r["new"]
          if old is string and new is string then made[#made + 1] = { old = old, new = new } end
        end
        out[#out + 1] = { path = path, edits = made }
      else
        local lines = c["lines"]
        out[#out + 1] = { path = path, lines = if lines is integer then lines else 0 end }
      end
    end
  end
  return out
end

local function run(input: Tools.Object, context: Tools.Context): Tools.Result
  local code, why = text_of(input, "code")
  if code == nil then return fail(why) end
  local seconds, seconds_why = count(input, "timeout")
  if seconds_why ~= "" then return fail(seconds_why) end
  -- 0 is no limit but the snippet's own, as the schema says.
  local bad_seconds = if seconds == 0 then nil else Poll.timeout_why(seconds) end
  if bad_seconds ~= nil then return fail(bad_seconds) end
  local most, most_why = count(input, "output_bytes")
  if most_why ~= "" then return fail(most_why) end
  if most ~= nil and (most < 1024 or most > RUN_MOST) then
    return fail("output_bytes is " .. tostring(most) .. ": give 1024 to " .. tostring(RUN_MOST))
  end
  local set = context.worker
  if set == nil then return fail("No worker runs snippets here") end
  local answer, run_why = Worker.run(set, code, { cwd = context.cwd, policy = context.policy, commands = context.commands,
    modules = context.modules,
    seconds = seconds or RUN_SECONDS, stopped = context.stopped, serve = served(context) })
  if answer == nil then return fail(tostring(run_why)) end
  -- The checker's rewrites of the snippet's errors ([`cmd/cosmic/agent_worker.tl`]): the model is told what they changed.
  local fixed, _ = Json.to_array(answer["fixed"])
  local rewrites: mut {string} = {}
  for _, line in ipairs(fixed or {}) do
    rewrites[#rewrites + 1] = tostring(line)
  end
  local refused, _ = Json.to_array(answer["refused"])
  if refused ~= nil then
    local told: mut {string} = {}
    for _, line in ipairs(refused) do
      told[#told + 1] = tostring(line)
    end
    if #rewrites > 0 then
      return fail("The checker refused the snippet, so it did not run. It made these rewrites, which keep what it " ..
          "meant; write them this way in the next one:\n" .. table.concat(rewrites, "\n") .. "\nThe errors left, with columns " ..
          "of the rewritten lines:\n" .. table.concat(told, "\n"))
    end
    return fail("The checker refused the snippet, so it did not run:\n" .. table.concat(told, "\n"))
  end
  local trouble = answer["error"]
  local output = answer["output"]
  local said = if output is string then output else "" end
  local written = answer["bytes"]
  local head_bytes, tail_bytes = answer["head_bytes"], answer["tail_bytes"]
  local start, ending, total = said, said, #said
  if answer["cut"] == true and head_bytes is integer and tail_bytes is integer and written is integer then
    start, ending, total = said:sub(1, head_bytes), said:sub(#said - tail_bytes + 1), written
  end
  local text, cut = run_shown(said, start, ending, total, most or RUN_BYTES)
  if answer["cut"] == true then
    text = "[Output cut: " .. (if written is integer then String.counted(written, "byte") .. " written; " else "" end) ..
      "its start and end are shown, and the first 16KB and last 48KB kept in sessions.db.]\n" .. text
  elseif cut then
    text = "[Output cut: its start and end are shown; the whole is kept in sessions.db.]\n" .. text
  end
  local value = answer["value"]
  local listed, _ = Json.to_array(value)
  local strings: mut {string} = {}
  for _, item in ipairs(listed or {}) do
    if item is string then strings[#strings + 1] = item end
  end
  if listed ~= nil and #listed > 0 and #strings == #listed then
    -- A list of strings is shown one per line, as if each were passed to `print`.
    value = table.concat(strings, "\n")
    local shown = if #value > RUN_BYTES then String.cut(value, RUN_BYTES) .. "\n... (" .. String.counted(#value, "byte") ..
        "; the whole is kept in sessions.db)" else value end
    if #value > RUN_BYTES then
      said = said .. "\nReturned:\n" .. value
      cut = true
    end
    text = text .. (if text == "" or text:sub(-1) == "\n" then "" else "\n" end) .. "Returned:\n" .. shown
  elseif value ~= nil then
    local encoded, _ = Json.encode(value)
    local shown = encoded or "?"
    if #shown > RUN_BYTES then
      shown = String.cut(shown, RUN_BYTES) .. " ... (" .. String.counted(#shown, "byte") .. "; the whole is kept in sessions.db)"
      said = said .. "\nReturned: " .. (encoded or "?")
      cut = true
    end
    text = text .. (if text == "" or text:sub(-1) == "\n" then "" else "\n" end) .. "Returned: " .. shown
  end
  if text == "" then text = "(no output)" end
  if #rewrites > 0 then
    text = "[The snippet ran once, with these rewrites, which keep what it meant; what it did is done, so do not " ..
      "run it again:\n" .. table.concat(rewrites, "\n") .. "]\n" .. text
  end
  local r = if answer["ok"] == true then ok(text) else
    fail(text .. (if text:sub(-1) == "\n" then "" else "\n" end) .. "Error: " .. tostring(trouble)) end
  if cut then r.raw = said end
  r.changes = changes_in(answer["changes"])
  if answer["ok"] == true then r.answer = context.answered end
  r.images = context.images
  return r
end

local function string_field(about: string): Json.Value
  return { type = "string", description = about }
end

local function integer_field(about: string): Json.Value
  return { type = "integer", description = about }
end

--- What sessions.db holds, as Host.history tells the model.
local KEPT_TABLES <const> = "Tables: sessions (id, cwd, started (Unix time), model); messages (session, seq, " ..
  "message: the API's JSON); outputs (number (their order), id, session, tool, input (JSON), text, is_error); outputs_fts, trigram " ..
  "FTS5 over outputs.text (rowid = outputs.number): outputs_fts MATCH '\"some text\"' (3 characters or more), " ..
  "snippet(outputs_fts, 0, '>>', '<<', '...', 64), ORDER BY rank. ?1 is this session's id."

--- Returns the run tool's description rendered from its template, with or without `commands`.
local function run_description(commands: boolean): string
  return RunText.render({ kb = RUN_BYTES // 1024, tables = KEPT_TABLES, commands = commands })
end

--- The run tool description when snippets cannot run programs: it omits Host.bash. [`Tools.definitions`] uses it in
--- place of the full text from [`Tools.all`] when the session has no commands.
local RUN_WITHOUT_COMMANDS <const> = run_description(false)

--- The run tool description when snippets may run programs (--commands).
local RUN_TEXT <const> = run_description(true)

--- Every tool, in the order the system prompt lists them.
local ALL <const>: {Tools.Tool} = {
  {
    name = "run",
    snippet = "Run a checked cosmic program in place of many tool calls",
    guidelines = { "Each tool's output is kept in sessions.db: read a cut one with Host.output(id), " ..
        "or find what was seen before with Host.history, rather than running a command or fetching again." },
    -- The words are the text template run_text.tmpl (cosmic.template).
    description = RUN_TEXT,
    schema = Mcp.object_schema({
      code = string_field("The cosmic program, as the body of a file"),
      title = string_field("What this program does, in 3 to 8 words (\"Count the open orders\"): give it always, " ..
          "since the person reads it in place of the code"),
      timeout = integer_field("Seconds, " .. tostring(RUN_SECONDS) .. " by default, 0 for none; past it the " ..
          "snippet is ended"),
      output_bytes = integer_field("About the most bytes of output to show, " .. tostring(RUN_BYTES) ..
          " by default, 1024 to " .. tostring(RUN_MOST)),
    }, { "code" }),
    run = run,
  },
}

--- Returns every tool in a new list that you may change, in the order the system prompt lists them.
---
---     for _, t in ipairs(Tools.all()) do print(t.name) end -- run
function Tools.all(): mut {Tools.Tool}
  local out: mut {Tools.Tool} = {}
  for _, t in ipairs(ALL) do
    out[#out + 1] = t
  end
  return out
end

--- Returns the message for a call to `name` when `name` is not in `tools`. It states that no tool has `name` and
--- lists the `tools` offered to the model so the model's next call picks one.
---
---     print(Tools.unknown(Tools.all(), "bash")) -- Tool bash not found: the tools are run
function Tools.unknown(tools: {Tools.Tool}, name: string): string
  local offered: mut {string} = {}
  for _, t in ipairs(tools) do
    if Tools.for_model(t) then offered[#offered + 1] = t.name end
  end
  if #offered == 0 then return "Tool " .. name .. " not found" end
  return "Tool " .. name .. " not found: the tools are " .. table.concat(offered, ", ")
end

--- Runs the first tool in `tools` named `name` with `input` in `context` and returns its result. If no tool has that
--- name, returns an error result listing the offered tools ([`Tools.unknown`]). If the tool raises, returns that
--- error as an error result.
function Tools.dispatch(tools: {Tools.Tool}, name: string, input: Tools.Object, context: Tools.Context): Tools.Result
  local t = Tools.find(tools, name)
  if t == nil then return fail(Tools.unknown(tools, name)) end
  local ran, result = pcall(t.run, input, context)
  return if ran then result else fail(name .. " raised: " .. tostring(result)) end
end

--- Runs the tool of [`Tools.all`] named `name` on `input` in `context`;
--- an unknown tool is an error result.
function Tools.run(name: string, input: Tools.Object, context: Tools.Context): Tools.Result
  return Tools.dispatch(ALL, name, input, context)
end

--- Returns the description of tool `t` shown to the model. For the run tool's default text, Host.bash is omitted when
--- `commands` is not true, because snippets cannot run programs. A run tool with a custom description keeps it.
function Tools.described(t: Tools.Tool, commands?: boolean): string
  return if t.description == RUN_TEXT and commands ~= true then RUN_WITHOUT_COMMANDS else t.description end
end

--- Returns the tools of [`Tools.all`] with `text` as the run tool's description, used by the model with or without
--- commands.
function Tools.with_run_text(text: string): {Tools.Tool}
  local out: mut {Tools.Tool} = {}
  for _, t in ipairs(ALL) do
    out[#out + 1] = if t.name == "run" then { ...t, description = text } else t end
  end
  return out
end

--- Returns the tools in `tools` that the model may call ([`Tools.for_model`]), formatted for the Messages API. The
--- last tool is marked as a cache breakpoint. Tools come first in a request and stay identical across sessions with
--- the same model and `commands`, regardless of directory or prompt, so sessions share the cached prefix even when
--- the system prompt and messages differ. `commands` sets whether snippets may run programs; without it, run's
--- description omits Host.bash.
function Tools.definitions(tools: {Tools.Tool}, commands?: boolean): Json.Value
  local out: mut {Json.Value} = {}
  local last: mut {string: Json.Value}? = nil
  for _, t in ipairs(tools) do
    if Tools.for_model(t) then
      local def: mut {string: Json.Value} = { name = t.name, description = Tools.described(t, commands), input_schema = t.schema }
      out[#out + 1] = def
      last = def
    end
  end
  if last ~= nil then last["cache_control"] = { type = "ephemeral" } end
  return Json.array(out)
end

return Tools
