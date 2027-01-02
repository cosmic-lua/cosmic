--- [`Http`] with `version = "2"`: requests over [`cosmic.http.h2`] to
--- [`Server.serve`], in the clear (prior knowledge) and over TLS that
--- chose `h2` by ALPN.

local Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local Testing = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local H2 = require("cosmic.http.h2")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local HttpsFixture = require("internal.build.https_fixture")
local NetstackFixture = require("internal.build.netstack_fixture")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local TIMEOUT <const> = Clock.seconds(10)

--- Serves `handle` on the loopback, over TLS with ALPN `alpn` where it
--- is given, while `fn` runs with the server's base URL; what went to
--- on_error.
local function serving(handle: function(Server.Request): Server.Reply, fn: function(base: string), alpn?: {string}): {string}
  local tls: Tls.Certs? = nil
  if alpn ~= nil then
    tls = Tls.certs(Tls.static({ TlsFixture.pair("a") }), { alpn = alpn })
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

local function test_each_set_cookie_is_a_line_as_over_http1()
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 200, headers = { ["Set-Cookie"] = { "a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT", "b=2" } } }
  end, function(base: string)
    local versions: {Http.Version} = { "1.1", "2" }
    for _, version in ipairs(versions) do
      local got = assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = version }))
      local cookies = got.headers["set-cookie"]
      assert(cookies == "a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT\nb=2", cookies)
    end
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_post_over_tls_that_chose_h2_streams_its_response()
  local said = serving(function(req: Server.Request): Server.Reply
    return { status = 201, body = req.version .. " " .. tostring(req.headers["content-type"]) .. " " .. assert(Stream.read_all(req.body)) }
  end, function(base: string)
    local response <close> = assert(Http.open(base .. "/echo", {
      timeout_ns = TIMEOUT, version = "2", method = "POST", body = "x=1", roots = "none", ca = TlsFixture.read("ca.pem"),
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
    local got, why = Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = TlsFixture.read("ca.pem") })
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
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local said = serving(function(_: Server.Request): Server.Reply
    assert(Clock.sleep(Clock.ms(300)))
    return { status = 200 }
  end, function(base: string)
    local got, why = Http.get(base .. "/", { timeout_ns = Clock.ms(100), version = "2" })
    assert(got == nil)
    assert(why.kind == "timeout", why.kind .. ": " .. why.message)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_fail_status_fails_with_the_status()
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 410, body = "gone" }
  end, function(base: string)
    local got, why = Http.get(base .. "/x", { timeout_ns = TIMEOUT, version = "2", fail_status = true })
    assert(got == nil)
    assert(why.code == 410, tostring(why.code))
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_retry_and_pace_hold_for_each_attempt()
  local starts: mut {integer} = {}
  local said = serving(function(req: Server.Request): Server.Reply
    local now = Clock.monotonic_ns()
    starts[#starts + 1] = now
    if #starts < 3 then return { status = 429, headers = { ["Retry-After"] = "0" } } end
    return { status = 200, body = Stream.read_all(req.body) or "" }
  end, function(base: string)
    local got = assert(Http.request("POST", base .. "/", { timeout_ns = TIMEOUT, version = "2", body = "again",
      retry = { attempts = 3 }, pace = Http.pacer(Clock.ms(60)) }))
    assert(got.status == 200 and got.body == "again", got.body)
  end)
  assert(#said == 0, table.concat(said, "\n"))
  assert(#starts == 3, tostring(#starts))
  local took = starts[3]! - starts[1]!
  assert(took >= Clock.ms(100), tostring(took))
end

local function test_a_dialed_request_goes_as_http2_in_the_clear_and_over_tls()
  for _, secure in ipairs({ false, true }) do
    local dials: mut {string} = {}
    local said = serving(function(req: Server.Request): Server.Reply
      return { status = 200, body = req.version }
    end, function(base: string)
      local port = assert(math.tointeger(tonumber(base:match("%d+$") or "")))
      local function dial(host: string, asked: integer): (Net.Conn) | (nil, Failure)
        dials[#dials + 1] = host .. ":" .. tostring(asked)
        return Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = TIMEOUT })
      end
      local url = if secure then "https://localhost/" else "http://inside.test/" end
      local got = assert(Http.get(url, { timeout_ns = TIMEOUT, version = "2", dial = dial, roots = "none", ca = TlsFixture.read("ca.pem") }))
      assert(got.body == "HTTP/2", got.body)
    end, if secure then { "h2" } else nil end)
    assert(#said == 0, table.concat(said, "\n"))
    assert(table.concat(dials, " ") == (if secure then "localhost:443" else "inside.test:80" end), table.concat(dials, " "))
  end
end

local function test_the_urls_user_info_goes_as_authorization()
  local said = serving(function(req: Server.Request): Server.Reply
    return { status = 200, body = req.headers["authorization"] or "none" }
  end, function(base: string)
    local url = base:gsub("//", "//ann:s%%65cret@", 1) .. "/"
    local got = assert(Http.get(url, { timeout_ns = TIMEOUT, version = "2" }))
    assert(got.body == "Basic " .. Codec.base64("ann:secret"), got.body)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_script_is_no_version_2_connection()
  local ok, why = pcall(function()
    local _, _ = Http.get("http://a.test/", { timeout_ns = TIMEOUT, version = "2", script = { "" } })
  end)
  assert(not ok)
  assert(tostring(why):find("h2_fetch_test", 1, true) ~= nil and tostring(why):find("opts.script takes no", 1, true) ~= nil, tostring(why))
end

local function test_open_outside_a_run_says_where_it_runs()
  local got, why = Http.open("http://127.0.0.1:9/", { timeout_ns = TIMEOUT, version = "2" })
  assert(got == nil)
  assert(why.message:find("in a Poll.run task", 1, true) ~= nil, why.message)
  assert(not Poll.in_task())
end

local function test_a_redirect_to_another_origin_drops_credentials_and_refuses_a_body()
  -- What each path's request carried: its Host, Authorization and Accept.
  local seen: mut {string: mut {string}} = {}
  local said = serving(function(req: Server.Request): Server.Reply
    local line = tostring(req.headers["host"]) .. " " .. tostring(req.headers["authorization"]) .. " " ..
      tostring(req.headers["accept"])
    local list = seen[req.path] or {}
    list[#list + 1] = line
    seen[req.path] = list
    if req.path == "/same" then return { status = 302, headers = { ["Location"] = "/end" } } end
    if req.path == "/away" or req.path == "/keep" then
      local port = (assert(req.headers["host"]):match(":(%d+)$"))
      return { status = if req.path == "/away" then 302 else 307 end,
        headers = { ["Location"] = "http://localhost:" .. tostring(port) .. "/end" } }
    end
    return { status = 200 }
  end, function(base: string)
    local headers = { Authorization = "Bearer x", Accept = "text/plain" }
    assert(Http.get(base .. "/same", { timeout_ns = TIMEOUT, version = "2", headers = headers }))
    assert(Http.get(base .. "/away", { timeout_ns = TIMEOUT, version = "2", headers = headers }))
    local got, why = Http.request("PUT", base .. "/keep", { timeout_ns = TIMEOUT, version = "2", body = "secret" })
    assert(got == nil)
    assert(why.message:find("another origin would send the request's body there", 1, true) ~= nil, why.message)
  end)
  assert(#said == 0, table.concat(said, "\n"))
  local host = (assert(seen["/same"])[1]!:match("^(%S+)"))!
  local ends = assert(seen["/end"])
  assert(#ends == 2, table.concat(ends, "\n"))
  -- The same origin keeps the credential; another keeps only the safe list.
  assert(ends[1] == host .. " Bearer x text/plain", ends[1])
  assert(ends[2] == host:gsub("127%.0%.0%.1", "localhost") .. " nil text/plain", ends[2])
  assert(seen["/keep"] ~= nil and #assert(seen["/keep"]) == 1)
end

local function test_decompress_asks_for_a_compressed_body()
  local asked = ""
  local said = serving(function(req: Server.Request): Server.Reply
    asked = tostring(req.headers["accept-encoding"])
    return { status = 200, body = "plain" }
  end, function(base: string)
    local got = assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", decompress = true }))
    assert(got.body == "plain", got.body)
  end)
  assert(#said == 0, table.concat(said, "\n"))
  assert(asked == "zstd, gzip, deflate", asked)
end

local function test_a_short_connect_limit_does_not_limit_the_wait_for_the_response()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local said = serving(function(_: Server.Request): Server.Reply
    assert(Clock.sleep(Clock.ms(300)))
    return { status = 200, body = "late" }
  end, function(base: string)
    local got = assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", connect_timeout_ns = Clock.ms(50) }))
    assert(got.body == "late", got.body)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_body_read_to_its_end_unclosed_holds_no_task()
  local began = Clock.monotonic_ns()
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 200, body = "all" }
  end, function(base: string)
    -- Never closed: the run ends only once no task of the client is left.
    local response = assert(Http.open(base .. "/", { timeout_ns = Clock.seconds(30), version = "2" }))
    assert(assert(Stream.read_all(response)) == "all")
  end)
  assert(#said == 0, table.concat(said, "\n"))
  assert(Clock.monotonic_ns() - began < Clock.seconds(10), "the run waited for the response's timer")
end

local function test_blank_header_values_are_sent_empty_or_not_at_all_and_values_are_trimmed()
  local got = ""
  local said = serving(function(req: Server.Request): Server.Reply
    got = tostring(req.headers["x-blank"]) .. "|" .. tostring(req.headers["authorization"]) .. "|" ..
      tostring(req.headers["x-pad"]) .. "|" .. tostring(req.headers["user-agent"])
    return { status = 200 }
  end, function(base: string)
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2",
      headers = { ["X-Blank"] = " \t", Authorization = " ", ["X-Pad"] = "  v  ", ["User-Agent"] = "" } }))
  end)
  assert(#said == 0, table.concat(said, "\n"))
  assert(got == "|nil|v|nil", got)
end

local function test_redirect_limits_hold()
  local said = serving(function(req: Server.Request): Server.Reply
    if req.path == "/down" then
      return { status = 302, headers = { ["Location"] = "http://127.0.0.1:1/" } }
    end
    return { status = 302, headers = { ["Location"] = "/loop" } }
  end, function(base: string)
    local looped, why = Http.get(base .. "/loop", { timeout_ns = TIMEOUT, version = "2", max_redirects = 3 })
    assert(looped == nil and why.message:find("max_redirects, 3", 1, true) ~= nil, tostring(why))
    local down, refused = Http.get(base .. "/down", { timeout_ns = TIMEOUT, version = "2", redirect_protocols = { "https" } })
    assert(down == nil and refused.message:find("scheme opts.redirect_protocols", 1, true) ~= nil, tostring(refused))
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_certificate_no_root_signs_fails()
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 200 }
  end, function(base: string)
    local got, why = Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" })
    assert(got == nil, "a certificate of the test CA verified with the default roots")
    assert(why.message ~= "", "no reason")
  end, { "h2" })
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_proxy_that_cannot_be_reached_fails_naming_its_variable()
  assert(Env.with("https_proxy", "http://127.0.0.1:1", function()
    Poll.run(function()
      local got, why = Http.get("https://example.invalid/", { timeout_ns = TIMEOUT, version = "2" })
      assert(got == nil and why.message:find("http: the proxy at 127.0.0.1 port 1, which https_proxy names: ", 1, true) ~= nil, tostring(why))
    end)
  end))
end

--- Accepts one connection at `listener`, takes a CONNECT and joins it
--- to `port` of this machine; the CONNECT.
local function tunnelled(listener: Net.Listener, port: integer): string
  local near <close> = assert(listener:accept())
  local head = ""
  while head:find("\r\n\r\n", 1, true) == nil do
    local chunk, _ = near:read()
    if not (chunk is string) then return head end
    head = head .. chunk
  end
  assert(near:write("HTTP/1.1 200 OK\r\n\r\n"))
  local far <close> = assert(Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = TIMEOUT }))
  local back = Poll.spawn(function()
    local _, _ = Stream.copy(far, near)
  end)
  local _, _ = Stream.copy(near, far)
  back:cancel()
  local _, _ = back:join()
  return head
end

local function test_a_request_goes_through_a_proxy_by_connect_over_tls_and_in_the_clear()
  for _, scheme in ipairs({ "https", "http" }) do
    local said = serving(function(req: Server.Request): Server.Reply
      return { status = 200, body = req.version .. " " .. tostring(req.headers["host"]) }
    end, function(base: string)
      local port = assert(math.tointeger(tonumber((base:match("%d+$")))))
      local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
      local asked = ""
      local proxy = Poll.spawn(function() asked = tunnelled(listener, port) end)
      assert(Env.with(scheme .. "_proxy", "http://127.0.0.1:" .. tostring(listener.address.port), function()
        local got, why = Http.get(scheme .. "://node.a.test:8443/", { timeout_ns = TIMEOUT, version = "2", ca = TlsFixture.read("ca.pem") })
        assert(got ~= nil, tostring(why))
        assert(got.body == "HTTP/2 node.a.test:8443", got.body)
      end))
      -- The request's connection is kept, so its tunnel stays open.
      proxy:cancel()
      assert(proxy:join())
      assert(asked:find("CONNECT node.a.test:8443 HTTP/1.1\r\n", 1, true) == 1, asked)
    end, if scheme == "https" then { "h2" } else nil end)
    assert(#said == 0, table.concat(said, "\n"))
  end
end

local function test_options_are_refused_at_the_callers_line()
  local ok, why = pcall(function()
    local _, _ = Http.get("http://127.0.0.1:1/", { timeout_ns = -5, version = "2" })
  end)
  assert(not ok and tostring(why):find("h2_fetch_test", 1, true) ~= nil, tostring(why))
end

--- Serves one connection at a listener of its own, its request answered by
--- `frames` and then `trickle` every 20 ms, or nothing where it is nil,
--- while `fn` runs with its URL.
local function trickling(frames: {H2.Frame}, trickle: H2.Frame?, fn: function(url: string))
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = TIMEOUT }))
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      assert(conn:write(H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" })))
      -- The preface and the request, read at least in part.
      local asked, unread = conn:read(65536)
      assert(asked is string, tostring(unread))
      for _, frame in ipairs(frames) do
        assert(conn:write(H2.frame(frame)))
      end
      -- Until the client gives up and closes.
      while true do
        if trickle ~= nil then
          if not conn:write(H2.frame(trickle)) then break end
          assert(Clock.sleep(Clock.ms(20)))
        else
          local chunk, _ = conn:read(65536)
          if chunk == nil or chunk == false then break end
        end
      end
    end)
    fn(("http://127.0.0.1:%d/"):format(listener.address.port!))
    assert(server:join(TIMEOUT))
  end)
end

--- With no deadline, a server that answers with nothing, or with PINGs, or
--- with a body that trickles, is caught by the stall guard: any frame it
--- sends would hold a guard of silence open.
local function test_a_trickling_server_fails_by_the_stall_guard_with_no_deadline()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local opts: Http.OpenOptions = { timeout_ns = Http.FOREVER, version = "2", low_speed_bytes = 1000, low_speed_ns = Clock.ms(300) }
  local said = "under opts.low_speed_bytes, 1000 a second, for 0.3 s"
  local function unanswered(url: string)
    local got, why = Http.open(url, opts)
    assert(got == nil and why.kind == "timeout" and why.message:find(said, 1, true) ~= nil, tostring(why))
  end
  trickling({}, nil, unanswered)
  trickling({}, { type = H2.PING, flags = 0, stream = 0, payload = ("p"):rep(8) }, unanswered)
  -- 0x88 is `:status: 200` in HPACK's static table.
  trickling({ { type = H2.HEADERS, flags = H2.END_HEADERS, stream = 1, payload = "\x88" } },
    { type = H2.DATA, flags = 0, stream = 1, payload = "x" }, function(url: string)
      local response <close> = assert(Http.open(url, opts))
      local text, why = Stream.read_all(response)
      assert(text == nil and why.kind == "timeout" and why.message:find(said, 1, true) ~= nil, tostring(why))
      local more, still = response:read()
      assert(more == nil and still.kind == "timeout", tostring(still))
    end)
end

--- The time a caller takes between two reads is no stall of the server's.
local function test_a_slow_reader_is_not_caught_by_the_stall_guard()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local said = serving(function(_: Server.Request): Server.Reply
    return { status = 200, body = ("x"):rep(3000) }
  end, function(base: string)
    local response <close> = assert(Http.open(base .. "/", {
      timeout_ns = TIMEOUT, version = "2", low_speed_bytes = 1000, low_speed_ns = Clock.ms(200),
    }))
    local size = 0
    while true do
      local chunk, why = response:read(1000)
      if chunk == nil then error(why) end
      if chunk == false then break end
      size = size + #chunk
      assert(Clock.sleep(Clock.ms(300)))
    end
    assert(size == 3000, tostring(size))
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

--- Spaces and tabs inside a value stay; only its ends are trimmed.
local function test_a_long_inner_run_of_spaces_is_kept_and_the_ends_trimmed()
  local inner = "a" .. (" "):rep(40000) .. "b"
  local seen: string? = nil
  local said = assert(Server.serving({ limits = { line_bytes = 65536 }, handle = function(req: Server.Request): Server.Reply
    seen = req.headers["x-long"]
    return { status = 200, body = "ok" }
  end }, function(address: Net.Address)
    local got = assert(Http.get(("http://127.0.0.1:%d"):format(address.port!), { timeout_ns = TIMEOUT, version = "2", headers = { ["X-Long"] = " \t" .. inner .. " " } }))
    assert(got.status == 200)
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(seen == inner)
end

--- Options are checked on version 2 too.
local function test_redirect_options_out_of_range_raise_at_the_caller()
  for _, most in ipairs({ -1, 40000 }) do
    local ok, why = pcall(function()
      local _, _ = Http.get("http://127.0.0.1:1/", { timeout_ns = TIMEOUT, version = "2", max_redirects = most })
    end)
    assert(not ok and tostring(why):find("max_redirects", 1, true) ~= nil and
        tostring(why):find("h2_fetch_test", 1, true) ~= nil, tostring(why))
  end
end

--- A client certificate (`opts.identity`) reaches a server that asks
--- for one; without it, a server that requires one refuses.
local function test_an_identity_is_presented_to_a_server_that_asks()
  HttpsFixture.serving(function(req: Server.Request): Server.Reply
    local info = req.tls
    local peer = info and info.peer
    return { status = 200, body = if peer ~= nil and peer.verified then peer.uris[1] or "?" else "none" end }
  end, function(base: string)
    local opts: Http.GetOptions = {
      timeout_ns = TIMEOUT, version = "2", roots = "none", ca = TlsFixture.read("ca.pem"),
      identity = TlsFixture.pair("client"),
    }
    local got = assert(Http.get(base, opts))
    assert(got.status == 200 and got.body == "spiffe://cosmic.test/client", got.body)
    local refused, why = Http.get(base, { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = TlsFixture.read("ca.pem") })
    assert(refused == nil and tostring(why):find("certificate required", 1, true) ~= nil, tostring(why))
  end, { alpn = { "h2" }, clients = { ca = TlsFixture.read("client-ca.pem"), required = true } })
end

--- Only the first origin is shown the identity, a redirect back to it
--- included: A redirects to B (one server listening
--- at two ports, so two origins), which redirects back to A.
local function test_an_identity_is_not_shown_to_another_origin_a_redirect_leads_to()
  local a = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local b = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local a_base = "https://127.0.0.1:" .. tostring(assert(a.address.port))
  local b_base = "https://127.0.0.1:" .. tostring(assert(b.address.port))
  local seen: mut {string} = {}
  local troubles = assert(Server.serving({
    listening = { a, b },
    tls = Tls.certs(Tls.static({ TlsFixture.pair("b") }),
      { alpn = { "h2", "http/1.1" }, clients = { ca = TlsFixture.read("client-ca.pem"), required = false } }),
    handle = function(req: Server.Request): Server.Reply
      local info = req.tls
      local peer = info and info.peer
      seen[#seen + 1] = req.path .. " " .. (if peer ~= nil and peer.verified then "client" else "none" end)
      if req.path == "/" then return { status = 302, headers = { Location = b_base .. "/b" } } end
      if req.path == "/b" then
        return { status = 302, headers = { Location = a_base .. "/back" } }
      end
      return { status = 200, body = "ok" }
    end,
  }, function(_: Net.Address)
    local versions: {Http.Version} = { "1.1", "2" }
    for _, version in ipairs(versions) do
      local got = assert(Http.get(a_base .. "/", {
        timeout_ns = TIMEOUT, version = version, roots = "none", ca = TlsFixture.read("ca.pem"),
        identity = TlsFixture.pair("client"),
      }))
      assert(got.status == 200 and got.body == "ok", got.body)
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local said = table.concat(seen, ", ")
  assert(said == ("/ client, /b none, /back client, "):rep(2):sub(1, -3), said)
end

--- `opts.pin` names the key of the URL's origin: a redirect to another
--- fails before that one is reached.
local function test_a_redirect_to_another_origin_fails_with_a_pin()
  local a = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local b = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local a_base = "https://127.0.0.1:" .. tostring(assert(a.address.port))
  local b_base = "https://127.0.0.1:" .. tostring(assert(b.address.port))
  local seen: mut {string} = {}
  local troubles = assert(Server.serving({
    listening = { a, b },
    tls = Tls.certs(Tls.static({ TlsFixture.pair("b") }), { alpn = { "h2" } }),
    handle = function(req: Server.Request): Server.Reply
      seen[#seen + 1] = req.path
      return { status = 302, headers = { Location = b_base .. "/b" } }
    end,
  }, function(_: Net.Address)
    local got, why = Http.get(a_base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = TlsFixture.read("ca.pem"),
      pin = assert(Http.public_key_pin(TlsFixture.read("b.pem"))) })
    assert(got == nil and tostring(why):find("whose key opts.pin does not pin", 1, true) ~= nil, tostring(why))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(table.concat(seen, ", ") == "/", table.concat(seen, ", "))
end

--- Serves `handle` over HTTP/2 while `fn` runs with the base URL, and
--- returns how many connections the requests came on.
local function connections(handle: function(Server.Request): Server.Reply, fn: function(base: string), alpn?: {string}): integer
  local peers: mut {string: boolean} = {}
  local n = 0
  local said = serving(function(req: Server.Request): Server.Reply
    local peer = tostring(req.peer!.port)
    if peers[peer] == nil then
      peers[peer], n = true, n + 1
    end
    return handle(req)
  end, fn, alpn)
  assert(#said == 0, table.concat(said, "\n"))
  return n
end

local function ok(_: Server.Request): Server.Reply
  return { status = 200, body = "ok" }
end

local function test_requests_one_after_another_use_one_connection()
  assert(connections(ok, function(base: string)
    for i = 1, 5 do
      local got = assert(Http.get(base .. "/" .. tostring(i), { timeout_ns = TIMEOUT, version = "2" }))
      assert(got.body == "ok", got.body)
    end
    local post = assert(Http.request("POST", base .. "/", { timeout_ns = TIMEOUT, version = "2", body = ("x"):rep(200000) }))
    assert(post.status == 200)
  end) == 1)
  local ca = TlsFixture.read("ca.pem")
  assert(connections(ok, function(base: string)
    for _ = 1, 3 do
      assert(assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = ca })).body == "ok")
    end
  end, { "h2" }) == 1)
end

local function test_requests_at_one_time_share_a_connection()
  local together, most = 0, 0
  assert(connections(function(_: Server.Request): Server.Reply
    together = together + 1
    most = math.max(most, together)
    local _, _ = Clock.sleep(Clock.ms(50))
    together = together - 1
    return { status = 200, body = "ok" }
  end, function(base: string)
    local tasks: mut {Poll.Task} = {}
    for i = 1, 8 do
      tasks[i] = Poll.spawn(function()
        assert(assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" })).body == "ok")
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end) == 1)
  assert(most > 1, "no two were served at one time")
end

local function test_requests_with_other_options_share_no_connection()
  assert(connections(ok, function(base: string)
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT }))
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
      return Net.connect(Net.tcp(host, port))
    end }))
  end) == 3)
end

local function test_requests_with_other_tls_options_share_no_connection()
  local ca = TlsFixture.read("ca.pem")
  local n = connections(ok, function(base: string)
    for _ = 1, 2 do
      assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = ca }))
      assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = ca, classical = true }))
      assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", roots = "none", ca = ca, identity = TlsFixture.pair("a") }))
      assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", ca = ca }))
    end
  end, { "h2" })
  assert(n == 4, tostring(n))
