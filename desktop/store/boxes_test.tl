--- Holds [`desktop.store.boxes`] with less room, and a clock of the test's own.
local Boxes = require("desktop.store.boxes")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local Web = require("cosmic.web")

Test.policy{ loopback = { "127.0.0.1" } }

local OWNER <const>, MINUTE <const>, DAY <const> = "the owner's code", 60000, 86400000
--- What seals feedback, as far as the server knows.
local HEARS <const> = ("ab"):rep(1184)

--- The server, and what a test has it do.
local record It
  dir: string
  limits: Boxes.Limits
  mut client: Web.TestClient
  --- What time it is there.
  mut now: integer
end

local function json(value: Json.Value): string
  return (assert(Json.encode(value)))
end

--- What a test changes in a request that is signed: the time that it names, its host, who signs, and the body that comes.
local record Bent
  time?: integer
  host?: string
  key?: Key.Secret
  body?: string
  peer?: Net.Address
end

local function start(it: It)
  it.client = Web.test_client((assert(Boxes.app{ dir = it.dir, owner = Hash.hex_sha256(OWNER), limits = it.limits, now = function(): integer
    return it.now
  end })))
end

local function server(tmp: string): It
  local it: It = { dir = tmp .. "/store", now = 1800000000000, client = Web.test_client(Web.app{ routes = {} }), limits = {
    owner = { desk = 1, door = 2, bytes = 3 << 19 }, guest = { desk = 1, door = 2, bytes = 1000 },
    unused_ms = 7 * DAY, page = 2, said_day = 2, said_most = 3, asked_day = 3, asked_most = 2, asked_ms = 30 * DAY,
    writes = { desk = 1000, door = 6 }, minute = 1000 } }
  start(it)
  return it
end

local function pair(): Key.Secret
  return Key.generate("ed25519")
end

--- What `by` signs, of a body with that `hash`.
local function authorization(by: Key.Secret, host: string, method: string, path: string, now: integer, hash: string): string
  local time = string.format("%d", now)
  return table.concat({ "Cosmic", time, hash, Codec.hex(by:sign(table.concat({ "cosmic store 1", host, method, path, time, hash, "" }, "\n"))) }, " ")
end

local function ask(it: It, by: Key.Secret, method: string, at?: string, body?: string, bent?: Bent): Web.TestResponse
  local path, how, words = "/1/" .. Codec.hex(by.public.bytes) .. (at or ""), bent or {}, body or ""
  return it.client:request(method, path, { body = how.body or words, peer = how.peer, headers = { Host = "store.example",
    Authorization = authorization(how.key or by, how.host or "store.example", method, path, how.time or it.now, Hash.hex_sha256(words)) } })
end

--- What an answer of `status` said.
local function is(got: Web.TestResponse, status: integer): {string: Json.Value}
  if got.status ~= status then
    error(string.format("%d, not %d: %s", got.status, status, got.body), 2)
  end
  local said, _ = Json.decode_object(got.body)
  return said or {}
end

local function why(got: Web.TestResponse, status: integer, says: string)
  local text = Json.string_of(is(got, status)["why"]) or ""
  if text:find(says, 1, true) == nil then error("not " .. says .. ": " .. text, 2) end
end

local function make(it: It, by: Key.Secret, kind: string, code?: string): Web.TestResponse
  return ask(it, by, "POST", "", json{ invite = code or OWNER, kind = kind })
end

local function put(it: It, by: Key.Secret, body: string): string
  is(ask(it, by, "PUT", "/piece/" .. Hash.hex_sha256(body), body), 201)
  return Hash.hex_sha256(body)
end

local function hold(it: It, by: Key.Secret, number: integer, pieces: {string}): Web.TestResponse
  return ask(it, by, "PUT", "/" .. string.format("%d", number), json{ pieces = pieces })
end

local function invite(it: It, by: Key.Secret, name: string, code: string): Web.TestResponse
  return ask(it, by, "PUT", "/invite/" .. name, json{ hash = Hash.hex_sha256(code) })
end

--- Someone with a desk that `code` makes.
local function desk(it: It, code?: string): Key.Secret
  local by = pair()
  is(make(it, by, "desk", code), 201)
  return by
end

