--- `cosmic deploy`: makes what is at Cloudflare agree with the project's `cloudflare.tl` ([`cosmic.cloudflare`]). The help page
--- ([`cmd.cosmic.help.deploy`]) says what a program finds there; core/wasm/worker.mjs is what runs it.
---
--- What is there is asked first, and everything that can stop a deploy is found before anything is changed: the file is read, the
--- names are looked up, the programs are built. Then [`cmd.cosmic.deploy_plan`] says what differs, and that is made: first the
--- stores, and then the Workers in the file's order. Each step leaves what a second run goes on from.
---
--- An upload is one request, and Cloudflare changes from the old Worker to the new in one step. A first one of a program also
--- makes the class of durable object that keeps its files, which Cloudflare refuses to make twice.

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Cloudflare = require("cosmic.cloudflare")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local api = require("cmd.cosmic.deploy_api")
local bare = require("internal.build.bare")
local build = require("cmd.cosmic.build")
local deploy_files = require("cmd.cosmic.deploy_files")
local deploy_plan = require("cmd.cosmic.deploy_plan")
local paths = require("internal.build.paths")
local tree = require("internal.build.tree")
local verb_spec = require("cmd.cosmic.verb_spec")
local type Failure = require("cosmic.failure")
local type Flags = require("cosmic.flags")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- What a build came to.
  record Built
    --- The program for wasm; nil where there is none.
    bytes?: string
    --- 0, or the exit code of what the build has complained of.
    code: integer
  end
  --- What the file `cloudflare.tl` came to.
  record File
    --- Whether there is one.
    there: boolean
    --- What it returns, as JSON; nil where it does not run.
    text?: string
    --- 0, or the exit code of what running it has complained of.
    code: integer
  end
  --- What a run reads and does: what a test stands in for.
  record Io is bare.Io
    env: {string:string}
    --- Sends a request to Cloudflare: the response, or nil and why none came.
    send: api.Send
    --- Runs the project's `cloudflare.tl`.
    file: function(): verb.File
    --- Builds the program `name` at `path` for wasm.
    build: function(argv: {string}, path: string, name: string): verb.Built
    --- The script `name` of core/wasm, or nil and why not.
    script: function(name: string): string?, string
  end
  --- Runs the line `read` and returns its exit code.
  run: function(read: verb_spec.Read, io: verb.Io): integer
end

local API <const> = "https://api.cloudflare.com/client/v4/accounts/"
local TIMEOUT_NS <const> = Clock.seconds(300)
--- The runtime of that day is what core/wasm/worker_check.mjs tests: move the two together.
local COMPATIBLE <const> = "2026-12-01"
--- The scripts that go up beside a program: each is a file of core/wasm.
local SCRIPTS <const>: {string} = { "worker.mjs", "worker_files.mjs", "worker_http.mjs", "worker_stores.mjs", "host.mjs" }
--- The file that says what a project has at Cloudflare.
local APP_FILE <const> = "cloudflare.tl"

--- What the line asks for.
local record Asked
  --- The app of the one program that the line names, whose name is ""; nil where the file has it.
  app?: Cloudflare.App
  --- Only show what would be done.
  plan: boolean
  --- What to delete, as `d1/notes`.
  delete?: string
  --- The secrets to set anew.
  anew: {string:boolean}
end

