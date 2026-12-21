--- The fake for `spawn` (internal.build.confine's `enter` and `call`): what a
--- process a test confines in a root of its own is given, and what
--- starts where the kernel can confine none.

local Failure = require("cosmic.failure")
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local fixture = require("internal.build.must_confine_fixture")
local test_child = require("internal.build.test_child")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")
local support = require("internal.build.test_support_fixture")
local type raw_process = require("internal.cosmic.process")

--- What the fake is tested holding: /proc, where the fake program
--- a test starts finds itself; `nests`, since the processes it confines
--- have roots of their own; and `tool`, since a process confined is
--- given the program (the TODO above internal.build.test_hold's `restrict`).
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
}

--- A fake program built under `tmp` from internal/build/confine_fake.tl, which runs
--- the case its first argument names: a static executable that reads
--- only itself (and /proc, where it finds itself), so one confined
--- needs nothing of the system's own.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake")))
end

--- Whether a process `probe` confined to itself alone, started under
--- `own`'s fake, sees `hidden`, which it was not given: false where
--- the kernel confined it, true where it could not and it ran
--- unconfined.
local function sees(probe: string, own: string, hidden: string): boolean
  local code: support.Cell<integer> = {}
  local ran = confine.call(function() -- checked: not_assignable
    confine.confine({ reads = { probe } })
    local r = assert(Child.run({ probe, "exists", hidden }, { timeout_ns = Child.FOREVER }))
    confine.confine(nil)
    code.value = r.code
  end, nil, { own })
  assert(ran.ok, tostring(ran.produced))
  return code.value == 3
end

--- `call` returns what its call returned, the very table, and puts back
--- the fake it made, whether the call returned or raised.
local function test_a_run_answers_what_its_call_made_and_puts_the_spawn_back(tmp: string)
  local process = require("internal.cosmic.process")
  local before = process.spawn
  local produced = { answer = 42 }
  local ran = confine.call(function(argument: any): any -- checked: not_assignable
    assert(argument == tmp)
    assert(process.spawn ~= before, "no fake")
    return produced -- checked: any_use
  end, tmp, { tmp })
  assert(ran.ok and ran.produced == produced)
  assert(process.spawn == before)
  local failed = confine.call(function() error("expected") end, nil, { tmp }) -- checked: not_assignable
  assert(not failed.ok and tostring(failed.produced):find("expected", 1, true) ~= nil)
  assert(process.spawn == before)
end

--- A process a test declared what it needs for has that and what every
--- process has -- /dev/null and /proc, and the system's own where its
--- worker has them -- and its test's own directory besides, where it
--- starts; a path it was not given is not there at all.
local function test_a_confined_process_has_what_it_was_given(tmp: string)
  local probe = probe_in(tmp)
  local given, own, hidden = tmp .. "/given", tmp .. "/own", tmp .. "/hidden"
  for _, dir in ipairs({ given, own, hidden }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(given .. "/f", "in"))
  assert(Fs.write(hidden .. "/f", "secret"))
  local code: support.Cell<integer> = {}
  local ran = confine.call(function() -- checked: not_assignable
    confine.confine({ reads = { given, probe } })
    local r = assert(Child.run({ probe, "exists-or-copy", hidden .. "/f", given .. "/f", "out" }, { timeout_ns = Child.FOREVER }))
    confine.confine(nil)
    code.value = r.code
  end, nil, { own })
  assert(ran.ok, tostring(ran.produced))
  local code_value = code.value
  -- Unconfined, it sees what it was not given.
  if code_value == 3 then
    Test.skip("this host confined nothing: the process saw what it was not given")
  end
  assert(code_value == 0, "the confined process exited " .. tostring(code_value))
  assert(assert(Fs.read(own .. "/out")) == "in")
end

--- A process a library's work starts (`declaring`), under a fake
--- that says this process runs in a sandbox, inherits that sandbox and
--- is confined no further, even in a fake of the test's own, which
--- says nothing of one: it sees what this process sees.
local function test_a_process_a_library_declares_in_a_sandbox_is_held_by_it(tmp: string)
  local probe = probe_in(tmp)
  local own, hidden = tmp .. "/own", tmp .. "/hidden"
  for _, dir in ipairs({ own, hidden }) do
    assert(Fs.mkdirs(dir))
  end
  local code: support.Cell<integer> = {}
  local ran = confine.call(function() -- checked: not_assignable
    local inner = confine.call(function() -- checked: not_assignable
      confine.declaring({ reads = { probe }, writes = {} }, function()
        code.value = assert(Child.run({ probe, "exists", hidden }, { timeout_ns = Child.FOREVER })).code
      end)
    end, nil, { own })
    assert(inner.ok, tostring(inner.produced))
  end, nil, { own }, true)
  assert(ran.ok, tostring(ran.produced))
  assert(code.value == 3, "a library's process was confined in a sandbox: " .. tostring(code.value))
end

--- A confined process has a /tmp of its own to write in; a TMPDIR its
--- test chose is kept, and one it inherits but may not change is the
--- test's own directory instead, whether handed on in an environment
--- given or by giving none. The inherited one is set here, outside the
--- test's directory, whatever the host set.
local function test_a_confined_process_has_somewhere_to_write(tmp: string)
  local probe = probe_in(tmp)
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own .. "/hidden"))
  -- TODO: probe a directory outside `own`, as the test below does, once
  -- the third case passes so: `own`'s `hidden` is the process's own to
  -- see, so this always skips, and with the probe outside `own` the third
  -- case sees TMPDIR=<tmp>/inherited kept, not replaced by `own`, though
  -- `inherited` lies outside `own` (internal/build/confine.tl's TMPDIR rule). The
  -- start itself writes in TMPDIR, so `inherited` cannot simply be the root.
  if sees(probe, own, own .. "/hidden") then
    Test.skip("the probe sees own's hidden directory, which is the process's own: see the TODO above")
  end
  local chosen = own .. "/chosen"
  local inherited = tmp .. "/inherited"
  assert(Fs.mkdirs(inherited))
  local said: mut {string} = {}
  local ran = confine.call(function() -- checked: not_assignable
    confine.confine({ reads = { probe } })
    assert(Env.with("TMPDIR", inherited, function()
      for _, environment in ipairs({ {} as {string:string}, { TMPDIR = chosen }, { TMPDIR = inherited } }) do -- checked: cast_refused, literal_needs_type
        local r = assert(Child.run({ probe, "tmp-write-and-env" },
          { timeout_ns = Child.FOREVER, env = environment, stdout = "capture" }))
        table.insert(said, assert(r.stdout))
      end
      local r = assert(Child.run({ probe, "tmp-write-and-env" }, { timeout_ns = Child.FOREVER, stdout = "capture" }))
      table.insert(said, assert(r.stdout))
    end))
    confine.confine(nil)
  end, nil, { own })
  assert(ran.ok, tostring(ran.produced))
  assert(said[1] == "x\nTMPDIR unset\n", said[1])
  assert(said[2] == "x\nTMPDIR=" .. chosen .. "\n", said[2])
  assert(said[3] == "x\nTMPDIR=" .. own .. "\n", said[3])
  assert(said[4] == "x\nTMPDIR=" .. own .. "\n", said[4])
end

--- A confined process given a path through a link has each link on it
--- where the host has it, so the portable cache its environment names
--- through a link above it is the directory there, as a launcher, which
--- refuses a link at its cache, asks: the name is kept as given. One not
--- made yet is made where its name leads, and one named without a link is
--- kept as named.
local function test_a_confined_process_has_its_portable_cache_through_the_hosts_links(tmp: string)
  local probe = probe_in(tmp)
  local own = tmp .. "/own"
  local real = own .. "/real/cache"
  assert(Fs.mkdirs(real))
  assert(Fs.mkdirs(tmp .. "/hidden"))
  if sees(probe, own, tmp .. "/hidden") then Test.skip("the kernel confines none") end
  assert(Fs.write(real .. "/core", "core"))
  assert(Fs.symlink(own .. "/real", tmp .. "/linked"))
  local resolved = assert(sys.realpath(real))
  local linked = tmp .. "/linked/cache"
  local said: mut {string} = {}
  local ran = confine.call(function() -- checked: not_assignable
    confine.confine({ reads = { linked .. "/core", probe } })
    for _, cache in ipairs({ linked, resolved, tmp .. "/linked/fresh/cache" }) do
      local r = assert(Child.run({ probe, "cache-dir" },
        { timeout_ns = Child.FOREVER, env = { COSMIC_PORTABLE_CACHE = cache }, stdout = "capture" }))
      table.insert(said, assert(r.stdout))
    end
    confine.confine(nil)
  end, nil, { own })
  assert(ran.ok, tostring(ran.produced))
  assert(said[1] == "core\n" .. linked .. "\ndir\n", said[1])
  assert(said[2] == "core\n" .. resolved .. "\ndir\n", said[2])
  assert(said[3] == tmp .. "/linked/fresh/cache\ndir\n", said[3])
  local fresh = assert(sys.realpath(own .. "/real")) .. "/fresh/cache"
  assert(assert(Fs.status(fresh)).is_dir, "the launcher's cache is made where its name leads")
end

--- Calls `fn` with the process table's `spawn` refusing, as a kernel
--- with no user namespaces for this user does, every spawn given a
--- sandbox, and returns how many it refused.
local function refusing_sandboxes(fn: function()): integer
  local process = require("internal.cosmic.process")
  local spawn = process.spawn
  local refused = 0
  process.spawn = function(options: raw_process.SpawnOptions): (integer) | (nil, string, integer, string?) -- checked: field_fixed
    if options.sandbox ~= nil then
      refused = refused + 1
      return nil, "Operation not permitted", sys.EPERM, "namespace"
    end
    return spawn(options)
  end
  local ok, trouble: boolean, any = pcall(fn)
  process.spawn = spawn -- checked: field_fixed
  if not ok then error(trouble, 0) end
  return refused
end

--- Where the kernel cannot confine a process it starts as it would have,
--- in the same directory; so too a process given more paths than a
--- sandbox holds, which is not tried confined at all. Under
--- COSMIC_SANDBOX=must there is no fallback to see.
local function test_an_unconfinable_process_starts_unconfined(tmp: string)
  if sys.getenv("COSMIC_SANDBOX") == "must" then
    Test.skip("COSMIC_SANDBOX=must leaves no fallback to see")
  end
  local probe = probe_in(tmp)
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own))
  local many: mut {string} = {}
  for i = 1, confine.unveil_max + 1 do
    local path = tmp .. "/many" .. tostring(i)
    many[#many + 1] = path
  end
  local ran: support.Cell<confine.Ran> = {}
  local sandboxed = refusing_sandboxes(function()
    ran.value = confine.call(function() -- checked: not_assignable
      confine.confine({ reads = { probe } })
      assert(Child.run({ probe, "cwd", "where" }, { timeout_ns = Child.FOREVER }))
      many[#many + 1] = probe
      confine.confine({ reads = many })
      assert(Child.run({ probe, "exit", "0" }, { timeout_ns = Child.FOREVER }))
      confine.confine(nil)
    end, nil, { own })
  end)
  local finished = assert(ran.value)
  assert(finished.ok, tostring(finished.produced))
  assert(sandboxed == 1, "only the first was tried confined: " .. tostring(sandboxed))
  assert(assert(Fs.read(own .. "/where")) == assert(Fs.absolute(own)) .. "\n")
end

--- Under `must_confine`, a program exec could not run at all -- a
--- directory, say, which exec refuses with EACCES, an errno a refused
--- sandbox gives too -- fails as its own: the test hears the spawn's
--- failure as it was, and nothing is refused.
local function test_a_must_confined_program_exec_cannot_run_fails_as_its_own(tmp: string)
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own))
  for _, sandboxes in ipairs({ "refused", "real" }) do
    local trouble: support.Cell<Failure> = {}
    local ran: support.Cell<confine.Ran> = {}
    local function attempt()
      ran.value = confine.call(function() -- checked: not_assignable
        confine.must_confine({})
        local started: any = nil -- checked: any_use
        started, trouble.value = Child.run({ own }, { timeout_ns = Child.FOREVER }) -- checked: any_use
        confine.confine(nil)
        assert(started == nil, "a directory ran")
      end, nil, { own })
    end
    if sandboxes == "refused" then refusing_sandboxes(attempt) else attempt() end
    local finished = assert(ran.value)
    local reason = assert(trouble.value).message
    assert(finished.ok, sandboxes .. ": " .. tostring(finished.produced))
    assert(not reason:find("could not start confined", 1, true), reason)
  end
