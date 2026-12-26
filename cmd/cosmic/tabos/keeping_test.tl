--- Holds [`cmd.cosmic.tabos.keeping`]: what the lock, the hosts and the end of a desktop ask of the page, and say.

local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Keeping = require("cmd.cosmic.tabos.keeping")
local Talk = require("cmd.cosmic.tabos.talk")
local TalkFixture = require("cmd.cosmic.tabos.talk_fixture")
local Verbs = require("cmd.cosmic.tabos.verbs")
local type verb_spec = require("cmd.cosmic.verb_spec")

--- The output or the complaint of `cosmic desktop` with `words`, and its exit status; and what the page did for it.
local function run(words: {string}, person?: TalkFixture.Person, by_hand?: boolean, talk?: Talk.Conversation): string, integer, string
  local played = TalkFixture.play(person or {})
  local said = Verbs.run({ "desktop", table.unpack(words) }, function(read: verb_spec.Read): (string) | (nil, Failure)
    return Keeping.run({ read = read, by_hand = by_hand == true, talk = talk or played.talk })
  end)
  return said.out .. said.err, said.status, table.concat(played.did, "|")
end

local function test_help_and_a_slip_do_nothing()
  for _, command in ipairs({ "lock", "unlock", "erase", "download", "hosts", "list" }) do
    local said, status, did = run({ command, "--help" })
    assert(status == 0 and said:find("cosmic desktop " .. command, 1, true) ~= nil and did == "", said)
    said, status, did = run({ command, "now" })
    assert(status == 2 and said:find("^cosmic: desktop: .*; usage: cosmic desktop " .. command) ~= nil and did == "", said)
  end
  local said, status = run({ "lokc" })
  assert(status == 2 and said:find("no such command: lokc", 1, true) ~= nil, said)
end

local function test_a_desktop_is_erased_after_a_yes_alone()
  local said, status, did = run({ "erase" }, { typed = { "n" } })
  assert(said == "cosmic: desktop: nothing was erased\n" and status == 1 and did == "ask Erase the files and keys of this desktop? [y/n] ")
  said, status, did = run({ "erase" })
  assert(said == "cosmic: desktop: stopped\n" and status == 5 and did:find("|", 1, true) == nil)
  said, status, did = run({ "erase" }, { typed = { "yes" } })
  assert(said == "" and status == 0 and did:find("|erase {}", 1, true) ~= nil)
end

local function test_the_lock()
  local said, status, did = run({ "lock" })
  assert(said:find("^Locked%.") ~= nil and did:find("asks twice.*|lock {}$") ~= nil)
  said, status = run({ "lock" }, { refuses = { lock = "this desktop is locked already" } })
  assert(said == "cosmic: desktop: this desktop is locked already\n" and status == 5)
  said, status, did = run({ "unlock" })
  assert(said == "Unlocked.\n" and did == "unlock {}")
end

local function test_no_script_turns_auto_mode_on()
  local said, status, did = run({ "hosts", "auto", "on" })
  assert(said:find("only a person turns this on", 1, true) ~= nil and status == 5 and did == "")
  said, status, did = run({ "hosts", "auto", "on" }, nil, true)
  assert(did == 'auto {"say":"on"}')
  said, status, did = run({ "hosts", "auto", "off" })
  assert(said == "off\n" and did == 'auto {"say":"off"}')
  said, status, did = run({ "hosts", "auto", "maybe" }, nil, true)
  assert(status == 2 and did == "", said)
end

local function test_what_the_page_lists()
  local function says(words: {string}, answer: {string: Json.Value}): string, integer
    local said, status = run(words, nil, false, Talk.new(function(_what: string, _with: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
      return answer
    end))
    return said, status
  end
  assert(says({ "hosts" }, { hosts = Json.array({}) }) == "")
  assert(says({ "hosts" }, { hosts = Json.array({ "a.example", "plain b.example" }) }) == "a.example\nplain b.example\n")
  assert(says({ "hosts", "auto" }, { on = true }) == "on\n")
  local said, status = says({ "download" }, { saved = false })
  assert(said == "cosmic: desktop: the file was not saved\n" and status == 1)
  assert(says({ "list" }, { site = "https://x.example", desktops = Json.array({ { id = "k7f2", about = "this one" }, { id = "", about = "old" } }) }) ==
      "k7f2  https://x.example/#k7f2  this one\n-  -  old\n")
end