--- What the line asks for, or nil and why it is refused.
local function asked_of(line: Flags.Parsed): Asked?, string
  local path = line.words[1]
  if #line.words > 1 then
    return nil, "it takes one program, as cmd/hello: " .. APP_FILE .. " has several"
  end
  local anew: mut {string:boolean} = {}
  for _, name in ipairs(line.all["--secret"] or {}) do
    if name:match("^[%a_][%w_]*$") == nil then
      return nil, "--secret takes the name of a variable, not " .. bare.shown((name:gsub("=.*", "=...")))
    end
    if anew[name] == true then return nil, "--secret " .. name .. " is there twice" end
    anew[name] = true
  end
  local delete = line.values["--delete"]
  if delete ~= nil then
    if path ~= nil or line.set["--plan"] == true or next(anew) ~= nil then
      return nil, "--delete goes alone"
    end
    -- Somebody else gives a store any name.
    if delete:match("^worker/[a-z0-9_-]+$") == nil and delete:match("^d1/.") == nil and delete:match("^kv/.") == nil then
      return nil, "--delete takes worker/NAME, d1/NAME or kv/NAME, not " .. bare.shown(delete)
    end
  end
  local name = line.values["--name"]
  if path == nil then
    if name ~= nil then
      return nil, "--name is for one program, as cmd/hello: " .. APP_FILE .. " has the names of others"
    end
    return { plan = line.set["--plan"] == true, delete = delete, anew = anew }, ""
  end
  local program = ("/" .. path):match("/cmd/([^/]+)/?$")
  if program == nil then
    return nil, "it takes the directory of a program, as cmd/hello, not " .. bare.shown(path)
  end
  local secrets: mut {string} = {}
  for secret in pairs(anew) do
    secrets[#secrets + 1] = secret
  end
  table.sort(secrets)
  local called = name or program
  local app, why = Cloudflare.check({ name = called, workers = { { name = called, program = path, secrets = secrets } } })
  if app == nil then
    return nil, (tostring(why):gsub("^cloudflare: ", "")) .. (if name == nil then ": give another with --name" else "" end)
  end
  return { app = { name = "", workers = app.workers }, plan = line.set["--plan"] == true, anew = anew }, ""
end

--- What goes up for a Worker.
local record Content
  --- 0, or the exit code of what was complained of.
  code: integer
  hash: string
  --- Of a program.
  modules?: {api.Part}
  --- Of files.
  site?: deploy_files.Site
end

--- What goes up for `worker`.
local function content_of(io: verb.Io, argv: {string}, worker: Cloudflare.Worker, complain: function(string)): Content
  local path = worker.program
  if path == nil then
    local site, why = deploy_files.read(worker.files!)
    if site == nil then
      complain(worker.name .. ": " .. why)
      return { code = bare.undone, hash = "" }
    end
    return { code = bare.ok, site = site, hash = Hash.hex_sha256(table.concat({ COMPATIBLE, worker.html_handling or "", worker.not_found_handling or "", site.content }, "\0")) }
  end
  local name = ("/" .. path):match("/cmd/([^/]+)/?$")
  if name == nil then
    complain(worker.name .. ": a program is a directory as cmd/hello, not " .. bare.shown(path))
    return { code = bare.undone, hash = "" }
  end
  local parts: mut {api.Part} = {}
  for _, script in ipairs(SCRIPTS) do
    local text, why = io.script(script)
    if text == nil then
      complain(why)
      return { code = bare.undone, hash = "" }
    end
    parts[#parts + 1] = { name = script, type = "application/javascript+module", body = text, file = true }
  end
  local made = io.build(argv, path, name)
  local program = made.bytes
  if program == nil then return { code = made.code, hash = "" } end
  parts[#parts + 1] = { name = "program.wasm", type = "application/wasm", body = program, file = true }
  local all: mut {string} = { COMPATIBLE }
  for _, part in ipairs(parts) do
    all[#all + 1] = Hash.hex_sha256(part.body)
  end
  return { code = bare.ok, modules = parts, hash = Hash.hex_sha256(table.concat(all, "\0")) }
end

--- Puts the Worker of `step` there: "", or why not. `ids` has the ids of the stores by `kind/name`.
local function put(io: verb.Io, app: Cloudflare.App, step: deploy_plan.Step, content: Content, ids: {string:string}, others: {string}): string
  local worker = step.worker
  local path = "/workers/scripts/" .. worker.name
  -- With none it goes as `[]`, which takes away the old ones, and not as `{}`.
  local tags = Json.array(deploy_plan.tags(app.name, others))
  local annotations: {string:string} = { [api.CONTENT] = step.content }
  local parts: mut {api.Part} = {}
  local metadata: string? = nil
  local unwritten: Failure? = nil
  local site = content.site
  if site ~= nil then
    local jwt, unsent = deploy_files.send(io.send, worker.name, site)
    if jwt == nil then return unsent end
    metadata, unwritten = Json.encode_any({ compatibility_date = COMPATIBLE, tags = tags, annotations = annotations, assets = { jwt = jwt, config = {
      html_handling = worker.html_handling, not_found_handling = worker.not_found_handling, _headers = site.headers, _redirects = site.redirects,
    } } })
  else
    local bindings: mut {deploy_plan.Bound} = { { type = "durable_object_namespace", name = deploy_plan.PROGRAM, class_name = deploy_plan.CLASS },
      { type = "plain_text", name = deploy_plan.COPIES, text = worker.copies or "one" } }
    for name, value in pairs(worker.variables or {}) do
      bindings[#bindings + 1] = { type = "plain_text", name = name, text = value }
    end
    for _, name in ipairs(step.secrets) do
      bindings[#bindings + 1] = { type = "secret_text", name = name, text = io.env[name]! }
    end
    for name, store in pairs(worker.d1 or {}) do
      bindings[#bindings + 1] = { type = "d1", name = name, database_id = ids["d1/" .. store]! }
    end
    for name, store in pairs(worker.kv or {}) do
      bindings[#bindings + 1] = { type = "kv_namespace", name = name, namespace_id = ids["kv/" .. store]! }
    end
    metadata, unwritten = Json.encode_any({
      main_module = SCRIPTS[1], compatibility_date = COMPATIBLE, tags = tags, annotations = annotations, bindings = bindings,
      -- Nobody can read a secret back, so one that the file does not name is told of and not dropped.
      keep_bindings = { "secret_text" },
      -- What the program says, and not each request: its log would have the address of whoever asks.
      observability = { enabled = true, logs = { enabled = true, invocation_logs = false } },
      migrations = if step.first then { new_tag = "v1", new_sqlite_classes = { deploy_plan.CLASS } } else nil end,
    })
  end
  if metadata == nil then return tostring(unwritten) end
  parts[1] = { name = "metadata", type = "application/json", body = metadata, file = false }
  for _, part in ipairs(content.modules or {}) do
    parts[#parts + 1] = part
  end
  local body, content_type = api.form(parts)
  local said = api.ask(io.send, { method = "PUT", path = path, content_type = content_type, body = body })
  return if said.body == nil then said.why else "" end
end

--- Opens or closes the address of the Worker `name` on workers.dev: "", or why not.
local function set_address(io: verb.Io, name: string, open: boolean): string
  local said = api.ask(io.send, { method = "POST", path = "/workers/scripts/" .. name .. "/subdomain", content_type = "application/json",
    body = '{"enabled":' .. tostring(open) .. ',"previews_enabled":false}' })
  return if said.body == nil then "the address of " .. name .. " is not " .. (if open then "open" else "closed" end) .. ": " .. said.why else
    "" end
end

--- Deletes `what`, as `d1/notes`, unless something uses it: "", or why not.
local function delete(io: verb.Io, app: Cloudflare.App, what: string): string
  local kind, name = what:match("^(%w+)/(.*)$")
  local store: deploy_plan.Kind? = if kind == "d1" then "d1" elseif kind == "kv" then "kv" else nil end
  if name == nil then return what .. " is nothing to delete" end
  for _, worker in ipairs(app.workers) do
    if store == nil and worker.name == name then
      return APP_FILE .. " has the Worker " .. name .. ": take it out first"
    end
    if store ~= nil then
      for _, used in pairs(deploy_plan.stores_of(worker, store)) do
        if used == name then
          return APP_FILE .. " has " .. what .. ", in the Worker " .. worker.name .. ": take it out first"
        end
      end
    end
  end
  -- Of a Worker, what that one has says whether `cosmic deploy` made it.
  local actual, unknown = api.actual(io.send, if store == nil then { name = app.name, workers = { { name = name } } } else app end, store)
  if actual == nil then return unknown end
  if store == nil then
    local there = actual.workers[name]
    if there == nil then return "the account has no Worker " .. name end
    if there.marks.app ~= app.name then
      return "the Worker " .. name .. " is " .. (if there.marks.app == "" then "of no app" else "of the app " .. there.marks.app end) .. ": " ..
        (if there.marks.app == "" then "delete it where there is no " .. APP_FILE else "delete it from there" end)
    end
    if app.name == "" and not deploy_plan.runs(there) then
      return "`cosmic deploy` did not make the Worker " .. name
    end
    local said = api.ask(io.send, { method = "DELETE", path = "/workers/scripts/" .. name })
    return if said.body == nil then said.why else "" end
  end
  local id: string? = nil
  for one, called in pairs(actual.stores[store]!) do
    if called == name then id = one end
  end
  if id == nil then return "the account has no " .. what end
  -- Of any app, or of none.
  for worker, there in pairs(actual.workers) do
    for _, bindings in ipairs({ there.bindings, there.newest }) do
      for _, bound in ipairs(bindings) do
        if bound.database_id == id or bound.namespace_id == id then
          return "the Worker " .. worker .. " still uses " .. what
        end
      end
    end
  end
  return api.delete_store(io.send, store, id)
end

--- Runs the line `read` and returns its exit code.
local function run(read: verb_spec.Read, io: verb.Io): integer
  local complain = bare.complainer("deploy", io.err)
  local asked, refusal = asked_of(read.line)
  if asked == nil then
    complain(refusal)
    return bare.refused
  end
  local function undone(why: string): integer
    complain(why)
    return bare.undone
  end
  local app = asked.app
  local file = io.file()
  if app ~= nil and file.there then
    complain("the project has a " .. APP_FILE .. ", which says what goes: run `cosmic deploy` with no program")
    return bare.refused
  end
  if app == nil and not file.there and asked.delete ~= nil then
    app = { name = "", workers = {} }
  elseif app == nil then
    if not file.there then
      complain("there is no " .. APP_FILE .. " here: write one, or name a program, as cmd/hello")
      return bare.refused
    end
    if file.text == nil then return file.code end
    if file.text:sub(1, 1) ~= "{" then
      return undone(APP_FILE .. ": it has to return a Cloudflare.App, and to print nothing")
    end
    local read_app, unread = Cloudflare.decode(file.text)
    if read_app == nil then
      return undone(APP_FILE .. ": " .. tostring(unread))
    end
    app = read_app
    for name in pairs(asked.anew) do
      local known = false
      for _, worker in ipairs(app.workers) do
        for _, secret in ipairs(worker.secrets or {}) do
          known = known or secret == name
        end
      end
      if not known then
        return undone("--secret " .. name .. ": " .. APP_FILE .. " has no such secret")
      end
    end
  end
  for _, variable in ipairs({ "CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN" }) do
    if (io.env[variable] or "") == "" then return undone(variable .. " is not set") end
  end
  if io.env["CLOUDFLARE_ACCOUNT_ID"]!:match("^%x+$") == nil then
    return undone("CLOUDFLARE_ACCOUNT_ID is no account's id")
  end
  local what = asked.delete
  if what ~= nil then
    local why = delete(io, app, what)
    if why ~= "" then return undone(why) end
    local wrote, lost = io.out("- " .. what .. ": deleted\n")
    return bare.written(complain, wrote, lost)
  end

  -- What stops a deploy is asked before the build, which takes longer.
  local actual, unknown = api.actual(io.send, app)
  if actual == nil then return undone(unknown) end
  local taken = deploy_plan.refusal(app, actual)
  if taken ~= nil then return undone(taken) end
  -- Which secrets are missing, and which addresses are open, does not depend on the content.
  local early = deploy_plan.of(app, actual, {}, asked.anew).steps
  local account, homeless = api.address(io.send, "/workers/subdomain")
  if account == nil then return undone("the account's workers.dev subdomain: " .. homeless) end
  local subdomain = account.subdomain or ""
  local opens = false
  for _, step in ipairs(early) do
    opens = opens or step.open
  end
  if subdomain == "" and opens then
    return undone("the account has no workers.dev subdomain: choose one under Workers at Cloudflare")
  end
  for _, step in ipairs(early) do
    for _, name in ipairs(step.secrets) do
      -- An empty one is most often one that CI does not have.
      if (io.env[name] or "") == "" then
        return undone(name .. ", a secret of " .. step.worker.name .. ", is not set here" .. (if asked.anew[name] == true then "" else ", and the Worker has none" end))
      end
    end
  end
  local contents: mut {string: Content} = {}
  local hashes: mut {string:string} = {}
  for _, worker in ipairs(app.workers) do
    local content = content_of(io, read.argv, worker, complain)
    if content.code ~= bare.ok then return content.code end
    contents[worker.name] = content
    hashes[worker.name] = content.hash
  end
  local plan = deploy_plan.of(app, actual, hashes, asked.anew)
  local lines = deploy_plan.lines(plan)
  if asked.plan then
    local wrote, lost = io.out(table.concat(lines, "\n") .. "\n")
    return bare.written(complain, wrote, lost)
  end
  for _, line in ipairs(lines) do
    io.err(line)
  end

  local ids: mut {string:string} = {}
  for _, kind in ipairs(deploy_plan.KINDS) do
    for id, name in pairs(actual.stores[kind]!) do
      ids[kind .. "/" .. name] = id
    end
  end
  for _, store in ipairs(plan.stores) do
    local id, why = api.make(io.send, store.kind, store.name)
    if id == nil then return undone(why) end
    ids[store.kind .. "/" .. store.name] = id
  end
  for _, step in ipairs(plan.steps) do
    local name = step.worker.name
    local there = actual.workers[name]
    -- What is to be closed is closed before something new is there to see.
    if step.address and not step.open and not step.first then
      local why = set_address(io, name, false)
      if why ~= "" then return undone(why) end
    end
    if step.upload then
      local why = put(io, app, step, contents[name]!, ids, if there ~= nil then there.marks.others else {} end)
      if why ~= "" then return undone(why) end
    end
    if step.address and (step.open or step.first) then
      local why = set_address(io, name, step.open)
      if why ~= "" then
        return undone(name .. " is in place, but " .. why .. (if app.name == "" then "; open workers.dev in its settings there" else "; run it again" end))
      end
    end
    if not step.open then
      if app.name == "" then
        io.err("deploy: " .. name .. " is in place, but its address is closed: open workers.dev in its settings at Cloudflare for others to reach it")
      end
      continue
    end
    local wrote, lost = io.out("https://" .. name .. "." .. subdomain .. ".workers.dev\n")
    if not wrote then return bare.written(complain, wrote, lost) end
  end
  return bare.ok
end

verb.run = run

--- Builds the program `name` at `path`, as `cosmic build --arch wasi-wasm32` does.
local function built(argv: {string}, path: string, name: string): verb.Built
  local complain = bare.complainer("deploy", bare.err)
  local function undone(why: string): verb.Built
    complain(why)
    return { code = bare.undone }
  end
  local root, rootless = Fs.absolute(".")
  if root == nil then return undone(tostring(rootless)) end
  local at, unread = tree.standing(root)
  if at == nil then return undone(unread) end
  if at.own then return undone("this is cosmic's own tree, whose program is no web server") end
  local made = build.make({ argv = argv, root = root, host = true, under = { path }, arch = "wasi-wasm32" })
  if made.code ~= bare.ok then return { code = made.code } end
  local names = made.names
  if names == nil or #names ~= 1 or names[1] ~= name then
    return undone("there is no " .. path .. "/main.tl")
  end
  local program, lost = Fs.read(paths.resolve(root).bin .. "/" .. name)
  if program == nil then return undone(tostring(lost)) end
  -- The build has let go of the tree's lock.
  if program:sub(1, 4) ~= "\0asm" then
    return undone("another build has written " .. name .. " meanwhile: run it again")
  end
  return { bytes = program, code = bare.ok }
end

--- The script `name` that this cosmic carries.
local function script(name: string): string?, string
  local databases = Store.databases()
  -- The desktop's page has these two as well, and one copy does for both.
  local path = (if name == "host.mjs" or name == "worker_http.mjs" then "desktop/" else "worker/" end) .. name
  -- The binary's own database is always the last of them.
  local rows, why = Array.at(databases, #databases):rows("SELECT data FROM payload WHERE program = 'cosmic' AND path = ?1", { { text = path } })
  if rows == nil then return nil, tostring(why) end
  local row = rows[1]
  if row == nil then return nil, "this cosmic does not carry " .. path end
  return row:bytes(1), ""
end

--- Runs the `cloudflare.tl` of this directory, checked as any file of it, in a process of its own.
local function file(): verb.File
  local complain = bare.complainer("deploy", bare.err)
  local status, unseen = Fs.status(APP_FILE)
  if status == nil then
    complain(tostring(unseen))
    return { there = true, code = bare.undone }
  end
  if not status.exists then return { there = false, code = bare.ok } end
  local words: {string} = { "-e", 'return require("cloudflare")' }
  local argv, env, fds = Proc.relaunch_command(words, nil, nil, false)
  if argv == nil then
    complain(tostring(env))
    return { there = true, code = bare.undone }
  end
  local ran, why = Child.run(argv, { env = env, fds = fds, timeout_ns = TIMEOUT_NS, stdout = "capture" })
  if ran == nil then
    complain(APP_FILE .. ": " .. tostring(why))
    return { there = true, code = bare.undone }
  end
  if ran.code ~= 0 then
    return { there = true, code = if ran.code == 4 then 4 else bare.undone end }
  end
  return { there = true, text = ran.stdout, code = bare.ok }
end

verb.spec = {
  name = "deploy",
  guide = "none: puts a program at Cloudflare, which doc/guides/web-deploy.md covers; the quickstart does not",
  tests = { "cmd.cosmic.deploy_test" },
  bare = true,
  parsed = function(read: verb_spec.Read): integer
    local env = Env.all()
    local function send(request: api.Request): Http.Reply?, string
      local headers: mut {string:string} = { Authorization = "Bearer " .. (request.token or env["CLOUDFLARE_API_TOKEN"] or "") }
      local content_type = request.content_type
      if content_type ~= nil then headers["Content-Type"] = content_type end
      local reply, why = Http.request(request.method, API .. (env["CLOUDFLARE_ACCOUNT_ID"] or "") .. request.path,
        { follow = false, timeout_ns = TIMEOUT_NS, headers = headers, body = request.body })
      if reply == nil then return nil, tostring(why) end
      return reply, ""
    end
    return run(read, { out = bare.out, err = bare.err, env = env, send = send, file = file, build = built, script = script })
  end,
  exits = "`deploy` prints the address of each Worker that has one open and exits 0 once all are in place, or, with --plan, once it has said what it would do; 2 when it refuses the command line, 4 where a file does not compile, and 5 where a variable is not set, a name is taken, Cloudflare refuses, or this cosmic has no core for wasm.",
  passthrough = "it needs an account at Cloudflare, so its own test holds it (cmd/cosmic/deploy_test.tl)",
}

return verb
