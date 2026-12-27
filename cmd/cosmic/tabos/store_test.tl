--- Holds [`cmd.cosmic.tabos.store`] and [`cmd.cosmic.tabos.store_command`]: a desktop that goes from device to device by way of a server
--- that does here what desktop/store/boxes.tl does, or that lies.
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Feedback = require("cmd.cosmic.tabos.feedback")
local Carry = require("cmd.cosmic.tabos.carry")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local StoreCommand = require("cmd.cosmic.tabos.store_command")
local Verbs = require("cmd.cosmic.tabos.verbs")
local type verb_spec = require("cmd.cosmic.verb_spec")
local Stored = require("cmd.cosmic.tabos.store")
local TalkFixture = require("cmd.cosmic.tabos.talk_fixture")
local Test = require("cosmic.test")

Test.policy{}

local ORIGIN <const>, INVITE <const> = "https://store.example", "an invite"
--- Another, of someone else.
local SECOND <const> = "a second invite"
--- What two passkeys give.
local ONE <const>, OTHER <const> = ("1"):rep(32), ("2"):rep(32)

local record Held
  number: integer
  pieces: {string}
end

--- A box of the server.
local record Box
  invite: string
  kind: string
  mut held: mut {Held}
  mut pieces: mut {string: string}
  mut gone: boolean
end

--- An invite of the server, and the size of the desktop that it stored.
local record Invited
  hash: string
  mut size?: integer
end

--- The server, and what a test has it do.
local record Server
  boxes: mut {string: Box}
  --- The pieces that were sent, and the bytes of all requests.
  mut sent: integer
  seen: mut {string}
  --- How far its clock is ahead, in milliseconds.
  mut ahead: integer
  --- Whether the answer to the next save is lost.
  mut lose: boolean
  --- How many pieces it takes before the network goes away, or nil.
  mut only?: integer
  --- What it answers to a save in place of taking it, or nil.
  mut says?: Stored.Reply
  --- The invites by name, and whether who asks is not their owner.
  invites: mut {string: Invited}
  mut guest: boolean
  --- The key that feedback is sealed with, and what was sent.
  mut hears?: string
  feedback: mut {integer: string}
  --- Which of it the owner sent.
  own: mut {integer: boolean}
  mut told: integer
  --- The hash that who asks for an invite sent, and whether the owner said yes.
  mut wish?: string
  mut yes: boolean
  --- Who asked, by their keys.
  askers: mut {string}
end

local function server(): Server
  return { boxes = {}, sent = 0, seen = {}, ahead = 0, lose = false, only = nil, says = nil, invites = {}, guest = false, hears = nil, feedback = {}, own = {}, told = 0, wish = nil, yes = false, askers = {} }
end

local function answer(status: integer, value: {string: Json.Value}): Stored.Reply
  return { status = status, body = assert(Json.encode(value)) }
end

