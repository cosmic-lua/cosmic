--- The tailnet middleware of cosmic.web: who a request comes from, as a stand-in whois
--- says, and how the middleware responds to each kind of reply.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Server = require("cosmic.http.server")
local Tailscale = require("cosmic.tailscale")
local Tailnet = require("cosmic.web.tailnet")
local Test = require("cosmic.test")
local type TsStatus = require("cosmic.tailscale.node")
local Web = require("cosmic.web")
local sys = require("cosmic.sys")

--- Some tests serve a stand-in daemon on a socket file.
Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, requires = { "unix_socket" } }

--- A user's node, which the policy grants `example.com/cap/admin`.
local WILL <const>: Tailscale.WhoIs = {
  node = { id = 7, stable_id = "nA", name = "laptop.tail1234.ts.net", host_name = "laptop", os = "macOS",
    user_id = 42, addresses = { "100.64.0.2" }, tags = {} },
  user = { id = 42, login_name = "will@example.com", display_name = "Will" },
  tagged = false,
  caps = { ["example.com/cap/admin"] = { { level = "all" } } },
  own = false,
}

--- A tagged node, granted nothing.
local DB <const>: Tailscale.WhoIs = {
  node = { id = 8, stable_id = "nB", name = "db.tail1234.ts.net", host_name = "db", os = "linux", user_id = 9,
    addresses = { "100.64.0.3" }, tags = { "tag:db" } },
  user = { id = 9, login_name = "tagged-devices", display_name = "Tagged Devices" },
  tagged = true,
  caps = {},
  own = false,
}

--- What a stand-in whois was asked, and the lines the app's sink took.
local record Seen
  mut asked: mut {string}
  mut lines: mut {string}
end

--- A whois that knows WILL and DB, this node at 100.64.0.1 (WILL's own
--- node), fails for 100.64.0.99, and says any
--- other address is no peer's, noting each address it is asked.
local function stand_in(seen: Seen): function(address: string, service?: string): (Tailscale.WhoIs | false) | (nil, Failure)
  return function(address: string, _?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    seen.asked[#seen.asked + 1] = address
    if address == "100.64.0.2" then return WILL end
    if address == "100.64.0.3" then return DB end
    if address == "100.64.0.1" then return { ...WILL, own = true } end
    if address == "100.64.0.99" then return nil, Failure.new("tailscale: connect: refused") end
    return false
  end
end

--- An app behind [`Web.tailnet`] given `opts`, whose `/` says who asked
--- and whose `/admin` needs `example.com/cap/admin`.
local function app_of(seen: Seen, opts: Web.TailnetOptions): Web.App
  return Web.app{
    sink = { line = function(_self: Web.Sink, text: string) seen.lines[#seen.lines + 1] = text end },
    middleware = { Web.tailnet(opts) },
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        local who = Web.who(req).tailnet
        if who == nil then return Web.text("nobody") end
        local node = who.node
        return Web.text(who.login_name .. " " .. who.display_name .. " " .. who.source .. " " ..
            (if node ~= nil then node.name else "-" end) .. " tagged=" .. tostring(who.tagged))
      end),
      Web.post("/act", function(_: Web.Request): Web.Response
        return Web.text("done")
      end),
      Web.get("/admin", function(_: Web.Request): Web.Response
        return Web.text("the switches")
      end, { middleware = { Web.require_cap("example.com/cap/admin") } }),
    },
  }
end

local function new_seen(): Seen
  return { asked = {}, lines = {} }
end

--- A peer the daemon knows is its user and node, and a capability the
--- policy grants opens what needs it; a node without it is refused.
local function test_a_peer_is_its_user_and_a_capability_opens_what_needs_it()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  local will = Net.tcp("100.64.0.2", 50123)
  local home = client:get("/", { peer = will })
  assert(home.status == 200 and home.body == "will@example.com Will whois laptop.tail1234.ts.net tagged=false",
    home.body)
  local admin = client:get("/admin", { peer = will })
  assert(admin.status == 200 and admin.body == "the switches", admin.body)
  local db = Net.tcp("100.64.0.3", 40000)
  local tagged = client:get("/", { peer = db })
  assert(tagged.body == "tagged-devices Tagged Devices whois db.tail1234.ts.net tagged=true", tagged.body)
  local refused = client:get("/admin", { peer = db })
  assert(refused.status == 403, tostring(refused.status))
  assert(refused.body:find("example.com/cap/admin", 1, true) ~= nil, refused.body)
end

--- A name of another site that the browser resolves to this node (DNS
--- rebinding) does not borrow the visitor's identity; the node's own names do.
local function test_a_host_of_another_site_is_refused_for_an_identified_peer()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen), hosts = { "wiki.example.com" } }))
  local will = Net.tcp("100.64.0.2", 50123)
  for _, host in ipairs({ "evil.example", "evil.example:8080", "laptop.tail1234.ts.net.evil.example",
      "100.64.0.2.evil.example" }) do
    assert(client:get("/", { peer = will, headers = { host = host } }).status == 403, host)
  end
  for _, host in ipairs({ "laptop", "laptop.tail1234.ts.net", "LAPTOP.tail1234.ts.net:8080",
      "100.64.0.1:8080", "[fd7a::1]:8080", "localhost", "wiki.example.com" }) do
    assert(client:get("/", { peer = will, headers = { host = host } }).status == 200, host)
  end
  local strict = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  assert(strict:get("/", { peer = will, headers = { host = "wiki.example.com" } }).status == 403)
end

--- An unsafe request an identified peer's browser sends from another
--- origin or site is refused; one from this origin, or from no browser, goes on.
local function test_a_cross_site_post_does_not_borrow_the_identity()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  local will = Net.tcp("100.64.0.2", 50123)
  local function post(headers: {string:string}): integer
    return client:post("/act", { peer = will, headers = headers }).status
  end
  assert(post({}) == 200)
  assert(post({ origin = "http://testserver" }) == 200)
  assert(post({ ["sec-fetch-site"] = "same-origin" }) == 200)
  assert(post({ origin = "https://testserver", ["sec-fetch-site"] = "same-origin" }) == 200, "Serve's https")
  assert(post({ origin = "https://testserver" }) == 200)
  assert(post({ origin = "https://testserver:8443" }) == 403)
  assert(post({ origin = "https://evil.example" }) == 403)
  assert(post({ origin = "null" }) == 403)
  assert(post({ ["sec-fetch-site"] = "cross-site" }) == 403)
  assert(post({ ["sec-fetch-site"] = "same-site" }) == 403)
  local open = Web.test_client(app_of(seen, { whois = stand_in(seen), required = false }))
  assert(open:post("/act", { peer = Net.tcp("192.0.2.7", 1),
    headers = { origin = "https://evil.example" } }).status == 200, "no identity, nothing to borrow")