end

--- The line of what `ran` ended with, named `name`, as a child prints it for a test to read.
local function said(name: string, ran: confine.Ran): string
  if ran.ok then return name .. "=ok" end
  return name .. "=" .. tostring(ran.produced)
end

--- The refusals that need the core's raw process table, which this module reads: the sandbox refused outright, as a
--- kernel with no user namespaces for this user does; a sandbox of its own that is not the one `must_confine` adds; and a
--- spawn taken while an earlier fake ran. They are a child's, since a start `must_confine` refuses fails every running
--- fake, the one that runs a test included. The words are the fake program and a directory the child may change.
test_child.register("raw_refusals", function(args: {string}): integer
  local probe, tmp = args[1], args[2]
  if probe == nil or tmp == nil then return 2 end
  local process = require("internal.cosmic.process")
  refusing_sandboxes(function()
    print(said("passed_over", confine.call(function(...: any): any...
      confine.must_confine({ reads = { probe } })
      local ran, _ = Child.run({ probe, "write", tmp .. "/ran", "ran" }, { timeout_ns = Child.FOREVER })
      confine.confine(nil)
      assert(ran == nil, "an unconfined process ran in its place")
    end, nil, { tmp })))
    print(said("raised_too", confine.call(function(...: any): any...
      confine.must_confine({ reads = { probe } })
      local _, _ = Child.run({ probe, "exit", "0" }, { timeout_ns = Child.FOREVER })
      confine.confine(nil)
      error("its own failure")
    end, nil, { tmp })))
    local directory, name = probe:match("^(.*)/([^/]+)$")
    if directory == nil or name == nil then error("no directory") end
    print(said("relative", confine.call(function(...: any): any...
      confine.must_confine({ reads = { probe } })
      local ran, _ = Child.run({ "./" .. name, "exit", "0" }, { cwd = directory, timeout_ns = Child.FOREVER })
      confine.confine(nil)
      assert(ran == nil, "an unconfined process ran in its place")
    end, nil, { tmp })))
  end)
  local promises: raw_process.Sandbox = { promises = {} }
  print(said("promises_alone", confine.call(function(...: any): any...
    confine.must_confine({ reads = { probe } })
    local _, _ = process.spawn({ path = probe, argv = { probe, "exit", "0" }, sandbox = promises })
    confine.confine(nil)
  end, nil, { tmp })))
  local grants: raw_process.Sandbox = { grants = {}, promises = {} }
  print(said("grants_alone", confine.call(function(...: any): any...
    confine.must_confine({ reads = { probe } })
    local _, _ = process.spawn({ path = probe, argv = { probe, "exit", "0" }, sandbox = grants })
    confine.confine(nil)
  end, nil, { tmp })))
  local held = { taken = process.spawn }
  local _ = confine.call(function(...: any): any...
    held["taken"] = process.spawn
  end, nil, { tmp })
  local stale = assert(held["taken"])
  print(said("stale", confine.call(function(...: any): any...
    confine.must_confine({ reads = { probe } })
    local _, _ = stale({ path = probe, argv = { probe, "exit", "0" } })
    confine.confine(nil)
  end, nil, { tmp })))
  return 0
end)

