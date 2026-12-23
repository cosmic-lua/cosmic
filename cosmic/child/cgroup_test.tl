--- Where a sandbox's cgroup is made and which grants reach it. A live one is in cosmic/child_policy_cgroup_test.tl.

local Cgroup = require("cosmic.child.cgroup")

local function test_beside_is_the_cgroup_above_this_processs_own()
  assert(Cgroup.beside("0::/user.slice/app.service/main\n") == "/sys/fs/cgroup/user.slice/app.service")
  assert(Cgroup.beside("9:name=systemd:/\n8:pids:/a\n0::/main\n") == "/sys/fs/cgroup")
end

local function test_beside_refuses_what_is_not_delegated()
  for line, says in pairs({
      ["8:pids:/a\n"] = "version 2", ["0::/\n"] = "topmost", ["0::/../other/x\n"] = "outside",
      ["0::/system.slice/app.service\n"] = "/system.slice, is systemd's",
      ["0::/user.slice/user-1.slice/user@1.service/app.slice/a.scope\n"] = "app.slice, is systemd's",
  }) do
    local dir, why = Cgroup.beside(line)
    assert(dir == nil and why:find(says, 1, true) ~= nil, line .. why)
  end
end

local function test_reached_is_a_write_at_above_or_beneath_the_cgroups()
  for _, path in ipairs({ "/", "/sys", "/sys/fs/cgroup", "/sys/fs/cgroup/a" }) do
    assert(Cgroup.reached(path):find("grant to write " .. path, 1, true) ~= nil, path)
  end
  for _, path in ipairs({ "/tmp", "/sys/fs/cgroups", "/sys/fs/c", "/system" }) do
    assert(Cgroup.reached(path) == "", path)
  end
end

local function test_controllers_are_what_the_limits_need()
  assert(#Cgroup.controllers(nil) == 0 and #Cgroup.controllers({ processes = 1 }) == 0)
  assert(table.concat(Cgroup.controllers({ memory_bytes = 1, cpu_percent = 1 }), " ") == "memory cpu")
end
