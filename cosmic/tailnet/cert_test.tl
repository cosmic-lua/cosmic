--- [`cosmic.tailnet.cert`]'s reading of control's CertDomains: only
--- names that look like DNS names, so none names a path out of the
--- node's state directory.

local Cert = require("cosmic.tailnet.cert")
local type Failure = require("cosmic.failure")
local Test = require("cosmic.test")

local function test_only_names_that_look_valid_are_certified()
  for _, name in ipairs({ "wiki.example.ts.net", "a-b.c.ts.net", "x.y" }) do
    assert(Cert.looks_valid(name), name)
  end
  for _, name in ipairs({ "", "localhost", "../../etc.ts.net", "a/b.ts.net", "a..b", ".a.b", "a.b.", "*.x.ts.net",
      "a:b.ts.net", "a\\b.ts.net", "a\0b.ts.net", string.rep("a", 250) .. ".net" }) do
    assert(not Cert.looks_valid(name), name)
  end
  local found = Cert.domains({ CertDomains = { "wiki.example.ts.net", "../x.ts.net", 7, "" } })
  assert(#found == 1 and found[1] == "wiki.example.ts.net", table.concat(found, ","))
  assert(#Cert.domains(nil) == 0 and #Cert.domains({}) == 0)
  Test.raises(function()
    local _ = Cert.auto({
      domain = "x.y", dir = "d", settle_ns = -1,
      set_dns = function(_: string, _: string): (true) | (nil, Failure) return true end,
    })
  end, "settle_ns")
end
