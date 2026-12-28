--- [`Sandbox.restrict`] (cosmic/sandbox/init.tl) on a live process: the kernel's
--- own verdict on the Landlock ruleset, the seccomp filter and the rlimits
--- it makes of a policy. Restricting is for good, so every case restricts a
--- child of this program (`cosmic -e`, started past its launcher), which
--- prints what it could and could not do and ends; the test reads that.
--- Every case needs a sandbox (`requires`): where the platform gives none
--- they are not applicable, and where this host's kernel refuses Landlock
--- or seccomp a child that reports it skips its case (Test.skip). What a
--- restriction refuses before anything holds the process, which needs no
--- sandbox, is cosmic/sandbox_restrict_refusal_test.tl's.

-- The child loads these from the store, which holds this test's closure alone.
local _net = require("cosmic.net")
local _proc = require("cosmic.proc")
local _sandbox = require("cosmic.sandbox")
local _store = require("cosmic.store")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Fake = require("cosmic.fake")
local Restrict = require("internal.build.sandbox_restrict_fixture")
-- Required, so the fake's main is of this test's closure.
local _ = require("internal.build.sandbox_restrict_fake")

--- The program is this one, which a test starts only with `tool`; its
--- temporary directory is the test's own.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  env = { "TMPDIR" },
  requires = { "sandbox" },
}

local DENIED <const> = "Permission denied"

--- Lua source that restricts to `policy` (Lua source of a table), says
--- `restrict=<ok> <why>`, and goes on only where it held.
local function restricted(policy: string, rest: string): string
  return string.format([[
local restricted, restricted_why = Sandbox.restrict(%s)
if not restricted and tostring(restricted_why):find("Landlock is not available here", 1, true) ~= nil then
  say("skip", restricted_why)
  return 0
end
say("restrict", restricted, if restricted_why == nil then "" else tostring(restricted_why) end)
if not restricted then return 0 end
%s
]], policy, rest)
end

local function test_a_granted_path_is_read_and_its_sibling_is_not(tmp: string)
  assert(Fs.mkdirs(tmp .. "/ro"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Fs.write(tmp .. "/ro/a", "alpha"))
  assert(Fs.write(tmp .. "/other/b", "beta"))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"r\" } } }", tmp .. "/ro"),
    string.format([[
say("granted", reads(%q))
say("sibling", reads(%q))
say("create", writes(%q))
say("overwrite", writes(%q))
]], tmp .. "/ro/a", tmp .. "/other/b", tmp .. "/ro/new", tmp .. "/ro/a")))
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(said.lines["granted"] == "alpha", said.raw)
  assert(said.lines["sibling"] == "denied: " .. DENIED, said.raw)
  -- Read alone is not write, whether to make a file or to change one.
  assert(said.lines["create"] == "denied: " .. DENIED, said.raw)
  assert(said.lines["overwrite"] == "denied: " .. DENIED, said.raw)
end

local function test_w_and_c_give_writing_and_creating(tmp: string)
  assert(Fs.mkdirs(tmp .. "/rw"))
  assert(Fs.write(tmp .. "/rw/f", "x"))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"rwc\" } } }", tmp .. "/rw"),
    string.format([[
say("overwrite", writes(%q))
say("create", writes(%q))
]], tmp .. "/rw/f", tmp .. "/rw/made")))
  assert(said.lines["overwrite"] == "wrote" and said.lines["create"] == "wrote", said.raw)
  do
    assert(assert(Fs.status(tmp .. "/rw/made")).exists)
  end
end

