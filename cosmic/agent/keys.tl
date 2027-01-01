--- @public
--- The person's keys ([`cosmic.service.factotum`]), as `cosmic agent` uses them if its environment sets none. `cosmic agent
--- key` adds and deletes them. They are in `keys.db` beside the agent's MCP config, in a directory that is not granted to the
--- agent's tools ([`cosmic.agent.policy`]), and only the person can read the file.
---
--- A run loads the keys of the model providers as it starts, and uses each as if its environment variable were set
--- ([`Keys.VARIABLES`]). It sends a key only to its provider's API. The keys are not placed in the environment, so child
--- programs do not inherit them. With `--sandbox off`, tools run with the user's permissions and can read the file.
--- Environment variables take precedence over the kept keys.
---
--- A program of `cosmic machine` has the keys as files ([`Keys.FILES`]), and gets no secret: it sends `key:HOST`, and the
--- machine puts the key in.
---
---     local path = assert(Factotum.path(Env.get))
---     assert(Keys.add(path, "api.openai.com", "sk-..."))
---     for name, key in pairs(assert(Keys.unset(path, Env.get))) do print(name, #key) end

local Auth = require("cosmic.agent.auth")
local Factotum = require("cosmic.service.factotum")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local Url = require("cosmic.url")

local record Keys
  --- Environment variable name for each provider's key.
  VARIABLES: {string: string}
  --- The host that each provider's key is for. That of GitHub has its sign-in.
  HOSTS: {string: string}
  --- Providers, in default selection order.
  PROVIDERS: {string}
  --- Name of the GitHub sign-in ([`cosmic.agent.github_sign_in`]); not a model provider.
  GITHUB: string
  --- Where a program of `cosmic machine` has the keys as files.
  FILES: string
end

Keys.PROVIDERS = { "anthropic", "openai", "gemini", "openrouter" }
Keys.VARIABLES = { anthropic = "ANTHROPIC_API_KEY", openai = "OPENAI_API_KEY", gemini = "GEMINI_API_KEY",
  openrouter = "OPENROUTER_API_KEY", github = "GITHUB_TOKEN" }
Keys.HOSTS = { anthropic = "api.anthropic.com", openai = "api.openai.com", gemini = "generativelanguage.googleapis.com",
  openrouter = "openrouter.ai", github = "github.com" }
Keys.GITHUB = "github"
Keys.FILES = "/mnt/factotum"

--- Returns whether this program has the keys as files.
local function has_files(): boolean
  return Fs.stat(Keys.FILES .. "/ctl") ~= nil
end

--- Returns whether the requests to `provider` go to the host that its key is for, over https.
local function goes_home(provider: string, env: function(string): string?): boolean
  local root = env(provider:upper() .. "_BASE_URL") or ""
  if root == "" then return true end
  local url, _ = Url.parse(root)
  return url ~= nil and url.scheme == "https" and (url.port or 443) == 443 and url.host:lower() == Keys.HOSTS[provider]
end

--- Returns where [`Keys.add`] keeps a key: [`Keys.FILES`], or the database `path`.
function Keys.place(path: string): string
  return if has_files() then Keys.FILES else path end
end

--- Calls `work` with the keys in the database `path`, and closes them. Returns nil and a Failure if the database cannot be
--- opened, or if `work` does.
local function with(path: string, work: function(Factotum.Keys): (true) | (nil, Failure)): (true) | (nil, Failure)
  local trouble: Failure? = nil
  Poll.within(function()
    local keys, why = Factotum.open(path)
    if keys == nil then
      trouble = why
      return
    end
    local done, undone = work(keys)
    if done == nil then trouble = undone end
    local closed, unclosed = keys:close()
    if closed == nil then trouble = trouble or unclosed end
  end)
  local why = trouble
  if why ~= nil then return nil, Failure.within(why, path) end
  return true
end

--- Returns the hosts that have a key, each with the `proto` of the key. They come from [`Keys.FILES`] in a program that has
--- them, and else from the database `path`, which need not exist. Returns nil and a Failure if neither can be read.
function Keys.listed(path: string): ({string: string}) | (nil, Failure)
  local out: mut {string: string} = {}
  if has_files() then
    local text, unread = Fs.read(Keys.FILES .. "/ctl")
    if text == nil then return nil, unread end
    for line in String.lines(text) do
      local key, _ = Json.decode_object(line:match("^key (.*)$") or "")
      local host, proto = Json.string_of(key and key["host"]), Json.string_of(key and key["proto"])
      if host ~= nil and proto ~= nil then out[host] = proto end
    end
    return out
  end
  local status, why = Fs.status(path)
  if status == nil then return nil, why end
  if not status.exists then return out end
  local done, undone = with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    local found, unfound = keys:hosts()
    if found == nil then return nil, unfound end
    for _, one in ipairs(found) do
      out[one.host] = one.proto
    end
    return true
  end)
  if done == nil then return nil, undone end
  return out
end

--- Returns a reason if `key` is not valid for `provider`, or nil. Each provider's keys have a distinct prefix, so a
--- key pasted for the wrong provider is refused instead of sent to it.
function Keys.fault(provider: string, key: string): string?
  if provider == "gemini" then
    if key:sub(1, 4) ~= "AIza" and key:sub(1, 3) ~= "AQ." then
      return "a key of gemini begins with AIza or AQ."
    end
    return if #key < 16 or #key > 1000 or key:find("[^%w_.%-]") ~= nil then "it is not a whole key" else nil end
  end
  local begins = if provider == "anthropic" then "sk-ant-" elseif provider == "openrouter" then "sk-or-" else "sk-" end
  local others = provider == "openai" and (key:sub(1, 7) == "sk-ant-" or key:sub(1, 6) == "sk-or-")
  if key:sub(1, #begins) ~= begins or others then
    return "a key of " .. provider .. " begins with " .. begins
  end
  if #key < 16 or #key > 1000 or key:find("[^%w_%-]") ~= nil then return "it is not a whole key" end
  return nil
end

--- Adds `key` for `host`, by [`Keys.FILES`] in a program that has them, and else in the database `path`. Returns nil and a
--- Failure if the host has a key, or if the key cannot be kept.
function Keys.add(path: string, host: string, key: string): (true) | (nil, Failure)
  if has_files() then
    local line, why = Json.encode({ proto = "header", host = host, ["!key"] = key })
    if line == nil then return nil, why end
    return Fs.write(Keys.FILES .. "/ctl", "key " .. line .. "\n")
  end
  return with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    return keys:add(host, key)
  end)
end

--- Deletes what the database `path` has for `host`, if anything. Returns nil and a Failure if the database cannot be changed,
--- or if the key is in the database of another computer, which only [`Keys.FILES`] reaches.
function Keys.delete(path: string, host: string): (true) | (nil, Failure)
  local status, why = Fs.status(path)
  if status == nil then return nil, why end
  if status.exists then
    local gone, kept = with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
      local was, unchanged = keys:delete(host)
      if was == nil then return nil, unchanged end
      return true
    end)
    if gone == nil then return nil, kept end
  end
  if not has_files() then return true end
  local left, unread = Keys.listed(path)
  if left == nil then return nil, unread end
  local name, unnamed = Factotum.name_of(host)
  if name == nil then return nil, unnamed end
  if left[name] ~= nil then
    return nil, Failure.new("a program of this machine cannot delete the key for " .. host .. ": run this command outside of the machine")
  end
  return true
end

--- Returns the GitHub sign-in that the database `path` has ([`GithubSignIn.ask`]), or "" if there is none.
function Keys.sign_in(path: string): (string) | (nil, Failure)
  local status, why = Fs.status(path)
  if status == nil then return nil, why end
  if not status.exists then return "" end
  local held = ""
  local done, undone = with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    local state, unread = keys:sign_in(Keys.HOSTS["github"]!)
    if state == nil then return nil, unread end
    if state ~= false then held = state end
    return true
  end)
  if done == nil then return nil, undone end
  return held
end

--- Puts what `change` returns in place of the GitHub sign-in in the database `path`. `change` receives the one that is there,
--- or "". No other process changes the keys meanwhile.
function Keys.change_sign_in(path: string, change: function(kept: string): (string) | (nil, Failure)): (true) | (nil, Failure)
  return with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    return keys:change_sign_in(Keys.HOSTS["github"]!, function(kept: string | false): (string) | (nil, Failure)
      return change(if kept == false then "" else kept end)
    end)
  end)
end

--- Returns environment variables for the kept keys whose provider has no credential in `env`. In a program that has
--- [`Keys.FILES`], the value of a model provider's variable is `key:HOST`. There is none if the provider's `BASE_URL` variable
--- names another host, where the machine does not put the key in. For GitHub, the value is the sign-in in the database `path`, which [`GithubSignIn.fresh`] turns into a token.
function Keys.unset(path: string, env: function(string): string?): ({string: string}) | (nil, Failure)
  local listed, why = Keys.listed(path)
  if listed == nil then return nil, why end
  local out: mut {string: string} = {}
  local names: mut {string} = {}
  for _, provider in ipairs(Keys.PROVIDERS) do
    local signed = if provider == "anthropic" then Auth.from(env, "") ~= nil else (env(Keys.VARIABLES[provider]!) or "") ~= "" end
    if not signed and listed[Keys.HOSTS[provider]!] == "header" then
      names[#names + 1] = provider
    end
  end
  if has_files() then
    for _, provider in ipairs(names) do
      if goes_home(provider, env) then
        out[Keys.VARIABLES[provider]!] = "key:" .. Keys.HOSTS[provider]!
      end
    end
  elseif #names > 0 then
    local done, undone = with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
      for _, provider in ipairs(names) do
        local key, unread = keys:find(Keys.HOSTS[provider]!)
        if key == nil then return nil, unread end
        if key ~= false then out[Keys.VARIABLES[provider]!] = key end
      end
      return true
    end)
    if done == nil then return nil, undone end
  end
  if (env("GITHUB_TOKEN") or "") == "" and (env("GITHUB_APP_CLIENT_ID") or "") == "" then
    local sign_in, unread = Keys.sign_in(path)
    if sign_in == nil then return nil, unread end
    if sign_in ~= "" then out["GITHUB_TOKEN"] = sign_in end
  end
  return out
end

return Keys
