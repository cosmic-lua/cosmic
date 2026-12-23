--- [`cosmic.fetch`]: what a request asks for, and how its result reads, over canned replies.
local Fetch = require("cosmic.fetch")

local OK <const> = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nhi"
local MOVED <const> = "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/\r\nContent-Length: 0\r\n\r\n"

local function test_a_request_is_answered_and_a_redirect_is_not_followed()
  local got = assert(Fetch.request("http://example.com/", { script = { OK } }))
  assert(got.status == 200 and got.body == "hi" and got.headers["content-type"] == "text/plain" and not got.cut)
  -- The redirect is returned, not followed: its one canned reply is all the request read.
  local moved = assert(Fetch.request("http://example.com/", { script = { MOVED, OK } }))
  assert(moved.status == 302 and moved.headers["location"] == "http://169.254.169.254/")
end

local function test_a_body_past_the_most_is_cut()
  local long = string.rep("x", Fetch.MOST_BYTES + 10)
  local reply = "HTTP/1.1 200 OK\r\nContent-Length: " .. tostring(#long) .. "\r\n\r\n" .. long
  local got = assert(Fetch.request("http://example.com/", { script = { reply } }))
  assert(got.cut and #got.body == Fetch.MOST_BYTES)
end

--- A status of 400 or more fails, naming the method, URL, status and the start of the body, unless the request
--- says `fail_status = false`.
local function test_an_error_status_fails_unless_fail_status_is_false()
  local gone = "HTTP/1.1 410 Gone\r\nContent-Length: 13\r\n\r\nserved\n once\n"
  local _, why = Fetch.request("http://example.com/log", { script = { gone } })
  assert(tostring(why):find("fetch: GET http://example.com/log: status 410: served once; give {fail_status = false}",
    1, true) ~= nil, tostring(why))
  local _, posted = Fetch.request("http://example.com/log", { body = "x", script = { gone } })
  assert(tostring(posted):find("POST http://example.com/log: status 410", 1, true) ~= nil, tostring(posted))
  local got = assert(Fetch.request("http://example.com/log", { fail_status = false, script = { gone } }))
  assert(got.status == 410 and got.body == "served\n once\n")
end

local function test_what_no_request_is_made_for()
  for _, url in ipairs({ "file:///etc/passwd", "ftp://example.com/", "example.com" }) do
    local _, why = Fetch.request(url, { script = { OK } })
    assert(tostring(why):find("give an http or https URL", 1, true) ~= nil, url .. ": " .. tostring(why))
  end
  local _, slow = Fetch.request("http://example.com/", { timeout_ns = 1000000000000, script = { OK } })
  assert(tostring(slow):find("give 1 to 120000000000 nanoseconds", 1, true) ~= nil, tostring(slow))
end

--- A failure goes to a log, which must not hold the URL's password.
local function test_a_failure_shows_no_user_info()
  for _, url in ipairs({ "http://bob:hunter2@127.0.0.1:1/x", "ftp://bob:hunter2@example.com/", "bob:hunter2@example.com" }) do
    local none, why = Fetch.request(url)
    assert(none == nil and tostring(why):find("hunter2", 1, true) == nil, tostring(why))
  end
end
