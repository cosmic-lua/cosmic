--- `opts.public_only`: a request that connects to a public address alone,
--- or to a host `opts.private_hosts` names. The servers are on this
--- machine, so a request that should reach one names it there.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fetch = require("cosmic.fetch")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with the port of a server and the count of requests it
--- had; it redirects a request for /to?URL to URL, and tells any other
--- the port it came from.
local function served(body: function(port: string, had: function(): integer))
  local had = 0
  local troubles = assert(Server.serving({
    handle = function(req: Server.Request): Server.Reply
      had = had + 1
      local to = req.target:match("^/to%?(.*)$")
      if to ~= nil then return { status = 302, headers = { location = to }, body = "" } end
      return { status = 200, body = tostring(req.peer!.port) }
    end,
  }, function(address: Net.Address)
    body(tostring(address.port), function(): integer return had end)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- What [`Http.get`] of `url` does with `public_only` and `hosts`.
local function get(url: string, hosts?: {string}, version?: Http.Version): (Http.Reply) | (nil, Failure)
  return Http.get(url, { timeout_ns = Clock.seconds(20), public_only = true, private_hosts = hosts, version = version })
end

local function test_a_url_that_leads_to_this_machine_is_refused_before_a_connection()
  served(function(port: string, had: function(): integer)
    local versions: {Http.Version} = { "1.1", "2" }
    for _, version in ipairs(versions) do
      for host, said in pairs({ ["127.0.0.1"] = "127.0.0.1 is a loopback address", ["localhost"] = "127.0.0.1 is a loopback address",
          ["app.localhost"] = "::1 is a loopback address", ["0.0.0.0"] = "0.0.0.0 is an unspecified address",
          ["[::ffff:127.0.0.1]"] = "is an IPv4-mapped address" }) do
        local got, why = get("http://" .. host .. ":" .. port .. "/", nil, version)
        assert(got == nil and tostring(why):find(said, 1, true) ~= nil, host .. ": " .. tostring(why))
      end
    end
    local got, why = Fetch.request("http://127.0.0.1:" .. port .. "/", { public_only = true })
    assert(got == nil and tostring(why):find("refused by public_only", 1, true) ~= nil, tostring(why))
    assert(had() == 0, tostring(had()))
    assert(Http.get("http://127.0.0.1:" .. port .. "/", { timeout_ns = Clock.seconds(20) }))
  end)
end

--- The exception is the host's alone: a redirect from it to another name
--- of the same machine is refused.
local function test_a_redirect_is_held_to_public_addresses_as_the_url_is()
  served(function(port: string, had: function(): integer)
    local start = "http://127.0.0.1:" .. port .. "/to?"
    for i, host in ipairs({ "localhost", "0.0.0.0", "10.0.0.1", "169.254.169.254" }) do
      local got, why = get(start .. "http://" .. host .. ":" .. port .. "/", { "127.0.0.1" })
      assert(got == nil and tostring(why):find("refused by public_only", 1, true) ~= nil, host .. ": " .. tostring(why))
      assert(had() == i, host .. ": " .. tostring(had()))
    end
    -- Past the check, however ::1 is written; nothing listens there.
    for _, named in ipairs({ "::1", "[::1]", "0:0:0:0:0:0:0:1" }) do
      local _, why = get("http://[::1]:" .. port .. "/", { named })
      assert(why ~= nil and tostring(why):find("public_only", 1, true) == nil, named .. ": " .. tostring(why))
    end
    assert(get(start .. "http://LocalHost.:" .. port .. "/", { "127.0.0.1", "LOCALHOST" }))
  end)
end

--- A connection made without the option is no proof of its address.
local function test_a_kept_connection_serves_no_request_with_the_option()
  served(function(port: string, had: function(): integer)
    local url = "http://127.0.0.1:" .. port .. "/"
    local first = assert(Http.get(url, { timeout_ns = Clock.seconds(20) }))
    local got, _ = get(url)
    assert(got == nil and had() == 1, tostring(had()))
    assert(assert(Http.get(url, { timeout_ns = Clock.seconds(20) })).body == first.body, "the connection was not kept")
  end)
end

--- The proxy would look the host up, and no address would be checked.
local function test_a_request_through_a_proxy_is_refused()
  served(function(port: string, had: function(): integer)
    assert(Env.with("http_proxy", "http://127.0.0.1:" .. port, function()
      local got, why = get("http://site.example/")
      assert(got == nil and tostring(why):find("through the proxy that http_proxy names", 1, true) ~= nil, tostring(why))
      assert(had() == 0)
      assert(get("http://site.example/", { "site.example" }))
    end))
  end)
end

local function test_options_that_do_not_go_together_raise()
  local function open(opts: Http.GetOptions): function()
    return function() local _, _ = Http.get("http://site.example/", opts) end
  end
  local via = Net.unix("/nowhere.sock")
  assert(Test.raises(open({ timeout_ns = Clock.seconds(1), public_only = true, via = via }), "takes no opts.dial or opts.via"))
  assert(Test.raises(open({ timeout_ns = Clock.seconds(1), private_hosts = { "a" } }), "beside opts.public_only"))
  for _, host in ipairs({ "", "127.0.0.1:80", "site.example:80", "[::1]:80" }) do
    assert(Test.raises(open({ timeout_ns = Clock.seconds(1), public_only = true, private_hosts = { host } }), "a list of hosts"), host)
  end
end
