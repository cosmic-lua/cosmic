--- Holds [`cmd.cosmic.tabos.commands`]: what the terminal's own commands ask of the page, keep and say.

local Carry = require("cmd.cosmic.tabos.carry")
local Clock = require("cosmic.clock")
local Commands = require("cmd.cosmic.tabos.commands")
local ClockTesting = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local GithubFixture = require("internal.build.github_fixture")
local type GithubDevice = require("cosmic.github_device")
local GithubSignIn = require("cosmic.agent.github_sign_in")
local Json = require("cosmic.json")
local type Talk = require("cmd.cosmic.tabos.talk")
local TalkFixture = require("cmd.cosmic.tabos.talk_fixture")
local type verb_spec = require("cmd.cosmic.verb_spec")
local Verbs = require("cmd.cosmic.tabos.verbs")
local type HttpClient = require("cosmic.http")

--- How a tailnet with an exit node, a machine that is away and a site stands.
local function standing(exit: string): {string: Json.Value}
  return { name = "cosmic", dns = "cosmic.tail1.ts.net.", address = "100.64.0.9", exit = exit, exit_why = "", serving = true,
    services = Json.array({ { name = "glance", dns = "glance.tail1.ts.net" } }),
    peers = Json.array({ { name = "Peer", dns = "gopeer.x;echo INJECTED", address = "100.64.0.1", os = "linux", user = "wm", online = true, exit = "offered" },
      { name = "old", dns = "", address = "100.64.0.2", os = "macOS", user = "wm", online = false, exit = "" } }) }
end

--- What `words` do with the store `kept`: the output and the complaint; and what the page did for it. The person
--- is `person`, or types `typed` at the first question.
local function run(kept: mut {string: string}, words: {string}, typed?: string, status?: {string: Json.Value}, page?: string, person?: TalkFixture.Person, replies?: {GithubFixture.Reply}, by_agent?: boolean): string, {string}
  local played = TalkFixture.play(person or { typed = if typed ~= nil then { typed } else {} end, locked = kept["locked"] ~= nil })
  local said = Verbs.run(words, function(read: verb_spec.Read): (string) | (nil, Failure)
    return Commands.run({ read = function(name: string): string return kept[name] or "" end,
      write = function(name: string, value: string): (true) | (nil, Failure)
        kept[name] = value
        return true
      end,
      status = function(): ({string: Json.Value}) | (nil, Failure)
        if status == nil then return nil, Failure.new("off") end
        return status
      end,
      serve = function(_on: boolean): (true) | (nil, Failure) return true end,
      tunneled = function(): boolean return false end,
      joining = function(): string? return kept["joining"] end,
      tunnel = function(): string? return kept["tunnel"] end,
      trouble = function(): string return kept["trouble"] or "" end,
      id = function(): (string) | (nil, Failure) return "k7f2" end,
      build = function(): string? return "20261225-abc" end,
      page = function(): (HttpClient.Reply) | (nil, Failure)
        if kept["site"] == nil then return nil, Failure.new("x did not answer") end
        return { status = 200, headers = {}, body = '<script type="module" src="/' .. kept["site"]! .. '/app.js"></script>' }
      end,
      sign_in = function(): (string) | (nil, Failure) return "https://openrouter.ai/auth?x" end,
      signed_in = function(pasted: string): (string) | (nil, Failure)
        if pasted == "no-code" then return nil, Failure.new("status 400") end
        return if pasted == "a-code" then "sk-or-v1-9876543210" else pasted end
      end,
      github = function(): GithubDevice.Options
        local fake = GithubFixture.fake(replies or {}, {})
        return { timeout_ns = fake.timeout_ns, request = fake.request }
      end }, { read = read, page = page or "", by_hand = by_agent ~= true, talk = played.talk })
  end)
  return said.out .. said.err, played.did
end

--- The complaint of `verb` that `why` is.
local function complaint(verb: string, why: string): string
  return "cosmic: " .. verb .. ": " .. why .. "\n"
