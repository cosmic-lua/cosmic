--- @public
--- Host calls for snippets running in cosmic agent's `run` tool. These are calls the worker cannot make in its
--- sandbox, so the agent serves them in its own process. Each call goes to the agent as a line beside the worker's
--- response line, and the snippet waits for the reply. The agent checks each call like a tool input and serves only
--- what it offers.
---
--- [`Host.call`] returns a failure. [`Host.describe`], [`Host.declaration`], [`Host.modules`], [`Host.docs`], and
--- [`Host.source`] return a plain string to print, describing why if they fail. Every other call raises on failure.
--- Its message starts with "host:", or "mcp: <server>.<tool>:" when an MCP tool fails or returns no
--- `structuredContent`. A snippet reads their values without assert:
---
---     local Host = require("cosmic.agent.host")
---     local rows = Host.history("SELECT tool, count(*) AS n FROM outputs WHERE session = ?1 GROUP BY tool")
---     for _, row in ipairs(rows) do print(row["tool"], row["n"]) end
---
--- A snippet reaches the agent's MCP servers ([`cosmic.agent.mcp`]) the same way. It requires a server's module,
--- whose functions are the server's tools, typed by their schemas ([`cosmic.agent.mcp_module`]):
---
---     local notes = require("mcp.notes")
---     print(notes.search({ query = "teal" }).text)
---
--- [`Host.search`] finds and ranks tools that fit a task across all servers. [`Host.describe`] shows the Teal
--- declaration for one tool, so a snippet reads only what it needs instead of every server's module:
---
---     local Host = require("cosmic.agent.host")
---     for _, found in ipairs(Host.search("open issues").found) do print(found.server, found.name, found.about) end
---     print(Host.describe("github", "list_issues"))
---
--- [`Host.declaration`] shows a whole module's Teal. Beneath it, [`Host.tools`] lists a server's tools and
--- [`Host.tool`] calls one with any arguments.
---
--- [`Host.modules`] lists the modules a snippet can require. [`Host.docs`] formats a module's function summaries, a
--- single function's full docs (like `cosmic docs`), or functions matching a search word. Both read this binary's
--- docs without calling the agent.
---
--- With commands (--commands), [`Host.bash`] runs a program in the snippet's sandbox and returns its output and exit
--- status:
---
---     local ran = Host.bash("git status --short")
---     for line in ran.output:gmatch("[^\n]+") do print(line) end
---
--- Calls made from tasks in a single [`Poll.run`] run concurrently, and the agent serves each as it can so calls
--- waiting on a server overlap:
---
---     local got: mut {integer: string} = {}
---     Poll.run(function()
---       for i = 1, 3 do local _ = Poll.spawn(function() got[i] = notes.get({ id = i }).text end) end
---     end)
---
--- [`Host.git_status`], [`Host.git_diff`], [`Host.git_log`], [`Host.git_add`], and [`Host.git_commit`] read and
--- commit a repository using [`cosmic.git`] in the snippet's sandbox. No git binary, hook, or filter runs:
---
---     Host.git_add({ "text.tl" })
---     print(Host.git_commit("text: note the trim rule"))
---
--- If the agent's user configured a GitHub credential, [`Host.git_push`] pushes HEAD to a branch on the origin and
--- [`Host.github_pr`] opens a draft pull request for it. The agent's own process runs both, so the credential never
--- reaches the snippet:
---
---     Host.git_push("agent/trim")
---     print(Host.github_pr({ branch = "agent/trim", title = "Trim lines" }).url)
---
--- A snippet cannot access files outside the working directory. On Linux, when `cosmic agent chat` or `--auto` runs
--- in its sandbox, [`Host.request_access`] asks the user to grant access:
---
---     Host.request_access("/home/ada/data", "r")
---
--- A snippet reads files in its own process using the standard library: [`Fs.read`], [`Shell.find`], [`Shell.lines`],
--- and [`Shell.grep`]. Append `!` (`local text = Fs.read(path)!`) to raise on failure. For other command-line tasks
--- (sed, wc, sort, uniq, sqlite3, sha256sum), require the matching module: [`cosmic.shell`], [`cosmic.sqlite`], or
--- [`cosmic.hash`]. [`Host.source`] returns a single declaration from a Teal file by name instead of a line range.
--- Change files with [`Host.edit`] (exact text) or [`Host.write`] (whole file), which report the changes to the
--- agent.
---
--- Outside a worker, no agent replies and every call raises.

local Check = require("cosmic.check")
local Edit = require("cosmic.edit")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local type Doc = require("cosmic.doc")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Shell = require("cosmic.shell")
local Signal = require("cosmic.signal")
local Json = require("cosmic.json")
local McpModule = require("cosmic.agent.mcp_module")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Template = require("cosmic.template")
local Worker = require("cosmic.agent.worker")

