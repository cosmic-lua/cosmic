--- Locates a Cloudflare store and sends requests to it. Shared by [`cosmic.cloudflare.d1`] and
--- [`cosmic.cloudflare.kv`].
---
--- A program on Cloudflare finds the store's address in the variable its app names ([`cosmic.cloudflare`]).
--- core/wasm/worker_stores.mjs answers requests to that address in the same form as Cloudflare's own API, so the same
--- program runs on another machine when the variable holds the API's address.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")
local Url = require("cosmic.url")

local record Store
  --- A function that sends a request, such as [`Http.request`].
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)

  --- Options for reaching a store.
  record Options
    --- Its address, with no `/` at the end.
    url: string
    --- Authentication token for the store.
    token: string
    --- How long each request may take: 30 seconds when nil.
    timeout_ns?: integer
    --- Sends the requests in place of [`Http.request`], for a test.
    request?: Request
  end

  --- One request to a store.
  record Ask
    method: string
    --- Path under the store's address, including its query.
    path: string
    --- Operation name shown in errors, such as `query`.
    label: string
    body?: string
    content_type?: string
    headers?: {string:string}
  end
end

--- The host a Worker uses to reach its stores, and the variable holding its key.
local WORKER <const>, WORKER_KEY <const> = "stores.internal", "CLOUDFLARE_STORES_KEY"
--- Maximum reply size in bytes; a KV value is at most 25 MiB.
local REPLY_BYTES <const> = 32 << 20
--- Cloudflare's API, and the variable with a token for it.
local API <const>, API_TOKEN <const> = "api.cloudflare.com", "CLOUDFLARE_API_TOKEN"

--- Returns options for reaching the store whose address is in `name`, or nil and a failure. The token matches the
--- address's host and is not sent to any other host. `env` is the environment map (the process environment when nil).
--- `module` prefixes each failure.
function Store.named(module: string, name: string, env?: {string:string}): (Store.Options) | (nil, Failure)
  local from = env or Env.all()
  local url = from[name]
  if url == nil or url == "" then
    return nil, Failure.new(module .. ": " .. name .. " is not set: it holds the store's address, which cosmic.cloudflare gives a Worker " ..
        "that has " .. module .. " = { " .. name .. " = \"...\" }")
  end
  local parts, why = Url.parse(url)
  if parts == nil then return nil, Failure.new(module .. ": " .. name .. ": " .. tostring(why)) end
  local key = if parts.host == WORKER then WORKER_KEY elseif parts.host == API then API_TOKEN else nil end
  if key == nil or parts.scheme ~= "https" or parts.userinfo ~= nil or parts.port ~= nil then
    return nil, Failure.new(module .. ": " .. name .. " is not an https address at " .. API)
  end
  local token = from[key] or ""
  if token == "" then return nil, Failure.new(module .. ": " .. key .. " is not set") end
  return { url = (url:gsub("/+$", "")), token = token }
end

--- Sends `ask` to the store at `at` and returns the reply if the request succeeds or has status `also`. Otherwise,
--- returns nil and a Failure with Cloudflare's error messages.
function Store.ask(module: string, at: Store.Options, ask: Store.Ask, also?: integer): (Http.Reply) | (nil, Failure)
  local reply, why = JsonApi.send({ module = module, method = ask.method, url = at.url .. ask.path, label = ask.label,
    token = at.token, headers = ask.headers, body = ask.body, content_type = ask.content_type,
    timeout_ns = at.timeout_ns or Clock.seconds(30), max_bytes = REPLY_BYTES, request = at.request })
  if reply == nil then return nil, why end
  if reply.status == 200 or reply.status == also then return reply end
  local said: mut {string} = {}
  local body = Json.decode_object(reply.body)
  for _, one in ipairs(Json.array_of(body and body["errors"]) or {}) do
    local trouble = Json.object_of(one)
    local message = Json.string_of(trouble and trouble["message"])
    if message ~= nil then said[#said + 1] = message end
  end
  return nil, Failure.new(module .. ": " .. (if #said > 0 then table.concat(said, "; ") else
    ask.label .. ": HTTP " .. tostring(reply.status) end))
end

return Store