--- What the server does with a request.
local function served(it: Server, method: string, url: string, headers: {string: string}, body: string): (Stored.Reply) | (nil, Failure)
  it.seen[#it.seen + 1] = body
  local path = url:sub(#ORIGIN + 1)
  local name, rest = path:match("^/1/(%x+)(.*)$")
  assert(name ~= nil and rest ~= nil and #name == 64)
  local time, hash, signature = headers["authorization"]!:match("^Cosmic (%d+) (%x+) (%x+)$")
  assert(time ~= nil and hash ~= nil and signature ~= nil and #time == 13 and hash == Hash.hex_sha256(body))
  assert(assert(Key.public("ed25519", assert(Codec.unhex(name)))):verify("cosmic store 1\nstore.example\n" .. method .. "\n" .. path .. "\n" .. time .. "\n" .. hash .. "\n", assert(Codec.unhex(signature))))
  local now = Clock.now_ns() // 1000000 + it.ahead
  if math.abs(now - math.tointeger(tonumber(time))!) > 300000 then
    return answer(401, { now = now })
  end
  local box = it.boxes[name]
  if method == "POST" and rest == "" then
    local said = assert(Json.decode_object(body))
    if said["invite"] ~= INVITE and said["invite"] ~= SECOND and not (it.yes and Hash.hex_sha256(Json.string_of(said["invite"])!) == it.wish) then
      return answer(403, { why = "no such invite" })
    end
    if box ~= nil then return answer(409, { why = "that key has or had a box" }) end
    it.boxes[name] = { invite = Json.string_of(said["invite"])!, kind = Json.string_of(said["kind"])!, held = {}, pieces = {}, gone = false }
    return answer(201, {})
  end
  if rest == "/ask" and method == "GET" then
    return answer(200, { key = it.hears or Json.null, waits = it.wish ~= nil and not it.yes, yes = it.yes })
  elseif rest == "/ask" then
    it.wish, it.told = body:sub(1, 64), it.told + 1
    table.insert(it.askers, name)
    it.feedback[it.told] = body:sub(65)
    return answer(201, {})
  end
  local says = it.says
  if says ~= nil and method == "PUT" and rest:find("^/%d+$") ~= nil then return says end
  if box == nil then return answer(404, { why = "no such box" }) end
  if box.gone then return answer(410, { why = "the box was deleted" }) end
  if rest == "/feedback" and method == "GET" then
    local all: mut {Json.Value} = {}
    for i = 1, it.told do
      local one = it.feedback[i]
      if one ~= nil then
        all[#all + 1] = { number = i, name = if it.own[i] == true then "" else "sam" end, at = now - 180000, size = #one }
      end
    end
    return answer(200, { now = now, owner = not it.guest, key = it.hears or Json.null, feedback = if it.guest then Json.null else Json.array(all) end })
  elseif rest == "/feedback" and method == "PUT" then
    it.hears = Json.string_of(assert(Json.decode_object(body))["key"])
    return answer(201, {})
  elseif rest == "/feedback" then
    it.told = it.told + 1
    it.feedback[it.told], it.own[it.told] = body, not it.guest
    return answer(201, {})
  end
  local nth = rest:match("^/feedback/(%d+)$")
  if nth ~= nil then
    local at = math.tointeger(tonumber(nth))!
    local one = it.feedback[at]
    if one == nil then return answer(404, { why = "no such feedback" }) end
    if method == "DELETE" then
      it.feedback[at] = nil
      return answer(200, {})
    end
    if method == "PUT" then
      it.yes = true
      return answer(201, {})
    end
    return { status = 200, body = one }
  end
  local who = rest:match("^/invite/([a-z0-9-]+)$")
  if who ~= nil or rest:find("^/invites") ~= nil then
    if box.kind ~= "desk" or it.guest then
      return answer(403, { why = "only the owner of the store invites" })
    end
    if method == "PUT" then
      assert(who ~= nil)
      local replaced = it.invites[who] ~= nil
      it.invites[who] = { hash = Json.string_of(assert(Json.decode_object(body))["hash"])!, size = nil }
      return answer(201, { replaced = replaced })
    end
    local function about(whose: string): mut {string: Json.Value}
      local size = it.invites[whose]!.size
      return { name = whose, ["until"] = 7200000 + now, made = size ~= nil, desk = if size ~= nil then { size = size, at = now - 180000 } else Json.null end }
    end
    if who ~= nil then
      if it.invites[who] == nil then return answer(404, { why = "no such invite" }) end
      if method == "DELETE" then
        it.invites[who] = nil
        return answer(200, {})
      end
      local one = about(who)
      one["now"] = now
      return answer(200, one)
    end
    -- One at a time.
    local after = rest:match("^/invites/(.+)$") or ""
    local names: mut {string} = {}
    for one in pairs(it.invites) do
      if one > after then names[#names + 1] = one end
    end
    table.sort(names)
    return answer(200, { now = now, more = #names > 0, invites = Json.array(if names[1] ~= nil then { about(names[1]!) } else {} end) })
  end
  if method == "DELETE" then
    box.gone = true
    return answer(200, {})
  end
  local piece = rest:match("^/piece/(%x+)$")
  if piece ~= nil then
    if method == "GET" then
      local found = box.pieces[piece]
      return if found ~= nil then { status = 200, body = found } else answer(404, { why = "no such piece" }) end
    end
    assert(piece == hash and #body > 0 and #body <= (1 << 20))
    local only = it.only
    if only ~= nil then
      if only == 0 then return nil, Failure.new("the network went away") end
      it.only = only - 1
    end
    it.sent = it.sent + 1
    box.pieces[piece] = body
    return answer(201, {})
  end
  if method == "GET" then
    local held: mut {Json.Value} = {}
    for i, one in ipairs(box.held) do
      local pieces: mut {Json.Value} = {}
      for j, each in ipairs(one.pieces) do
        pieces[j] = each
      end
      held[i] = { number = one.number, pieces = Json.array(pieces) }
    end
    return answer(200, { kind = box.kind, held = Json.array(held) })
  end
  local number = math.tointeger(tonumber(rest:sub(2)))!
  local newest = if box.held[1] ~= nil then box.held[1]!.number else 0 end
  if number ~= newest + 1 then
    return answer(409, { why = "the box holds another number", number = newest })
  end
  local pieces: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for i, one in ipairs(assert(Json.array_of(assert(Json.decode_object(body))["pieces"]))) do
    pieces[i] = Json.string_of(one)!
    assert(seen[pieces[i]!] == nil, "each once")
    seen[pieces[i]!] = true
    if box.pieces[pieces[i]!] == nil then return answer(400, { why = "a piece is not here" }) end
  end
  local before = box.held[1]
  box.held = { { number = number, pieces = pieces } }
  if before ~= nil then box.held[#box.held + 1] = before end
  for _, one in ipairs(box.held) do
    for _, each in ipairs(one.pieces) do
      seen[each] = true
    end
  end
  for each in pairs(box.pieces) do
    if not (seen[each] == true) then box.pieces[each] = nil end
  end
  if it.lose then
    it.lose = false
    return nil, Failure.new("the network went away")
  end
  return answer(201, {})
end

--- A device with nothing on it.
local function device(it: Server, tmp: string, name: string): Stored.Store
  assert(Fs.mkdirs(tmp .. "/" .. name .. "/work"))
  local keys, files = assert(Home.open(tmp .. "/" .. name))
  return Stored.of(keys, files, tmp .. "/" .. name, tmp .. "/" .. name .. "/work", ORIGIN, function(method: string, url: string, headers: {string: string}, body: string): (Stored.Reply) | (nil, Failure)
    return served(it, method, url, headers, body)
  end)
end

local function text(of: Stored.Store, path: string): string
  local body = of.files:read(path)
  return if body is string then body else "none" end
end

--- The one box of a desktop.
local function desk(it: Server): Box
  for _, box in pairs(it.boxes) do
    if box.kind == "desk" then return box end
  end
  error("no desk")
end

local function test_a_desktop_goes_to_another_device_with_the_passkey_alone(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    assert(mac.files:write("notes.md", "a note"))
    assert(mac.keys:write_all({ ["secret.openrouter"] = "a key", ["_machinekey"] = "the node's", ["tab.control"] = "https://control.example" }))
    local none, why = Stored.find(phone, ONE)
    assert(none == nil and why.message:find("no stored desktop", 1, true) ~= nil, why!.message)
    assert(Stored.begin(mac, INVITE, ONE))
    assert(phone.files:write("mine.txt", "of the phone"))
    assert(phone.files:write("notes.md", "another note"))
    assert(phone.files:write("dir/", ""))
    assert(assert(Stored.find(phone, ONE)).at > 0)
    assert(Stored.find(phone, OTHER) == nil)
    assert(#assert(Stored.open(phone, ONE, "before")).paths == 2)
    assert(text(phone, "notes.md") == "a note" and text(phone, "before/notes.md") == "another note" and text(phone, "before/mine.txt") == "of the phone" and text(phone, "mine.txt") == "none")
    assert(phone.keys:kept("secret.openrouter") == "a key" and phone.keys:kept("_machinekey") == "" and phone.keys:kept("tab.down") == "yes")
    assert(#assert(Fs.list(phone.work)) == 0, "nothing that is open is left behind")
    -- Nothing that the server saw is open.
    for _, body in ipairs(it.seen) do
      for _, secret in ipairs({ "a note", "notes.md", "a key", mac.keys:kept("store.key") }) do
        assert(body:find(secret, 1, true) == nil)
      end
    end
    -- What went in the folder is saved, and the first device takes it.
    assert(Stored.save(phone, false))
    local news = assert(Stored.look(mac))
    assert(news.newer ~= nil and not news.changed)
    assert(#assert(Stored.settle(mac, true, "before")).paths == 0)
    assert(text(mac, "before/mine.txt") == "of the phone" and mac.keys:kept("_machinekey") == "the node's" and mac.keys:kept("tab.down") == "")
    news = assert(Stored.look(mac))
    assert(news.newer == nil and not news.changed)
    assert(not assert(Stored.save(mac, false)).saved, "nothing changed")
  end)
end

local function test_a_save_sends_what_changed(tmp: string)
  Poll.run(function()
    local it = server()
    local mac = device(it, tmp, "mac")
    local random = Hash.hkdf("sha512", "seed", "", "", 16000)
    for i = 1, 5 do
      local parts: mut {string} = {}
      for j = 1, 64 do
        parts[j] = Hash.hkdf("sha512", random, "", tostring(i) .. "/" .. tostring(j), 16000)
      end
      assert(mac.files:write("big" .. tostring(i), table.concat(parts), nil, false, i))
    end
    assert(Stored.begin(mac, INVITE, ONE))
    local all = it.sent
    assert(all >= 7, tostring(all))
    assert(mac.files:write("small.txt", "small"))
    assert(Stored.save(mac, false))
    assert(it.sent - all <= 4, tostring(it.sent - all))
    -- Where the windows are is no change by itself.
    assert(mac.keys:write("secret.desk", "moved"))
    assert(not assert(Stored.save(mac, false)).saved)
    local phone = device(it, tmp, "phone")
    assert(Stored.open(phone, ONE, "before"))
    assert(text(phone, "big3") == text(mac, "big3") and text(phone, "small.txt") == "small")
  end)
end

local function test_two_that_changed_apart_lose_nothing(tmp: string)
  Poll.run(function()
    for _, theirs in ipairs({ true, false }) do
      local it = server()
      local at = tmp .. "/" .. tostring(theirs)
      local mac, phone = device(it, at, "mac"), device(it, at, "phone")
      assert(mac.files:write("same.txt", "same", nil, false, 1))
      assert(mac.files:write("both.txt", "first", nil, false, 1))
      assert(Stored.begin(mac, INVITE, ONE))
      assert(Stored.open(phone, ONE, "before"))
      assert(phone.files:write("both.txt", "of the phone"))
      assert(phone.files:write("phone.txt", "new"))
      assert(Stored.save(phone, false))
      assert(mac.files:write("both.txt", "of the mac"))
      local saved = assert(Stored.save(mac, false))
      assert(not saved.saved and saved.newer ~= nil)
      assert(#assert(Stored.settle(mac, theirs, "aside")).paths == (if theirs then 1 else 2 end))
      assert(text(mac, "both.txt") == (if theirs then "of the phone" else "of the mac" end) and text(mac, "aside/both.txt") == (if theirs then "of the mac" else "of the phone" end))
      assert(text(mac, "aside/same.txt") == "none" and text(mac, "same.txt") == "same")
      assert(assert(Stored.save(mac, false)).saved)
      assert(assert(Stored.look(phone)).newer ~= nil)
      assert(#assert(Stored.settle(phone, true, "before")).paths == 0)
      assert(text(phone, "both.txt") == text(mac, "both.txt") and text(phone, "aside/both.txt") == text(mac, "aside/both.txt"))
    end
  end)
end

local function test_a_lost_answer_is_no_other_device(tmp: string)
  Poll.run(function()
    local it = server()
    local mac = device(it, tmp, "mac")
    assert(Stored.begin(mac, INVITE, ONE))
    assert(mac.files:write("a.txt", "one"))
    it.lose = true
    assert(Stored.save(mac, false) == nil)
    assert(assert(Stored.look(mac)).newer == nil)
    assert(mac.files:write("a.txt", "two"))
    it.lose = true
    assert(Stored.save(mac, false) == nil)
    -- And it changed again meanwhile.
    assert(mac.files:write("a.txt", "three"))
    assert(assert(Stored.save(mac, false)).saved)
    assert(desk(it).held[1]!.number == 4)
    assert(not assert(Stored.save(mac, false)).saved)
    -- A begin that was cut off goes on.
    it = server()
    local other = device(it, tmp, "other")
    it.lose = true
    assert(Stored.begin(other, INVITE, ONE) == nil)
    assert(Stored.begin(other, INVITE, ONE))
    assert(assert(Stored.find(device(it, tmp, "phone"), ONE)).number == desk(it).held[1]!.number)
  end)
end

local function test_a_server_that_lies_is_found_out(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    assert(Stored.begin(mac, INVITE, ONE))
    assert(mac.files:write("a.txt", "one"))
    assert(Stored.save(mac, false))
    local box = desk(it)
    local held = box.held
    local function refused(what: string, says: string, held_now: mut {Held})
      box.held = held_now
      local got, why = Stored.look(mac)
      assert(got == nil and why.message:find(says, 1, true) ~= nil, what)
    end
    -- An old one under a new number.
    refused("a renumbered save", "not what was saved", { { number = 3, pieces = held[2]!.pieces } })
    -- One that went back is no news to take unasked, and one that lost all gets all again.
    box.held = { held[2]! }
    local news = assert(Stored.look(mac))
    assert(news.newer ~= nil and news.changed and news.apart)
    box.held = held
    for name, body in pairs(box.pieces) do
      box.pieces[name] = body:sub(1, -2) .. string.char(body:byte(-1)! ~ 1)
    end
    assert(phone.files:write("mine.txt", "stays"))
    local got, why = Stored.open(phone, ONE, "before")
    assert(got == nil and why.message:find("not what was saved", 1, true) ~= nil, why!.message)
    assert(text(phone, "mine.txt") == "stays" and not phone:on())
  end)
end

local function test_who_may_begin_and_what_ends(tmp: string)
  Poll.run(function()
    local it = server()
    it.ahead = 7200000
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    local got, why = Stored.begin(mac, "a guess", ONE)
    assert(got == nil and why.message:find("no such invite", 1, true) ~= nil and not mac:on(), why!.message)
    assert(Stored.begin(mac, INVITE, ONE))
    -- The passkey of one desktop makes no other.
    got, why = Stored.begin(phone, INVITE, ONE)
    assert(got == nil and why.message:find("cosmic desktop store open", 1, true) ~= nil, why!.message)
    -- A second passkey opens the same one.
    assert(Stored.door(mac, OTHER))
    assert(Stored.open(phone, OTHER, "before"))
    assert(Stored.finish(mac))
    assert(not mac:on() and mac.keys:kept("store.key") == "")
    assert(phone.files:write("a.txt", "one"))
    local saved, ended = Stored.save(phone, false)
    assert(saved == nil and tostring(ended):find("was deleted", 1, true) ~= nil and not phone:on())
    -- The same passkey may store again.
    assert(Stored.begin(mac, INVITE, ONE))
    assert(Stored.find(phone, ONE))
    -- To leave the tailnet is not to leave the store.
    assert(mac.keys:forget())
    assert(mac:on())
  end)
end

--- What `cosmic desktop store` with `words` says to `person` at the end, or why it did not go; and what the page did for it.
local function talked(on: Stored.Store, words: {string}, person: TalkFixture.Person, written?: string): string, string
  local played = TalkFixture.play(person)
  local said = Verbs.run({ "desktop", "store", table.unpack(words) }, function(read: verb_spec.Read): (string) | (nil, Failure)
    return StoreCommand.run(on, { read = read, talk = played.talk, stamp = "2026-01-02-0304", written = written }, "", false)
  end)
  return said.out .. said.why, table.concat(played.did, "|")
end

local function test_a_desktop_is_stored_and_opened_by_a_talk(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    local said, did = talked(mac, {}, {})
    assert(said:find("store      off\n", 1, true) ~= nil and did == "")
    assert(talked(mac, { "on", "--help" }, {}):find("cosmic desktop store on", 1, true) ~= nil)
    -- What is given up on the way stores nothing.
    said, did = talked(mac, { "on" }, {})
    assert(said == "stopped" and did == "ask hidden Invite code: " and not mac:on(), did)
    assert(talked(mac, { "on" }, { typed = { "" } }):find("nothing was stored", 1, true) ~= nil)
    -- The code of a link is asked for nowhere.
    said, did = talked(mac, { "on" }, { refuses = { passkey = "refused" } }, INVITE)
    assert(said == "refused" and did:find("Invite code", 1, true) == nil and not mac:on(), did)
    said, did = talked(mac, { "on" }, { typed = { INVITE }, refuses = { passkey = "refused" } })
    assert(said == "refused" and did:find('locks this desktop too. A lost passkey means lost files.\n|passkey {"which":"own"}', 1, true) ~= nil and not mac:on(), did)
    assert(talked(mac, { "on" }, { typed = { INVITE }, secret = ONE }):find("^Stored") ~= nil)
    assert(talked(mac, { "on" }, {}) == "store: this desktop is stored already")
    local stands = talked(mac, {}, {})
    assert(stands:find("saved      noon\nchanges    none\n", 1, true) ~= nil, stands)
    assert(stands:find("passkey    one with no name: `cosmic desktop unlock`, then", 1, true) ~= nil)
    assert(mac.files:write("new.txt", "x"))
    assert(talked(mac, {}, {}):find("noon\nchanges    not saved yet\n", 1, true) ~= nil)
    -- It names the passkey that has a door, not the one that locks this device; and only a title that the page made.
    local title = "cosmic k7f2, 2026-01-02 03:04:05, Mac"
    assert(Stored.called(mac, title))
    assert(talked(mac, {}, {}):find("passkey    " .. title .. "\n", 1, true) ~= nil)
    assert(Stored.due(mac))
    -- The next one gets no door yet, so the one before it is still the one to use.
    it.only = 0
    assert(Stored.door(mac, OTHER) == nil)
    it.only = nil
    local due = talked(mac, {}, {})
    assert(due:find("passkey    " .. title .. "; ", 1, true) ~= nil and due:find("does not open the stored one yet", 1, true) ~= nil)
    assert(talked(mac, { "on" }, { secret = OTHER, locked = true, title = "cosmic k7f2, 2026-01-02 03:04:06, Mac" }) == "The passkey opens the stored desktop.\n")
    assert(talked(mac, {}, {}):find("03:04:06, Mac", 1, true) ~= nil)
    for _, odd in ipairs({ "", "cosmic", title .. "\27[2J", title .. "\n" }) do
      assert(Stored.called(mac, odd))
      assert(mac.keys:kept("store.title") == "")
    end
    said, did = talked(phone, { "open" }, {})
    assert(said:find("https://use.cosmic.as/#open", 1, true) ~= nil and did == "")
    said, did = talked(phone, { "open", "--here" }, { refuses = { idle = "an agent works in a chat: stop it first" } })
    assert(said:find("an agent works", 1, true) ~= nil and did == "idle {}", "nothing is asked where it could not come")
    said, did = talked(phone, { "open", "--here" }, { typed = { "no" }, secret = ONE })
    assert(said == "store: nothing was changed" and not phone:on() and did:find('passkey {"which":"any"}', 1, true) ~= nil and did:find("replace", 1, true) == nil, did)
    -- From the yes on nothing cuts it off, and the key that comes with it is sealed before.
    said, did = talked(phone, { "open", "--here" }, { typed = { "yes" }, secret = ONE, refuses = { seal = "no lock" } })
    assert(said == "no lock" and not phone:on())
    said, did = talked(phone, { "open", "--here" }, { typed = { "yes" }, secret = ONE, title = title })
    assert(said == "" and did:find("|ask by hand Open the desktop saved at noon in the place of this one%?.* %[y/n%] |replace {}|seal {}|reload {}") ~= nil, did)
    assert(phone:on() and phone.keys:kept("store.title") == title)
    -- A desktop has the same id on each device.
    local id = assert(Carry.id(mac.keys))
    assert(#id == 4 and assert(Carry.id(phone.keys)) == id and talked(phone, {}, {}):find("^desktop    " .. id .. "\nstore      on\n") ~= nil)
    -- One that was stored before it had an id gets the same on both.
    for _, one in ipairs({ mac, phone }) do
      assert(one.keys:write("secret.id", ""))
    end
    assert(assert(Carry.id(mac.keys)) == assert(Carry.id(phone.keys)))
    assert(talked(phone, { "off" }, { typed = { "no" } }) == "store: nothing was deleted" and phone:on())
    assert(talked(phone, { "off" }, { typed = { "yes" } }):find("^Deleted") ~= nil and not phone:on())
    assert(talked(phone, { "off" }, {}) == "store: this desktop is not stored")
    for _, words in ipairs({ { "away" }, { "on", "now" }, { "open", "--here", "now" }, { "save", "--here" } }) do
      assert(talked(phone, words, {}) ~= "" and not phone:on())
    end
  end)
end

local function test_the_owner_invites(tmp: string)
  Poll.run(function()
    local it = server()
    local mac = device(it, tmp, "mac")
    local function run(words: {string}, typed?: string): string
      return (talked(mac, words, { typed = if typed ~= nil then { typed } else {} end }))
    end
    local function refused(what: string, words: {string})
      assert(run(words):find(what, 1, true) ~= nil, run(words))
    end
    refused("is not stored", { "invites" })
    assert(Stored.begin(mac, INVITE, ONE))
    assert(run({ "invites" }) == "")
    -- The server has what the code's hash is, and not the code.
    local link = run({ "invite", "sam" })
    local code = link:match("https://use%.cosmic%.as/#invite=([a-z2-9]+)\n$")
    assert(code ~= nil and #code == 25 and it.invites["sam"]!.hash == Hash.hex_sha256(code))
    for _, body in ipairs(it.seen) do
      assert(body:find(code, 1, true) == nil)
    end
    assert(run({ "invite", "kim-2" }) ~= link)
    local _, told = talked(mac, { "invite", "kim-2" }, {})
    assert(told == 'warn {"text":"cosmic: desktop: store: the last link for kim-2 no longer works\\n"}', told)
    it.invites["sam"]!.size = 1250000
    assert(run({ "invites" }) == "kim-2  not used yet, ends in 2 hours\nsam    1.2 MB, saved 3 minutes ago\n", run({ "invites" }))
    -- One that nobody used goes at once, and one with a desktop once the person says so.
    assert(run({ "invite", "--drop", "kim-2" }) == "Removed kim-2.\n" and it.invites["kim-2"] == nil)
    local said, did = talked(mac, { "invite", "sam", "--drop" }, {})
    assert(said == "stopped" and did == "ask by hand Delete the desktop that sam stored (1.2 MB, saved 3 minutes ago)? [y/n] " and it.invites["sam"] ~= nil, did)
    assert(run({ "invite", "sam", "--drop" }, "no") == "store: nothing was deleted" and it.invites["sam"] ~= nil)
    assert(run({ "invite", "sam", "--drop" }, "yes") == "Removed sam.\n" and it.invites["sam"] == nil)
    refused("no such invite", { "invite", "sam", "--drop" })
    for _, words in ipairs({ { "invite" }, { "invite", "Sam" }, { "invite", "a/b" }, { "invite", ("a"):rep(41) } }) do
      refused("takes a name", words)
    end
    refused("takes one word", { "invite", "sam", "kim" })
    it.guest = true
    refused("only the owner", { "invite", "sam" })
  end)
end

local function test_feedback_is_for_the_owner_alone(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone, sam = device(it, tmp, "mac"), device(it, tmp, "phone"), device(it, tmp, "sam")
    local function run(on: Stored.Store, words: {string}, typed?: {string}, written?: string): string, string
      it.guest = on == sam
      local played = TalkFixture.play({ typed = typed })
      local said = Verbs.run({ "desktop", "feedback", table.unpack(words) }, function(read: verb_spec.Read): (string) | (nil, Failure)
        return Feedback.run(on, { line = read.line, talk = played.talk, written = written, about = "cosmic 1, a browser" })
      end)
      return said.out .. said.why, table.concat(played.did, "|")
    end
    local function news(on: Stored.Store): string
      it.guest = on == sam
      return assert(Feedback.news(on))
    end
    local function refused(what: string, on: Stored.Store, words: {string}, written?: string)
      local said = run(on, words, nil, written)
      assert(said:find(what, 1, true) ~= nil, said)
    end
    refused("not stored", sam, {})
    assert(news(sam) == "")
    assert(Stored.begin(mac, INVITE, ONE))
    assert(Stored.open(phone, ONE, "before"))
    assert(Stored.begin(sam, INVITE, OTHER))
    -- Nothing seals to an owner who never looked.
    refused("cannot receive any yet", sam, { "hello" })
    assert(news(mac) == "" and it.hears ~= nil)
    -- It shows what goes, and sends it after a yes.
    local said, did = run(sam, {})
    assert(said == "stopped" and did == "ask words Feedback: ", did)
    assert(run(sam, {}, { " " }) == "nothing was sent")
    said, did = run(sam, {}, { "it broke\27[2J", "no" })
    assert(said == "nothing was sent" and it.told == 0 and did:find("it broke\\x1B[2J\n\ncosmic 1, a browser", 1, true) ~= nil, did)
    assert(run(sam, {}, { "it broke\27[2J", "yes" }):find("^Sent") ~= nil)
    said, did = run(sam, { "all", "good" }, { "s" })
    assert(said:find("^Sent") ~= nil and it.told == 2 and did:find("^say This is sent.*all good\n\ncosmic 1, a browser") ~= nil, did)
    refused("too long", sam, {}, ("a"):rep(200000))
    for _, body in ipairs(it.seen) do
      assert(body:find("broke", 1, true) == nil and body:find("a browser", 1, true) == nil)
    end
    -- Each device of the owner reads it, and what it holds moves no terminal.
    assert(news(phone):find("^2 new") ~= nil and news(sam) == "")
    assert(run(phone, {}):find("^   1  sam, 3 minutes ago\n   2  sam") ~= nil)
    assert(news(phone) == "")
    local whole = run(mac, { "1" })
    assert(whole:find("1  sam, 3 minutes ago", 1, true) ~= nil and whole:find("\n> it broke\\x1B[2J\n> \n> cosmic 1, a browser\n", 1, true) ~= nil, whole)
    assert(run(mac, { "2" }):find("> all good\n$") ~= nil)
    assert(run(mac, { "1", "--done" }) == "Deleted.\n")
    refused("no such feedback", mac, { "1" })
    refused("gives one number", mac, { "good", "--done" })
    refused("gives one number", mac, { "0" })
    it.feedback[2] = it.feedback[2]!:sub(1, -2) .. string.char(it.feedback[2]!:byte(-1)! ~ 1)
    refused("not sealed for this desktop", mac, { "2" })
    -- What the page sends for the owner comes to them too, also where the server has no key of theirs yet.
    it.hears = nil
    assert(run(mac, {}, nil, "my own"):find("^Sent") ~= nil)
    assert(run(mac, { "3" }):find("> my own\n$") ~= nil)
    -- So do their words in a terminal, after a yes, and they are no news to them.
    assert(run(mac, { "note", "this" }, { "no" }) == "nothing was sent" and it.told == 3)
    said, did = run(mac, { "note", "2", "this" }, { "yes" })
    assert(said:find("^Sent") ~= nil and did:find("^say This is sent.*note 2 this\n\ncosmic 1, a browser") ~= nil, did)
    assert(run(mac, { "bug" }, { "s" }):find("^Sent") ~= nil)
    assert(news(phone) == "" and run(phone, {}):find("\n   4  you, 3 minutes ago\n   5  you, 3 minutes ago\n$") ~= nil)
    assert(run(phone, { "4" }):find("4  you, 3 minutes ago.*> note 2 this\n") ~= nil)
  end)
end

local function test_who_asks_is_invited(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, sam = device(it, tmp, "mac"), device(it, tmp, "sam")
    local function read(words: {string}): Verbs.Said
      return Verbs.run({ "desktop", "feedback", table.unpack(words) }, function(line: verb_spec.Read): (string) | (nil, Failure)
        return Feedback.run(mac, { line = line.line, talk = TalkFixture.play({}).talk, about = "" })
      end)
    end
    assert(talked(sam, { "ask" }, {}):find("cannot be asked yet", 1, true) ~= nil)
    assert(Stored.begin(mac, INVITE, ONE))
    assert(Feedback.news(mac) == "")
    local said, did = talked(sam, { "ask" }, {})
    assert(said == "stopped" and did == "ask words Who are you, and what do you want to keep here? ", did)
    said, did = talked(sam, { "ask" }, { typed = { "I am sam", "no" } })
    assert(said == "nothing was sent" and did:find("I am sam", 1, true) ~= nil and it.wish == nil and Feedback.granted(sam) == "")
    assert(talked(sam, { "ask" }, { typed = { "I am sam", "yes" } }):find("^Sent") ~= nil and it.wish ~= nil)
    for _, body in ipairs(it.seen) do
      assert(body:find("I am sam", 1, true) == nil)
    end
    assert(talked(sam, { "ask" }, {}):find("no answer yet", 1, true) ~= nil and Feedback.granted(sam) == "")
    assert(talked(sam, { "on" }, {}) == "stopped" and Feedback.news(sam) == "")
    assert(read({ "1", "--invite", "Sam" }).status == 2)
    -- The owner reads it and says yes; then the desktop has its code, which nobody sent.
    assert(read({ "1" }).out:find("> I am sam\n$") ~= nil)
    assert(read({ "1", "--invite", "sam" }).out:find("^Invited") ~= nil)
    local code = assert(Feedback.granted(sam))
    assert(#code == 25 and Hash.hex_sha256(code) == it.wish)
    for _, body in ipairs(it.seen) do
      assert(body:find(code, 1, true) == nil)
    end
    assert(assert(Feedback.news(sam)):find("^You are invited") ~= nil)
    assert(talked(sam, { "ask" }, {}):find("^You are invited") ~= nil)
    -- An invite that serves no more is none, and one may ask again.
    it.wish, it.yes = nil, false
    said, did = talked(sam, { "on" }, {})
    assert(did == "ask hidden Invite code: ", did)
    assert(talked(sam, { "ask" }, { typed = { "me again", "yes" } }):find("^Sent") ~= nil)
    assert(it.wish ~= nil and it.wish ~= Hash.hex_sha256(code) and #it.askers == 2 and it.askers[1] ~= it.askers[2])
    it.yes = true
    assert(assert(Feedback.granted(sam)) ~= code)
    -- The invite that the owner gave is asked for by nobody.
    said, did = talked(sam, { "on" }, { secret = OTHER })
    assert(said:find("^Stored") ~= nil and did:find("ask ", 1, true) == nil and sam:on() and Feedback.granted(sam) == "", did)
    assert(talked(sam, { "ask" }, {}) == "store: this desktop is stored already")
  end)
end

--- A desktop on two devices, with `write` done on the first one before.
local function pair(it: Server, at: string, write: function(mac: Stored.Store)): (Stored.Store, Stored.Store)
  local mac, phone = device(it, at, "mac"), device(it, at, "phone")
  write(mac)
  assert(Stored.begin(mac, INVITE, ONE))
  assert(Stored.open(phone, ONE, "before"))
  assert(Stored.save(phone, false))
  return mac, phone
end

--- Whether some file of `of` is `body`.
local function has(of: Stored.Store, body: string): boolean
  for _, file in ipairs(assert(of.files:list())) do
    if text(of, file.path) == body then return true end
  end
  return false
end

local function test_a_file_is_kept_however_old_it_is(tmp: string)
  Poll.run(function()
    -- Set aside as the phone opened the desktop, and older than all saves.
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    assert(phone.files:write("thesis.txt", "a thesis", nil, false, 1000))
    assert(mac.files:write("a.txt", "one", nil, false, 1000))
    assert(Stored.begin(mac, INVITE, ONE))
    assert(Stored.open(phone, ONE, "before"))
    assert(Stored.save(phone, false))
    assert(mac.files:write("a.txt", "two"))
    assert(assert(Stored.save(mac, false)).newer ~= nil)
    assert(assert(Stored.settle(mac, false, "elsewhere")).paths[1] == "elsewhere/before/thesis.txt")
    -- What this one had goes on, and the phone saves before it does.
    assert(phone.files:write("b.txt", "of the phone"))
    assert(Stored.save(phone, false))
    assert(assert(Stored.save(mac, false)).newer ~= nil)
    assert(Stored.settle(mac, true, "before"))
    assert(has(mac, "two") and has(mac, "a thesis") and has(mac, "of the phone"))
    assert(Stored.save(mac, false))
    assert(Stored.settle(phone, true, "before"))
    assert(has(phone, "two") and has(phone, "a thesis") and text(phone, "a.txt") == "one")
    -- A version from before that is back has its old time.
    assert(mac.files:write("a.txt", "of an agent", nil, true, 5000))
    assert(Stored.save(mac, false))
    assert(mac.files:write("a.txt", "one more", nil, false, 2000))
    assert(Stored.settle(phone, true, "before"))
    assert(phone.files:write("c.txt", "c"))
    assert(Stored.save(phone, false))
    assert(Stored.settle(mac, true, "before"))
    assert(has(mac, "one more"))
  end)
end

local function test_a_folder_is_never_written_twice_and_deleted_files_stay_away(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "zero"))
      assert(on.files:write("gone.txt", "gone"))
    end)
    for _, body in ipairs({ "one", "two" }) do
      assert(phone.files:write("a.txt", body))
      assert(Stored.save(phone, false))
      assert(mac.files:write("a.txt", "of the mac " .. body))
      assert(Stored.settle(mac, false, "elsewhere"))
      assert(Stored.save(mac, false))
      assert(phone.files:write("d.txt", body))
      assert(Stored.settle(phone, true, "before"))
      assert(Stored.save(phone, false))
      assert(Stored.settle(mac, true, "before"))
    end
    assert(text(mac, "elsewhere/a.txt") == "one" and text(mac, "elsewhere-2/a.txt") == "two" and text(mac, "before/d.txt") == "one" and text(mac, "before-2/d.txt") == "two")
    -- The mac did not touch it, so its removal is no loss.
    assert(phone.files:save({}, { "gone.txt" }, false))
    assert(Stored.save(phone, false))
    assert(mac.files:write("e.txt", "of the mac"))
    assert(Stored.settle(mac, true, "before"))
    assert(has(mac, "of the mac") and not has(mac, "gone"))
  end)
end

local function test_keys_of_both_stay(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.keys:write_all({ ["secret.notes"] = "old", ["secret.openai"] = "both", ["secret.leaked"] = "a key", ["wireguard.config"] = "of the mac", ["wireguard.token"] = "its token", ["secret.suffix"] = "mac.ts.net" }))
      assert(on.keys:write("tab.control", "https://control.example"))
    end)
    assert(phone.keys:kept("wireguard.token") == "its token" and phone.keys:kept("secret.suffix") == "mac.ts.net")
    assert(phone.keys:write_all({ ["secret.notes"] = "new", ["secret.openai"] = "", ["secret.suffix"] = "phone.ts.net" }))
    assert(Stored.save(phone, false))
    assert(mac.keys:write_all({ ["secret.anthropic"] = "of the mac", ["secret.leaked"] = "" }))
    assert(Stored.settle(mac, true, "before"))
    assert(mac.keys:kept("secret.notes") == "new" and mac.keys:kept("secret.anthropic") == "of the mac" and mac.keys:kept("secret.openai") == "" and mac.keys:kept("secret.leaked") == "" and mac.keys:kept("secret.suffix") == "mac.ts.net")
    assert(assert(Stored.save(mac, false)).saved, "the key that only the mac had goes to the others")
    assert(phone.keys:write("secret.openrouter", "of the phone"))
    assert(Stored.settle(phone, false, "elsewhere"))
    assert(phone.keys:kept("secret.anthropic") == "of the mac" and phone.keys:kept("secret.openrouter") == "of the phone" and phone.keys:kept("secret.notes") == "new")
    -- What renews a sign-in to GitHub serves once, so each device has its own.
    assert(mac.keys:write("secret.github", "of the mac"))
    assert(phone.keys:write("secret.github", "of the phone"))
    assert(phone.keys:write("secret.notes", "newer"))
    assert(Stored.save(phone, false))
    assert(Stored.settle(mac, true, "before"))
    assert(mac.keys:kept("secret.notes") == "newer" and mac.keys:kept("secret.github") == "of the mac")
    -- A tunnel is one thing: none is made of two.
    local other = device(it, tmp, "other")
    assert(other.keys:write_all({ ["wireguard.config"] = "of the other", ["secret.notes"] = "of the other" }))
    assert(Stored.open(other, ONE, "before"))
    assert(other.keys:kept("wireguard.config") == "of the other" and other.keys:kept("wireguard.token") == "" and other.keys:kept("secret.notes") == "newer" and other.keys:kept("secret.github") == "")
  end)
end

local function test_what_is_typed_and_not_saved_is_kept(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(phone.files:write("b.txt", "b"))
    assert(Stored.save(phone, false))
    assert(mac.keys:write("secret.desk", assert(Json.encode({ all = Json.array({ { key = "edit a.txt", draft = "half a word" } }) }))))
    local news = assert(Stored.look(mac))
    assert(news.newer ~= nil and news.changed)
    assert(Stored.settle(mac, true, "before"))
    assert(text(mac, "before/a.txt.unsaved") == "half a word")
  end)
end

local function test_a_store_that_went_back_loses_nothing(tmp: string)
  Poll.run(function()
    for _, theirs in ipairs({ true, false }) do
      for more = 1, 3 do
        local it = server()
        local mac, phone = pair(it, tmp .. "/" .. tostring(theirs) .. tostring(more), function(on: Stored.Store)
          assert(on.files:write("a.txt", "one"))
        end)
        assert(Stored.settle(mac, true, "before"))
        local first = desk(it).held
        local all: mut {string: string} = {}
        for name, body in pairs(desk(it).pieces) do
          all[name] = body
        end
        assert(mac.files:write("mac.txt", "of the mac"))
        assert(assert(Stored.save(mac, false)).saved)
        desk(it).held = first
        for name, body in pairs(all) do
          desk(it).pieces[name] = body
        end
        assert(mac.files:write("mac2.txt", "of the mac too"))
        local early = assert(Stored.save(mac, false))
        assert(not early.saved and early.newer ~= nil, "it went back, and nothing is written over it")
        for i = 1, more do
          assert(phone.files:write("phone.txt", "of the phone " .. tostring(i)))
          assert(assert(Stored.save(phone, false)).saved)
        end
        local news = assert(Stored.look(mac))
        assert(news.newer ~= nil and news.changed and news.apart)
        assert(not assert(Stored.save(mac, false)).saved)
        assert(Stored.settle(mac, theirs, "aside"))
        assert(assert(Stored.save(mac, false)).saved)
        for _, body in ipairs({ "of the mac", "of the mac too", "of the phone " .. tostring(more) }) do
          assert(has(mac, body), body)
        end
        news = assert(Stored.look(phone))
        assert(news.newer ~= nil and not news.apart and not news.changed)
        assert(Stored.settle(phone, true, "before"))
        assert(has(phone, "of the mac") and has(phone, "of the phone " .. tostring(more)))
        -- And one that has nothing gets it again.
        desk(it).held, desk(it).pieces = {}, {}
        assert(phone.files:write("b.txt", "b"))
        assert(assert(Stored.save(phone, false)).saved)
        assert(#desk(it).held == 1)
      end
    end
  end)
end

local function test_what_an_agent_wrote_over_is_kept(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(phone.files:write("b.txt", "b"))
    assert(Stored.save(phone, false))
    assert(mac.files:write("a.txt", "of the person"))
    assert(mac.files:save({ { path = "a.txt", body = function(): (string) | (nil, Failure)
      return "of the agent"
    end } }, {}, true))
    assert(Stored.settle(mac, true, "before"))
    assert(has(mac, "of the person") and has(mac, "of the agent"))
  end)
end

local function test_a_hand_over_with_an_open_editor_leaves_nothing_behind(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(Stored.settle(mac, true, "before"))
    local here, there = mac, phone
    for i = 1, 4 do
      assert(here.keys:write("secret.desk", assert(Json.encode({ all = Json.array({ { key = "edit a.txt", draft = "words " .. tostring(i) } }) }))))
      assert(assert(Stored.save(here, false)).saved)
      local news = assert(Stored.look(there))
      assert(news.newer ~= nil and not news.changed)
      assert(#assert(Stored.settle(there, true, "before")).paths == 0)
      assert(not assert(Stored.save(there, false)).saved)
      here, there = there, here
    end
  end)
end

local function test_a_begin_that_was_cut_off_keeps_what_others_have(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    assert(Stored.begin(mac, INVITE, ONE))
    -- As where the tab ended once the door was there.
    assert(mac.keys:write("store.due", "yes"))
    assert(Stored.open(phone, ONE, "before"))
    assert(phone.files:write("b.txt", "b"))
    assert(Stored.save(phone, false))
    assert(Stored.open(mac, OTHER, "before") == nil and not desk(it).gone)
    assert(Stored.door(mac, ONE))
    assert(mac.keys:kept("store.due") == "" and assert(Stored.look(mac)).newer ~= nil)
  end)
end

local function test_a_key_that_gives_way_is_kept(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.keys:write("secret.openrouter", "old"))
    end)
    assert(Stored.settle(mac, true, "before"))
    local first = desk(it).held
    local all: mut {string: string} = {}
    for name, body in pairs(desk(it).pieces) do
      all[name] = body
    end
    assert(mac.keys:write("secret.openrouter", "new of mac"))
    assert(assert(Stored.save(mac, false)).saved)
    desk(it).held = first
    for name, body in pairs(all) do
      desk(it).pieces[name] = body
    end
    assert(#assert(Stored.settle(mac, true, "before")).services == 1)
    assert(phone.keys:kept("secret.openrouter") == "old" and mac.keys:kept("secret.openrouter") == "old" and mac.keys:kept("secret.openrouter.other") == "new of mac")
    local said = assert(Stored.said(mac, true))
    assert(said:find("cosmic desktop store key openrouter", 1, true) ~= nil and assert(Stored.said(mac, false)) == said and assert(Stored.said(mac, false)) == "")
    -- The other device has it too, and each of three keys stays.
    assert(phone.keys:write("secret.openrouter", "new of phone"))
    assert(assert(Stored.save(mac, false)).saved)
    assert(Stored.settle(phone, false, "elsewhere"))
    assert(assert(Stored.save(phone, false)).saved)
    assert(Stored.settle(mac, true, "before"))
    assert(mac.keys:kept("secret.openrouter") == "new of phone" and mac.keys:kept("secret.openrouter.other") == "new of mac", mac.keys:kept("secret.openrouter.other"))
  end)
end

local function test_a_lost_answer_and_a_save_after_it_ask_nothing(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(Stored.settle(mac, true, "before"))
    assert(mac.files:write("a.txt", "two"))
    it.lose = true
    assert(Stored.save(mac, false) == nil)
    assert(#assert(Stored.settle(phone, true, "before")).paths == 0)
    assert(phone.files:write("a.txt", "three"))
    assert(assert(Stored.save(phone, false)).saved)
    local news = assert(Stored.look(mac))
    local changed = news.changed
    local aside = assert(Stored.settle(mac, true, "before"))
    assert(not changed and #aside.paths == 0, "QUESTION " .. tostring(changed) .. " paths " .. tostring(#aside.paths) .. " " .. tostring(aside.paths[1]))
  end)
end

local function test_a_begin_with_no_door_yet_says_so(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    -- The tab ends as store.due is to be written.
    assert(mac.keys.db:exec("CREATE TRIGGER cut BEFORE INSERT ON keep WHEN NEW.name = 'store.due' AND EXISTS (SELECT 1 FROM keep WHERE name = 'store.on') BEGIN SELECT RAISE(ABORT, 'cut'); END"))
    assert(Stored.begin(mac, INVITE, ONE) == nil)
    assert(mac.keys.db:exec("DROP TRIGGER cut"))
    if mac:on() then
      assert(mac.keys:kept("store.due") ~= "")
    else
      assert(Stored.begin(mac, INVITE, ONE))
    end
    assert(Stored.door(mac, ONE))
    assert(Stored.find(phone, ONE))
  end)
end

local function test_what_is_here_goes_on_while_the_store_is_asked(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(phone.files:write("p.txt", "p"))
    assert(assert(Stored.save(phone, false)).saved)
    local slow: mut {Stored.Store} = {}
    local stopped: mut {boolean} = {}
    slow[1] = Stored.of(mac.keys, mac.files, mac.dir, mac.work, ORIGIN, function(method: string, url: string, headers: {string: string}, body: string): (Stored.Reply) | (nil, Failure)
      if #stopped == 0 then
        stopped[1] = Stored.stay(slow[1]!)
      end
      return served(it, method, url, headers, body)
    end)
    local got = Stored.settle(slow[1]!, true, "before")
    assert(got == nil and stopped[1] == true, "SETTLED " .. tostring(got ~= nil) .. " STOPPED " .. tostring(stopped[1]))
    assert(phone:on())
  end)
end

local function test_a_key_that_gave_way_elsewhere_is_kept(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.keys:write("secret.openrouter", "old"))
    end)
    assert(Stored.settle(mac, true, "before"))
    local first = desk(it).held
    local all: mut {string: string} = {}
    for name, body in pairs(desk(it).pieces) do
      all[name] = body
    end
    assert(mac.files:write("m.txt", "m"))
    assert(assert(Stored.save(mac, false)).saved)
    desk(it).held = first
    for name, body in pairs(all) do
      desk(it).pieces[name] = body
    end
    assert(phone.keys:write("secret.openrouter", "new of phone"))
    assert(assert(Stored.save(phone, false)).saved)
    assert(assert(Stored.look(mac)).apart)
    assert(Stored.settle(mac, false, "elsewhere"))
    assert(assert(Stored.save(mac, false)).saved)
    local news = assert(Stored.look(phone))
    assert(news.newer ~= nil and not news.changed)
    assert(Stored.settle(phone, true, "before"))
    assert(phone.keys:kept("secret.openrouter") == "old" and phone.keys:kept("secret.openrouter.other") == "new of phone")
  end)
end

local function test_a_store_that_loses_pieces_is_left_alone(tmp: string)
  Poll.run(function()
    local it = server()
    local mac = device(it, tmp, "mac")
    assert(mac.files:write("a.txt", "one"))
    local parts: mut {string} = {}
    for j = 1, 300 do
      parts[j] = Hash.hkdf("sha512", "seed", "", tostring(j), 16000)
    end
    assert(mac.files:write("big", table.concat(parts), nil, false, 1))
    assert(Stored.begin(mac, INVITE, ONE))
    assert(mac.files:write("a.txt", "two"))
    it.says = answer(400, { why = "a piece is not here" })
    assert(Stored.save(mac, false) == nil)
    local was = it.sent
    assert(Stored.save(mac, false) == nil)
    assert(it.sent == was)
  end)
end

local function test_a_store_without_the_desktop_says_what_helps(tmp: string)
  Poll.run(function()
    local it = server()
    local mac = device(it, tmp, "mac")
    assert(Stored.begin(mac, INVITE, ONE))
    for name in pairs(it.boxes) do
      it.boxes[name] = nil
    end
    assert(mac.files:write("a.txt", "two"))
    local got, why = Stored.save(mac, true)
    assert(got == nil and why.message:find("cosmic desktop store off", 1, true) ~= nil)
    assert(Stored.finish(mac))
    assert(Stored.begin(mac, INVITE, ONE))
  end)
end

local function test_a_device_that_was_long_away_follows(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(Stored.settle(mac, true, "before"))
    for i = 1, 50 do
      assert(mac.files:write("a.txt", "v" .. tostring(i), nil, false, i))
      assert(assert(Stored.save(mac, false)).saved)
    end
    local news = assert(Stored.look(phone))
    local aside = assert(Stored.settle(phone, true, "before"))
    assert(not news.changed and #aside.paths == 0, "QUESTION AFTER 50 " .. tostring(news.changed) .. " " .. tostring(aside.paths[1]))
  end)
end

local function away(it: Server, on: Stored.Store, always: boolean)
  it.says = answer(503, { why = "away" })
  assert(Stored.save(on, always) == nil)
  it.says = nil
end

local function test_a_save_that_never_came_asks_nothing(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(Stored.settle(mac, true, "before"))
    assert(Stored.settle(phone, true, "before"))
    assert(not assert(Stored.save(mac, false)).saved)
    away(it, mac, true)
    assert(phone.files:write("a.txt", "two"))
    assert(assert(Stored.save(phone, false)).saved)
    local news = assert(Stored.look(mac))
    local aside = assert(Stored.settle(mac, true, "before"))
    assert(not news.changed and not news.apart and #aside.paths == 0)
  end)
end

local function test_what_is_as_it_once_was_is_a_change_too(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.keys:write("secret.openrouter", "K1"))
    end)
    assert(Stored.settle(mac, true, "before"))
    assert(Stored.save(mac, true))
    assert(mac.keys:write("secret.openrouter", "K2"))
    assert(assert(Stored.save(mac, false)).saved)
    assert(Stored.settle(phone, true, "before"))
    assert(mac.keys:write("secret.openrouter", "K1"))
    away(it, mac, false)
    for i = 1, 2 do
      assert(phone.files:write("p.txt", "p" .. tostring(i)))
      assert(assert(Stored.save(phone, false)).saved)
    end
    local news = assert(Stored.look(mac))
    assert(Stored.settle(mac, true, "before"))
    assert(news.changed and mac.keys:kept("secret.openrouter") == "K1")
  end)
end

local function test_a_door_to_a_lost_desktop_goes(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    assert(Stored.begin(mac, INVITE, ONE))
    for name, box in pairs(it.boxes) do
      if box.kind == "desk" then it.boxes[name] = nil end
    end
    assert(Stored.begin(phone, INVITE, ONE))
    assert(phone:on())
  end)
end

local function test_what_was_put_aside_is_told_after_a_cut(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.keys:write("secret.openrouter", "old"))
    end)
    assert(Stored.settle(mac, true, "before"))
    assert(phone.keys:write("secret.openrouter", "P"))
    assert(phone.files:write("x.txt", "x"))
    assert(Stored.save(phone, false))
    assert(mac.keys:write("secret.openrouter", "M"))
    assert(mac.files:write("m.txt", "m"))
    assert(mac.keys.db:exec("CREATE TRIGGER cut BEFORE INSERT ON keep WHEN NEW.name = 'store.said' BEGIN SELECT RAISE(ABORT, 'cut'); END"))
    assert(Stored.settle(mac, true, "before") == nil)
    assert(mac.keys.db:exec("DROP TRIGGER cut"))
    assert(Stored.settle(mac, true, "again"))
    assert(mac.keys:kept("secret.openrouter") == "P" and mac.keys:kept("secret.openrouter.other") == "M")
    assert(assert(Stored.said(mac, true)):find("desktop store key openrouter", 1, true) ~= nil)
  end)
end

local function test_what_programs_keep_to_be_faster_is_no_change(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = pair(it, tmp, function(on: Stored.Store)
      assert(on.files:write("a.txt", "one"))
    end)
    assert(Stored.settle(mac, true, "before"))
    assert(mac.files:write(".cache/cosmic/x.lua", "of the mac"))
    assert(not assert(Stored.save(mac, false)).saved)
    assert(phone.files:write(".cache/cosmic/y.lua", "of the phone"))
    assert(phone.files:write("a.txt", "two"))
    assert(assert(Stored.save(phone, false)).saved)
    assert(not assert(Stored.look(mac)).changed)
    assert(#assert(Stored.settle(mac, true, "before")).paths == 0)
    assert(has(mac, "two") and has(mac, "of the mac") and not has(mac, "of the phone"))
  end)
end

local function test_a_save_goes_on_and_waits_as_it_is_told(tmp: string)
  Poll.run(function()
    local it = server()
    local mac = device(it, tmp, "mac")
    for i = 1, 4 do
      local parts: mut {string} = {}
      for j = 1, 100 do
        parts[j] = Hash.hkdf("sha512", "seed", "", tostring(i) .. "/" .. tostring(j), 16000)
      end
      assert(mac.files:write("big" .. tostring(i), table.concat(parts)))
    end
    -- The network takes two pieces each time.
    local tries = 0
    repeat
      it.only = 2
      tries = tries + 1
      local ok = Stored.begin(mac, INVITE, ONE)
      if mac:on() then
        it.only = nil
        ok = Stored.door(mac, ONE)
      end
    until ok == true or tries == 9
    it.only = nil
    assert(mac:on() and tries < 9)
    it.says = answer(429, { why = "enough", wait = 3600 })
    assert(mac.files:write("a.txt", "one"))
    assert(Stored.save(mac, false) == nil)
    local asked = #it.seen
    assert(Stored.save(mac, false) == nil and #it.seen == asked, "it waits")
    mac.wait = 0
    it.says = answer(413, { why = "that is more than the box may hold" })
    assert(Stored.save(mac, false) == nil)
    asked = #it.seen
    assert(Stored.save(mac, false) == nil and #it.seen == asked, "the same is as large")
    it.says = nil
    assert(mac.files:write("a.txt", "two"))
    assert(assert(Stored.save(mac, false)).saved)
    -- One that is given up changes nothing.
    local phone = device(it, tmp, "phone")
    assert(Stored.open(phone, ONE, "before"))
    assert(mac.files:write("a.txt", "three"))
    assert(Stored.save(mac, false))
    local slow: mut {Stored.Store} = {}
    slow[1] = Stored.of(phone.keys, phone.files, phone.dir, phone.work, ORIGIN, function(method: string, url: string, headers: {string: string}, body: string): (Stored.Reply) | (nil, Failure)
      if url:find("/piece/", 1, true) ~= nil then Stored.stay(slow[1]!) end
      return served(it, method, url, headers, body)
    end)
    assert(Stored.settle(slow[1]!, true, "before") == nil and text(phone, "a.txt") == "two")
    assert(Stored.settle(phone, true, "before") and text(phone, "a.txt") == "three")
  end)
end

local function test_a_store_that_was_begun_can_be_ended(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    assert(Stored.prepare(mac, "a guess") == nil)
    assert(Stored.prepare(mac, INVITE))
    assert(not mac:on())
    assert(Stored.finish(mac))
    assert(desk(it).gone and mac.keys:kept("store.key") == "")
    -- One that was begun with one invite goes on with it, as the server gives a door only where that made the desk.
    assert(Stored.prepare(mac, INVITE))
    assert(Stored.begin(mac, SECOND, ONE))
    for _, box in pairs(it.boxes) do
      assert(box.invite == INVITE)
    end
    assert(Stored.finish(mac))
    -- A passkey that has a desktop leaves no second box.
    assert(Stored.begin(phone, INVITE, OTHER))
    assert(Stored.begin(mac, INVITE, OTHER) == nil)
    assert(mac.keys:kept("store.key") == "")
    local count = 0
    for _, box in pairs(it.boxes) do
      if box.kind == "desk" and not box.gone then count = count + 1 end
    end
    assert(count == 1)
  end)
end
