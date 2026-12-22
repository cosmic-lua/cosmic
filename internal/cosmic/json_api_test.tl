--- internal.cosmic.json_api against a fake transport. No network.

local Failure = require("cosmic.failure")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local JsonApi = require("internal.cosmic.json_api")

--- What the fake was sent.
local record Seen
  method: string
  url: string
  how: Http.RequestOptions
end

--- A request that answers `status` with `body`, or fails with `trouble`, and records what it was sent in `seen`.
local function fake(seen: mut {Seen}, status: integer, body: string, trouble?: string): JsonApi.Request
  return function(method: string, url: string, how: Http.RequestOptions): (Http.Body) | (nil, Failure)
    seen[#seen + 1] = { method = method, url = url, how = how }
    if trouble ~= nil then return nil, Failure.new(trouble) end
    return { status = status, body = body, headers = {} }
  end
end

local function test_scrub_cuts_each_copy_of_the_secret()
  assert(JsonApi.scrub("a.b%(c[ then a.b%(c[", "a.b%(c[") == "<token> then <token>")
  assert(JsonApi.scrub("no secret here", "") == "no secret here")
  assert(JsonApi.scrub("plain", "x") == "plain")
end

local function test_send_sends_the_token_and_body_and_follows_no_redirect()
  local seen: mut {Seen} = {}
  local got = assert(JsonApi.send({ module = "m", method = "POST", url = "https://api.test/x", label = "/x",
    token = "tok", headers = { ["X-V"] = "1", Authorization = "Basic x", ["User-Agent"] = "app" }, body = "{}", timeout_ns = 5, classical = true, max_bytes = 99,
    request = fake(seen, 201, "{}"), want = { 200, 201 } }))
  assert(got.status == 201)
  local how = seen[1]!.how
  local headers = how.headers or {}
  assert(seen[1]!.method == "POST" and seen[1]!.url == "https://api.test/x")
  assert(headers["Authorization"] == "Bearer tok" and headers["X-V"] == "1" and headers["User-Agent"] == "app")
  assert(headers["Accept"] == "application/json" and headers["Content-Type"] == "application/json")
  assert(how.follow == false and how.max_bytes == 99 and how.classical == true and how.timeout_ns == 5)
  assert(JsonApi.send({ module = "m", method = "GET", url = "https://api.test/x", label = "/x", token = "",
    accept = "text/plain", timeout_ns = 5, request = fake(seen, 404, "") }))
  local bare = seen[2]!.how.headers or {}
  assert(bare["Authorization"] == nil and bare["Content-Type"] == nil and bare["Accept"] == "text/plain")
end

local function test_send_refuses_a_status_it_does_not_take_and_names_no_token()
  local seen: mut {Seen} = {}
  local ask: JsonApi.Ask = { module = "m", method = "GET", url = "https://api.test/x", label = "/x", token = "tok",
    timeout_ns = 5, request = fake(seen, 403, "{}"), want = { 200 } }
  local _, plain = JsonApi.send(ask)
  assert(tostring(plain) == "m: GET /x: status 403", tostring(plain))
  local _, hooked = JsonApi.send({ ...ask, refused = function(what: string, response: Http.Body): Failure
    return Failure.coded("said " .. what, response.status)
  end })
  assert(hooked ~= nil and hooked.message == "said GET /x" and hooked.code == 403, tostring(hooked))
  local _, lost = JsonApi.send({ ...ask, request = fake(seen, 0, "", "reset sending tok") })
  assert(tostring(lost) == "m: GET /x: reset sending <token>", tostring(lost))
end

local function test_value_and_object_read_the_reply()
  local empty, ewhy = JsonApi.value("m", "GET /x", { status = 204, body = "junk", headers = {} })
  assert(ewhy == nil and next(assert(Json.object_of(empty))) == nil, tostring(ewhy))
  local blank, bwhy = JsonApi.value("m", "DELETE /x", { status = 200, body = " \n", headers = {} }, true)
  assert(bwhy == nil and next(assert(Json.object_of(blank))) == nil, tostring(bwhy))
  local _, nothing = JsonApi.value("m", "GET /x", { status = 200, body = "", headers = {} })
  assert(tostring(nothing):find("m: GET /x: the reply is not JSON", 1, true) == 1, tostring(nothing))
  local _, bad = JsonApi.value("m", "GET /x", { status = 200, body = "{", headers = {} })
  assert(tostring(bad):find("m: GET /x: the reply is not JSON", 1, true) == 1, tostring(bad))
  local list, lwhy = JsonApi.value("m", "GET /x", { status = 200, body = "[1]", headers = {} })
  assert(lwhy == nil and list ~= nil, tostring(lwhy))
  local _, why = JsonApi.object("m", "GET /x", list)
  assert(tostring(why) == "m: GET /x: the reply is not a JSON object", tostring(why))
  local decoded, dwhy = Json.decode('{"a": 1}')
  assert(dwhy == nil and decoded ~= nil)
  local object = assert(JsonApi.object("m", "GET /x", decoded))
  assert(Json.integer_of(object["a"]) == 1)
end
