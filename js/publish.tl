--- Puts the modules that [`js/generate.tl`] made in DIR at https://run.cosmic.as/VERSION/: `cosmic js/publish.tl VERSION DIR`, with CLOUDFLARE_ACCOUNT_ID and
--- CLOUDFLARE_API_TOKEN in the environment. The workflow "js" runs it.
---
--- Browsers keep a file there for a year and never ask again, so one that is up is never changed: the same bytes are left as they are, and
--- others refuse the whole version before anything goes up. `latest`, the name of the newest version, is written last, once all of it is up and its address
--- answers as a page needs it.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")

local record Publish
  record World
    --- Asks Cloudflare about the object `key`, with the body and headers to put there, or neither to read it.
    ask: function(key: string, body?: string, headers?: {string:string}): Http.Reply
    --- Reads `key` at its address, as a page of another site.
    see: function(key: string): Http.Reply
  end
end

--- The bucket, whose address is run.cosmic.as.
local BUCKET <const> = "cosmic-js"
local ADDRESS <const> = "https://run.cosmic.as/"
local FOREVER <const> = "public, max-age=31536000, immutable"
local TYPES <const>: {string:string} = {
  bin = "application/octet-stream", json = "application/json", js = "text/javascript; charset=utf-8", mjs = "text/javascript; charset=utf-8", ts = "text/plain; charset=utf-8", wasm = "application/wasm",
}
local MOST_BYTES <const> = 1 << 28

--- The reply to a request that may be sent again, after a failure that passes too.
local function sent(method: string, url: string, headers: {string:string}, body?: string): Http.Reply
  local tries = 1
  while true do
    local reply, why = Http.request(method, url, { follow = false, headers = headers, body = body, max_bytes = MOST_BYTES, timeout_ns = Clock.minutes(2),
      retry = { attempts = 4, statuses = { 429, 500, 502, 503, 504 } } })
    if reply ~= nil then return reply end
    assert(tries < 4, tostring(why))
    Clock.sleep(Clock.seconds(tries))!
    tries = tries + 1
  end
end

--- Cloudflare, with the token of the environment.
local function cloudflare(): Publish.World
  local account, token = assert(Env.get("CLOUDFLARE_ACCOUNT_ID"), "CLOUDFLARE_ACCOUNT_ID is not set"), assert(Env.get("CLOUDFLARE_API_TOKEN"), "CLOUDFLARE_API_TOKEN is not set")
  local at = ("https://api.cloudflare.com/client/v4/accounts/%s/r2/buckets/%s/objects/"):format(account, BUCKET)
  return {
    ask = function(key: string, body?: string, headers?: {string:string}): Http.Reply
      local all: mut {string:string} = { Authorization = "Bearer " .. token }
      for name, value in pairs(headers or {}) do
        all[name] = value
      end
      return sent(if body == nil then "GET" else "PUT" end, at .. key, all, body)
    end,
    see = function(key: string): Http.Reply
      return sent("GET", ADDRESS .. key, { Origin = "https://example.com" })
    end,
  }
end

local function put(at: Publish.World, key: string, body: string, kind: string, keep: string)
  local reply = at.ask(key, body, { ["Content-Type"] = kind, ["Cache-Control"] = keep })
  assert(reply.status == 200, ("%s did not go up: HTTP %d: %s"):format(key, reply.status, reply.body))
end

--- Publishes, in `world` or at Cloudflare.
local function main(args: {string}, world?: Publish.World): integer
  local version, dir = args[1], args[2]
  assert(version ~= nil and dir ~= nil and version:find("^%d%d%d%d%d%d%d%d%-%x+$") ~= nil, "usage: cosmic js/publish.tl VERSION DIR, with a version as 20261226-b9f563291")
  local at = world or cloudflare()
  local files: mut {string:string} = {}
  local absent: mut {string} = {}
  for _, name in ipairs(assert(Fs.walk(dir))) do
    local body, key = assert(Fs.read(dir .. "/" .. name)), version .. "/" .. name
    assert(TYPES[name:match("%w+$") or ""] ~= nil, name .. " is no file of a module")
    files[name] = body
    local up = at.ask(key)
    if up.status == 404 then
      absent[#absent + 1] = name
    else
      assert(up.status == 200, ("%s cannot be read: HTTP %d: %s"):format(key, up.status, up.body:sub(1, 1000)))
      assert(up.body == body, key .. " is up with other bytes, and what is up is never changed: publish another version")
    end
  end
  assert(files["core.js"] ~= nil and files["cosmic.wasm"] ~= nil and files["cosmic/program/index.json"] ~= nil, dir .. " has no modules: bin/cosmic js/generate.tl makes them")
  for _, name in ipairs(absent) do
    put(at, version .. "/" .. name, files[name]!, TYPES[name:match("%w+$")!]!, FOREVER)
  end
  for _, name in ipairs({ "core.js", "cosmic.wasm", "cosmic/host.mjs", "cosmic/core.wasm", "cosmic/program/index.json", "cosmic/program/0.wasm" }) do
    local seen, kind = at.see(version .. "/" .. name), TYPES[name:match("%w+$")!]!
    local with = seen.headers
    assert(seen.status == 200 and seen.body == files[name] and with["content-type"] == kind and with["cache-control"] == FOREVER and
        with["access-control-allow-origin"] == "*", ("%s%s/%s is not as a page needs it: HTTP %d, %s, %s, for %s"):format(ADDRESS, version, name, seen.status,
          tostring(with["content-type"]), tostring(with["cache-control"]), tostring(with["access-control-allow-origin"])))
  end
  put(at, "latest", version .. "\n", "text/plain; charset=utf-8", "public, max-age=300")
  print(("%d files went up: %s%s/"):format(#absent, ADDRESS, version))
  return 0
end

return main
