--- The raw calls a sandbox's own setup makes (internal.cosmic.testing's
--- mount, umount2, pivot_root, unshare, setns and chroot), which every core carries:
--- each in its shape, true, or false, the message and the errno, never a
--- raise. What they do inside a sandbox is
--- cosmic/child_policy_nest_calls_test.tl's. Beside them, the listen
--- and connect at an abstract unix name, which answer ENOSYS off Linux;
--- what Landlock's scope makes of them is core/grants_child_test.tl's.

local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

--- Made so that nothing changes, run as anyone, sandboxed or not: an
--- unshare of nothing, and the rest on what is not there to act on.
local function test_the_sandbox_calls_answer_true_or_an_errno(tmp: string)
  local function shaped(name: string, ok: boolean, why?: string, errno?: integer)
    assert(ok == true or (ok == false and type(why) == "string" and why ~= "" and
      errno ~= nil and errno > 0), name .. ": " .. tostring(why))
  end
  local missing = tmp .. "/missing"
  local ok, why, errno = testing.unshare(0)
  assert(ok or errno == sys.EPERM or errno == sys.ENOSYS, "unshare(0): " .. tostring(why))
  shaped("unshare", ok, why, errno)
  ok, why, errno = testing.mount(nil, missing, nil, 0)
  assert(not ok, "a mount of nothing on nothing")
  shaped("mount", ok, why, errno)
  ok, why, errno = testing.umount2(missing, 0)
  assert(not ok, "an unmount of nothing")
  shaped("umount2", ok, why, errno)
  ok, why, errno = testing.pivot_root(missing, missing)
  assert(not ok, "a pivot into nothing")
  shaped("pivot_root", ok, why, errno)
  ok, why, errno = testing.setns(-1, 0)
  assert(not ok, "setns on no descriptor")
  shaped("setns", ok, why, errno)
  ok, why, errno = testing.chroot(missing)
  assert(not ok, "a chroot into nothing")
  shaped("chroot", ok, why, errno)
  Test.raises(function() local _, _ = testing.mount(nil, missing, nil, -1) end) -- negative mount flags raise
end

--- A watch and an attribute read by path answer true or an errno: this
--- worker's filter may refuse either, and off Linux both are ENOSYS.
local function test_the_calls_that_look_by_path_answer_true_or_an_errno(tmp: string)
  local missing = tmp .. "/missing"
  local refused = { [sys.ENOENT] = true, [sys.ENOSYS] = true, [sys.EOPNOTSUPP] = true }
  local ok, why, errno = testing.path_attribute(missing, "user.none")
  assert(not ok and refused[errno] == true, "path_attribute: " .. tostring(why))
  local watched, watch_why, watch_errno = testing.path_watch(missing)
  assert(not watched and refused[watch_errno] == true, "path_watch: " .. tostring(watch_why))
end

--- A listen at an abstract name gives a descriptor that a connect then
--- reaches, or an errno (ENOSYS off Linux, EPERM where this worker makes
--- no unix socket); a connect to a name nobody listens on is refused;
--- an empty name raises.
local function test_the_abstract_socket_calls_answer_a_descriptor_or_an_errno()
  local name = "cosmic-syscalls-namespace-test-" .. tostring(sys.getpid())
  local nobody, nobody_why, nobody_errno = testing.abstract_connect(name .. "-nobody")
  assert(nobody == false and type(nobody_why) == "string" and math.type(nobody_errno) == "integer" and
    nobody_errno > 0, "a connect to no listener: " .. tostring(nobody_why))
  local fd, why, errno = testing.abstract_listen(name)
  if fd == nil then
    assert(errno == sys.ENOSYS or errno == sys.EPERM, "abstract_listen: " .. tostring(why))
  else
    local reached, reach_why = testing.abstract_connect(name)
    local _, _ = sys.close(fd)
    assert(reached == true, "a connect to the listener: " .. tostring(reach_why))
  end
  Test.raises(function() local _, _, _ = testing.abstract_listen("") end)
  Test.raises(function() local _, _, _ = testing.abstract_connect(string.rep("x", 108)) end)
end

--- An unbound socket is a descriptor, or an errno (ENOSYS off Linux,
--- EPERM where this worker makes none of its kind); a connect through a
--- handed unix one reaches a listener, and a reach of a port nothing
--- listens on through a TCP one is refused; what is not a kind, a port
--- or a descriptor raises.
local function test_a_handed_socket_reaches_or_answers_an_errno()
  local name = "cosmic-syscalls-namespace-handed-" .. tostring(sys.getpid())
  local listener, _, _ = testing.abstract_listen(name)
  local unix, unix_why, unix_errno = testing.unbound_socket("unix")
  if unix == nil then
    assert(unix_errno == sys.ENOSYS or unix_errno == sys.EPERM, "unbound_socket: " .. tostring(unix_why))
  elseif listener ~= nil then
    local reached, reach_why = testing.abstract_connect(name, unix)
    assert(reached == true, "a connect of the handed socket: " .. tostring(reach_why))
  end
  if unix ~= nil then local _, _ = sys.close(unix) end
  if listener ~= nil then local _, _ = sys.close(listener) end
  -- A connect to a socket file that is not there is refused, or the
  -- call is not this platform's.
  local fresh, _, _ = testing.unbound_socket("unix")
  local nowhere, nowhere_why, nowhere_errno = testing.path_connect(fresh or 0, "/nonexistent/cosmic.sock")
  if fresh ~= nil then local _, _ = sys.close(fresh) end
  assert(not nowhere and math.type(nowhere_errno) == "integer" and nowhere_errno > 0, tostring(nowhere_why))
  Test.raises(function() local _, _, _ = testing.path_connect(0, "") end)
  local tcp, tcp_why, tcp_errno = testing.unbound_socket("tcp")
  local reached, why, errno = testing.loopback_reach(tcp or 0, 9)
  if tcp == nil then
    assert(tcp_errno == sys.ENOSYS or tcp_errno == sys.EPERM, "unbound_socket: " .. tostring(tcp_why))
    assert(not reached and math.type(errno) == "integer" and errno > 0, "no socket: " .. tostring(why))
  else
    local _, _ = sys.close(tcp)
    assert(not reached and why:find("refused", 1, true) ~= nil, "nothing listens at 9: " .. tostring(why))
  end
  Test.raises(function() local _, _, _ = testing.unbound_socket("sctp") end)
  -- A System V object is made and removed, or refused where the filter holds.
  for _, kind in ipairs({ "shm", "sem", "msg" }) do
    local id, id_why, id_errno = testing.sysv_make(kind)
    if id == nil then
      assert(id_errno == sys.ENOSYS or id_errno == sys.EPERM, "sysv_make: " .. tostring(id_why))
    else
      assert(testing.sysv_remove(kind, id))
    end
    local again, again_why, again_errno = testing.sysv_remove(kind, id or 0x7ffffff0)
    assert(not again and math.type(again_errno) == "integer" and again_errno > 0, tostring(again_why))
  end
  Test.raises(function() local _, _, _ = testing.sysv_make("pipe") end)
  Test.raises(function() local _, _, _ = testing.loopback_reach(0, 0) end)
end
