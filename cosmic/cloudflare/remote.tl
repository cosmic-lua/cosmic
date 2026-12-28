--- Cloudflare API helpers for sending requests and reading live state.

local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local type Cloudflare = require("cosmic.cloudflare.definition")
local plan = require("cosmic.cloudflare.plan")

local record remote
  --- A request to Cloudflare.
  record Request
    method: string
    --- Path under the account, such as `/workers/scripts/NAME`.
    path: string
    content_type?: string
    body?: string
    --- Upload token for static files, or nil to use the account API token.
    token?: string
  end
  --- Sends a request. Returns the HTTP reply, or nil and an error message.
  type Send = function(remote.Request): Http.Reply?, string
  --- The result of a Cloudflare API request.
  record Said
    --- Response body on success.
    body?: string
    --- Error message on failure.
    why: string
    --- Whether the request failed because the resource does not exist.
    absent: boolean
  end
  --- A multipart upload part: a file when `file` is true, or a form field otherwise.
  record Part
    name: string
    type: string
    body: string
    file: boolean
  end
  --- Subdomain and enabled state of a Worker's workers.dev address.
  record Address
    subdomain?: string
    enabled?: boolean
    --- Whether each version also has its own address.
    previews_enabled?: boolean
  end

  --- The version annotation that holds its content hash.
  mut CONTENT: string
end

remote.CONTENT = "workers/tag"

--- Cloudflare error code for a missing Worker or subdomain.
local ABSENT <const> = 10007
--- Number of databases or namespaces per list page.
local PAGE <const> = 100

local record Trouble
  code?: integer
  message?: string
end
local record Refusal
  errors?: {Trouble}
end
local REFUSAL <const> = Shape.record_of("Refusal")
local record Script
  id: string
  tags?: {string}
  has_assets?: boolean
end
local record Scripts
  result: {Script}
end
local SCRIPTS <const> = Shape.record_of("Scripts")
local record Addressed
  result: remote.Address
end
local record Settings
  bindings?: {plan.Bound}
end
local record Set
  result: Settings
end
local SET <const> = Shape.record_of("Set")
local ADDRESSED <const> = Shape.record_of("Addressed")
--- A Worker version and its share of requests.
local record Part
  version_id: string
end
local record Deployment
  versions: {Part}
end
local record Deployments
  deployments: {Deployment}
end
--- The newest deployment is the first.
local record Deployed
  result: Deployments
end
local DEPLOYED <const> = Shape.record_of("Deployed")
local record Resources
  bindings?: {plan.Bound}
end
local record Version
  annotations?: {string:string}
  resources: Resources
end
local record Versioned
  result: Version
end
local VERSIONED <const> = Shape.record_of("Versioned")
local record Running
  content: string
  bindings: {plan.Bound}
  newest: {plan.Bound}
end
--- A database, which has `uuid` and `name`, or a namespace, which has `id` and `title`.
local record Store
  uuid?: string
  name?: string
  id?: string
  title?: string
end
local record Stores
  result: {Store}
end
local STORES <const> = Shape.record_of("Stores")
local record Made
  result: Store
end
local MADE <const> = Shape.record_of("Made")

--- Cloudflare API path for each store kind.
local AT <const>: {plan.Kind:string} = { d1 = "/d1/database", kv = "/storage/kv/namespaces" }

