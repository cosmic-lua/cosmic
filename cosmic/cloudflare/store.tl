--- Where a store of Cloudflare's is, and how a request goes to it: what [`cosmic.cloudflare.d1`] and [`cosmic.cloudflare.kv`]
--- share.
---
--- A program that `cosmic deploy` put there finds the store's address in the variable that `cloudflare.tl`
--- names. core/wasm/worker_stores.mjs answers it, in the words of Cloudflare's own API, so the program is the same on
--- another machine, with the address of that API in the variable.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")
local Url = require("cosmic.url")

local record Store
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Reply) | (nil, Failure)

  --- How a store is reached.
  record Options
    --- Its address, with no `/` at the end.
    url: string
    --- What proves to it who asks.
    token: string
    --- How long each request may take: 30 seconds when nil.
    timeout_ns?: integer
    --- Sends the requests in place of [`Http.request`], for a test.
    request?: Request
  end

  --- One request to a store.
  record Ask
    method: string
    --- Under the store's address, with its query.
    path: string
    --- What an error names: `query`.
    label: string
    body?: string
    content_type?: string
    headers?: {string:string}
  end
end

--- The host by which a Worker reaches its stores, and the variable with what it proves itself by there.
local WORKER <const>, WORKER_KEY <const> = "stores.internal", "CLOUDFLARE_STORES_KEY"
--- The most bytes of a reply: a value of KV has 25 MiB at most.
local REPLY_BYTES <const> = 32 << 20
--- Cloudflare's API, and the variable with a token for it.
local API <const>, API_TOKEN <const> = "api.cloudflare.com", "CLOUDFLARE_API_TOKEN"

--- How to reach the store that the variable `name` gives the address of, or nil and why not. The token is that of the host, and
--- goes to no other. `env` is the environment: the process's when nil. `module` begins each failure.
function Store.named(module: string, name: string, env?: {string:string}): (Store.Options) | (nil, Failure)
  local from = env or Env.all()
  local url = from[name]
  if url == nil or url == "" then
    return nil, Failure.new(module .. ": " .. name .. " is not set: it holds the store's address, which `cosmic deploy` gives a Worker " ..
        "that has " .. module .. " = { " .. name .. " = \"...\" } in cloudflare.tl")
  end
  local parts, why = Url.parse(url)
  if parts == nil then return nil, Failure.new(module .. ": " .. name .. ": " .. tostring(why)) end
  local key = if parts.host == WORKER then WORKER_KEY elseif parts.host == API then API_TOKEN else nil end
  if key == nil or parts.scheme ~= "https" or parts.userinfo ~= nil or parts.port ~= nil then
    return nil, Failure.new(module .. ": " .. name .. " is no https address at " .. API)
  end
  local token = from[key] or ""
  if token == "" then return nil, Failure.new(module .. ": " .. key .. " is not set") end
  return { url = (url:gsub("/+$", "")), token = token }
end

--- What the store at `at` says to `ask`: its reply where it did what was asked, or the one of status `also`; else nil and a
--- Failure with the words of Cloudflare.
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
