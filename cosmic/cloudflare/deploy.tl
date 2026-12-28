--- Implements [`Cloudflare.main`]: brings Cloudflare into agreement with an app definition. core/wasm/worker.mjs runs
--- each program there.
---
--- A deploy reads the remote state first and checks everything that can stop it before changing anything: it resolves
--- names and builds the programs. [`plan`] then computes the differences, and the deploy applies them in order:
--- stores first, then Workers in the app's order. Each step leaves state that a second run continues from.
---
--- Each Worker upload is one request, and Cloudflare switches from the old Worker to the new one in one step. The
--- first upload of a program also creates the durable object class that keeps its files, which Cloudflare refuses to
--- create twice.
---
--- [`Cloudflare.main`]: init.tl
--- [`plan`]: plan.tl
--- @tree

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local remote = require("cosmic.cloudflare.remote")
local files = require("cosmic.cloudflare.files")
local plan = require("cosmic.cloudflare.plan")
local type Cloudflare = require("cosmic.cloudflare.definition")
local type Failure = require("cosmic.failure")

local record deploy
  --- Side effects of a deploy run, replaced by stubs in tests.
  record Io
    env: {string:string}
    --- Writes a line to standard output (returning "" or an error message) and to standard error.
    out: function(line: string): string
    err: function(line: string)
    --- Sends a request to Cloudflare and returns the response, or nil and an error message.
    send: remote.Send
    --- Builds the program `name` at `path` for wasm and returns its bytes, or nil and an error message.
    build: function(path: string, name: string): string?, string
    --- Returns the script `name` from core/wasm, or nil and an error message.
    script: function(name: string): string?, string
  end
  --- Returns the wasm bytes for `name` embedded in `from` (a database produced by `cosmic build`), or nil and an
  --- error message.
  carried: function(from: Sqlite.Handle, name: string): string?, string
  --- Returns whether the running binary is `cosmic` itself (which can build programs), regardless of how the deploy
  --- was invoked.
  in_cosmic: function(): boolean
  --- Command-line options for deploy.
  mut command: Flags.Command
end

deploy.command = {
  about = "make what is at Cloudflare agree with this program",
  usage = "[--plan] [--secret <NAME>]... [--delete <kind/name>]",
  spec = {
    ["--plan"] = { about = "say what would be done, and change nothing" },
    ["--secret"] = { value = "NAME", about = "update this secret from the local environment variable; repeat for more" },
    ["--delete"] = { value = "kind/name", about = "delete worker/NAME, d1/NAME or kv/NAME not in the app, along with all its data" },
  },
}

local API <const> = "https://api.cloudflare.com/client/v4/accounts/"
local TIMEOUT_NS <const> = Clock.seconds(300)
--- Matches the compatibility date tested by core/wasm/worker_check.mjs: update both together.
local COMPATIBLE <const> = "2026-12-01"
--- Scripts uploaded beside a program, each from core/wasm.
local SCRIPTS <const>: {string} = { "worker.mjs", "worker_files.mjs", "worker_http.mjs", "worker_stores.mjs", "host.mjs" }

--- More than any program that a Worker takes.
local MOST_BYTES <const> = 1 << 28

--- Parsed command-line options.
local record Asked
  --- Only show what would be done.
  plan: boolean
  --- Resource to delete, such as `d1/notes`.
  delete?: string
  --- Secrets to update.
  anew: {string:boolean}
end

--- Parses and validates `line` against `app`, returning the options or nil and an error message.
local function asked_of(line: Flags.Parsed, app: Cloudflare.App): Asked?, string
  if #line.words > 0 then
    return nil, "takes no positional arguments; the program defines what to deploy"
  end
  local secrets: mut {string:boolean} = {}
  for _, worker in ipairs(app.workers) do
    for _, secret in ipairs(worker.secrets or {}) do
      secrets[secret] = true
    end
  end
  local anew: mut {string:boolean} = {}
  for _, name in ipairs(line.all["--secret"] or {}) do
    -- Redacts any value passed with the name so it is not printed a second time.
    if secrets[name] ~= true then
      return nil, "--secret takes the name of a secret of the app, not '" .. (name:gsub("=.*", "=...")) .. "'"
    end
    anew[name] = true
  end
  local delete = line.values["--delete"]
  if delete ~= nil then
    if line.set["--plan"] == true or next(anew) ~= nil then
      return nil, "--delete cannot be combined with other flags"
    end
    -- Externally created stores can have any name.
    if delete:match("^worker/[a-z0-9_-]+$") == nil and delete:match("^d1/.") == nil and delete:match("^kv/.") == nil then
      return nil, "--delete takes worker/NAME, d1/NAME or kv/NAME, not '" .. delete .. "'"
    end
  end
  return { plan = line.set["--plan"] == true, delete = delete, anew = anew }, ""
