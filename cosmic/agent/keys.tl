--- @public
--- The person's keys ([`cosmic.factotum.srv`]), as `cosmic agent` uses them if its environment sets none. `cosmic keys`
--- adds and deletes them. They are in `keys.db` beside the agent's MCP config, in a directory that is not granted to the
--- agent's tools ([`cosmic.agent.policy`]), and only the person can read the file.
---
--- A run loads the keys of the model providers as it starts, and uses each as if its environment variable were set
--- ([`Keys.VARIABLES`]). It sends a key only to its provider's API. The keys are not placed in the environment, so child
--- programs do not inherit them. With `--sandbox off`, tools run with the user's permissions and can read the file.
--- Environment variables take precedence over the kept keys.
---
--- A program of `cosmic machine` has the keys as the service `factotum`, which the functions here mount at [`Keys.FILES`], and gets no secret: it sends `key:HOST`, and the
--- machine puts the key in.
---
---     local path = assert(Factotum.path(Env.get))
---     assert(Keys.add(path, "api.openai.com", "sk-..."))
---     for name, key in pairs(assert(Keys.unset(path, Env.get))) do print(name, #key) end

local Auth = require("cosmic.agent.auth")
local Directory = require("cosmic.directory")
local Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Url = require("cosmic.url")

local record Keys
  --- Environment variable name for each provider's key.
  VARIABLES: {string: string}
  --- The host that each provider's key is for. That of GitHub has its sign-in.
  HOSTS: {string: string}
  --- Providers, in default selection order.
  PROVIDERS: {string}
  --- Name of the GitHub sign-in ([`Factotum.GITHUB`]); not a model provider.
  GITHUB: string
  --- Name of the token for a Claude subscription, which Claude Code uses ([`Keys.claude`]); not a model provider.
  CLAUDE: string
  --- Where the functions here mount the service `factotum` of a `cosmic machine`: `/mnt/factotum`. They use what is there already.
  FILES: string
end

Keys.PROVIDERS = { "anthropic", "openai", "gemini", "openrouter" }
Keys.VARIABLES = { anthropic = "ANTHROPIC_API_KEY", openai = "OPENAI_API_KEY", gemini = "GEMINI_API_KEY",
  openrouter = "OPENROUTER_API_KEY", github = "GITHUB_TOKEN", claude = Factotum.CLAUDE_VARIABLE }
Keys.HOSTS = { anthropic = "api.anthropic.com", openai = "api.openai.com", gemini = "generativelanguage.googleapis.com",
  openrouter = "openrouter.ai", github = "github.com", claude = Factotum.CLAUDE }
Keys.GITHUB = "github"
Keys.CLAUDE = "claude"
Keys.FILES = "/mnt/factotum"

--- The start of each token of `claude setup-token`.
local SUBSCRIPTION <const> = "sk-ant-oat"

--- Returns whether this program has the keys as files.
local function has_files(): boolean
  if Fs.stat(Keys.FILES .. "/ctl") ~= nil then return true end
  -- A machine mounts no service for its programs.
  local socket = Service.MACHINE .. "/factotum"
  if Fs.stat(socket) == nil then return false end
  local mounted, _ = Directory.mount(Keys.FILES, Net.unix(socket))
  return mounted ~= nil
end

--- Returns whether the requests to `provider` go to the host that its key is for, over https.
local function goes_home(provider: string, env: function(string): string?): boolean
  local root = env(provider:upper() .. "_BASE_URL") or ""
  if root == "" then return true end
  local url, _ = Url.parse(root)
  return url ~= nil and url.scheme == "https" and (url.port or 443) == 443 and url.host:lower() == Keys.HOSTS[provider]
end

--- Returns where [`Keys.add`] keeps a key: the service `factotum` of the machine, [`Keys.FILES`], or the database `path`.
function Keys.place(path: string): string
  if not has_files() then return path end
  return if Fs.stat(Service.MACHINE .. "/factotum") ~= nil then Service.MACHINE .. "/factotum" else Keys.FILES end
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
  if provider == "anthropic" and key:sub(1, #SUBSCRIPTION) == SUBSCRIPTION then
    return "this is a token for a Claude subscription, which cosmic keys add claude takes"
  end
  local begins = if provider == "anthropic" then "sk-ant-" elseif provider == Keys.CLAUDE then SUBSCRIPTION elseif provider == "openrouter" then "sk-or-" else "sk-" end
  local others = provider == "openai" and (key:sub(1, 7) == "sk-ant-" or key:sub(1, 6) == "sk-or-")
  if key:sub(1, #begins) ~= begins or others then
    if provider == Keys.CLAUDE then
      return "this is not the token that claude setup-token prints last, which begins with " .. begins .. " (the code of its web page is another one)"
    end
    return "a key of " .. provider .. " begins with " .. begins
  end
  if #key < 16 or #key > 1000 or key:find("[^%w_%-]") ~= nil then return "it is not a whole key" end
  return nil
end

--- Adds `key` for `host`, by [`Keys.FILES`] in a program that has them, and else in the database `path`. That for
--- [`Factotum.TAILSCALE`] is an auth key. Returns nil and a Failure if the host has a key, or if the key cannot be kept.
function Keys.add(path: string, host: string, key: string): (true) | (nil, Failure)
  local proto = if host == Factotum.TAILSCALE then "tailnet" else "header" end
  if has_files() then
    local line, why = Json.encode({ proto = proto, host = host, ["!key"] = key })
    if line == nil then return nil, why end
    return Fs.write(Keys.FILES .. "/ctl", "key " .. line .. "\n")
  end
  return with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    return keys:add(host, key, proto)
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

--- Returns the code that `line` of the file `signin` has for the person, and the address where they enter it.
local function code_of(line: string): (string, string) | (nil, Failure)
  local said, why = Json.decode_object(line)
  if said == nil then return nil, why end
  local code, url = Json.string_of(said["code"]), Json.string_of(said["url"])
  if code == nil or url == nil then return nil, Failure.new("the sign-in gave no code") end
  return code, url
end

--- Signs in to GitHub, by [`Keys.FILES`] in a program that has them, and else with the database `path`. Calls `show` with the
--- code and the address where the person enters it, and waits until they have. `client` is the id of an App in place of
--- cosmic's own. Returns nil and a Failure if there is a sign-in, if the person or GitHub refuses, or if the code expires.
function Keys.sign_in(path: string, show: function(code: string, url: string), client?: string): (true) | (nil, Failure)
  local host = Keys.HOSTS["github"]!
  if has_files() then
    if client ~= nil then
      return nil, Failure.new("a program of this machine signs in with cosmic's own App: run this command outside of the machine")
    end
    local file = Keys.FILES .. "/signin"
    local asked, unasked = Fs.write(file, host .. "\n")
    if asked == nil then return nil, unasked end
    local answer_opened, unread = Fs.open_read(file)
    if answer_opened == nil then return nil, unread end
    local answer <close> = answer_opened
    local lines = Stream.lines(Stream.from_fd(answer.fd), 1 << 16)
    local first, why = lines:next()
    if first == nil then return nil, why end
    local code, url = code_of(if first == false then "" else first end)
    if code == nil then return nil, url end
    show(code, url)
    local last, failed = lines:next()
    if last == nil then return nil, failed end
    return true
  end
  return with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    local code, why = keys:start_sign_in(host, client)
    if code == nil then return nil, why end
    show(code.user_code, code.verification_uri)
    return keys:finish_sign_in(host, code, client)
  end)
end

--- Returns the token of the GitHub sign-in for a run that starts now, or false if there is none or it has ended. It lasts an
--- hour or more if GitHub renews it: a run keeps the token that it starts with, and a renewal ends the one before. In a
--- program that has [`Keys.FILES`], it is the name that stands for the token.
function Keys.github(path: string): (string | false) | (nil, Failure)
  if has_files() then return Factotum.GITHUB.value end
  local token: string | false = false
  local done, undone = with(path, function(keys: Factotum.Keys): (true) | (nil, Failure)
    local got, why = keys:find(Keys.HOSTS["github"]!, 60 * 60)
    if got == nil then return nil, why end
    token = got
    return true
  end)
  if done == nil then return nil, undone end
  return token
end

--- Returns the variables with which Claude Code uses the token for a Claude subscription in the database `path` or [`Keys.FILES`], and what
--- to call once it has ended. Claude Code is not told the token: it sends a name to a proxy of this process, where the names of the other kept keys work too. Runs in a task of [`Poll.run`]. There are no
--- variables if there is no token, or if `env` has a credential for Claude Code or another address of the API. If `env` has the name of a token that is gone, the variable is empty. Returns nil
--- and a Failure if the keys cannot be read, or if the proxy cannot start.
function Keys.claude(path: string, env: function(string): string?): ({string: string}, function()) | (nil, Failure)
  local function nothing() end
  local variable, host = Factotum.CLAUDE_VARIABLE, Factotum.CLAUDE
  local given, name = env(variable) or "", "key:" .. host
  if (given ~= "" and given ~= name) or Auth.from(env, "") ~= nil or not goes_home("anthropic", env) then
    return {}, nothing
  end
  local listed, unread = Keys.listed(path)
  if listed == nil then return nil, unread end
  if listed[host] == nil then
    -- The machine that gave the name at its start can have lost the token since.
    if given == name then return { [variable] = "" }, nothing end
    return {}, nothing
  end
  -- A program of a machine has the proxy.
  if has_files() then return { [variable] = name }, nothing end
  local keys, why = Factotum.open(path)
  if keys == nil then return nil, why end
  local function ended() local _, _ = keys:close() end
  local proxied, unproxied = keys:proxy()
  if proxied == nil then
    ended()
    return nil, unproxied
  end
  return { ...proxied, [variable] = name }, ended
end

--- Returns environment variables for the kept keys whose provider has no credential in `env`. In a program that has
--- [`Keys.FILES`], the value of a model provider's variable is `key:HOST`. There is none if the provider's `BASE_URL` variable
--- names another host, where the machine does not put the key in. For GitHub, the value is the name that stands for the token of the sign-in:
--- [`Keys.github`] gives the token, which can need a request to GitHub.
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
    if listed[Keys.HOSTS["github"]!] == "oauth" then out["GITHUB_TOKEN"] = Factotum.GITHUB.value end
  end
  return out
end

return Keys
