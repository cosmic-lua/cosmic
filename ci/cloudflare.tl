--- What the `deploy` of desktop.yml does (`driver.tl cloudflare-deploy`): it puts what a wrangler.json names, a folder of files and no
--- code, or one module of code (its `main`), at its `workers.dev` address.
---
--- Code goes up in one request, and keeps the secrets that it has there. `migrations` in the wrangler.json are
--- not sent, as Cloudflare refuses one that it has already: a person makes a new one with `wrangler deploy`.
---
--- Of a site, Cloudflare takes a list of the files with their hashes, and says which it lacks, in buckets. Each bucket goes up in one
--- request with the token of that upload, the last of which answers with the token that the site itself is then made with. So the
--- site changes in one step, once every file is there. The files `_headers` and `_redirects` are rules, and go with the site.
---
--- It reads CONFIG, CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN from its environment.
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Mime = require("cosmic.mime")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")

local record Cloudflare
  record Request
    method: string
    --- Under the account, as `/workers/scripts/NAME`.
    path: string
    token: string
    content_type: string
    body: string
  end
  record Context
    --- Sends a request to Cloudflare: the response, or nil and why none came.
    send: function(Cloudflare.Request): Http.Reply?, string
    token: string
    --- The path of the wrangler.json.
    config: string
  end
end

local API <const> = "https://api.cloudflare.com/client/v4/accounts/"
local TIMEOUT_NS <const> = Clock.seconds(300)
--- The most bytes a file may have there.
local FILE_MOST <const> = 25 * 1024 * 1024

local record Assets
  directory: string
  html_handling: string
  not_found_handling: string
end
--- A class of durable objects, or with `simple` a limit of requests, by the name that the code has for it.
local record Bound
  --- What Cloudflare calls such a thing. The wrangler.json says that by where it stands.
  type?: string
  name: string
  class_name?: string
  namespace_id?: string
  simple?: {string: integer}
end
local record Objects
  bindings: {Bound}
end
local record Config
  name: string
  compatibility_date: string
  assets?: Assets
  --- The module, beside the wrangler.json.
  main?: string
  durable_objects?: Objects
  ratelimits?: {Bound}
end
local CONFIG <const> = Shape.record_of("Config")

--- What is read of Cloudflare's answers.
local record Upload
  jwt?: string
  buckets?: {{string}}
end
local record Answer
  result: Upload
end
local ANSWER <const> = Shape.record_of("Answer")

local record Listed
  hash: string
  size: integer
end

local record Part
  name: string
  content_type: string
  body: string
  --- Whether it goes as a file, named as the part is.
  file: boolean
end

