--- Tailscale's admin API (`https://api.tailscale.com/api/v2`): what the admin console does, from a program. It reads,
--- checks and sets the tailnet policy file, and defines Tailscale Services and approves their hosts. It also lists,
--- tags and removes devices, and makes auth keys for new nodes ([`Tailnet.start`] takes one). [`Admin.call`] reaches
--- the rest of the API (DNS, users, settings) as JSON.
---
---     local client: Admin.Client = { token = token, timeout_ns = Clock.seconds(30) }
---     local policy = assert(Admin.policy(client))
---     local check = assert(Admin.validate_policy(client, edited))
---     if check.ok then assert(Admin.set_policy(client, edited, policy.etag)) end
---     assert(Admin.put_service(client, { name = "svc:wiki", ports = { "tcp:443" }, tags = { "tag:wiki" } }))
---
--- A token is one of two kinds:
---
--- - An API access token (`tskey-api-...`) from the admin console's Keys page. It acts as the person who made it and
---   reaches what that person can.
--- - An access token that an OAuth client (`tskey-client-...`) trades for at [`Admin.oauth_token`]. It lasts an hour
---   and holds only the client's scopes. Give an OAuth client to a program that runs unattended.
---
--- The policy file is HuJSON text, kept as written, comments and all. [`Admin.policy`] returns the file with its
--- ETag, and [`Admin.set_policy`] with that ETag replaces it only if no one changed it since. Setting the policy
--- changes who reaches what on the whole tailnet at once. Check a new policy with [`Admin.validate_policy`] first:
--- Tailscale runs its `tests` and refuses a file that fails them.
---
--- Only `api.tailscale.com` serves this API; headscale's differs. No failure includes a token. Tailscale's reply is
--- shown, and what was sent is not. Any token in a transport error is cut out.
--- @public

local clip <const> = require("internal.cosmic.clip").quoted
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")
local Oauth = require("cosmic.oauth")
local TsNode = require("cosmic.tailscale.node")
local Url = require("cosmic.url")

