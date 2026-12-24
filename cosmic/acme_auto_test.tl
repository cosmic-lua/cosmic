--- [`Acme.auto`] against the fake ACME server of internal/build/acme_fixture.tl,
--- whose check of an http-01 challenge fetches the response from the
--- server under test, at its `clear` listener, while that server waits
--- for its first certificate. The certificate the fake CA hands back is
--- testdata/tls's `d.pem`, for `localhost` alone and signed by its own
--- key, `a.key`, so the test gives [`Acme.auto`] that key and its client
--- trusts `d.pem` itself.

local Acme = require("cosmic.acme")
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local sys = require("cosmic.sys")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local acme_fixture = require("internal.build.acme_fixture")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local BASE <const> = acme_fixture.BASE
local type FakeCa = acme_fixture.Server

--- How long a request here waits for what the server never fails to do.
local WAIT <const> = Clock.seconds(20)

--- Where the clear listener of a server under test listens: 127.0.0.1 at
--- `port`, which is 0 until it listens. The server listens at port 0 and
--- sets it in `on_listen`, before its first load, so no other process
--- can take the port between a choice of it and the listen.
local record Clear
  mut port: integer
end

--- The `on_listen` that sets `clear.port` to the port of the server's
--- `clear` listener, the address after its one TLS listener.
local function listens(clear: Clear): function(addresses: {Net.Address}, server: Net.Server)
  return function(addresses: {Net.Address}, _server: Net.Server)
    clear.port = assert(assert(addresses[2]).port)
  end
end

--- A fake CA that issues `d.pem` once its check of each http-01
--- challenge fetches the right response from 127.0.0.1 at `clear.port`.
local function fake_ca(clear: Clear): FakeCa
  local ca = acme_fixture.new_server()
  ca.chain = TlsFixture.read("d.pem")
  ca.check = function(_domain: string, token: string): string
    assert(clear.port ~= 0, "the CA checked before the clear listener listened")
    local got, _ = Http.get("http://127.0.0.1:" .. tostring(clear.port) .. "/.well-known/acme-challenge/" .. token,
      { timeout_ns = WAIT })
    if got == nil or got.status ~= 200 then return "invalid" end
    if got.body:sub(1, #token + 1) ~= token .. "." then return "invalid" end
    return "valid"
  end
  return ca
end

--- An Auto for `localhost` in `dir`, issuing from `ca`.
local function auto_of(dir: string, ca: FakeCa, names?: {string}): Acme.Auto
  return Acme.auto({
    names = names or { "localhost" }, dir = dir, terms_agreed = true,
    directory = BASE .. "/directory", request = ca.request, pause = acme_fixture.no_pause,
    key = assert(Key.decode(TlsFixture.read("a.key"))),
  })
end

--- What a server of `auto` sent, once it served: the body over
--- HTTPS, and the clear listener's response to a plain request.
local record Served
  mut https: string
  mut redirect: string
  mut ready: boolean
end

--- Serves `auto` at a TLS port and a clear one, which it sets in `clear`,
--- until one HTTPS request and one plain one have been made; returns what
--- they saw, and what [`Server.serve`] returned.
local function serve(auto: Acme.Auto, clear: Clear): Served, boolean, string
  local served: Served = { https = "", redirect = "", ready = false }
  local ok, why = Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    clear = { Net.tcp("127.0.0.1", 0) },
    on_listen = listens(clear),
    tls = auto.certs,
    handle = auto:handler(function(_req: Server.Request): Server.Reply
      return { status = 200, body = "over tls" }
    end),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      served.ready = true
      local port = assert(addresses[1]).port
      local got = assert(Http.get("https://localhost:" .. tostring(port) .. "/", { ca = TlsFixture.read("d.pem"), timeout_ns = WAIT }))
      served.https = got.body
      local plain = assert(Http.get("http://127.0.0.1:" .. tostring(clear.port) .. "/a?b=1",
        { follow = false, timeout_ns = WAIT }))
      served.redirect = tostring(plain.status) .. " " .. tostring(plain.headers["location"])
      server:stop()
    end,
  }
  return served, ok == true, if ok then "" else tostring(why) end
