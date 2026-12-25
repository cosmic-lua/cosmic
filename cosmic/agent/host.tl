--- @public
--- What a snippet that cosmic agent's `run` tool runs asks of the agent itself: the calls the worker cannot make in
--- its sandbox, which the agent serves in its own process. Each call goes out to the agent as a line beside the
--- worker's response line, and the snippet waits for the reply; the agent checks each call as it checks a tool's input, and
--- serves only what it offers.
---
--- [`Host.call`] returns a failure. [`Host.describe`], [`Host.declaration`], [`Host.modules`], [`Host.docs`]
--- and [`Host.source`] return a plain string to print, which says why where they fail. Every other call raises where it fails:
--- its message begins "host:", or "mcp: <server>.<tool>:" for an MCP tool that failed or gave no
--- `structuredContent`. So a snippet reads its value with no assert:
---
---     local Host = require("cosmic.agent.host")
---     local rows = Host.history("SELECT tool, count(*) AS n FROM outputs WHERE session = ?1 GROUP BY tool")
---     for _, row in ipairs(rows) do print(row["tool"], row["n"]) end
---
--- The MCP servers the agent was given ([`cosmic.agent.mcp`]) are reached the same way. A snippet requires a
--- server's module, whose functions are its tools, typed by their schemas ([`cosmic.agent.mcp_module`]):
---
---     local notes = require("mcp.notes")
---     print(notes.search({ query = "teal" }).text)
---
--- [`Host.search`] finds the tools that fit a task across every server, ranked, and [`Host.describe`] shows the Teal of
--- one, so a snippet reads what it needs rather than every server's module:
---
---     local Host = require("cosmic.agent.host")
---     for _, found in ipairs(Host.search("open issues").found) do print(found.server, found.name, found.about) end
---     print(Host.describe("github", "list_issues"))
---
--- [`Host.declaration`] shows a whole module's Teal. Beneath it, [`Host.tools`] lists a server's tools, and
--- [`Host.tool`] calls one with any arguments.
---
--- [`Host.modules`] lists the modules a snippet may require, and [`Host.docs`] prints a line for each
--- function of one, a function's docs whole, as `cosmic docs` does, or a line for each function a word finds: both
--- read this binary's docs, with no call to the agent.
---
--- With commands (--commands), a program runs too, in the snippet's sandbox, with a result a snippet reads as a value:
--- [`Host.bash`] runs a command and returns its output and how it ended:
---
---     local ran = Host.bash("git status --short")
---     for line in ran.output:gmatch("[^\n]+") do print(line) end
---
--- Calls made from tasks of one run ([`Poll.run`]) are out at once, and the agent serves each as it can, so calls that
--- wait on a server overlap:
---
---     local got: mut {integer: string} = {}
---     Poll.run(function()
---       for i = 1, 3 do local _ = Poll.spawn(function() got[i] = notes.get({ id = i }).text end) end
---     end)
---
--- A repository is read and committed with [`Host.git_status`], [`Host.git_diff`], [`Host.git_log`], [`Host.git_add`]
--- and [`Host.git_commit`], which run [`cosmic.git`]: no git program runs, and no hook or filter does. The sandbox
--- holds `.git` to read alone, so the agent's own process stages and commits for the snippet. A snippet does not
--- write the files of `.git`, by [`Host.write`] or any other way, so it sets no hook, filter or identity a git
--- program run later would obey:
---
---     Host.git_add({ "text.tl" })
---     print(Host.git_commit("text: note the trim rule"))
---
--- Where the agent's user set a GitHub credential, [`Host.git_push`] pushes HEAD to a branch of the origin and
--- [`Host.github_pr`] opens a draft pull request of it. The agent's own process does both, and the credential never
--- reaches the snippet:
---
---     Host.git_push("agent/trim")
---     print(Host.github_pr({ branch = "agent/trim", title = "Trim lines" }).url)
---
--- A file outside the working directory is closed to a snippet. [`Host.request_access`] asks the user to open it, where
--- `cosmic agent chat` or `--auto` runs held in its sandbox (Linux):
---
---     Host.request_access("/home/ada/data", "r")
---
--- A snippet reads files with the standard library, in its own process: [`Fs.read`], and [`Shell.find`], [`Shell.lines`]
--- and [`Shell.grep`], each taken with `!` (`local text = Fs.read(path)!`), which raises where it fails. For the rest of
--- what a command does (sed, wc, sort, uniq, sqlite3, sha256sum), it requires the module of the same work:
--- [`cosmic.shell`], [`cosmic.sqlite`], [`cosmic.hash`]. [`Host.source`] gives one declaration of a Teal file by its
--- name, in place of a range of lines. A file is changed with [`Host.edit`] (exact text) or
--- [`Host.write`] (the whole of it), which tell the agent what changed.
---
--- Outside a worker no agent replies, and each call raises so.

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
local Json = require("cosmic.json")
local McpModule = require("cosmic.agent.mcp_module")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local Template = require("cosmic.template")

