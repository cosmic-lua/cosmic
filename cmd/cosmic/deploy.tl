--- `cosmic deploy`: builds a program for wasm and puts it at Cloudflare as a Worker. The help page ([`cmd.cosmic.help.deploy`])
--- says what the program finds there; core/wasm/worker.mjs is what runs it.
---
--- The upload is one request, and Cloudflare changes from the old Worker to the new in one step. A first one also makes the
--- class of durable object that keeps the program's files, which Cloudflare refuses to make twice. So what is there is asked
--- first, and that also shows whether the name is another Worker's.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Store = require("cosmic.store")
local bare = require("internal.build.bare")
local build = require("cmd.cosmic.build")
local paths = require("internal.build.paths")
local tree = require("internal.build.tree")
local verb_spec = require("cmd.cosmic.verb_spec")
local type Flags = require("cosmic.flags")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- A request to Cloudflare.
  record Request
    method: string
    --- Under the account, as `/workers/scripts/NAME`.
    path: string
    content_type?: string
    body?: string
  end
  --- What a build came to.
  record Built
    --- The program for wasm; nil where there is none.
    bytes?: string
    --- 0, or the exit code of what the build has complained of.
    code: integer
  end
  --- What a run reads and does: what a test stands in for.
  record Io is bare.Io
    env: {string:string}
    --- Sends a request to Cloudflare: the response, or nil and why none came.
    send: function(verb.Request): Http.Reply?, string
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
--- The binding and the class of durable object that worker.mjs has.
local BINDING <const>, CLASS <const> = "PROGRAM", "Program"
--- The variable that says to worker.mjs which copies of the program there are: `one`, or one `near` whoever asks.
local COPIES <const> = "COPIES"
--- The scripts that go up beside the program: each is a file of core/wasm.
local SCRIPTS <const>: {string} = { "worker.mjs", "worker_files.mjs", "worker_http.mjs", "worker_stores.mjs", "host.mjs" }
--- The name of a variable.
local VARIABLE <const> = "^[%a_][%w_]*$"
--- What Cloudflare calls a Worker, or a subdomain, that is not there.
local ABSENT <const> = 10007

local record Trouble
  code?: integer
  message?: string
end
local record Refusal
  errors?: {Trouble}
end
local REFUSAL <const> = Shape.record_of("Refusal")
local record Bound
  type: string
  name: string
  class_name?: string
  text?: string
  --- Of a D1 database, and of a KV namespace.
  database_id?: string
  namespace_id?: string
end
local record Settings
  bindings?: {Bound}
end
local record There
  result: Settings
end
local THERE <const> = Shape.record_of("There")
local record Address
  subdomain?: string
  enabled?: boolean
end
local record Addressed
  result: Address
end
local ADDRESSED <const> = Shape.record_of("Addressed")

--- A part of the upload: a module, or with no `module` the metadata.
local record Part
  name: string
  type: string
  body: string
  module: boolean
end

--- What Cloudflare said to a request.
local record Said
  --- The body, where it took the request.
  body?: string
  --- Why it did not.
  why: string
  --- Whether that is because there is no such thing.
  absent: boolean
end

