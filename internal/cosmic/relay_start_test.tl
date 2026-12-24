--- The relay's policy on each platform, and the upstream a numeric host
--- names, which the start tells the relay without a lookup.

local RelayStart = require("internal.cosmic.relay_start")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local type Config = require("internal.cosmic.relay_config")

local DIGEST <const> = string.rep("0", 64)

local function test_the_relays_policy_differs_by_platform_only_in_what_holds_it()
  local linux = RelayStart.policy("/tmp/relay.db", DIGEST)
  local macos = RelayStart.policy("/tmp/relay.db", DIGEST, true)
  for _, policy in ipairs({ linux, macos }) do
    local database = assert(assert(policy.setup).database)
    assert(database.path == "/tmp/relay.db" and database.sha256 == DIGEST)
    for _, grant in ipairs(Sandbox.paths(policy)) do
      assert(grant.letters == "r", grant.path .. " is granted " .. grant.letters)
    end
    assert(#Sandbox.connects(policy) == 0 and #Sandbox.calls(policy) == 0)
  end
  -- The hosts file alone: the relay is handed its name servers, and reads
  -- no resolv.conf, nsswitch.conf or host.conf.
  for _, policy in ipairs({ linux, macos }) do
    for _, grant in ipairs(Sandbox.paths(policy)) do
      assert(grant.path == "/etc/hosts", grant.path .. " is granted")
    end
  end
  assert(table.concat(assert(linux.isolate), ",") == "proc" and #Sandbox.profiles(linux) == 0)
  assert(table.concat(Sandbox.profiles(macos), ",") == "system" and macos.isolate == nil)
end

local function test_a_numeric_upstream_is_its_own_address_in_canonical_text()
  for host, want in pairs({ ["192.0.2.7"] = "192.0.2.7", ["2001:DB8:0:0:0:0:0:1"] = "2001:db8::1",
      ["::ffff:192.0.2.7"] = "::ffff:c000:207" }) do
    local up: Config.Upstream = { host = host, port = 3128, no_proxy = {} }
    local addresses = assert(RelayStart.resolved_upstream(up))
    assert(#addresses == 1 and addresses[1] == want, host .. ": " .. tostring(addresses[1]))
  end
end

--- Two secrets of one host where one holds the other are refused, by name
--- alone. The test's own environment gives them.
local function test_a_secret_that_holds_another_is_refused_for_one_host()
  local short = "0123456789abcdef"
  assert(sys.setenv("COSMIC_T_SHORT", short))
  assert(sys.setenv("COSMIC_T_LONG", short .. "-more"))
  local function of(host: string): {Config.Credential}?, string
    return RelayStart.credentials({ grants = { { credential = "COSMIC_T_SHORT", host = "h.test" }, { credential = "COSMIC_T_LONG", host = host } } })
  end
  local both, why = of("h.test")
  assert(both == nil and why:find("holds the other", 1, true) ~= nil and why:find(short, 1, true) == nil, why)
  assert(#assert(of("g.test")) == 2, "each host has one")
end
