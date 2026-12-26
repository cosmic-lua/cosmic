--- Holds [`cmd.cosmic.tabos.commands`]: what the terminal's own commands ask of the page, keep and say.

local Clock = require("cosmic.clock")
local Commands = require("cmd.cosmic.tabos.commands")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local type HttpClient = require("cosmic.http")

--- How a tailnet with an exit node, a machine that is away and a site stands.
local function standing(exit: string): {string: Json.Value}
  return { name = "cosmic", dns = "cosmic.tail1.ts.net.", address = "100.64.0.9", exit = exit, exit_why = "", serving = true,
    services = Json.array({ { name = "glance", dns = "glance.tail1.ts.net" } }),
    peers = Json.array({ { name = "Peer", dns = "gopeer.x;echo INJECTED", address = "100.64.0.1", os = "linux", user = "wm", online = true, exit = "offered" },
      { name = "old", dns = "", address = "100.64.0.2", os = "macOS", user = "wm", online = false, exit = "" } }) }
end

--- What `words` do with the store `kept`: the answer's text, or why there is none.
local function run(kept: mut {string: string}, words: {string}, typed?: string, status?: {string: Json.Value}, page?: string, runs?: {Commands.Running}): string, Commands.Answer?
  local got, why = Commands.run({ read = function(name: string): string return kept[name] or "" end,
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
    end }, { words = words, again = typed ~= nil, typed = typed or "", locked = kept["locked"] ~= nil, page = page or "", runs = runs or {} })
  if got == nil then return why.message, nil end
  return got.text, got
end

local function test_a_key_is_asked_for_and_kept()
  local kept: mut {string: string} = {}
  local _, first = run(kept, { "key", "openai" })
  assert(first ~= nil and first.seal == true and first.question == "OpenAI key (sk-…): ")
  local right = { anthropic = "sk-ant-0123456789", openai = "sk-0123456789", openrouter = "sk-or-v1-0123456789", github = "github_pat_0123456789abcdefghij" }
  for id, key in pairs(right) do
    assert(run(kept, { "key", id }, key):find("^Kept in this tab; `cosmic lock` has your passkey open it%.") ~= nil, id)
    assert(kept["secret." .. id] == key)
  end
  kept["locked"] = "yes"
  assert(run(kept, { "key", "github" }, "ghp_0123456789abcdefghij"):find("encrypted under your passkey. Only git", 1, true) ~= nil)
  assert(run(kept, { "key" }) == "anthropic: kept in this tab\nopenai: kept in this tab\nopenrouter: kept in this tab\ngithub: kept in this tab\n")
  for _, wrong in ipairs({ { "openai", "sk-ant-0123456789" }, { "openai", "sk-or-0123456789" }, { "anthropic", "sk-0123456789" }, { "openrouter", "sk-or-01" },
      { "github", "0123456789abcdefghij" }, { "github", "ghp_0123456789-abcdefghij" }, { "openai", "sk-0123456789 0" }, { "openai", "" } }) do
    assert(run(kept, { "key", wrong[1]! }, wrong[2]!):find("^that is no ") ~= nil, wrong[2]!)
  end
  assert(kept["secret.openai"] == right["openai"], "one that is no key leaves what was kept")
  assert(run(kept, { "key", "openai", "--clear" }) == "Forgotten.\n" and kept["secret.openai"] == "")
  assert(run(kept, { "key", "--clear" }):find("the key is asked for", 1, true) ~= nil)
  assert(run(kept, { "key", "openai", "sk-0123456789" }):find("the key is asked for", 1, true) ~= nil)
end

local function test_openrouter_takes_a_code_of_its_page()
  local kept: mut {string: string} = {}
  local _, first = run(kept, { "key", "openrouter" })
  assert(first ~= nil and first.link == "https://openrouter.ai/auth?x" and first.seal == true and first.begins == "sk-or-")
  assert(run(kept, { "key", "openrouter" }, "no-code") == "status 400" and kept["secret.openrouter"] == nil)
  assert(run(kept, { "key", "openrouter" }, "a-code"):find("^Kept in this tab") ~= nil and kept["secret.openrouter"] == "sk-or-v1-9876543210")
end

local function test_a_join_is_the_pages()
  local _, first = run({}, { "tailscale", "up", "--hostname", "nas", "--exit-node=" })
  assert(first ~= nil and first.seal == true)
  assert(first.join!["name"] == "nas" and first.join!["exit"] == "" and first.join!["auth"] == nil)
  local _, known = run({ ["tab.control"] = "https://x" }, { "tailscale", "up" })
  assert(known ~= nil and known.seal == false, "a machine that is there already keeps no new secret")
  assert(run({}, { "tailscale", "up", "--help" }):find("^usage: cosmic tailscale up") ~= nil and run({}, { "tailscale", "down", "-h" }):find("^usage: ") ~= nil)
  for _, words in ipairs({ { "x" }, { "--bogus" }, { "--hostname" }, { "-auth-key=tskey-1" }, { "--auth-key", "-tskey-1" } }) do
    local said = run({}, { "tailscale", "up", table.unpack(words) })
    assert(said:find("options alone", 1, true) ~= nil and said:find("tskey") == nil, said)
  end
  assert(run({}, { "key", "--help" }):find("^usage: cosmic key") ~= nil)
  assert(run({}, { "tailscale", "up" }, "", standing("")) == "This tab is cosmic.tail1.ts.net, 100.64.0.9.\n")
  assert(run({}, { "tailscale", "up", "--exit-node", "gopeer" }, "", standing("gopeer")):find("now reached through gopeer, which", 1, true) ~= nil)