--- A directory's descriptor removes an empty directory in it and makes a
--- symbolic link in it (Fs.Dir:rmdir, :symlink) only where a grant gives
--- `c` beneath it: Landlock's REMOVE_DIR and MAKE_SYM rights, which `r`
--- and `w` leave out, refuse both with EACCES.
local function test_c_gives_a_dirs_rmdir_and_symlink_and_r_and_w_do_not(tmp: string)
  for _, case in ipairs({ "rw", "rwc" }) do
    assert(Fs.mkdirs(tmp .. "/" .. case .. "/empty"))
    -- Fs.dir follows no link, and the test's directory is reached by one.
    local root = assert(sys.realpath(tmp .. "/" .. case))
    local said = Restrict.in_child(restricted(
      string.format("{ grants = { { path = %q, letters = %q } } }", root, case),
      string.format([[
local d = assert(Fs.dir(%q))
local gone, gone_why = d:rmdir("empty")
say("rmdir", gone == true, gone_why)
local made, made_why = d:symlink("target", "link")
say("symlink", made == true, made_why)
d:close()
]], root)))
    assert(said.lines["restrict"] == "true ", said.raw)
    local present = assert(Fs.status(root .. "/empty")).exists
    local linked = Fs.readlink(root .. "/link") == "target"
    if case == "rwc" then
      assert(said.lines["rmdir"] == "true nil" and said.lines["symlink"] == "true nil", said.raw)
      assert(not present and linked, said.raw)
    else
      assert(assert(said.lines["rmdir"]):find("^false .*" .. DENIED), said.raw)
      assert(assert(said.lines["symlink"]):find("^false .*" .. DENIED), said.raw)
      assert(present and not linked, said.raw)
    end
  end
end

local function test_the_filter_refuses_a_socket_and_a_process(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"rx\" } } }", probe),
    string.format([[
local conn, why = Net.connect(Net.tcp("127.0.0.1", 9))
say("socket", conn ~= nil, why)
local started, trouble = Child.start({ %q, "print", "hi" }, { timeout_ns = Child.FOREVER, process_group = false })
say("fork", started ~= nil, trouble)
]], probe)))
  -- Not "Connection refused", which a socket the filter let through would meet.
  assert(assert(said.lines["socket"]):find("^false") and assert(said.lines["socket"]):find("Operation not permitted", 1, true),
    said.raw)
  assert(assert(said.lines["fork"]):find("^false") and assert(said.lines["fork"]):find("Operation not permitted", 1, true),
    said.raw)
end

--- Grants with no `x` run no program: the exec filter refuses it (EPERM)
--- before Landlock would (EACCES), so the text says which layer held. A
--- process forked after the restriction inherits both.
local function test_grants_with_no_x_run_no_program(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"r\" }, { calls = \"fork\" } } }", probe),
    string.format([[
local ran, trouble = Child.run({ %q, "print", "hi" }, { timeout_ns = Child.FOREVER, process_group = false, stdout = "capture" })
if ran ~= nil then say("child", ran.ok, ran.stdout) else say("child", false, trouble) end
local why = require("cosmic.proc").exec({ %q, "print", "replaced" })
say("exec", why)
]], probe, probe)))
  -- The exec failed, so this process went on to say so, and was not replaced.
  assert(said.raw:find("replaced", 1, true) == nil, said.raw)
  assert(assert(said.lines["exec"]):find("Operation not permitted", 1, true),
    said.raw)
  assert(assert(said.lines["child"]):find("^false"), said.raw)
end

--- A later restriction that grants `x` does not lift the filter an
--- earlier one with no `x` added: the kernel holds every layer.
local function test_a_later_x_grant_runs_no_program_after_none(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"r\" } } }", probe),
    string.format([[
local again, again_why = Sandbox.restrict({ grants = { { path = %q, letters = "rx" } } })
say("again", again, if again_why == nil then "" else tostring(again_why) end)
local why = require("cosmic.proc").exec({ %q, "print", "replaced" })
say("exec", why)
]], probe, probe)))
  assert(said.raw:find("replaced", 1, true) == nil, said.raw)
  assert(assert(said.lines["again"]):find("^true"), said.raw)
  assert(assert(said.lines["exec"]):find("Operation not permitted", 1, true), said.raw)
end

