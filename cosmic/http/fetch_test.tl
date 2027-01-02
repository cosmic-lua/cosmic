--- What [`./cosmic/http/fetch.tl`] does with its connections, and with what a
--- request may show whom: every connection a request opens and does not
--- keep is closed at once, whatever ends the request; the kept ones are
--- so many, and of their run; and a chain of redirects shows a credential
--- to its own origin alone, held to a model of the rule.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local HttpReplyFixture = require("internal.build.http_reply_fixture")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local reply = HttpReplyFixture.whole

--- As [`reply`], of a connection that stays open.
local function kept_reply(body: string): string
  return ("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s"):format(#body, body)
end

--- A server of this machine, by [`with_server`].
local record Served
  port: integer
  --- How many connections came, and of how many the client's end closed.
  mut came: integer
  mut ended: integer
  --- What each request's head was.
  heads: mut {string}
end

--- Runs `client` with a server that answers each request on each
--- connection with what `answer` gives for its head, and then says nothing.
local function with_server(answer: function(head: string): string, client: function(Served))
  -- The collector would close what no one holds, and hide a leak.
  collectgarbage("stop")
  local _restart <close> = Defer.new(function() collectgarbage("restart") end)
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local served: Served = { port = assert(listener.address.port), came = 0, ended = 0, heads = {} }
    local tasks: mut {Poll.Task} = {}
    local function serve(conn: Net.Conn)
      local held = ""
      while true do
        local chunk, _ = conn:read()
        if not (chunk is string) then
          served.ended = served.ended + 1
          return
        end
        held = held .. chunk
        local _, stop = held:find("\r\n\r\n", 1, true)
        if stop ~= nil then
          served.heads[#served.heads + 1] = held:sub(1, stop)
          local said = answer(held:sub(1, stop))
          held = held:sub(stop + 1)
          if said ~= "" then local _, _ = conn:write(said) end
        end
      end
    end
    tasks[1] = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        served.came = served.came + 1
        local task = Poll.spawn(function()
          serve(conn)
          local _, _ = conn:close()
        end)
        tasks[#tasks + 1] = task
      end
    end)
    client(served)
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
end

--- Fails unless the server hears soon that all but `kept` of its
--- connections ended.
local function ends_all_but(served: Served, kept: integer, what: string)
  local by = Clock.monotonic_ns() + Clock.seconds(5)
  while served.came - served.ended > kept and Clock.monotonic_ns() < by do
    local _, _ = Clock.sleep(Clock.ms(2))
  end
  assert(served.came - served.ended == kept, ("%s: %d of %d connections are open"):format(what, served.came - served.ended, served.came))
end

local function dial_to(served: Served): function(host: string, port: integer): (Net.Conn) | (nil, Failure)
  return function(_: string, _: integer): (Net.Conn) | (nil, Failure)
    return Net.connect(Net.tcp("127.0.0.1", served.port), { timeout_ns = Clock.seconds(5) })
  end
end

--- A proxy that refuses, answers nonsense or answers nothing has its
--- connection closed as the request fails, not when the collector runs.
local function test_a_proxy_that_opens_no_tunnel_is_left_at_once()
  for scheme, answers in pairs({
      http = { reply("407 Proxy Authentication Required", "", ""), reply("403 Forbidden", "", "no"), "nonsense\r\n\r\n", "" },
      socks5 = { "" },
  }) do
    for i, said in ipairs(answers) do
      with_server(function(_: string): string return said end, function(served: Served)
        assert(Env.with("https_proxy", scheme .. "://127.0.0.1:" .. tostring(served.port), function()
          for n = 1, 3 do
            local got, why = Http.get("https://node.a.test/",
              { timeout_ns = if said == "" then Clock.ms(60) else Clock.seconds(5) end })
            assert(got == nil and tostring(why):find("the proxy at 127.0.0.1", 1, true) ~= nil, tostring(why))
            ends_all_but(served, 0, ("%s answer %d"):format(scheme, i))
            assert(served.came == n, "each request asks the proxy anew")
          end
        end))
      end)
    end
  end
end

--- A connection of `dial`'s is closed as its request fails: in TLS, by
--- its time, for an answer that is none, and for a redirect refused.
local function test_a_failed_request_closes_its_dialed_connection()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local cases: {{url: string, said: string, why: string}} = {
    { url = "https://node.a.test/", said = "", why = "node.a.test port 443 failed" },
    { url = "http://peer.test/", said = "", why = "longer than opts.timeout_ns" },
    { url = "http://peer.test/", said = "nonsense\r\n\r\n", why = "a malformed response" },
    { url = "http://peer.test/", said = reply("302 Found", "Location: ftp://peer.test/\r\nConnection: close\r\n", ""), why = "ftp" },
  }
  for _, case in ipairs(cases) do
    with_server(function(_: string): string return case.said end, function(served: Served)
      local got, why = Http.get(case.url,
        { timeout_ns = if case.said == "" then Clock.ms(300) else Clock.seconds(5) end, dial = dial_to(served) })
      assert(got == nil and tostring(why):find(case.why, 1, true) ~= nil, tostring(why))
      assert(served.came == 1)
      ends_all_but(served, 0, case.why)
    end)
  end
end

--- A dial that answers after its request ended, deaf to the cancel, has
--- its connection closed.
local function test_a_connection_dialed_too_late_is_closed()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  with_server(function(_: string): string return "" end, function(served: Served)
    local late: Net.Conn? = nil
    local got, why = Http.get("http://peer.test/", { timeout_ns = Clock.ms(300), dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
      local conn = assert(dial_to(served)(host, port))
      late = conn
      -- Ends early as it is cancelled, and the dial goes on all the same.
      local _, _ = Clock.sleep(Clock.seconds(10))
      return conn
    end })
    assert(got == nil and why.kind == "timeout", tostring(why))
    assert(late ~= nil)
    ends_all_but(served, 0, "a late dial")
  end)
end

--- No more than 32 connections are kept, the longest idle closed first,
--- and none once their run ends.
local function test_so_many_connections_are_kept_and_the_rest_closed()
  local conns: mut {Net.Conn} = {}
  with_server(function(_: string): string return kept_reply("ok") end, function(served: Served)
    local dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
      local conn = assert(dial_to(served)(host, port))
      conns[#conns + 1] = conn
      return conn
    end
    local function get(i: integer)
      local got = assert(Http.get(("http://peer-%d.test/"):format(i), { timeout_ns = Clock.seconds(5), dial = dial }))
      assert(got.body == "ok")
    end
    for i = 1, 34 do
      get(i)
    end
    ends_all_but(served, 32, "34 origins")
    assert(not conns[1]!.open and not conns[2]!.open and conns[3]!.open, "the longest idle go first")
    get(3)
    assert(#conns == 34, "one kept is used again")
    get(1)
    assert(#conns == 35 and conns[3]!.open and not conns[4]!.open, "one used again is idle for less time")
  end)
  for i, conn in ipairs(conns) do
    assert(not conn.open, ("connection %d outlived its run"):format(i))
  end
end

--- A kept connection that something came on is closed as the next request
--- passes over it.
local function test_a_kept_connection_passed_over_is_closed()
  local conns: mut {Net.Conn} = {}
  with_server(function(_: string): string return kept_reply("ok") .. "more" end, function(served: Served)
    local dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
      local conn = assert(dial_to(served)(host, port))
      conns[#conns + 1] = conn
      return conn
    end
    for _ = 1, 3 do
      local _, _ = Http.get("http://peer.test/", { timeout_ns = Clock.seconds(5), dial = dial })
      local _, _ = Clock.sleep(Clock.ms(5))
    end
    assert(#conns == 3)
    ends_all_but(served, if conns[3]!.open then 1 else 0 end, "passed over")
  end)
end

--- Http options of TLS part no plain request from another's connection.
local function test_a_plain_connection_is_shared_whatever_the_tls_options()
  with_server(function(_: string): string return kept_reply("ok") end, function(served: Served)
    local dial = dial_to(served)
    for _, opts in ipairs({ { classical = true }, { classical = false } }) do
      assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(5), dial = dial, classical = opts.classical }))
    end
    assert(served.came == 1, tostring(served.came))
  end)
end

--- The method and the body of each hop after each redirect, as curl's.
local function test_the_method_and_the_body_after_each_redirect()
  for _, status in ipairs({ 301, 302, 303, 307, 308 }) do
    for _, method in ipairs({ "GET", "HEAD", "POST", "PUT", "DELETE" }) do
      -- A HEAD carries no body.
      for _, body in ipairs(if method == "HEAD" then { "" } else { "", "sent" } end) do
        local got, why = Http.open("http://a.test/", { timeout_ns = Clock.seconds(5), method = method,
          body = if body ~= "" then body else nil end,
          script = { reply(tostring(status) .. " Moved", "Location: /next\r\n", ""), reply("200 OK", "", "") } })
        assert(got ~= nil, tostring(why))
        local turned = (status == 303 and method ~= "HEAD") or (status <= 302 and method == "POST")
        local wanted = if turned then "GET" else method end
        local sent = got:sent()
        local next_hop = sent:match("(%u+ /next .*)$") or sent
        local what = ("%s after %d"):format(method, status)
        assert(next_hop:find("^" .. wanted .. " /next ") ~= nil, what .. ": " .. sent)
        local again = body ~= "" and not turned
        assert((next_hop:find("\r\n\r\nsent$") ~= nil) == again, what .. ": " .. sent)
        -- A POST with no body names a type too.
        local typed = again or wanted == "POST"
        assert((next_hop:find("\r\nContent-Type: ", 1, true) ~= nil) == typed, what .. ": " .. sent)
      end
    end
  end
end

--- As many redirects as `max_redirects` says are followed, and no more.
local function test_the_last_redirect_allowed_is_followed()
  for hops = 0, 3 do
    local script: mut {string} = {}
    for _ = 1, hops do
      script[#script + 1] = reply("302 Found", "Location: /next\r\n", "")
    end
    script[#script + 1] = reply("200 OK", "", "")
    local got, why = Http.open("http://a.test/", { timeout_ns = Clock.seconds(5), max_redirects = 2, script = script })
    assert((got ~= nil) == (hops <= 2), ("%d redirects: %s"):format(hops, tostring(why)))
  end
end

--- A header named twice, in two cases, says two things, and is refused.
local function test_a_header_named_in_two_cases_is_refused()
  local got, why = Http.open("http://a.test/", { timeout_ns = Clock.seconds(5), headers = { ["X-A"] = "1", ["x-a"] = "2" }, script = {} })
  assert(got == nil and tostring(why):find("opts.headers names x-a twice", 1, true) ~= nil, tostring(why))
end

--- Chains of redirects among three origins, some with a user in their
--- URL, held to the rule: each hop is shown the caller's own fields only
--- where no hop before it left the first origin, and of the users those
--- of its own origin alone, since the last hop from another.
local function test_a_chain_of_redirects_shows_each_origin_its_own_credentials()
  local hosts <const> = { "a.test", "b.test", "a.test:8080" }
  for seed = 1, 400 do
    local draw = Rand.new(seed)
    local own = draw:int(1, 2) == 1
    local function url(host: integer, user: integer, path: integer): string
      return "http://" .. (if user > 0 then ("u%d:p@"):format(user) else "" end) .. hosts[host]! .. "/" .. tostring(path)
    end
    local script: mut {string} = {}
    local at, user = 1, if draw:int(1, 2) == 1 then 100 else 0 end
    local start = url(at, user, 0)
    -- What the model says each hop is sent as Authorization, and whether the caller's X-Key goes.
    local callers = true
    local shown = if own then "Bearer own" elseif user > 0 then "Basic " .. Codec.base64("u100:p") else "" end
    local wanted: mut {{string}} = { { shown, "key" } }
    local said = start
    for hop = 1, draw:int(1, 6) do
      local to = draw:int(1, 3)
      user = if draw:int(1, 2) == 1 then hop else 0 end
      local location = if to == at and user == 0 and draw:int(1, 2) == 1 then "/" .. tostring(hop) else url(to, user, hop) end
      script[#script + 1] = reply("302 Found", "Location: " .. location .. "\r\n", "")
      if to ~= at then callers, shown = false, "" end
      if user > 0 and not (callers and own) then
        shown = "Basic " .. Codec.base64(("u%d:p"):format(user))
      end
      at = to
      wanted[#wanted + 1] = { shown, if callers then "key" else "" end }
      said = said .. " " .. location
    end
    script[#script + 1] = reply("200 OK", "", "")
    local headers: {string: string} = if own then { Authorization = "Bearer own", ["X-Key"] = "key" } else { ["X-Key"] = "key" } end
    local got = assert(Http.open(start, { timeout_ns = Clock.seconds(5), headers = headers, script = script }))
    local n = 0
    for head in got:sent():gmatch("(GET .-\r\n)\r\n") do
      local want = wanted[n + 1]!
      n = n + 1
      local sent = head:match("\r\nAuthorization: ([^\r]*)") or ""
      assert(sent == want[1], ("%s: hop %d is sent %q, not %q"):format(said, n - 1, sent, want[1]))
      assert((head:match("\r\nX%-Key: ([^\r]*)") or "") == want[2], ("%s: hop %d's key"):format(said, n - 1))
    end
    assert(n == #wanted, said)
  end
end