end

local function test_a_first_start_issues_while_the_clear_listener_answers_the_check(tmp: string)
  local dir = tmp .. "/acme"
  local clear: Clear = { port = 0 }
  local served, ok, why = serve(auto_of(dir, fake_ca(clear)), clear)
  assert(ok, why)
  assert(served.https == "over tls", served.https)
  assert(served.redirect == "308 https://127.0.0.1/a?b=1", served.redirect)
  local kept = assert(Fs.read(dir .. "/certificate.pem"))
  assert(kept:find("-----BEGIN CERTIFICATE-----", 1, true) == 1 and kept:find("PRIVATE KEY", 1, true) ~= nil)
  assert((assert(Fs.stat(dir .. "/certificate.pem")).mode & 0x1ff) == 0x180)
  assert((assert(Fs.stat(dir .. "/account.pem")).mode & 0x1ff) == 0x180)
  assert((assert(Fs.stat(dir)).mode & 0x1ff) == 0x1c0)
end

local function test_a_restart_serves_the_kept_certificate_and_asks_the_ca_nothing(tmp: string)
  local dir = tmp .. "/acme"
  local clear: Clear = { port = 0 }
  local _, ok, why = serve(auto_of(dir, fake_ca(clear)), clear)
  assert(ok, why)
  local silent = acme_fixture.new_server()
  silent.request = function(_m: string, url: string, _o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    error("the CA was asked for " .. url)
  end
  local served, restarted, trouble = serve(auto_of(dir, silent), { port = 0 })
  assert(restarted, trouble)
  assert(served.https == "over tls", served.https)
end

local function test_a_kept_certificate_that_misses_a_name_is_issued_again(tmp: string)
  local dir = tmp .. "/acme"
  local clear: Clear = { port = 0 }
  local _, ok, why = serve(auto_of(dir, fake_ca(clear)), clear)
  assert(ok, why)
  local kept = assert(Fs.read(dir .. "/certificate.pem"))
  -- `d.pem` names localhost alone, not other.test.
  local asked = false
  -- Loaded with no server, so nothing responds to a check: the CA passes it.
  local ca = fake_ca(clear)
  ca.check = function(_domain: string, _token: string): string return "valid" end
  local request = ca.request
  ca.request = function(m: string, url: string, o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    asked = true
    return request(m, url, o)
  end
  local auto = auto_of(dir, ca, { "localhost", "other.test" })
  local loaded, refused = auto.certs:load()
  assert(asked, "the CA was not asked")
  -- The fake CA hands back `d.pem` all the same, which is refused and
  -- not kept in place of the one there.
  assert(not loaded and tostring(refused):find("not the names asked for", 1, true) ~= nil, refused)
  assert(assert(Fs.read(dir .. "/certificate.pem")) == kept, "the kept certificate was written over")
end

--- A check the CA finds invalid leaves the server listening, not ready,
--- and is asked for again: the next, which passes, is served.
local function test_a_check_that_fails_is_asked_for_again(tmp: string)
  local dir = tmp .. "/acme"
  local clear: Clear = { port = 0 }
  local ca = fake_ca(clear)
  local check = assert(ca.check)
  local checks = 0
  ca.check = function(domain: string, token: string): string
    checks = checks + 1
    if checks == 1 then return "invalid" end
    return check(domain, token)
  end
  local auto = auto_of(dir, ca)
  local troubles: mut {string} = {}
  local kept_early = false
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) }, clear = { Net.tcp("127.0.0.1", 0) },
    on_listen = listens(clear),
    tls = Tls.certs(auto.source, { retry_ns = Clock.ms(1), again = auto.again }),
    handle = auto:handler(),
    on_error = function(trouble: string)
      troubles[#troubles + 1] = trouble
      kept_early = assert(Fs.status(dir .. "/certificate.pem")).exists
    end,
    on_ready = function(_: {Net.Address}, server: Net.Server) server:stop() end,
  })
  assert(#troubles == 1 and troubles[1]:find("invalid", 1, true) ~= nil, table.concat(troubles, "; "))
  assert(checks == 2 and not kept_early)
  assert(assert(Fs.status(dir .. "/certificate.pem")).exists)
end

--- What may mend by itself is tried again: a CA that does not answer or
--- has a server error, and a `dns.present` that returns why. What the CA
--- refuses, or fails here, is not.
local function test_only_what_may_mend_is_tried_again(tmp: string)
  local function again(name: string, ca: FakeCa, wanted: string, names?: {string}): boolean
    local auto = auto_of(tmp .. "/" .. name, ca, names)
    local loaded, why = auto.certs:load()
    assert(not loaded and tostring(why):find(wanted, 1, true) ~= nil, why)
    return auto.again()
  end
  --- A CA that passes every check, but answers what `path` ends with `status`.
  local function answering(path: string, status: integer): FakeCa
    local ca = fake_ca({ port = 0 })
    ca.check = function(_domain: string, _token: string): string return "valid" end
    local request = ca.request
    ca.request = function(m: string, url: string, o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
      if url:sub(-#path) ~= path then return request(m, url, o) end
      return { status = status, headers = {}, body = "{}" }
    end
    return ca
  end
  local down = acme_fixture.new_server()
  down.request = function(_m: string, _url: string, _o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    return nil, Failure.new("timed out")
  end
  assert(again("down", down, "timed out"))
  assert(again("busy", answering("/directory", 503), "503"))
  assert(not again("refused", answering("/directory", 403), "403"))
  local fine = answering("/none", 500)
  assert(not again("name", fine, "is not a DNS name", { "my_host" }))
  -- The fake CA's leaf names localhost alone: another issue is no better.
  assert(not again("leaf", fine, "not the names asked for", { "other.test" }))
  assert(Fs.mkdirs(tmp .. "/key", 0x1c0))
  assert(Fs.write(tmp .. "/key/account.pem", "no key", 0x180))
  assert(not again("key", fine, "account.pem"))
  -- A directory in the certificate's place: issued, and not kept.
  assert(Fs.mkdirs(tmp .. "/full/certificate.pem/x", 0x1c0))
  assert(not again("full", fine, "certificate.pem"))

  -- No http-01 offered: the authorization left pending waits for no check.
  local other = answering("/none", 500)
  local request = other.request
  other.request = function(m: string, url: string, o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local body, why = request(m, url, o)
    if body == nil then return nil, why end
    return { status = body.status, headers = body.headers, body = (body.body:gsub("http%-01", "other-01")) }
  end
  assert(not again("offer", other, "offers no http-01 challenge"))
  -- The same for a second name, once the first's challenge is presented.
  local second = answering("/none", 500)
  local asked = second.request
  second.request = function(m: string, url: string, o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local body, why = asked(m, url, o)
    if body == nil then return nil, why end
    if body.body:find('"other.test"', 1, true) == nil then return body end
    return { status = body.status, headers = body.headers, body = (body.body:gsub("http%-01", "other-01")) }
  end
  assert(not again("second", second, "offers no http-01 challenge for other.test", { "localhost", "other.test" }))

  local function hooked(present: function(c: Acme.Challenge): (true) | (nil, Failure)): boolean
    local auto = Acme.auto({
      names = { "localhost" }, dir = tmp .. "/hooked", terms_agreed = true, directory = BASE .. "/directory",
      request = fine.request, pause = acme_fixture.no_pause, dns = { present = present },
    })
    assert(not auto.certs:load())
    return auto.again()
  end
  assert(hooked(function(_: Acme.Challenge): (true) | (nil, Failure)
    return nil, Failure.new("the zone is busy")
  end))
  assert(not hooked(function(_: Acme.Challenge): (true) | (nil, Failure) error("a bug") end))
  assert(not hooked(function(_: Acme.Challenge): (true) | (nil, Failure)
    return nil, Failure.coded("not this node's name", 403)
  end))
end

--- A request as a server hands it over, for the handler alone.
local function request_of(path: string, host?: string, query?: string, tls?: boolean): Server.Request
  local headers: mut {string: string} = {}
  if host ~= nil then headers["host"] = host end
  local req: Server.Request = { gone = function(): boolean return false end,
    wait_gone = function(_?: integer): boolean return false end,
    method = "GET", target = path, path = path, query = query or "", version = "HTTP/1.1",
    headers = headers, body = Stream.from_string(""), length = 0,
    tls = if tls == true then { version = "TLSv1.3" } else nil end,
  }
  return req
end

local function test_the_handler_redirects_in_the_clear_and_hands_tls_on(tmp: string)
  local auto = auto_of(tmp .. "/acme", acme_fixture.new_server())
  local handle = auto:handler(function(_req: Server.Request): Server.Reply
    return { status = 204 }
  end)
  local function location(host?: string): string
    local reply = handle(request_of("/x", host))
    return tostring(reply.status) .. " " .. tostring((reply.headers or {})["Location"])
  end
  assert(location("example.com") == "308 https://example.com/x")
  assert(location("example.com:8080") == "308 https://example.com/x")
  assert(location("[::1]:80") == "308 https://[::1]/x")
  assert(handle(request_of("/x")).status == 400)
  assert(handle(request_of("/x", "a b")).status == 400)
  assert(handle(request_of("/x", "example.com:80x")).status == 400)
  assert(handle(request_of("/x", "example.com", "", true)).status == 204)
  assert(auto:answer("/.well-known/acme-challenge/none") == nil)
  local bare = auto:handler()
  assert(bare(request_of("/x", "example.com", "", true)).status == 404)
end

local function test_auto_refuses_options_out_of_shape()
  local ok, why = pcall(Acme.auto, { names = {}, dir = "d", terms_agreed = true })
  assert(not ok and tostring(why):find("names", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Acme.auto, { names = { "a.test" }, dir = "d", terms_agreed = true })
  assert(not ok and tostring(why):find("only with opts.classical = true", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Acme.auto, { names = { "*.a.test" }, dir = "d", terms_agreed = true })
  assert(not ok and tostring(why):find("a wildcard needs opts.dns", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Acme.auto, { names = { "a.test" }, dir = "", terms_agreed = true })
  assert(not ok and tostring(why):find("dir", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Acme.auto, { names = { "a.test" }, dir = "d", terms_agreed = true, key = Key.generate("ed25519") })
  assert(not ok and tostring(why):find("opts.key is a P-256 or RSA key, not ed25519", 1, true) ~= nil, tostring(why))
end

local function test_clear_without_tls_is_refused()
  local ok, why = pcall(function()
    local _, _ = Net.serve({
      listeners = { Net.tcp("127.0.0.1", 0) }, clear = { Net.tcp("127.0.0.1", 0) },
      serve = function(_conn: Net.Conn) end,
    })
  end)
  assert(not ok and tostring(why):find("spec.clear", 1, true) ~= nil, tostring(why))
end

local function test_web_serve_takes_an_auto_as_its_acme(tmp: string)
  local Web = require("cosmic.web")
  local clear: Clear = { port = 0 }
  local auto = auto_of(tmp .. "/acme", fake_ca(clear))
  local app = Web.app{
    routes = { Web.get("/", function(_req: Web.Request): Web.Response
      return Web.text("from the app")
    end) },
  }
  local seen = ""
  assert(Web.serve(app, { server = {
    listeners = { Net.tcp("127.0.0.1", 0) },
    clear = { Net.tcp("127.0.0.1", 0) },
    on_listen = listens(clear),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local tls_port = assert(addresses[1]).port
      local got = assert(Http.get("https://localhost:" .. tostring(tls_port) .. "/", { ca = TlsFixture.read("d.pem"), timeout_ns = WAIT }))
      local plain = assert(Http.get("http://127.0.0.1:" .. tostring(clear.port) .. "/", { follow = false, timeout_ns = WAIT }))
      seen = got.body .. " " .. tostring(plain.status)
      server:stop()
    end,
  }, acme = auto }))
  assert(seen == "from the app 308", seen)
  local ok, why = pcall(function()
    local _, _ = Web.serve(app, { server = { tls = auto.certs }, acme = auto })
  end)
  assert(not ok and tostring(why):find("one of acme, tls and tailnet", 1, true) ~= nil, tostring(why))
end

--- A request in the clear is only redirected, so a route's raised
--- body_limit is not given one: past the server's limit, as under it,
--- it gets the redirect with its body unread. Over TLS the route's limit holds.
local function test_a_clear_request_keeps_the_servers_body_limit_under_acme(tmp: string)
  local Web = require("cosmic.web")
  local clear: Clear = { port = 0 }
  local auto = auto_of(tmp .. "/acme", fake_ca(clear))
  local app = Web.app{
    routes = { Web.post("/up", function(req: Web.Request): Web.Response
      return Web.text(tostring(#assert(req:bytes())))
    end, { body_limit = 1000 }) },
  }
  local seen: mut {string} = {}
  assert(Web.serve(app, { server = {
    limits = { body_bytes = 10 },
    listeners = { Net.tcp("127.0.0.1", 0) },
    clear = { Net.tcp("127.0.0.1", 0) },
    on_listen = listens(clear),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local over_tls = "https://localhost:" .. tostring(assert(addresses[1]).port) .. "/up"
      local in_clear = "http://127.0.0.1:" .. tostring(clear.port) .. "/up"
      local function sent(url: string, size: integer)
        local got = assert(Http.request("POST", url, { body = ("x"):rep(size), ca = TlsFixture.read("d.pem"), follow = false, timeout_ns = WAIT }))
        table.insert(seen, tostring(got.status))
      end
      sent(over_tls, 500)
      sent(in_clear, 5)
      sent(in_clear, 500)
      server:stop()
    end,
  }, acme = auto }))
  assert(table.concat(seen, " ") == "200 308 308", table.concat(seen, " "))
end

local function test_a_kept_certificate_with_another_key_is_issued_again(tmp: string)
  local dir = tmp .. "/acme"
  assert(Fs.mkdirs(dir, 0x1c0))
  assert(Fs.write(dir .. "/certificate.pem", TlsFixture.read("a.pem") .. TlsFixture.read("b.key"), 0x180))
  local asked = false
  local ca = fake_ca({ port = 0 })
  ca.check = function(_domain: string, _token: string): string return "valid" end
  local request = ca.request
  ca.request = function(m: string, url: string, o: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    asked = true
    return request(m, url, o)
  end
  local loaded, why = auto_of(dir, ca).certs:load()
  assert(loaded, why)
  assert(asked, "the CA was not asked")
end

--- A SIGTERM while the first load waits stops the server cleanly: true,
--- `on_stop` called and `on_ready` not, as for a stop at any other time,
--- with a `clear` listener or none.
local function a_signal_during_the_first_load_is_a_clean_stop(clear: {Net.Address})
  local stopped = false
  local ready = false
  local certs = Tls.certs(function(_min?: integer): ({Tls.Pair}) | (nil, Failure)
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    local _, _ = Clock.sleep(Clock.seconds(30))
    return nil, Failure.new("the source gave up")
  end)
  -- Released below: the server's guard does not deliver it again.
  local outer <close> = assert(Signal.guard())
  local ok, why = Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) }, clear = clear, tls = certs,
    serve = function(_conn: Net.Conn) end,
    on_ready = function(_a: {Net.Address}, _s: Net.Server) ready = true end,
    on_stop = function(_s: Net.Server) stopped = true end,
  }
  assert(ok, why)
  assert(stopped and not ready, tostring(stopped) .. " " .. tostring(ready))
  do
    local got, _ = outer:release()
    assert(got == sys.SIGTERM)
  end
end

local function test_a_signal_during_the_first_load_is_a_clean_stop()
  a_signal_during_the_first_load_is_a_clean_stop({ Net.tcp("127.0.0.1", 0) })
end

local function test_a_signal_during_the_first_load_with_no_clear_listener_is_a_clean_stop()
  a_signal_during_the_first_load_is_a_clean_stop({})
end

--- Closed as its task ends: whether it has.
local class Ended
  mut ended: boolean
  function __close(self) self.ended = true end
end

--- A source that holds a signal guard of its own, as one that runs a
--- child does, and closes it a while after the stop. The signal that
--- stopped the server is not delivered again, which would end this
--- process. With `hurried`, a second signal ends the wait for the source.
local function a_signal_during_a_load_that_guards_signals(hurried: boolean)
  local closed: Ended = { ended = false }
  local certs = Tls.certs(function(_min?: integer): ({Tls.Pair}) | (nil, Failure)
    local _held <close> = closed
    local _inner <close> = assert(Signal.guard())
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    local _, _ = Clock.sleep(Clock.seconds(30))
    Poll.shielded(function()
      assert(Clock.sleep(Clock.ms(20)))
      if hurried then
        assert(sys.kill(sys.getpid(), sys.SIGTERM))
        assert(Clock.sleep(Clock.seconds(30)))
      end
    end)
    return nil, Failure.new("the source gave up")
  end)
  assert(Net.serve{ listeners = { Net.tcp("127.0.0.1", 0) }, tls = certs, serve = function(_conn: Net.Conn)
  end })
  assert(closed.ended)
end

local function test_a_signal_during_a_load_that_guards_signals_is_not_delivered_again()
  a_signal_during_a_load_that_guards_signals(false)
end

local function test_a_second_signal_ends_a_load_that_guards_signals()
  a_signal_during_a_load_that_guards_signals(true)
end

--- A source that takes no notice of a stop does not hold back the grace,
--- which ends the connection open and the source.
local function test_a_stop_during_a_load_that_goes_on_still_ends_connections_at_the_grace()
  local serving: Ended = { ended = false }
  local loading: Ended = { ended = false }
  local begun, waited_for = false, false
  local certs = Tls.certs(function(_min?: integer): ({Tls.Pair}) | (nil, Failure)
    local _held <close> = loading
    Poll.shielded(function() assert(Clock.sleep(Clock.seconds(5))) end)
    waited_for = true
    return nil, Failure.new("the source gave up")
  end)
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) }, clear = { Net.tcp("127.0.0.1", 0) }, tls = certs,
    grace_ns = Clock.ms(1),
    serve = function(conn: Net.Conn)
      local _held <close> = serving
      begun = true
      local _, _ = conn:read()
    end,
    on_listen = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local _client <close> = assert(Net.connect(Array.at(addresses, 2), { timeout_ns = Clock.seconds(5) }))
        while not begun do assert(Clock.sleep(Clock.ms(1))) end
        server:stop()
        while not serving.ended do assert(Clock.sleep(Clock.ms(1))) end
      end)
    end,
  })
  assert(serving.ended and loading.ended and not waited_for)
end

--- An Ed25519 account key there is refused as no account: Let's Encrypt
--- takes none.
local function test_an_ed25519_account_key_there_is_refused(tmp: string)
  local dir = tmp .. "/acme"
  assert(Fs.mkdirs(dir, 0x1c0))
  assert(Fs.write(dir .. "/account.pem", Key.generate("ed25519"):pem(), 0x180))
  local loaded, why = auto_of(dir, fake_ca({ port = 0 })).certs:load()
  assert(not loaded and tostring(why):find("an account key is P-256 or RSA, not ed25519", 1, true) ~= nil, why)
end

--- An account key there, made by another process however lately, is
--- the account: read, and never written over.
local function test_an_account_key_there_is_the_account_and_kept(tmp: string)
  local dir = tmp .. "/acme"
  assert(Fs.mkdirs(dir, 0x1c0))
  local account = Key.generate("p256")
  assert(Fs.write(dir .. "/account.pem", account:pem(), 0x180))
  local ca = fake_ca({ port = 0 })
  ca.check = function(_domain: string, _token: string): string return "valid" end
  local loaded, why = auto_of(dir, ca).certs:load()
  assert(loaded, why)
  assert(assert(Fs.read(dir .. "/account.pem")) == account:pem(), "the account key was written over")
  local seen = assert(ca.account)
  assert(seen["x"] == account.public:jwk()["x"] and seen["y"] == account.public:jwk()["y"], "another account was made")
end