--- Two restrictions stacked hold the process to what
--- [`Sandbox.intersect`] returns for the two: the kernel's verdict on each
--- path is the one [`Sandbox.allows`] gives the intersection, and
--- [`Sandbox.held`] is that intersection.
local function test_two_restrictions_hold_what_intersect_answers(tmp: string)
  for _, dir in ipairs({ "/a/x", "/a/y", "/a/z" }) do
    assert(Fs.mkdirs(tmp .. dir))
    assert(Fs.write(tmp .. dir .. "/f", "data"))
  end
  local a: Sandbox.Policy = { grants = { { path = tmp .. "/a", letters = "rw" } } }
  local b: Sandbox.Policy = { grants = { { path = tmp .. "/a/x", letters = "r" }, { path = tmp .. "/a/y", letters = "w" } } }
  local probes: mut {string} = {}
  for _, dir in ipairs({ "x", "y", "z" }) do
    local file = tmp .. "/a/" .. dir .. "/f"
    probes[#probes + 1] = string.format("say(%q, reads(%q))", "read_" .. dir, file)
    probes[#probes + 1] = string.format("say(%q, writes(%q))", "write_" .. dir, file)
  end
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"rw\" } } }", tmp .. "/a"), string.format([[
local again, again_why = Sandbox.restrict({ grants = { { path = %q, letters = "r" }, { path = %q, letters = "w" } } })
say("again", again, if again_why == nil then "" else tostring(again_why) end)
local held = assert(Sandbox.held())
say("held", #assert(held.grants))
%s
]], tmp .. "/a/x", tmp .. "/a/y", table.concat(probes, "\n"))))
  assert(assert(said.lines["again"]):find("^true"), said.raw)
  assert(said.lines["held"] == "2", said.raw)
  local both = assert(Sandbox.intersect(a, b))
  for _, dir in ipairs({ "x", "y", "z" }) do
    local file = tmp .. "/a/" .. dir .. "/f"
    for _, probe in ipairs({ { "read", "r" }, { "write", "w" } }) do
      local verb, letter = assert(probe[1]), assert(probe[2])
      local line = assert(said.lines[verb .. "_" .. dir], said.raw)
      local allowed = Sandbox.allows(both, file, letter).ok
      assert((line:find("^denied") == nil) == allowed, verb .. " " .. dir .. ": " .. line .. "\n" .. said.raw)
    end
  end
end

local function test_the_fork_promise_lets_a_process_start(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"rx\" }, { calls = \"fork\" } } }", probe),
    string.format([[
local result, trouble = Child.run({ %q, "print", "hi" }, { timeout_ns = Child.FOREVER, process_group = false, stdout = "capture" })
if result ~= nil then say("fork", result.ok, result.stdout) else say("fork", false, trouble) end
]], probe)))
  assert(assert(said.lines["fork"]):find("^true"), said.raw)
end

--- A process that holds itself to no `jit` is held by MDWE too, as a
--- child spawn starts with none is (core/exec_mdwe.c), where the kernel
--- has it (Linux 6.3): it can give no mapping PROT_EXEC it did not have,
--- and what it starts, which the kernel keeps it for, says so. One that
--- promises `jit` is left as it was.
local function test_a_process_with_no_jit_holds_itself_to_mdwe(tmp: string)
  local own, _ = require("internal.cosmic.process").mdwe()
  if own == nil then Test.skip("this kernel has no MDWE") end
  -- A worker held to it already would show it whatever restrict did.
  if own ~= 0 then Test.skip("this worker is held to MDWE already") end
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local run = string.format([[
local result, trouble = Child.run({ %q, "mdwe" }, { timeout_ns = Child.FOREVER, process_group = false, stdout = "capture" })
if result ~= nil then say("mdwe", result.stdout) else say("mdwe", trouble) end
]], probe)
  for _, jit in ipairs({ false, true }) do
    local said = Restrict.in_child(restricted(string.format(
      "{ grants = { { path = %q, letters = \"rx\" }, { calls = \"fork\" }%s } }", probe,
      if jit then ", { calls = \"jit\" }" else "" end), run))
    if said.lines["skip"] ~= nil then Test.skip(said.lines["skip"]!, "landlock") end
    assert(said.lines["restrict"] == "true ", said.raw)
    local held = if jit then "0" else "1" end
    assert(said.lines["mdwe"] == held, "jit " .. tostring(jit) .. ": " .. said.raw)
  end
end

