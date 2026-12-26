--- Worked examples for [`cosmic.http`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other
--- test -- see doc/design.md's `examples` table. A test has no network,
--- so each client one gets its response from [`Http.Options.script`], a canned
--- reply; a real call leaves `script` out.

local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Stream = require("cosmic.stream")

local Example = {} -- checked: literal_needs_type

--- A small body fetched whole. A status that is not 2xx is a response,
--- not a failure: check `status`. `script` is a field for tests only,
--- standing in for the server here; a real call leaves it out:
--- `Http.get("https://example.com/status", { timeout_ns = Clock.seconds(30) })`.
function Example.get()
  local reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" ..
    "Content-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
  local got, trouble = Http.get("http://example.test/status", { timeout_ns = Clock.seconds(60), script = { reply } })
  assert(got ~= nil, trouble)
  print(got.status, got.headers["content-type"], got.body)
  assert(got.status == 200 and got.body == '{"ok":true}', got.body)
end

--- Requests to one rate-limited API spaced out by a pacer made once, with
--- a retry for the 429s that still come. Each call after the first waits
--- until the interval has passed since the last request started. A real
--- call leaves `script` out.
function Example.pace()
  local ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
  local api = Http.pacer(Clock.ms(50))
  local began = Clock.monotonic_ns()
  for id = 1, 3 do
    local got = assert(Http.get("http://example.test/items/" .. tostring(id), { timeout_ns = Clock.seconds(60),
      pace = api, retry = { attempts = 3 }, script = { ok },
    }))
    assert(got.status == 200, tostring(got.status))
  end
  local took = Clock.monotonic_ns() - began
  print(("three requests took %d ms"):format(took // Clock.ms(1)))
  assert(took >= Clock.ms(100), tostring(took))
end

--- A status that is not 2xx, checked by hand: the call succeeds, since
--- a response came, and hands back the body sent with its 404 (here
--- `script`'s). `assert` on the call refuses only a request that got no
--- response at all. A real call leaves `script` out:
--- `Http.get("https://example.com/missing", { timeout_ns = Clock.seconds(30) })`.
function Example.status()
  local reply = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n" ..
    "Connection: close\r\n\r\nno widget"
  local got = assert(Http.get("http://example.test/missing", { timeout_ns = Clock.seconds(60), script = { reply } }))
  local found = got.status // 100 == 2
  print(got.status, found, got.body)
  assert(not found and got.status == 404 and got.body == "no widget", got.body)
end

--- Any method, its response read whole: a PUT with a body, then a
--- DELETE. The method is the first argument, case-sensitive as HTTP's
--- are. A real call leaves `script` out:
--- `Http.request("PUT", "https://example.com/items/1", { timeout_ns = Clock.seconds(30), body = item })`.
function Example.request()
  local item = '{"name":"widget"}'
  local put, trouble = Http.request("PUT", "http://example.test/items/1", { timeout_ns = Clock.seconds(60),
    headers = { ["Content-Type"] = "application/json" }, body = item,
    script = { "HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" } })
  assert(put ~= nil, trouble)
  local gone, why = Http.request("DELETE", "http://example.test/items/1",
    { timeout_ns = Clock.seconds(60), script = { "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n" } })
  assert(gone ~= nil, why)
  print(put.status, gone.status)
  assert(put.status == 201 and gone.status == 204)
end

--- A body sent whole, here a gzip of a string, with the method and
--- headers it needs; the response is read from the handle `open`
--- returns, and closed by its `<close>` variable. A real call leaves
--- `script` out: `Http.open("https://example.com/upload", { timeout_ns = Clock.seconds(30), method = "PUT", body = gzip })`.
function Example.open()
  local reply = "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n"
  local gzip = assert(Stream.run(assert(Compress.encoder("gzip")), string.rep("sent whole\n", 1000)))
  local response <close> = assert(Http.open("http://example.test/upload", { timeout_ns = Clock.seconds(60),
    method = "PUT", headers = { ["Content-Encoding"] = "gzip" }, body = gzip,
    script = { reply } }))
  print(response.status)
  assert(response.status == 201)
end

--- JSON sent, and the reply read as JSON. With a body and no `method`, the
--- request is a POST; the canned reply here comes whatever is sent.
function Example.fetch()
  local reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 21\r\n\r\n" ..
    '{"id":7,"name":"tea"}'
  local got = assert(Http.fetch("http://api.example.test/items", {
    headers = { ["Content-Type"] = "application/json" }, body = Json.encode({ name = "tea" })!, timeout_ns = Clock.seconds(10),
    script = { reply },
  }))
  local item = assert(Json.decode_object(got.body))
  print(got.status, got.headers["content-type"], item["id"]) -- 200  application/json  7
  assert(got.status == 200 and item["id"] == 7 and not got.cut)
end

--- A status of 400 or more fails, unlike [`Http.get`]'s, so a program cannot
--- take an error page for its data. `fail_status = false` returns it instead, for a
--- program that reads the error's body.
function Example.fetch_fail_status()
  local reply = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nno widget"
  local none, why = Http.fetch("http://example.test/widget", { script = { reply } })
  print(none, why)
  assert(none == nil and why.message:find("404", 1, true) ~= nil)
  local got = assert(Http.fetch("http://example.test/widget", { fail_status = false, script = { reply } }))
  print(got.status, got.body) -- 404  no widget
  assert(got.status == 404 and got.body == "no widget")
end

--- A redirect is returned, not followed: the program decides whether to go
--- where its `location` says.
function Example.fetch_redirect()
  local moved = "HTTP/1.1 301 Moved Permanently\r\nLocation: /new\r\nContent-Length: 0\r\n\r\n"
  local got = assert(Http.fetch("http://example.test/old", { script = { moved } }))
  print(got.status, got.headers["location"]) -- 301  /new
  assert(got.status == 301 and got.headers["location"] == "/new")
end

return Example -- checked: export_not_declared