local record Host
  --- A row from [`Host.history`], mapping column names to values. Integers and reals are numbers, NULL is
  --- [`Json.null`], and text or blobs are UTF-8 strings ([`String.as_utf8`]). Duplicate column names collide, so
  --- alias them with `AS`.
  type Row = {string: Json.Value}

  --- Reply from an MCP server tool call, as returned by [`Host.tool`].
  record Result
    --- The text of all text blocks, one after another on separate lines.
    text: string
    --- Raw content blocks returned by the server, such as `{type = "text", text = ...}` for text.
    content: {{string: Json.Value}}
    --- The `structuredContent` field, if the server returned one.
    structured?: Json.Value
  end

  --- A tool [`Host.search`] found.
  record Found
    --- The MCP server that provides the tool: `require("mcp." .. server)`.
    server: string
    --- Its name in that module.
    name: string
    --- Its name as the server lists it, which [`Host.describe`] and [`Host.tool`] take.
    tool: string
    --- The start of its description, on one line.
    about: string
    --- The Teal of its function, with the records it takes and returns ([`Host.describe`]).
    teal: string
  end

  --- How [`Host.bash`] runs a command.
  record BashOptions
    --- Maximum run time in seconds, from 1 second to about 24 days ([`Poll.MOST_SECONDS`]). When nil, only the
    --- snippet's own limit applies, and a command that reaches that limit raises with what it wrote.
    timeout?: integer
  end

  --- The result of a [`Host.bash`] command.
  record Ran
    --- Combined standard output and standard error, as UTF-8. Keeps the last 16MB if the command wrote more.
    output: string
    --- Whether the command wrote more than `output` holds and the start was discarded.
    cut: boolean
    --- The exit status, or nil if a signal ended the command.
    code?: integer
    --- The signal that ended the command, or nil if it exited.
    signal?: integer
    --- Whether the command exited 0 before timing out.
    ok: boolean
    --- Whether the command ran past its timeout and was ended.
    timed_out: boolean
  end

  --- A branch [`Host.git_push`] pushed.
  record Pushed
    --- The branch: `agent/trim`.
    branch: string
    --- The commit it is at now.
    oid: string
  end

  --- A pull request for [`Host.github_pr`] to open from a pushed branch.
  record NewPull
    --- The branch [`Host.git_push`] pushed.
    branch: string
    --- Its title.
    title: string
    --- Its description, in Markdown.
    body?: string
    --- The branch to merge into, or the origin's default when nil.
    base?: string
    --- Whether to open as a draft. Defaults to true when nil.
    draft?: boolean
  end

  --- A pull request [`Host.github_pr`] opened.
  record Pull
    --- Its number: 1 for `#1`.
    number: integer
    --- Its page.
    url: string
  end

  --- One replacement for [`Host.edit`]: replaces the single occurrence of `old` in the file with `new`.
  type Replacement = Edit.Replacement

  --- A line [`Host.uses`] found ([`Shell.Hit`]).
  type Hit = Shell.Hit

  --- What [`Host.search`] found.
  record Searched
    --- The tools that fit, best first.
    found: {Found}
    --- Each server that could not list its tools, and why. Its tools are not in `found`.
    skipped: {string}
  end

  --- What [`Host.search`] looks in, and how much it returns.
  record SearchOptions
    --- The one server to search; nil for every server.
    server?: string
    --- Maximum number of tools to return, 1 or more. Defaults to 8.
    limit?: integer
  end

  --- Sends a call to the agent and returns its reply. Connected by the worker with [`Host.connect`].
  type Transport = function(name: string, args: Json.Value): (Json.Value) | (nil, Failure)

  --- A change that Host.edit or Host.write made to `path`: either the replacements of an edit or the line count of a
  --- write. It shows a person what a snippet changed, not every write, because a snippet can also write with Fs.
  record Change
    --- The file, as the snippet named it.
    path: string
    --- An edit's replacements; nil for a write.
    edits?: {Replacement}
    --- How many lines a write wrote; nil for an edit.
    lines?: integer
  end

  --- Callback that receives each change ([`Host.connect`]).
  type Noted = function(change: Host.Change)

  --- Checks the Teal text of a file and returns the checker's lines, or none when it passes ([`Host.connect`]). When
  --- it passes, it may also lay the file out.
  type Checks = function(path: string, text: string): {string}
end

--- The way calls reach the agent; nil outside a worker.
local transport: Host.Transport? = nil

--- Callback that receives each change Host.edit and Host.write make; nil outside a worker.
local noted: Host.Noted? = nil

--- What checks a file's text; nil outside a worker.
local checks: Host.Checks? = nil

--- Routes later calls through `through`, reports files changed by Host.edit and Host.write to `changes`, and checks
--- files for [`Host.check`] with `check`. The worker calls it before running a snippet.
function Host.connect(through: Host.Transport, changes?: Host.Noted, check?: Host.Checks)
  transport = through
  noted = changes
  checks = check
end

--- Returns the agent's reply to `name` with `args`. Fails if no agent is connected, the agent does not serve the
--- call, or the call fails.
function Host.call(name: string, args: Json.Value): (Json.Value) | (nil, Failure)
  local through = transport
  if through == nil then
    return nil, Failure.new("host: no agent answers here: a snippet of cosmic agent's run tool reaches one")
  end
  return through(name, args)
end

