--- Holds [`cmd.cosmic.tabos.keeping`]: what the lock, the hosts and the end of a desktop ask of the page, and say.

local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Keeping = require("cmd.cosmic.tabos.keeping")
local Talk = require("cmd.cosmic.tabos.talk")
local TalkFixture = require("cmd.cosmic.tabos.talk_fixture")

--- What `words` say at the end, or why they did not go; and what the page did for them.
local function run(words: {string}, person?: TalkFixture.Person, by_hand?: boolean): string, string
  local played = TalkFixture.play(person or {})
  local got, why = Keeping.run({ words = words, by_hand = by_hand == true, talk = played.talk })
  return got or why!.message, table.concat(played.did, "|")
end

local function test_help_and_a_slip_do_nothing()
  for _, verb in ipairs({ "lock", "unlock", "erase", "download", "hosts", "desktops" }) do
    local said, did = run({ verb, "--help" })
    assert(said:find("^usage: cosmic " .. verb) ~= nil and did == "" and Keeping.has(verb))
    said, did = run({ verb, "now" })
    assert(said:find("nothing was done", 1, true) ~= nil and did == "", said)
  end
  assert(not Keeping.has("key"))
end

local function test_a_desktop_is_erased_after_a_yes_alone()
  local said, did = run({ "erase" }, { typed = { "y" } })
  assert(said == "Nothing was erased.\n" and did == "ask Erase the keys and files of this desktop? Type yes: ")
  said, did = run({ "erase" })
  assert(said == "stopped" and did:find("|", 1, true) == nil)
  said, did = run({ "erase" }, { typed = { "yes" } })
  assert(said == "" and did:find("|erase {}", 1, true) ~= nil)
end

local function test_the_lock()
  local said, did = run({ "lock" })
  assert(said:find("^Locked%.") ~= nil and did:find("asks twice.*|lock {}$") ~= nil)
  assert(run({ "lock" }, { refuses = { lock = "this tab is locked with a passkey already" } }) == "this tab is locked with a passkey already")
  said, did = run({ "unlock" })
  assert(said:find("^The lock is off") ~= nil and did == "unlock {}")
end

local function test_no_script_turns_auto_mode_on()
  local said, did = run({ "hosts", "auto", "on" })
  assert(said:find("no script turns auto mode on", 1, true) ~= nil and did == "")
  said, did = run({ "hosts", "auto", "on" }, nil, true)
  assert(did == 'auto {"say":"on"}')
  said, did = run({ "hosts", "auto", "off" })
  assert(said:find("^Auto mode is off") ~= nil and did == 'auto {"say":"off"}')
end

local function test_what_the_page_lists()
  local function page(answer: {string: Json.Value}): Talk.Conversation
    return Talk.new(function(_what: string, _with: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
      return answer
    end)
  end
  local function says(words: {string}, answer: {string: Json.Value}): string
    return assert(Keeping.run({ words = words, by_hand = false, talk = page(answer) }))
  end
  assert(says({ "hosts" }, { hosts = Json.array({}) }) == "You let no program reach a host yet.\n")
  assert(says({ "hosts" }, { hosts = Json.array({ "a.example", "plain b.example" }) }) == "a.example\nplain b.example\n")
  assert(says({ "hosts", "auto" }, { on = true }):find("^Auto mode is on") ~= nil)
  assert(says({ "download" }, { saved = false }) == "The file was not saved.\n")
  assert(says({ "desktops" }, { site = "https://x.example", desktops = Json.array({ { id = "k7f2", about = "this one" }, { id = "", about = "old" } }) }) ==
      "k7f2  https://x.example/#k7f2  this one\n(no id yet)  old\nA new one: https://x.example/#new\n")
end