end

--- A page of another site cannot open an event stream or fetch as an
--- identified peer, since the identity goes with every request of the
--- visitor's machine: a safe request it sends other than by navigating is
--- refused. A link from another site still opens the page, and a request
--- from this origin, from the address bar or from no browser goes on.
local function test_a_cross_site_get_does_not_borrow_the_identity()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  local will = Net.tcp("100.64.0.2", 50123)
  local function get(headers: {string:string}): integer
    return client:get("/", { peer = will, headers = headers }).status
  end
  local function stream(site: string): {string:string}
    return { origin = "https://evil.example", accept = "text/event-stream", ["sec-fetch-site"] = site,
      ["sec-fetch-mode"] = "cors", ["sec-fetch-dest"] = "empty" }
  end
  local refused = client:get("/", { peer = will, headers = stream("cross-site") })
  assert(refused.status == 403 and refused.body:find("another site", 1, true) ~= nil, refused.body)
  assert(get(stream("same-site")) == 403, "another node of the tailnet is another site")
  assert(get({ ["sec-fetch-site"] = "cross-site", ["sec-fetch-mode"] = "no-cors", ["sec-fetch-dest"] = "image" }) == 403)
  for _, dest in ipairs({ "embed", "iframe", "frame" }) do
    assert(get({ ["sec-fetch-site"] = "Cross-Site", ["sec-fetch-mode"] = "NAVIGATE", ["sec-fetch-dest"] = dest }) == 403,
      "a page of another site framing this one: " .. dest)
  end
  assert(get({ ["sec-fetch-site"] = "same-site", ["sec-fetch-mode"] = "navigate", ["sec-fetch-dest"] = "document" }) ==
      200, "a link from another node")
  assert(get({ origin = "https://evil.example" }) == 403, "an older browser's script sends Origin alone")
  assert(get({ origin = "null" }) == 403)
  assert(get({ ["sec-fetch-site"] = "cross-site", ["sec-fetch-mode"] = "navigate", ["sec-fetch-dest"] = "document" }) ==
      200, "a link from another site")
  assert(get({ ["sec-fetch-site"] = "none", ["sec-fetch-mode"] = "navigate" }) == 200, "the address bar")
  assert(get({ ["sec-fetch-site"] = "same-origin", ["sec-fetch-mode"] = "cors", origin = "https://testserver" }) == 200)
  assert(get({ origin = "https://testserver" }) == 200, "Serve's https")
  assert(get({}) == 200, "no browser")
  local open = Web.test_client(app_of(seen, { whois = stand_in(seen), required = false }))
  local anonymous = open:get("/", { peer = Net.tcp("192.0.2.7", 1), headers = stream("cross-site") })
  assert(anonymous.status == 200 and anonymous.body == "nobody", "no identity, nothing to borrow")
end

--- A name that ends in the root's dot is the same name, for the Host and
--- for the Origin of an unsafe request made to it.
local function test_a_trailing_dot_names_the_same_host()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen), hosts = { "wiki.example.com", "docs.example.com." } }))
  local will = Net.tcp("100.64.0.2", 50123)
  for _, host in ipairs({ "laptop.tail1234.ts.net.", "laptop.tail1234.ts.net.:8080", "laptop.", "wiki.example.com.",
      "docs.example.com" }) do
    assert(client:get("/", { peer = will, headers = { host = host } }).status == 200, host)
  end
  assert(client:get("/", { peer = will, headers = { host = "evil.example." } }).status == 403)
  local host = "laptop.tail1234.ts.net."
  assert(client:post("/act", { peer = will, headers = { host = host, origin = "https://" .. host,
    ["sec-fetch-site"] = "same-origin" } }).status == 200)
  assert(client:post("/act", { peer = will, headers = { host = host, origin = "https://laptop.tail1234.ts.net",
    ["sec-fetch-site"] = "same-origin" } }).status == 403, "without the dot is another origin")
end

--- An address that is no peer's is refused, unless `required` is false;
--- then the request goes on with no identity, and a capability it needs
--- is still refused.
local function test_a_stranger_is_refused_unless_identity_is_optional()
  local seen = new_seen()
  local stranger = Net.tcp("192.0.2.7", 1)
  local strict = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  assert(strict:get("/", { peer = stranger }).status == 403)
  local open = Web.test_client(app_of(seen, { whois = stand_in(seen), required = false }))
  local home = open:get("/", { peer = stranger })
  assert(home.status == 200 and home.body == "nobody", home.body)
  assert(open:get("/admin", { peer = stranger }).status == 403)
end

