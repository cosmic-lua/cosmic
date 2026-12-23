--- The table of what a test may require of its host (internal.build.host_requires):
--- how a name is read and refused, what class each has, and what a probe
--- of this host finds.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local host_names = require("internal.build.host_names")
local host_requires = require("internal.build.host_requires")
local support = require("internal.build.test_support_fixture")

--- A run's probes with a stand-in for the runner's sandbox probe.
local function host_with(answer: host_requires.Sandbox, path?: string, system?: {string},
                         host_only?: function(): boolean): host_requires.Host
  local given = system
  if given == nil and path ~= nil then given = { path, (assert(Fs.absolute(path))) } end
  return host_requires.new({ sandbox = function(): host_requires.Sandbox return answer end,
    path = path, system = given, host_only = host_only })
end

--- The one result for `name` of `host`.
local function ask(host: host_requires.Host, name: string): host_requires.Answer
  local answers = host_requires.answer(host, { name })
  assert(#answers == 1)
  return answers[1]
end

local function test_unix_socket_creation_is_a_keyed_host_capability_on_every_platform()
  local calls = 0
  local host = host_requires.new({ linux = false, unix_socket = function(): boolean, string
    calls = calls + 1
    return true, ""
  end })
  local answer = ask(host, "unix_socket")
  assert(answer.kind == "present" and answer.class == "host" and answer.key == "stream")
  assert(ask(host, "unix_socket").key == answer.key and calls == 1)
  local refused = ask(host_requires.new({ unix_socket = function(): boolean, string
    return false, "Operation not permitted"
  end }), "unix_socket")
  assert(refused.kind == "skipped" and refused.key == "")
  assert(refused.why == "Unix stream socket creation is refused: Operation not permitted")
end

local function test_a_broken_unix_socket_probe_cannot_become_a_skip()
  local host = host_requires.new({ unix_socket = function(): boolean, string
    error("probe failed")
  end })
  Test.raises(function() ask(host, "unix_socket") end, "probe failed")
end

local function test_loopback_is_a_keyed_host_capability_on_every_platform()
  local calls: mut {integer} = { 0 }
  local host = host_requires.new({ linux = false, loopback = function(): boolean, string
    calls[1] = (calls[1] or 0) + 1
    return true, ""
  end })
  local answer = ask(host, "loopback")
  assert(answer.kind == "present" and answer.class == "host" and answer.key == "tcp+udp")
  assert(ask(host, "loopback").key == answer.key and calls[1] == 1)
  local refused = ask(host_requires.new({ loopback = function(): boolean, string
    return false, "TCP 127.0.0.1: Operation not permitted"
  end }), "loopback")
  assert(refused.kind == "skipped" and refused.key == "")
  assert(refused.why == "loopback is refused: TCP 127.0.0.1: Operation not permitted")
end

local function test_a_broken_loopback_probe_cannot_become_a_skip()
  local host = host_requires.new({ loopback = function(): boolean, string
    error("probe failed")
  end })
  Test.raises(function() ask(host, "loopback") end, "probe failed")
end

--- Where workers run sandboxed each has a loopback of its own, so
--- `loopback` is present (`worker`) without the direct probe of this
--- process saying present -- or being asked at all; false and nil
--- keep the direct probe's result.
local function test_loopback_answers_from_sandboxed_workers_without_the_direct_probe()
  local calls: mut {integer} = { 0 }
  local refused_probe = function(): boolean, string
    calls[1] = (calls[1] or 0) + 1
    return false, "TCP 127.0.0.1: Operation not permitted"
  end
  local worker = ask(host_requires.new({ sandboxed_workers = true, loopback = refused_probe }), "loopback")
  assert(worker.kind == "present" and worker.key == "worker" and worker.why == "", worker.why)
  assert(calls[1] == 0, "the direct probe was asked though workers are sandboxed")
  local broken = ask(host_requires.new({ sandboxed_workers = true, loopback = function(): boolean, string
    error("probe failed")
  end }), "loopback")
  assert(broken.kind == "present" and broken.key == "worker")
  local direct = ask(host_requires.new({ sandboxed_workers = false, loopback = refused_probe }), "loopback")
  assert(direct.kind == "skipped" and direct.key == "" and
      direct.why == "loopback is refused: TCP 127.0.0.1: Operation not permitted", direct.why)
  assert(calls[1] == 1)
  Test.raises(function()
    ask(host_requires.new({ sandboxed_workers = false, loopback = function(): boolean, string
      error("probe failed")
    end }), "loopback")
  end, "probe failed")
end

--- The real probe of this host gives present or skipped, never n/a:
--- loopback is every platform's to have or lack.
local function test_the_hosts_loopback_answers_present_or_skipped()
  local answer = ask(host_requires.new(), "loopback")
  assert(answer.kind == "present" or answer.kind == "skipped", answer.kind)
  if answer.kind == "present" then
    assert(answer.key == "tcp+udp" and answer.why == "")
  else
    assert(answer.key == "" and answer.why:find("loopback is refused: ", 1, true) == 1, answer.why)
  end
end

--- Every name of the table, and each form that takes an argument, is read.
local function test_a_platform_requirement_with_no_platform_has_raises_and_a_host_one_needs_none()
  local host = host_requires.new({})
  local entries: {string: host_requires.Entry} = {
    sandbox = { probe = function(_: string, _host: host_requires.Host): host_requires.Found
      return { present = true, text = "stood in" }
    end },
  }
  local ok, why = pcall(host_requires.answer, host, { "sandbox" }, entries)
  assert(not ok and tostring(why):find("sandbox is a platform requirement with no platform_has", 1, true) ~= nil,
    tostring(why))
  -- a `host` requirement (a path) has no platform to ask
  local plain: {string: host_requires.Entry} = {
    root = { probe = function(_: string, _host: host_requires.Host): host_requires.Found
      return { present = true, text = "stood in" }
    end },
  }
  assert(assert(host_requires.answer(host, { "root" }, plain)[1]).kind == "present")
end

local function test_every_name_parses()
  for _, name in ipairs(host_names.names) do
    local text = name
    if name == "path" then text = "path:/etc/hostname" end
    if name == "program" then text = "program:sh" end
    if name == "os" then text = "os:linux" end
    if name == "env" then text = "env:COSMIC_FIXTURE_ROOT" end
    if name == "cpu" then text = "cpu:avx2" end
    local spec, why = host_names.parse(text)
    assert(spec ~= nil, why)
    assert(spec.base == name)
  end
  local spec = assert(host_names.parse("landlock:3"))
  assert(spec.base == "landlock" and spec.argument == "3")
  assert(assert(host_names.parse("landlock")).argument == "")
  assert(assert(host_names.parse("path:/a:b")).argument == "/a:b", "a colon in a path stays in it")
  assert(assert(host_names.parse("cpu:avx_vnni+xcr0_ymm")).argument == "avx_vnni+xcr0_ymm")
end

--- Each way a name is wrong is refused with a message naming its rule.
local function test_a_bad_name_is_refused_naming_the_rule()
  local record Refusal
    name: string
    says: string
  end
  local cases: {Refusal} = {
    { name = "sandbxo", says = "unknown requirement" },
    { name = "os", says = "needs an argument" },
    { name = "os:Linux", says = "takes one of darwin, linux" },
    { name = "os:windows", says = "takes one of darwin, linux" },
    { name = "", says = "unknown requirement" },
    { name = "Sandbox", says = "unknown requirement" },
    { name = "landlock:", says = "positive integer" },
    { name = "landlock:0", says = "positive integer" },
    { name = "landlock:03", says = "positive integer" },
    { name = "landlock:x", says = "positive integer" },
    { name = "landlock:-1", says = "positive integer" },
    { name = "landlock:1.5", says = "positive integer" },
    { name = "landlock:12345", says = "positive integer" },
    { name = "path:etc/hostname", says = "absolute path" },
    { name = "path:", says = "absolute path" },
    { name = "path", says = "needs an argument" },
    { name = "program", says = "needs an argument" },
    { name = "program:", says = "no \"/\"" },
    { name = "program:/bin/sh", says = "no \"/\"" },
    { name = "program:a/b", says = "no \"/\"" },
    { name = "env", says = "needs an argument" },
    { name = "env:", says = "a variable's name" },
    { name = "env:1A", says = "a variable's name" },
    { name = "env:A-B", says = "a variable's name" },
    { name = "sandbox:1", says = "takes no argument" },
    { name = "proc:", says = "takes no argument" },
    { name = "root:yes", says = "takes no argument" },
    { name = "seccomp:2", says = "takes no argument" },
    { name = "cpu", says = "needs an argument" },
    { name = "cpu:", says = "joined by" },
    { name = "cpu:AVX2", says = "joined by" },
    { name = "cpu:avx2+", says = "joined by" },
    { name = "cpu:+avx2", says = "joined by" },
    { name = "cpu:avx2++aes", says = "joined by" },
    { name = "cpu:avx-2", says = "joined by" },
  }
  for _, case in ipairs(cases) do
    local spec, why = host_names.parse(case.name)
    assert(spec == nil, string.format("%q was read", case.name))
    assert(why:find(case.says, 1, true), string.format("%q: %s", case.name, why))
    local answer = ask(host_requires.new(), case.name)
    assert(answer.kind == "refused" and answer.key == "" and answer.why == why)
    assert(host_names.class(case.name) == nil)
  end
end

--- A refused name is refused whatever the host and the platform, and
--- its outcome stands beside the others rather than ending the list.
local function test_a_refused_name_answers_beside_the_others()
  local answers = host_requires.answer(host_requires.new(), { "bogus", "root", "path:rel" })
  assert(#answers == 3)
  assert(answers[1].kind == "refused" and answers[1].name == "bogus")
  assert(answers[2].name == "root" and answers[2].kind ~= "refused")
  assert(answers[3].kind == "refused")
end

--- The class of each name: what only some platforms have, and what any
--- host may lack.
local function test_classes()
  for _, name in ipairs({ "sandbox", "landlock", "landlock:2", "userns", "nest", "own_proc", "proc",
      "portable", "relaunch", "checked", "seccomp", "env:HOME" }) do
    assert(host_names.class(name) == "platform", name)
  end
  for _, name in ipairs({ "root", "path:/etc", "program:sh", "all_cores", "pinned_zig", "loopback", "unix_socket",
      "cpu:avx2", "processors" }) do
    assert(host_names.class(name) == "host", name)
  end
end

--- Off Linux every Linux requirement is n/a with no probe asked; on it,
--- none is: what the host refuses is skipped, never n/a.
local function test_a_platform_absence_is_n_a_and_a_host_absence_skipped()
  local asked = 0
  local host = host_requires.new({ sandbox = function(): host_requires.Sandbox
    asked = asked + 1
    return { ok = false, why = "refused here", broken = false }
  end })
  local sandbox = ask(host, "sandbox")
  if assert(sys.uname()).sysname == "Linux" then
    assert(sandbox.kind == "skipped" and sandbox.why == "refused here" and asked == 1)
    assert(ask(host, "landlock:9999").kind == "skipped", "an ABI no kernel has is skipped, not n/a")
    assert(ask(host, "proc").kind ~= "na")
  else
    assert(sandbox.kind == "na" and asked == 0, "no probe is asked where the platform has none")
    for _, name in ipairs({ "landlock", "userns", "nest", "own_proc", "proc" }) do
      assert(ask(host, name).kind == "na", name)
    end
  end
  assert(ask(host, "path:/no/such/path/cosmic").kind == "skipped", "a host's absence is skipped")
  assert(ask(host, "program:cosmic-no-such-program").kind == "skipped")
end

--- A requirement present carries the text its key holds and no reason; one
--- absent carries a reason and no key.
local function test_present_has_a_key_and_absent_a_reason()
  local host = host_with({ ok = true, why = "", broken = false })
  for _, name in ipairs({ "sandbox", "landlock", "userns", "nest", "own_proc", "proc", "portable", "relaunch", "checked",
      "all_cores", "root",
      "path:/proc/self" }) do
    local answer = ask(host, name)
    if answer.kind == "present" then
      assert(answer.key ~= "" and answer.why == "", name)
    else
      assert(answer.key == "" and answer.why ~= "", name .. ": " .. answer.kind)
    end
  end
end

--- The sandbox probe settles `sandbox` on Linux: an ok is present, a
--- refusal skipped, and a defect or a missing probe raises, never passes.
local function test_sandbox_follows_the_runners_probe()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  assert(ask(host_with({ ok = true, why = "", broken = false }), "sandbox").kind == "present")
  local refused = ask(host_with({ ok = false, why = "no userns", broken = false }), "sandbox")
  assert(refused.kind == "skipped" and refused.why == "no userns")
  Test.raises(function()
    ask(host_with({ ok = false, why = "defect", broken = true }), "sandbox")
  end, "defect")
  local no_ok, no_probe = pcall(ask, host_requires.new(), "sandbox")
  assert(not no_ok and tostring(no_probe):find("sandbox probe", 1, true) ~= nil, tostring(no_probe))
end

--- A probe runs once a host, however many times the name is asked.
local function test_each_probe_runs_once_per_host()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  local asked = 0
  local host = host_requires.new({ sandbox = function(): host_requires.Sandbox
    asked = asked + 1
    return { ok = true, why = "", broken = false }
  end })
  local answers = host_requires.answer(host, { "sandbox", "sandbox", "proc" })
  local _ = ask(host, "sandbox")
  assert(asked == 1 and answers[1] == answers[2])
end

--- Landlock follows the kernel's ABI: `landlock:N` is present up to it,
--- and what a key holds is that number.
local function test_landlock_is_held_to_the_kernels_abi()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  local host = host_requires.new()
  local abi, _ = confine.landlock_abi()
  if abi == nil then
    assert(ask(host, "landlock").kind == "skipped")
    return
  end
  local at = ask(host, "landlock:" .. tostring(abi))
  assert(at.kind == "present" and at.key == "abi=" .. tostring(abi))
  assert(ask(host, "landlock").kind == "present")
  assert(ask(host, "landlock:" .. tostring((abi + 1))).kind == "skipped")
  assert(ask(host, "landlock:" .. tostring((abi + 1))).why:find("below", 1, true))
end

--- `root` follows the run's user where workers run unsandboxed, is absent where a sandbox makes each worker a user of
--- its own, and `proc` follows the mount.
local function test_root_and_proc_follow_the_host()
  local host = host_requires.new()
  assert((ask(host, "root").kind == "present") == (sys.getuid() == 0))
  local held = ask(host_requires.new({ sandboxed_workers = true }), "root")
  assert(held.kind == "skipped" and held.why:find(if sys.getuid() == 0 then "COSMIC_TEST_SANDBOX=0" else "not root" end, 1, true) ~= nil,
    held.why)
  if assert(sys.uname()).sysname == "Linux" then
    assert((ask(host, "proc").kind == "present") == (assert(Fs.status("/proc/self")).is_dir))
  end
end

--- `nest` needs what `userns` does, and where it is present so is that.
local function test_nest_implies_userns()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  local host = host_requires.new()
  if ask(host, "nest").kind == "present" then
    assert(ask(host, "userns").kind == "present")
  end
end

--- `path:` is present for a file, keyed by its contents, and for a
--- directory; absent for neither.
local function test_a_path_is_keyed_by_its_contents(tmp: string)
  local file = tmp .. "/needed"
  assert(Fs.write(file, "one"))
  local first = ask(host_requires.new(), "path:" .. file)
  assert(first.kind == "present" and first.key:match("^sha256:%x+$") ~= nil, first.key)
  assert(Fs.write(file, "two"))
  local second = ask(host_requires.new(), "path:" .. file)
  assert(second.kind == "present" and second.key ~= first.key, "a changed file keeps its key")
  assert(Fs.write(file, "one"))
  assert(ask(host_requires.new(), "path:" .. file).key == first.key)
  local dir = ask(host_requires.new(), "path:" .. tmp)
  assert(dir.kind == "present" and dir.key == "dir")
  local gone = ask(host_requires.new(), "path:" .. tmp .. "/gone")
  assert(gone.kind == "skipped" and gone.why:find("does not exist", 1, true) ~= nil)
end

--- `program:` is looked up on the search list and keyed by the digest of
--- the file it finds, so a different program of the name is a different key.
local function test_a_program_is_keyed_by_the_file_it_finds(tmp: string)
  local bin = tmp .. "/bin"
  assert(Fs.mkdirs(bin))
  local program = bin .. "/cosmic-tool"
  assert(Fs.write(program, "echo one\n", tonumber("755", 8)))
  local first = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:cosmic-tool")
  assert(first.kind == "present" and first.key:match("^sha256:%x+$") ~= nil, first.key)
  assert(ask(host_with({ ok = true, why = "", broken = false }, bin), "program:cosmic-tool").key == first.key)
  assert(Fs.write(program, "echo two\n", tonumber("755", 8)))
  local second = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:cosmic-tool")
  assert(second.kind == "present" and second.key ~= first.key)
  local missing = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:cosmic-other")
  assert(missing.kind == "skipped" and missing.key == "")
  assert(Fs.write(bin .. "/plain", "data", tonumber("644", 8)))
  local plain = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:plain")
  assert(plain.kind == "skipped", "a file that cannot run is no program")
end

--- A FIFO or a device is refused naming the rule, and the probe returns
--- rather than waiting on a read that never ends; a directory is "dir"; a
--- link into /proc is "present", not read.
local function test_a_path_is_keyed_by_what_it_is(tmp: string)
  local pipe = tmp .. "/pipe"
  assert(sys.mkfifo(pipe, tonumber("600", 8)))
  local fifo = ask(host_requires.new(), "path:" .. pipe)
  assert(fifo.kind == "skipped" and fifo.why:find("fifo", 1, true) ~= nil and fifo.why:find("no key can hold", 1, true) ~= nil,
    fifo.why)
  assert(assert(sys.symlink(pipe, tmp .. "/to-pipe")))
  assert(ask(host_requires.new(), "path:" .. tmp .. "/to-pipe").kind == "skipped", "a link is followed")
  if assert(Fs.status("/dev/zero")).exists then
    local zero = ask(host_requires.new(), "path:/dev/zero")
    assert(zero.kind == "skipped" and zero.why:find("char", 1, true) ~= nil, zero.why)
  end
  if assert(sys.uname()).sysname == "Linux" and assert(Fs.status("/proc/self/status")).exists then
    assert(assert(sys.symlink("/proc/self/status", tmp .. "/to-proc")))
    local linked = ask(host_requires.new(), "path:" .. tmp .. "/to-proc")
    assert(linked.kind == "present" and linked.key == "present", linked.key)
    assert(ask(host_requires.new(), "path:/proc/self/status").key == "present")
  end
  local dir = ask(host_requires.new(), "path:" .. tmp)
  assert(dir.kind == "present" and dir.key == "dir")
end

--- A script is keyed by its interpreter beside it, so a changed one moves
--- the key.
local function test_a_script_is_keyed_with_its_interpreter(tmp: string)
  local bin = tmp .. "/bin"
  assert(Fs.mkdirs(bin))
  local interpreter = bin .. "/interp"
  assert(Fs.write(interpreter, "#!/bin/sh\n", tonumber("755", 8)))
  assert(Fs.write(bin .. "/script", "#!" .. interpreter .. "\n", tonumber("755", 8)))
  local host = host_with({ ok = true, why = "", broken = false }, bin)
  local first = ask(host, "program:script")
  assert(first.kind == "present" and first.key:find(";interpreter=sha256:", 1, true) ~= nil, first.key)
  assert(Fs.write(interpreter, "#!/bin/sh\n# changed\n", tonumber("755", 8)))
  local second = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:script")
  assert(second.key ~= first.key)
  -- env's options and assignments are skipped to the program it runs, which
  -- is keyed, with env itself, beside the script.
  assert(Fs.write(bin .. "/env", "env\n", tonumber("755", 8)))
  assert(Fs.write(bin .. "/env-script", "#!" .. bin .. "/env -S -u HOME X=1 interp -v\n",
    tonumber("755", 8)))
  local through_env = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:env-script")
  assert(through_env.key:find(";interpreter=sha256:%x+;runs=sha256:%x+$"), through_env.key)
  assert(Fs.write(interpreter, "#!/bin/sh\n# changed again\n", tonumber("755", 8)))
  local changed = ask(host_with({ ok = true, why = "", broken = false }, bin), "program:env-script")
  assert(changed.key ~= through_env.key, "the program env runs is keyed")
end

--- Each result carries its class.
local function test_an_answer_carries_its_class()
  local answers = host_requires.answer(host_requires.new(), { "root", "proc", "bogus" })
  assert(support.nth(answers, 1).class == "host" and support.nth(answers, 2).class == "platform" and support.nth(answers, 3).class == "host")
end

--- A portable artifact is `runtime_context` "portable-v1", and where this
--- is not one `portable` is n/a; one that is present has an artifact to start
--- again.
local function test_portable_is_a_portable_artifact()
  local portable = Store.meta("runtime_context") == "portable-v1"
  local answer = ask(host_requires.new({ portable = portable }), "portable")
  assert(answer.kind == "present" or answer.kind == "na", answer.kind)
  assert((answer.kind == "present") == portable)
  if answer.kind == "present" then assert(answer.key == "artifact") end
  -- A native start is the context's say, whatever this run is.
  assert(ask(host_requires.new(), "portable").kind == "na")
  assert(ask(host_requires.new({ portable = false }), "portable").kind == "na")
end

--- `relaunch` follows [`Proc.relaunch`]: present where it starts this
--- program again, n/a where this is a native start ([`Proc.NO_ARTIFACT`]),
--- whatever the context says of `portable`, and a raise where the program
--- cannot be reopened, which is a defect, never an absence.
local function test_relaunch_follows_proc_relaunch()
  local found, trouble = Proc.relaunch()
  local answer = ask(host_requires.new({ portable = false }), "relaunch")
  if found == nil then
    assert(trouble.message == Proc.NO_ARTIFACT, tostring(trouble))
    assert(answer.kind == "na", answer.kind)
  else
    assert(answer.kind == "present" and answer.key == "relaunch", answer.kind .. ": " .. answer.why)
  end
  local function native(): (Proc.Relaunch) | (nil, Failure)
    return nil, Failure.system(sys.ENOSYS, nil, Proc.NO_ARTIFACT)
  end
  assert(ask(host_requires.new({ relaunch = native }), "relaunch").kind == "na")
  local function lost(): (Proc.Relaunch) | (nil, Failure)
    return nil, Failure.system(sys.ENOENT)
  end
  Test.raises(function() ask(host_requires.new({ relaunch = lost }), "relaunch") end, "cannot start again")
end

--- `seccomp` follows its probe on Linux, present or skipped with the
--- probe's reason, and is n/a elsewhere with no probe asked.
local function test_seccomp_follows_its_probe()
  local asked = 0
  local function given(ok: boolean): function(): boolean, string
    return function(): boolean, string
      asked = asked + 1
      return ok, if ok then "" else "Invalid argument" end
    end
  end
  local present = ask(host_requires.new({ seccomp = given(true) }), "seccomp")
  local absent = ask(host_requires.new({ seccomp = given(false) }), "seccomp")
  if assert(sys.uname()).sysname == "Linux" then
    assert(present.kind == "present" and present.key == "filter", present.kind)
    assert(absent.kind == "skipped" and absent.why == "no seccomp filter: Invalid argument", absent.why)
    assert(asked == 2)
  else
    assert(present.kind == "na" and absent.kind == "na" and asked == 0)
  end
  assert(ask(host_requires.new({ linux = false, seccomp = given(true) }), "seccomp").kind == "na")
end

--- The real seccomp probe answers, present or absent with a reason, and
--- never raises: it starts no program, so a worker needs no grant for it.
local function test_the_seccomp_probe_answers_without_raising()
  local ok, why = confine.seccomp_available()
  assert(ok == (why == ""), why)
end

--- `cpu:` is present where the processor has every feature it names,
--- keyed by them, and skipped naming each it lacks.
local function test_cpu_names_every_feature_it_needs()
  local function features(): {string} return { "avx2", "avx_vnni", "xcr0_ymm" } end
  local host = host_requires.new({ cpu_features = features })
  local both = ask(host, "cpu:avx_vnni+xcr0_ymm")
  assert(both.kind == "present" and both.key == "avx_vnni+xcr0_ymm", both.kind)
  local lacking = ask(host, "cpu:avx512_vnni+avx2+xcr0_zmm")
  assert(lacking.kind == "skipped" and lacking.why == "this processor lacks avx512_vnni, xcr0_zmm", lacking.why)
  -- This processor answers for itself: a feature it lists is present.
  local first = sys.cpu_features()[1]
  if first ~= nil then assert(ask(host_requires.new(), "cpu:" .. first).kind == "present") end
end

--- `processors` is present where the run has two processors or more, keyed by its name alone (a host of eight and
--- one of two key alike), and skipped saying the count where it has one.
local function test_processors_needs_more_than_one()
  local function count_of(n: integer): host_requires.Host
    return host_requires.new({ cpu_count = function(): integer return n end })
  end
  local many = ask(count_of(8), "processors")
  assert(many.kind == "present" and many.key == "processors", many.kind)
  assert(ask(count_of(2), "processors").key == "processors")
  local one = ask(count_of(1), "processors")
  assert(one.kind == "skipped" and one.why:find("1 processor", 1, true) ~= nil, one.why)
end

--- The settings `userns` reads, standing in for the host's.
local function settings(files: {string:string}): host_requires.Host
  return host_requires.new({ read = function(path: string): host_requires.Read
    local text = files[path]
    if text == nil then
      return { data = "", why = path .. ": No such file or directory", missing = true }
    end
    return { data = text, why = "", missing = false }
  end })
end

local limit_file <const> = "/proc/sys/user/max_user_namespaces"
local clone_file <const> = "/proc/sys/kernel/unprivileged_userns_clone"
local apparmor_file <const> = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
local status_file <const> = "/proc/self/status"
local with_admin <const> = "Name:\tx\nCapEff:\t000001ffffffffff\n"
local without_admin <const> = "Name:\tx\nCapEff:\t0000000000000000\n"

--- `userns` follows the limit, and the two switches for a process without
--- CAP_SYS_ADMIN, whatever its user; the key is the same wherever the limit.
local function test_userns_follows_the_settings()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  if not assert(Fs.status("/proc/self")).exists then Test.skip("this host has no /proc/self") end
  local function userns(files: {string:string}): host_requires.Answer
    return ask(settings(files), "userns")
  end
  local ok = userns({ [limit_file] = "64300\n", [status_file] = without_admin })
  assert(ok.kind == "present" and ok.key == "allowed", ok.why)
  assert(userns({ [limit_file] = "7\n", [status_file] = without_admin }).key == "allowed")
  local none = userns({ [limit_file] = "0\n", [status_file] = with_admin })
  assert(none.kind == "skipped" and none.why:find("is 0", 1, true) ~= nil)
  local clone = userns({ [limit_file] = "9", [clone_file] = "0\n", [status_file] = without_admin })
  assert(clone.kind == "skipped" and clone.why:find("unprivileged_userns_clone", 1, true) ~= nil)
  local apparmor = userns({ [limit_file] = "9", [apparmor_file] = "1\n", [status_file] = without_admin })
  assert(apparmor.kind == "skipped" and apparmor.why:find("apparmor", 1, true) ~= nil)
  -- A process holding CAP_SYS_ADMIN is bound by neither switch.
  assert(userns({ [limit_file] = "9", [clone_file] = "0", [apparmor_file] = "1",
    [status_file] = with_admin }).kind == "present")
  assert(userns({ [limit_file] = "9", [clone_file] = "1", [apparmor_file] = "0",
    [status_file] = without_admin }).kind == "present")
  local missing = userns({ [status_file] = without_admin })
  assert(missing.kind == "skipped" and missing.why:find("not built in", 1, true) ~= nil)
end

--- Where the settings allow a user namespace, `userns` follows the start
--- that makes one: refused, it is skipped with the start's reason; where the
--- settings refuse one, no start is made.
local function test_userns_follows_the_start_the_settings_allow()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  local started = 0
  local function stood_in(files: {string:string}, made: boolean, name?: string): host_requires.Answer
    return ask(host_requires.new({
      read = function(path: string): host_requires.Read
        local text = files[path]
        if text == nil then
          return { data = "", why = path .. ": No such file or directory", missing = true }
        end
        return { data = text, why = "", missing = false }
      end,
      userns_start = function(): boolean, string
        started = started + 1
        return made, if made then "" else "Operation not permitted" end
      end,
    }), name or "userns")
  end
  local allowed = { [limit_file] = "9", [status_file] = without_admin }
  assert(stood_in(allowed, true).kind == "present" and started == 1)
  local refused = stood_in(allowed, false)
  assert(refused.kind == "skipped" and refused.why == "a start that makes a user namespace is refused: Operation not permitted",
    refused.why)
  assert(stood_in({ [limit_file] = "0", [status_file] = without_admin }, true).kind == "skipped" and started == 2,
    "no start where the settings refuse one")
  -- `nest` stands on `userns`, the start among it.
  assert(stood_in(allowed, false, "nest").kind == "skipped" and started == 3)
end

--- On a host with /dev/null and a working directory, the real start
--- answers made, or refused with a reason: it runs no program.
local function test_the_user_namespace_probe_answers_without_raising()
  if not (assert(sys.uname()).sysname == "Linux") then
    Test.skip("only Linux makes user namespaces")
  end
  local made, why = confine.userns_available()
  assert(made == (why == ""), why)
end

--- A setting that is there and says no number, or a status with no `CapEff`,
--- raises, as neither is an absence.
local function test_a_setting_that_cannot_be_read_raises()
  if not (assert(sys.uname()).sysname == "Linux") then Test.skip("only Linux has this probe") end
  if not assert(Fs.status("/proc/self")).exists then Test.skip("this host has no /proc/self") end
  local garbled, why = pcall(ask, settings({ [limit_file] = "many\n", [status_file] = without_admin }), "userns")
  assert(not garbled and tostring(why):find("holds no number", 1, true) ~= nil, tostring(why))
  local no_caps, caps_why = pcall(ask, settings({ [limit_file] = "9", [status_file] = "Name:\tx\n" }), "userns")
  assert(not no_caps and tostring(caps_why):find("CapEff", 1, true) ~= nil, tostring(caps_why))
  -- A read that fails for any reason but the file's absence is a defect.
  local denied = host_requires.new({ read = function(path: string): host_requires.Read
    return { data = "", why = path .. ": Permission denied", missing = false }
  end })
  local unreadable, trouble = pcall(ask, denied, "userns")
  assert(not unreadable and tostring(trouble):find("cannot be read", 1, true) ~= nil, tostring(trouble))
end

--- `check` accepts the Linux-class names, a leg's promises having made them
--- safe, and refuses repeats and a `path:` or `program:` the worker could
--- not use; a /proc grant covers the files beneath it only.
local function test_check_refuses_what_the_worker_could_not_use()
  local inputs: host_names.Inputs = { host = { "/proc/self/status", "/etc/hosts" },
    system = true, env = { "PATH" } }
  assert(host_names.check({ "root", "program:jq", "path:/etc/hosts", "portable" }, inputs))
  for _, name in ipairs({ "sandbox", "landlock", "landlock:3", "userns", "nest", "own_proc", "proc" }) do
    assert(host_names.check({ name }, inputs), name)
  end
  local record Checked
    names: {string}
    says: string
  end
  local cases: {Checked} = {
    { names = { "root", "root" }, says = "written twice" },
    { names = { "nope" }, says = "unknown requirement" },
    { names = { "path:/etc/passwd" }, says = "needs a host grant of the path" },
  }
  for _, case in ipairs(cases) do
    local found, why = host_names.check(case.names, inputs)
    assert(not found and why:find(case.says, 1, true) ~= nil, tostring(why))
  end
  assert(host_names.check({ "path:/proc/self/status" }, { host = { "/proc" } }))
  assert(not host_names.check({ "path:/procfs/x" }, { host = { "/proc" } }))
  assert(not host_names.check({ "program:jq" }, { system = true }))
  assert(not host_names.check({ "program:jq" }, { env = { "PATH" } }))
  assert(host_names.check({ "program:jq" }, { system = true, env = { "PATH" } }))
  local unpassed, why = host_names.check({ "env:COSMIC_FIXTURE_ROOT" }, { env = { "PATH" } })
  assert(not unpassed and why:find('needs env = { "COSMIC_FIXTURE_ROOT" }', 1, true) ~= nil, why)
  assert(host_names.check({ "env:COSMIC_FIXTURE_ROOT" }, { env = { "COSMIC_FIXTURE_ROOT" } }))
  assert(host_names.check({ "env:http_proxy" }, { env = { "http_proxy" } }), "a lower-case name")
  local given, said = host_names.check({ "env:TMPDIR" }, { env = { "TMPDIR" } })
  assert(not given and said:find("the runner gives every worker itself", 1, true) ~= nil, said)
end

--- `env:` is present in a run whose environment holds the variable, empty
--- or not, and n/a in one without it, with no probe of the host.
local function test_an_env_requirement_follows_the_runs_environment()
  local values: {string:string} = { COSMIC_FIXTURE_ROOT = "/fixture", COSMIC_FIXTURE_EMPTY = "" }
  local host = host_requires.new({ getenv = function(name: string): string? return values[name] end })
  local set = ask(host, "env:COSMIC_FIXTURE_ROOT")
  assert(set.kind == "present" and set.key == "set" and set.class == "platform")
  assert(ask(host, "env:COSMIC_FIXTURE_EMPTY").kind == "present", "an empty value is still set")
  local missing = ask(host, "env:COSMIC_FIXTURE_TARGET")
  assert(missing.kind == "na" and missing.why == "this run's environment has no COSMIC_FIXTURE_TARGET", missing.why)
end

--- A run's promises are names the table accepts, written with commas; a
--- leg that promises Landlock of a version promises every version below it,
--- and no other name stands in for one.
local function test_promises_are_read_and_matched_by_name()
  local read = assert(host_names.read_promises("sandbox,landlock:3,nest")).names
  assert(#read == 3 and read[2] == "landlock:3")
  assert(#assert(host_names.read_promises("")).names == 0)
  local mixed = assert(host_names.read_promises("sandbox,nope,newer:arg"), "a name of an unknown base was refused")
  assert(#mixed.names == 1 and mixed.names[1] == "sandbox")
  assert(#mixed.unknown == 2 and mixed.unknown[1] == "nope" and mixed.unknown[2] == "newer:arg")
  for _, bad in ipairs({ "sandbox,sandbox", "nope,nope", "sandbox,", "path:rel", "landlock:0", " unix_socket ",
      "Sandbox", ":foo", "new-name" }) do
    local found, why = host_names.read_promises(bad)
    assert(found == nil and why ~= nil, bad) -- checked: compare_disjoint
  end
  assert(host_names.promised(read, "nest") and host_names.promised(read, "sandbox"))
  assert(host_names.promised(read, "landlock") and host_names.promised(read, "landlock:2") and
      host_names.promised(read, "landlock:3"))
  assert(not host_names.promised(read, "landlock:4"))
  assert(not host_names.promised(read, "proc") and not host_names.promised(read, "userns"))
  assert(not host_names.promised({ "landlock" }, "landlock:2"))
  assert(host_names.promised({ "path:/etc/hosts" }, "path:/etc/hosts"))
  assert(not host_names.promised({ "path:/etc/hosts" }, "path:/etc/passwd"))
end

--- A program found only outside the system's paths is one a worker with
--- the profile "system" cannot run: absent, though the runner finds it.
local function test_a_program_outside_the_systems_paths_is_absent(tmp: string)
  assert(Fs.mkdirs(tmp .. "/bin"))
  assert(Fs.write(tmp .. "/bin/elsewhere-tool", "x\n"))
  assert(Fs.chmod(tmp .. "/bin/elsewhere-tool", tonumber("755", 8) as integer)) -- checked: cast_refused
  local answer = ask(host_with({ ok = true, why = "", broken = false }, tmp .. "/bin", { "/nonexistent-system" }),
    "program:elsewhere-tool")
  assert(answer.kind == "skipped" and answer.why:find("outside the system's paths", 1, true) ~= nil, answer.why)
  if assert(Fs.status("/bin/sh")).exists then
    assert(ask(host_with({ ok = true, why = "", broken = false }, "/bin"), "program:sh").kind == "present")
  end
end

--- A platform that is not Linux has none of Linux's requirements: n/a
--- without a probe, whatever the host has, and a host requirement is
--- still asked.
local function test_a_platform_that_is_not_linux_is_not_applicable()
  local host = host_requires.new({ linux = false })
  local answers = host_requires.answer(host, { "proc", "nest", "landlock:2", "root" })
  for i = 1, 3 do
    assert(support.nth(answers, i).kind == "na" and support.nth(answers, i).class == "platform", support.nth(answers, i).name)
  end
  assert(support.nth(answers, 4).class == "host" and support.nth(answers, 4).kind ~= "na")
end

--- `os:<name>` is present on the operating system it names, keyed by its name, and not applicable on any other,
--- with no probe: it says a module's tests mean nothing there.
local function test_an_os_is_present_on_itself_and_not_applicable_elsewhere()
  local sysname = assert(sys.uname()).sysname
  local here = if sysname == "Linux" then "os:linux" else "os:darwin" end
  local there = if sysname == "Linux" then "os:darwin" else "os:linux" end
  local answers = host_requires.answer(host_requires.new(), { here, there })
  local own, other = support.nth(answers, 1), support.nth(answers, 2)
  assert(own.kind == "present" and own.class == "platform" and own.key == here:sub(4), own.kind .. own.why)
  assert(other.kind == "na" and other.class == "platform", other.kind)
  assert(ask(host_requires.new({ linux = false }), "os:linux").kind == "na")
  assert(ask(host_requires.new({ linux = true }), "os:linux").kind == "present")
end

--- `all_cores` is present unless the runner says the tool lacks a core, which
--- is skipped, never n/a and never silently present: a test of what needs
--- every core must not pass on a tool that has one.
local function test_all_cores_follows_the_cores_the_tool_carries()
  local sandbox: host_requires.Sandbox = { ok = true, why = "", broken = false }
  local every = ask(host_with(sandbox, nil, nil, function(): boolean return false end), "all_cores")
  assert(every.kind == "present" and every.key == "all", every.why)
  assert(ask(host_requires.new(), "all_cores").kind == "present")
  local only = ask(host_with(sandbox, nil, nil, function(): boolean return true end), "all_cores")
  assert(only.kind == "skipped", only.kind .. only.why)
  assert(only.why:find("-Dboot-cores=all", 1, true) ~= nil, only.why)
end

--- `pinned_zig` gives what the runner's probe of the zig gives: its key where a worker can start the zig, a skip
--- with the probe's reason where not, on every platform (never n/a: a check of the C runs everywhere), and a raise
--- where the runner hands no probe in, never a present that would fail every check.
local function test_pinned_zig_follows_the_runners_probe_of_the_zig()
  local asked = 0
  local installed = ask(host_requires.new({ linux = false, pinned_zig = function(): string?, string
    asked = asked + 1
    return "0.16.0-x86_64-linux-0123456789abcdef", ""
  end }), "pinned_zig")
  assert(installed.kind == "present" and installed.class == "host", installed.why)
  assert(installed.key == "0.16.0-x86_64-linux-0123456789abcdef" and asked == 1, installed.key)
  local missing = ask(host_requires.new({ pinned_zig = function(): string?, string
    return nil, "not installed; run bin/zig version"
  end }), "pinned_zig")
  assert(missing.kind == "skipped" and missing.key == "", missing.kind)
  assert(missing.why == "not installed; run bin/zig version", missing.why)
  Test.raises(function() ask(host_requires.new(), "pinned_zig") end, "needs the runner's probe of the zig")
end

--- `checked` is present on the checked core the runner says it is, and not
--- applicable on any other, as is a portable artifact on a native start.
local function test_checked_follows_the_cores_configuration()
  local on = ask(host_requires.new({ checked = true }), "checked")
  assert(on.kind == "present" and on.key == "checked", on.why)
  assert(ask(host_requires.new({ checked = false }), "checked").kind == "na")
  assert(ask(host_requires.new(), "checked").kind == "na")
end