--- Landlock's signal scope (ABI 6) is what lets the filter's signal calls
--- take any pid: a process the sandbox forks signals itself and what it
--- forked, and nothing outside the sandbox. Below ABI 6 the filter keeps
--- the calls to the pid it was built for.
local function test_the_signal_scope_lets_a_forked_process_signal_what_is_inside(tmp: string)
  local abi, _ = require("internal.cosmic.process").landlock_abi()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local sibling = assert(Child.start({ probe, "sleep-forever" }, { timeout_ns = Child.FOREVER, process_group = false }))
  local said = Restrict.in_child(restricted(
    string.format("{ grants = { { path = %q, letters = \"rx\" }, { calls = \"fork\" } } }", probe),
    string.format([[
local own, _ = Child.run({ %q, "signal", "TERM" }, { timeout_ns = Child.FOREVER, process_group = false, stdout = "capture", stderr = "stdout" })
if own ~= nil then say("self", own.signal, own.code, own.stdout) else say("self", nil, nil, nil) end
local held = assert(Child.start({ %q, "sleep-forever" }, { timeout_ns = Child.FOREVER, process_group = false }))
local ended, kill_why = sys.kill(held.pid, sys.SIGKILL)
say("child", ended, kill_why)
local waited, _ = held:wait()
if waited ~= nil then say("reaped", waited.signal) else say("reaped", nil) end
local mine, mine_why = sys.kill(sys.getpid(), 0)
say("pid", mine, mine_why)
local outside, outside_why = sys.kill(%d, sys.SIGKILL)
say("sibling", outside, outside_why)
local parent, parent_why = sys.kill(%d, 0)
say("parent", parent, parent_why)
]], probe, probe, sibling.pid, sys.getpid())))
  local alive, _ = sys.kill(sibling.pid, 0)
  local _, _ = sibling:stop(sys.SIGKILL)
  assert(sibling:wait())
  local refused = "^false.*Operation not permitted"
  assert(assert(said.lines["pid"]):find("^true"), said.raw)
  -- Never a process outside it, whichever ABI: the kernel's, or the filter's.
  assert(alive, "the sibling outside the sandbox was signalled: " .. said.raw)
  assert(assert(said.lines["sibling"]):find(refused), said.raw)
  assert(assert(said.lines["parent"]):find(refused), said.raw)
  if abi ~= nil and abi >= 6 then
    assert(said.lines["self"] == tostring(sys.SIGTERM) .. " nil ", said.raw)
    assert(assert(said.lines["child"]):find("^true"), said.raw)
    assert(said.lines["reaped"] == tostring(sys.SIGKILL), said.raw)
  else
    assert(assert(said.lines["self"]):find("not permitted", 1, true), said.raw)
    assert(assert(said.lines["child"]):find(refused), said.raw)
  end
end

local function test_limits_lower_what_the_process_may_spend()
  local said = Restrict.in_child(restricted("{ limits = { open_files = 24, cpu_seconds = 100 } }", [[
say("nofile", limit(sys.RLIMIT_NOFILE))
say("cpu", limit(sys.RLIMIT_CPU))
say("core", limit(sys.RLIMIT_CORE))
local held = 0
while sys.dup(0) ~= nil do held = held + 1 end
say("dups", held <= 24)
]]))
  assert(said.lines["nofile"] == "24 24" and said.lines["cpu"] == "100 100", said.raw)
  -- No core dump unless the policy says so.
  assert(said.lines["core"] == "0 0", said.raw)
  assert(said.lines["dups"] == "true", said.raw)
end

local function test_a_limit_is_never_raised()
  -- The child starts at a lower limit than the default 1024, which stays.
  local said = Restrict.in_child([[
assert(sys.setrlimit(sys.RLIMIT_NOFILE, 64, 64))
]] .. restricted("{}", [[
say("nofile", limit(sys.RLIMIT_NOFILE))
]]))
  assert(said.lines["nofile"] == "64 64", said.raw)
end

