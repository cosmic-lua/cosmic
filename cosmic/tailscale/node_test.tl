--- [`cosmic.tailscale.node`]'s check of a Tailscale Service's name.

local TsNode = require("cosmic.tailscale.node")

--- A Service's name is `svc:` and one DNS label, upper case included,
--- as Go's `ServiceName.Validate` takes it.
local function test_service_names_are_svc_and_a_label()
  for _, name in ipairs({ "svc:hub", "svc:a", "svc:0", "svc:web-2", "svc:Hub", "svc:a--b",
      "svc:" .. string.rep("a", 63) }) do
    assert(TsNode.service_name_ok(name), name)
  end
  for _, name in ipairs({ "hub", "svc:", "svc:-hub", "svc:hub-", "svc:a.b", "svc:a b", "svc:a/b",
      "svc:a_b", "svc:h\195\188b", "svc:hub\n", "svc:" .. string.rep("a", 64), "SVC:hub", "tag:hub",
      " svc:hub" }) do
    assert(not TsNode.service_name_ok(name), name)
  end
end