local record Host
  --- A row of [`Host.history`]: each column's name and its cell. An integer or a real is a number, NULL is
  --- [`Json.null`], and a text or a blob is a string, as UTF-8 ([`String.as_utf8`]). Two columns of one name are one:
  --- name each with `AS`.
  type Row = {string: Json.Value}

  --- What an MCP server replied for a call of one of its tools, as [`Host.tool`] reads it.
  record Result
    --- The text of its text blocks, one after another, each on lines of its own.
    text: string
    --- Its blocks, as the server gave them: a text one `{type = "text", text = ...}`.
    content: {{string: Json.Value}}
    --- Its `structuredContent`, where it gave one.
    structured?: Json.Value
  end

  --- A tool [`Host.search`] found.
  record Found
    --- The MCP server it is a tool of: `require("mcp." .. server)`.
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
    --- The most seconds it may run, 1 to 24 days; nil for no limit but the snippet's own.
    timeout?: integer
  end

  --- What a command of [`Host.bash`] did.
  record Ran
    --- What it wrote to standard output and standard error, as UTF-8: its last 16MB where it wrote more.
    output: string
    --- Whether it wrote more than `output` holds, so that its start was let go.
    cut: boolean
    --- Its exit status; nil where a signal ended it.
    code?: integer
    --- The signal that ended it; nil where it exited.
    signal?: integer
    --- Whether it exited 0, in its time.
    ok: boolean
    --- Whether it ran past its timeout, and was ended for it.
    timed_out: boolean
  end

  --- A branch [`Host.git_push`] pushed.
  record Pushed
    --- The branch: `agent/trim`.
    branch: string
    --- The commit it is at now.
    oid: string
  end

  --- A pull request [`Host.github_pr`] opens of a pushed branch.
  record NewPull
    --- The branch [`Host.git_push`] pushed.
    branch: string
    --- Its title.
    title: string
    --- Its description, in Markdown.
    body?: string
    --- The branch to merge into: the origin's default where nil.
    base?: string
    --- Whether it opens as a draft: true where nil.
    draft?: boolean
  end

  --- A pull request [`Host.github_pr`] opened.
  record Pull
    --- Its number: 1 for `#1`.
    number: integer
    --- Its page.
    url: string
  end

  --- One replacement of [`Host.edit`]: `old`, which the file holds once, becomes `new`.
  type Replacement = Edit.Replacement

  --- A line [`Host.uses`] found ([`Shell.Hit`]).
  type Hit = Shell.Hit

  --- What [`Host.search`] found.
  record Searched
    --- The tools that fit, best first.
    found: {Found}
    --- Each server that could not list its tools, and why: its tools are not among those found.
    skipped: {string}
  end

  --- What [`Host.search`] looks in, and how much it returns.
  record SearchOptions
    --- The one server to search; nil for every server.
    server?: string
    --- The most tools it returns, 1 or more: 8 by default.
    limit?: integer
  end

  --- How a call reaches the agent, and its reply: what the worker connects ([`Host.connect`]).
  type Transport = function(name: string, args: Json.Value): (Json.Value) | (nil, Failure)

  --- A change Host.edit or Host.write made to the file `path`: the replacements of an edit, or the lines a write wrote.
  --- It is for a person to see what a snippet changed, not a record of every write: a snippet writes with Fs too.
  record Change
    --- The file, as the snippet named it.
    path: string
    --- An edit's replacements; nil for a write.
    edits?: {Replacement}
    --- How many lines a write wrote; nil for an edit.
    lines?: integer
  end

  --- What hears each change ([`Host.connect`]).
  type Noted = function(change: Host.Change)

  --- What checks the Teal text of a file: the checker's lines, none where it passes, and then it may lay the file out
  --- ([`Host.connect`]).
  type Checks = function(path: string, text: string): {string}
end

--- The way calls reach the agent; nil outside a worker.
local transport: Host.Transport? = nil

--- What hears each change Host.edit and Host.write make; nil outside a worker.
local noted: Host.Noted? = nil

--- What checks a file's text; nil outside a worker.
local checks: Host.Checks? = nil

--- What the worker's sandbox holds read-only ([`Policy.held_why`]); nil where that is not known.
local holds: {string}? = nil

--- Sends each later call by `through`, tells `changes` each file Host.edit and Host.write change, checks a file for
--- [`Host.check`] by `check`, and tells a write refused beneath one of `held`, what the sandbox holds read-only, as
--- held: the worker calls it before it runs a snippet.
function Host.connect(through: Host.Transport, changes?: Host.Noted, check?: Host.Checks, held?: {string})
  transport = through
  noted = changes
  checks = check
  holds = held
