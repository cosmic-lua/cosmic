--- A Workers KV namespace: values by key at Cloudflare, each kept near those who read it.
---
---     local cache = assert(Kv.named("CACHE"))
---     assert(cache:put("greeting", "hello", { ttl_seconds = 3600 }))
---     print(cache:get("greeting")!) -- hello
---
--- `kv = { CACHE = "notes-cache" }` in the project's `cloudflare.tl` ([`cosmic.cloudflare`]) gives a Worker the namespace. On another machine set `CACHE` to
--- `https://api.cloudflare.com/client/v4/accounts/<account>/storage/kv/namespaces/<namespace id>`, and CLOUDFLARE_API_TOKEN to
--- a token that may edit Workers KV.
---
--- It is for what is read often and written seldom. A change may take a minute or more to be seen elsewhere, the last of
--- two writers wins, and a key takes one write a second. What needs more goes to [`cosmic.cloudflare.d1`].
--- @public

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Store = require("cosmic.cloudflare.store")
local Url = require("cosmic.url")

--- How a value is kept.
local record PutOptions
  --- How long, in seconds, 60 at least: until it is deleted when nil.
  ttl_seconds?: integer
end

--- The path of `key`'s value, or nil and why it is no key.
local function value_of(key: string): (string) | (nil, Failure)
  if key == "" or key == "." or key == ".." or #key > 512 then
    return nil, Failure.new("kv: a key has 1 to 512 bytes, and is not . or ..")
  end
  return "/values/" .. Url.escape(key)
end

--- A namespace: see [`Kv.named`].
local class Namespace
  --- Internal: how it is reached.
  at: Store.Options

  --- The value of `key`, or false where it has none.
  function get(self, key: string): (string | false) | (nil, Failure)
    local path, bad = value_of(key)
    if path == nil then return nil, bad end
    local reply, why = Store.ask("kv", self.at, { method = "GET", path = path, label = "a value" }, 404)
    if reply == nil then return nil, why end
    if reply.status == 404 then
      -- A namespace that is not there is a 404 too.
      if reply.body:find("key not found", 1, true) ~= nil then return false end
      return nil, Failure.new("kv: there is no such namespace: " .. reply.body:sub(1, 200))
    end
    return reply.body
  end

  --- Gives `key` the value `value`, any bytes, 25 MiB at most.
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

  --- Takes `key` away; one that is not there is no failure.
  function delete(self, key: string): (true) | (nil, Failure)
    local path, bad = value_of(key)
    if path == nil then return nil, bad end
    local reply, why = Store.ask("kv", self.at, { method = "DELETE", path = path, label = "a value" })
    if reply == nil then return nil, why end
    return true
  end

  --- The keys that begin with `prefix` (every key when nil), in the order of their bytes.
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
  --- How a namespace is reached: see [`Kv.named`].
  type Options = Store.Options
  type PutOptions = PutOptions
  type Namespace = Namespace
end

--- The namespace of the variable `name`, as [`D1.named`] finds a database.
function Kv.named(name: string, env?: {string:string}): (Kv.Namespace) | (nil, Failure)
  local at, why = Store.named("kv", name, env)
  if at == nil then return nil, why end
  return Kv.open(at)
end

--- The namespace at `at`. Nothing is asked of it yet.
function Kv.open(at: Kv.Options): Kv.Namespace
  local space: Namespace = { at = at }
  return space
end

return Kv
