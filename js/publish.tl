--- Puts the modules that [`js/generate.tl`] made in DIR at https://run.cosmic.as/VERSION/: `cosmic js/publish.tl VERSION DIR`, with CLOUDFLARE_ACCOUNT_ID and
--- CLOUDFLARE_API_TOKEN in the environment. The workflow "js" runs it.
---
--- Browsers keep a file there for a year and never ask again, so one that is up is never changed: the same bytes are left as they are, and
--- others refuse the whole version before anything goes up. `latest`, the name of the newest version, is written last, once all of it is up.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")

local record Publish
  --- A request about the object `key`, with the body and headers to put there, or neither to read it.
  type Ask = function(key: string, body?: string, headers?: {string:string}): Http.Reply
end

--- The bucket, whose address is run.cosmic.as.
local BUCKET <const> = "cosmic-js"
local FOREVER <const> = "public, max-age=31536000, immutable"
local TYPES <const>: {string:string} = {
  js = "text/javascript; charset=utf-8", mjs = "text/javascript; charset=utf-8", ts = "text/plain; charset=utf-8", wasm = "application/wasm",
}
local MOST_BYTES <const> = 1 << 28

--- Asks Cloudflare, with the token of the environment.
local function cloudflare(): Publish.Ask
  local account, token = assert(Env.get("CLOUDFLARE_ACCOUNT_ID"), "CLOUDFLARE_ACCOUNT_ID is not set"), assert(Env.get("CLOUDFLARE_API_TOKEN"), "CLOUDFLARE_API_TOKEN is not set")
  local at = ("https://api.cloudflare.com/client/v4/accounts/%s/r2/buckets/%s/objects/"):format(account, BUCKET)
  return function(key: string, body?: string, headers?: {string:string}): Http.Reply
    local all: mut {string:string} = { Authorization = "Bearer " .. token }
    for name, value in pairs(headers or {}) do
      all[name] = value
    end
    return assert(Http.request(if body == nil then "GET" else "PUT" end, at .. key, { follow = false, headers = all, body = body, retry = { attempts = 4 }, max_bytes = MOST_BYTES,
      timeout_ns = Clock.minutes(2) }))
  end
end

local function put(ask: Publish.Ask, key: string, body: string, kind: string, keep: string)
  local reply = ask(key, body, { ["Content-Type"] = kind, ["Cache-Control"] = keep })
  assert(reply.status == 200, ("%s did not go up: HTTP %d: %s"):format(key, reply.status, reply.body))
end

--- Publishes, by `ask` or as the environment says.
local function main(args: {string}, ask?: Publish.Ask): integer
  local version, dir = args[1], args[2]
  assert(version ~= nil and dir ~= nil and version:find("^%d%d%d%d%d%d%d%d%-%x+$") ~= nil, "usage: cosmic js/publish.tl VERSION DIR, with a version as 20261226-b9f563291")
  local send = ask or cloudflare()
  local files: mut {string:string} = {}
  local absent: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(dir))) do
    local body, key = assert(Fs.read(dir .. "/" .. name)), version .. "/" .. name
    assert(TYPES[name:match("%w+$") or ""] ~= nil, name .. " is no file of a module")
    files[name] = body
    local up = send(key)
    if up.status == 404 then
      absent[#absent + 1] = name
    else
      assert(up.status == 200, ("%s cannot be read: HTTP %d: %s"):format(key, up.status, up.body:sub(1, 1000)))
      assert(up.body == body, key .. " is up with other bytes, and what is up is never changed: publish another version")
    end
  end
  assert(files["core.js"] ~= nil and files["cosmic.wasm"] ~= nil, dir .. " has no modules: bin/cosmic js/generate.tl makes them")
  for _, name in ipairs(absent) do
    put(send, version .. "/" .. name, files[name]!, TYPES[name:match("%w+$")!]!, FOREVER)
  end
  put(send, "latest", version .. "\n", "text/plain; charset=utf-8", "public, max-age=300")
  print(("%d files went up: https://run.cosmic.as/%s/"):format(#absent, version))
  return 0
end

return main
