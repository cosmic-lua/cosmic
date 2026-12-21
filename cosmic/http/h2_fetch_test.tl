--- [`Http`] with `version = "2"`: requests over [`cosmic.http.h2`] to
--- [`Server.serve`], in the clear (prior knowledge) and over TLS that
--- chose `h2` by ALPN.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local TIMEOUT <const> = Clock.seconds(10)

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- Serves `handle` on the loopback, over TLS with ALPN `alpn` where it
--- is given, while `fn` runs with the server's base URL; what went to
--- on_error.
local function serving(handle: function(Server.Request): Server.Reply, fn: function(base: string), alpn?: {string}): {string}
  local tls: Tls.Certs? = nil
  if alpn ~= nil then
    tls = Tls.certs(Tls.static({ { cert = fixture("a.pem"), key = fixture("a.key") } }), { alpn = alpn })
  end
  return assert(Server.serving({ handle = handle, tls = tls }, function(address: Net.Address)
    local scheme = if alpn ~= nil then "https" else "http" end
    local host = if alpn ~= nil then "localhost" else "127.0.0.1" end
    fn(("%s://%s:%d"):format(scheme, host, address.port!))
  end))
end

local function test_a_get_in_the_clear_goes_as_http2_with_prior_knowledge()
  local seen = ""
  local said = serving(function(req: Server.Request): Server.Reply
    seen = req.version .. " " .. req.method .. " " .. req.path .. "?" .. req.query .. " " .. tostring(req.headers["user-agent"]) ..
      " " .. tostring(req.headers["x-one"])
    return { status = 200, headers = { ["X-Kind"] = "h2" }, body = "hello\n" }
  end, function(base: string)
    local got = assert(Http.get(base .. "/a?b=1", { timeout_ns = TIMEOUT, version = "2", headers = { ["X-One"] = "1" } }))
    assert(got.status == 200, tostring(got.status))
    assert(got.body == "hello\n", got.body)
    assert(got.headers["x-kind"] == "h2")
  end)
  assert(#said == 0, table.concat(said, "\n"))
  assert(seen == "HTTP/2 GET /a?b=1 cosmic 1", seen)
end

local function test_a_post_over_tls_that_chose_h2_streams_its_response()
  local said = serving(function(req: Server.Request): Server.Reply
    return { status = 201, body = req.version .. " " .. tostring(req.headers["content-type"]) .. " " .. assert(Stream.read_all(req.body)) }
  end, function(base: string)
    local response <close> = assert(Http.open(base .. "/echo", {
      timeout_ns = TIMEOUT, version = "2", method = "POST", body = "x=1", roots = "none", ca = fixture("ca.pem"),
    }))
    assert(response.status == 201, tostring(response.status))
    assert(response.url == base .. "/echo", response.url)
    local body = assert(Stream.read_all(response))
    assert(body == "HTTP/2 application/x-www-form-urlencoded x=1", body)
  end, { "h2", "http/1.1" })
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_server_whose_alpn_chose_http1_fails_naming_alpn()
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 200 }
  end, function(base: string)
    local got, why = Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = fixture("ca.pem") })
    assert(got == nil)
    assert(why.message:find("did not choose h2 by ALPN", 1, true) ~= nil, why.message)
  end, { "http/1.1" })
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_redirect_is_followed_and_a_303_turns_post_to_get()
  local said = serving(function(req: Server.Request): Server.Reply
    if req.path == "/from" then return { status = 303, headers = { ["Location"] = "/to" } } end
    return { status = 200, body = req.method .. " " .. req.path }
  end, function(base: string)
    local got = assert(Http.request("POST", base .. "/from", { timeout_ns = TIMEOUT, version = "2", body = "x" }))
    assert(got.status == 200, tostring(got.status))
    assert(got.body == "GET /to", got.body)
    local kept = assert(Http.request("POST", base .. "/from", { timeout_ns = TIMEOUT, version = "2", body = "x", follow = false }))
    assert(kept.status == 303, tostring(kept.status))
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_slow_response_fails_as_a_timeout()
  local said = serving(function(_: Server.Request): Server.Reply
    assert(Clock.sleep(Clock.seconds(2)))
    return { status = 200 }
  end, function(base: string)
    local got, why = Http.get(base .. "/", { timeout_ns = Clock.ms(100), version = "2" })
    assert(got == nil)
    assert(why.kind == "timeout", why.kind .. ": " .. why.message)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_fail_status_and_unsupported_options_fail_with_a_reason()
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 410, body = "gone" }
  end, function(base: string)
    local got, why = Http.get(base .. "/x", { timeout_ns = TIMEOUT, version = "2", fail_status = true })
    assert(got == nil)
    assert(why.code == 410, tostring(why.code))
    local retried, refused = Http.get(base .. "/x", { timeout_ns = TIMEOUT, version = "2", retry = { attempts = 2 } })
    assert(retried == nil)
    assert(refused.message:find("opts.retry", 1, true) ~= nil, refused.message)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_open_outside_a_run_says_where_it_runs()
  local got, why = Http.open("http://127.0.0.1:9/", { timeout_ns = TIMEOUT, version = "2" })
  assert(got == nil)
  assert(why.message:find("in a task of Poll.run", 1, true) ~= nil, why.message)
  assert(not Poll.in_task())
end