--- A spawn `must_confine` refuses -- the sandbox refused by the kernel, a sandbox of its own that does not unveil and take
--- the network, a spawn taken during a fake that has since ended -- does not start, and fails the test that made it,
--- naming the program, the part of the sandbox, why, and the errno's name, whatever the test made of the spawn's result;
--- and one that raised besides is told with its own failure after.
local function test_a_refused_spawn_fails_the_test_whatever_it_made_of_it(tmp: string)
  local probe = fixture.probe(tmp)
  local ran = fixture.run_in(tmp, "internal.build.confine_tool_test", "raw_refusals", { probe, tmp })
  assert(ran.code == 0, ran.text)
  local why = " could not start confined: unveil and offline could not be applied: " ..
    "the sandbox's user, mount, pid or network namespace was refused: Operation not permitted (EPERM)"
  local refused = "must_confine: " .. probe .. why
  assert(fixture.field(ran, "passed_over") == refused, ran.text)
  assert(fixture.field(ran, "raised_too"):find("^" .. refused:gsub("%p", "%%%0") .. "; and then: .*its own failure$") ~= nil,
    ran.text)
  local own_sandbox = "^must_confine: .*could not start confined: unveil and offline could not be applied: a sandbox " ..
    "of its own that does not unveil and take the network, which must_confine does not add to %(EINVAL%)$"
  -- A program named relative to the directory the child starts in is found there, and refused as an absolute one is.
  assert(fixture.field(ran, "relative") == "must_confine: ./internal.build.confine_fake" .. why, ran.text)
  assert(fixture.field(ran, "promises_alone"):find(own_sandbox) ~= nil, ran.text)
  assert(fixture.field(ran, "grants_alone"):find(own_sandbox) ~= nil, ran.text)
  assert(fixture.field(ran, "stale"):find("^must_confine: .*could not start confined: unveil and offline could not be " ..
      "applied: started through a spawn taken while an earlier stand%-in ran %(EINVAL%)$") ~= nil, ran.text)
end