end

local ASKED <const> = "ask hidden Paste the API key of openai, which is not shown, then Enter:\n"

local function test_a_key_is_asked_for_and_kept()
  local kept: mut {string: string} = {}
  local said, did = run(kept, { "agent", "key", "openai" })
  assert(table.concat(did, "|") == 'hush {"on":true}|' .. ASKED and said == complaint("agent", "stopped"), table.concat(did, "|"))
  local right = { anthropic = "sk-ant-0123456789", openai = "sk-0123456789abcd", openrouter = "sk-or-v1-0123456789" }
  for id, key in pairs(right) do
    assert(run(kept, { "agent", "key", id }, key) == "Kept in this browser. It goes to " .. id .. " alone. The agent's sandboxed tools cannot read it.\n", id)
    assert(kept["secret." .. id] == key)
  end
  assert(run(kept, { "agent", "key" }) == "anthropic: kept in this browser\nopenai: kept in this browser\nopenrouter: kept in this browser\ngithub: none\n")
  for _, wrong in ipairs({ { "openai", "sk-ant-0123456789" }, { "openai", "sk-or-0123456789" }, { "anthropic", "sk-0123456789" }, { "openrouter", "sk-or-01" },
      { "openai", "sk-0123456789 0" }, { "openai", "" } }) do
    said = run(kept, { "agent", "key", wrong[1]! }, wrong[2]!)
    assert(said:find("^cosmic: agent: key: .*") ~= nil and (said:find("nothing is kept", 1, true) ~= nil or wrong[2] == ""), said)
    assert(wrong[2] == "" or said:find(wrong[2]!, 1, true) == nil)
  end
  assert(kept["secret.openai"] == right["openai"], "one that is no key leaves what was kept")
  assert(run(kept, { "agent", "key", "openai", "--clear" }) == "Forgotten.\n" and kept["secret.openai"] == "")
  assert(run(kept, { "agent", "key", "--clear" }):find("want one of anthropic, openai, openrouter, github; the key itself is asked for", 1, true) ~= nil)
  assert(run(kept, { "agent", "key", "openai", "sk-0123456789" }):find("key takes one word; usage: cosmic agent key", 1, true) ~= nil)
  assert(run(kept, { "agent", "key", "github", "--app", "Iv1" }):find("--app is not for the desktop", 1, true) ~= nil)
end

local function test_the_key_of_another_device()
  local kept: mut {string: string} = { ["secret.openai"] = "mine", ["secret.openai" .. Carry.OTHER] = "theirs" }
  assert(run(kept, { "agent", "key" }):find("openai: kept in this browser; another device had another: `cosmic desktop store key openai` uses it\n", 1, true) ~= nil)
  assert(run(kept, { "desktop", "store", "key", "openai" }) == "The other key for openai is in use.\n")
  assert(kept["secret.openai"] == "theirs" and kept["secret.openai" .. Carry.OTHER] == "mine")
  assert(run(kept, { "desktop", "store", "key", "anthropic" }) == complaint("desktop", "store: there is no other key for anthropic"))
  assert(run(kept, { "desktop", "store", "key", "github" }):find("key takes one of anthropic", 1, true) ~= nil, "each device signs in by itself")
  assert(run(kept, { "desktop", "store", "key" }):find("key takes one of anthropic", 1, true) ~= nil)
end

