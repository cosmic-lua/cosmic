--- Holds [`cmd.cosmic.tabos.store`] and [`cmd.cosmic.tabos.store_command`]: a desktop that goes from device to device by way of a server
--- that does here what desktop/store/server.js does, or that lies.
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Home = require("cmd.cosmic.tabos.home")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local StoreCommand = require("cmd.cosmic.tabos.store_command")
local Stored = require("cmd.cosmic.tabos.store")
local Test = require("cosmic.test")

Test.policy{}

local ORIGIN <const>, INVITE <const> = "https://store.example", "an invite"
--- What two passkeys give.
local ONE <const>, OTHER <const> = ("1"):rep(32), ("2"):rep(32)

local record Held
  number: integer
  pieces: {string}
end

--- A box of the server.
local record Box
  kind: string
  mut held: mut {Held}
  pieces: mut {string: string}
  mut gone: boolean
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
end

local function server(): Server
  return { boxes = {}, sent = 0, seen = {}, ahead = 0, lose = false }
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
  if method == "POST" then
    local said = assert(Json.decode_object(body))
    if said["invite"] ~= INVITE then return answer(403, { why = "no such invite" }) end
    if box ~= nil then return answer(409, { why = "that key has or had a box" }) end
    it.boxes[name] = { kind = Json.string_of(said["kind"])!, held = {}, pieces = {}, gone = false }
    return answer(201, {})
  end
  if box == nil then return answer(404, { why = "no such box" }) end
  if box.gone then return answer(410, { why = "the box was deleted" }) end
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
    assert(#assert(Stored.open(phone, ONE, "before/")) == 2)
    assert(text(phone, "notes.md") == "a note" and text(phone, "before/notes.md") == "another note" and text(phone, "before/mine.txt") == "of the phone" and text(phone, "mine.txt") == "none")
    assert(phone:kept("secret.openrouter") == "a key" and phone:kept("_machinekey") == "" and phone:kept("tab.down") == "yes")
    assert(#assert(Fs.list(phone.work)) == 0, "nothing that is open is left behind")
    -- Nothing that the server saw is open.
    for _, body in ipairs(it.seen) do
      for _, secret in ipairs({ "a note", "notes.md", "a key", mac:kept("store.key") }) do
        assert(body:find(secret, 1, true) == nil)
      end
    end
    -- What went in the folder is saved, and the first device takes it.
    assert(Stored.save(phone, false))
    local news = assert(Stored.look(mac))
    assert(news.newer ~= nil and not news.changed)
    assert(#assert(Stored.settle(mac, true, "before/")) == 0)
    assert(text(mac, "before/mine.txt") == "of the phone" and mac:kept("_machinekey") == "the node's" and mac:kept("tab.down") == "")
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
    assert(Stored.open(phone, ONE, "before/"))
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
      assert(Stored.open(phone, ONE, "before/"))
      assert(phone.files:write("both.txt", "of the phone"))
      assert(phone.files:write("phone.txt", "new"))
      assert(Stored.save(phone, false))
      assert(mac.files:write("both.txt", "of the mac"))
      local saved = assert(Stored.save(mac, false))
      assert(not saved.saved and saved.newer ~= nil)
      assert(#assert(Stored.settle(mac, theirs, "aside/")) == (if theirs then 1 else 2 end))
      assert(text(mac, "both.txt") == (if theirs then "of the phone" else "of the mac" end) and text(mac, "aside/both.txt") == (if theirs then "of the mac" else "of the phone" end))
      assert(text(mac, "aside/same.txt") == "none" and text(mac, "same.txt") == "same")
      assert(assert(Stored.save(mac, false)).saved)
      assert(assert(Stored.look(phone)).newer ~= nil)
      assert(#assert(Stored.settle(phone, true, "before/")) == 0)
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
    refused("an old save", "older", { held[2]! })
    refused("nothing", "lost", {})
    -- An old one under a new number.
    refused("a renumbered save", "not what was saved", { { number = 3, pieces = held[2]!.pieces } })
    box.held = held
    for name, body in pairs(box.pieces) do
      box.pieces[name] = body:sub(1, -2) .. string.char(body:byte(-1)! ~ 1)
    end
    assert(phone.files:write("mine.txt", "stays"))
    local got, why = Stored.open(phone, ONE, "before/")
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
    assert(got == nil and why.message:find("cosmic store open", 1, true) ~= nil, why!.message)
    -- A second passkey opens the same one.
    assert(Stored.door(mac, OTHER))
    assert(Stored.open(phone, OTHER, "before/"))
    assert(Stored.finish(mac))
    assert(not mac:on() and mac:kept("store.key") == "")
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

local function test_the_words_ask_for_one_thing_at_a_time(tmp: string)
  Poll.run(function()
    local it = server()
    local mac, phone = device(it, tmp, "mac"), device(it, tmp, "phone")
    local function run(on: Stored.Store, words: {string}, typed?: string, secret?: string, locked?: boolean): StoreCommand.Answer
      return assert(StoreCommand.run(on, { words = words, typed = typed, secret = secret, locked = locked == true, stamp = "2026-01-02-0304" }, "", false))
    end
    assert(run(mac, {}).text:find("this device alone", 1, true) ~= nil)
    assert(run(mac, { "on", "--help" }).text:find("^usage: cosmic store") ~= nil)
    local first = run(mac, { "on" })
    assert(first.question == "Invite code: " and first.hidden == true)
    assert(run(mac, { "on" }, INVITE).passkey == "own")
    assert(run(mac, { "on" }, INVITE, ONE).text:find("^Stored") ~= nil)
    local stands = run(mac, {})
    assert(stands.text:find("{at}", 1, true) ~= nil and stands.at! > 0)
    assert(run(phone, { "open" }).passkey == "any")
    assert(run(phone, { "open" }, nil, ONE).question == "Open it here? Type yes: ")
    assert(run(phone, { "open" }, "no", ONE).text:find("Nothing was changed", 1, true) ~= nil and not phone:on())
    assert(run(phone, { "open" }, "yes", ONE).seal == true and not phone:on())
    assert(run(phone, { "open" }, "yes", ONE, true).reload == true and phone:on())
    assert(run(phone, { "off" }, "no").text:find("Nothing was deleted", 1, true) ~= nil and phone:on())
    assert(run(phone, { "off" }, "yes").text:find("^Deleted") ~= nil and not phone:on())
    local got, why = StoreCommand.run(phone, { words = { "away" }, locked = false, stamp = "" }, "", false)
    assert(got == nil and why.message:find("on, save, open or off", 1, true) ~= nil)
  end)
end