--- `parts` as a body of multipart/form-data, and its Content-Type.
local function form(parts: {Part}): string, string
  local out: mut {string} = {}
  for _, part in ipairs(parts) do
    out[#out + 1] = part.body
  end
  -- No part holds the hash of them all.
  local boundary = "cosmic-" .. Hash.hex_sha256(table.concat(out))
  out = {}
  for _, part in ipairs(parts) do
    out[#out + 1] = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. part.name .. '"' ..
      (if part.file then '; filename="' .. part.name .. '"' else "" end) ..
      "\r\nContent-Type: " .. part.content_type .. "\r\n\r\n" .. part.body .. "\r\n"
  end
  out[#out + 1] = "--" .. boundary .. "--\r\n"
  return table.concat(out), "multipart/form-data; boundary=" .. boundary
end

--- Sends a request, and raises unless Cloudflare takes it: its body.
local function ask(c: Cloudflare.Context, method: string, path: string, token: string, content_type: string, body: string): string
  local reply, why = c.send({ method = method, path = path, token = token, content_type = content_type, body = body })
  if reply == nil then error(method .. " " .. path .. ": " .. why, 0) end
  if reply.status < 200 or reply.status > 299 then
    error(method .. " " .. path .. ": HTTP " .. tostring(reply.status) .. ": " .. reply.body:sub(1, 2000), 0)
  end
  return reply.body
end

local function json(value: any): string
  return assert(Json.encode_any(value))
end

--- The rules in the file `path`, or nil where there is none.
local function rules(path: string): string?
  if not assert(Fs.status(path)).exists then return nil end
  return assert(Fs.read(path))
end

--- Has the Worker `config` be what `parts` say.
local function put(c: Cloudflare.Context, config: Config, parts: {Part})
  local script = "/workers/scripts/" .. config.name
  local body, content_type = form(parts)
  ask(c, "PUT", script, c.token, content_type, body)
  ask(c, "POST", script .. "/subdomain", c.token, "application/json", json({ enabled = true, previews_enabled = false }))
end

--- Puts the module `main` there.
local function deploy_code(c: Cloudflare.Context, config: Config, main: string): string
  local code = assert(Fs.read(Fs.dirname(c.config) .. "/" .. main))
  local bindings: mut {Bound} = {}
  local objects = config.durable_objects
  for _, one in ipairs((objects and objects.bindings) or {}) do
    bindings[#bindings + 1] = { type = "durable_object_namespace", name = one.name, class_name = assert(one.class_name, one.name .. " names no class") }
  end
  for _, one in ipairs(config.ratelimits or {}) do
    bindings[#bindings + 1] = { type = "ratelimit", name = one.name, namespace_id = assert(one.namespace_id, one.name .. " has no id"), simple = one.simple }
  end
  put(c, config, {
    { name = "metadata", content_type = "application/json", file = false, body = json({ main_module = main,
      compatibility_date = config.compatibility_date, bindings = bindings, keep_bindings = { "secret_text" } }) },
    { name = main, content_type = "application/javascript+module", file = true, body = code },
  })
  return config.name .. ": " .. tostring(#code) .. " bytes of code"
end

--- Puts the files of `assets` there.
local function deploy_site(c: Cloudflare.Context, config: Config, assets: Assets): string
  local root = Fs.dirname(c.config) .. "/" .. assets.directory
  local manifest: mut {string: Listed} = {}
  local at: mut {string:string} = {}
  local count = 0
  for _, name in ipairs((assert(Fs.walk(root)))) do
    if name ~= "_headers" and name ~= "_redirects" then
      local body = assert(Fs.read(root .. "/" .. name))
      assert(#body <= FILE_MOST, name .. " has " .. tostring(#body) .. " bytes, and a file there has at most " .. tostring(FILE_MOST))
      -- The name's extension too, as a file is kept with its Content-Type.
      local hash = Hash.hex_sha256(Mime.of(name) .. "\n" .. body):sub(1, 32)
      manifest["/" .. name] = { hash = hash, size = #body }
      at[hash] = name
      count = count + 1
    end
  end
  assert(manifest["/index.html"] ~= nil, root .. " has no index.html")

  local script = "/workers/scripts/" .. config.name
  local opened = assert(ANSWER:decode_into(ask(c, "POST", script .. "/assets-upload-session", c.token, "application/json",
    json({ manifest = manifest })))).result
  local session = assert(opened.jwt, "Cloudflare gave no token for the upload")
  local buckets = opened.buckets or {}
  -- With nothing to send, that token is already the one that says so.
  local complete: string? = if #buckets == 0 then session else nil end
  local sent = 0
  for _, bucket in ipairs(buckets) do
    local parts: mut {Part} = {}
    for i, hash in ipairs(bucket) do
      local name = assert(at[hash], "Cloudflare asks for a file that is not of the site: " .. hash)
      parts[i] = { name = hash, content_type = Mime.of(name), body = Codec.base64(assert(Fs.read(root .. "/" .. name))), file = true }
    end
    local body, content_type = form(parts)
    local got = assert(ANSWER:decode_into(ask(c, "POST", "/workers/assets/upload?base64=true", session, content_type, body))).result
    complete = got.jwt or complete
    sent = sent + #bucket
  end
  local done = assert(complete, "Cloudflare did not say that every file is there")

  put(c, config, { { name = "metadata", content_type = "application/json", file = false, body = json({
    compatibility_date = config.compatibility_date,
    assets = { jwt = done, config = { html_handling = assets.html_handling, not_found_handling = assets.not_found_handling,
      _headers = rules(root .. "/" .. "_headers"), _redirects = rules(root .. "/" .. "_redirects") } },
  }) } })
  return config.name .. ": " .. tostring(count) .. " files, " .. tostring(sent) .. " of them sent"
end

--- Puts it there, and says what went up, for the log.
function Cloudflare.deploy(c: Cloudflare.Context): string
  local config = assert(CONFIG:decode_into(assert(Fs.read(c.config))))
  assert(config.name:match("^[a-z0-9][a-z0-9-]*$") ~= nil, "not the name of a Worker: " .. config.name)
  local main = config.main
  if main ~= nil then return deploy_code(c, config, main) end
  return deploy_site(c, config, (assert(config.assets, c.config .. " names neither files nor code")))
end

--- The context the job's environment `env` gives.
function Cloudflare.context(env: {string:string}): Cloudflare.Context
  local account = StepEnv.required(env, "CLOUDFLARE_ACCOUNT_ID")
  assert(account:match("^%x+$") ~= nil and #account == 32, "CLOUDFLARE_ACCOUNT_ID is no account's id")
  local function send(request: Cloudflare.Request): Http.Reply?, string
    local reply, why = Http.request(request.method, API .. account .. request.path, { follow = false, timeout_ns = TIMEOUT_NS,
      headers = { Authorization = "Bearer " .. request.token, ["Content-Type"] = request.content_type }, body = request.body })
    if reply == nil then return nil, tostring(why) end
    return reply, ""
  end
  return { send = send, token = StepEnv.required(env, "CLOUDFLARE_API_TOKEN"), config = StepEnv.required(env, "CONFIG") }
end

--- `driver.tl cloudflare-deploy`.
function Cloudflare.command(argv: {string}, context?: Cloudflare.Context): integer
  return StepEnv.run_command("cloudflare-deploy", argv, function(): string
    return Cloudflare.deploy(context or Cloudflare.context(Env.all()))
  end)
end

return Cloudflare
