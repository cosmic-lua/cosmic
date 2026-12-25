--- @public
--- Signs in to OpenRouter for an API key, with nothing to register and no key to copy: the person opens a page, signs in,
--- and pastes the code it shows, which this trades for a key of their account. It is OpenRouter's OAuth with PKCE and no
--- callback, so it works over ssh and in a container too: no program has to listen where the browser is. The code serves
--- once, for 10 minutes, and only the program that holds the verifier can trade it.
---
---     local pkce = assert(Oauth.pkce())
---     print("Open " .. OpenRouterSignIn.url(pkce.challenge, "my program"))
---     local code = assert(io.read())
---     local key = assert(OpenRouterSignIn.key(code, pkce.verifier, { timeout_ns = Clock.seconds(30) }))
---
--- No failure names a code, a verifier or a key.

local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local type Oauth = require("cosmic.oauth")
local String = require("cosmic.string")
local Url = require("cosmic.url")

local record OpenRouterSignIn
  --- What [`OpenRouterSignIn.key`] takes.
  record Options
    --- How long the request may take.
    timeout_ns: integer
    --- Sends the request: [`Http.request`] when nil.
    request?: Oauth.Request
  end
end

local PATH <const> = "/api/v1/auth/keys"

local refuse <const> = Failure.refuser("openrouter")

--- The page that asks the person to sign in, and shows the code: `challenge` is a [`Oauth.Pkce`]'s, and `label` the name
--- that the key gets in their account.
function OpenRouterSignIn.url(challenge: string, label: string): string
  return "https://openrouter.ai/auth?" .. Url.encode_query({
    { name = "code_challenge", value = challenge },
    { name = "code_challenge_method", value = "S256" },
    { name = "key_label", value = label },
  })
end

--- The API key that the person's `pasted` stands for: a code is traded for one, where `verifier` is the one that the
--- page's challenge was made from, and a key (it begins with `sk-`) is itself. What can be neither, such as a line of an
--- .env file, is refused and sent nowhere.
function OpenRouterSignIn.key(pasted: string, verifier: string, opts: OpenRouterSignIn.Options): (string) | (nil, Failure)
  local code = String.trim(pasted)
  if code:sub(1, 3) == "sk-" then return code end
  if code == "" or code:find("[%s%c\"']") ~= nil or code:find("=[^=]") ~= nil or code:find("%f[%w]sk%-") ~= nil then
    return refuse("this is neither a code nor a key alone")
  end
  local send: Oauth.Request = opts.request or Http.request
  local body, bad = Json.encode({ code = code, code_verifier = verifier, code_challenge_method = "S256" })
  if body == nil then return nil, bad end
  local got, why = send("POST", "https://openrouter.ai" .. PATH, { timeout_ns = opts.timeout_ns, body = body, follow = false,
    max_bytes = 64 * 1024, headers = { ["Content-Type"] = "application/json", Accept = "application/json" } })
  if got == nil then return nil, Failure.within(why, "openrouter: POST " .. PATH) end
  local object = Json.decode_object(got.body)
  if got.status ~= 200 then
    local fault = if object ~= nil then Json.object_of(object["error"]) else nil end
    local said = if fault ~= nil then Json.string_of(fault["message"]) else nil end
    -- What repeats the code or the verifier is left out.
    if said ~= nil and (said:find(code, 1, true) ~= nil or said:find(verifier, 1, true) ~= nil) then
      said = nil
    end
    return refuse("POST " .. PATH .. ": status " .. tostring(got.status) .. (if said ~= nil then ": " .. said:sub(1, 200) else "" end))
  end
  local key = if object ~= nil then Json.string_of(object["key"]) else nil end
  if key == nil or key == "" then return refuse("the reply holds no key") end
  return key
end

return OpenRouterSignIn