end

--- The agent's reply to the call `name` with `args`, or why there is none: no agent, a call it does not serve, or
--- what the call failed with.
function Host.call(name: string, args: Json.Value): (Json.Value) | (nil, Failure)
  local through = transport
  if through == nil then
    return nil, Failure.new("host: no agent answers here: a snippet of cosmic agent's run tool reaches one")
  end
  return through(name, args)
end

--- The agent's reply to `name` with `args` as a list of objects, or why there is none.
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

-- Every Host call but those that return a string to print raises where it fails, so a snippet needs no assert: what
-- raises ends the snippet, and the error is what it gives back. A failure whose message already names its call
-- ("host: ...", "mcp: ...") is raised with `!`.

--- Raises `why` as the failure of the call `name`, at the line of the snippet that called the Host function that
--- calls this.
local function raise(name: string, why: Failure | string): never
  error("host: " .. name .. ": " .. tostring(why), 3)
end

--- Raises `why`, the failure of the call `name` to write `path`, at the snippet's line, as [`raise`] does; where the
--- agent's sandbox holds the path read-only, it says which name holds it and the --grant that reopens it
--- ([`Policy.held_why`]), so the model can tell the person rather than try again.
local function raise_write(name: string, path: string, why: Failure): never
  -- The policy module is loaded only for a failed write; where it cannot be, the failure is told as it is.
  local ok, held = pcall(function(): string?
    return require("cosmic.agent.policy").held_why(".", path, why, holds)
  end)
  if ok and held ~= nil then error("host: " .. name .. ": " .. tostring(why) .. ": " .. held, 3) end
  error("host: " .. name .. ": " .. tostring(why), 3)
end

--- The MCP servers the agent was given: each one's `name`, `reached` ("sandboxed", "unsandboxed", "http" or "socket") and
--- `description` where the config gives one. None where it was given none.
local function servers_of(): ({{string: Json.Value}}) | (nil, Failure)
  return objects("mcp.servers", Json.null)
end

--- The tools the MCP server `server` offers, as it lists them: each one's `name`, `description`, `inputSchema` and
--- more. The first call to a server starts it.
local function tools_of(server: string): ({{string: Json.Value}}) | (nil, Failure)
  return objects("mcp.tools", { server = server })
end

--- `value` with each null member taken out, as the client reads a null: absent.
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

--- What the MCP server `server` replied for the tool `tool` called with `arguments`, read: the text of its blocks, the blocks, and
--- its `structuredContent`. A tool that ran and failed (`isError`) is a failure, its text the message, as is a call the
--- server refused or one that got no reply. The functions of `require("mcp.<server>")` call it ([`cosmic.agent.mcp_module`]).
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

--- `name` as words: each run of letters and digits, and each capital that begins a word within one (listIssues).
local function spoken(name: string): string
  local split = name:gsub("(%l)(%u)", "%1 %2"):gsub("[%p%s]+", " ")
  return split
end

--- The tools of the MCP servers that best fit `query`, best first, ranked by BM25 over each tool's name, description
--- and server, each word of the query matched as a stem or a word's start: a word in none is let go. A server that
--- cannot list its tools is passed over and named in `skipped`; the search fails where none could, or none is
--- configured. Each server it searches is started, as [`Host.tools`] starts it. Raises where it fails, as "host: search: ...".
--- @entry an agent's snippet calls it by name
function Host.search(query: string, options?: Host.SearchOptions): Host.Searched
  local words: mut {string} = {}
  -- What is no space and no ASCII punctuation is a word's, so a letter beyond ASCII stays one.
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
  -- The agent's session to each server keeps its list for as long as the server's ttlMs says ([`cosmic.mcp.client`]);
  -- one that gives no ttl is listed anew.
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

--- The Teal of the one function of `require("mcp." .. server)` that calls the tool `tool`, named as the server lists
--- it or as the module does, with the records it takes and returns, as [`Host.declaration`] shows the whole module.
--- A plain string, to print: where there is none, it says why.
--- @entry an agent's snippet calls it by name
function Host.describe(server: string, tool: string): string
  local tools, why = tools_of(server)
  if tools == nil then return "host: describe: " .. tostring(why) end
  for _, fn in ipairs(McpModule.made(server, tools).functions) do
    if fn.tool == tool or fn.name == tool then return fn.teal end
  end
  return "host: describe: the server " .. Json.quote(server) .. " lists no tool " .. Json.quote(tool)
end

