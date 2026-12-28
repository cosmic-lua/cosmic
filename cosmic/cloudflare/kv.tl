--- A Cloudflare Workers KV namespace: a key-value store replicated near readers.
---
---     local cache = assert(Kv.named("CACHE"))
---     assert(cache:put("greeting", "hello", { ttl_seconds = 3600 }))
---     print(cache:get("greeting")!) -- hello
---
--- Set `kv = { CACHE = "notes-cache" }` in the project's `cmd/deploy` ([`cosmic.cloudflare`]) to bind the namespace
--- to a Worker. Outside Cloudflare, set `CACHE` to
--- `https://api.cloudflare.com/client/v4/accounts/<account>/storage/kv/namespaces/<namespace id>` and
--- CLOUDFLARE_API_TOKEN to a token that can edit Workers KV.
---
--- KV is for data that is read often and written rarely. Writes can take a minute or more to become visible
--- everywhere, the last write wins, and each key allows one write per second. Use [`cosmic.cloudflare.d1`] if you
--- need more.
--- @public

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Store = require("cosmic.cloudflare.store")
local Url = require("cosmic.url")

--- Options for storing a value.
local record PutOptions
  --- Time to live in seconds (at least 60). If nil, the value stays until deleted.
  ttl_seconds?: integer
end

--- Returns the API path for `key`, or nil and a Failure if `key` is invalid.
local function value_of(key: string): (string) | (nil, Failure)
  if key == "" or key == "." or key == ".." or #key > 512 then
    return nil, Failure.new("kv: a key has 1 to 512 bytes, and is not . or ..")
  end
  return "/values/" .. Url.escape(key)
end

--- A namespace: see [`Kv.named`].
local class Namespace
  --- Internal: connection options for the namespace.
  at: Store.Options

  --- Returns the value for `key`, or false if `key` is not set.
  function get(self, key: string): (string | false) | (nil, Failure)
    local path, bad = value_of(key)
    if path == nil then return nil, bad end
    local reply, why = Store.ask("kv", self.at, { method = "GET", path = path, label = "a value" }, 404)
    if reply == nil then return nil, why end
    if reply.status == 404 then
      -- A missing namespace also returns 404.
      if reply.body:find("key not found", 1, true) ~= nil then return false end
      return nil, Failure.new("kv: there is no such namespace: " .. reply.body:sub(1, 200))
    end
    return reply.body
  end

  --- Stores `value` (any bytes, up to 25 MiB) under `key`.
  function put(self, key: string, value: string, options?: PutOptions): (true) | (nil, Failure)
    local path, bad = value_of(key)
    if path == nil then return nil, bad end
    local ttl = options and options.ttl_seconds
    if ttl ~= nil and ttl < 60 then
      return nil, Failure.new("kv: ttl_seconds is " .. tostring(ttl) .. ": Cloudflare takes 60 or more")
    end
    local reply, why = Store.ask("kv", self.at, { method = "PUT", label = "a value", body = value, content_type = "application/octet-stream",
      path = path .. (if ttl ~= nil then "?expiration_ttl=" .. tostring(ttl) else "" end) })
    if reply == nil then return nil, why end
    return true
  end

  --- Deletes `key`. Succeeds even if `key` does not exist.
  function delete(self, key: string): (true) | (nil, Failure)
    local path, bad = value_of(key)
    if path == nil then return nil, bad end
    local reply, why = Store.ask("kv", self.at, { method = "DELETE", path = path, label = "a value" })
    if reply == nil then return nil, why end
    return true
  end

  --- Returns all keys starting with `prefix` (or every key when `prefix` is nil), in byte order.
  function keys(self, prefix?: string): ({string}) | (nil, Failure)
    local out: mut {string} = {}
    local cursor = ""
    repeat
      local reply, why = Store.ask("kv", self.at, { method = "GET", label = "the keys",
        path = "/keys?" .. Url.encode_query({ { name = "prefix", value = prefix or "" }, { name = "cursor", value = cursor } }) })
      if reply == nil then return nil, why end
      local said, unread = Json.decode_object(reply.body)
      if said == nil then return nil, Failure.new("kv: the answer: " .. tostring(unread)) end
      local listed = Json.array_of(said["result"])
      if listed == nil then return nil, Failure.new("kv: the answer has no keys") end
      for _, one in ipairs(listed) do
        local entry = Json.object_of(one)
        local name = Json.string_of(entry and entry["name"])
        if name ~= nil then out[#out + 1] = name end
      end
      local info = Json.object_of(said["result_info"])
      cursor = Json.string_of(info and info["cursor"]) or ""
    until cursor == ""
    return out
  end
end

local record Kv
  --- Connection options for a namespace. See [`Kv.named`].
  type Options = Store.Options
  type PutOptions = PutOptions
  type Namespace = Namespace
end

--- Returns the namespace configured by environment variable `name`, using the same lookup rules as [`D1.named`].
function Kv.named(name: string, env?: {string:string}): (Kv.Namespace) | (nil, Failure)
  local at, why = Store.named("kv", name, env)
  if at == nil then return nil, why end
  return Kv.open(at)
end

--- Opens the namespace at `at` without making any network requests.
function Kv.open(at: Kv.Options): Kv.Namespace
  local space: Namespace = { at = at }
  return space
end

return Kv