--- A daemon that cannot be asked admits nobody: 503, why on the app's
--- sink, and a failure is not kept, so the next request asks again.
local function test_a_daemon_that_fails_answers_503_and_is_asked_again()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  local peer = Net.tcp("100.64.0.99", 1)
  local first = client:get("/", { peer = peer })
  assert(first.status == 503, tostring(first.status))
  assert(first.body:find("refused", 1, true) == nil, "the reason stays off the wire: " .. first.body)
  assert(client:get("/", { peer = peer }).status == 503)
  assert(#seen.asked == 2, table.concat(seen.asked, ","))
  assert(Array.at(seen.lines, 1) == "tailnet: tailscale: connect: refused", tostring(seen.lines[1]))
end

--- A reply is kept for its address, whatever the port, for `cache_ns`;
--- with 0 every request asks.
local function test_an_answer_is_kept_per_address()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  assert(client:get("/", { peer = Net.tcp("100.64.0.2", 1) }).status == 200)
  assert(client:get("/", { peer = Net.tcp("100.64.0.2", 2) }).status == 200)
  assert(client:get("/", { peer = Net.tcp("192.0.2.7", 1) }).status == 403)
  assert(client:get("/", { peer = Net.tcp("192.0.2.7", 2) }).status == 403)
  assert(table.concat(seen.asked, ",") == "100.64.0.2,192.0.2.7", table.concat(seen.asked, ","))
  local fresh = new_seen()
  local uncached = Web.test_client(app_of(fresh, { whois = stand_in(fresh), cache_ns = 0 }))
  assert(uncached:get("/", { peer = Net.tcp("100.64.0.2", 1) }).status == 200)
  assert(uncached:get("/", { peer = Net.tcp("100.64.0.2", 1) }).status == 200)
  assert(#fresh.asked == 2, table.concat(fresh.asked, ","))
  local ok, why = pcall(Web.tailnet, { cache_ns = -1 })
  assert(not ok and tostring(why):find("cache_ns", 1, true) ~= nil, tostring(why))
end

--- Behind `tailscale serve` the loopback peer's headers name who asked,
--- an encoded name decoded, but grant no capabilities, which a client
--- could have sent itself; without them a loopback request is nobody's,
--- as one through Funnel is.
local function test_serve_headers_name_who_asked_from_the_loopback_alone()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen), serve = true }))
  local headers = {
    ["Tailscale-User-Login"] = "rene@example.com",
    ["Tailscale-User-Name"] = "=?utf-8?q?Ren=C3=A9_Doe?=",
    ["Tailscale-App-Capabilities"] = '{"example.com/cap/admin":[{}]}',
  }
  local loopback = Net.tcp("127.0.0.1", 50000)
  local home = client:get("/", { peer = loopback, headers = headers })
  assert(home.body == "rene@example.com René Doe serve - tagged=false", home.body)
  assert(client:get("/admin", { peer = loopback, headers = headers }).status == 403)
  assert(client:get("/", { peer = Net.tcp("::1", 50000), headers = headers }).status == 200)
  local funnel = client:get("/", { peer = loopback })
  assert(funnel.status == 403, tostring(funnel.status))
  -- From another address the headers are anyone's to send: whois decides.
  local forged = client:get("/", { peer = Net.tcp("192.0.2.7", 1), headers = headers })
  assert(forged.status == 403, tostring(forged.status))
  assert(table.concat(seen.asked, ",") == "192.0.2.7", table.concat(seen.asked, ","))
end

