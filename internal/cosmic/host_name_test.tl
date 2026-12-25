--- Holds [`internal.cosmic.host_name`]: which hosts are this machine's or its own network's, and which names lie under a domain.

local HostName = require("internal.cosmic.host_name")

local function test_what_is_this_machines_or_its_networks()
  for _, host in ipairs({ "nas", "NAS.", "localhost", "a.localhost", "printer.local.", "0.0.0.0", "10.1.2.3", "10.0.0.1.", "127.0.0.1.", "127.0.0.2", "169.254.169.254",
      "172.31.0.1", "192.168.1.1", "::", "::1", "fd00::1", "fec0::1", "fe80::1%eth0", "::ffff:10.0.0.1" }) do
    assert(HostName.is_local(host), host)
  end
  for _, host in ipairs({ "", "example.com", "a.notlocal", "local.example.com", "134744072", "0x08080808", "127.1", "8.8.8.8", "100.64.0.1", "172.32.0.1",
      "2606:4700::1", "::ffff:8.8.8.8", "64:ff9b::a00:1", "::ffff", "a:b" }) do
    assert(not HostName.is_local(host), host)
  end
end

local function test_what_lies_under_a_domain()
  assert(HostName.under("db.My-Net.example.com.", "my-net.example.com") and HostName.under("ts.net", "ts.net."))
  assert(not HostName.under("ats.net", "ts.net") and not HostName.under("net", "ts.net") and not HostName.under("a.b", ""))
end