end

--- The server answers none until all have come.
local function test_requests_with_a_body_run_on_connections_of_their_own()
  local come = 0
  local n = connections(function(_: Server.Request): Server.Reply
    come = come + 1
    while come < 3 do assert(Clock.sleep(Clock.ms(1))) end
    return { status = 200 }
  end, function(base: string)
    local tasks: mut {Poll.Task} = {}
    for i = 1, 3 do
      tasks[i] = Poll.spawn(function()
        assert(Http.request("POST", base .. "/", { timeout_ns = TIMEOUT, version = "2", body = "x" }))
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end)
  assert(n == 3, tostring(n))
end

--- A coroutine of a task's own cannot wait: the connection is closed
--- there, not kept, and the run ends.
local function test_a_response_closes_in_a_coroutine_of_a_task()
  local n = connections(ok, function(base: string)
    for _ = 1, 2 do
      local response = assert(Http.open(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
      assert(Clock.sleep(Clock.ms(20)))
      local ran, why = coroutine.resume(coroutine.create(function() assert(response:close()) end))
      assert(ran, tostring(why))
    end
  end)
  assert(n == 2, tostring(n))
end

--- What is refused unsent, and a redirect's body, leave the connection
--- to the next request.
local function test_a_refused_request_and_a_redirect_keep_the_connection()
  local n = connections(function(req: Server.Request): Server.Reply
    if req.path == "/from" then
      return { status = 302, headers = { ["Location"] = "/to" }, body = ("moved "):rep(1000) }
    end
    return { status = 200, body = "ok" }
  end, function(base: string)
    assert(assert(Http.get(base .. "/from", { timeout_ns = TIMEOUT, version = "2" })).body == "ok")
    local got, why = Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2", headers = { TE = "gzip" } })
    assert(got == nil and why!.message:find("te is not", 1, true) ~= nil, tostring(why))
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
  end)
  assert(n == 1, tostring(n))
end

--- The first response is closed, and the third request timed out, before
--- its stream ended.
local function test_a_connection_whose_stream_did_not_end_serves_no_later_request()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  assert(connections(function(req: Server.Request): Server.Reply
    if req.path == "/slow" then local _, _ = Clock.sleep(Clock.ms(300)) end
    return { status = 200, body = if req.path == "/large" then ("x"):rep(8 << 20) else "ok" end }
  end, function(base: string)
    local opened = assert(Http.open(base .. "/large", { timeout_ns = TIMEOUT, version = "2" }))
    assert(opened:close())
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
    local late, why = Http.get(base .. "/slow", { timeout_ns = Clock.ms(50), version = "2" })
    assert(late == nil and why!.kind == "timeout", tostring(why))
    assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
  end) == 3)
end

--- A request's timeout ends its stream, not the ones beside it.
local function test_a_timeout_leaves_the_other_requests_of_its_connection()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local n = connections(function(_: Server.Request): Server.Reply
    local _, _ = Clock.sleep(Clock.ms(300))
    return { status = 200, body = "ok" }
  end, function(base: string)
    local beside = ""
    local task = Poll.spawn(function()
      beside = assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" })).body
    end)
    local _, _ = Clock.sleep(Clock.ms(50))
    local late, why = Http.get(base .. "/", { timeout_ns = Clock.ms(50), version = "2" })
    assert(late == nil and why!.kind == "timeout", tostring(why))
    assert(task:join())
    assert(beside == "ok", beside)
  end)
  assert(n == 1, tostring(n))
end

local function test_a_body_read_to_its_end_stays_ended()
  local _ = connections(ok, function(base: string)
    local response <close> = assert(Http.open(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
    assert(assert(Stream.read_all(response)) == "ok")
    for _ = 1, 2 do
      assert(response:read() == false)
    end
  end)
end

--- Runs `fn` with an address where each connection is served by
--- `serve`, given its number.
local function peers(serve: function(conn: Net.Conn, n: integer), fn: function(base: string)): integer
  local n = 0
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  Poll.run(function()
    local accepting = Poll.spawn(function()
      while true do
        local conn, _ = listener:accept()
        if conn == nil then return end
        n = n + 1
        local mine = n
        local _ = Poll.spawn(function()
          conn:set_timeout(TIMEOUT)
          serve(conn, mine)
          local _, _ = conn:close()
        end)
      end
    end)
    fn(("http://127.0.0.1:%d/"):format(listener.address.port!))
    accepting:cancel()
  end)
  return n
end

--- The next frame, nil at the connection's end.
local function received(frames: H2.Frames): H2.Frame?
  local f, _ = frames:next()
  return if f ~= nil and f ~= false then f else nil end
end

--- Reads the preface and frames up to `count` requests of no body, and
--- answers each with a 200 of no body, whose HEADERS have `flags`
--- (END_STREAM by default).
local function answer_some(conn: Net.Conn, count: integer, flags?: integer): H2.Frames
  local preface = ""
  while #preface < #H2.PREFACE do
    local more, why = conn:read(#H2.PREFACE - #preface)
    if more == nil or more == false then error("no preface: " .. tostring(why)) end
    preface = preface .. more
  end
  local frames = H2.frames(conn, 1 << 20)
  assert(conn:write(H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" })))
  local left = count
  while left > 0 do
    local f = assert(received(frames))
    if f.type == H2.HEADERS then
      left = left - 1
      -- 0x88 is ":status 200" of HPACK's static table.
      assert(conn:write(H2.frame({ type = H2.HEADERS, flags = (flags or H2.END_STREAM) | H2.END_HEADERS, stream = f.stream, payload = "\x88" })))
    end
  end
  return frames
end

--- The server ends the kept connection: seen before the next request is
--- sent, it goes on a new one.
local function test_a_kept_connection_the_server_ended_gives_way_to_a_new_one()
  local n = peers(function(conn: Net.Conn, _: integer)
    local _ = answer_some(conn, 1)
    assert(conn:write(H2.frame({ type = H2.GOAWAY, flags = 0, stream = 0, payload = string.pack(">I4I4", 1, 0) })))
  end, function(base: string)
    for _ = 1, 2 do
      assert(assert(Http.get(base, { timeout_ns = TIMEOUT, version = "2" })).status == 200)
      local _, _ = Clock.sleep(Clock.ms(30))
    end
  end)
  assert(n == 2, tostring(n))
end

--- The server takes the second request and ends the connection: a GET
--- goes again, a POST does not, but where a GOAWAY says that the server
--- did not act on it.
local function test_only_a_request_the_server_did_not_act_on_goes_again()
  for _, case in ipairs({
      { method = "GET", refuses = false, served = true },
      { method = "POST", refuses = false, served = false },
      { method = "POST", refuses = true, served = true },
  }) do
    local n = peers(function(conn: Net.Conn, n: integer)
      local frames = answer_some(conn, 1)
      if n == 1 then
        while true do
          local f = received(frames)
          if f == nil or f.type == H2.HEADERS then break end
        end
        if case.refuses then
          assert(conn:write(H2.frame({ type = H2.GOAWAY, flags = 0, stream = 0, payload = string.pack(">I4I4", 1, 0) })))
        end
      end
    end, function(base: string)
      local opts: Http.RequestOptions = { timeout_ns = TIMEOUT, version = "2" }
      assert(Http.request(case.method, base, opts))
      local got, why = Http.request(case.method, base, opts)
      assert((got ~= nil) == case.served, case.method .. ": " .. tostring(why))
    end)
    assert(n == (if case.served then 2 else 1 end), case.method .. ": " .. tostring(n))
  end
end

--- Outside a run each request has a run of its own, and the connection
--- outlives the first.
local function test_a_kept_connection_serves_a_later_run_and_holds_none()
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local base = ("http://127.0.0.1:%d/"):format(listener.address.port!)
  local taken: Net.Conn? = nil
  local frames: H2.Frames? = nil
  for round = 1, 2 do
    Poll.run(function()
      local server = Poll.spawn(function()
        local conn = taken
        if conn == nil then
          conn = assert(listener:accept())
          taken = conn
          frames = answer_some(conn, 1)
          return
        end
        while true do
          local f = assert(received(assert(frames)))
          if f.type == H2.HEADERS then
            assert(f.stream == 3, tostring(f.stream))
            assert(conn:write(H2.frame({ type = H2.HEADERS, flags = H2.END_STREAM | H2.END_HEADERS, stream = 3, payload = "\x88" })))
            return
          end
        end
      end)
      local got, why = Http.get(base, { timeout_ns = TIMEOUT, version = "2" })
      assert(got ~= nil and got.status == 200, tostring(round) .. ": " .. tostring(why))
      assert(server:join())
    end)
  end
  assert(assert(taken):close())
end

--- A task killed as it reads a body, and one that holds a response open:
--- neither the kill nor the run fails.
local function test_a_killed_task_lets_go_of_its_response()
  for _, whole in ipairs({ true, false }) do
    local n = peers(function(conn: Net.Conn, _: integer)
      local frames = answer_some(conn, 1, 0)
      while received(frames) ~= nil do end
    end, function(base: string)
      local opened = false
      local task = Poll.spawn(function()
        local response <close> = assert(Http.open(base, { timeout_ns = Clock.seconds(60), version = "2" }))
        opened = true
        if whole then local _, _ = Stream.read_all(response) end
        local _, _ = Clock.sleep(Clock.seconds(60))
      end)
      while not opened do assert(Clock.sleep(Clock.ms(1))) end
      assert(Clock.sleep(Clock.ms(5)))
      task:kill()
    end)
    assert(n == 1, tostring(n))
  end
end

--- The peer reads none of the body, so the client's writer waits in a
--- write: a close in a coroutine that is no task ends it all the same,
--- which the peer sees as its own writes fail.
local function test_a_close_in_a_coroutine_ends_a_write_that_waits()
  local gone = false
  local _ = peers(function(conn: Net.Conn, _: integer)
    local _ = answer_some(conn, 1, 0)
    assert(conn:write(H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = string.pack(">I2I4", 4, 1 << 30) })))
    assert(conn:write(H2.frame({ type = H2.WINDOW_UPDATE, flags = 0, stream = 0, payload = string.pack(">I4", 1 << 30) })))
    for _ = 1, 500 do
      assert(Clock.sleep(Clock.ms(10)))
      if not conn:write(H2.frame({ type = H2.PING, flags = H2.ACK, stream = 0, payload = ("p"):rep(8) })) then
        gone = true
        return
      end
    end
  end, function(base: string)
    local response = assert(Http.open(base, { timeout_ns = Clock.seconds(60), version = "2", method = "POST", body = ("x"):rep(32 << 20) }))
    assert(Clock.sleep(Clock.ms(50)))
    local ran, why = coroutine.resume(coroutine.create(function() assert(response:close()) end))
    assert(ran, tostring(why))
  end)
  assert(gone, "the connection stayed open")
end

--- The same over TLS on a dialed connection, whose own close waits for
--- what it queued to go: a kill, and a close in a coroutine, wait for
--- nothing.
local function test_a_stalled_write_over_a_dialed_tls_connection_ends_at_once()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  for _, killed in ipairs({ true, false }) do
    local case = if killed then "killed" else "closed in a coroutine" end
    local stacks = NetstackFixture.pair()
    local certs = Tls.certs(Tls.static({ TlsFixture.pair("a") }), { alpn = { "h2" } })
    local listener = assert(stacks.b:listen(443))
    local gone = false
    Poll.run(function()
      local _ = Poll.spawn(function() stacks.a:run() end)
      local _ = Poll.spawn(function() stacks.b:run() end)
      local serving_it = Poll.spawn(function()
        local conn = assert(listener:accept())
        assert(conn:serve_tls(certs))
        local _ = answer_some(conn, 1, 0)
        assert(conn:write(H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = string.pack(">I2I4", 4, 1 << 30) })))
        assert(conn:write(H2.frame({ type = H2.WINDOW_UPDATE, flags = 0, stream = 0, payload = string.pack(">I4", 1 << 30) })))
        for _ = 1, 500 do
          assert(Clock.sleep(Clock.ms(10)))
          if not conn:write(H2.frame({ type = H2.PING, flags = H2.ACK, stream = 0, payload = ("p"):rep(8) })) then
            gone = true
            break
          end
        end
        local _, _ = conn:abort()
      end)
      local held: Http.Response? = nil
      local task = Poll.spawn(function()
        local response <close> = assert(Http.open("https://localhost/", {
          timeout_ns = Clock.seconds(60), version = "2", method = "POST", body = ("x"):rep(32 << 20),
          roots = "none", ca = TlsFixture.read("ca.pem"),
          dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
            return stacks.a:dial("100.64.0.2", port, { timeout_ns = TIMEOUT })
          end,
        }))
        held = response
        local _, _ = Clock.sleep(Clock.seconds(60))
      end)
      while held == nil do assert(Clock.sleep(Clock.ms(1))) end
      assert(Clock.sleep(Clock.ms(100)))
      if killed then
        task:kill()
      else
        local response = assert(held)
        local ran, why = coroutine.resume(coroutine.create(function() assert(response:close()) end))
        assert(ran, case .. ": " .. tostring(why))
        task:cancel()
      end
      assert(serving_it:join())
      stacks.a:close()
      stacks.b:close()
    end)
    assert(gone, case .. ": the connection stayed open")
  end
end

--- More at one time than the server takes streams of a connection, 100.
local function test_requests_past_the_stream_limit_share_the_next_connection()
  local n = connections(ok, function(base: string)
    local tasks: mut {Poll.Task} = {}
    for i = 1, 250 do
      tasks[i] = Poll.spawn(function()
        assert(Http.get(base .. "/", { timeout_ns = TIMEOUT, version = "2" }))
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
  end)
  assert(n <= 5, tostring(n))
end

--- One waits for the other's connection, then makes its own: both within
--- its one limit.
local function test_the_connect_limit_holds_for_a_wait_and_a_dial_together()
  local time <close> = Testing.hold()
  local dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
    local _, _ = Clock.sleep(Clock.seconds(60))
    return nil, Failure.new("no answer")
  end
  Poll.run(function()
    for _, late in ipairs({ 0, 200 }) do
      local _ = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(late)))
        local began = time:passed()
        local got, why = Http.get("http://peer.test/", { timeout_ns = TIMEOUT, connect_timeout_ns = Clock.ms(500), version = "2", dial = dial })
        assert(got == nil and why!.kind == "timeout", tostring(why))
        local took = time:passed() - began
        assert(took == Clock.ms(500), tostring(took))
      end)
    end
  end)
end

--- A killed request lets go of its connection, which ends with it.
local function test_a_killed_request_holds_no_run()
  local n = peers(function(conn: Net.Conn, _: integer)
    local frames = answer_some(conn, 0)
    while true do
      if received(frames) == nil then return end
    end
  end, function(base: string)
    local task = Poll.spawn(function()
      local _, _ = Http.get(base, { timeout_ns = Clock.seconds(60), version = "2" })
    end)
    local _, _ = Clock.sleep(Clock.ms(50))
    task:kill()
  end)
  assert(n == 1, tostring(n))
end

--- One request after another on a kept HTTP/2 connection, each with `sent` bytes of body and an answer of `answered`,
--- the server in the client's own process.
local function exchanges(b: Bench.B, sent: integer, answered: integer)
  local body, answer = ("s"):rep(sent), ("a"):rep(answered)
  local n = b.n
  b.bytes = sent + answered
  local said = serving(function(req: Server.Request): Server.Reply
    assert(#assert(Stream.read_all(req.body)) == sent)
    return { status = 200, body = answer }
  end, function(base: string)
    for _ = 1, n do
      assert(#assert(Http.request("POST", base .. "/", { body = body, timeout_ns = TIMEOUT, version = "2" })).body == answered)
    end
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function bench_send_1_mib(b: Bench.B) exchanges(b, 1 << 20, 0) end
local function bench_receive_1_mib(b: Bench.B) exchanges(b, 0, 1 << 20) end
local function bench_send_and_receive_100_bytes(b: Bench.B) exchanges(b, 100, 100) end