local function test_restricting_again_narrows(tmp: string)
  assert(Fs.mkdirs(tmp .. "/a"))
  assert(Fs.mkdirs(tmp .. "/b"))
  assert(Fs.mkdirs(tmp .. "/c"))
  assert(Fs.write(tmp .. "/a/f", "a"))
  assert(Fs.write(tmp .. "/b/f", "b"))
  assert(Fs.write(tmp .. "/c/f", "c"))
  local first = string.format("{ grants = { { path = %q, letters = \"r\" }, { path = %q, letters = \"r\" } }, " ..
      "limits = { cpu_seconds = 100 } }", tmp .. "/a", tmp .. "/b")
  local said = Restrict.in_child(restricted(first, string.format([[
say("a", reads(%q))
say("b", reads(%q))
say("c", reads(%q))
local second, second_why = Sandbox.restrict({ grants = { { path = %q, letters = "r" }, { path = %q, letters = "r" } },
  limits = { cpu_seconds = 100 } })
say("second", second, if second_why == nil then "" else tostring(second_why) end)
say("a2", reads(%q))
say("b2", reads(%q))
say("c2", reads(%q))
]], tmp .. "/a/f", tmp .. "/b/f", tmp .. "/c/f", tmp .. "/a", tmp .. "/c", tmp .. "/a/f", tmp .. "/b/f",
    tmp .. "/c/f")))
  assert(said.lines["a"] == "a" and said.lines["b"] == "b" and said.lines["c"] == "denied: " .. DENIED, said.raw)
  assert(said.lines["second"] == "true ", said.raw)
  -- A path the second names and the first did not stays refused: the
  -- process is held to what both grant, and what the second drops goes.
  assert(said.lines["a2"] == "a", said.raw)
  assert(said.lines["b2"] == "denied: " .. DENIED, said.raw)
  assert(said.lines["c2"] == "denied: " .. DENIED, said.raw)
end

--- A cap holds a grant of its path, or of one beneath it, the two
--- spelled one relative to the working directory and one absolute. As
--- written, a relative cap never met an absolute grant (security
--- estimate D112), and the grant's `w` reached Landlock.
local function test_a_cap_holds_a_grant_spelled_otherwise(tmp: string)
  local real = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(tmp .. "/data/sub"))
  local cases: {{string}} = {
    { "relative_cap", string.format("{ grants = { { path = %q, letters = \"rw\" }, { at_most = \"data\", letters = \"r\" } } }",
      real .. "/data") },
    { "relative_grant", string.format("{ grants = { { path = \"data\", letters = \"rw\" }, { at_most = %q, letters = \"r\" } } }",
      real .. "/data") },
    { "grant_beneath", string.format("{ grants = { { path = %q, letters = \"rw\" }, { at_most = \"./data\", letters = \"r\" } } }",
      real .. "/data/sub") },
  }
  for _, case in ipairs(cases) do
    local name, policy = assert(case[1]), assert(case[2])
    local file = real .. "/data/sub/" .. name
    assert(Fs.write(file, "kept"))
    local said = Restrict.in_child(string.format("assert(sys.chdir(%q))\n", real) .. restricted(policy,
      string.format([[
say("overwrite", writes(%q))
say("read", reads(%q))
]], file, file)))
    assert(said.lines["restrict"] == "true ", name .. ": " .. said.raw)
    assert(said.lines["overwrite"] == "denied: " .. DENIED, name .. ": " .. said.raw)
    assert(said.lines["read"] == "kept", name .. ": " .. said.raw)
    assert(Fs.read(file) == "kept", name)
  end
end