local record Admin
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)

  --- Who calls the API, on which tailnet, and how each request goes.
  record Client
    --- An access token: an API access token (`tskey-api-...`) or one
    --- [`Admin.oauth_token`] gave.
    token: string
    --- How long each request may take.
    timeout_ns: integer
    --- The tailnet: its ID from the admin console's Settings page, or
    --- `-` (the default), the token's own tailnet.
    tailnet?: string
    --- The API's root: `https://api.tailscale.com/api/v2` when nil.
    --- It is https, or http to a loopback address: a token sent in the
    --- clear is refused before any request.
    api?: string
    --- Whether to take a TLS key exchange with no hybrid ML-KEM, as
    --- [`Http.Options.classical`] says. False by default.
    classical?: boolean
    --- Sends a request: [`Http.request`] when nil. A test hands its own.
    request?: Request
  end

  --- What [`Admin.oauth_token`] takes besides the client's credentials.
  record TokenOptions
    --- How long the request may take.
    timeout_ns: integer
    --- The scopes to ask for, a subset of the client's: all of them
    --- when nil.
    scopes?: {string}
    --- The tags to ask for, a subset of the client's: all of them when
    --- nil.
    tags?: {string}
    --- As [`cosmic.tailnet.admin.Client.api`].
    api?: string
    --- As [`cosmic.tailnet.admin.Client.classical`].
    classical?: boolean
    --- As [`cosmic.tailnet.admin.Client.request`].
    request?: Request
  end

  --- An access token an OAuth client traded for.
  record Token
    --- The token, for [`cosmic.tailnet.admin.Client.token`].
    token: string
    --- Seconds it lasts from when it was made: 3600 as Tailscale makes
    --- them; nil where the reply does not say.
    expires_in_seconds?: integer
    --- The scopes it holds, where the reply lists them.
    scopes?: {string}
  end

  --- The policy file as Tailscale holds it.
  record Policy
    --- Its HuJSON text, comments and all.
    text: string
    --- Its version, for `if_match` in [`Admin.set_policy`]: `"e0b2816b418"`,
    --- quotes and all, as the `ETag` header has it. Nil where Tailscale
    --- sent none.
    etag?: string
  end

  --- One finding of [`Admin.validate_policy`]: what a test or a rule
  --- says of one source.
  record Finding
    --- Whom it is about: a user, a group, a tag or an address; empty
    --- where Tailscale names no one.
    user: string
    --- What fails.
    errors: {string}
    --- What does not fail but is likely a mistake: a group no one is
    --- in.
    warnings: {string}
  end

  --- What [`Admin.validate_policy`] found.
  record Validation
    --- True when the file parses and its tests pass: no finding has an
    --- error. Warnings alone leave it true.
    ok: boolean
    --- Tailscale's summary, `test(s) failed` or `warning(s) found`;
    --- empty when it found nothing.
    message: string
    --- Each finding, in Tailscale's order.
    findings: {Finding}
  end

  --- A device (a node) of the tailnet.
  record Device
    --- Its ID (`nodeId`), which every call on one device takes.
    id: string
    --- Its MagicDNS name: `wiki.example.ts.net`.
    name: string
    --- The host name the device reports: `localhost` on iOS, so
    --- [`cosmic.tailnet.admin.Device.name`] is the one to show.
    hostname: string
    --- Its tailnet addresses, IPv4 first.
    addresses: {string}
    --- Its tags, `tag:wiki`; empty for a person's device.
    tags: {string}
    --- Who registered it: its owner, for an untagged device.
    user: string
    --- Its operating system: `linux`, `macOS`, `iOS`.
    os: string
    --- Whether it may use the tailnet.
    authorized: boolean
    --- Whether it is connected to control now.
    connected: boolean
    --- When it was last connected, as Tailscale writes it
    --- (`2026-12-20T05:00:00Z`); nil while connected, or if never.
    last_seen?: string
    --- When its node key expires; nil where it never does.
    expires?: string
    --- Whether its key never expires.
    key_expiry_disabled: boolean
    --- Whether it is shared in from another tailnet.
    external: boolean
  end

  --- An auth key to make, which registers a new node: [`Tailnet.start`]'s
  --- `auth_key`, or `tailscale up --auth-key`.
  record NewAuthKey
    --- What it is for, shown in the admin console: up to 50 letters,
    --- digits, spaces and hyphens.
    description?: string
    --- Whether it registers more than one node (false).
    reusable?: boolean
    --- Whether its nodes leave the tailnet once offline (false).
    ephemeral?: boolean
    --- Whether its nodes need no approval where the tailnet asks for
    --- device approval (false).
    preauthorized?: boolean
    --- The tags its nodes get. A key made by an OAuth client must list tags.
    tags?: {string}
    --- Seconds until the key stops registering nodes: 90 days when nil.
    expiry_seconds?: integer
  end

  --- A key of the tailnet: an auth key, an API access token or an
  --- OAuth client.
  record Key
    --- Its ID, which [`Admin.delete_key`] takes.
    id: string
    --- `auth`, `api`, `client` or `federated`; empty where Tailscale
    --- does not say.
    kind: string
    --- The secret, in the reply to [`Admin.create_auth_key`] alone:
    --- Tailscale shows it once. Nil in a list.
    key?: string
    --- What it is for.
    description: string
    --- When it was made, as Tailscale writes it.
    created: string
    --- When it expires; nil where it does not.
    expires?: string
    --- The tags its nodes get, for an auth key; the tags it may give,
    --- for an OAuth client.
    tags: {string}
    --- Whether one auth key registers more than one node.
    reusable: boolean
    --- Whether its nodes are ephemeral.
    ephemeral: boolean
    --- Whether its nodes need no approval.
    preauthorized: boolean
  end

  --- A Tailscale Service: a name with its own tailnet addresses, which
  --- hosts serve (`tailscale serve --service=svc:wiki`) once approved.
  record Service
    --- Its name, `svc:` and a DNS label: `svc:wiki`
    --- ([`cosmic.tailscale.node.service_name_ok`]).
    name: string
    --- The ports it serves: `tcp:443`. TCP alone, as Tailscale has it.
    ports: {string}
    --- The tags it carries, which grants and `autoApprovers` name it by.
    tags?: {string}
    --- A label for people, up to 64 characters, shown in the admin console and to clients. It is kept only if passed
    --- again on each [`Admin.put_service`], which replaces the whole Service.
    display_name?: string
    --- A note for the admin console.
    comment?: string
    --- Its addresses, IPv4 then IPv6, which Tailscale picks; one IPv4
    --- in [`Admin.put_service`] asks for that one.
    addrs?: {string}
  end

  --- A device that advertises a Service.
  record ServiceHost
    --- The device's ID.
    id: string
    --- `not-approved`, `approved:auto` or `approved:manual`.
    approval: string
    --- Whether it serves the Service now: `ready` once it does; empty
    --- where Tailscale does not say.
    configured: string
  end