local function test_github_is_signed_in_to_by_a_code()
  local start: GithubFixture.Reply = { status = 200, body = '{"device_code":"dc1","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","interval":5}' }
  local waits: GithubFixture.Reply = { status = 200, body = '{"error":"authorization_pending"}' }
  local token: GithubFixture.Reply = { status = 200, body = '{"access_token":"ghu_one","refresh_token":"ghr_one","expires_in":28800}' }
  local kept: mut {string: string} = {}
  local _held <close> = ClockTesting.hold()
  local said, did = run(kept, { "agent", "key", "github" }, nil, nil, nil, nil, { start, waits, token })
  local all = table.concat(did, "|")
  assert(did[1] == "say Enter the code WDJB-MJHT at " and did[2] == 'link {"url":"https://github.com/login/device"}' and all:find(GithubSignIn.INSTALL, 1, true) ~= nil, all)
  assert(said:find("ghu_one", 1, true) == nil and all:find("gh[ur]_one") == nil and GithubSignIn.client(kept["secret.github"] or "") == GithubSignIn.CLIENT, said)
  assert(run(kept, { "agent", "key" }):find("github: signed in, kept in this browser\n", 1, true) ~= nil)
  assert(run(kept, { "agent", "key", "github", "--clear" }) == "Forgotten.\n" and kept["secret.github"] == "")
  said = run(kept, { "agent", "key", "github" }, nil, nil, nil, nil, { start, { status = 200, body = '{"error":"access_denied"}' } })
  assert(said:find("the sign-in was cancelled; nothing is kept", 1, true) ~= nil and kept["secret.github"] == "", said)
  -- An agent signs nobody in.
  said, did = run(kept, { "agent", "key", "github" }, nil, nil, nil, nil, { start, token }, true)
  assert(said:find("only a person signs in", 1, true) ~= nil and #did == 0 and kept["secret.github"] == "", said)
  -- Who gives the command up is not signed in by a code that is entered later.
  said = run(kept, { "agent", "key", "github" }, nil, nil, nil, { refuses = { state = "stopped" } }, { start, token })
  assert(said:find("stopped", 1, true) ~= nil and kept["secret.github"] == "", said)
end

local function test_openrouter_takes_a_code_of_its_page()
  local kept: mut {string: string} = {}
  local _, did = run(kept, { "agent", "key", "openrouter" })
  assert(did[3] == 'link {"url":"https://openrouter.ai/auth?x"}' and did[4] == "ask hidden \n\nWhat you paste is not shown. Then Enter:\n", table.concat(did, "|"))
  assert(run(kept, { "agent", "key", "openrouter" }, "no-code") == complaint("agent", "key: status 400; nothing is kept") and kept["secret.openrouter"] == nil)
  assert(run(kept, { "agent", "key", "openrouter" }, "a-code"):find("^Kept in this browser") ~= nil and kept["secret.openrouter"] == "sk-or-v1-9876543210")
end

local function test_a_passkey_is_offered_before_the_first_secret()
  local key <const> = "sk-0123456789abcd"
  local function offered(typed: {string}, refuses?: {string: string}): string, string, string
    local kept: mut {string: string} = {}
    local said, did = run(kept, { "agent", "key", "openai" }, nil, nil, nil, { typed = typed, offered = true, refuses = refuses })
    return said, table.concat(did, "|"), kept["secret.openai"] or ""
  end
  local said, did, kept = offered({ "", key })
  assert(said:find("^Kept in this browser") ~= nil and did:find("|lock {}|say Locked.", 1, true) ~= nil and kept == key, did)
  said, did, kept = offered({ "No", key })
  assert(did:find("|leave open {}|", 1, true) ~= nil and did:find("|lock {}", 1, true) == nil and kept == key, did)
  -- The key given at once, at the question of the passkey, is not lost, and is no answer to that.
  said, did, kept = offered({ key, "ok", "n" })
  assert(kept == key and did:find(ASKED, 1, true) == nil and did:find(key, 1, true) == nil, did)
  -- What is no key of that company is asked for.
  said, did, kept = offered({ "tskey-auth-0123456789", "n" })
  assert(said == complaint("agent", "stopped") and did:find(ASKED, 1, true) ~= nil and kept == "", did)
  -- One that does not come is told, and asked for again; who gives it up keeps nothing.
  said, did, kept = offered({ "y" }, { lock = "no PRF" })
  assert(said == complaint("agent", "stopped") and did:find('|warn {"text":"cosmic: desktop: not locked: no PRF\\n"}|ask hidden Lock this desktop with a passkey first? [Y/n] ', 1, true) ~= nil and kept == "", did)
end

local function test_a_join_is_the_pages()
  local _, did = run({}, { "tailscale", "up", "--hostname", "nas", "--exit-node=" }, nil, standing(""))
  assert(#did == 3 and did[1] == 'hush {"on":true}' and did[2] == 'hush {"on":false}')
  local joined = assert(Json.decode_object(did[3]!:sub(6)))
  assert(joined["name"] == "nas" and joined["exit"] == "" and joined["auth"] == nil)
  _, did = run({ ["tab.control"] = "https://x" }, { "tailscale", "up" }, nil, standing(""))
  assert(#did == 1 and did[1] == "join {}", "a machine that is there already keeps no new secret")
  for _, words in ipairs({ { "tskey-1" }, { "--bogus" }, { "--hostname" }, { "-auth-key=tskey-1" }, { "--auth-key", "-tskey-1" }, { "--bogus=tskey-1" },
      { "--auth-key:tskey-1" }, { "-key=sk-or-v1-tskey-1" }, { "-token=tskey-1" }, { "--hostname=cosmic", "--bogus" }, { "--auth-key", "-tskey-auth-abcdefghijklm" }, { "--hostname=Bad_Name" }, { "--hostname=a-" },
      { "--login-server=ftp://x" } }) do
    local said = run({}, { "tailscale", "up", table.unpack(words) })
    assert(said:find("; usage: cosmic tailscale up [options]\n", 1, true) ~= nil and said:find("tskey") == nil, said)
  end
  assert(run({}, { "tailscale", "up" }, nil, standing("")) == "100.64.0.9  cosmic.tail1.ts.net\n")
  _, did = run({}, { "tailscale", "up", "--exit-node", "gopeer" }, nil, standing("gopeer"))
  assert(did[#did] == 'warn {"text":"cosmic: tailscale: sites go through the exit node gopeer, which sees each one\\n"}', did[#did])
end

local function test_the_other_words()
  assert(run({}, { "tailscale", "serve", "on" }, nil, standing("")) == "http://cosmic.tail1.ts.net/\n")
  local said, asked = run({}, { "tailscale", "serve", "on" }, nil, standing(""), nil, { refuses = { let = "stopped" } })
  assert(said == complaint("tailscale", "stopped") and #asked == 1 and asked[1]!:find("Let the tailnet read the files of this desktop?", 1, true) ~= nil)
  assert(run({}, { "tailscale", "serve" }, nil, standing("")) == "on\n" and run({}, { "tailscale", "serve" }) == complaint("tailscale", "off"))
  assert(run({}, { "tailscale", "serve", "x" }) == complaint("tailscale", "serve takes on or off; usage: cosmic tailscale serve [on|off]"))
end

local function test_the_status_says_how_the_tab_stands()
  local old <const>, new <const> = "0123456789", "abcdef0123"
  assert(run({}, { "desktop", "status" }) == [[
desktop    k7f2
version    20261225-abc
updates    with the cosmic that serves this page
lock       off
tailnet    off
wireguard  off
store      off
runs       none
]])
  assert(run({ site = new, locked = "yes", tunnel = "up", ["store.on"] = "yes" }, { "desktop", "status" }, nil, standing("nas"), old) == [[
desktop    k7f2
version    20261225-abc, page 0123456789
updates    a newer version: `cosmic desktop update` loads it
lock       on
tailnet    cosmic.tail1.ts.net, 100.64.0.9, exit node nas, serves its files
wireguard  up
store      on
runs       none
]])
  local function says(kept: mut {string: string}, line: string, status?: {string: Json.Value})
    local said = run(kept, { "desktop", "status" }, nil, status, old)
    assert(said:find(line, 1, true) ~= nil, said)
  end
  says({ site = old }, "updates    none\n")
  says({}, "updates    unknown: x did not answer\n")
  says({ site = "nothing" }, "updates    unknown: the site does not say which version it has (status 200)\n")
  says({ joining = "" }, "tailnet    joining\n")
  says({ joining = "https://a.example/1" }, "tailnet    waiting for approval at https://a.example/1\n")
  says({ joining = "https://a.example/1" }, "; approve it again at https://a.example/1\n", standing(""))
  says({ ["store.key"] = "00" }, "store      incomplete: see")
  says({ ["store.on"] = "yes", ["store.due"] = "yes" }, "store      on, but the passkey does not open it yet")
  says({ ["store.on"] = "yes", ["store.last"] = '{"number":3,"at":' .. tostring(Clock.now_ns() // 1000000 - 180000) .. "}" }, "store      on, saved 3 minutes ago\n")
  says({ ["store.on"] = "yes", ["store.last"] = '{"number":0,"at":0}' }, "store      on\n")
  says({ ["store.on"] = "yes", trouble = "status 500" }, "store      on, not saved: status 500\n")
end

local function test_an_update_is_loaded_where_there_is_one()
  local old <const>, new <const> = "0123456789", "abcdef0123"
  local line <const> = { "desktop", "update" }
  local said, did = run({ site = new }, line, nil, nil, old)
  assert(said == "" and table.concat(did, "|") == "update {}", table.concat(did, "|"))
  assert(run({ site = old }, line, nil, nil, old) == "This is the newest version.\n")
  local chat: Talk.Running = { window = "“Chat”", runs = "an agent at work" }
  local both: {Talk.Running} = { chat, { window = "“Terminal 2”", runs = "cat |\n wc" } }
  said, did = run({ site = new }, line, nil, nil, old, { typed = { "y" }, runs = { both } })
  assert(table.concat(did, "|") == "say “Chat”: an agent at work\n“Terminal 2”: cat | wc\n|ask End these programs and update? [y/n] |update {}", table.concat(did, "|"))
  said, did = run({ site = new }, line, nil, nil, old, { typed = { "no" }, runs = { both } })
  assert(said == complaint("desktop", "update: nothing was changed") and #did == 2)
  -- What began while the person read is told too; what ended is no reason to ask again.
  said, did = run({ site = new }, line, nil, nil, old, { typed = { "yes" }, runs = { { chat }, { chat, chat } } })
  assert(said == complaint("desktop", "stopped") and #did == 4 and did[3]!:find("“Chat”.*“Chat”") ~= nil)
  said, did = run({ site = new }, line, nil, nil, old, { typed = { "yes" }, runs = { both, { chat } } })
  assert(#did == 3 and did[3] == "update {}")
  assert(run({ site = old }, line, nil, nil, old, { runs = { both } }) == "This is the newest version.\n")
  assert(run({ site = new }, { "desktop", "status" }, nil, nil, old, { runs = { both } }):find("runs       “Chat”: an agent at work\n           “Terminal 2”: cat | wc\n", 1, true) ~= nil)
  assert(run({}, line, nil, nil, old) == complaint("desktop", "x did not answer"))
  assert(run({ site = new }, line):find("run a newer one there", 1, true) ~= nil)
  assert(run({ site = new }, { "desktop", "update", "now" }, nil, nil, old):find("update takes no words; usage: cosmic desktop update", 1, true) ~= nil)
end

local function test_the_machines()
  local rows = Commands.machines(standing("gone"))
  assert(#rows == 4 and rows[1]!["open"] == "https://glance.tail1.ts.net/")
  assert(rows[2]!["name"] == "gone" and rows[2]!["exit"] == "used")
  assert(rows[3]!["line"] == "cosmic tailscale up --exit-node=100.64.0.1", "a name that a shell would read more in is not typed")
  assert(rows[4]!["online"] == false and rows[4]!["open"] == "" and rows[4]!["exit"] == "")
  assert(rows[3]!["exit"] == "offered" and rows[3]!["open"] == "100.64.0.1/")
  assert(Commands.word("gopeer.tail1.ts.net.", "100.64.0.1") == "gopeer.tail1.ts.net")
  assert(Commands.word("--exit", "fd7a::1;x") == "fd7a::1")
end
