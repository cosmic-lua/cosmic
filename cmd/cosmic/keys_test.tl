--- `cosmic keys` (cmd/cosmic/keys.tl), run in this process with its input, output and environment stood in for.

local Factotum = require("cosmic.factotum.srv")
local Flags = require("cosmic.flags")
local Keys = require("cosmic.agent.keys")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local bare_fixture = require("internal.build.bare_fixture")
local keys = require("cmd.cosmic.keys")

--- Runs `cosmic keys` with `words` for the home directory `home`, with `typed` on standard input.
local function run(home: string, words: {string}, typed?: string, env?: {string: string}): bare_fixture.Ran
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return keys.run(bare_fixture.argv("keys", words), {
      out = io.out,
      err = io.err,
      read_line = function(): string? return typed end,
      tty = function(): boolean return false end,
      env = function(name: string): string?
        return if name == "HOME" then home elseif env ~= nil then env[name] else nil end
      end,
    })
  end)
end

local EMPTY <const> = "anthropic: none\nopenai: none\ngemini: none\nopenrouter: none\nclaude: none\ngithub: none\n"

local function test_a_key_is_kept_listed_and_deleted_and_never_shown(tmp: string)
  local secret <const> = "sk-proj-0123456789abcdef"
  assert(run(tmp, {}).out == EMPTY)
  local kept = run(tmp, { "add", "openai" }, " " .. secret .. " ")
  assert(kept.code == 0 and kept.out:find("keys.db", 1, true) ~= nil and not (kept.out .. kept.err):find(secret, 1, true),
    kept.out .. kept.err)
  -- A host has one key, which nothing replaces.
  local again = run(tmp, { "add", "openai" }, secret .. "9")
  assert(again.code == Flags.UNDONE and again.err:find("run cosmic keys delete openai first", 1, true) ~= nil, again.err)
  assert(assert(Keys.unset(tmp .. "/.config/cosmic/keys.db", function(_: string): string?
    return nil
  end))["OPENAI_API_KEY"] == secret)
  local listed = run(tmp, {}, nil, { ANTHROPIC_API_KEY = "k" })
  assert(listed.out == "anthropic: set by ANTHROPIC_API_KEY\nopenai: kept in " .. tmp ..
      "/.config/cosmic/keys.db\ngemini: none\nopenrouter: none\nclaude: none\ngithub: none\n", listed.out)
  assert(run(tmp, { "delete", "openai" }).code == 0)
  assert(run(tmp, {}).out == EMPTY)
end

local function test_a_key_of_another_host_is_for_the_programs_of_a_machine(tmp: string)
  assert(run(tmp, { "add", "Api.example.com:443" }, "a-key-of-any-form").code == 0)
  local hosts = run(tmp, {}).out
  assert(hosts:find("github: none\napi.example.com: kept in ", 1, true) ~= nil, hosts)
  assert(run(tmp, { "add", "Api.example.com:443" }).err:find("has a key already", 1, true) ~= nil)
  assert(run(tmp, { "delete", "api.example.com" }).code == 0)
  -- The key for Tailscale's control server is one that no program can send as `key:HOST`.
  assert(run(tmp, { "add", "controlplane.tailscale.com" }, "tskey-auth-1234567890").code == 0)
  assert(run(tmp, {}).out:find("controlplane.tailscale.com", 1, true) ~= nil)
  assert(run(tmp, { "delete", "controlplane.tailscale.com" }).code == 0)
  assert(run(tmp, {}).out == EMPTY)
end