--- Returns the agent's reply to `name` with `args` as a list of objects, or nil and a failure.
local function objects(name: string, args: Json.Value): ({{string: Json.Value}}) | (nil, Failure)
  local answer, why = Host.call(name, args)
  if answer == nil then return nil, why end
  local list, list_why = Json.to_array(answer)
  if list == nil then
    return nil, Failure.new("host: " .. name .. ": the agent's reply is no list: " .. tostring(list_why))
  end
  local out: mut {{string: Json.Value}} = {}
  for _, item in ipairs(list) do
    local object, object_why = Json.to_object(item)
    if object == nil then
      return nil, Failure.new("host: " .. name .. ": an item of the agent's reply is no object: " .. tostring(object_why))
    end
    out[#out + 1] = object
  end
  return out
end

-- Every Host call except those that return a string to print raises on failure, so a snippet needs no assert. Raising
-- ends the snippet and returns the error. A failure whose message already names its call ("host: ...", "mcp: ...") is
-- raised with `!`.

--- Raises `why` as the failure of `name`, attributed to the snippet line that called the Host function.
local function raise(name: string, why: Failure | string): never
  error("host: " .. name .. ": " .. tostring(why), 3)
end

--- Returns the MCP servers configured for the agent, or an empty list if none are configured. Each entry holds
--- `name`, `reached` ("sandboxed", "unsandboxed", "http" or "socket"), and `description` when set in the config.
local function servers_of(): ({{string: Json.Value}}) | (nil, Failure)
  return objects("mcp.servers", Json.null)
end

--- Returns the tools offered by the MCP server `server`, including `name`, `description`, `inputSchema`, and other
--- fields the server provides. The first call to a server starts it.
local function tools_of(server: string): ({{string: Json.Value}}) | (nil, Failure)
  return objects("mcp.tools", { server = server })
end

--- Returns `value` with every null member removed, matching how the client treats null as absent.
local function without_nulls(value: Json.Value): Json.Value
  local object = Json.object_of(value)
  if object ~= nil and not Json.is_array(object) then
    local out: mut {string: Json.Value} = {}
    for key, member in pairs(object) do
      if member ~= Json.null then out[key] = without_nulls(member) end
    end
    return out
  end
  local list = Json.array_of(value)
  if list ~= nil then
    local out: mut {Json.Value} = {}
    for i, item in ipairs(list) do
      out[i] = without_nulls(item)
    end
    return Json.array(out)
  end
  return value
end

--- Calls `tool` on the MCP server `server` with `arguments` and returns its parsed reply: the text of its blocks, the
--- blocks, and `structuredContent`. Fails if the tool reports an error (`isError`, using its text as the message), if
--- the server refuses the call, or if there is no reply. Called by the functions in `require("mcp.<server>")`
--- ([`cosmic.agent.mcp_module`]).
local function tool_of(server: string, tool: string, arguments?: {string: Json.Value}): (Host.Result) | (nil, Failure)
  local reply, why = Host.call("mcp.call", { server = server, tool = tool, arguments = arguments or {} })
  if reply == nil then return nil, why end
  local answer, answer_why = Json.to_object(reply)
  if answer == nil then
    return nil, Failure.new("host: mcp.call: the agent's reply is no object: " .. tostring(answer_why))
  end
  local content: mut {{string: Json.Value}} = {}
  local texts: mut {string} = {}
  for _, item in ipairs(Json.array_of(answer["content"]) or {}) do
    local block = Json.object_of(item)
    if block ~= nil then
      content[#content + 1] = block
      local text = block["text"]
      if block["type"] == "text" and text is string then texts[#texts + 1] = text end
    end
  end
  local text = table.concat(texts, "\n")
  if answer["isError"] == true then
    return nil, Failure.new("mcp: " .. server .. "." .. tool .. ": " .. (if text ~= "" then text else "the tool failed" end))
  end
  local structured = answer["structuredContent"]
  if structured == nil then return { text = text, content = content } end
  return { text = text, content = content, structured = without_nulls(structured) }
end

--- How many bytes of a tool's description a found tool holds.
local ABOUT <const> = 160

--- Splits `name` into space-separated words at punctuation, whitespace, and capital letters that start a word
--- (listIssues).
local function spoken(name: string): string
  local split = name:gsub("(%l)(%u)", "%1 %2"):gsub("[%p%s]+", " ")
  return split
end

--- Returns the MCP server tools that best match `query`, best first, ranked by BM25 over each tool's name,
--- description, and server. Each query word matches as a stem or word prefix, and words matching no tool are ignored.
--- Any server that cannot list its tools is skipped and listed in `skipped`. Each searched server is started, as
--- [`Host.tools`] starts it. Raises as "host: search: ..." if no server is configured, none can list its tools, or
--- the search fails.
--- @entry an agent's snippet calls it by name
function Host.search(query: string, options?: Host.SearchOptions): Host.Searched
  local words: mut {string} = {}
  -- Match anything except whitespace and ASCII punctuation so non-ASCII letters stay part of a word.
  for word in query:gmatch("[^%s%p]+") do
    words[#words + 1] = "\"" .. word .. "\"*"
  end
  if #words == 0 then raise("search", "the query has no word to look for") end
  local opts: Host.SearchOptions = options or {}
  local limit = opts.limit or 8
  if limit < 1 then
    raise("search", "limit is " .. tostring(limit) .. ", below 1")
  end
  local names: mut {string} = {}
  if opts.server ~= nil then
    names[1] = opts.server
  else
    for _, server in ipairs(servers_of()!) do
      local name = server["name"]
      if name is string then names[#names + 1] = name end
    end
    if #names == 0 then
      raise("search", "the agent was given no MCP server")
    end
  end
  local db, db_why = Sqlite.memory()
  if db == nil then raise("search", db_why) end
  local made, made_why = db:exec("CREATE VIRTUAL TABLE tools USING fts5(name, description, server, " ..
      "tool UNINDEXED, fn UNINDEXED, about UNINDEXED, teal UNINDEXED, tokenize = 'porter unicode61')")
  if not made then raise("search", made_why) end
  local skipped: mut {string} = {}
  -- Each server session caches its tool list for the duration of its ttlMs ([`cosmic.mcp.client`]). A server without
  -- a ttl is listed again each time.
  for _, server in ipairs(names) do
    local tools, why = tools_of(server)
    if tools == nil then
      skipped[#skipped + 1] = server .. ": " .. tostring(why)
    else
      for _, fn in ipairs(McpModule.made(server, tools).functions) do
        local description = fn.description:gsub("%s+", " ")
        local about = if #description > ABOUT then String.cut(description, ABOUT - 3) .. "..." else description end
        local put, put_why = db:run("INSERT INTO tools (name, description, server, tool, fn, about, teal) " ..
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)", { { text = spoken(fn.tool) }, { text = description },
              { text = server }, { text = fn.tool }, { text = fn.name }, { text = about }, { text = fn.teal } })
        if not put then raise("search", put_why) end
      end
    end
  end
  if #skipped == #names then
    raise("search", "no server listed its tools: " .. table.concat(skipped, "; "))
  end
  local rows, why = db:rows("SELECT server, tool, fn, about, teal FROM tools WHERE tools MATCH ?1 " ..
      "ORDER BY bm25(tools, 5.0, 1.0, 2.0) LIMIT ?2", { { text = table.concat(words, " OR ") }, { integer = limit } })
  if rows == nil then raise("search", why) end
  local found: mut {Host.Found} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = { server = row:text(1), tool = row:text(2), name = row:text(3), about = row:text(4),
      teal = row:text(5) }
  end
  return { found = found, skipped = skipped }
end

--- Returns the Teal declaration for the function in `require("mcp." .. server)` that calls `tool`, along with the
--- records it takes and returns (like [`Host.declaration`] does for the whole module). `tool` may be the server's
--- tool name or the module's function name. Returns a plain string for printing; on failure or if no such tool
--- exists, returns the reason.
--- @entry an agent's snippet calls it by name
function Host.describe(server: string, tool: string): string
  local tools, why = tools_of(server)
  if tools == nil then return "host: describe: " .. tostring(why) end
  for _, fn in ipairs(McpModule.made(server, tools).functions) do
    if fn.tool == tool or fn.name == tool then return fn.teal end
  end
  return "host: describe: the server " .. Json.quote(server) .. " lists no tool " .. Json.quote(tool)
end

--- The most bytes of a program's output told when the snippet's time ended the program.
local CUT_OFF <const> = 4096

--- Returns why a program that the snippet's time ended has no result, with the end of `output`, what it wrote. `cut` says
--- that it wrote more than `output` holds.
local function cut_off(what: string, output: string, cut: boolean): string
  local told = what .. " was still running when the time of this run ended, so it was ended. " .. Worker.LONGER .. ". It wrote "
  if output == "" then return told .. "nothing" end
  local shown = Worker.tail(output, CUT_OFF)
  return told .. (if cut then "more than " else "" end) .. String.counted(#output, "byte") .. (if #shown < #output then ", the last " ..
      String.counted(#shown, "byte") .. " here" else "" end) .. ":\n" .. shown
end

--- How often a wait for a command looks for a signal that ends the worker.
local SIGNAL_CHECK <const> = Clock.ms(50)

--- Runs `argv` to its end and returns its result, and whether the snippet's time ended it. The agent tells that time,
--- and is asked again when it is over, because the time a person takes to answer a question is added to it.
local function ran_within(argv: {string}, opts: Child.Options): (Child.Result, boolean) | (nil, Failure)
  -- With no agent, or from one that tells no time, the command has no limit.
  local told, _ = Host.call("program_left", Json.null)
  local limit = if told ~= nil then Json.integer_of(told) else nil end
  if limit == nil then
    local result, why = Child.run(argv, opts)
    if result == nil then return nil, why end
    return result, false
  end
  local guard, guard_why = Signal.guard()
  if guard == nil then return nil, guard_why end
  -- The command is closed before the guard, which delivers a signal it caught.
  local _ <close> = guard
  local started, why = Child.start(argv, opts)
  if started == nil then return nil, why end
  local child <close> = started
  local deadline = Clock.monotonic_ns() + limit
  while true do
    local more = deadline - Clock.monotonic_ns()
    if more <= 0 then
      local again, again_why = Host.call("program_left", Json.null)
      if again == nil then return nil, again_why end
      more = Json.integer_of(again) or 0
      deadline = Clock.monotonic_ns() + more
    end
    local over = more <= 0
    if not over and guard:cancelled() == 0 then
      local done, wait_why = Child.wait_any({ child }, math.min(more, SIGNAL_CHECK))
      if done == nil then
        if wait_why.kind == "timeout" then continue end
        return nil, wait_why
      end
    end
    -- A wait of 0 ends a command that still runs. A caught signal ends it too, and fails the wait.
    local result, end_why = child:wait(if over then 0 else nil end)
    if result == nil then return nil, end_why end
    return result, over and result.timed_out
  end
end

--- Runs `command` with bash, or sh if bash is not found, in the snippet's own sandbox and directory. Returns the
--- combined standard output and standard error, and how the command ended. A command that exits other than 0 still
--- returns a result with `ok` false. Raises "host: bash: ..." if the command cannot start, or if the timeout is
--- outside 1 to [`Poll.MOST_SECONDS`] (about 24 days). A command still running when the snippet's time is nearly over is
--- ended, and the call raises with the end of what the command wrote and how to give it longer. Runs only when the session has commands (--commands).
--- @entry an agent's snippet calls it by name
function Host.bash(command: string, options?: Host.BashOptions): Host.Ran
  local seconds = if options ~= nil then options.timeout else nil end
  local bad = Poll.timeout_why(seconds)
  if bad ~= nil then raise("bash", bad) end
  local found, _ = Proc.find("bash")
  local res, over = ran_within({ found or "/bin/sh", "-c", command }, { stdin = "null", stdout = "capture",
    stderr = "stdout", timeout_ns = if seconds ~= nil then Clock.seconds(seconds) else Child.FOREVER end })
  if res == nil then raise("bash", over) end
  if over then raise("bash", cut_off("the command", res.stdout or "", res.truncated)) end
  return { output = String.as_utf8(res.stdout or ""), cut = res.truncated, code = res.code, signal = res.signal,
    ok = res.ok, timed_out = res.timed_out }
end

--- Cosmic library modules omitted from snippets: the agent's own modules and tooling modules.
local TOOLING <const>: {string: boolean} = {
  agent = true, cli = true, coverage = true, doc = true, entrypoint = true, layout = true, project = true, removed = true,
  store = true, test = true,
}

--- Returns the modules a snippet may require, read from this binary's docs, excluding the agent's own and tooling
--- modules. Each line gives `cosmic.<name>: ` followed by the module's first clause (at most about 60 bytes). Some
--- modules have submodules (cosmic.web.csrf), which [`Host.docs`] lists for the parent module. Returns a plain string
--- for printing, or an error message if the docs cannot be read. `index` overrides the docs index ([`Doc.index`]) for
--- testing.
function Host.modules(index?: {Doc.Summary}): string
  local Docs = require("cosmic.doc")
  if index == nil then
    local Store = require("cosmic.store")
    -- Use only the binary's own database (the last searched) so a project's database does not change the list.
    local databases = Store.databases()
    local own = databases[#databases]
    if own == nil then return "host: modules: this binary holds no database" end
    local view, why = Docs.view({ own })
    if view == nil then return "host: modules: " .. tostring(why) end
    local read, index_why = Docs.index(view)
    if read == nil then return "host: modules: " .. tostring(index_why) end
    index = read
  end
  return Docs.library(index, TOOLING)
end

--- Maximum bytes for a module's doc page, staying under the 4 KB run output limit with room for other output.
local MODULE_BYTES <const> = 3600

--- Returns docs matching `query` from this binary's docs. Functions (`"Fs.read"`, `"Fs.read Fs.write"`) are shown in
--- full, as `cosmic docs` prints them. Modules (`"cosmic.fs"`, `"fs"`) are shown one line per function to fit a run's
--- output ([`Doc.compact`]). When a word has no dot (a shared name like `"walk"`, or search words), returns one line
--- per matching function in `Module.name(signature) -- first sentence` format, as `cosmic docs --brief` prints
--- ([`Doc.listing`]). Returns a plain string for printing, or a message if nothing is found or the docs cannot be
--- read.
function Host.docs(query: string): string
  local words: mut {string} = {}
  local bare = false
  for word in query:gmatch("%S+") do
    words[#words + 1] = word
    if word:find(".", 1, true) == nil then bare = true end
  end
  if #words == 0 then
    return "host: docs: name a module, a function or words to search for"
  end
  local Docs = require("cosmic.doc")
  local Store = require("cosmic.store")
  local view, why = Docs.view(Store.databases())
  if view == nil then return "host: docs: " .. tostring(why) end
  if #words == 1 then
    -- Match a guide by name before searching for other results.
    local guide = Docs.guide(view, query:match("%S+") or "")
    if guide is string then return guide end
    local short, short_why = Docs.compact(view, query, MODULE_BYTES)
    if short == nil then return "host: docs: " .. tostring(short_why) end
    if short is string then return short end
  end
  if bare then
    local brief, brief_why = Docs.brief(view, words)
    if brief == nil then return "host: docs: " .. tostring(brief_why) end
    local listing = Docs.listing(brief)
    if listing ~= nil then return listing end
  end
  local text, text_why = Docs.text(view, query)
  if text == nil then return "host: docs: " .. tostring(text_why) end
  return text
end

--- Returns the current source of one or more declarations in `names` (`"Money.format"`,
--- `"Money.format parse_cents"`), searched in `paths` and any `.tl` files under directories in `paths` (defaulting to
--- the working directory) ([`Doc.source`]). Each declaration includes its preceding comment and a `path:first-last`
--- header line. If a name has multiple declarations that are too long to print together, returns one summary line per
--- declaration instead. Returns a plain string for printing; if a name is not found or a file cannot be read, reports
--- that in its place.
--- @entry an agent's snippet calls it by name
function Host.source(names: string, paths?: {string}): string
  if names:find("%S") == nil then return "host: source: name a declaration" end
  local files: mut {string} = {}
  for _, path in ipairs(paths or { "." }) do
    local status, _ = Fs.status(path)
    if status ~= nil and status.is_dir then
      local under, why = Shell.find(path, ".tl")
      if under == nil then return "host: source: " .. tostring(why) end
      for _, file in ipairs(under) do
        files[#files + 1] = file
      end
    else
      files[#files + 1] = path
    end
  end
  local Docs = require("cosmic.doc")
  local parts: mut {string} = {}
  for name in names:gmatch("%S+") do
    local found, why = Docs.source(name, files)
    if found == nil then
      parts[#parts + 1] = "host: source: " .. tostring(why)
    else
      if #found == 0 then
        parts[#parts + 1] = "host: source: nothing declares " .. name .. " in " .. String.counted(#files, ".tl file")
      end
      local bytes = 0
      for _, at in ipairs(found) do
        bytes = bytes + #at.text
      end
      local listed = #found > 1 and bytes > MODULE_BYTES
      if listed then
        parts[#parts + 1] = String.counted(#found, "declaration") .. " of " .. name .. ": give a whole name or the path"
      end
      for _, at in ipairs(found) do
        local place = at.path .. ":" .. tostring(at.first) .. "-" .. tostring(at.last)
        parts[#parts + 1] = place .. (if listed then " " .. at.name else "\n" .. at.text end)
      end
    end
  end
  return table.concat(parts, "\n")
end

--- Applies each replacement in `edits` to `path` using [`Edit.file`] and records the change in the session's change
--- list. Returns the number of edits made. Raises if an edit does not match exactly once or if the file cannot be
--- read or written, naming the edit's index in `edits` and how to fix it, without changing the file.
---
---     Host.edit("notes.md", { { old = "teh", new = "the" }, { old = "## Todo", new = "## Done" } })
function Host.edit(path: string, edits: {Host.Replacement}): integer
  local made, why = Edit.file(path, edits)
  if made == nil then raise("edit", why) end
  local hears = noted
  if hears ~= nil then
    -- Copy the list so later mutations by the snippet do not alter what was recorded.
    local copy: mut {Host.Replacement} = {}
    for _, r in ipairs(edits) do
      copy[#copy + 1] = { old = r.old, new = r.new }
    end
    hears({ path = path, edits = copy })
  end
  return made
end

--- Checks `path` according to its case-insensitive file extension without running any code. Raises with the error if
--- the check fails, so later snippet code runs only for valid files. A `.tl` file is checked like `cosmic check`,
--- reading modules the snippet may require and reporting checker diagnostics for required tree modules too. If a
--- `.tl` file passes and is writable, it is laid out like `cosmic fix`, so its text may change. Checks `.json` as a
--- single value ([`Json.check`]), `.jsonl` and `.ndjson` as one value per line ([`Json.decode_lines`]), and `.csv`
--- and `.tsv` as records matching the header width ([`Csv.table`], where an empty file or header alone passes),
--- raising with the reason from each module. Refuses any other extension before reading the file, and raises if the
--- file cannot be read or if no `.tl` checker is available (outside cosmic agent's worker). Wraps [`Check.file`] with
--- the checker for the snippet's trees.
function Host.check(path: string)
  -- TODO: take the type as a second argument and pass it as Check.file's `kind` once the Host API's next additive change
  -- lands, so a snippet can check a file whose name gives none (the failure already tells it to name the type).
  local _, why = Check.file(path, { teal = checks })
  if why ~= nil then error("host: " .. tostring(why), 2) end
end

--- Runs `cosmic <verb> <args>` through the agent's `cosmic` call and returns [`Host.Ran`]. Raises if the call fails or
--- the snippet's time ends the program.
local function cosmic_ran(verb: string, args: {string}): Host.Ran
  local words: mut {Json.Value} = {}
  for _, word in ipairs(args) do
    words[#words + 1] = word
  end
  local value, why = Host.call("cosmic", { verb = verb, args = Json.array(words) })
  if value == nil then error("host: " .. verb .. ": " .. tostring(why), 3) end
  local fields, _ = Json.to_object(value)
  local got: {string: Json.Value} = fields or {}
  local output = Json.string_of(got["output"]) or ""
  if got["timed_out"] == true then
    error("host: " .. cut_off("cosmic " .. verb, output, got["cut"] == true), 3)
  end
  return { output = output, cut = got["cut"] == true, code = Json.integer_of(got["code"]),
    signal = Json.integer_of(got["signal"]), ok = got["ok"] == true, timed_out = got["timed_out"] == true }
end

--- Runs `cosmic <verb> --json <first> <paths...>` and returns the run result and the JSON objects printed one per
--- line. Lines that are not JSON objects (such as the summary or a rebuild note) are skipped.
local function cosmic_json(verb: string, first: string, paths?: {string}): Host.Ran, {{string: Json.Value}}
  local args: mut {string} = { "--json", first }
  for _, path in ipairs(paths or {}) do
    args[#args + 1] = path
  end
  local ran = cosmic_ran(verb, args)
  local printed: mut {{string: Json.Value}} = {}
  for _, line in ipairs(Shell.split(ran.output)) do
    if line:sub(1, 1) == "{" then
      local value, _ = Json.decode(line)
      local object = if value ~= nil then Json.object_of(value) else nil end
      if object ~= nil then printed[#printed + 1] = object end
    end
  end
  return ran, printed
end

--- Returns every place under `paths` (or the whole tree if omitted) that refers to `symbol`, as `cosmic uses` finds
--- them. `symbol` can be a declared name (`Money.format`) or its last part (`format`). It can also be a module
--- (`shop.money`, matching each `require` and link to it) or a file (`doc/a.md`, matched only by links). It reads
--- what the checker resolved, not text. A word in prose or a field of the same name elsewhere does not match, while a
--- link in a comment does. Each hit has the shape of [`Shell.grep`], with the file's line as `text`. Returns an empty
--- list if nothing refers to `symbol`, and raises if `cosmic uses` fails. `uses` builds the tree first if it has not
--- been built.
--- @entry an agent's snippet calls it by name
function Host.uses(symbol: string, paths?: {string}): mut {Host.Hit}
  if symbol:sub(1, 1) == "-" then
    error("host: uses: " .. symbol .. " is not a symbol or file: name one", 2)
  end
  local ran, places = cosmic_json("uses", symbol, paths)
  if ran.cut then error("host: uses: its answer was cut; name paths to narrow it", 2) end
  -- Exit 1 with "nothing refers to" means no matches; any other non-ok result is a failure.
  if not ran.ok and not (ran.code == 1 and ran.output:find("nothing refers to", 1, true) ~= nil) then
    error("host: uses: " .. ran.output, 2)
  end
  local hits: mut {Host.Hit} = {}
  local files: mut {string: {string}} = {}
  for _, place in ipairs(places) do
    local path, at = Json.string_of(place["path"]), Json.integer_of(place["line"])
    if path ~= nil and at ~= nil then
      local lines = files[path]
      if lines == nil then
        local read, _ = Shell.lines(path)
        lines = read or {}
        files[path] = lines
      end
      hits[#hits + 1] = { path = path, line = at, text = lines[at] or "", before = {}, after = {} }
    end
  end
  return hits
end

--- Returns each exported function under `paths` (or the whole tree if omitted) that no non-test code outside its own
--- file uses, as `cosmic uses --unused` finds them. Excludes `main`. Results are formatted as `Module.name`
--- (`Words.center`) in file and line order, showing what could be local or removed. Raises if `cosmic uses` fails.
--- @entry an agent's snippet calls it by name
function Host.unused(paths?: {string}): mut {string}
  local ran, found = cosmic_json("uses", "--unused", paths)
  -- `uses --unused` fails on no path it is given: only where its docs cannot be read, the tool is stale, or the program
  -- is ended or prints more than a capture keeps (16 MiB); an empty list would then be a wrong answer.
  -- mutation: race: only a failing host or program reaches it, which no test makes cheaply
  if not ran.ok or ran.cut then error("host: unused: " .. ran.output, 2) end
  local names: mut {string} = {}
  for _, unused in ipairs(found) do
    local name = Json.string_of(unused["symbol"])
    if name ~= nil then names[#names + 1] = name end
  end
  return names
end

--- Renames `old` to `new` using `cosmic fix --rename old=new`. `old` is a module member, record field, or class
--- method as [`Host.uses`] names it (`Money.format`, `Invoice.Line.name`), and `new` is a bare name (`render`). It
--- updates the declaration, every place `uses` finds, and every table key, write, or method call that the checker
--- rejects under the old name, then formats and builds the tree. Any ambiguous line is reported in `output` and left
--- unchanged. `ok` is true if the tree builds afterward. Raises if the snippet's time ends it, when some files may have
--- changed already.
--- @entry an agent's snippet calls it by name
function Host.rename(old: string, new: string): Host.Ran
  return cosmic_ran("fix", { "--rename", old .. "=" .. new })
end

--- Returns the repository whose worktree contains the working directory. Raises if there is none.
local function repo_here(verb: string): Git.Repo
  local repo, why = Git.open(".")
  if repo == nil then error("host: " .. verb .. ": " .. tostring(why), 3) end
  return repo
end

--- Returns the repository status as [`Git.Status`], matching `git status` without running a git program. It includes
--- the branch, `staged` (what a commit would record), `unstaged`, `untracked` (with ignore rules applied), and
--- `filtered` (tracked files whose attributes require a conversion this module does not run, which [`Host.git_add`]
--- refuses). Raises if the directory is not in a repository.
function Host.git_status(): Git.Status
  local status, why = repo_here("git_status"):status()
  if status == nil then raise("git_status", why) end
  return status
end

--- Returns the newest `limit` commits (or all commits if `limit` is omitted) starting from HEAD or the revision
--- `from` (`main`, `HEAD~2`), newest first. Each entry is a [`Git.Commit`] with `message`, `author.name`, and
--- `parents`. Raises if the revision does not exist.
function Host.git_log(limit?: integer, from?: string): {Git.Commit}
  local commits, why = repo_here("git_log"):log({ limit = limit, from = from })
  if commits == nil then raise("git_log", why) end
  return commits
end

--- Returns a unified diff of the working tree against HEAD, as `git diff HEAD` writes it ([`Git.Repo.diff`]). If
--- `paths` is given, limits the diff to those files or directories (each relative to the worktree root). Includes new
--- and deleted file modes, `index` lines, links, submodules, and a single `Binary files` line for binary files.
--- Untracked files are excluded (see `Host.git_status().untracked`). Raises if the directory is not in a repository.
function Host.git_diff(paths?: {string}): string
  local text, why = repo_here("git_diff"):diff(paths)
  if text == nil then raise("git_diff", why) end
  return text
end

--- Stages `paths` (each relative to the worktree root: a file, link, or deleted path), as `git add` does. Refuses
--- directories (name their files instead) and files whose attributes require a conversion cosmic does not run (an LFS
--- pattern, ident, or a line-ending conversion on a file with a carriage return). Raises on refusal and stages
--- nothing.
--- @entry an agent's snippet calls it by name
function Host.git_add(paths: {string})
  local added, why = repo_here("git_add"):add(paths)
  if added == nil then raise("git_add", why) end
end

--- Commits the staged changes on top of HEAD without running hooks, as `git commit -m message` does, using the git
--- identity from where the agent started (`user.name`, `user.email`). Returns the new commit's oid. Raises if nothing
--- is staged or no identity is set.
--- @entry an agent's snippet calls it by name
function Host.git_commit(message: string): string
  local oid, why = repo_here("git_commit"):commit({ message = message })
  if oid == nil then raise("git_commit", why) end
  return oid
end

--- Pushes HEAD to `branch` on the GitHub origin. `branch` must start with the agent's branch prefix (`agent/`) and be
--- either a new branch or a fast-forward update to one this session pushed; force pushes are refused. Raises if the
--- push is refused or no GitHub credential is set.
--- @entry an agent's snippet calls it by name
function Host.git_push(branch: string): Host.Pushed
  local got, why = Host.call("git.push", { branch = branch })
  local fields, _ = Json.to_object(got)
  local name, oid = if fields ~= nil then fields["branch"] else nil end, if fields ~= nil then fields["oid"] else nil end
  if not (name is string) or not (oid is string) then
    error("host: git_push: " .. (if why ~= nil then tostring(why) else "the agent returned no branch" end), 2)
  end
  return { branch = name, oid = oid }
end

--- Opens the pull request `pull` on the GitHub origin, as a draft unless `draft` is false. Raises if the request is
--- refused or no GitHub credential is set.
--- @entry an agent's snippet calls it by name
function Host.github_pr(pull: Host.NewPull): Host.Pull
  local args: mut {string: Json.Value} = { branch = pull.branch, title = pull.title }
  if pull.body ~= nil then args["body"] = pull.body end
  if pull.base ~= nil then args["base"] = pull.base end
  if pull.draft ~= nil then args["draft"] = pull.draft end
  local got, why = Host.call("github.pr", args)
  local fields, _ = Json.to_object(got)
  local number, url = if fields ~= nil then fields["number"] else nil end, if fields ~= nil then fields["url"] else nil end
  if not (number is integer) or not (url is string) then
    error("host: github_pr: " .. (if why ~= nil then tostring(why) else "the agent returned no pull request" end), 2)
  end
  return { number = number, url = url }
end

--- Requests access to `path`, a file or directory outside the working directory. `letters` combines `r` (read), `w`
--- (write), `x` (run), and `c` (create and remove). The user decides, or the auto-mode judge decides for them without
--- granting write access. Granted access takes effect on the next tool call, not in the current snippet, and anything
--- left running by this snippet ends. Raises if access is denied.
--- @entry an agent's snippet calls it by name
function Host.request_access(path: string, letters: string)
  local got, why = Host.call("access.request", { path = path, letters = letters })
  if got ~= true then
    error("host: request_access: " .. (if why ~= nil then tostring(why) else "the agent gave no answer" end), 2)
  end
end

--- Runs the tests in `paths` (test files or directories, or the whole tree if omitted) in the snippet's sandbox, as
--- `cosmic test` does. Returns the output and `ok` true if every test passed. It runs with or without commands, as
--- only cosmic itself may run. Raises with what they wrote if the snippet's time ends them.
--- @entry an agent's snippet calls it by name
function Host.test(paths?: {string}): Host.Ran
  local ran = cosmic_ran("test", paths or {})
  return ran
end

--- Writes `text` to `path`, replacing its contents as `>` does (including writing to a device). A symlink to a file
--- is replaced, not followed. A list of lines is written one per line, each ending in a newline. If `text` is not
--- valid UTF-8 (such as a raw digest), it writes nothing and raises with the offset of the first invalid byte; use
--- Fs.write for arbitrary bytes. Also raises if the file cannot be written.
function Host.write(path: string, text: string | {string})
  local body = if text is string then text elseif #text == 0 then "" else table.concat(text, "\n") .. "\n" end
  local _, bad = utf8.len(body)
  if bad ~= nil then
    error("host: write: " .. path .. ": byte " .. tostring(bad) .. " is not UTF-8 text, so nothing is written (a digest " ..
        "from Hash.sha256 is raw bytes: Hash.hex_sha256 spells it as sha256sum does; Fs.write writes bytes)", 2)
  end
  -- Writes to a device do not leave a file to report.
  local device = Fs.in_place(path) == true
  local ok, why = Fs.write_output(path, body)
  if not ok then raise("write", why) end
  local hears = noted
  if hears ~= nil and not device then
    local _, newlines = body:gsub("\n", "")
    hears({ path = path, lines = newlines + (if body ~= "" and body:sub(-1) ~= "\n" then 1 else 0 end) })
  end
end

--- Returns the Teal declaration for `require("mcp." .. server)`: the records and functions a snippet uses to call the
--- server's tools ([`cosmic.agent.mcp_module`]). Returns a plain string suitable for printing, or an error message if
--- unavailable.
--- @entry an agent's snippet calls it by name
function Host.declaration(server: string): string
  local tools, why = tools_of(server)
  if tools == nil then return "host: declaration: " .. tostring(why) end
  return McpModule.made(server, tools).teal
end

--- Runs a read-only SQLite query on the agent's sessions.db and returns its rows (`?1` is the session's id; see
--- [`cosmic.agent.sessions`] for table names). Replies are capped at 512KB of JSON, so narrow large queries with
--- LIMIT and OFFSET. Raises on failure as "host: ...".
function Host.history(query: string): {Host.Row}
  return objects("history", { query = query })!
end

--- Maximum characters of a kept output read per history call. JSON encodes a control character as six bytes, so this
--- keeps each part within the 512KB reply limit.
local OUTPUT_PART <const> = 64 * 1024

--- Returns the stored text for output `id` from sessions.db (referenced by notes on truncated output, such as "kept
--- as output k3x9a7bq"). Holds the full tool output except for run outputs over 64KB, where only the first 16KB and last
--- 48KB are kept; non-UTF-8 bytes are replaced. Reads outputs from any session, as Host.history does, so a forked
--- session can read outputs from its source session. Raises on failure as "host: output: ...".
--- @entry an agent's snippet calls it by name
function Host.output(id: string): string
  local named = " FROM outputs WHERE id = " .. Sqlite.literal(id)
  local function rows_of(query: string): {Host.Row}
    local rows, why = objects("history", { query = query })
    if rows == nil then error("host: output: " .. tostring(why):gsub("^host: history: ", ""), 3) end
    return rows
  end
  local sized = rows_of("SELECT length(text) AS n" .. named)[1]
  local n = if sized ~= nil then sized["n"] else nil end
  if not (n is integer) then
    error("host: output: no output " .. id .. " in sessions.db", 2)
  end
  local parts: mut {string} = {}
  for start = 1, n, OUTPUT_PART do
    local row = rows_of("SELECT substr(text, " .. tostring(start) .. ", " .. tostring(OUTPUT_PART) ..
        ") AS part" .. named)[1]
    local part = if row ~= nil then row["part"] else nil end
    if not (part is string) then
      error("host: output: output " .. id .. " changed as it was read", 2)
    end
    parts[#parts + 1] = part
  end
  return table.concat(parts)
end

--- Calls the agent's tool `name` with `input` and returns its text, as the model would call it. Only tools allowed
--- for code (`callers` "code" or "both", cosmic.agent.tools) can be called, and the call runs under the agent's
--- `before` and `after` hooks as a code call. Raises as "host: use: ..." if the call is refused or the tool returns
--- an error.
--- @entry an agent's snippet calls it by name
function Host.use(name: string, input?: {string: Json.Value}): string
  local none: {string: Json.Value} = {}
  local answer = Host.call("use", { name = name, input = input or none })!
  if not (answer is string) then error("host: use: the agent's reply is not text", 2) end
  return answer
end

--- Returns the tools offered by the MCP server `server`. The first call to a server starts it. Raises on failure as
--- "host: ...".
function Host.tools(server: string): {{string: Json.Value}}
  return tools_of(server)!
end

--- Calls `tool` on the MCP server `server` with `arguments` and returns its text, blocks, and `structuredContent`. If
--- the tool runs and fails (`isError`), raises with its text. Raises on failure as "host: ...".
function Host.tool(server: string, tool: string, arguments?: {string: Json.Value}): Host.Result
  return tool_of(server, tool, arguments)!
end

--- Calls `tool` on the MCP server `server` with `arguments` (as [`Host.tool`] does) and returns its
--- `structuredContent` with null members removed. Intended for tools that declare an `outputSchema`, which the client
--- validates the result against. Raises if the result has no `structuredContent` or if the call fails, as
--- [`Host.tool`] does.
function Host.structured(server: string, tool: string, arguments?: {string: Json.Value}): Json.Value
  local structured = tool_of(server, tool, arguments)!.structured
  if structured == nil then
    error("mcp: " .. server .. "." .. tool .. ": the tool returned no structuredContent", 2)
  end
  return structured
end

--- Maximum image size in bytes that one call can carry in base64 (cmd/cosmic/agent_worker.tl, `MAX_CALL`).
local SHOWN_MOST <const> = 380 * 1024

--- Returns image `bytes` sized to fit in one call, re-encoding larger images as smaller JPEGs. Rejects truncated
--- images here because a model's API would reject them along with every later request in the session.
local function carried(bytes: string): (string) | (nil, Failure)
  -- Loaded on demand when an image is shown, because the worker loads this module before the first snippet.
  local Image = require("cosmic.image")
  local whole, why = Image.decode(bytes)
  if whole == nil then return nil, why end
  if #bytes <= SHOWN_MOST then return bytes end
  local longest = math.max(whole.width, whole.height)
  for _, side in ipairs({ 1568, 1000, 600 }) do
    local scale = math.min(1.0, side / longest)
    local small, small_why = Image.resize(whole, math.max(1, math.floor((whole.width * scale) + 0.5)),
      math.max(1, math.floor((whole.height * scale) + 0.5)))
    if small == nil then return nil, small_why end
    local jpeg, jpeg_why = Image.encode(small, { format = "jpeg", quality = 85 })
    if jpeg == nil then return nil, jpeg_why end
    if #jpeg <= SHOWN_MOST then return jpeg end
  end
  return nil, Failure.new("the image is too large to show: cut out the part that matters")
end

--- Shows the model an image alongside the snippet's printed output once the snippet ends. `image` is either the bytes
--- of a PNG, JPEG, GIF, or WebP (`Host.show(Fs.read("plot.png")!)`), or an MCP tool result (whose images are all
--- shown). Allows at most four images per snippet and shrinks large ones. Raises on failure as "host: show: ...",
--- including if the model does not accept images.
--- @entry an agent's snippet calls it by name
function Host.show(image: string | Host.Result)
  local all: mut {string} = {}
  if image is string then
    all[1] = image
  else
    for _, block in ipairs(image.content) do
      local data = block["data"]
      if block["type"] == "image" and data is string then
        local bytes, why = Codec.unbase64(data)
        if bytes == nil then raise("show", why) end
        all[#all + 1] = bytes
      end
    end
    if #all == 0 then error("host: show: the tool's reply holds no image", 2) end
  end
  for _, bytes in ipairs(all) do
    local small, why = carried(bytes)
    if small == nil then raise("show", why) end
    local _, refused = Host.call("show", { data = Codec.base64(small) })
    if refused ~= nil then error(tostring(refused), 2) end
  end
end

--- Ends the turn with `text` as the reply to the user once the snippet finishes. No further request goes to the
--- model, so a snippet that already has the reply saves a turn. `text` is a template for [`Template.text`], filled
--- from `data`: `Host.reply("{{.n}} files, {{.big}} over 1 MB", { n = #files, big = big })`. When `text` is a string
--- literal, the build checks its slots against `data` before the snippet runs and refuses a slot with no data. A
--- non-literal `text` is sent as is when it has no `{{`, and raises when it has one. A snippet that raises produces
--- no reply, and the last reply given is the one used. Raises on failure. (The agent call for it is named `answer`.)
--- @entry an agent's snippet calls it by name
function Host.reply(text: Template.Source, data?: any)
  local _, why = Host.call("answer", { text = Template.text(text, data) })
  if why ~= nil then error(tostring(why), 2) end
end

return Host