end

local function test_the_other_words()
  assert(run({}, { "tailscale", "serve", "on" }, nil, standing("")) == "Your tailnet sees the files of this tab at http://cosmic.tail1.ts.net/\n")
  assert(run({}, { "tailscale", "serve" }, nil, standing("")) == "on: your tailnet sees the files of this tab\n" and run({}, { "tailscale", "serve" }) == "off")
  assert(run({}, { "tailscale", "serve", "x" }):find("serve [on|off]", 1, true) ~= nil)
end

local function test_the_status_says_how_the_tab_stands()
  local old <const>, new <const> = "0123456789", "abcdef0123"
  assert(run({}, { "status" }) == [[
desktop    k7f2
version    20261225-abc
updates    a cosmic on a computer serves this page: a newer cosmic there brings a newer desktop
lock       off: `cosmic lock` has your passkey open this tab
tailnet    off: `cosmic tailscale up` joins one
wireguard  off
store      off: this desktop is on this device alone
runs       nothing
]])
  assert(run({ site = new, locked = "yes", tunnel = "up", ["store.on"] = "yes" }, { "status" }, nil, standing("nas"), old) == [[
desktop    k7f2
version    20261225-abc, page 0123456789
updates    there is a newer version: `cosmic update` loads it
lock       on: your passkey opens this tab
tailnet    cosmic.tail1.ts.net, 100.64.0.9, with the exit node nas; its machines see the files of this tab
wireguard  up
store      on: your other devices can open this desktop
runs       nothing
]])
  local function says(kept: mut {string: string}, line: string, status?: {string: Json.Value})
    local said = run(kept, { "status" }, nil, status, old)
    assert(said:find(line, 1, true) ~= nil, said)
  end
  says({ site = old }, "updates    none: this is the newest version\n")
  says({}, "updates    not known: x did not answer\n")
  says({ site = "nothing" }, "updates    not known: the site did not say which version it has (status 200)\n")
  says({ joining = "" }, "tailnet    joining\n")
  says({ joining = "https://a.example/1" }, "tailnet    waits for your approval at https://a.example/1\n")
  says({ joining = "https://a.example/1" }, "; it must be approved again at https://a.example/1\n", standing(""))
  says({ ["tab.control"] = "https://x" }, "tailnet    off: `cosmic tailscale up` brings this machine back\n")
  says({ ["store.key"] = "00" }, "store      a part of this desktop is stored")
  says({ ["store.on"] = "yes", ["store.due"] = "yes" }, "store      on, but your passkey does not open it yet")
  says({ ["store.on"] = "yes", ["store.last"] = '{"number":3,"at":' .. tostring(Clock.now_ns() // 1000000 - 180000) .. "}" }, "store      on, last change saved 3 minutes ago: `cosmic store` says more\n")
  says({ ["store.on"] = "yes", ["store.last"] = '{"number":0,"at":0}' }, "store      on: your other devices")
  says({ ["store.on"] = "yes", trouble = "status 500" }, "store      on, but not up to date: status 500\n")
end

local function test_an_update_is_loaded_where_there_is_one()
  local old <const>, new <const> = "0123456789", "abcdef0123"
  local said, got = run({ site = new }, { "update" }, nil, nil, old)
  assert(said == "There is a newer version.\n" and got!.update == true)
  said, got = run({ site = old }, { "update" }, nil, nil, old)
  assert(said == "This is the newest version.\n" and got!.update ~= true)
  local runs: {Commands.Running} = { { window = "“Chat”", runs = "an agent at work" }, { window = "“Terminal 2”", runs = "cat |\n wc" } }
  said, got = run({ site = new }, { "update" }, nil, nil, old, runs)
  assert(said == "There is a newer version. The update ends what runs:\n\n  “Chat”: an agent at work\n  “Terminal 2”: cat | wc\n\n" and got!.question ~= nil)
  assert(run({ site = old }, { "update" }, nil, nil, old, runs) == "This is the newest version.\n")
  assert(run({ site = new }, { "status" }, nil, nil, old, runs):find("runs       “Chat”: an agent at work\n           “Terminal 2”: cat | wc\n", 1, true) ~= nil)
  assert(run({}, { "update" }, nil, nil, old) == "x did not answer")
  assert(run({ site = new }, { "update" }):find("start a newer cosmic there", 1, true) ~= nil)
  assert(run({ site = new }, { "update", "now" }, nil, nil, old) == "cosmic update takes no words")
  assert(run({ site = new }, { "update", "--help" }, nil, nil, old):find("^usage: cosmic update\n") ~= nil)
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