end

local API <const> = "https://api.tailscale.com/api/v2"

local refuse <const> = Failure.refuser("tailnet.admin")

--- Returns what Tailscale said of a refused request: its `message`, or the start of a non-JSON body.
local function said(response: Http.Reply): string
  local status = "status " .. tostring(response.status)
  local object = Json.decode_object(response.body)
  if object == nil then
    if response.body == "" then return status end
    return status .. ": " .. clip(response.body, 200)
  end
  local parts: mut {string} = { Json.string_of(object["message"]) or "no message" }
  -- A policy Tailscale refuses lists each failing test under `data`.
  for _, v in ipairs(Json.array_of(object["data"]) or {}) do
    local each = Json.object_of(v) or {}
    local user = Json.string_of(each["user"])
    for _, e in ipairs(Json.array_of(each["errors"]) or {}) do
      local text = Json.string_of(e)
      if text ~= nil then
        parts[#parts + 1] = (if user ~= nil then user .. ": " else "" end) .. text
      end
    end
  end
  return status .. ": " .. table.concat(parts, "; ")
end

--- Returns `api` with no trailing slash, or fails if `api` is not https (or http to a loopback address), so no token
--- goes in the clear.
local function root(api?: string): (string) | (nil, Failure)
  local text = api or API
  local parts = Url.parse(text)
  if parts == nil or not Url.secure(parts) then
    -- Named by scheme and host alone: userinfo may hold a password.
    local named = if parts ~= nil then Url.origin(parts.scheme, parts.host, parts.port) else "that does not parse" end
    return refuse("the API root " .. clip(named, 80) ..
        " is not https (or http to a loopback address), so no token was sent over it")
  end
  return (text:gsub("/+$", ""))
end

--- What a call sends and what it takes back.
local record Call
  --- The body, as text.
  body?: string
  --- Its Content-Type: JSON when nil.
  content_type?: string
  --- The reply type to accept: JSON when nil.
  accept?: string
  --- More headers.
  headers?: {string:string}
end

--- Sends `method` to `path` of `client`'s API and returns the reply, or fails when the status is not 200. `also` is
--- an extra status the caller handles itself.
local function exchange(client: Admin.Client, method: string, path: string, call: Call,
                        also?: integer): (Http.Reply) | (nil, Failure)
  local base, unsafe = root(client.api)
  if base == nil then return nil, unsafe end
  return JsonApi.send({
    module = "tailnet.admin", method = method, url = base .. path, label = path, token = client.token, accept = call.accept,
    headers = call.headers, body = call.body, content_type = call.content_type, timeout_ns = client.timeout_ns,
    request = client.request, classical = client.classical, want = { 200, also or 200 },
    refused = function(what: string, response: Http.Reply): Failure
      return Failure.new("tailnet.admin: " .. what .. ": " .. said(response))
    end,
  })
end

--- Returns `path` relative to `client`'s tailnet: `/tailnet/-/devices`.
local function on_tailnet(client: Admin.Client, path: string): string
  local tailnet = client.tailnet or "-"
  -- A tailnet that would leave its place in the path is a bug of the caller's.
  if tailnet ~= "-" and tailnet:find("^[%w][%w%-_.@]*$") == nil then
    error("tailnet.admin: not a tailnet: " .. clip(tailnet, 80), 3)
  end
  return "/tailnet/" .. tailnet .. path
end

--- Returns `id` if it can stand in a path (an ID Tailscale made, or a Service's name), or fails.
local function part(what: string, id: string): (string) | (nil, Failure)
  if id:find("^[%w][%w%-_.:]*$") == nil then
    return refuse("not a " .. what .. ": " .. clip(id, 80))
  end
  return id
end

--- Sends `method` to `path` of `client`'s API (`/tailnet/-/dns/nameservers`)
--- with `body` as JSON, and returns the reply's JSON: `{}` for an empty
--- one. A status other than 200 fails, with what Tailscale said.
--- `/tailnet/-/` names the token's own tailnet.
function Admin.call(client: Admin.Client, method: string, path: string, body?: Json.Value): (Json.Value) | (nil, Failure)
  if path:sub(1, 1) ~= "/" then error("tailnet.admin: a path starts with /: " .. path, 2) end
  local text: string? = nil
  if body ~= nil then
    local encoded, why = Json.encode(body)
    if encoded == nil then return nil, why end
    text = encoded
  end
  local response, trouble = exchange(client, method, path, { body = text })
  if response == nil then return nil, trouble end
  return JsonApi.value("tailnet.admin", method .. " " .. path, response, true)
end

local function object(client: Admin.Client, method: string, path: string, body?: Json.Value): ({string: Json.Value}) | (nil, Failure)
  local value, trouble = Admin.call(client, method, path, body)
  if value == nil then return nil, trouble end
  return JsonApi.object("tailnet.admin", method .. " " .. path, value)
end

--- Returns the strings in the JSON list `value`, or an empty list if `value` is not a list.
local function strings(value: Json.Value?): {string}
  local out: mut {string} = {}
  for _, v in ipairs(Json.array_of(value) or {}) do
    local s = Json.string_of(v)
    if s ~= nil then out[#out + 1] = s end
  end
  return out
end

--- Returns an access token for the OAuth client `id` with `secret` (`tskey-client-...`), using its client credentials
--- grant. The token lasts an hour; request another when it runs out.
function Admin.oauth_token(id: string, secret: string, opts: Admin.TokenOptions): (Admin.Token) | (nil, Failure)
  local form: mut {Url.Pair} = {
    { name = "grant_type", value = "client_credentials" },
    { name = "client_id", value = id },
    { name = "client_secret", value = secret },
  }
  if opts.scopes ~= nil then
    form[#form + 1] = { name = "scope", value = table.concat(opts.scopes, " ") }
  end
  if opts.tags ~= nil then
    form[#form + 1] = { name = "tags", value = table.concat(opts.tags, " ") }
  end
  local base, unsafe = root(opts.api)
  if base == nil then return nil, unsafe end
  local got, trouble = Oauth.post(base .. "/oauth/token", form,
    { timeout_ns = opts.timeout_ns, request = opts.request, classical = opts.classical })
  if got == nil then return refuse(JsonApi.scrub(tostring(trouble), secret)) end
  local tokens, refused = Oauth.tokens(got)
  if tokens == nil then return refuse(JsonApi.scrub(tostring(refused), secret)) end
  return { token = tokens.access_token, expires_in_seconds = tokens.expires_in_seconds, scopes = tokens.scopes }
end

--- Returns the policy file as HuJSON, with its ETag.
function Admin.policy(client: Admin.Client): (Admin.Policy) | (nil, Failure)
  local response, trouble = exchange(client, "GET", on_tailnet(client, "/acl"), { accept = "application/hujson" })
  if response == nil then return nil, trouble end
  return { text = response.body, etag = response.headers["etag"] }
end

--- Replaces the policy file with `text` (HuJSON or JSON), and returns
--- it as Tailscale now holds it. With `if_match`, a [`Policy.etag`], it
--- fails with status 412 where the file changed since that ETag was
--- read. Tailscale refuses a file that does not parse or whose `tests`
--- fail, and the failure says why, each failing test included. Every node's access changes at once.
function Admin.set_policy(client: Admin.Client, text: string, if_match?: string): (Admin.Policy) | (nil, Failure)
  local headers: {string:string} = if if_match ~= nil then { ["If-Match"] = if_match } else {} end
  local response, trouble = exchange(client, "POST", on_tailnet(client, "/acl"), {
    body = text, content_type = "application/hujson", accept = "application/hujson", headers = headers,
  })
  if response == nil then return nil, trouble end
  return { text = response.body, etag = response.headers["etag"] }
end

--- Checks `text` as a replacement policy file: Tailscale parses it and runs its `tests` without changing the current
--- policy. Fails only if the check cannot run; a file with errors returns a [`Validation`] that is not `ok`.
function Admin.validate_policy(client: Admin.Client, text: string): (Admin.Validation) | (nil, Failure)
  local path = on_tailnet(client, "/acl/validate")
  local response, trouble = exchange(client, "POST", path, { body = text, content_type = "application/hujson" }, 400)
  if response == nil then return nil, trouble end
  if response.body:find("^%s*$") ~= nil then return { ok = true, message = "", findings = {} } end
  local found = Json.decode_object(response.body)
  if found == nil or (response.status == 400 and Json.string_of(found["message"]) == nil) then
    return refuse("POST " .. path .. ": " .. said(response))
  end
  local findings: mut {Admin.Finding} = {}
  local ok = true
  for _, v in ipairs(Json.array_of(found["data"]) or {}) do
    local each = Json.object_of(v) or {}
    local finding: Admin.Finding = {
      user = Json.string_of(each["user"]) or "", errors = strings(each["errors"]), warnings = strings(each["warnings"]),
    }
    if #finding.errors > 0 then ok = false end
    findings[#findings + 1] = finding
  end
  local message = Json.string_of(found["message"]) or ""
  -- A file that does not parse has a message and no finding: only a
  -- message of warnings leaves it ok.
  if response.status ~= 200 or (message ~= "" and message:find("^warning") == nil) then
    ok = false
  end
  return { ok = ok, message = message, findings = findings }
end

--- Returns a time Tailscale sent, or nil for none. Tailscale writes Go's zero time, `0001-01-01T00:00:00Z`, for a key
--- that never expires.
local function time(value: Json.Value?): string?
  local text = Json.string_of(value)
  if text == nil or text == "" or text:find("^0001%-01%-01") ~= nil then return nil end
  return text
end

local function device_of(value: Json.Value): Admin.Device?
  local d = Json.object_of(value)
  if d == nil then return nil end
  local id = Json.string_of(d["nodeId"]) or Json.string_of(d["id"])
  if id == nil then return nil end
  return {
    id = id, name = Json.string_of(d["name"]) or "", hostname = Json.string_of(d["hostname"]) or "",
    addresses = strings(d["addresses"]), tags = strings(d["tags"]), user = Json.string_of(d["user"]) or "",
    os = Json.string_of(d["os"]) or "", authorized = Json.boolean_of(d["authorized"]) == true,
    connected = Json.boolean_of(d["connectedToControl"]) == true, last_seen = time(d["lastSeen"]),
    expires = time(d["expires"]), key_expiry_disabled = Json.boolean_of(d["keyExpiryDisabled"]) == true,
    external = Json.boolean_of(d["isExternal"]) == true,
  }
end

--- Returns the tailnet's devices, including those shared into it.
function Admin.devices(client: Admin.Client): ({Admin.Device}) | (nil, Failure)
  local path = on_tailnet(client, "/devices")
  local found, trouble = object(client, "GET", path)
  if found == nil then return nil, trouble end
  local out: mut {Admin.Device} = {}
  for _, v in ipairs(Json.array_of(found["devices"]) or {}) do
    local device = device_of(v)
    if device == nil then return refuse("GET " .. path .. ": a device has no nodeId") end
    out[#out + 1] = device
  end
  return out
end

--- Returns the device with ID `id`.
function Admin.device(client: Admin.Client, id: string): (Admin.Device) | (nil, Failure)
  local name, bad = part("device ID", id)
  if name == nil then return nil, bad end
  local path = "/device/" .. name
  local found, trouble = Admin.call(client, "GET", path)
  if found == nil then return nil, trouble end
  local device = device_of(found)
  if device == nil then return refuse("GET " .. path .. ": the device has no nodeId") end
  return device
end

--- Removes the device `id` from the tailnet: it must log in again to
--- come back.
function Admin.delete_device(client: Admin.Client, id: string): (true) | (nil, Failure)
  local name, bad = part("device ID", id)
  if name == nil then return nil, bad end
  local done, trouble = Admin.call(client, "DELETE", "/device/" .. name)
  if done == nil then return nil, trouble end
  return true
end

--- Sets the tags of device `id` to `tags` (`tag:wiki`), replacing its current tags. An empty list returns a tagged
--- device to its owner where Tailscale allows it.
function Admin.set_tags(client: Admin.Client, id: string, tags: {string}): (true) | (nil, Failure)
  local name, bad = part("device ID", id)
  if name == nil then return nil, bad end
  local done, trouble = Admin.call(client, "POST", "/device/" .. name .. "/tags", { tags = Json.array(tags) })
  if done == nil then return nil, trouble end
  return true
end

--- Authorizes device `id` to use the tailnet when the tailnet requires device approval. When `authorized` is false,
--- revokes that authorization.
function Admin.authorize(client: Admin.Client, id: string, authorized: boolean): (true) | (nil, Failure)
  local name, bad = part("device ID", id)
  if name == nil then return nil, bad end
  local done, trouble = Admin.call(client, "POST", "/device/" .. name .. "/authorized", { authorized = authorized })
  if done == nil then return nil, trouble end
  return true
end

local function key_of(value: Json.Value): Admin.Key?
  local k = Json.object_of(value)
  if k == nil then return nil end
  local id = Json.string_of(k["id"])
  if id == nil then return nil end
  local capabilities = Json.object_of(k["capabilities"]) or {}
  local devices = Json.object_of(capabilities["devices"]) or {}
  local create = Json.object_of(devices["create"]) or {}
  return {
    id = id, kind = Json.string_of(k["keyType"]) or "", key = Json.string_of(k["key"]),
    description = Json.string_of(k["description"]) or "", created = Json.string_of(k["created"]) or "",
    expires = time(k["expires"]), tags = strings(if create["tags"] ~= nil then create["tags"] else k["tags"] end),
    reusable = Json.boolean_of(create["reusable"]) == true, ephemeral = Json.boolean_of(create["ephemeral"]) == true,
    preauthorized = Json.boolean_of(create["preauthorized"]) == true,
  }
end

--- Returns the tailnet's keys that the token may see. With a person's token, returns that person's keys.
function Admin.keys(client: Admin.Client): ({Admin.Key}) | (nil, Failure)
  local path = on_tailnet(client, "/keys")
  local found, trouble = object(client, "GET", path)
  if found == nil then return nil, trouble end
  local out: mut {Admin.Key} = {}
  for _, v in ipairs(Json.array_of(found["keys"]) or {}) do
    local key = key_of(v)
    if key == nil then return refuse("GET " .. path .. ": a key has no id") end
    out[#out + 1] = key
  end
  return out
end

--- Makes an auth key as `new` says, and returns it with its secret in
--- `key`, which Tailscale shows only this once.
function Admin.create_auth_key(client: Admin.Client, new: Admin.NewAuthKey): (Admin.Key) | (nil, Failure)
  local create: mut {string: Json.Value} = {
    reusable = new.reusable == true, ephemeral = new.ephemeral == true, preauthorized = new.preauthorized == true,
  }
  if new.tags ~= nil then create["tags"] = Json.array(new.tags) end
  local body: mut {string: Json.Value} = { keyType = "auth", capabilities = { devices = { create = create } } }
  if new.description ~= nil then body["description"] = new.description end
  if new.expiry_seconds ~= nil then body["expirySeconds"] = new.expiry_seconds end
  local path = on_tailnet(client, "/keys")
  local found, trouble = Admin.call(client, "POST", path, body)
  if found == nil then return nil, trouble end
  local key = key_of(found)
  if key == nil or key.key == nil then
    return refuse("POST " .. path .. ": the reply has no id or key")
  end
  return key
end

--- Revokes the key `id`. Nodes an auth key registered stay.
function Admin.delete_key(client: Admin.Client, id: string): (true) | (nil, Failure)
  local name, bad = part("key ID", id)
  if name == nil then return nil, bad end
  local done, trouble = Admin.call(client, "DELETE", on_tailnet(client, "/keys/" .. name))
  if done == nil then return nil, trouble end
  return true
end

local function service_of(value: Json.Value): Admin.Service?
  local s = Json.object_of(value)
  if s == nil then return nil end
  local name = Json.string_of(s["name"])
  if name == nil then return nil end
  return {
    name = name, ports = strings(s["ports"]), tags = strings(s["tags"]), comment = Json.string_of(s["comment"]),
    display_name = Json.string_of(s["displayName"]), addrs = strings(s["addrs"]),
  }
end

local function service_name(name: string): (string) | (nil, Failure)
  if not TsNode.service_name_ok(name) then
    return refuse("not a Service name, svc: and a DNS label (svc:wiki): " .. clip(name, 80))
  end
  return name
end

--- Returns the tailnet's Services.
function Admin.services(client: Admin.Client): ({Admin.Service}) | (nil, Failure)
  local path = on_tailnet(client, "/services")
  local found, trouble = object(client, "GET", path)
  if found == nil then return nil, trouble end
  local out: mut {Admin.Service} = {}
  for _, v in ipairs(Json.array_of(found["vipServices"]) or {}) do
    local service = service_of(v)
    if service == nil then return refuse("GET " .. path .. ": a Service has no name") end
    out[#out + 1] = service
  end
  return out
end

--- Returns the Service `name`, such as `svc:wiki`.
function Admin.service(client: Admin.Client, name: string): (Admin.Service) | (nil, Failure)
  local checked, bad = service_name(name)
  if checked == nil then return nil, bad end
  local path = on_tailnet(client, "/services/" .. checked)
  local found, trouble = Admin.call(client, "GET", path)
  if found == nil then return nil, trouble end
  local service = service_of(found)
  if service == nil then return refuse("GET " .. path .. ": the Service has no name") end
  return service
end

--- Defines `service`, or replaces the existing Service with that name. Any field left nil is cleared. Returns the
--- Service as Tailscale holds it, with its addresses. A host serves it once approved by `autoApprovers` in the policy
--- file or by [`Admin.approve_service`].
function Admin.put_service(client: Admin.Client, service: Admin.Service): (Admin.Service) | (nil, Failure)
  local checked, bad = service_name(service.name)
  if checked == nil then return nil, bad end
  local body: mut {string: Json.Value} = { name = checked, ports = Json.array(service.ports) }
  if service.tags ~= nil then body["tags"] = Json.array(service.tags) end
  if service.comment ~= nil then body["comment"] = service.comment end
  if service.display_name ~= nil then body["displayName"] = service.display_name end
  if service.addrs ~= nil then body["addrs"] = Json.array(service.addrs) end
  local path = on_tailnet(client, "/services/" .. checked)
  local found, trouble = Admin.call(client, "PUT", path, body)
  if found == nil then return nil, trouble end
  local stored = service_of(found)
  if stored == nil then return refuse("PUT " .. path .. ": the reply has no name") end
  return stored
end

--- Deletes the Service `name`. Its hosts stop serving it.
function Admin.delete_service(client: Admin.Client, name: string): (true) | (nil, Failure)
  local checked, bad = service_name(name)
  if checked == nil then return nil, bad end
  local done, trouble = Admin.call(client, "DELETE", on_tailnet(client, "/services/" .. checked))
  if done == nil then return nil, trouble end
  return true
end

--- Returns the devices that advertise the Service `name`, and whether each is approved to serve it.
function Admin.service_hosts(client: Admin.Client, name: string): ({Admin.ServiceHost}) | (nil, Failure)
  local checked, bad = service_name(name)
  if checked == nil then return nil, bad end
  local path = on_tailnet(client, "/services/" .. checked .. "/devices")
  local found, trouble = object(client, "GET", path)
  if found == nil then return nil, trouble end
  local out: mut {Admin.ServiceHost} = {}
  for _, v in ipairs(Json.array_of(found["hosts"]) or {}) do
    local host = Json.object_of(v) or {}
    local id = Json.string_of(host["nodeId"])
    if id == nil then return refuse("GET " .. path .. ": a host has no nodeId") end
    out[#out + 1] = {
      id = id, approval = Json.string_of(host["approvalLevel"]) or "", configured = Json.string_of(host["configured"]) or "",
    }
  end
  return out
end

--- Approves device `id` to serve the Service `name`, or revokes approval when `approved` is false.
function Admin.approve_service(client: Admin.Client, name: string, id: string, approved: boolean): (true) | (nil, Failure)
  local checked, bad = service_name(name)
  if checked == nil then return nil, bad end
  local device, dbad = part("device ID", id)
  if device == nil then return nil, dbad end
  local path = on_tailnet(client, "/services/" .. checked .. "/device/" .. device .. "/approved")
  local done, trouble = Admin.call(client, "POST", path, { approved = approved })
  if done == nil then return nil, trouble end
  return true
end

return Admin
