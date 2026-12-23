--- Worked examples for [`cosmic.fetch`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other
--- test -- see doc/design.md's `examples` table. A test has no network, so
--- each request gets its response from [`Fetch.Options.script`], a canned
--- reply over http; a real call leaves `script` out and names an https URL.

local Clock = require("cosmic.clock")
local Fetch = require("cosmic.fetch")
local Json = require("cosmic.json")

local record Example
end

--- JSON sent, and the reply read as JSON. With a body and no `method`, the
--- request is a POST; the canned reply here comes whatever is sent.
function Example.request()
  local reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 21\r\n\r\n" ..
    '{"id":7,"name":"tea"}'
  local got = assert(Fetch.request("http://api.example.test/items", {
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
function Example.fail_status()
  local reply = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nno widget"
  local none, why = Fetch.request("http://example.test/widget", { script = { reply } })
  print(none, why)
  assert(none == nil and why.message:find("404", 1, true) ~= nil)
  local got = assert(Fetch.request("http://example.test/widget", { fail_status = false, script = { reply } }))
  print(got.status, got.body) -- 404  no widget
  assert(got.status == 404 and got.body == "no widget")
end

--- A redirect is returned, not followed: the program decides whether to go
--- where its `location` says.
function Example.redirect()
  local moved = "HTTP/1.1 301 Moved Permanently\r\nLocation: /new\r\nContent-Length: 0\r\n\r\n"
  local got = assert(Fetch.request("http://example.test/old", { script = { moved } }))
  print(got.status, got.headers["location"]) -- 301  /new
  assert(got.status == 301 and got.headers["location"] == "/new")
end

return Example