--- Sends the request `asked` to Cloudflare.
local function ask(io: verb.Io, asked: verb.Request): Said
  local reply, why = io.send(asked)
  if reply == nil then return { why = why, absent = false } end
  if reply.status >= 200 and reply.status <= 299 then
    return { body = reply.body, why = "", absent = false }
  end
  local said: mut {string} = {}
  local absent = false
  local refusal = REFUSAL:decode_into(reply.body)
  for _, trouble in ipairs((refusal and refusal.errors) or {}) do
    if trouble.code == ABSENT then absent = true end
    said[#said + 1] = (trouble.message or "") .. " (" .. tostring(trouble.code) .. ")"
  end
  return { absent = absent, why = "Cloudflare refused " .. asked.method .. " " .. asked.path .. ": HTTP " .. tostring(reply.status) ..
      (if #said > 0 then ": " .. table.concat(said, "; ") else "" end) ..
      (if reply.status == 401 or reply.status == 403 then
        "; CLOUDFLARE_API_TOKEN must be a token that may edit Workers Scripts in the account CLOUDFLARE_ACCOUNT_ID" else "" end) }
end

--- `parts` as a body of multipart/form-data, and its Content-Type.
local function form(parts: {Part}): string, string
  local bodies: mut {string} = {}
  for i, part in ipairs(parts) do
    bodies[i] = part.body
  end
  -- No part holds the hash of them all.
  local boundary = "cosmic-" .. Hash.hex_sha256(table.concat(bodies))
  local out: mut {string} = {}
  for _, part in ipairs(parts) do
    out[#out + 1] = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. part.name .. '"' ..
      (if part.module then '; filename="' .. part.name .. '"' else "" end) .. "\r\nContent-Type: " .. part.type .. "\r\n\r\n"
    out[#out + 1] = part.body
    out[#out + 1] = "\r\n"
  end
  out[#out + 1] = "--" .. boundary .. "--\r\n"
  return table.concat(out), "multipart/form-data; boundary=" .. boundary
end

--- What the line asks for.
local record Asked
  --- The path of the program, as given, and its name.
  path: string
  program: string
  --- The Worker's name.
  name: string
  --- Whether a copy runs near whoever asks, and keeps no files.
  near: boolean
  --- The stores it is given.
  stores: {Bound}
  --- The names of the variables it gets from here.
  variables: {string}
end

--- What the line asks for, or nil and why it is refused.
local function asked_of(line: Flags.Parsed): Asked?, string
  local path = line.words[1]
  if path == nil or #line.words > 1 then return nil, "it takes one program, as cmd/hello" end
  local program = ("/" .. path):match("/cmd/([^/]+)/?$")
  if program == nil then
    return nil, "it takes the directory of a program, as cmd/hello, not " .. bare.shown(path)
  end
  local name = line.values["--name"] or program
  if #name > 63 or name:match("^[a-z0-9][a-z0-9-]*$") == nil or name:sub(-1) == "-" then
    return nil, (if line.values["--name"] ~= nil then "--name takes" else "--name must give" end) ..
      " at most 63 lower-case letters, digits and hyphens, with no hyphen at an end, not " .. bare.shown(name)
  end
  local variables = line.all["--env"] or {}
  local named: mut {string:boolean} = { [BINDING] = true, [COPIES] = true, HOME = true, PWD = true, CLOUDFLARE_STORES_KEY = true }
  -- Why `wanted`, which the option `option` gives, may not be a variable of the program, or "".
  local function astray(option: string, wanted: string): string
    if wanted:match(VARIABLE) == nil then
      return option .. " takes the name of a variable, not " .. bare.shown((wanted:gsub("=.*", "=...")))
    end
    if named[wanted] == true then
      return option .. " " .. wanted .. ": the Worker gives this name itself, or the line gives it twice"
    end
    named[wanted] = true
    return ""
  end
  for _, variable in ipairs(variables) do
    local why = astray("--env", variable)
    if why ~= "" then return nil, why end
  end
  local stores: mut {Bound} = {}
  for _, option in ipairs({ "--d1", "--kv" }) do
    for _, given in ipairs(line.all[option] or {}) do
      local variable, id = given:match("^([^=]*)=([%x-]+)$")
      if variable == nil or id == nil then
        return nil, option .. " takes NAME=<id>, as DB=0a1b..., not " .. bare.shown(given)
      end
      local why = astray(option, variable)
      if why ~= "" then return nil, why end
      stores[#stores + 1] = if option == "--d1" then { type = "d1", name = variable, database_id = id } else
        { type = "kv_namespace", name = variable, namespace_id = id } end
    end
  end
  return { path = path, program = program, name = name, near = line.set["--near"] == true, variables = variables, stores = stores }, ""
end

--- The values that `variables` have in `env`, as secrets of a Worker, or nil and which has none.
local function secrets_of(variables: {string}, env: {string:string}): {Bound}?, string
  local secrets: mut {Bound} = {}
  for i, variable in ipairs(variables) do
    local value = env[variable]
    if value == nil then return nil, "--env " .. variable .. ": the variable is not set here" end
    secrets[i] = { type = "secret_text", name = variable, text = value }
  end
  return secrets, ""
end

--- Whether the Worker `name` is there already, or nil and why it may not be written over.
local function standing(io: verb.Io, name: string): boolean?, string
  local said = ask(io, { method = "GET", path = "/workers/scripts/" .. name .. "/settings" })
  local body = said.body
  if body == nil then
    if said.absent then return false, "" end
    return nil, said.why
  end
  local there, unread = THERE:decode_into(body)
  if there == nil then
    return nil, "Cloudflare's answer about " .. name .. ": " .. tostring(unread)
  end
  for _, bound in ipairs(there.result.bindings or {}) do
    if bound.type == "durable_object_namespace" and bound.name == BINDING and bound.class_name == CLASS then
      return true, ""
    end
  end
  return nil, "the account has a Worker " .. name .. " that `cosmic deploy` did not make: give another name with --name"
end

--- What Cloudflare says of the address at `path`, or nil and why it does not say. It is empty where there is none.
local function addressed(io: verb.Io, path: string): Address?, string
  local said = ask(io, { method = "GET", path = path })
  local body = said.body
  if body == nil then
    if said.absent then return {}, "" end
    return nil, said.why
  end
  local read, unread = ADDRESSED:decode_into(body)
  if read == nil then return nil, "Cloudflare's answer about the address: " .. tostring(unread) end
  return read.result, ""
end

--- The upload of `program` with its scripts, or nil and why not.
local function upload(io: verb.Io, asked: Asked, secrets: {Bound}, program: string, first: boolean): verb.Request?, string
  local bindings: mut {Bound} = { { type = "durable_object_namespace", name = BINDING, class_name = CLASS },
    { type = "plain_text", name = COPIES, text = if asked.near then "near" else "one" end } }
  for _, bound in ipairs(secrets) do
    bindings[#bindings + 1] = bound
  end
  for _, bound in ipairs(asked.stores) do
    bindings[#bindings + 1] = bound
  end
  local metadata, unwritten = Json.encode_any({
    main_module = SCRIPTS[1], compatibility_date = COMPATIBLE, bindings = bindings, keep_bindings = { "secret_text", "plain_text", "d1", "kv_namespace" },
    -- What the program says, and not each request: its log would have the address of whoever asks.
    observability = { enabled = true, logs = { enabled = true, invocation_logs = false } },
    migrations = if first then { new_tag = "v1", new_sqlite_classes = { CLASS } } else nil end,
  })
  if metadata == nil then return nil, tostring(unwritten) end
  local parts: mut {Part} = { { name = "metadata", type = "application/json", body = metadata, module = false } }
  for _, name in ipairs(SCRIPTS) do
    local script, why = io.script(name)
    if script == nil then return nil, why end
    parts[#parts + 1] = { name = name, type = "application/javascript+module", body = script, module = true }
  end
  parts[#parts + 1] = { name = "program.wasm", type = "application/wasm", body = program, module = true }
  local body, content_type = form(parts)
  return { method = "PUT", path = "/workers/scripts/" .. asked.name, content_type = content_type, body = body }, ""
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
  local secrets, unset = secrets_of(asked.variables, io.env)
  if secrets == nil then return undone(unset) end
  for _, variable in ipairs({ "CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN" }) do
    if (io.env[variable] or "") == "" then return undone(variable .. " is not set") end
  end
  if io.env["CLOUDFLARE_ACCOUNT_ID"]!:match("^%x+$") == nil then
    return undone("CLOUDFLARE_ACCOUNT_ID is no account's id")
  end

  -- What stops a deploy is asked before the build, which takes longer.
  local there, taken = standing(io, asked.name)
  if there == nil then return undone(taken) end
  local account, homeless = addressed(io, "/workers/subdomain")
  if account == nil then return undone("the account's workers.dev subdomain: " .. homeless) end
  local subdomain = account.subdomain or ""
  if subdomain == "" then
    return undone("the account has no workers.dev subdomain: choose one under Workers at Cloudflare")
  end
  local made = io.build(read.argv, asked.path, asked.program)
  local program = made.bytes
  if program == nil then return made.code end
  local request, unmade = upload(io, asked, secrets, program, not there)
  if request == nil then return undone(unmade) end
  local put = ask(io, request)
  if put.body == nil then return undone(put.why) end

  local address = "/workers/scripts/" .. asked.name .. "/subdomain"
  if there then
    -- Whoever has closed the address since then keeps it closed.
    local open, unknown = addressed(io, address)
    if open == nil then
      return undone(asked.name .. " is in place, but not its address: " .. unknown)
    end
    if open.enabled ~= true then
      io.err("deploy: " .. asked.name .. " is in place, but nobody reaches it at workers.dev: turn that on in its settings at Cloudflare to open it")
      return bare.ok
    end
  else
    local opened = ask(io, { method = "POST", path = address, content_type = "application/json",
      body = '{"enabled":true,"previews_enabled":false}' })
    if opened.body == nil then
      return undone(asked.name .. " is in place, but has no address: " .. opened.why .. "; turn workers.dev on in its settings at Cloudflare")
    end
  end
  local wrote, lost = io.out("https://" .. asked.name .. "." .. subdomain .. ".workers.dev\n")
  return bare.written(complain, wrote, lost)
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

verb.spec = {
  name = "deploy",
  guide = "none: puts a program at Cloudflare, which doc/guides/web-deploy.md covers; the quickstart does not",
  tests = { "cmd.cosmic.deploy_test" },
  bare = true,
  parsed = function(read: verb_spec.Read): integer
    local env = Env.all()
    local function send(request: verb.Request): Http.Reply?, string
      local headers: mut {string:string} = { Authorization = "Bearer " .. (env["CLOUDFLARE_API_TOKEN"] or "") }
      local content_type = request.content_type
      if content_type ~= nil then headers["Content-Type"] = content_type end
      local reply, why = Http.request(request.method, API .. (env["CLOUDFLARE_ACCOUNT_ID"] or "") .. request.path,
        { follow = false, timeout_ns = TIMEOUT_NS, headers = headers, body = request.body })
      if reply == nil then return nil, tostring(why) end
      return reply, ""
    end
    return run(read, { out = bare.out, err = bare.err, env = env, send = send, build = built, script = script })
  end,
  exits = "`deploy` prints the program's address, or says that its owner has closed that, and exits 0 once it is in place, 2 when it refuses the command line, 4 where a file does not compile, and 5 where a variable is not set, Cloudflare refuses, or this cosmic has no core for wasm.",
  passthrough = "it needs an account at Cloudflare, so its own test holds it (cmd/cosmic/deploy_test.tl)",
}

return verb