--- Runs `command` with bash, or sh where there is none, in the snippet's own sandbox and directory: what it wrote to standard output and standard error, together, and how it ended. A command that exits other
--- than 0 still gives a result, `ok` false; a call fails for a command that could not start, or for a timeout
--- outside 1 to [`Poll.MOST_SECONDS`], about 24 days, which raise as "host: bash: ...". A command still running when the snippet ends ends with its
--- worker. It runs only where the session has commands (--commands).
--- @entry an agent's snippet calls it by name
function Host.bash(command: string, options?: Host.BashOptions): Host.Ran
  local seconds = if options ~= nil then options.timeout else nil end
  local bad = Poll.timeout_why(seconds)
  if bad ~= nil then raise("bash", bad) end
  local found, _ = Proc.find("bash")
  local res, why = Child.run({ found or "/bin/sh", "-c", command }, { stdin = "null", stdout = "capture",
    stderr = "stdout", timeout_ns = if seconds ~= nil then Clock.seconds(seconds) else Child.FOREVER end })
  if res == nil then raise("bash", why) end
  return { output = String.as_utf8(res.stdout or ""), cut = res.truncated, code = res.code, signal = res.signal,
    ok = res.ok, timed_out = res.timed_out }
end

--- The modules of cosmic's library a snippet has no use for: the agent's own, and tooling's.
local TOOLING <const>: {string: boolean} = {
  agent = true, cli = true, coverage = true, doc = true, entrypoint = true, layout = true, project = true, removed = true,
  store = true, test = true,
}

--- The modules a snippet may require, from this binary's docs: a line each, `cosmic.<name>: ` and the start of what
--- it is for (its first clause, at most about 60 bytes), but the agent's own and tooling's. Some hold more under them (cosmic.web.route), which
--- [`Host.docs`] of the module names. A plain string, to print: where the docs cannot be read, it says why. `index`
--- stands in for the docs' index ([`Doc.index`]), for a test.
function Host.modules(index?: {Doc.Summary}): string
  local Docs = require("cosmic.doc")
  if index == nil then
    local Store = require("cosmic.store")
    -- The binary's own database alone, the last searched: a project's own would make the list differ by the project.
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

--- The most bytes of a module's page, under the 4 KB a run's output is cut at, with room for what else it prints.
local MODULE_BYTES <const> = 3600

--- The docs of `query`, from this binary's docs: functions (`"Fs.read"`, `"Fs.read Fs.write"`) whole, as `cosmic docs`
--- prints them, and a module (`"cosmic.fs"`, `"fs"`) as a line a function, short enough for a run's output
--- ([`Doc.compact`]). Where a word has no dot (a name several modules share, `"walk"`,
--- or words to search for), a line for each function found instead, `Module.name(signature) -- first sentence`, as
--- `cosmic docs --brief` prints it ([`Doc.listing`]), so one call finds a function across the modules. A plain
--- string, to print: where nothing is found, or the docs cannot be read, it says so.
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
    -- A guide is asked for by its name, whatever else the word finds.
    local guide = Docs.guide(view, query:match("%S+") or "")
    if guide is string then return guide end
  end
  if bare then
    local brief, brief_why = Docs.brief(view, words)
    if brief == nil then return "host: docs: " .. tostring(brief_why) end
    local listing = Docs.listing(brief)
    if listing ~= nil then return listing end
  end
  if #words == 1 then
    local short, short_why = Docs.compact(view, query, MODULE_BYTES)
    if short == nil then return "host: docs: " .. tostring(short_why) end
    if short is string then return short end
  end
  local text, text_why = Docs.text(view, query)
  if text == nil then return "host: docs: " .. tostring(text_why) end
  return text
end

--- The source of each declaration `names` holds, one name or more (`"Money.format"`, `"Money.format parse_cents"`), in
--- the files `paths` and the `.tl` files under a directory of `paths` (the working directory where none), as the files hold them now
--- ([`Doc.source`]): each with the comment above it, after a line `path:first-last` of its lines. Where a name has
--- several declarations too long to print together, a line for each instead. A plain string, to print: where a name is
--- declared nowhere, or a file cannot be read, it says so in that name's place.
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

