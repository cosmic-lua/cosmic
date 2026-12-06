--- OpenRouter's OAuth PKCE flow: a program sends the person's browser to OpenRouter, the person approves, and
--- the program trades the code it gets back for an API key the person controls. Nothing is registered first,
--- and no secret is held: the program proves the code is its own with a verifier it made.
---
---     local verifier = assert(OpenrouterAuth.verifier())
---     -- send the browser to:
---     local url = OpenrouterAuth.url("http://localhost:8080/openrouter/callback", verifier)
---     -- the browser comes back to the callback with ?code=...
---     local key = assert(OpenrouterAuth.exchange(code, verifier, { timeout_ns = Clock.seconds(30) }))
---
--- No error names a key, a code or a verifier, but for what OpenRouter's own error message may quote.
--- `callback` should be an https:// URL or a loopback one: the code comes back to it.
--- @public

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
local Url = require("cosmic.url")

local record OpenrouterAuth
  --- What sends a request: [`Http.request`] is one.
  type Request = function(method: string, url: string, opts: Http.RequestOptions): (Http.Body) | (nil, Failure)

  --- What [`OpenrouterAuth.exchange`] takes.
  record Options
    --- How long the request may take.
    timeout_ns: integer
    --- OpenRouter's root: `https://openrouter.ai` when nil.
    root?: string
    --- Sends the request: [`Http.request`] when nil. A test hands its own.
    request?: Request
  end
end

local ROOT <const> = "https://openrouter.ai"

local function refuse(why: string): nil, Failure
  return nil, Failure.new("openrouter: " .. why)
end

--- A new verifier: 32 random bytes, base64url, as PKCE asks (43 characters).
function OpenrouterAuth.verifier(): (string) | (nil, Failure)
  local bytes, why = Rand.entropy(32)
  if bytes == nil then return nil, why end
  return Codec.base64url(bytes)
end

--- The S256 challenge of `verifier`: base64url of its SHA-256.
function OpenrouterAuth.challenge(verifier: string): string
  return Codec.base64url(Hash.sha256(verifier))
end

--- Where to send the browser: OpenRouter's page that asks the person, which comes back to `callback` with the code.
function OpenrouterAuth.url(callback: string, verifier: string, root?: string): string
  return ((root or ROOT):gsub("/+$", "")) .. "/auth?" .. Url.encode_query({
    { name = "callback_url", value = callback },
    { name = "code_challenge", value = OpenrouterAuth.challenge(verifier) },
    { name = "code_challenge_method", value = "S256" },
  })
end

--- The API key `code` stands for, where `verifier` is the one its challenge was made from.
function OpenrouterAuth.exchange(code: string, verifier: string, opts: OpenrouterAuth.Options): (string) | (nil, Failure)
  local send: OpenrouterAuth.Request = opts.request or Http.request
  local body, ebad = Json.encode({ code = code, code_verifier = verifier, code_challenge_method = "S256" })
  if body == nil then return nil, ebad end
  local response, trouble = send("POST", ((opts.root or ROOT):gsub("/+$", "")) .. "/api/v1/auth/keys", {
    timeout_ns = opts.timeout_ns, body = body, follow = false,
    headers = { ["Content-Type"] = "application/json", Accept = "application/json", ["User-Agent"] = "cosmic" } })
  if response == nil then return refuse("POST /api/v1/auth/keys: " .. tostring(trouble)) end
  local object = Json.decode_object(response.body)
  if response.status ~= 200 then
    local err = if object ~= nil then Json.object_of(object["error"]) else nil end
    local said = if err ~= nil then Json.string_of(err["message"]) else nil end
    if said == nil and object ~= nil then
      said = Json.string_of(object["error"]) or Json.string_of(object["message"])
    end
    return refuse("POST /api/v1/auth/keys: status " .. tostring(response.status) .. (if said ~= nil then ", " .. said else "" end))
  end
  local key = if object ~= nil then Json.string_of(object["key"]) else nil end
  if key == nil or key == "" then return refuse("the key reply has no key") end
  return key
end

return OpenrouterAuth