end

--- Upload payload for a Worker.
local record Content
  hash: string
  --- Of a program.
  modules?: {remote.Part}
  --- Of files.
  site?: files.Site
end

--- Builds or reads the upload payload for `worker`, returning it or nil and an error message.
local function content_of(io: deploy.Io, worker: Cloudflare.Worker): Content?, string
  local path = worker.program
  if path == nil then
    local site, why = files.read(worker.files!)
    if site == nil then return nil, why end
    return { site = site, hash = Hash.hex_sha256(table.concat({ COMPATIBLE, worker.html_handling or "", worker.not_found_handling or "", site.content }, "\0")) }, ""
  end
  local name = ("/" .. path):match("/cmd/([^/]+)/?$")
  if name == nil then
    return nil, "a program must be a directory like cmd/hello, not '" .. path .. "'"
  end
  local parts: mut {remote.Part} = {}
  for _, script in ipairs(SCRIPTS) do
    local text, why = io.script(script)
    if text == nil then return nil, why end
    parts[#parts + 1] = { name = script, type = "application/javascript+module", body = text, file = true }
  end
  local program, unbuilt = io.build(path, name)
  if program == nil then return nil, unbuilt end
  parts[#parts + 1] = { name = "program.wasm", type = "application/wasm", body = program, file = true }
  local all: mut {string} = { COMPATIBLE }
  for _, part in ipairs(parts) do
    all[#all + 1] = Hash.hex_sha256(part.body)
  end
  return { modules = parts, hash = Hash.hex_sha256(table.concat(all, "\0")) }, ""
end

--- Uploads the Worker for `step`, returning "" or an error message. `ids` maps `kind/name` to store IDs.
local function put(io: deploy.Io, app: Cloudflare.App, step: plan.Step, content: Content, ids: {string:string}, others: {string}): string
  local worker = step.worker
  local path = "/workers/scripts/" .. worker.name
  local tags = plan.tags(app.name, others)
  local annotations: {string:string} = { [remote.CONTENT] = step.content }
  local parts: mut {remote.Part} = {}
  local metadata: string? = nil
  local unwritten: Failure? = nil
  local site = content.site
  if site ~= nil then
    local jwt, unsent = files.send(io.send, worker.name, site)
    if jwt == nil then return unsent end
    metadata, unwritten = Json.encode_any({ compatibility_date = COMPATIBLE, tags = tags, annotations = annotations, assets = { jwt = jwt, config = {
      html_handling = worker.html_handling, not_found_handling = worker.not_found_handling, _headers = site.headers, _redirects = site.redirects,
    } } })
  else
    local bindings: mut {plan.Bound} = { { type = "durable_object_namespace", name = plan.PROGRAM, class_name = plan.CLASS },
      { type = "plain_text", name = plan.COPIES, text = worker.copies or "one" } }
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
      -- Secrets cannot be read back, so keep any unlisted secret bindings and warn instead of dropping them.
      keep_bindings = { "secret_text" },
      -- Log program output only, not per-request invocation logs, which record client addresses.
      observability = { enabled = true, logs = { enabled = true, invocation_logs = false } },
      migrations = if step.first then { new_tag = "v1", new_sqlite_classes = { plan.CLASS } } else nil end,
    })
  end
  if metadata == nil then return tostring(unwritten) end
  parts[1] = { name = "metadata", type = "application/json", body = metadata, file = false }
  for _, part in ipairs(content.modules or {}) do
    parts[#parts + 1] = part
  end
  local body, content_type = remote.form(parts)
  local said = remote.ask(io.send, { method = "PUT", path = path, content_type = content_type, body = body })
  return if said.body == nil then said.why else "" end
end

--- Enables or disables the workers.dev address for Worker `name`, returning "" or an error message.
local function set_address(io: deploy.Io, name: string, open: boolean): string
  local said = remote.ask(io.send, { method = "POST", path = "/workers/scripts/" .. name .. "/subdomain", content_type = "application/json",
    body = '{"enabled":' .. tostring(open) .. ',"previews_enabled":false}' })
  return if said.body == nil then "its workers.dev address could not be updated: " .. said.why else "" end
end

--- Deletes `what` (such as `d1/notes`) unless something still uses it, returning "" or an error message.
local function delete(io: deploy.Io, app: Cloudflare.App, what: string): string
  local kind, name = what:match("^(%w+)/(.*)$")
  local store: plan.Kind? = if kind == "d1" then "d1" elseif kind == "kv" then "kv" else nil end
  if name == nil then return what .. " is not a valid target to delete" end
  for _, worker in ipairs(app.workers) do
    if store == nil and worker.name == name then
      return "the app has the Worker " .. name .. ": remove it first"
    end
    if store ~= nil then
      for _, used in pairs(plan.stores_of(worker, store)) do
        if used == name then
          return "the app has " .. what .. ", in the Worker " .. worker.name .. ": remove it first"
        end
      end
    end
  end
  local actual, unknown = remote.actual(io.send, app, store)
  if actual == nil then return unknown end
  if store == nil then
    local there = actual.workers[name]
    if there == nil then return "the account has no Worker " .. name end
    if there.marks.app ~= app.name then
      return "the Worker " .. name .. " belongs to " .. (if there.marks.app == "" then "no app" else "the app " .. there.marks.app end) .. ", not to " .. app.name
    end
    local said = remote.ask(io.send, { method = "DELETE", path = "/workers/scripts/" .. name })
    return if said.body == nil then said.why else "" end
  end
  local id: string? = nil
  for one, called in pairs(actual.stores[store]!) do
    if called == name then id = one end
  end
  if id == nil then return "the account has no " .. what end
  -- Check Workers of any app, including unowned ones.
  for worker, there in pairs(actual.workers) do
    for _, bindings in ipairs({ there.bindings, there.newest }) do
      for _, bound in ipairs(bindings) do
        if bound.database_id == id or bound.namespace_id == id then
          return "the Worker " .. worker .. " still uses " .. what
        end
      end
    end
  end
  return remote.delete_store(io.send, store, id)
end

--- Runs the deploy command with `argv` for `app` and returns the exit code.
function deploy.run(app: Cloudflare.App, argv: {string}, io: deploy.Io): integer
  local command = deploy.command
  local function complain(why: string)
    -- Strip control characters so server responses cannot inject terminal escape sequences.
    io.err("deploy: " .. (why:gsub("%c", "?")))
  end
  local function refused(why: string): integer
    complain(why .. "; " .. Flags.usage(command, "deploy"))
    return Flags.REFUSED
  end
  local function undone(why: string): integer
    complain(why)
    return Flags.UNDONE
  end
  local lost = ""
  local function say(line: string)
    local why = io.out(line)
    if lost == "" then lost = why end
  end
  local function done(): integer
    return if lost ~= "" then undone("standard output: " .. lost) else 0 end
  end
  local spec = command.spec!
  if Flags.asks_help(argv, 1, spec) then
    say(Flags.help(command, "deploy"))
    return done()
  end
  local line, wrong = Flags.parse(argv, 1, spec)
  if line == nil then return refused(tostring(wrong)) end
  local asked, refusal = asked_of(line, app)
  if asked == nil then return refused(refusal) end
  for _, variable in ipairs({ "CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN" }) do
    if (io.env[variable] or "") == "" then return undone(variable .. " is not set") end
  end
  if io.env["CLOUDFLARE_ACCOUNT_ID"]!:match("^%x+$") == nil then
    return undone("CLOUDFLARE_ACCOUNT_ID is not a valid account id")
  end
  local what = asked.delete
  if what ~= nil then
    local why = delete(io, app, what)
    if why ~= "" then return undone(why) end
    say("- " .. what .. ": deleted")
    return done()
  end

  -- Check remote state before building, because builds take longer.
  local actual, unknown = remote.actual(io.send, app)
  if actual == nil then return undone(unknown) end
  local taken = plan.refusal(app, actual)
  if taken ~= nil then return undone(taken) end
  -- Missing secrets and open addresses do not depend on Worker content.
  local early = plan.of(app, actual, {}, asked.anew).steps
  local account, homeless = remote.address(io.send, "/workers/subdomain")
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
      -- Treat an empty value as unset; in CI it usually means the secret is missing.
      if (io.env[name] or "") == "" then
        return undone(name .. ", a secret of " .. step.worker.name .. ", is not set here" .. (if asked.anew[name] == true then "" else ", and the Worker has none" end))
      end
    end
  end
  local contents: mut {string: Content} = {}
  local hashes: mut {string:string} = {}
  for _, worker in ipairs(app.workers) do
    local content, why = content_of(io, worker)
    if content == nil then return undone(worker.name .. ": " .. why) end
    contents[worker.name] = content
    hashes[worker.name] = content.hash
  end
  local difference = plan.of(app, actual, hashes, asked.anew)
  local lines = plan.lines(difference)
  if asked.plan then
    for _, one in ipairs(lines) do
      say(one)
    end
    return done()
  end
  for _, one in ipairs(lines) do
    io.err(one)
  end

  local ids: mut {string:string} = {}
  for _, kind in ipairs(plan.KINDS) do
    for id, name in pairs(actual.stores[kind]!) do
      ids[kind .. "/" .. name] = id
    end
  end
  for _, store in ipairs(difference.stores) do
    local id, why = remote.make(io.send, store.kind, store.name)
    if id == nil then return undone(why) end
    ids[store.kind .. "/" .. store.name] = id
  end
  for _, step in ipairs(difference.steps) do
    local name = step.worker.name
    local there = actual.workers[name]
    -- Disable workers.dev before uploading new code so the new Worker is never exposed there.
    if step.address and not step.open and not step.first then
      local why = set_address(io, name, false)
      if why ~= "" then return undone(name .. ": " .. why) end
    end
    if step.upload then
      local why = put(io, app, step, contents[name]!, ids, if there ~= nil then there.marks.others else {} end)
      if why ~= "" then return undone(why) end
    end
    if step.address and (step.open or step.first) then
      local why = set_address(io, name, step.open)
      if why ~= "" then
        return undone(name .. " is in place, but " .. why .. "; run it again")
      end
    end
    if step.open then say("https://" .. name .. "." .. subdomain .. ".workers.dev") end
  end
  return done()
end

--- Returns this program's own database, which is always the last entry.
local function own(): Sqlite.Handle
  local databases = Store.databases()
  return Array.at(databases, #databases)
end

--- Returns the embedded Worker script `name` from this binary (`cosmic` or a binary built by `cosmic build`).
local function script(name: string): string?, string
  local rows = own():rows("SELECT data FROM payload WHERE program = 'cosmic' AND path = ?1", { { text = "worker/" .. name } })
  local row = rows and rows[1]
  if row == nil then
    return nil, "this program carries no Worker: `cosmic build` puts one in for each `program = \"cmd/NAME\"` that the source writes out"
  end
  return row:bytes(1), ""
end

function deploy.carried(from: Sqlite.Handle, name: string): string?, string
  local rows, why = from:rows("SELECT data FROM payload WHERE program = 'worker' AND path = ?1", { { text = name } })
  if rows == nil then return nil, tostring(why) end
  local row = rows[1]
  if row == nil then
    return nil, "this program does not carry cmd/" .. name .. ": write it out in the source as `program = \"cmd/" .. name .. "\"`"
  end
  local module, broken = Compress.decode("zstd", row:bytes(1), { max_bytes = MOST_BYTES })
  if module == nil then return nil, "cmd/" .. name .. ": " .. tostring(broken) end
  return module, ""
end

function deploy.in_cosmic(): boolean
  local mains = own():rows("SELECT value FROM meta WHERE key = 'main'")
  local main = mains and mains[1]
  return main ~= nil and main:text(1) == "cmd.cosmic.main"
end

--- Returns the wasm bytes for `name` at `path`. A binary built by `cosmic build` reads them from its own database; a
--- program run from source builds them with the running `cosmic` binary, whose errors go to standard error.
local function build(path: string, name: string): string?, string
  -- Only `cosmic` can relaunch itself to build; any other binary uses its carried wasm.
  if not deploy.in_cosmic() then return deploy.carried(own(), name) end
  local dir, unmade = Fs.mkdtemp("cosmic-deploy-")
  if dir == nil then return nil, tostring(unmade) end
  local function made(): string?, string
    local words: {string} = { "build", "--arch", "wasi-wasm32", "-o", dir, path }
    local argv, env, fds = Proc.relaunch_command(words, nil, nil, false)
    if argv == nil then return nil, tostring(env) end
    local ran, why = Child.run(argv, { env = env, fds = fds, timeout_ns = Child.FOREVER, stdout = "null" })
    if ran == nil then return nil, tostring(why) end
    if not ran.ok then return nil, path .. " does not build" end
    local bytes, unread = Fs.read(dir .. "/" .. name)
    if bytes == nil then return nil, tostring(unread) end
    return bytes, ""
  end
  local bytes, why = made()
  local _, _ = Fs.remove_tree(dir)
  if bytes == nil then return nil, why end
  return bytes, ""
end

--- Returns the production I/O implementation for a run with `env`.
function deploy.world(env: {string:string}): deploy.Io
  local function send(request: remote.Request): Http.Reply?, string
    local headers: mut {string:string} = { Authorization = "Bearer " .. (request.token or env["CLOUDFLARE_API_TOKEN"] or "") }
    local content_type = request.content_type
    if content_type ~= nil then headers["Content-Type"] = content_type end
    local reply, why = Http.request(request.method, API .. (env["CLOUDFLARE_ACCOUNT_ID"] or "") .. request.path,
      { follow = false, timeout_ns = TIMEOUT_NS, headers = headers, body = request.body })
    if reply == nil then return nil, tostring(why) end
    return reply, ""
  end
  local function out(line: string): string
    local wrote, why = Fs.stdout:write(line .. "\n")
    return if wrote == nil then tostring(why) else "" end
  end
  return { env = env, out = out, err = Flags.std_io().err, send = send, build = build, script = script }
end

return deploy