--- Sends the request `asked` to Cloudflare.
function remote.ask(send: remote.Send, asked: remote.Request): remote.Said
  local reply, why = send(asked)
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
  local right = if asked.path:find("^/d1/") ~= nil then "D1" elseif asked.path:find("^/storage/kv/") ~= nil then "Workers KV Storage" else
    "Workers Scripts" end
  return { absent = absent, why = "Cloudflare refused " .. asked.method .. " " .. asked.path .. ": HTTP " .. tostring(reply.status) ..
      (if #said > 0 then ": " .. table.concat(said, "; ") else "" end) ..
      (if reply.status == 401 or reply.status == 403 then
        "; CLOUDFLARE_API_TOKEN must have permission to edit " .. right .. " in the account CLOUDFLARE_ACCOUNT_ID" else "" end) }
end

--- Returns `parts` encoded as a multipart/form-data body and its Content-Type.
function remote.form(parts: {remote.Part}): string, string
  local bodies: mut {string} = {}
  for i, part in ipairs(parts) do
    bodies[i] = part.body
  end
  -- No part can contain the hash of all parts.
  local boundary = "cosmic-" .. Hash.hex_sha256(table.concat(bodies))
  local out: mut {string} = {}
  for _, part in ipairs(parts) do
    out[#out + 1] = "--" .. boundary .. '\r\nContent-Disposition: form-data; name="' .. part.name .. '"' ..
      (if part.file then '; filename="' .. part.name .. '"' else "" end) .. "\r\nContent-Type: " .. part.type .. "\r\n\r\n"
    out[#out + 1] = part.body
    out[#out + 1] = "\r\n"
  end
  out[#out + 1] = "--" .. boundary .. "--\r\n"
  return table.concat(out), "multipart/form-data; boundary=" .. boundary
end

--- Returns the address at `path`, or nil and an error message. The result is empty if no address exists.
function remote.address(send: remote.Send, path: string): remote.Address?, string
  local said = remote.ask(send, { method = "GET", path = path })
  local body = said.body
  if body == nil then
    if said.absent then return {}, "" end
    return nil, said.why
  end
  local read, unread = ADDRESSED:decode_into(body)
  if read == nil then return nil, "Cloudflare's answer about the address: " .. tostring(unread) end
  return read.result, ""
end

--- Returns the account's stores of `kind` as a map from id to name, or nil and an error message.
local function stores(send: remote.Send, kind: plan.Kind): {string:string}?, string
  local out: mut {string:string} = {}
  local page = 1
  while true do
    local said = remote.ask(send, { method = "GET", path = AT[kind]! .. "?per_page=" .. tostring(PAGE) .. "&page=" .. tostring(page) })
    local body = said.body
    if body == nil then return nil, said.why end
    local read, unread = STORES:decode_into(body)
    if read == nil then return nil, "Cloudflare's list of " .. kind .. ": " .. tostring(unread) end
    local before = #read.result
    for _, store in ipairs(read.result) do
      local id, name = store.uuid or store.id, store.name or store.title
      if id == nil or name == nil then
        return nil, "Cloudflare's list of " .. kind .. " has one with no name"
      end
      out[id] = name
    end
    if before < PAGE then return out, "" end
    page = page + 1
  end
end

--- Returns the running state of Worker `name`, or nil and an error message. It includes the deploy hash ("" if none)
--- and the running bindings. It also includes the newest version's bindings from settings, since a rollback may run
--- an older version.
local function running(send: remote.Send, name: string): Running?, string
  local path = "/workers/scripts/" .. name
  local asked = remote.ask(send, { method = "GET", path = path .. "/settings" })
  if asked.body == nil then return nil, asked.why end
  local set, unset = SET:decode_into(asked.body)
  if set == nil then
    return nil, "Cloudflare's answer about the settings of " .. name .. ": " .. tostring(unset)
  end
  local last = set.result.bindings or {}
  local said = remote.ask(send, { method = "GET", path = path .. "/deployments" })
  if said.body == nil then return nil, said.why end
  local read, unread = DEPLOYED:decode_into(said.body)
  if read == nil then
    return nil, "Cloudflare's answer about the deployments of " .. name .. ": " .. tostring(unread)
  end
  local newest = read.result.deployments[1]
  if newest == nil then return { content = "", bindings = last, newest = last }, "" end
  local hash = ""
  local bindings: mut {plan.Bound} = {}
  for _, part in ipairs(newest.versions) do
    local told = remote.ask(send, { method = "GET", path = path .. "/versions/" .. part.version_id })
    if told.body == nil then return nil, told.why end
    local version, unsaid = VERSIONED:decode_into(told.body)
    if version == nil then
      return nil, "Cloudflare's answer about the version of " .. name .. ": " .. tostring(unsaid)
    end
    for _, bound in ipairs(version.result.resources.bindings or {}) do
      bindings[#bindings + 1] = bound
    end
    -- When multiple versions share traffic, no single version represents what is deployed.
    hash = if #newest.versions == 1 then (version.result.annotations or {})[remote.CONTENT] or "" else "" end
  end
  return { content = hash, bindings = bindings, newest = last }, ""
end

--- Returns the account state for `app`: each Worker's bindings and the stores of each kind `app` or its Workers use.
--- Other store kinds are not requested, because the token may lack permission for them. With `kind`, returns all
--- Workers and the stores of `kind`.
function remote.actual(send: remote.Send, app: Cloudflare.App, kind?: plan.Kind): plan.Actual?, string
  local said = remote.ask(send, { method = "GET", path = "/workers/scripts" })
  local body = said.body
  if body == nil then return nil, said.why end
  local read, unread = SCRIPTS:decode_into(body)
  if read == nil then return nil, "Cloudflare's list of Workers: " .. tostring(unread) end
  local workers: mut {string: plan.There} = {}
  local needed, wanted: mut {plan.Kind:boolean}, mut {string:boolean} = {}, {}
  if kind ~= nil then needed[kind] = true end
  for _, worker in ipairs(app.workers) do
    wanted[worker.name] = true
    for _, one in ipairs(plan.KINDS) do
      if next(plan.stores_of(worker, one)) ~= nil then needed[one] = true end
    end
  end
  for _, script in ipairs(read.result) do
    local marks = plan.marks(script.tags or {})
    local bindings: {plan.Bound} = {}
    local last: {plan.Bound} = {}
    local hash, open, previews = "", false, false
    if kind ~= nil or wanted[script.id] == true or marks.app == app.name then
      local ran, unknown = running(send, script.id)
      if ran == nil then return nil, unknown end
      bindings, last, hash = ran.bindings, ran.newest, ran.content
    end
    if wanted[script.id] == true then
      local address, unheard = remote.address(send, "/workers/scripts/" .. script.id .. "/subdomain")
      if address == nil then return nil, unheard end
      open, previews = address.enabled == true, address.previews_enabled == true
    end
    for _, given in ipairs({ bindings, last }) do
      for _, bound in ipairs(given) do
        if bound.type == "d1" then
          needed["d1"] = true
        elseif bound.type == "kv_namespace" then
          needed["kv"] = true
        end
      end
    end
    workers[script.id] = { marks = marks, files = script.has_assets == true, bindings = bindings, newest = last, content = hash, open = open, previews = previews }
  end
  local held: mut {plan.Kind:{string:string}} = {}
  for _, one in ipairs(plan.KINDS) do
    held[one] = {}
    if needed[one] == true then
      local got, why = stores(send, one)
      if got == nil then return nil, why end
      held[one] = got
    end
  end
  return { workers = workers, stores = held }, ""
end

--- Creates a store and returns its id, or nil and an error message.
function remote.make(send: remote.Send, kind: plan.Kind, name: string): string?, string
  -- A store name has no characters that require JSON escaping ([`definition.check`]).
  local said = remote.ask(send, { method = "POST", path = AT[kind]!, content_type = "application/json",
    body = '{"' .. (if kind == "d1" then "name" else "title" end) .. '":"' .. name .. '"}' })
  local body = said.body
  if body == nil then return nil, said.why end
  local made, unread = MADE:decode_into(body)
  local id = made and (made.result.uuid or made.result.id)
  if id == nil then
    return nil, "Cloudflare's answer about " .. kind .. "/" .. name .. ": " .. (if unread ~= nil then tostring(unread) else "it has no id" end)
  end
  return id, ""
end

--- Deletes the store `id` and all its contents. Returns "" on success, or an error message.
function remote.delete_store(send: remote.Send, kind: plan.Kind, id: string): string
  local said = remote.ask(send, { method = "DELETE", path = AT[kind]! .. "/" .. id })
  return if said.body == nil then said.why else "" end
end

return remote
