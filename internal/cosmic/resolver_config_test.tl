local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local ResolverConfig = require("internal.cosmic.resolver_config")

--- What `text`, a resolv.conf, says, with neither variable set.
local function parsed(text: string): ResolverConfig.Config
  assert(Env.set("LOCALDOMAIN", nil))
  assert(Env.set("RES_OPTIONS", nil))
  return ResolverConfig.parsed(text)
end

--- The servers of `config`, as the relay is told them.
local function servers_of(config: ResolverConfig.Config): string
  local entries: mut {string} = {}
  for i, server in ipairs(config.servers) do
    entries[i] = ResolverConfig.server_entry(server)
  end
  return table.concat(entries, " ")
end

local function test_resolv_conf_is_read()
  local config = parsed(table.concat({
    "# nameserver 192.0.2.1", "; search no.example", "domain first.example",
    "\tnameserver 192.0.2.53 # the first", "nameserver fe80::1%eth0", "nameserver fe80::2", "nameserver dns.example",
    "nameserver", "nameserver 2001:db8::53\r", "search corp.example. lab.example", "options ndots:3 timeout:7 edns0",
    "sortlist 192.0.2.0", "nameserver 192.0.2.54",
  }, "\n"))
  assert(servers_of(config) == "192.0.2.53:53 [fe80::1]:53%eth0 [2001:db8::53]:53 192.0.2.54:53", servers_of(config))
  assert(table.concat(config.domains, " ") == "corp.example lab.example")
  assert(config.ndots == 3 and config.wait_ns == Clock.seconds(7) and not config.tcp)
end

local function test_an_empty_resolv_conf_asks_this_host()
  local config = parsed("")
  assert(servers_of(config) == "127.0.0.1:53" and #config.domains == 0 and config.ndots == 1)
end

local function test_options_are_held_to_their_bounds()
  local config = parsed("options ndots:99 timeout:4000\noptions ndots:x timeout:0 ndots:99999999999999999999")
  assert(config.ndots == 15 and config.wait_ns == Clock.seconds(30))
  assert(parsed("options use-vc").tcp)
end

local function test_rotate_keeps_every_server()
  local config = parsed("options rotate\nnameserver 192.0.2.1\nnameserver 192.0.2.2\nnameserver 192.0.2.3")
  local servers = servers_of(config)
  assert(#config.servers == 3)
  for i = 1, 3 do
    assert(servers:find("192.0.2." .. tostring(i) .. ":53", 1, true) ~= nil, servers)
  end
end

local function test_the_environment_overrides_the_file()
  assert(Env.set("LOCALDOMAIN", "env.example"))
  assert(Env.set("RES_OPTIONS", "ndots:2 use-vc"))
  local config = ResolverConfig.parsed("search corp.example\noptions ndots:5")
  assert(table.concat(config.domains, " ") == "env.example" and config.ndots == 2 and config.tcp)
end

local function test_nsswitch_orders_the_sources()
  for text, want in pairs({
      [""] = "files dns", ["hosts: files dns\n"] = "files dns", ["passwd: files\nhosts:\tdns [!UNAVAIL=return] files"] = "dns files",
      ["hosts: files mymachines resolve [!UNAVAIL=return] dns myhostname"] = "files dns", ["hosts: files # dns"] = "files",
      ["hosts: db"] = "files dns", ["#hosts: dns"] = "files dns",
  }) do
    assert(table.concat(ResolverConfig.sources(text), " ") == want, text)
  end
end

local function test_the_hosts_file_gives_a_names_own_lines()
  local text = table.concat({
    "127.0.0.1\tlocalhost", "192.0.2.1 box.test other.test # 192.0.2.9 comment.test", "  2001:DB8::1 BOX.test",
    "192.0.2.1 box.test", "192.0.2.2 bigbox.test box.test.example", "nonsense box.test", "192.0.2.3 other.test box.test\r",
    "#192.0.2.4 box.test", "::ffff:192.0.2.5 box.test",
  }, "\n")
  local function listed(name: string): string
    local out: mut {string} = {}
    for i, resolved in ipairs(ResolverConfig.hosts_addresses(text, name)) do
      out[i] = resolved.family .. " " .. resolved.address
    end
    return table.concat(out, ", ")
  end
  assert(listed("Box.Test") == "ipv4 192.0.2.1, ipv6 2001:db8::1, ipv4 192.0.2.3, ipv6 ::ffff:192.0.2.5", listed("box.test"))
  for _, name in ipairs({ "comment.test", "box", "test", "192.0.2.1", "missing.test" }) do
    assert(listed(name) == "", name)
  end
end

local function test_a_resolv_conf_that_is_not_there_says_nothing_and_an_unreadable_one_fails(tmp: string)
  assert(#assert(ResolverConfig.system(tmp .. "/none")).servers == 1)
  assert(Fs.mkdirs(tmp .. "/dir"))
  local config, why = ResolverConfig.system(tmp .. "/dir")
  assert(config == nil and why.kind == "system")
end