--- At the socket Web.serve opened for Serve, the daemon's headers name
--- who asked, with or without `serve`; one that Funnel brought has
--- none, and is marked so. At any other unix socket they name nobody,
--- and nobody is asked.
local function test_serve_headers_name_who_asked_at_the_apps_own_socket()
  local seen = new_seen()
  local own = Net.unix("/run/app/s")
  local client_side = Net.unix("")
  local who = { ["Tailscale-User-Login"] = "rene@example.com", ["Tailscale-User-Name"] = "Rene" }
  local app = app_of(seen, { whois = stand_in(seen) })
  app.serve_socket = "/run/app/s"
  local client = Web.test_client(app)
  local home = client:get("/", { peer = client_side, listener = own, headers = who })
  assert(home.body == "rene@example.com Rene serve - tagged=false", home.body)
  -- A capability counts only where the daemon was told to forward it.
  local granted = { ["Tailscale-User-Login"] = "rene@example.com",
    ["Tailscale-App-Capabilities"] = '{"example.com/cap/admin":[{}]}' }
  assert(client:get("/admin", { peer = client_side, listener = own, headers = granted }).status == 403)
  app.serve_caps = { "example.com/cap/admin" }
  assert(client:get("/admin", { peer = client_side, listener = own, headers = granted }).status == 200)
  app.serve_caps = nil
  local other = client:get("/", { peer = client_side, listener = Net.unix("/run/app/admin"), headers = who })
  assert(other.status == 403, tostring(other.status))
  -- Without a socket of its own the app trusts no unix socket, `serve` or not.
  local plain = Web.test_client(app_of(seen, { whois = stand_in(seen), serve = true }))
  assert(plain:get("/", { peer = client_side, listener = own, headers = who }).status == 403)
  local open = Web.app{
    middleware = { Web.tailnet({ whois = stand_in(seen), serve = true, required = false }) },
    routes = {
      Web.get("/", function(req: Web.Request): Web.Response
        return Web.text(tostring(Web.tailnet_funnel(req)) .. " " .. tostring(Web.who(req).tailnet ~= nil))
      end),
    },
  }
  open.serve_socket = "/run/app/s"
  local public = Web.test_client(open)
  local funneled = public:get("/", { peer = client_side, listener = own,
    headers = { ["Tailscale-Funnel-Request"] = "?1", ["Tailscale-User-Login"] = "forged@example.com" } })
  assert(funneled.body == "true false", funneled.body)
  assert(public:get("/", { peer = client_side, listener = own, headers = who }).body == "false true")
  -- Funnel is told on the loopback too, where `serve` trusts it.
  assert(public:get("/", { peer = Net.tcp("127.0.0.1", 50000),
    headers = { ["Tailscale-Funnel-Request"] = "?1" } }).body == "true false")
  assert(#seen.asked == 0, table.concat(seen.asked, ","))
end

--- At the socket `socket` names, which a Serve configuration filed
--- outside the app passes requests to, who asked is the whois of the
--- last X-Forwarded-For entry, a person's node or a tagged one, with
--- its capabilities; the identity headers are never read. No header,
--- this node's own address, or Funnel names nobody, and a daemon that
--- cannot be asked is 503. Another unix socket names nobody.
local function test_whois_names_who_asked_at_the_socket_named()
  local seen = new_seen()
  local named, side = Net.unix("/run/user/999/app.sock"), Net.unix("")
  local app = app_of(seen, { whois = stand_in(seen), socket = named.path })
  -- Capabilities the app's own socket forwards count only there.
  app.serve_socket, app.serve_caps = "/run/app/s", { "example.com/cap/admin" }
  local client = Web.test_client(app)
  local function get(path: string, headers: {string:string}, listener?: Net.Address): Web.TestResponse
    return client:get(path, { peer = side, peer_user = 0, listener = listener or named, headers = headers })
  end
  -- The identity headers a client wrote, with X-Forwarded-For `from` where given.
  local function forged(from?: string): {string:string}
    local headers: mut {string:string} = { ["Tailscale-User-Login"] = "rene@example.com",
      ["Tailscale-User-Name"] = "Rene", ["Tailscale-App-Capabilities"] = '{"example.com/cap/admin":[{}]}' }
    if from ~= nil then headers["X-Forwarded-For"] = from end
    return headers
  end
  local will = forged("100.64.0.2")
  local home = get("/", will)
  assert(home.body == "will@example.com Will whois laptop.tail1234.ts.net tagged=false", home.body)
  assert(get("/admin", will).status == 200)
  -- A tagged node, which the headers cannot name, is its node; DB has no grant.
  local db = { ["X-Forwarded-For"] = "100.64.0.3" }
  local tagged = get("/", db)
  assert(tagged.body == "tagged-devices Tagged Devices whois db.tail1234.ts.net tagged=true", tagged.body)
  assert(get("/admin", db).status == 403)
  -- The daemon appends the true peer: only the last entry counts, unmapped.
  assert(get("/", { ["X-Forwarded-For"] = "100.64.0.2, 100.64.0.3" }).body:find("^tagged%-devices") ~= nil)
  assert(get("/", { ["X-Forwarded-For"] = "100.64.0.3,::ffff:100.64.0.2" }).body:find("^will@") ~= nil)
  -- Headers alone name nobody, and nor does this node's own address or Funnel.
  assert(get("/", forged()).status == 403)
  assert(get("/", forged("100.64.0.1")).status == 403)
  assert(get("/", { ["X-Forwarded-For"] = "192.0.2.7" }).status == 403)
  -- No address in the last entry names nobody, and nobody is asked.
  for _, odd in ipairs({ "100.64.0.2,", "100.64.0.2, ", "nodekey:00", "100.64.0.2:443", "[100.64.0.2]", "x y" }) do
    assert(get("/", { ["X-Forwarded-For"] = odd }).status == 403, odd)
  end
  assert(get("/", { ["X-Forwarded-For"] = "100.64.0.2", ["Tailscale-Funnel-Request"] = "?1" }).status == 403)
  assert(#seen.lines == 0, table.concat(seen.lines, "|"))
  assert(get("/", { ["X-Forwarded-For"] = "100.64.0.99" }).status == 503)
  assert(#seen.lines == 1 and assert(seen.lines[1]):find("refused", 1, true) ~= nil, table.concat(seen.lines, "|"))
  -- Another socket, and the loopback without `serve`, name nobody.
  assert(get("/", will, Net.unix("/run/user/999/other.sock")).status == 403)
  assert(client:get("/", { peer = Net.tcp("127.0.0.1", 50000), headers = forged() }).status == 403)
  -- Kept per address: the second ask of each was not made.
  assert(table.concat(seen.asked, ",") == "100.64.0.2,100.64.0.3,100.64.0.1,192.0.2.7,100.64.0.99,127.0.0.1",
    table.concat(seen.asked, ","))
end

--- With `service`, the whois at the socket asks for the capabilities
--- granted at that Service, kept apart from the node's: here DB, which
--- the node grants nothing, holds the admin capability at `svc:hub`.
local function test_whois_at_a_service_takes_its_capabilities()
  local asked: mut {string} = {}
  local function whois(address: string, service?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local line = address .. " " .. tostring(service)
    asked[#asked + 1] = line
    if address == "fd7a:115c:a1e0::99" then
      return nil, Failure.new("tailscale: whois: the daemon (1.90.0) is old")
    end
    if address ~= "100.64.0.3" then return false end
    if service == "svc:hub" then return { ...DB, caps = { ["example.com/cap/admin"] = {} } } end
    return DB
  end
  local seen = new_seen()
  local named = Net.unix("/run/hub/hub.sock")
  local client = Web.test_client(app_of(seen, { whois = whois, socket = named.path, service = "svc:hub" }))
  local db = { ["X-Forwarded-For"] = "100.64.0.3" }
  assert(client:get("/admin", { peer = Net.unix(""), peer_user = 0, listener = named, headers = db }).status == 200)
  -- A direct connection is asked about at the node.
  assert(client:get("/admin", { peer = Net.tcp("100.64.0.3", 40000) }).status == 403)
  -- A daemon that cannot scope to the Service is 503, and asked again next time.
  local old = { ["X-Forwarded-For"] = "fd7a:115c:a1e0::99" }
  assert(client:get("/", { peer = Net.unix(""), peer_user = 0, listener = named, headers = old }).status == 503)
  assert(client:get("/", { peer = Net.unix(""), peer_user = 0, listener = named, headers = old }).status == 503)
  assert(table.concat(asked, ",") == "100.64.0.3 svc:hub,100.64.0.3 nil,fd7a:115c:a1e0::99 svc:hub," ..
      "fd7a:115c:a1e0::99 svc:hub", table.concat(asked, ","))
end

--- Options that cannot go together, or a Service's name that is none, raise.
local function test_socket_options_that_cannot_be_raise()
  local function whois(_: string, _?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    return false
  end
  Test.raises(function() local _ = Web.tailnet({ socket = "" }) end, "socket")
  Test.raises(function() local _ = Web.tailnet({ service = "svc:hub" }) end, "service needs socket")
  Test.raises(function() local _ = Web.tailnet({ socket = "/s", service = "hub" }) end, "svc:hub")
  Test.raises(function() local _ = Web.tailnet({ socket = "/s", service = "svc:a.b" }) end, "svc:hub")
  local ts = assert(Tailscale.connect({ socket = "/nonexistent/ts.sock" }))
  Test.raises(function() local _ = Web.tailnet({ client = ts, whois = whois }) end, "whois or client")
end

--- `client` names the daemon asked: here one at a socket nobody serves,
--- so a peer's request is 503, saying why.
local function test_a_client_given_is_the_daemon_asked(tmp: string)
  local seen = new_seen()
  local ts = assert(Tailscale.connect({ socket = tmp .. "/none.sock", timeout_ns = Clock.seconds(5) }))
  local client = Web.test_client(app_of(seen, { client = ts }))
  assert(client:get("/", { peer = Net.tcp("100.64.0.2", 50123) }).status == 503)
  assert(#seen.lines == 1 and assert(seen.lines[1]):find("none.sock", 1, true) ~= nil, table.concat(seen.lines, "|"))
end

--- The daemon names this node's owner in its headers for a request from
--- this node's own address, which any process here can make: where its
--- X-Forwarded-For is that address the request has no identity, and
--- where the daemon cannot be asked about it the response is 503, at the
--- app's socket and on the loopback alike.
local function test_serve_headers_name_nobody_for_a_request_from_this_node()
  local seen = new_seen()
  local app = app_of(seen, { whois = stand_in(seen), serve = true })
  app.serve_socket = "/run/app/s"
  local client = Web.test_client(app)
  local function from(forwarded: string, peer: Net.Address, listener?: Net.Address): integer
    return client:get("/", { peer = peer, listener = listener, headers = {
      ["Tailscale-User-Login"] = "will@example.com", ["X-Forwarded-For"] = forwarded } }).status
  end
  local socket, side, loopback = Net.unix("/run/app/s"), Net.unix(""), Net.tcp("127.0.0.1", 50000)
  assert(from("100.64.0.2", side, socket) == 200, "a peer's request")
  assert(from("100.64.0.1", side, socket) == 403, "this node's own request")
  assert(from("100.64.0.99", side, socket) == 503, "a daemon that cannot be asked")
  assert(#seen.lines == 1 and assert(seen.lines[1]):find("refused", 1, true) ~= nil, table.concat(seen.lines, "|"))
  assert(from("100.64.0.2", loopback) == 200)
  assert(from("100.64.0.1", loopback) == 403)
  assert(from("192.0.2.7, 100.64.0.1", side, socket) == 403, "the last entry is the daemon's")
  assert(from("::ffff:100.64.0.1", side, socket) == 403, "a mapped address")
  assert(table.concat(seen.asked, ",") == "100.64.0.2,100.64.0.1,100.64.0.99", table.concat(seen.asked, ","))
end

--- Without `serve` the headers are never read: a loopback peer is asked
--- about as any other.
local function test_serve_headers_are_ignored_unless_asked_for()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  local reply = client:get("/", { peer = Net.tcp("127.0.0.1", 50000),
    headers = { ["Tailscale-User-Login"] = "rene@example.com" } })
  assert(reply.status == 403, tostring(reply.status))
  assert(table.concat(seen.asked, ",") == "127.0.0.1", table.concat(seen.asked, ","))
end

--- Serving through Serve refuses what cannot be served before it asks
--- any daemon.
local function test_serving_through_serve_refuses_options_out_of_range()
  Test.raises(function() local _, _ = Tailnet.serving({ via = "serve", port = 0 }) end, "from 1 to 65535")
  Test.raises(function() local _, _ = Tailnet.serving({ via = "funnel", port = 8080 }) end, "443, 8443 and 10000")
  Test.raises(function() local _, _ = Tailnet.serving({ caps = { "example.com/cap/admin" } }) end, "needs via serve")
end

--- A capability of an empty name is a caller's bug.
local function test_require_cap_refuses_an_empty_name()
  local ok, why = pcall(Web.require_cap, "")
  assert(not ok and tostring(why):find("capability", 1, true) ~= nil, tostring(why))
end

--- The middleware over a real client: a stand-in daemon on a socket,
--- served by the same run that serves the request, which the whois waits
--- in as a task.
local function test_the_middleware_asks_a_daemon_in_the_requests_own_run(tmp: string)
  local said: mut {string} = {}
  local function daemon(req: Server.Request): Server.Reply
    if req.target == "/localapi/v0/status?peers=false" then
      return { status = 200, body = '{"Version": "1.90.0", "BackendState": "Running", "MagicDNSSuffix": "", ' ..
          '"Self": {"ID": "nSELF", "HostName": "box", "DNSName": "box.tail1234.ts.net.", "OS": "linux", ' ..
          '"UserID": 42, "TailscaleIPs": ["100.64.0.1"], "Online": true, "Active": false, "ExitNode": false, ' ..
          '"ExitNodeOption": false, "Relay": "", "CurAddr": "", "LastSeen": "0001-01-01T00:00:00Z"}}' }
    end
    if req.target == "/localapi/v0/whois?addr=100.64.0.1" then
      return { status = 200, body = '{"Node": {"ID": 1, "StableID": "nSELF", "Name": "box.tail1234.ts.net.", ' ..
          '"User": 42, "Addresses": ["100.64.0.1/32"]}, "UserProfile": {"ID": 42, "LoginName": "will@example.com", ' ..
          '"DisplayName": "Will"}, "CapMap": {"example.com/cap/admin": null}}' }
    end
    if req.target == "/localapi/v0/whois?addr=100.64.0.2" then
      return { status = 200, body = '{"Node": {"ID": 7, "StableID": "nA", "Name": "laptop.tail1234.ts.net.", ' ..
          '"User": 42, "Addresses": ["100.64.0.2/32"]}, "UserProfile": {"ID": 42, "LoginName": "will@example.com", ' ..
          '"DisplayName": "Will"}, "CapMap": {"example.com/cap/admin": null}}' }
    end
    return { status = 404, body = "no match\n" }
  end
  assert(Server.serve{
    listeners = { Net.unix(tmp .. "/ts.sock") },
    on_stop = function(_: Net.Server) end,
    handle = daemon,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local ts = assert(Tailscale.connect({ socket = assert(Array.at(addresses, 1).path),
        timeout_ns = Clock.seconds(5) }))
      local seen = new_seen()
      local client = Web.test_client(app_of(seen, {
        whois = function(address: string, service?: string): (Tailscale.WhoIs | false) | (nil, Failure)
          return ts:whois(address, service)
        end,
      }))
      local peer = Net.tcp("100.64.0.2", 50123)
      local home = client:get("/", { peer = peer }).body
      local admin = tostring(client:get("/admin", { peer = peer }).status)
      local stranger = tostring(client:get("/", { peer = Net.tcp("192.0.2.7", 1) }).status)
      -- The node's own address: a process here, which the owner's
      -- identity does not name.
      local here = tostring(client:get("/", { peer = Net.tcp("100.64.0.1", 50124) }).status)
      said[#said + 1] = home .. "|" .. admin .. "|" .. stranger .. "|" .. here
      server:stop()
    end,
  })
  local got = table.concat(said, "|")
  assert(got == "will@example.com Will whois laptop.tail1234.ts.net tagged=false|200|403|403", got)
end

--- `serving` listens at each of the node's addresses the host can listen
--- at, and leaves out one it cannot (here one of TEST-NET, which is no
--- address of this host), rather than fail the serve.
local function test_serving_leaves_out_an_address_the_host_cannot_listen_at(tmp: string)
  local function status_of(ips: string): string
    return '{"Version": "1.90.0", "BackendState": "Running", "MagicDNSSuffix": "", ' ..
      '"CertDomains": ["box.tail1234.ts.net"], "TailscaleIPs": [' .. ips .. '], ' ..
      '"Self": {"ID": "nSELF", "HostName": "box", "DNSName": "box.tail1234.ts.net.", "OS": "linux", ' ..
      '"UserID": 42, "TailscaleIPs": [' .. ips .. '], "Online": true, "Active": false, "ExitNode": false, ' ..
      '"ExitNodeOption": false, "Relay": "", "CurAddr": "", "LastSeen": "0001-01-01T00:00:00Z"}}'
  end
  local ips = '"127.0.0.1", "192.0.2.1"'
  local said: mut {string} = {}
  assert(Server.serve{
    listeners = { Net.unix(tmp .. "/ts.sock") },
    on_stop = function(_: Net.Server) end,
    handle = function(req: Server.Request): Server.Reply
      if req.path == "/localapi/v0/status" then return { status = 200, body = status_of(ips) } end
      return { status = 404, body = "no match\n" }
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local ts = assert(Tailscale.connect({ socket = assert(Array.at(addresses, 1).path),
        timeout_ns = Clock.seconds(5) }))
      local reached, why = Tailnet.serving({ client = ts, port = 8443 })
      if reached == nil then
        local text = tostring(why)
        said[#said + 1] = text
      else
        for _, listener in ipairs(reached.listeners) do
          local text = tostring(listener.host) .. ":" .. tostring(listener.port)
          said[#said + 1] = text
        end
      end
      ips = '"192.0.2.1"'
      local none, refused = Tailnet.serving({ client = ts, port = 8443 })
      local text = if none == nil then tostring(refused) else "listened" end
      said[#said + 1] = text
      server:stop()
    end,
  })
  local got = table.concat(said, "|")
  assert(got:find("^127%.0%.0%.1:8443|web: tailnet: the host can listen at none of the node's addresses: " ..
      "192%.0%.2%.1:0: Address not available$") ~= nil, got)
end

--- A peer that a listener on `::` names in IPv6 (`::ffff:100.64.0.2`) is
--- asked about as its IPv4 address, and so is a loopback one behind
--- `serve`; a header naming another address moves nothing, with or
--- without `trusted_proxy`.
local function test_a_mapped_peer_is_its_ipv4_address_and_headers_move_nothing()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen), serve = true }))
  local mapped = client:get("/", { peer = Net.tcp("::ffff:100.64.0.2", 1) })
  assert(mapped.status == 200 and mapped.body:match("^will@example.com ") ~= nil, mapped.body)
  local served = client:get("/", { peer = Net.tcp("::ffff:127.0.0.1", 1),
    headers = { ["Tailscale-User-Login"] = "rene@example.com" } })
  assert(served.body == "rene@example.com rene@example.com serve - tagged=false", served.body)
  local proxied = Web.test_client(Web.app{
    sink = { line = function(_self: Web.Sink, _text: string) end },
    trusted_proxy = { "192.0.2.9" },
    middleware = { Web.tailnet({ whois = stand_in(seen) }) },
    routes = { Web.get("/", function(_: Web.Request): Web.Response return Web.text("in") end) },
  })
  local forwarded = proxied:get("/", { peer = Net.tcp("192.0.2.9", 1),
    headers = { ["X-Forwarded-For"] = "100.64.0.2" } })
  assert(forwarded.status == 403, tostring(forwarded.status))
  assert(table.concat(seen.asked, ",") == "100.64.0.2,192.0.2.9", table.concat(seen.asked, ","))
end

--- Addresses off the tailnet, however many, never push a peer's reply
--- out of the cache.
local function test_strangers_do_not_push_a_peer_out_of_the_cache()
  local seen = new_seen()
  local client = Web.test_client(app_of(seen, { whois = stand_in(seen) }))
  local will = Net.tcp("100.64.0.2", 1)
  assert(client:get("/", { peer = will }).status == 200)
  for i = 1, 4100 do
    local host = string.format("192.0.%d.%d", i // 256, i % 256)
    assert(client:get("/", { peer = Net.tcp(host, 1) }).status == 403)
  end
  assert(client:get("/", { peer = will }).status == 200)
  local peer_asks = 0
  for _, address in ipairs(seen.asked) do
    if address == "100.64.0.2" then peer_asks = peer_asks + 1 end
  end
  assert(peer_asks == 1, tostring(peer_asks))
end

--- A name Go splits into several encoded words joins whole, and a
--- capability whose value is no array is not granted.
local function test_an_encoded_name_of_several_words_joins_and_a_bad_grant_grants_nothing()
  local seen = new_seen()
  local app = app_of(seen, { whois = stand_in(seen) })
  app.serve_socket = "/run/app/s"
  app.serve_caps = { "example.com/cap/admin" }
  local client = Web.test_client(app)
  local peer, listener = Net.unix(""), Net.unix("/run/app/s")
  local reply = client:get("/admin", { peer = peer, listener = listener, headers = {
    ["Tailscale-User-Login"] = "rene@example.com",
    ["Tailscale-User-Name"] = "=?utf-8?q?Ren=C3=A9?= =?utf-8?q?_Doe?=",
    ["Tailscale-App-Capabilities"] = '{"example.com/cap/admin": 5}',
  } })
  assert(reply.status == 403, tostring(reply.status))
  local home = client:get("/", { peer = peer, listener = listener, headers = {
    ["Tailscale-User-Login"] = "rene@example.com",
    ["Tailscale-User-Name"] = "=?utf-8?q?Ren=C3=A9?= =?utf-8?q?_Doe?=",
  } })
  assert(home.body == "rene@example.com René Doe serve - tagged=false", home.body)
end

--- Served on a cosmic.tailnet node, a request that came in at one of
--- its listeners is who the node's map says; one another listener took
--- has no identity, whatever its address.
local class StandInNode is Tailnet.Node
  seen: Seen
  --- The address its listener names each connection by.
  listener: Net.Address

  function whois(self, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local asked = address .. "@" .. tostring(at)
    self.seen.asked[#self.seen.asked + 1] = asked
    if address == "100.64.0.2" then return WILL end
    return false
  end

  function owns(self, address: Net.Address): boolean
    return rawequal(address, self.listener)
  end

  function status(self): (TsStatus.Status) | (nil, Failure)
    return nil, Failure.new("a stand-in has no status")
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("a stand-in dials nothing")
  end
end

local function test_a_node_names_who_came_in_at_its_own_listeners()
  local seen = new_seen()
  local own = Net.tcp("100.64.0.1", 80)
  local node: StandInNode = { seen = seen, listener = own }
  local client = Web.test_client(app_of(seen, { node = node }))
  local will = Net.tcp("100.64.0.2", 50123)
  local home = client:get("/", { peer = will, listener = own })
  assert(home.status == 200 and home.body == "will@example.com Will whois laptop.tail1234.ts.net tagged=false",
    home.body)
  local elsewhere = client:get("/", { peer = will, listener = Net.tcp("0.0.0.0", 80) })
  assert(elsewhere.status == 403, tostring(elsewhere.status))
  -- A socket of the system's at the node's own address is not the node's.
  local alike = client:get("/", { peer = will, listener = Net.tcp("100.64.0.1", 80) })
  assert(alike.status == 403, tostring(alike.status))
  -- Nothing is kept: the map is at hand, and a peer it drops is gone at once.
  local again = client:get("/", { peer = will, listener = own })
  assert(again.status == 200)
  -- The node is asked at the address the connection came in at.
  local asked = table.concat(seen.asked, ",")
  assert(asked == "100.64.0.2@100.64.0.1,100.64.0.2@100.64.0.1", asked)
end

--- With a node and a socket, one app is served both ways: at the
--- node's listener its map says who asks, and at the socket the
--- machine's daemon does: 100.64.0.3 is DB on the daemon's tailnet and
--- nobody on the node's. So it is at the socket [`Web.serve`] opened itself.
local function test_a_node_and_a_socket_each_name_their_own()
  local by_node, by_daemon = new_seen(), new_seen()
  local own, named = Net.tcp("100.64.0.1", 80), Net.unix("/run/hub/hub.sock")
  local node: StandInNode = { seen = by_node, listener = own }
  local app = app_of(new_seen(), { node = node, whois = stand_in(by_daemon), socket = named.path,
    service = "svc:hub", cache_ns = Clock.seconds(60) })
  app.serve_socket = "/run/app/s"
  local client = Web.test_client(app)
  local function at_socket(listener: Net.Address, headers: {string:string}): Web.TestResponse
    return client:get("/", { peer = Net.unix(""), peer_user = 0, listener = listener, headers = headers })
  end
  local db, will = Net.tcp("100.64.0.3", 50123), Net.tcp("100.64.0.2", 50123)
  assert(client:get("/", { peer = db, listener = own }).status == 403)
  local tagged = at_socket(named, { ["X-Forwarded-For"] = "100.64.0.3" })
  assert(tagged.body:find("^tagged%-devices") ~= nil, tagged.body)
  assert(client:get("/", { peer = db, listener = own }).status == 403)
  assert(client:get("/", { peer = will, listener = own }).status == 200)
  assert(client:get("/", { peer = will, listener = Net.tcp("0.0.0.0", 80) }).status == 403)
  local served = at_socket(Net.unix("/run/app/s"), { ["X-Forwarded-For"] = "100.64.0.3",
    ["Tailscale-User-Login"] = "rene@example.com" })
  assert(served.body:find("^rene@example.com") ~= nil, served.body)
  local asked = table.concat(by_node.asked, ",") .. "|" .. table.concat(by_daemon.asked, ",")
  assert(asked == "100.64.0.3@100.64.0.1,100.64.0.2@100.64.0.1|100.64.0.3,100.64.0.3", asked)
end

--- At `socket`, a connection counts only from root, as the daemon runs,
--- or this program's own user: X-Forwarded-For from another user, or
--- one the system does not name, is not even asked about, and the sink
--- is told once of each.
local function test_another_users_connection_at_the_socket_names_nobody()
  local seen = new_seen()
  local named = Net.unix("/run/hub/hub.sock")
  local app = app_of(seen, { whois = stand_in(seen), socket = named.path })
  local function from(uid: integer?): integer
    local raw: Server.Request = { method = "GET", target = "/", path = "/", query = "", version = "HTTP/1.1",
      headers = { ["host"] = "localhost", ["x-forwarded-for"] = "100.64.0.2" },
      body = Stream.from_string(""), length = 0, peer = Net.unix(""), listener = named, peer_user = uid,
      gone = function(): boolean return false end, wait_gone = function(_?: integer): boolean
        return false
      end }
    return app.handle(raw).status
  end
  local me = sys.geteuid()
  local other = me + 1
  assert(from(other) == 403 and from(other) == 403 and from(nil) == 403)
  assert(#seen.asked == 0, table.concat(seen.asked, ","))
  assert(#seen.lines == 2, table.concat(seen.lines, "|"))
  assert(Array.at(seen.lines, 1):find("^tailnet: user " .. tostring(other) .. " connected to /run/hub/hub%.sock") ~= nil,
    Array.at(seen.lines, 1))
  assert(from(0) == 200)
  -- 65534 is every user a namespace does not map, so never this program's.
  assert(from(me) == (if me == 65534 then 403 else 200 end))
  -- The test client is this user's, unless it is told otherwise.
  local client = Web.test_client(app)
  local function get(uid: integer?): integer
    return client:get("/", { peer = Net.unix(""), listener = named, peer_user = uid,
      headers = { ["X-Forwarded-For"] = "100.64.0.2" } }).status
  end
  assert(get(nil) == from(me) and get(other) == 403 and get(0) == 200)
end

--- A stand-in daemon of node 1 of two tailnets in turn, as two control
--- servers that each count from 1 name it: which one its `key` tells.
local record Switched
  mut key: string
  mut login: string
  --- Whether a whois waits before its reply, as it was when asked.
  mut held: boolean
  --- Whether it refuses to say its status.
  mut mute: boolean
  --- The addresses asked about, in order.
  mut asked: mut {string}
end

--- Serves `d` at a socket under `tmp` while `fn` runs with a function
--- that says whom the app takes the connection from an address for, ""
--- for nobody and "unasked" for a 503. A reply is kept for 30 s, so the daemon's node is looked
--- at after each half second.
local function with_switched(tmp: string, d: Switched, fn: function(who: function(address: string): string))
  local function daemon(req: Server.Request): Server.Reply
    if req.target == "/localapi/v0/status?peers=false" then
      if d.mute then return { status = 500, body = "no status\n" } end
      return { status = 200, body = '{"Version": "1.90.0", "Self": {"ID": "1", "PublicKey": "' .. d.key .. '"}}' }
    end
    local address = req.target:match("addr=(.*)$") or ""
    d.asked[#d.asked + 1] = address
    -- A peer of the second tailnet alone.
    if address == "100.64.0.4" and d.login == "will" then
      return { status = 404, body = "no match\n" }
    end
    local reply: Server.Reply = { status = 200, body = '{"Node": {"ID": 7, "StableID": "7", ' ..
        '"Name": "laptop.tail1234.ts.net.", "User": 42, "Addresses": ["' .. address .. '/32"]}, ' ..
        '"UserProfile": {"ID": 42, "LoginName": "' .. d.login .. '", "DisplayName": "One"}}' }
    while d.held and address == "100.64.0.2" do
      assert(Clock.sleep(Clock.ms(5)))
    end
    return reply
  end
  assert(Server.serve{
    listeners = { Net.unix(tmp .. "/ts.sock") },
    handle = daemon,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local ts = assert(Tailscale.connect({ socket = assert(Array.at(addresses, 1).path),
        timeout_ns = Clock.seconds(20) }))
      local client = Web.test_client(app_of(new_seen(), { client = ts, cache_ns = Clock.seconds(30) }))
      fn(function(address: string): string
        local reply = client:get("/", { peer = Net.tcp(address, 50123) })
        if reply.status == 403 then return "" end
        if reply.status == 503 then return "unasked" end
        return reply.body:match("^%S+") or ""
      end)
      server:stop()
    end,
  })
end

--- A reply is kept no longer than the daemon stays the same node: once
--- it has joined another tailnet, where the address is another's, the
--- next request asks again, of a stranger's address too. Where it
--- cannot be told that it has not, a kept reply does not count.
local function test_a_kept_reply_ends_with_the_daemons_tailnet(tmp: string)
  local d: Switched = { key = "nodekey:01", login = "will", held = false, mute = false, asked = {} }
  with_switched(tmp, d, function(who: function(address: string): string)
    assert(who("100.64.0.2") == "will" and who("100.64.0.2") == "will")
    assert(who("100.64.0.4") == "" and who("100.64.0.4") == "")
    assert(#d.asked == 2, table.concat(d.asked, ","))
    d.key, d.login = "nodekey:02", "rene"
    assert(Clock.sleep(Clock.ms(600)))
    local after = who("100.64.0.2") .. "," .. who("100.64.0.4")
    assert(after == "rene,rene" and #d.asked == 4, after .. " " .. table.concat(d.asked, ","))
    -- The same node still: the reply is kept past the next look.
    assert(Clock.sleep(Clock.ms(600)))
    assert(who("100.64.0.2") == "rene" and #d.asked == 4, table.concat(d.asked, ","))
    d.mute = true
    assert(Clock.sleep(Clock.ms(600)))
    local blind = who("100.64.0.2")
    assert(blind == "unasked" and #d.asked == 4, blind)
  end)
end

--- A reply the daemon was asked for before it joined another tailnet,
--- and that arrives after another request saw that it had, is not kept.
local function test_a_reply_asked_for_before_a_switch_is_not_kept(tmp: string)
  local d: Switched = { key = "nodekey:01", login = "will", held = true, mute = false, asked = {} }
  with_switched(tmp, d, function(who: function(address: string): string)
    local early = ""
    local waiting = Poll.spawn(function() early = who("100.64.0.2") end)
    while #d.asked == 0 do
      assert(Clock.sleep(Clock.ms(5)))
    end
    d.key, d.login = "nodekey:02", "rene"
    assert(Clock.sleep(Clock.ms(600)))
    assert(who("100.64.0.3") == "rene")
    d.held = false
    assert(waiting:join())
    assert(early == "will", early)
    local after = who("100.64.0.2")
    assert(after == "rene", after)
  end)
end

--- A request over a connection the starter handed over with a whois
--- (cosmic.net.passage) is who that whois says, and no daemon is asked:
--- `null` is nobody, and text that is no whois cannot be told (503).
local function test_a_passed_connection_is_who_its_starter_said()
  local seen = new_seen()
  local app = app_of(seen, { whois = stand_in(seen) })
  local function got(whois: string, path: string): Web.Response
    local raw: Server.Request = { gone = function(): boolean return false end,
      wait_gone = function(_?: integer): boolean return false end, method = "GET", target = path, path = path,
      query = "", version = "HTTP/1.1", headers = { host = "laptop" }, body = Stream.from_string(""), length = 0,
      peer = Net.tcp("100.64.0.9", 50123), whois = whois }
    return app.handle(raw)
  end
  local told = Tailscale.whois_encode(WILL)
  local home = got(told, "/")
  assert(home.status == 200 and home.body == "will@example.com Will whois laptop.tail1234.ts.net tagged=false",
    tostring(home.body))
  assert(got(told, "/admin").status == 200)
  assert(got(Tailscale.whois_encode(DB), "/admin").status == 403)
  assert(got("null", "/").status == 403)
  local bad = got("{", "/")
  assert(bad.status == 503, tostring(bad.status))
  assert(#seen.asked == 0, table.concat(seen.asked, ","))
  assert(#seen.lines == 1 and Array.at(seen.lines, 1):find("tailscale: whois", 1, true) ~= nil, table.concat(seen.lines, "|"))
end