--- A relative grant is walked from / through the working directory's
--- real path, so a grant above that directory is met on the way: beneath
--- one that gives `c`, a link the relative grant is reached through is
--- refused, as it is for the grant spelled absolute. As written, the walk
--- began at the working directory and met no grant above it, so the
--- link was followed out of the writable grant. [`Sandbox.restrict`]
--- names every path absolute first, so the case asks the kernel's
--- restriction itself, which a relative grant reaches.
local function test_a_relative_grant_meets_a_writable_grant_above_the_working_directory(tmp: string)
  local real = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(tmp .. "/w/sub"))
  assert(Fs.mkdirs(tmp .. "/secret"))
  assert(Fs.write(tmp .. "/secret/key", "TOPSECRET"))
  assert(sys.symlink(real .. "/secret", tmp .. "/w/sub/tools"))
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local result = assert(Child.run({ probe, "restrict-relative", real .. "/w/sub", real .. "/w", "tools",
    real .. "/secret/key" }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" }))
  local said = assert(result.stdout)
  if said:find("Landlock is not available", 1, true) ~= nil then Test.skip(said, "landlock") end
  assert(said:find("^restrict=false") ~= nil and said:find("reached through link " .. real .. "/w/sub/tools", 1,
    true) ~= nil, said)
  assert(said:find("TOPSECRET", 1, true) == nil, said)
end

--- A writable grant's directory is met wherever a walk reaches it
--- (core/sandbox_rules.c's `cosmic_grant_open`), even where a program
--- writing above it swaps it for a link to another directory while the
--- restriction is made, after its file was read: the walk meets the
--- link by the grant's name, and the grant's own walk ends at the file
--- read or fails, so a nested grant's rule never lands beneath the
--- link's target while the writer's stays on its own directory. The
--- writer is spelled relative, unclean, absolute and through a link
--- above it; the child reads a file of the link's target beneath the
--- nested grant's name and one beside it. A writer the policy names by
--- a link, whose target may climb, holds a nested grant beneath it.
local function test_a_writer_swapped_for_a_link_is_never_followed(tmp: string)
  local real = assert(sys.realpath(tmp))
  local granted, secret = real .. "/w", real .. "/secret"
  assert(Fs.mkdirs(granted .. "/d/sub"))
  assert(Fs.mkdirs(secret .. "/d/sub"))
  assert(Fs.write(granted .. "/d/sub/inside", "granted\n"))
  assert(Fs.write(secret .. "/d/sub/inside", "secret\n"))
  assert(Fs.write(secret .. "/beside", "secret\n"))
  local inside, beside = secret .. "/d/sub/inside", secret .. "/beside"
  assert(sys.symlink(real, real .. "/via"))
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local function restrict(writer: string): string
    local result = assert(Child.run({ probe, "restrict-reads", real, writer, granted .. "/d/sub", inside, beside },
      { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" }))
    return result.stdout or ""
  end
  local first = restrict("w")
  if first:find("Landlock is not available", 1, true) ~= nil then Test.skip(first, "landlock") end
  assert(first:find("^restrict=true") ~= nil and first:find(inside .. "=refused", 1, true) ~= nil, first)
  assert(sys.symlink("w", real .. "/near"))
  assert(sys.symlink("../" .. Fs.basename(real) .. "/w", real .. "/up"))
  assert(sys.symlink("via/up", real .. "/chain"))
  for _, link in ipairs({ "near", "up", "chain" }) do
    local result = assert(Child.run({ probe, "restrict-reads", real, link, real .. "/" .. link .. "/d/sub",
      granted .. "/d/sub/inside" }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" }))
    local said = result.stdout or ""
    assert(said:find("^restrict=true") ~= nil and said:find("/inside=read", 1, true) ~= nil, link .. ": " .. said)
  end
  local stop = real .. "/stop"
  local swapping = assert(Child.start({ probe, "swap", granted, real .. "/aside", secret, stop },
    { timeout_ns = Child.FOREVER, process_group = false }))
  local met, ran, leaked = 0, 0, ""
  local deadline = Clock.monotonic_ns() + 20 * 1000000000
  -- Until the swap has met many restrictions, few of which show a link
  -- followed (300 found it in each of 29 runs), and some held besides;
  -- the swapping program is stopped whatever a restriction does.
  local looped, trouble_looping = pcall(function()
    local spellings <const> = { "w", "w/", "./w", real .. "/w", real .. "//w", real .. "/via/w" }
    local turn = 0
    while leaked == "" and (met < 300 or ran < 50) and Clock.monotonic_ns() < deadline do
      turn = turn + 1
      local said = restrict(spellings[turn % #spellings + 1]!)
      if said:find(inside .. "=read", 1, true) ~= nil and said:find(beside .. "=refused", 1, true) ~= nil then
        leaked = said
      elseif said:find("^restrict=true") ~= nil then
        ran = ran + 1
      else
        met = met + 1
      end
    end
  end)
  local _, _ = sys.close(assert(sys.open(stop, sys.O_WRONLY | sys.O_CREAT, 0x180)))
  local ended = assert(swapping:wait())
  assert(looped, tostring(trouble_looping))
  assert(leaked == "", "a nested rule landed beneath a link swapped in: " .. leaked)
  assert(ended.code == 0, "the swapping program failed")
  assert(met > 0 and ran > 0, "the swap met " .. tostring(met) .. " restrictions and " .. tostring(ran) .. " held")
end

--- [`Sandbox.held`] names a restriction's caps beside its paths, so a
--- program that asks what it is held to (the agent worker tells a write
--- refused under a cap as held) sees the cap, a relative one made
--- absolute against the directory the call was made in.
local function test_held_names_a_restrictions_caps(tmp: string)
  local real = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(tmp .. "/data/.git"))
  local said = Restrict.in_child(string.format("assert(sys.chdir(%q))\n", real) .. restricted(
    string.format("{ grants = { { path = %q, letters = \"rw\" }, { at_most = \"data\", letters = \"r\" } } }",
      real .. "/data/.git"), string.format([[
assert(sys.chdir(%q))
local held = assert(Sandbox.held())
for _, cap in ipairs(Sandbox.caps(held)) do say("cap", cap.at_most, cap.letters) end
]], real .. "/data")))
  assert(said.lines["restrict"] == "true ", said.raw)
  assert(said.lines["cap"] == real .. "/data r", said.raw)
end

--- A limit a later restriction lowers asks for setrlimit, which the first
--- filter allows where the process cannot raise a hard limit.
local function test_a_later_limit_is_lowered_under_the_filter()
  local said = Restrict.in_child(restricted("{}", [[
local second, second_why = Sandbox.restrict({ limits = { cpu_seconds = 5 } })
say("second", second, if second_why == nil then "" else tostring(second_why) end)
say("cpu", limit(sys.RLIMIT_CPU))
]]))
  assert(said.lines["second"] == "true " and said.lines["cpu"] == "5 5", said.raw)
end

--- Every restriction lowers a limit, however many are stacked: a later one
--- reads no capability once an earlier filter refuses it, and takes the
--- earlier filter's allowing setrlimit as proof it holds none.
local function test_stacked_restrictions_each_lower_a_limit()
  local said = Restrict.in_child(restricted("{ limits = { cpu_seconds = 100 } }", [[
local seconds = { 50, 25, 10 }
for i, n in ipairs(seconds) do
  local next_ok, next_why = Sandbox.restrict({ limits = { cpu_seconds = n } })
  say("r" .. tostring(i), next_ok, if next_why == nil then "" else tostring(next_why) end)
  say("cpu" .. tostring(i), limit(sys.RLIMIT_CPU))
end
]]))
  for i, n in ipairs({ 50, 25, 10 }) do
    assert(said.lines["r" .. tostring(i)] == "true " and said.lines["cpu" .. tostring(i)] == tostring(n) .. " " .. tostring(n), said.raw)
  end
end

--- The filter a restriction makes lets the process lower its own limits where
--- it cannot raise a hard limit (its capabilities lack CAP_SYS_RESOURCE, which
--- the kernel asks for it), and the kernel keeps the rest: a hard limit is not
--- raised again. Where the process holds the capability its limits are its
--- own to raise, and the filter refuses them.
local function test_the_filter_lets_a_process_lower_its_own_limits_unless_it_can_raise_one()
  local said = Restrict.in_child([[
local fd = assert(sys.open("/proc/self/status", sys.O_RDONLY))
local status = assert(sys.read(fd, 8192))
local _, _ = sys.close(fd)
local prm = assert(math.tointeger(tonumber(assert(status:match("CapPrm:%s*(%x+)")), 16)))
say("capable", (prm >> 24) & 1 == 1)
]] .. restricted("{}", [[
local lowered, lowered_why = sys.setrlimit(sys.RLIMIT_CPU, 5, 5)
say("lowered", lowered, lowered_why)
say("cpu", limit(sys.RLIMIT_CPU))
local raised, raised_why = sys.setrlimit(sys.RLIMIT_CPU, 50, 50)
say("raised", raised, raised_why)
]]))
  if said.lines["capable"] == "true" then
    assert(assert(said.lines["lowered"]):find("^false Operation not permitted"), said.raw)
    return
  end
  assert(said.lines["lowered"] == "true nil", said.raw)
  assert(said.lines["cpu"] == "5 5", said.raw)
  assert(assert(said.lines["raised"]):find("^false Operation not permitted"), said.raw)
end

--- The slot of one of the three /proc handles a restriction keeps (the
--- threads, the descriptors, the children) is closed and a file the
--- program may write put in it: the next restriction must not trust the
--- number, whichever it is.
local function replaced_handle(tmp: string, which: integer)
  assert(Fs.mkdirs(tmp .. "/rw"))
  assert(Fs.write(tmp .. "/rw/f", "x"))
  local said = Restrict.in_child(string.format([[
local before: mut {integer:boolean} = {}
for n = 3, 80 do
  if sys.fd_flags(n) ~= nil then before[n] = true end
end
do local ok, trouble = Sandbox.restrict({ grants = { { path = %q, letters = "rw" } } }); say("first", ok, if trouble == nil then "" else tostring(trouble) end) end
local new: mut {integer} = {}
for n = 3, 80 do
  if sys.fd_flags(n) ~= nil and before[n] == nil then new[#new + 1] = n end
end
local slot = assert(new[%d])
say("slots", #new)
assert(sys.close(slot))
local fd = assert(sys.open(%q, sys.O_RDWR))
say("reused", fd == slot)
do local ok, trouble = Sandbox.restrict({}); say("second", ok, if trouble == nil then "" else tostring(trouble) end) end
say("write", writes(%q))
]], tmp .. "/rw", which, tmp .. "/rw/f", tmp .. "/rw/f"))
  assert(said.lines["first"] == "true " and said.lines["slots"] == "3" and said.lines["reused"] == "true", said.raw)
  -- Refused, naming the descriptor or failing closed; never accepted.
  assert(assert(said.lines["second"]):find("^nil sandbox: restrict: "), said.raw)
end

local function test_a_replaced_threads_handle_is_not_trusted(tmp: string)
  replaced_handle(tmp, 1)
end

local function test_a_replaced_descriptors_handle_is_not_trusted(tmp: string)
  replaced_handle(tmp, 2)
end

local function test_a_replaced_children_handle_is_not_trusted(tmp: string)
  replaced_handle(tmp, 3)
end

local function test_a_named_descriptor_is_kept_and_the_path_it_was_opened_by_is_not(tmp: string)
  assert(Fs.write(tmp .. "/f", "held"))
  local said = Restrict.in_child(string.format([[
local fd = assert(sys.open(%q, sys.O_RDONLY))
local named, trouble = Sandbox.restrict({}, { fds = { fd } })
say("named", named, if trouble == nil then "" else tostring(trouble) end)
-- Reached whatever the grants say; the path is not.
say("through", assert(sys.read(fd, 10)))
say("after", reads(%q))
]], tmp .. "/f", tmp .. "/f"))
  assert(said.lines["named"] == "true ", said.raw)
  assert(said.lines["through"] == "held", said.raw)
  assert(said.lines["after"] == "denied: " .. DENIED, said.raw)
end

local function test_a_child_reaped_does_not_refuse(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.sandbox_restrict_fake"))
  local said = Restrict.in_child(string.format([[
local running = assert(Child.start({ %q, "sleep-forever" }, { timeout_ns = Child.FOREVER, process_group = false }))
assert(running:close())
local after, trouble = Sandbox.restrict({})
say("reaped", after, if trouble == nil then "" else tostring(trouble) end)
]], probe))
  assert(said.lines["reaped"] == "true ", said.raw)
end

local function test_a_policy_is_merged_first_so_profiles_resolve()
  local said = Restrict.in_child(restricted("{ grants = { { profile = \"system\" } } }", ""))
  assert(said.lines["restrict"] == "true ", said.raw)
end

--- A process that shares the network namespace its start named is refused a loopback grant: it would leave sockets
--- to a hold that does not isolate them.
local function test_a_loopback_grant_is_refused_in_the_starts_own_network_namespace()
  local own = assert(sys.readlink("/proc/self/ns/net"))
  local said = Restrict.in_child(restricted([[{ grants = { { loopback = "127.0.0.1" } } }]], ""),
    { env = { COSMIC_SANDBOX_OUTSIDE_NET = own .. " 127.0.0.1" } })
  assert(assert(said.lines["restrict"]):find("^nil") and said.raw:find("it shares the network namespace of the " ..
      "start that held it", 1, true) ~= nil, said.raw)
end

--- With no start to name the namespace it is not in, a loopback grant is refused.
local function test_a_loopback_grant_is_refused_where_no_start_named_a_namespace()
  local said = Restrict.in_child(restricted([[{ grants = { { loopback = "127.0.0.1" } } }]], ""),
    { env = { COSMIC_SANDBOX_OUTSIDE_NET = "" } })
  assert(assert(said.lines["restrict"]):find("^nil") and said.raw:find("no start recorded the outside network namespace", 1,
    true) ~= nil, said.raw)
end
