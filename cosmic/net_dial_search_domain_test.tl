--- [`Net.dial`] of a name that only a `search` domain of resolv.conf
--- knows. A lookup that is given its servers reads no resolv.conf, so the
--- dial runs in a sandbox whose /etc/resolv.conf is the test's own, and
--- asks a stand-in name server on that sandbox's loopback.

local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local searchable = require("internal.build.searchable")
local ChildPolicy = require("internal.build.child_policy_fixture")
-- Required, so the fake's main is of the test's closure.
local _ = require("internal.build.search_domain_fake")

--- `nest`, for the root and the network of the child's own, and loopback,
--- without which this worker, and so the child, may make no inet socket.
Test.policy{
  grants = { { calls = "nest" } },
  loopback = { "127.0.0.1" },
  env = { "TMPDIR" },
  requires = { "nest" },
}

--- Where the stand-in name server listens: the network is the child's own,
--- so nothing else holds the port.
local CONFIG <const> = "nameserver [127.0.0.1]:5353\nsearch corp.example.test\noptions ndots:1\n"

--- What dialing `names` in the sandbox printed, with `switch` for its nsswitch.conf.
local function dialed(tmp: string, names: {string}, switch?: string): string
  local program = assert(Fake.build(searchable.open(tmp) .. "/fake", "internal.build.search_domain_fake"))
  local home = Fs.dirname(program)
  local config = tmp .. "/resolv.conf"
  assert(Fs.write(config, CONFIG))
  searchable.share(config)
  local switching = tmp .. "/nsswitch.conf"
  assert(Fs.write(switching, switch or "hosts: files dns\n"))
  searchable.share(switching)
  local ran = ChildPolicy.under(program, { isolate = { "file" }, grants = {
    { path = program, letters = "rx" },
    { path = "/etc/resolv.conf", letters = "r", from = config },
    { path = "/etc/nsswitch.conf", letters = "r", from = switching },
    { loopback = "127.0.0.1" },
  } }, home, names)
  assert(ran.code == 0, tostring(ran.code) .. ": " .. ran.said)
  return ran.said
end

--- A name with a dot is first asked as written. It is not found, so the
--- dial makes a second lookup, under the domain.
local function test_a_name_not_found_as_written_is_reached_under_the_search_domain(tmp: string)
  local said = dialed(tmp, { "box.lab" })
  assert(said == "box.lab: reached 127.0.0.1\nasked box.lab box.lab.corp.example.test\n", said)
end

--- A name with fewer dots than `ndots` is asked under the domain first,
--- which answers here.
local function test_a_name_with_no_dot_is_reached_under_the_search_domain(tmp: string)
  local said = dialed(tmp, { "box" })
  assert(said == "box: reached 127.0.0.1\nasked box.corp.example.test\n", said)
end

--- A system that looks hosts up in its files alone asks no server for an address, and still asks for other records.
local function test_records_are_asked_for_whatever_nsswitch_says_of_hosts(tmp: string)
  local said = dialed(tmp, { "box", "mx:box" }, "hosts: files\n")
  said = said:gsub("^box: box:%d+: ", "box: ")
  assert(said == "box: name not found\nmx:box: mail.test\nasked box.corp.example.test\n", said)
end
