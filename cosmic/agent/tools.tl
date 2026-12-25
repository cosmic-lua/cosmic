--- @public
--- The tool of `cosmic agent`: run, which checks and runs a program of cosmic, a snippet, in the session's worker
--- (`cosmic docs cosmic.agent.worker`), under the session's sandbox. The model has no other: it reads, edits and writes
--- files, and runs programs where the session lets it, through the snippet's Host (`cosmic docs cosmic.agent.host`):
--- one environment, not a tool for each thing.
---
---     run    code, title?, timeout?, output_bytes?
---       what it printed, its start and end past 4KB, and the JSON of
---       what it returned; a refused snippet's result is the checker's
---       lines; 120 seconds unless the model says, after which the
---       worker ends
---
--- Each call's whole output is kept in sessions.db
--- (`cosmic docs cosmic.agent.sessions`). Where a call's text is cut, the model reads the id of the
--- whole, so it pulls back what it needs and no more, in a snippet of
--- run: with Host.output, or with Host.history, a read-only query that
--- can use substr() or FTS5 (MATCH, snippet()) over every session's outputs.
---
--- A tool is a value ([`Tools.Tool`]): an agent's `tools` is the list it offers, [`Tools.all`] by default, and a
--- program of its own may add one, for the model or for code to call ([`Host.use`]).
---
---     local agent = Agent.new({ sign = sign, cwd = cwd, tools = Tools.all() })
---
--- A tool that fails says why to the model, which goes on from there.