--- Raises where `path` (or the file `file` a link at it names) is inside a `.git` directory: the agent changes a
--- repository through [`Host.git_add`] and [`Host.git_commit`], never by writing its files, so it cannot set a
--- hook, a filter or an identity (`.git/config`, `.git/hooks`) that a git program run later would obey. This
--- checks the names a call is given, as a tool does, and says why; under --sandbox write the sandbox holds `.git` to
--- read alone too.
local function refuse_git(verb: string, path: string, file: string)
  -- The directory the name reaches through its links too: `g/config` where `g` links to `.git`.
  local reached, _ = Fs.absolute(Fs.dirname(file))
  local names: mut {string} = { path, file }
  if reached ~= nil then names[#names + 1] = reached end
  for _, name in ipairs(names) do
    local parts: mut {string} = {}
    for part in name:gmatch("[^/]+") do
      if part == ".." then
        if #parts > 0 then parts[#parts] = nil end
      elseif part ~= "." then
        parts[#parts + 1] = part
      end
    end
    for _, part in ipairs(parts) do
      if part:lower() == ".git" then
        error("host: " .. verb .. ": " .. path .. " is inside .git, which Host.git_add and Host.git_commit change and " ..
            "a snippet does not write (no hooks, no config)", 3)
      end
    end
  end
end

--- The file a link at `path` names, through each link in turn, or `path` where it is none: so an edit changes what a
--- link names and leaves the link.
local function linked(path: string): string
  local at = path
  for _ = 1, 40 do
    local target, _ = Fs.readlink(at)
    if target == nil then return at end
    at = if target:sub(1, 1) == "/" then target else Fs.dirname(at) .. "/" .. target end
  end
  return at
end

--- Makes each of `edits` in the file `path` as [`Edit.file`] does, and tells the session's change list. Returns how many it
--- made; raises, naming the edit by its index in `edits` and how to fix it, where one does not match once, or the file
--- cannot be read or written, and then changes nothing.
---
---     Host.edit("notes.md", { { old = "teh", new = "the" }, { old = "## Todo", new = "## Done" } })
function Host.edit(path: string, edits: {Host.Replacement}): integer
  refuse_git("edit", path, linked(path))
  local made, why = Edit.file(path, edits)
  if made == nil then raise_write("edit", path, why) end
  local hears = noted
  if hears ~= nil then
    -- A copy, so a list the snippet changes after the call shows what was written.
    local copy: mut {Host.Replacement} = {}
    for _, r in ipairs(edits) do
      copy[#copy + 1] = { old = r.old, new = r.new }
    end
    hears({ path = path, edits = copy })
  end
  return made
end

--- Checks the file `path` you wrote by its type, its extension in any case, and raises with what is wrong where it
--- does not pass, so that what follows in the snippet runs only for a file that passes; it runs no code. A `.tl` file
--- is checked as `cosmic check` checks a file of its tree: it reads the modules a snippet may require, and tells the
--- checker's lines for each module of a tree it requires too. One that passes is laid out as `cosmic fix` lays it out,
--- where it can be written, so its text may differ from what you wrote. `.json` is one value ([`Json.check`]); `.jsonl` and
--- `.ndjson` a value a line ([`Json.decode_lines`]); `.csv` and `.tsv` records each as wide as the header
--- ([`Csv.table`]), where a header alone or no text passes. Each of those raises with the one reason its module gives.
--- Any other type is refused before it is read; it raises too where the file cannot be read, or for `.tl` where no
--- checker is here (outside cosmic agent's worker). It is [`Check.file`], with the checker of the snippet's trees.
function Host.check(path: string)
  -- TODO: take the type as a second argument and pass it as Check.file's `kind` once the Host API's next additive change
  -- lands, so a snippet can check a file whose name gives none (the failure already tells it to name the type).
  local _, why = Check.file(path, { teal = checks })
  if why ~= nil then error("host: " .. tostring(why), 2) end
end

--- What the agent's call `cosmic` ran (`cosmic <verb> <args>`), as [`Host.Ran`]; raises where it could not run.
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
  return { output = output, cut = got["cut"] == true, code = Json.integer_of(got["code"]),
    signal = Json.integer_of(got["signal"]), ok = got["ok"] == true, timed_out = got["timed_out"] == true }
end

--- What `cosmic <verb> --json <first> <paths...>` did, and the JSON objects it printed, one a line: the lines of its
--- output that are none (its summary, a rebuild's note) are left out.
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

--- Every place under `paths` (all of the tree where none) that refers to `symbol`, as `cosmic uses` finds them: a
--- name as declared (`Money.format`) or by its last part (`format`), a module (`shop.money`), whose places are each
--- `require` of it and link to it, or a file (`doc/a.md`), which only links name.
--- It reads what the checker resolved, not text, so a word in prose or a field of the same name elsewhere is no
--- use; a comment's link to it is. Each is a line of [`Shell.grep`]'s shape, the file's line as `text`. None where
--- nothing refers to it; raises where `cosmic uses` fails. `uses` builds the tree first where no build has.
--- @entry an agent's snippet calls it by name
function Host.uses(symbol: string, paths?: {string}): mut {Host.Hit}
  if symbol:sub(1, 1) == "-" then
    error("host: uses: " .. symbol .. " is no symbol nor file: name one", 2)
  end
  local ran, places = cosmic_json("uses", symbol, paths)
  if ran.cut then error("host: uses: its answer was cut; name paths to narrow it", 2) end
  -- It exits 1 saying "nothing refers to" where none does; anything else that is not ok is a failure.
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

--- Each exported function under `paths` (all of the tree where none) that no code outside its own file uses, tests
--- left out, as `cosmic uses --unused` finds them (a `main` left out too): what could be local or dropped, as
--- `Module.name` (`Text.center`),
--- in file and line order; raises where `cosmic uses` fails.
--- @entry an agent's snippet calls it by name
function Host.unused(paths?: {string}): mut {string}
  local ran, found = cosmic_json("uses", "--unused", paths)
  -- `uses --unused` fails on no path it is given: only where its docs cannot be read, the tool is stale, or the program
  -- runs past the snippet's time, is ended or prints more than a capture keeps (16 MiB); an empty list would then be a
  -- wrong answer.
  -- mutation: race: only a failing host or program reaches it, which no test makes cheaply
  if not ran.ok or ran.cut then error("host: unused: " .. ran.output, 2) end
  local names: mut {string} = {}
  for _, unused in ipairs(found) do
    local name = Json.string_of(unused["symbol"])
    if name ~= nil then names[#names + 1] = name end
  end
  return names
end

--- Renames `old`, a module's member, a record's field or a class's method as [`Host.uses`] names it (`Money.format`,
--- `Invoice.Line.name`), to `new`, a bare name (`render`), as `cosmic fix --rename old=new` does: at its declaration, at
--- each place `uses` finds, and at each table key, write or method call the checker refuses by the old name;
--- then it lays out and builds the tree. A line it could not tell apart is told in `output` and left. `ok` where the tree builds after.
--- @entry an agent's snippet calls it by name
function Host.rename(old: string, new: string): Host.Ran
  return cosmic_ran("fix", { "--rename", old .. "=" .. new })
end

--- The repository whose worktree holds the working directory; raises where there is none.
local function repo_here(verb: string): Git.Repo
  local repo, why = Git.open(".")
  if repo == nil then error("host: " .. verb .. ": " .. tostring(why), 3) end
  return repo
end

--- What `git status` reports of the repository here ([`Git.Status`]): the branch, `staged` (what a commit would
--- record), `unstaged`, `untracked` (ignore rules applied) and `filtered` (tracked files whose attributes ask for a
--- conversion this module does not run, which [`Host.git_add`] refuses). It runs no git program. Raises where the
--- directory is in no repository.
function Host.git_status(): Git.Status
  local status, why = repo_here("git_status"):status()
  if status == nil then raise("git_status", why) end
  return status
end

--- The newest `limit` commits (all where none) from HEAD, or from the revision `from` (`main`, `HEAD~2`), newest first,
--- as [`Git.Commit`]: `message`, `author.name`, `parents`. Raises where there is no such revision.
function Host.git_log(limit?: integer, from?: string): {Git.Commit}
  local commits, why = repo_here("git_log"):log({ limit = limit, from = from })
  if commits == nil then raise("git_log", why) end
  return commits
end

--- A unified diff of each changed file (those of `paths` where named: a file, or a directory for the changes under it;
--- each path is from the top of the worktree) of the working tree against HEAD, as `git diff HEAD` writes it
--- ([`Git.Repo.diff`]): new and deleted file modes, `index` lines, links, submodules, and a binary file as one
--- `Binary files` line. Untracked files are not in it (they are in `Host.git_status().untracked`). Raises where the
--- directory is in no repository.
function Host.git_diff(paths?: {string}): string
  local text, why = repo_here("git_diff"):diff(paths)
  if text == nil then raise("git_diff", why) end
  return text
end

--- Stages `paths` (each from the top of the worktree: a file, a link, or a path deleted from the tree), as
--- `git add` does; a directory is refused (name its files), and so is a file whose attributes ask for a conversion
--- cosmic does not run (an LFS pattern, ident, a line-ending conversion of a file with a carriage return).
--- Raises where it refuses, and then stages nothing.
--- @entry an agent's snippet calls it by name
function Host.git_add(paths: {string})
  local _, why = Host.call("git.add", { paths = Json.array(paths) })
  if why ~= nil then raise("git_add", why) end
end

--- Commits what is staged on top of HEAD, as `git commit -m message` does with no hook run, as the identity of the
--- repository's config (`user.name`, `user.email`); returns the new commit's oid. Raises where nothing is
--- staged or there is no identity.
--- @entry an agent's snippet calls it by name
function Host.git_commit(message: string): string
  local oid, why = Host.call("git.commit", { message = message })
  if not (oid is string) then
    error("host: git_commit: " .. (if why ~= nil then tostring(why) else "the agent answered no oid" end), 2)
  end
  return oid
end

--- Pushes HEAD to the branch `branch` of the origin on GitHub, which starts with the agent's branch prefix
--- (`agent/`): a new branch, or one this session pushed, moved forward, never forced. Raises where it refuses, or
--- where no GitHub credential is set.
--- @entry an agent's snippet calls it by name
function Host.git_push(branch: string): Host.Pushed
  local got, why = Host.call("git.push", { branch = branch })
  local fields, _ = Json.to_object(got)
  local name, oid = if fields ~= nil then fields["branch"] else nil end, if fields ~= nil then fields["oid"] else nil end
  if not (name is string) or not (oid is string) then
    error("host: git_push: " .. (if why ~= nil then tostring(why) else "the agent answered no branch" end), 2)
  end
  return { branch = name, oid = oid }
end

--- Opens the pull request `pull` on the origin on GitHub, a draft unless `draft` is false. Raises where it refuses,
--- or where no GitHub credential is set.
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
    error("host: github_pr: " .. (if why ~= nil then tostring(why) else "the agent answered no pull request" end), 2)
  end
  return { number = number, url = url }
end

--- Asks to have `path`, a file or directory outside the working directory, opened to the snippets: `letters` are of `r`
--- (read), `w` (write), `x` (run) and `c` (create and remove). The user decides, or the judge of auto mode for them. It
--- holds from the next tool call on, not in this snippet, and what this one left running ends. Raises where it stays
--- closed.
--- @entry an agent's snippet calls it by name
function Host.request_access(path: string, letters: string)
  local got, why = Host.call("access.request", { path = path, letters = letters })
  if got ~= true then
    error("host: request_access: " .. (if why ~= nil then tostring(why) else "the agent gave no answer" end), 2)
  end
end

--- Runs the tests of `paths` (the test files, or the directories that hold them; the whole tree where none), as
--- `cosmic test` runs them, in the snippet's sandbox: what it printed, and `ok` where every test passed. It runs
--- with commands or without, as only cosmic itself may run.
--- @entry an agent's snippet calls it by name
function Host.test(paths?: {string}): Host.Ran
  local ran = cosmic_ran("test", paths or {})
  return ran
end

--- Writes `text` to the file `path`, in place of what it held, as `>` does, a device itself too; a link
--- to a file is replaced, not followed. A list of lines is written one a line, each ending in a newline. It writes text: where the text is not UTF-8 (a raw digest, say), it raises naming the first byte that
--- is not, and writes nothing; Fs.write writes any bytes. Raises too where it cannot be written.
function Host.write(path: string, text: string | {string})
  refuse_git("write", path, linked(path))
  local body = if text is string then text elseif #text == 0 then "" else table.concat(text, "\n") .. "\n" end
  local _, bad = utf8.len(body)
  if bad ~= nil then
    error("host: write: " .. path .. ": byte " .. tostring(bad) .. " is not UTF-8 text, so nothing is written (a digest " ..
        "from Hash.sha256 is raw bytes: Hash.hex_sha256 spells it as sha256sum does; Fs.write writes bytes)", 2)
  end
  -- What goes into a device leaves no file to tell of.
  local device = Fs.in_place(path) == true
  local ok, why = Fs.write_output(path, body)
  if not ok then raise_write("write", path, why) end
  local hears = noted
  if hears ~= nil and not device then
    local _, newlines = body:gsub("\n", "")
    hears({ path = path, lines = newlines + (if body ~= "" and body:sub(-1) ~= "\n" then 1 else 0 end) })
  end
end

--- The Teal of `require("mcp." .. server)`: the records and functions a snippet calls the server's tools by
--- ([`cosmic.agent.mcp_module`]). A plain string, to print: where there is none, it says why.
--- @entry an agent's snippet calls it by name
function Host.declaration(server: string): string
  local tools, why = tools_of(server)
  if tools == nil then return "host: declaration: " .. tostring(why) end
  return McpModule.made(server, tools).teal
end

--- The rows of one read-only SQLite statement on the agent's sessions.db, whose tables [`cosmic.agent.sessions`]
--- names (`?1` is the session's id); at most 512KB of JSON, so narrow a large one with LIMIT and OFFSET. Raises where it fails, as "host: ...".
function Host.history(query: string): {Host.Row}
  return objects("history", { query = query })!
end

--- The characters of a kept output one history call reads: JSON takes a control character as six bytes, so a part
--- stays within the 512KB a reply holds.
local OUTPUT_PART <const> = 64 * 1024

--- The text kept of output `id` of sessions.db, which the note atop a cut output names ("kept as output 17"): what
--- the tool's call gave, but for a run output past 64KB, of which its first 16KB and last 48KB are kept; bytes that
--- are not UTF-8 come back replaced. It reads any session's outputs, as Host.history does: a forked session's notes
--- name the outputs of the session it was copied from. Raises where it fails, as "host: output: ...".
--- @entry an agent's snippet calls it by name
function Host.output(id: integer): string
  local function rows_of(query: string): {Host.Row}
    local rows, why = objects("history", { query = query })
    if rows == nil then error("host: output: " .. tostring(why):gsub("^host: history: ", ""), 3) end
    return rows
  end
  local sized = rows_of("SELECT length(text) AS n FROM outputs WHERE id = " .. tostring(id))[1]
  local n = if sized ~= nil then sized["n"] else nil end
  if not (n is integer) then
    error("host: output: no output " .. tostring(id) .. " in sessions.db", 2)
  end
  local parts: mut {string} = {}
  for start = 1, n, OUTPUT_PART do
    local row = rows_of("SELECT substr(text, " .. tostring(start) .. ", " .. tostring(OUTPUT_PART) ..
        ") AS part FROM outputs WHERE id = " .. tostring(id))[1]
    local part = if row ~= nil then row["part"] else nil end
    if not (part is string) then
      error("host: output: output " .. tostring(id) .. " changed as it was read", 2)
    end
    parts[#parts + 1] = part
  end
  return table.concat(parts)
end

--- What the agent's tool `name` returns for `input`, as the model would call it: its text. Only a tool code may call
--- is called (`callers` "code" or "both", cosmic.agent.tools), under the agent's `before` and `after` as a call by
--- code. Raises where the call is refused or the tool's result is an error, as "host: use: ...".
--- @entry an agent's snippet calls it by name
function Host.use(name: string, input?: {string: Json.Value}): string
  local none: {string: Json.Value} = {}
  local answer = Host.call("use", { name = name, input = input or none })!
  if not (answer is string) then error("host: use: the agent's reply is no text", 2) end
  return answer
end

--- The tools the MCP server `server` offers, as it lists them; the first call to a server starts it. Raises where it fails, as "host: ...".
function Host.tools(server: string): {{string: Json.Value}}
  return tools_of(server)!
end

--- What the MCP server `server` replied for the tool `tool` called with `arguments`, read: its text, blocks and
--- `structuredContent`; a tool that ran and failed (`isError`) raises with its text. Raises where it fails, as "host: ...".
function Host.tool(server: string, tool: string, arguments?: {string: Json.Value}): Host.Result
  return tool_of(server, tool, arguments)!
end

--- The `structuredContent` the MCP server `server` replied for the tool `tool` called with `arguments`, its null
--- members taken out, as [`Host.tool`] calls it: for a tool that lists an `outputSchema`, which the client holds its
--- result to. A result with none raises, as does a call that fails, as [`Host.tool`] does.
function Host.structured(server: string, tool: string, arguments?: {string: Json.Value}): Json.Value
  local structured = tool_of(server, tool, arguments)!.structured
  if structured == nil then
    error("mcp: " .. server .. "." .. tool .. ": the tool answered no structuredContent", 2)
  end
  return structured
end

--- The most bytes of an image that one call carries in base64 (cmd/cosmic/agent_worker.tl, `MAX_CALL`).
local SHOWN_MOST <const> = 380 * 1024

--- `bytes`, an image, as one call can carry it: a larger one is a JPEG with fewer pixels. One that is cut short is refused
--- here, as a model's API refuses it, with each later request of the session.
local function carried(bytes: string): (string) | (nil, Failure)
  -- Loaded where an image is shown, as the worker reads this module before each first snippet.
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

--- Shows the model an image with what the snippet prints, once the snippet has ended: `image` is the bytes of a PNG,
--- JPEG, GIF or WebP (`Host.show(Fs.read("plot.png")!)`), or what a tool of an MCP server replied, whose images are all shown. At
--- most four a snippet; a large one is made smaller. Raises where it fails, as "host: show: ...": also where the model
--- takes no images.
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

--- Ends the turn with `text` as the reply to the user, once the snippet has run to its end: no request asks the model
--- for one, so a snippet that has what the user asked for saves a turn. `text` is a template, as [`Template.text`]
--- takes one, filled from `data`: `Host.reply("{{.n}} files, {{.big}} over 1 MB", { n = #files, big = big })`. Given
--- as a string literal, the build checks its slots against `data` before the snippet runs, and refuses a slot where
--- there is no data. Text that is no literal is replied as it is where it has no `{{`, and raises where it has one.
--- A snippet that raises gives no answer, and the last answer given is the one. Raises where it fails. (The agent's
--- call for it is named `answer`.)
--- @entry an agent's snippet calls it by name
function Host.reply(text: Template.Source, data?: any)
  local _, why = Host.call("answer", { text = Template.text(text, data) })
  if why ~= nil then error(tostring(why), 2) end
end

return Host