local function test_what_is_refused_keeps_nothing_and_shows_no_key(tmp: string)
  local secret <const> = "sk-proj-0123456789abcdef"
  for _, bad in ipairs({ { secret }, { secret, "openai" }, { "add", "openai", secret }, { "add", secret }, { "add", "mine" }, { "add" }, { "delete" }, { "delete", "mine" },
      { "add", "github", "--app", "my app" }, { "add", "openai", "--app", "Iv23liExample" }, { "add", "api.example.com:0" } }) do
    local refused = run(tmp, bad, secret)
    assert(refused.code == Flags.REFUSED and not refused.err:find(secret, 1, true), refused.err)
  end
  -- A name without its command says which command it needs.
  local short = run(tmp, { "openai" })
  assert(short.code == Flags.REFUSED and short.err:find("as in `cosmic keys add openai`", 1, true) ~= nil, short.err)
  assert(run(tmp, { "ad" }).err:find("cosmic keys add openai", 1, true) ~= nil)
  local other = run(tmp, { "add", "anthropic" }, secret)
  assert(other.code == Flags.UNDONE and not other.err:find(secret, 1, true) and not other.err:find("usage:", 1, true), other.err)
  local few = run(tmp, { "add", "api.example.com" }, "short")
  assert(few.code == Flags.UNDONE and few.err:find("it is not 16 to", 1, true) ~= nil, few.err)
  assert(run(tmp, { "add", "openai" }).code == Flags.UNDONE, "the input ended")
  assert(run(tmp, {}).out == EMPTY)
end

local function test_the_token_of_a_claude_subscription_is_kept(tmp: string)
  local token <const> = "sk-ant-oat01-0123456789abcdef"
  local wrong = run(tmp, { "add", "anthropic" }, token)
  assert(wrong.code == Flags.UNDONE and wrong.err:find("cosmic keys add claude", 1, true) ~= nil and wrong.err:find(token, 1, true) == nil, wrong.err)
  local code <const> = "0123456789abcdef#0123456789"
  local other = run(tmp, { "add", "claude" }, code)
  assert(other.code == Flags.UNDONE and other.err:find("claude setup-token prints last", 1, true) ~= nil and other.err:find(code, 1, true) == nil, other.err)
  assert(run(tmp, { "add", "claude" }, "  ").err:find("no key was given", 1, true) ~= nil)
  local kept = run(tmp, { "add", "claude" }, token)
  assert(kept.code == 0 and kept.out:find("only to anthropic", 1, true) ~= nil, kept.out .. kept.err)
  assert(run(tmp, {}).out:find("anthropic: none\n.*\nclaude: kept in ") ~= nil)
  assert(run(tmp, {}, nil, { CLAUDE_CODE_OAUTH_TOKEN = "key:claude.ai" }).out:find("claude: kept in ", 1, true) ~= nil)
  assert(run(tmp, {}, nil, { CLAUDE_CODE_OAUTH_TOKEN = "t" }).out:find("claude: set by CLAUDE_CODE_OAUTH_TOKEN", 1, true) ~= nil)
  assert(run(tmp, { "delete", "claude" }).code == 0)
  assert(run(tmp, {}).out == EMPTY)
end

local function test_a_sign_in_to_github_is_listed_and_deleted(tmp: string)
  local path = tmp .. "/.config/cosmic/keys.db"
  Poll.within(function()
    assert(assert(Factotum.open(path)):close())
  end)
  do
    local db <close> = assert(Sqlite.open(path, { writable = true }))
    assert(db:run("INSERT INTO keys (host, proto, secret) VALUES ('github.com', 'oauth', ?1)",
      { '{"client":"Iv23liExample","token":"ghu_0123456789","refresh":"ghr_0123456789"}' }))
  end
  local listed = run(tmp, {})
  assert(listed.out:find("github: signed in, kept in ", 1, true) ~= nil and listed.out:find("ghu_", 1, true) == nil, listed.out)
  assert(run(tmp, {}, nil, { GITHUB_TOKEN = "t" }).out:find("github: set by GITHUB_TOKEN", 1, true) ~= nil)
  -- `cosmic machine` gives its programs the name of the token.
  assert(run(tmp, {}, nil, { GITHUB_TOKEN = "key:api.github.com" }).out:find("github: signed in", 1, true) ~= nil)
  local again = run(tmp, { "add", "github" })
  assert(again.code == Flags.UNDONE and again.err:find("github has a key already", 1, true) ~= nil, again.err)
  assert(run(tmp, { "delete", "github" }).code == 0)
  assert(run(tmp, {}).out == EMPTY)
end