local AgentMcp = require("cosmic.agent.mcp")
local Attachment = require("cosmic.agent.attachment")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Git = require("cosmic.git")
local AgentGithub = require("cosmic.agent.github")
local type AgentEdit = require("cosmic.edit")
local Json = require("cosmic.json")
local Policy = require("cosmic.agent.policy")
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
    --- The whole output, where `text` holds less of it: it is what the
    --- sessions database keeps, and the model is told its id.
    mut raw?: string
    --- The files a snippet of run changed through Host.edit and Host.write, in order, for a person to see: the model
    --- reads none of it. A snippet stopped, or past its time, answers none.
    mut changes?: {Change}
    --- What a snippet of run gave by [`Host.reply`], where it ran to its end: the turn ends with it, as the model's
    --- reply, and no request asks the model for one.
    mut answer?: string
    --- The images a snippet of run showed the model by [`Host.show`], which reads them with the text.
    mut images?: {Attachment.Item}
  end

  --- A file a snippet changed: an edit's replacements (the lines they change, with one of context, each cut to 4KB), or
  --- the lines a write wrote. It is for a person to see, not a record of every write.
  record Change
    --- The file, as the snippet named it.
    path: string
    --- An edit's replacements; nil for a write.
    edits?: {AgentEdit.Replacement}
    --- How many lines a write wrote; nil for an edit.
    lines?: integer
    --- How many changes more the answer had no room for, in a last Change of no path.
    more?: integer
  end

  --- Where a tool runs: the working directory, the database of the
  --- sessions kept and the current one's id (nil where none is). The
  --- sandbox is not put on a tool from outside: a tool of your own that
  --- reads or writes a path makes it absolute from `context.cwd` and acts
  --- through `Sandbox.dir(context.policy, path, action, context.cwd)`,
  --- which checks it and opens its directory with no link followed, so
  --- the program cannot swap a link in between.
  record Context
    --- The working directory, which a relative path is from.
    cwd: string
    --- The sessions database, for a snippet's history and output calls; nil for none.
    db?: Sqlite.Handle
    --- The session's id: `?1` to a history query.
    session?: integer
    --- What the tools are held to (cosmic.agent.policy); nil for nothing.
    policy?: Sandbox.Policy
    --- The worker run sends its snippets to (cosmic.agent.worker); nil for none.
    worker?: Worker.Set
    --- The MCP servers a snippet may call (cosmic.agent.mcp); nil for none.
    mcp?: AgentMcp.Set
    --- What pushes the working directory's branches to its origin on GitHub and opens pull requests of them
    --- (cosmic.agent.github), for git.push and github.pr; nil for no GitHub credential.
    github?: AgentGithub.Forge
    --- Asks whoever decides to open `path` (absolute) to the tools, with `letters` of `rwxc`, and waits for the answer:
    --- why it is not opened, nil where it is, from the next tool call on. Nil where the sandbox stays as it is.
    request?: function(path: string, letters: string): string?
    --- Whether the user stopped the turn: a tool that waits asks it, and
    --- ends its wait when it says so.
    stopped?: function(): boolean
    --- When the turn's time runs out ([`Clock.monotonic_ns`]), where its
    --- budget limits it: a command that waits is ended then. Nil for no limit.
    deadline_ns?: integer
    --- Whether a snippet of run may run programs ([`Worker.Options`] `commands`, by Host.bash). Nil is false. A run
    --- whose commands differ from those its worker was started with starts a new one.
    commands?: boolean
    --- What a snippet of run may load code from ([`Worker.Options`] `modules`); nil is [`Worker.MODULES`].
    modules?: {string}
    --- The tools the agent offers; every tool ([`Tools.all`]) where nil.
    --- A tool's hints name only tools offered.
    tools?: {Tool}
    --- What a snippet's call of the agent is asked first (the agent's
    --- `before`, as a call by code): nil lets it run, a string is why
    --- not, raised in the snippet; a raise blocks it too. `name` is the
    --- call's: history, git.add, git.commit, git.push, github.pr, mcp.servers, mcp.tools, mcp.call or access.request, or the name of a tool code may call ([`Tools.for_code`])
    --- that the snippet called by [`Host.use`], a name the snippet chose
    --- only among those. `input` is
    --- the arguments it sent, `{}` where they are no object, unchecked:
    --- history's `{query}`, git.add's `{paths}`, git.commit's `{message}`, git.push's `{branch}`, github.pr's `{branch, title, body?, base?, draft?}`, mcp's
    --- `{server?, tool?, arguments?}`.
    --- Calls may come at once, from a snippet's tasks, and while its
    --- time runs.
    guard?: function(name: string, input: Object): string?
    --- What a snippet's call of the agent that ran is given to before
    --- the snippet reads it (the agent's `after`): its result as JSON
    --- text (escaped as JSON is), or its failure as an error result; the
    --- result it returns is what the snippet reads, as JSON where it is
    --- JSON, else as a string, and an error result raises in the
    --- snippet. `raw` is not read. A raise fails the call.
    amend?: function(name: string, input: Object, result: Result): Result
    --- What a snippet gave by [`Host.reply`] as its answer to the user, where it gave one: the turn ends with it.
    mut answered?: string
    --- Why the model cannot be shown `images`, those of this call; nil where it can. Nil for no reason ever.
    unseen?: function(images: {Attachment.Item}): string?
    --- The images a snippet gave by [`Host.show`].
    mut images?: {Attachment.Item}
  end

  --- A path a call touches, and how: one of [`Sandbox.permits`]'s actions.
  --- A call that does more than one thing to a path touches it once for each.
  record Touch
    --- The absolute path, with no `.` or `..` in it, but its links not
    --- followed: check it with [`Sandbox.permits`], which follows them.
    path: string
    --- "read", "write", "run", "create" or "remove".
    action: string
  end

  --- One tool: what the model reads of it, and what does it. Make one of
  --- your own to give an agent a tool of its own.
  ---
  ---     local none: {string: Json.Value} = {}
  ---     local now: Tools.Tool = { name = "now", snippet = "Say the time", guidelines = {},
  ---       description = "The time, in seconds since 1970.", schema = { type = "object", properties = none },
  ---       run = function(_: Tools.Object, _: Tools.Context): Tools.Result
  ---         return { text = tostring(Clock.now_ns() // Clock.seconds(1)), is_error = false }
  ---       end }
  record Tool
    --- The name the model calls it by: unique among an agent's tools, of
    --- letters, digits, `_` and `-`, at most 64 (as the API takes it).
    name: string
    --- Its line in the system prompt's list of tools.
    snippet: string
    --- What it adds to the system prompt's rules.
    guidelines: {string}
    --- What the model reads of it in the request.
    description: string
    --- The JSON schema of its input.
    schema: Object
    --- Does it, in `context`. It never raises: what goes wrong is a
    --- result marked as an error.
    run: function(input: Object, context: Context): Result
    --- The paths a call of it with `input` touches, from `cwd`, for a
    --- hook to check ([`Check.paths`]); nil for a tool that touches none
    --- the hook can see.
    paths?: function(input: Object, cwd: string): {Touch}
    --- Who may call it; "model" where nil. A tool code may call is called from a snippet of run with
    --- `Host.use(name, input)`, under the same `before` and `after` as the model's calls, as a call by code; one
    --- for code alone is not offered to the model, which reads of it only in the system prompt. A call by code
    --- runs in the agent, outside the snippet's sandbox, so the tool checks its paths itself ([`Sandbox.permits`]), as
    --- read does; it is held to the snippet's time (`stopped`, `deadline_ns`) and given no worker; and the tasks of
    --- one snippet may call it at once. A name of a host call (history, git.add, ...) is refused to code.
    callers?: Callers
  end
end

local function ok(text: string): Tools.Result
  return { text = text, is_error = false }
end

local function fail(text: string): Tools.Result
  return { text = text, is_error = true }
end

--- The first of `tools` named `name`, or nil.
function Tools.find(tools: {Tools.Tool}, name: string): Tools.Tool?
  for _, t in ipairs(tools) do
    if t.name == name then return t end
  end
  return nil
end

--- Whether the model may call `t` ([`Tools.Callers`]).
function Tools.for_model(t: Tools.Tool): boolean
  return t.callers ~= "code"
end

--- Whether code, a snippet of run, may call `t` ([`Tools.Callers`]).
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

--- The most bytes of a snippet's output run gives the model: a snippet prints what it needs. Each byte shown is written
--- to the prompt cache once and read again on every later request of the turn; the whole is kept in sessions.db, which
--- Host.output reads.
local RUN_BYTES <const> = 4 * 1024
--- How long a snippet may run, in seconds, unless the model says.
local RUN_SECONDS <const> = 120

--- The most bytes of a snippet's output the model may ask run for.
local RUN_MOST <const> = 64 * 1024

--- An output within about `most` bytes: all of `text` where it fits, else the first quarter of `start` and the last three
--- of `ending`, each cut at a line's end or start where one is near, with a line between them that says how many of the
--- `total` bytes written were cut; and whether it was cut. `start` and `ending` are `text` but where the worker cut it.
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

--- The values `statement` runs with for a history query: `?1` is
--- `session`, where there is one, and any other parameter is NULL.
local function session_values(statement: Sqlite.Statement, session?: integer): {Sqlite.Param}
  local values: mut {Sqlite.Param} = {}
  for index = 1, statement:parameters() do
    values[index] = if index == 1 and session ~= nil then session else Sqlite.NULL end
  end
  return values
end

--- The sessions database of `context`, opened again read-only, so a query cannot change what is kept; or why it is not.
local function reader_of(context: Tools.Context, limit_ns?: integer): (Sqlite.Handle) | (nil, string)
  local db = context.db
  if db == nil then return nil, "no sessions are kept here" end
  local files, files_why = db:rows("SELECT file FROM pragma_database_list WHERE name = 'main'")
  if files == nil then return nil, tostring(files_why) end
  local main = files[1]
  local file = if main ~= nil then main:text(1) else "" end
  if file == "" then return nil, "the sessions database has no file to read" end
  -- Held to queries: a read-only open holds for the main database alone, where ATTACH, VACUUM INTO and a temp table
  -- would still write.
  local reader, open_why = Sqlite.open(file, { reads_only = true })
  if reader == nil then return nil, tostring(open_why) end
  -- A query that runs past its time, or one Ctrl-C stops (the turn holds a guard), fails rather than hold the agent.
  reader:time_limit(limit_ns)
  return reader
end

--- The most bytes of the JSON of the rows a snippet's history call gets: well within the line of 1MB the
--- worker's response line may be, should the snippet return them.
local MAX_REPLY <const> = 512 * 1024

--- The rows of `query` on `db`, each an object of its columns, for a snippet's history call; `?1` is `session`. It stops
--- between rows once `over` is true: the snippet's time ran out, or the user stopped the turn; a step that runs past
--- the time `db` was given, or that Ctrl-C stops, fails ([`Sqlite.Handle.time_limit`]).
local function objects_of(db: Sqlite.Handle, query: string, session: integer?, over: function(): boolean):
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

--- What `cosmic <verb> <args>` did, run for a snippet of `context` ([`Worker.program`]): in the session's directory,
--- under its policy, with no program runnable but this one, for the time the snippet has left; as Host.Ran.
local function ran_cosmic(context: Tools.Context, given: {string: Json.Value}, budget: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local verb = given["verb"]
  if not (verb is string) or VERBS[verb] ~= true then
    return nil, Failure.new("the call names no verb a snippet may run: uses, test, fix or build")
  end
  local words: mut {string} = { verb }
  local listed, _ = Json.to_array(given["args"])
  for _, word in ipairs(listed or {}) do
    if not (word is string) then return nil, Failure.new("an argument is no string") end
    if verb == "build" then return nil, Failure.new("cosmic build takes no arguments here") end
    -- A word is a name or a path in the tree, not a flag nor a path out of it.
    -- uses takes --json and --unused before its words, fix --rename alone.
    local last = words[#words]!
    local leading = #words == 1 or (verb == "uses" and (last == "--json" or last == "--unused"))
    local flag = leading and ((verb == "uses" and (word == "--unused" or word == "--json")) or
      (verb == "fix" and #words == 1 and word == "--rename"))
    if (not flag and word:sub(1, 1) == "-") or word:sub(1, 1) == "/" or word == ".." or word:find("^%.%./") ~= nil or
        word:find("/%.%./") ~= nil or word:find("/%.%.$") ~= nil then
      return nil, Failure.new("cosmic " .. verb .. ": " .. word .. " is no name or path in the tree")
    end
    words[#words + 1] = word
  end
  if verb == "fix" and not (#words == 3 and words[2] == "--rename") then
    return nil, Failure.new("cosmic fix runs here only as fix --rename Old=new (Host.rename)")
  end
  local set = context.worker
  if set == nil then return nil, Failure.new("no worker runs snippets here") end
  local res, why = Worker.program(set, words, context.cwd, context.policy, budget.left())
  if res == nil then return nil, Failure.new("cosmic " .. verb .. ": " .. tostring(why)) end
  local out: mut {string: Json.Value} = { output = String.as_utf8(res.stdout or ""), cut = res.truncated, ok = res.ok,
    timed_out = res.timed_out }
  local code, signal = res.code, res.signal
  if code ~= nil then out["code"] = code end
  if signal ~= nil then out["signal"] = signal end
  return out
end

--- Why the policy of `context` refuses the call `name`, which changes the repository or what it is shared as: it
--- lets the snippet read the working directory alone (--sandbox read). Nil where it lets it write.
local function read_alone(context: Tools.Context, name: string): Failure?
  local policy = context.policy
  if policy == nil then return nil end
  if Sandbox.allows(policy, context.cwd, "w").ok then return nil end
  return Failure.new(name .. ": the sandbox lets this session read the working directory alone")
end

--- The repository around the working directory, for a call the agent's own process serves: refused where it is not that
--- directory's own ([`Policy.foreign`]).
local function own_repository(context: Tools.Context, name: string): (Git.Repo) | (nil, Failure)
  local repo, why = Git.open(context.cwd, { plain = true })
  if repo == nil then return nil, why end
  local foreign = Policy.foreign(repo)
  if foreign ~= nil then
    return nil, Failure.new(name .. ": the agent does not use this repository: " .. foreign)
  end
  return repo
end

--- What `git.add` or `git.commit` did, for a snippet of `context`, in the agent's own process: the snippet's policy
--- holds the repository to read alone (cosmic.agent.policy), so that no hook or filter is written there, and the
--- agent writes for it what cosmic.git writes, running no git program. Refused where the policy does not let the
--- snippet write the working directory (--sandbox read). An add ends with the snippet's time, `budget`, with nothing
--- staged: what it reads of the worktree (attributes, the files) is the snippet's to choose.
local function served_git(context: Tools.Context, name: string, given: {string: Json.Value}, budget: Worker.Budget):
    (Json.Value) | (nil, Failure)
  local read_only = read_alone(context, name)
  if read_only ~= nil then return nil, read_only end
  local repo, open_why = own_repository(context, name)
  if repo == nil then return nil, open_why end
  if name == "git.add" then
    local listed, _ = Json.to_array(given["paths"])
    if listed == nil then return nil, Failure.new("git.add: the call has no list of paths") end
    local paths: mut {string} = {}
    for _, path in ipairs(listed) do
      if not (path is string) then return nil, Failure.new("git.add: a path is no string") end
      paths[#paths + 1] = path
    end
    local added, why = repo:add(paths, { timeout_ns = budget.left() })
    if added == nil then return nil, why end
    return true
  end
  local message = given["message"]
  if not (message is string) then return nil, Failure.new("git.commit: the call has no message") end
  local oid, why = repo:commit({ message = message })
  if oid == nil then return nil, why end
  return oid
end

--- What `git.push` or `github.pr` did, for a snippet of `context`, in the agent's own process, which alone holds the
--- GitHub credential: the branch pushed and its commit, or the pull request's number and page. Refused where no
--- credential is set, or where the policy does not let the snippet write the working directory (--sandbox read).
local function served_github(context: Tools.Context, name: string, given: {string: Json.Value}):
    (Json.Value) | (nil, Failure)
  local forge = context.github
  if forge == nil then
    return nil, Failure.new(name .. ": no GitHub credential is set: the agent's user sets GITHUB_TOKEN, or " ..
        "GITHUB_APP_CLIENT_ID and GITHUB_APP_KEY_FILE, or signs in with `cosmic agent key github`")
  end
  local read_only = read_alone(context, name)
  if read_only ~= nil then return nil, read_only end
  local repo, open_why = own_repository(context, name)
  if repo == nil then return nil, open_why end
  local branch = given["branch"]
  if not (branch is string) then return nil, Failure.new(name .. ": the call names no branch") end
  if name == "git.push" then
    local pushed, why = AgentGithub.push(forge, repo, branch)
    if pushed == nil then return nil, why end
    return { branch = pushed.branch, oid = pushed.oid }
  end
  local title, body, base, draft = given["title"], given["body"], given["base"], given["draft"]
  if not (title is string) then return nil, Failure.new("github.pr: the call has no title") end
  if body ~= nil and not (body is string) then
    return nil, Failure.new("github.pr: the body is no string")
  end
  if base ~= nil and not (base is string) then
    return nil, Failure.new("github.pr: the base is no string")
  end
  if draft ~= nil and not (draft is boolean) then
    return nil, Failure.new("github.pr: draft is no boolean")
  end
  local pull, why = AgentGithub.pull(forge, repo, { branch = branch, title = title,
    body = if body is string then body else nil end, base = if base is string then base else nil end,
    draft = if draft is boolean then draft else nil end })
  if pull == nil then return nil, why end
  return { number = pull.number, url = pull.url }
end

--- What a request to open a path to the sandbox answers: true, or nil and why it stays closed.
local function served_request(context: Tools.Context, given: {string: Json.Value}): (Json.Value) | (nil, Failure)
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

--- What serves the calls a snippet of `context` makes of the agent, as they come, with no guard: history (a
--- read-only query of sessions.db), git's add, commit and push, GitHub's pull requests, and the MCP servers.
local function served_unguarded(context: Tools.Context): Worker.Serve
  return function(name: string, args: Json.Value, budget: Worker.Budget): (Json.Value) | (nil, Failure)
    local fields, _ = Json.to_object(args)
    local given: {string: Json.Value} = fields or {}
    if name == "history" then
      local query = given["query"]
      if not (query is string) then return nil, Failure.new("the call has no query") end
      local reader, open_why = reader_of(context, budget.left())
      if reader == nil then return nil, Failure.new(open_why) end
      local rows, why = objects_of(reader, query, context.session, budget.over)
      local _, _ = reader:close()
      if rows == nil then return nil, why end
      return rows
    end
    if name == "cosmic" then return ran_cosmic(context, given, budget) end
    if name == "git.add" or name == "git.commit" then
      return served_git(context, name, given, budget)
    end
    if name == "git.push" or name == "github.pr" then return served_github(context, name, given) end
    if name == "access.request" then return served_request(context, given) end
    if name ~= "mcp.servers" and name ~= "mcp.tools" and name ~= "mcp.call" then
      return nil, Failure.new("the agent serves no call " .. Json.quote(String.as_utf8(name)) ..
          ": it serves history, cosmic, git.add, git.commit, git.push, github.pr, access.request, " ..
          "mcp.servers, mcp.tools, mcp.call and use")
    end
    local set = context.mcp
    if name == "mcp.servers" then
      if set == nil then return Json.array({}) end
      return AgentMcp.listed(set)
    end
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
      if arguments == nil then return nil, Failure.new("the call's arguments are no object") end
      local result, why = AgentMcp.call(set, server, tool, arguments)
      if result == nil then return nil, why end
      answer = result
    end
    local text, encode_why = Json.encode(answer)
    if text == nil then
      return nil, Failure.new("the answer is no JSON: " .. tostring(encode_why))
    end
    if #text > MAX_REPLY then
      return nil, Failure.new("the answer is " .. String.counted(#text, "byte") .. " of JSON, more than the " ..
          String.counted(MAX_REPLY, "byte") .. " a reply holds")
    end
    return answer
  end
end

--- The calls a snippet may make of the agent, each by the name its guard and amend know it by.
local SERVED <const>: {string: boolean} = {
  ["history"] = true, ["cosmic"] = true,
  ["git.add"] = true, ["git.commit"] = true, ["git.push"] = true, ["github.pr"] = true,
  ["mcp.servers"] = true, ["mcp.tools"] = true, ["mcp.call"] = true, ["access.request"] = true,
}

--- What `context`'s amend makes of the host call `name` with `given`, whose result is `result`: the value the
--- snippet reads, or nil and why. An amend that raises, or returns no text, makes the call fail.
local function amended(context: Tools.Context, name: string, given: Tools.Object, result: Tools.Result):
    (Json.Value) | (nil, Failure)
  local amend = context.amend
  if amend == nil then return nil, Failure.new("no amend") end
  local amend_ran, made = pcall(amend, name, given, result)
  if not amend_ran then
    return nil, Failure.new("the agent's after hook failed: " .. tostring(made))
  end
  local text = made.text
  if not (text is string) then
    return nil, Failure.new("the agent's after hook answered no text")
  end
  if made.is_error then return nil, Failure.new(text) end
  if #text > MAX_REPLY then
    return nil, Failure.new("the after hook's answer is " .. String.counted(#text, "byte") .. ", more than the " ..
        String.counted(MAX_REPLY, "byte") .. " a reply holds")
  end
  local value, _ = Json.decode(text, { null_value = Json.null })
  if value == nil then return text end
  return value
end

--- What a tool code may call ([`Tools.for_code`]) returns to a snippet of `context` that calls it with `args`,
--- `{name, input}` ([`Host.use`]): its text, or its error result as a failure. The call is asked of the guard first,
--- and given to the amend after, by the tool's own name, as the model's calls of it are.
local function used(context: Tools.Context, args: Json.Value, budget: Worker.Budget): (Json.Value) | (nil, Failure)
  local fields, _ = Json.to_object(args)
  local given: {string: Json.Value} = fields or {}
  local named = given["name"]
  if not (named is string) then return nil, Failure.new("the call names no tool") end
  local t = Tools.find(context.tools or {}, named)
  -- A host call's name is the host call's: a hook told it could not tell the two apart.
  if t ~= nil and Tools.for_code(t) and SERVED[named] == true then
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
  if input == nil then return nil, Failure.new("the call's input is no object") end
  local guard = context.guard
  if guard ~= nil then
    local guard_ran, reason = pcall(guard, named, input)
    if not guard_ran then
      return nil, Failure.new("Blocked: the agent's before hook failed: " .. tostring(reason))
    end
    if reason ~= nil then return nil, Failure.new("Blocked: " .. tostring(reason)) end
  end
  -- The tool runs in the agent, outside the snippet's sandbox, held to the snippet's time, with no worker: the
  -- snippet that called it holds the worker until it returns.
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
  local amend = context.amend
  if amend ~= nil then
    local amend_ran, made = pcall(amend, named, input, result)
    if not amend_ran then
      return nil, Failure.new("the agent's after hook failed: " .. tostring(made))
    end
    if not (made.text is string) then
      return nil, Failure.new("the agent's after hook answered no text")
    end
    result = made
  end
  if result.is_error then return nil, Failure.new(result.text) end
  if #result.text > MAX_REPLY then
    return nil, Failure.new("the tool's answer is " .. String.counted(#result.text, "byte") .. ", more than the " ..
        String.counted(MAX_REPLY, "byte") .. " a reply holds")
  end
  return result.text
end

--- The most images one snippet shows.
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

--- What serves the calls a snippet of `context` makes of the agent (history, a read-only query of sessions.db,
--- git.add, git.commit, git.push, github.pr, mcp.servers, mcp.tools, mcp.call, and use, a tool's call by
--- [`Host.use`]), each asked of its guard first and given to its amend after, failed or not; use by the tool's own
--- name. An answer and an image to show change nothing, and are only kept. A call of no other name is refused before
--- either is asked.
local function served(context: Tools.Context): Worker.Serve
  local answer_of = served_unguarded(context)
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
    if SERVED[name] ~= true then
      return nil, Failure.new("the agent serves no call " .. Json.quote(String.as_utf8(name)) ..
          ": it serves history, cosmic, git.add, git.commit, git.push, github.pr, mcp.servers, " ..
          "mcp.tools, mcp.call, use, show " ..
          "and answer")
    end
    local fields, _ = Json.to_object(args)
    local given: {string: Json.Value} = fields or {}
    local guard = context.guard
    if guard ~= nil then
      local guard_ran, reason = pcall(guard, name, given)
      if not guard_ran then
        return nil, Failure.new("Blocked: the agent's before hook failed: " .. tostring(reason))
      end
      if reason ~= nil then return nil, Failure.new("Blocked: " .. tostring(reason)) end
    end
    local answer, why = answer_of(name, args, budget)
    if context.amend == nil then
      if answer == nil then return nil, why end
      return answer
    end
    if answer == nil then
      return amended(context, name, given, { text = tostring(why), is_error = true })
    end
    local text, encode_why = Json.encode(answer)
    if text == nil then
      return nil, Failure.new("the answer is no JSON: " .. tostring(encode_why))
    end
    return amended(context, name, given, { text = text, is_error = false })
  end
end

--- The changes an answer of the worker names (`{path, edits = {{old, new}}}` or `{path, lines}`); nil for none.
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
          "meant; write them so in the next one:\n" .. table.concat(rewrites, "\n") .. "\nThe errors left, with columns " ..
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
    -- A list of strings is lines to read, so it shows one a line, as `print` of each would.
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

local function schema(properties: {string: Json.Value}, required: {string}): Tools.Object
  local names: mut {Json.Value} = {}
  for _, r in ipairs(required) do
    names[#names + 1] = r
  end
  return { type = "object", properties = properties, required = Json.array(names) }
end

--- What sessions.db holds, as Host.history tells the model.
local KEPT_TABLES <const> = "Tables: sessions (id, cwd, started (Unix time), model); messages (session, seq, " ..
  "message: the API's JSON); outputs (id, session, tool, input (JSON), text, is_error); outputs_fts, trigram " ..
  "FTS5 over outputs.text (rowid = outputs.id): outputs_fts MATCH '\"some text\"' (3 characters or more), " ..
  "snippet(outputs_fts, 0, '>>', '<<', '...', 64), ORDER BY rank. ?1 is this session's id."

--- The description of the run tool, with or without `commands`: its template, filled.
local function run_description(commands: boolean): string
  return RunText.render({ kb = RUN_BYTES // 1024, tables = KEPT_TABLES, commands = commands })
end

--- The run text where a snippet runs no program: it names no Host.bash. [`Tools.definitions`] shows it in place of
--- the full text, which [`Tools.all`] gives, where the session has no commands.
local RUN_WITHOUT_COMMANDS <const> = run_description(false)

--- The run text where a snippet may run programs (--commands), as run's description.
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
    schema = schema({
      code = string_field("The cosmic program, as the body of a file"),
      title = string_field("What this program does, in 3 to 8 words (\"Count the open orders\"): give it always, " ..
          "since the person reads it in place of the code"),
      timeout = integer_field("Seconds, " .. tostring(RUN_SECONDS) .. " by default, 0 for none; past it the " ..
          "worker ends"),
      output_bytes = integer_field("About the most bytes of output to show, " .. tostring(RUN_BYTES) ..
          " by default, 1024 to " .. tostring(RUN_MOST)),
    }, { "code" }),
    run = run,
  },
}

--- Every tool, in the order the system prompt lists them: a new list,
--- yours to change.
---
---     for _, t in ipairs(Tools.all()) do print(t.name) end -- run
function Tools.all(): mut {Tools.Tool}
  local out: mut {Tools.Tool} = {}
  for _, t in ipairs(ALL) do
    out[#out + 1] = t
  end
  return out
end

--- What a call of `name`, which none of `tools` is, is answered: that no tool has the name, and the names of those
--- offered to the model, so its next call names one.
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

--- What the first of `tools` named `name` answers for `input` in `context`; a name none of them has is an
--- error result that lists the names offered ([`Tools.unknown`]).
function Tools.dispatch(tools: {Tools.Tool}, name: string, input: Tools.Object, context: Tools.Context): Tools.Result
  local t = Tools.find(tools, name)
  if t == nil then return fail(Tools.unknown(tools, name)) end
  return t.run(input, context)
end

--- Runs the tool of [`Tools.all`] named `name` on `input` in `context`;
--- an unknown tool is an error result.
function Tools.run(name: string, input: Tools.Object, context: Tools.Context): Tools.Result
  return Tools.dispatch(ALL, name, input, context)
end

--- What the model reads of the tool `t`: its description, where a run tool's stock text names no Host.bash without
--- `commands`, since a snippet then runs no program. A run tool given a description of its own keeps it.
function Tools.described(t: Tools.Tool, commands?: boolean): string
  return if t.description == RUN_TEXT and commands ~= true then RUN_WITHOUT_COMMANDS else t.description end
end

--- The tools of [`Tools.all`] with `text` for run's description: what the model reads of it, with or without commands.
function Tools.with_run_text(text: string): {Tools.Tool}
  local out: mut {Tools.Tool} = {}
  for _, t in ipairs(ALL) do
    out[#out + 1] = if t.name == "run" then { ...t, description = text } else t end
  end
  return out
end

--- The tools of `tools` the model may call ([`Tools.for_model`]), as the Messages API takes them. The last is a cache breakpoint: the tools come first in a request, and
--- are the same in every session of a model with the same `commands` whatever its directory and prompt, so each session
--- reads them from the cache another wrote, where the project's instructions in the system prompt and the messages after them differ.
--- `commands` says whether a snippet may run programs: without it, run's description names no Host.bash.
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