--- The owner's desk, and that of Sam, whom it invited.
local function two(it: It): (Key.Secret, Key.Secret)
  local mine = desk(it)
  is(invite(it, mine, "sam", "code of sam"), 201)
  return mine, desk(it, "code of sam")
end

--- What of `field` each object in the list `name` has, joined.
local function joined(said: {string: Json.Value}, name: string, field: string): string
  local out: mut {string} = {}
  for i, one in ipairs(assert(Json.array_of(said[name]))) do
    out[i] = tostring(assert(Json.object_of(one))[field])
  end
  return table.concat(out, " ")
end

--- The hash of a code and then `words`, as one asks for an invite.
local function asking(it: It, by: Key.Secret, code: string, words: string, bent?: Bent): Web.TestResponse
  return ask(it, by, "POST", "/ask", Hash.hex_sha256(code) .. words, bent)
end

--- Whether who asked waits, and has a yes.
local function answer(it: It, by: Key.Secret): string
  local said = is(ask(it, by, "GET", "/ask"), 200)
  return tostring(said["waits"]) .. " " .. tostring(said["yes"])
end

--- The hash of all that the database has on the disk.
local function kept(it: It): string
  local out: mut {string} = {}
  for _, name in ipairs({ "boxes.db", "boxes.db-wal" }) do
    out[#out + 1] = if assert(Fs.status(it.dir .. "/" .. name)).exists then assert(Fs.read(it.dir .. "/" .. name)) else "none" end
  end
  return Hash.hex_sha256(table.concat(out, "\n"))
end

local function files(it: It): integer
  return #assert(Fs.list(it.dir .. "/pieces"))
end

local function test_only_what_the_key_of_a_box_signed_is_answered(tmp: string)
  local it = server(tmp)
  local mine, other = pair(), pair()
  why(ask(it, mine, "GET"), 404, "no such box")
  why(ask(it, mine, "GET", "", "", { key = other }), 401, "not that of this box")
  why(ask(it, mine, "GET", "", "", { host = "elsewhere.example" }), 401, "not that of this box")
  assert(is(ask(it, mine, "GET", "", "", { time = it.now - 6 * MINUTE }), 401)["now"] == it.now)
  is(ask(it, mine, "GET", "", "", { time = it.now + 6 * MINUTE }), 401)
  is(ask(it, mine, "GET", "", "", { time = it.now - 4 * MINUTE }), 404)
  why(it.client:get("/1/" .. Codec.hex(mine.public.bytes)), 401, "not signed")
  why(ask(it, mine, "POST", "", json{ invite = OWNER, kind = "desk" }, { body = json{ invite = OWNER, kind = "door" } }), 400, "not the one that was signed")
  -- A point that every signature would be good for is no key.
  why(it.client:get("/1/" .. ("00"):rep(32), { headers = { Authorization = "Cosmic " .. tostring(it.now) .. " " .. Hash.hex_sha256("") .. " " .. ("00"):rep(64) } }), 401, "not that of this box")
  why(it.client:get("/1/short"), 404, "no such address")
  why(it.client:get("/"), 404, "no such address")
  why(ask(it, mine, "GET", "/elsewhere/x"), 404, "no such address")
  why(ask(it, mine, "POST", "/invites", "{}"), 405, "no such request")
end

local function test_no_body_is_larger_than_its_request_takes(tmp: string)
  local app = assert(Boxes.app{ dir = tmp .. "/store", owner = Hash.hex_sha256(OWNER) })
  for at, most in pairs({ ["/piece/" .. ("0"):rep(64)] = 1 << 20, ["/1"] = 64 << 10 }) do
    Web.with_server(app, function(client: Web.LoopbackClient)
      local path = "/1/" .. ("0"):rep(64) .. at
      assert(assert(client:request("PUT", path, { body = ("x"):rep(most) })).status == 401)
      -- It says so before any of it came.
      local got = assert(client:raw("PUT " .. path .. " HTTP/1.1\r\nHost: store.example\r\nContent-Length: " .. tostring(most + 1) .. "\r\n\r\n", "PUT"))
      why(got, 413, "")
    end)
  end
end

local function test_a_network_asks_so_often_in_a_minute(tmp: string)
  local it = server(tmp)
  local small: It = { dir = it.dir, now = it.now, client = it.client, limits = { owner = it.limits.owner, guest = it.limits.guest, unused_ms = 1, page = 1, said_day = 1,
    said_most = 1, asked_day = 1, asked_most = 1, asked_ms = 1, writes = it.limits.writes, minute = 2 } }
  start(small)
  local mine = pair()
  is(ask(small, mine, "GET"), 404)
  is(ask(small, mine, "GET"), 404)
  assert(is(ask(small, mine, "GET"), 429)["wait"] == 60)
  is(ask(small, mine, "GET", "", "", { peer = Net.tcp("192.0.2.1", 1) }), 404)
end

local function test_an_invite_makes_so_many_boxes(tmp: string)
  local it = server(tmp)
  local mine = pair()
  why(make(it, mine, "desk", "a guess"), 403, "no such invite")
  why(make(it, mine, "shelf"), 400, "desk or door")
  is(ask(it, mine, "POST", "", "[]"), 400)
  is(make(it, mine, "desk"), 201)
  assert(is(ask(it, mine, "GET"), 200)["kind"] == "desk")
  why(make(it, mine, "desk"), 409, "has or had a box")
  why(make(it, pair(), "desk"), 403, "all the desks")
  is(make(it, pair(), "door"), 201)
  is(make(it, pair(), "door"), 201)
  why(make(it, pair(), "door"), 403, "all the doors")
  -- Those that are gone count too.
  is(ask(it, mine, "DELETE"), 200)
  for _ = 1, 97 do
    is(ask(it, desk(it), "DELETE"), 200)
  end
  why(make(it, pair(), "desk"), 403, "used up")
end

local function test_the_owner_alone_invites(tmp: string)
  local it = server(tmp)
  local mine, sam, sams = desk(it), pair(), pair()
  is(invite(it, sam, "sam", "code of sam"), 403)
  is(ask(it, sam, "GET", "/invites"), 403)
  is(ask(it, mine, "GET", "/invite/sam"), 404)
  assert(is(invite(it, mine, "sam", "first code"), 201)["replaced"] == false)
  is(invite(it, mine, "sam", "first code"), 201)
  is(invite(it, mine, "kim", "first code"), 409)
  is(invite(it, mine, "kim", OWNER), 409)
  assert(is(invite(it, mine, "sam", "code of sam"), 201)["replaced"] == true)
  why(make(it, sams, "door", "code of sam"), 403, "a door needs a desk")
  why(make(it, sam, "desk", "first code"), 403, "no such invite")
  local about = is(ask(it, mine, "GET", "/invite/sam"), 200)
  assert(about["made"] == false and about["until"] == it.now + 7 * DAY and about["now"] == it.now)
  is(make(it, sam, "desk", "code of sam"), 201)
  is(make(it, pair(), "desk", "code of sam"), 403)
  is(make(it, sams, "door", "code of sam"), 201)
  about = is(ask(it, mine, "GET", "/invite/sam"), 200)
  assert(about["made"] == true and about["desk"] == nil)
  is(hold(it, sam, 1, { put(it, sam, ("s"):rep(500)) }), 201)
  assert(assert(Json.object_of(is(ask(it, mine, "GET", "/invite/sam"), 200)["desk"]))["size"] == 500)
  for _, method in ipairs({ "GET", "DELETE" }) do
    is(ask(it, sam, method, "/invite/sam"), 403)
  end
  is(ask(it, sam, "GET", "/invites"), 403)
  is(ask(it, sams, "GET", "/invites"), 403)
  is(invite(it, sam, "x", "x"), 403)
  is(invite(it, mine, "Sam", "x"), 404)
  is(ask(it, mine, "PUT", "/invite/x", json{ hash = "x" }), 400)
  is(invite(it, mine, "sam", "a third"), 409)
  -- A list goes on after its last name, and names no box.
  is(invite(it, mine, "ann", "code of ann"), 201)
  is(invite(it, mine, "zoe", "code of zoe"), 201)
  local first, rest = ask(it, mine, "GET", "/invites"), is(ask(it, mine, "GET", "/invites/sam"), 200)
  local said = is(first, 200)
  assert(joined(said, "invites", "name") == "ann sam" and said["more"] == true)
  assert(joined(rest, "invites", "name") == "zoe" and rest["more"] == false)
  assert(first.body:find(Codec.hex(sam.public.bytes), 1, true) == nil)
  -- The end of one is that of its boxes.
  is(ask(it, mine, "DELETE", "/invite/sam"), 200)
  is(ask(it, sam, "GET"), 410)
  is(ask(it, sams, "GET"), 410)
  assert(files(it) == 0)
  is(ask(it, mine, "DELETE", "/invite/sam"), 404)
  is(make(it, pair(), "desk", "code of sam"), 403)
  is(invite(it, mine, "sam", "a third"), 201)
end

local function test_an_invite_makes_no_desk_for_ever(tmp: string)
  local it = server(tmp)
  local mine = desk(it)
  is(invite(it, mine, "zoe", "code of zoe"), 201)
  it.now = it.now + 7 * DAY + 1
  why(make(it, pair(), "desk", "code of zoe"), 403, "is over")
  is(invite(it, mine, "zoe", "a second"), 201)
  local zoe = desk(it, "a second")
  it.now = it.now + 7 * DAY + 1
  is(make(it, pair(), "door", "a second"), 201)
  is(ask(it, zoe, "DELETE"), 200)
  is(make(it, pair(), "desk", "a second"), 403)
end

local function test_a_box_holds_what_came_last_and_before(tmp: string)
  local it = server(tmp)
  local mine, other = desk(it), pair()
  local a, b, c, d = ("a"):rep(1 << 20), ("b"):rep(1 << 19), ("c"):rep(1000), ("d"):rep(1 << 20)
  local A, B, C = put(it, mine, a), put(it, mine, b), put(it, mine, c)
  assert(is(hold(it, mine, 2, { A }), 409)["number"] == 0)
  assert(is(hold(it, mine, 1, { A, Hash.hex_sha256(d) }), 400)["piece"] == Hash.hex_sha256(d))
  local wrong: {{string}} = { {}, { A, A }, { "x" } }
  for _, pieces in ipairs(wrong) do
    why(hold(it, mine, 1, pieces), 400, "say its pieces")
  end
  is(hold(it, mine, 1, { A, B }), 201)
  -- Its answer may be lost.
  is(hold(it, mine, 1, { A, B }), 200)
  assert(is(hold(it, mine, 1, { A }), 409)["number"] == 1)
  is(ask(it, mine, "GET", "/piece/" .. C), 404)
  assert(files(it) == 2)
  local held = assert(Json.object_of(assert(Json.array_of(is(ask(it, mine, "GET"), 200)["held"]))[1]))
  assert(held["number"] == 1 and held["size"] == (3 << 19) and held["at"] == it.now and json(held["pieces"]!) == json(Json.array({ A, B })))
  assert(ask(it, mine, "GET", "/piece/" .. A).body == a)
  put(it, mine, c)
  is(hold(it, mine, 2, { B, C }), 201)
  assert(ask(it, mine, "GET", "/piece/" .. A).body == a)
  is(hold(it, mine, 3, { C }), 201)
  is(ask(it, mine, "GET", "/piece/" .. A), 404)
  is(ask(it, other, "GET", "/piece/" .. C), 404)
  is(ask(it, mine, "PUT", "/0", "{}"), 404)
  assert(is(hold(it, mine, 4, { put(it, mine, a), put(it, mine, d) }), 413)["most"] == (3 << 19))
  is(ask(it, mine, "PUT", "/piece/" .. C, b), 400)
  is(ask(it, mine, "PUT", "/piece/" .. Hash.hex_sha256(""), ""), 400)
  -- It takes in no more than what is held, what was, and what comes.
  local more = ("m"):rep(1 << 20)
  is(ask(it, mine, "PUT", "/piece/" .. Hash.hex_sha256(more), more), 201)
  more = ("n"):rep(1 << 20)
  why(ask(it, mine, "PUT", "/piece/" .. Hash.hex_sha256(more), more), 413, "is full")
  -- What it keeps is there after a new start, and what was cut off is not.
  assert(Fs.save(it.dir .. "/pieces/" .. Codec.hex(mine.public.bytes) .. "-" .. Hash.hex_sha256("cut off"), "cut off"))
  local there = files(it)
  start(it)
  assert(files(it) == there - 1 and ask(it, mine, "GET", "/piece/" .. C).body == c)
  -- What came and was never held goes after a day.
  it.now = it.now + DAY
  is(invite(it, mine, "sam", "code of sam"), 201)
  assert(files(it) == 2, tostring(files(it)))
  is(ask(it, mine, "DELETE"), 200)
  assert(files(it) == 0)
  why(ask(it, mine, "GET"), 410, "deleted")
  is(ask(it, mine, "GET", "/piece/" .. C), 410)
  is(ask(it, mine, "PUT", "/piece/" .. C, c), 410)
  is(ask(it, mine, "GET", "/invites"), 403)
  is(ask(it, mine, "DELETE"), 200)
  is(make(it, mine, "desk"), 409)
  is(ask(it, desk(it), "GET", "/invites"), 200)
end

local function test_a_piece_that_comes_again_as_it_was_to_go_stays(tmp: string)
  local it = server(tmp)
  local mine = desk(it)
  local piece = put(it, mine, "cut off")
  it.now = it.now + 13 * 60 * MINUTE
  assert(put(it, mine, "cut off") == piece)
  is(hold(it, mine, 1, { piece }), 201)
  assert(ask(it, mine, "GET", "/piece/" .. piece).body == "cut off")
end

local function test_no_body_is_waited_for_in_vain(tmp: string)
  local now = Clock.now_ns() // 1000000
  local it = server(tmp)
  it.now = now
  local sam = desk(it)
  local app = assert(Boxes.app{ dir = it.dir, owner = Hash.hex_sha256(OWNER) })
  local piece = Hash.hex_sha256("a piece")
  -- The head of a request alone, which says that a body comes.
  local function head(by: Key.Secret, method?: string, at?: string): string
    local path = "/1/" .. Codec.hex(by.public.bytes) .. (at or ("/piece/" .. piece))
    return (method or "PUT") .. " " .. path .. " HTTP/1.1\r\nHost: store.example\r\nContent-Length: 7\r\nAuthorization: " .. authorization(by, "store.example", method or "PUT", path, now, piece) .. "\r\n\r\n"
  end
  Web.with_server(app, function(client: Web.LoopbackClient)
    why(assert(client:raw(head(pair()), "PUT")), 404, "no such box")
  end)
  Web.with_server(app, function(client: Web.LoopbackClient)
    local waiting: mut {Net.Conn} = {}
    local function wait(line: function(): string)
      for _ = 1, 16 do
        local conn = assert(Net.connect(client.conn:peer()!))
        assert(conn:write(line()))
        waiting[#waiting + 1] = conn
      end
      -- They are there once a request after them is answered.
      assert(assert(client:get("/")).status == 404)
    end
    local function stranger(): string
      return head(pair(), "POST", "/ask")
    end
    wait(stranger)
    why(assert(client:raw(stranger() .. "a piece", "POST")), 429, "at once")
    -- Who has a box has room all the same.
    assert(assert(client:raw(head(sam) .. "a piece", "PUT")).status == 201)
    wait(function(): string return head(sam) end)
    why(assert(client:raw(head(sam) .. "a piece", "PUT")), 429, "at once")
    for _, conn in ipairs(waiting) do
      assert(conn:close())
    end
  end)
end

local function test_a_box_takes_so_much_in_a_day(tmp: string)
  local it = server(tmp)
  desk(it)
  local door = pair()
  is(make(it, door, "door"), 201)
  is(ask(it, door, "PUT", "/piece/" .. Hash.hex_sha256(("x"):rep(3 * 4096 + 1)), ("x"):rep(3 * 4096 + 1)), 413)
  for _ = 1, 6 do
    put(it, door, "small")
  end
  local wait = Json.integer_of(is(ask(it, door, "PUT", "/piece/" .. Hash.hex_sha256("small"), "small"), 429)["wait"])
  assert(wait == (DAY - it.now % DAY) // 1000)
  it.now = it.now + DAY
  is(hold(it, door, 1, { put(it, door, "small") }), 201)
  -- Sixteen times its size, however few the writes.
  local _, sam = two((server(tmp .. "/bytes")))
  local other = server(tmp .. "/bytes")
  local taken, last = 0, 201
  for i = 1, 100 do
    local body = string.format("%03d", i):rep(300)
    last = ask(other, sam, "PUT", "/piece/" .. Hash.hex_sha256(body), body).status
    if last ~= 201 then break end
    taken = taken + #body
    is(hold(other, sam, i, { Hash.hex_sha256(body) }), 201)
  end
  assert(last == 429 and taken > 15000 and taken <= 16000)
end

local function test_the_owner_alone_reads_feedback(tmp: string)
  local it = server(tmp)
  local mine, sam = two(it)
  local sams, note = pair(), "\0sealed\255"
  is(make(it, sams, "door", "code of sam"), 201)
  is(ask(it, sams, "GET", "/feedback"), 403)
  is(ask(it, pair(), "POST", "/feedback", note), 403)
  is(ask(it, sam, "PUT", "/feedback", json{ key = HEARS }), 403)
  why(ask(it, sam, "POST", "/feedback", note), 403, "no owner now")
  is(ask(it, mine, "PUT", "/feedback", json{ key = "ab" }), 400)
  is(ask(it, mine, "PUT", "/feedback", json{ key = HEARS }), 201)
  local said = is(ask(it, sam, "GET", "/feedback"), 200)
  assert(said["key"] == HEARS and said["owner"] == false and said["feedback"] == nil)
  is(ask(it, sam, "POST", "/feedback", note), 201)
  is(ask(it, sam, "POST", "/feedback", note), 201)
  why(ask(it, sam, "POST", "/feedback", note), 403, "all for today")
  is(ask(it, sam, "POST", "/feedback", ""), 403)
  said = is(ask(it, mine, "GET", "/feedback"), 200)
  assert(joined(said, "feedback", "number") == "1 2" and joined(said, "feedback", "name") == "sam sam" and joined(said, "feedback", "size") == "8 8")
  assert(joined(said, "feedback", "asks") == "false false")
  assert(ask(it, mine, "GET", "/feedback/1").body == note)
  is(ask(it, sam, "GET", "/feedback/1"), 403)
  is(ask(it, sam, "DELETE", "/feedback/1"), 403)
  is(ask(it, mine, "DELETE", "/feedback"), 405)
  is(ask(it, mine, "DELETE", "/feedback/1"), 200)
  is(ask(it, mine, "DELETE", "/feedback/1"), 404)
  is(ask(it, mine, "GET", "/feedback/1"), 404)
  is(ask(it, sam, "POST", "/feedback", note), 403)
  -- The owner says as much, and then as much waits as may.
  is(ask(it, mine, "POST", "/feedback", note), 201)
  is(ask(it, mine, "POST", "/feedback", note), 201)
  is(invite(it, mine, "ned", "code of ned"), 201)
  why(ask(it, desk(it, "code of ned"), "POST", "/feedback", note), 403, "too much waits")
  is(ask(it, mine, "DELETE", "/feedback/2"), 200)
  it.now = it.now + DAY + 1
  is(ask(it, sam, "POST", "/feedback", note), 201)
  -- Who left said it all the same.
  is(ask(it, mine, "DELETE", "/invite/sam"), 200)
  is(ask(it, sam, "POST", "/feedback", note), 410)
  assert(joined(is(ask(it, mine, "GET", "/feedback"), 200), "feedback", "name") == "  sam")
  -- Another owner can open none of it.
  is(ask(it, mine, "DELETE"), 200)
  said = is(ask(it, desk(it), "GET", "/feedback"), 200)
  assert(joined(said, "feedback", "name") == "" and said["key"] == nil)
end

local function test_who_has_no_invite_asks_for_one(tmp: string)
  local it = server(tmp)
  local mine, sam = two(it)
  local mia, others = pair(), { pair(), pair() }
  local from: Bent = { peer = Net.tcp("192.0.2.1", 1) }
  why(asking(it, mia, "made here", "please"), 403, "no owner now")
  is(ask(it, mine, "PUT", "/feedback", json{ key = HEARS }), 201)
  assert(answer(it, mia) == "false false")
  is(asking(it, mia, "made here", "please", from), 201)
  is(asking(it, mia, "made here", "please", from), 201)
  assert(answer(it, mia) == "true false" and answer(it, pair()) == "false false")
  is(asking(it, pair(), "x", ""), 400)
  is(ask(it, pair(), "POST", "/ask", ("x"):rep(100)), 400)
  is(asking(it, pair(), "x", ("x"):rep(17 << 10)), 400)
  is(ask(it, mia, "DELETE", "/ask"), 405)
  local said = is(ask(it, mine, "GET", "/feedback"), 200)
  assert(joined(said, "feedback", "asks") == "true" and joined(said, "feedback", "number") == "1")
  assert(ask(it, mine, "GET", "/feedback/1").body == "please")
  is(make(it, mia, "desk", "made here"), 403)
  local function yes(by: Key.Secret, number: integer, name: string): Web.TestResponse
    return ask(it, by, "PUT", "/feedback/" .. string.format("%d", number), json{ name = name })
  end
  is(yes(mia, 1, "mia"), 403)
  is(yes(sam, 1, "mia"), 403)
  is(yes(mine, 1, "Mia"), 400)
  why(yes(mine, 9999, "mia"), 409, "nobody asks")
  is(yes(mine, 1, "mia"), 201)
  is(yes(mine, 1, "mia"), 201)
  why(yes(mine, 1, "mia-2"), 409, "invited already, as mia")
  assert(answer(it, mia) == "false true")
  assert(joined(is(ask(it, mine, "GET", "/feedback"), 200), "feedback", "number") == "")
  is(make(it, mia, "desk", "made here"), 201)
  for i, by in ipairs(others) do
    is(asking(it, by, "two" .. tostring(i), "please", from), 201)
  end
  why(asking(it, pair(), "three", "please"), 403, "too many wait")
  is(invite(it, mine, "link", "a link"), 201)
  why(yes(mine, 2, "mia"), 409, "another name")
  why(yes(mine, 2, "link"), 409, "another name")
  is(ask(it, mine, "DELETE", "/feedback/2"), 200)
  assert(answer(it, others[1]!) == "false false")
  why(yes(mine, 2, "late"), 409, "nobody asks")
  -- A yes hides from which network that came: two of them count.
  is(asking(it, pair(), "four", "please", from), 201)
  is(ask(it, mine, "DELETE", "/feedback/4"), 200)
  why(asking(it, pair(), "five", "please", from), 403, "your network")
  is(asking(it, pair(), "five", "please"), 201)
  is(ask(it, mine, "DELETE", "/feedback/5"), 200)
  it.now = it.now + DAY
  is(asking(it, pair(), "six", "please", from), 201)
  is(ask(it, mine, "DELETE", "/feedback/6"), 200)
  -- Nobody waits for ever, nor is a yes good for ever. To say so writes nothing.
  is(asking(it, pair(), "seven", "please"), 201)
  local before = kept(it)
  it.now = it.now + 30 * DAY + 1
  assert(answer(it, others[2]!) == "false false" and answer(it, mia) == "false false")
  assert(joined(is(ask(it, mine, "GET", "/feedback"), 200), "feedback", "number") == "")
  is(ask(it, mine, "GET", "/invites"), 200)
  is(ask(it, mine, "GET"), 200)
  assert(kept(it) == before, "a request that reads has written")
  is(asking(it, others[2]!, "two2", "please"), 201)
  is(ask(it, mine, "DELETE"), 200)
  assert(is(ask(it, others[2]!, "GET", "/ask"), 200)["key"] == nil)
  assert(answer(it, others[2]!) == "false false")
end

local function test_the_page_of_the_desktop_alone_reads_answers(tmp: string)
  local it = server(tmp)
  for origin, may in pairs({ ["https://use.cosmic.as"] = true, ["http://localhost:8090"] = true, ["https://use.cosmic.as.example"] = false,
      ["http://localhost.example"] = false }) do
    local got = it.client:get("/1/" .. ("0"):rep(64), { headers = { Origin = origin } })
    assert(got.headers["access-control-allow-origin"] == (if may then origin else nil end), origin)
    assert(got.headers["cache-control"] == "no-store")
  end
  local asked = it.client:request("OPTIONS", "/1/" .. ("0"):rep(64) .. "/1", { headers = { Origin = "https://use.cosmic.as",
    ["Access-Control-Request-Method"] = "PUT", ["Access-Control-Request-Headers"] = "authorization" } })
  assert(asked.status == 204 and asked.headers["access-control-allow-methods"]!:find("PUT", 1, true) ~= nil)
end

local function test_a_store_needs_an_owner(tmp: string)
  assert(Boxes.app{ dir = tmp, owner = "" } == nil)
end
