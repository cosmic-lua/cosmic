--- The settings of `cosmic agent` ([`cosmic.agent.settings`]): what they hold, and how they stand in for the environment.

local Fs = require("cosmic.fs")
local Settings = require("cosmic.agent.settings")

local function test_a_setting_is_kept_replaced_and_let_go(tmp: string)
  local path = tmp .. "/agent/settings.db"
  local db = assert(Settings.open(path))
  assert(Settings.get(db, "ANTHROPIC_API_KEY") == nil)
  assert(Settings.set(db, "ANTHROPIC_API_KEY", "k1"))
  assert(Settings.set(db, "ANTHROPIC_API_KEY", "k2"))
  assert(Settings.get(db, "ANTHROPIC_API_KEY") == "k2")
  assert(Settings.set(db, "ANTHROPIC_API_KEY", nil))
  assert(Settings.get(db, "ANTHROPIC_API_KEY") == nil)
  assert(db:close())
  assert(assert(Fs.stat(path)).mode & 0x1ff == 0x180)
end

local function test_only_a_known_name_and_one_line_are_taken(tmp: string)
  local db = assert(Settings.open(tmp .. "/settings.db"))
  local ok, why = Settings.set(db, "PATH", "/bin")
  assert(not ok and why:find("no setting", 1, true) ~= nil, why)
  for _, bad in ipairs({ "", "a\nb", ("x"):rep(Settings.MAX_VALUE + 1) }) do
    local taken, _ = Settings.set(db, "ANTHROPIC_API_KEY", bad)
    assert(not taken)
  end
  assert(db:close())
end

local function test_a_setting_stands_in_for_an_unset_variable(tmp: string)
  local path = tmp .. "/settings.db"
  local vars: {string: string} = { HOME = "/h", ANTHROPIC_API_KEY = "" }
  local function base(name: string): string? return vars[name] end
  local env = Settings.env(path, base)
  assert(env("ANTHROPIC_API_KEY") == "", "no file is no setting")
  local db = assert(Settings.open(path))
  assert(Settings.set(db, "ANTHROPIC_API_KEY", "stored"))
  assert(db:close())
  assert(env("ANTHROPIC_API_KEY") == "stored")
  assert(env("HOME") == "/h")
  local set = Settings.env(path, function(name: string): string?
    if name == "ANTHROPIC_API_KEY" then return "from-env" end
    return nil
  end)
  assert(set("ANTHROPIC_API_KEY") == "from-env", "the environment wins")
end

local function test_a_secret_is_made_once_and_kept_across_opens(tmp: string)
  local path = tmp .. "/settings.db"
  local n = 0
  local function make(): string
    n = n + 1
    return "s" .. tostring(n)
  end
  local db = assert(Settings.open(path))
  assert(Settings.secret(db, "sid", make) == "s1")
  assert(Settings.secret(db, "sid", make) == "s1")
  assert(Settings.secret(db, "other", make) == "s2")
  assert(db:close())
  local again = assert(Settings.open(path))
  assert(Settings.secret(again, "sid", make) == "s1")
  assert(Settings.get(again, "sid") == nil, "a secret is no setting")
  assert(again:close())
end
