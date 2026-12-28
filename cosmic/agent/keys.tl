--- @public
--- API keys stored by `cosmic agent key` for runs whose environment does not set them. They live in agent-keys.json
--- beside the agent's MCP config, in a directory not granted to the agent's tools ([`cosmic.agent.policy`]), readable
--- only by the user.
---
--- A run loads these keys at startup and uses each as if its environment variable were set ([`Keys.VARIABLES`]),
--- sending it only to its provider's API. The keys are not placed in the environment, so child programs do not
--- inherit them. With `--sandbox off`, tools run with the user's permissions and can read the file. Environment
--- variables take precedence over stored keys.
---
---     local path = assert(Keys.path(Env.get))
---     assert(Keys.keep(path, "openai", "sk-..."))
---     for name, key in pairs(assert(Keys.unset(path, Env.get))) do print(name, #key) end

local Auth = require("cosmic.agent.auth")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local sys = require("cosmic.sys")

local record Keys
  --- Environment variable name for each provider's key.
  VARIABLES: {string: string}
  --- Providers, in default selection order.
  PROVIDERS: {string}
  --- Key name under which GitHub sign-in credentials are stored ([`cosmic.agent.github_sign_in`]); not a model
  --- provider.
  GITHUB: string
end

Keys.PROVIDERS = { "anthropic", "openai", "gemini", "openrouter" }
Keys.VARIABLES = { anthropic = "ANTHROPIC_API_KEY", openai = "OPENAI_API_KEY", gemini = "GEMINI_API_KEY",
  openrouter = "OPENROUTER_API_KEY", github = "GITHUB_TOKEN" }
Keys.GITHUB = "github"

--- Returns the path to the keys file in the user's configuration directory from `env`, or nil if `env` has no home
--- directory.
function Keys.path(env: function(string): string?): string?
  local base = env("XDG_CONFIG_HOME") or ""
  if base:sub(1, 1) ~= "/" then
    local home = env("HOME") or ""
    if home:sub(1, 1) ~= "/" then return nil end
    base = home .. "/.config"
  end
  return base .. "/cosmic/agent-keys.json"
end

--- Returns the keys in `path` by provider, or an empty table if `path` does not exist. Fails if `path` cannot be read
--- or others can read it.
function Keys.read(path: string): (mut {string: string}) | (nil, Failure)
  local keys: mut {string: string} = {}
  local status, why = Fs.status(path)
  if status == nil then return nil, why end
  local stat = status.stat
  if stat == nil then return keys end
  if (stat.mode & 0x3f) ~= 0 then
    return nil, Failure.new(path .. " may be read by others: chmod 600 it, and make new keys if others were there")
  end
  local text, read_why = Fs.read(path)
  if text == nil then return nil, read_why end
  local held, bad = Json.decode_object(text)
  if held == nil then return nil, Failure.within(bad, path) end
  for provider, _ in pairs(Keys.VARIABLES) do
    local key = held[provider]
    if key is string and key ~= "" then keys[provider] = key end
  end
  return keys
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

--- How long a change waits for another process's lock: a change that contacts GitHub can take several seconds.
local LOCK_MS <const> = 30000

--- Updates `provider`'s key in `path` using `change`, which receives the current key (or "" if none). Stores the
--- returned key, or removes it if `change` returns "". Holds a lock file beside `path` so no other process changes
--- the file meanwhile.
function Keys.change(path: string, provider: string, change: function(kept: string): (string) | (nil, Failure)):
    (true) | (nil, Failure)
  local made, made_why = Fs.mkdirs(Fs.dirname(path), 0x1c0)
  if made == nil then return nil, made_why end
  local fd, no_lock, lock_errno = sys.open(path .. ".lock", sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return nil, Failure.of_errno(lock_errno, no_lock, path .. ".lock") end
  local _lock <close> = Defer.new(function() local _, _ = sys.close(fd) end)
  local locked, busy, busy_errno = sys.flock(fd, "exclusive", LOCK_MS)
  if not locked then
    return nil, Failure.of_errno(busy_errno, "another process is changing the keys: " .. tostring(busy), path .. ".lock")
  end
  local keys, why = Keys.read(path)
  if keys == nil then return nil, why end
  local had = keys[provider] or ""
  local key, refused = change(had)
  if key == nil then return nil, refused end
  if key == had then return true end
  if key ~= "" then keys[provider] = key else keys[provider] = nil end
  local rows: mut {string: Json.Value} = {}
  for name, held in pairs(keys) do
    rows[name] = held
  end
  local text, text_why = Json.encode(rows)
  if text == nil then return nil, text_why end
  -- Write the symlink's target, not the link itself, so a removed key is gone from the target file.
  local real, _ = Fs.absolute(path)
  return Fs.save(real or path, text .. "\n", 0x180)
end

--- Stores `key` for `provider` in `path`, or removes the stored key if `key` is nil.
function Keys.keep(path: string, provider: string, key?: string): (true) | (nil, Failure)
  return Keys.change(path, provider, function(_: string): (string) | (nil, Failure)
    return key or ""
  end)
end

--- Returns environment variables for the keys in `path` whose provider has no credential in `env`. For GitHub, the
--- value is the stored credential, which [`GithubSignIn.fresh`] turns into a token.
function Keys.unset(path: string, env: function(string): string?): ({string: string}) | (nil, Failure)
  local keys, why = Keys.read(path)
  if keys == nil then return nil, why end
  local out: mut {string: string} = {}
  for provider, key in pairs(keys) do
    local name = assert(Keys.VARIABLES[provider])
    local signed = if provider == "anthropic" then Auth.from(env, "") ~= nil else (env(name) or "") ~= "" or
        (provider == Keys.GITHUB and (env("GITHUB_APP_CLIENT_ID") or "") ~= "") end
    if not signed then out[name] = key end
  end
  return out
end

return Keys
