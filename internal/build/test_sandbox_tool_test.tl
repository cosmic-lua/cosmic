--- `cosmic test`'s sandboxed worker (internal/build/test_sandbox.tl): a worker's
--- whole plan, made and read without starting a worker, and the one
--- `host` path a run refuses before it starts any. These declare `tool`:
--- a plan reads this program, since it gives a worker the program's own
--- paths and so stats them (internal.build.confine's `worker_unveil`), and the run
--- that refuses a path starts it. They need no sandbox, so they run
--- wherever the program does; what a run of workers under one sees is in
--- `test_sandbox_run_tool_test.tl`.

local TestInputsFixture = require("internal.build.test_inputs_fixture")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local test_sandbox = require("internal.build.test_sandbox")
local fixture = require("internal.build.test_sandbox_fixture")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- What a worker's plan gives it of the host, the program the run that
--- refuses a path starts, and roots of their own for the workers of that
--- run (`nests`), which a host that refuses them runs unsandboxed.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
}

local scratch_in = support.scratch_in

--- A path a bind of another shows already, at the same place and as
--- the same file, is not bound again on top of it -- a mount point that
--- would be the host's own file, which a rename over it fails -- but
--- one a link on the way leads elsewhere is: the other's bind leaves
--- the link, which the sandbox would follow to what it does not have.
local function test_a_path_another_bind_shows_is_not_bound_again(tmp: string)
  local root, scratch, dir = tmp .. "/root", scratch_in(tmp), tmp .. "/host"
  for _, made in ipairs({ support.build_dir(root), root .. "/data", dir, tmp .. "/elsewhere" }) do
    assert(Fs.mkdirs(made))
  end
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  assert(Fs.write(root .. "/data/x.tl", "x"))
  assert(Fs.write(tmp .. "/elsewhere/y.tl", "y"))
  assert(sys.symlink(tmp .. "/elsewhere/y.tl", root .. "/data/y.tl"))
  assert(Fs.write(dir .. "/given", "h"))
  local inputs = { ...TestInputsFixture.effective({ "data/x.tl", "data/y.tl" }), reads = { "data" },
    host = { dir, dir .. "/given" } }
  local plan = test_sandbox.plan(root, scratch, inputs, {})
  local unveil = assert(plan.sandbox.unveil)
  assert(support.holds(unveil.reads, root .. "/data") and (unveil.at or {})[root .. "/data"] == "/tree/data")
  assert(not support.holds(unveil.reads, root .. "/data/x.tl") and (unveil.at or {})[root .. "/data/x.tl"] == nil)
  assert(support.holds(unveil.reads, root .. "/data/y.tl") and
      (unveil.at or {})[root .. "/data/y.tl"] == "/tree/data/y.tl")
  assert(support.holds(unveil.reads, dir) and not support.holds(unveil.reads, dir .. "/given"))
end

--- The program is named in the worker's build directory, its bin/cosmic,
--- where it is the tree's own tool by where each resolves -- a tree here
--- whose tool leads to this program -- and where this program
--- is a portable artifact, whose relaunch names the path; a worker whose
--- module declares `tool` then has it there alone, with the rest of
--- its bin, not at its own name. In another tree it keeps its own name
--- -- but where that is beneath /tree, as this worker's is sandboxed,
--- where the other's worker has a tree of its own: there it has it at
--- /program/<its name>. A worker that is not a tool keeps the
--- runner's name, which it has no way to read.
local function test_the_tree_s_own_program_is_named_in_the_tree(tmp: string)
  local other, tree, scratch = tmp .. "/other", tmp .. "/tree", scratch_in(tmp)
  for _, made in ipairs({ support.build_dir(other) .. "/bin", support.build_dir(tree) .. "/bin" }) do
    assert(Fs.mkdirs(made))
  end
  assert(Fs.write(support.build_dir(other) .. "/bin/cosmic", "p"))
  local inputs = TestInputsFixture.effective({})
  inputs.tool = true
  local relaunch, _ = Proc.relaunch()
  local executable, _ = Proc.executable()
  if relaunch == nil or relaunch.artifact == nil or executable == nil then
    assert(test_sandbox.plan(other, scratch, inputs, {}).program == nil)
    return -- no portable artifact to name
  end
  local elsewhere = test_sandbox.plan(other, scratch, inputs, {})
  if Fs.within(executable, "/tree") or Fs.within(executable, Fs.dirname(test_sandbox.output)) then
    local placed = "/program/" .. Fs.basename(executable)
    assert(elsewhere.program == placed, tostring(elsewhere.program))
    assert((assert(elsewhere.sandbox.unveil).at or {})[executable] == placed)
  else
    assert(elsewhere.program == nil, tostring(elsewhere.program))
  end
  assert(support.holds(assert(elsewhere.sandbox.unveil).reads, executable))
  assert(sys.symlink(executable, support.build_dir(tree) .. "/bin/cosmic"))
  local plan = test_sandbox.plan(tree, scratch, inputs, {})
  assert(plan.program == test_sandbox.output .. "/bin/cosmic", tostring(plan.program))
  -- A worker that is not a tool keeps the runner's name.
  local plain = test_sandbox.plan(tree, scratch, TestInputsFixture.effective({}), {})
  assert(plain.program == nil, tostring(plain.program))
  local unveil = assert(plan.sandbox.unveil)
  assert(support.holds(unveil.reads, support.build_dir(tree) .. "/bin") and (unveil.at or {})[support.build_dir(tree) .. "/bin"] ==
      test_sandbox.output .. "/bin")
  assert(not support.holds(unveil.reads, executable), executable .. " is given at its own name")
end

--- A worker is given the tree's store, its closure's files and what its
--- module declares of the tree, each at its name under /tree; its
--- scratch directory to write, at [`test_sandbox.scratch`]; the host
--- files it declares at their own names; and no network but its own
--- loopback. A path that is not there is not given: a read of it finds
--- nothing either way.
local function test_a_plan_gives_the_tree_at_tree_and_the_scratch_at_its_padded_name(tmp: string)
  local root, scratch, dir = tmp .. "/root", scratch_in(tmp), tmp .. "/host"
  for _, made in ipairs({ support.build_dir(root), root .. "/a", root .. "/data", dir }) do
    assert(Fs.mkdirs(made))
  end
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  for _, file in ipairs({ "a/x.tl", "data/f" }) do
    assert(Fs.write(root .. "/" .. file, "x"))
  end
  local host = dir .. "/given"
  assert(Fs.write(host, "h"))
  local inputs = { ...TestInputsFixture.effective({ "a/x.tl", "a/missing.tl" }),
    reads = { "data/", "../outside" }, host = { host } }
  local plan = test_sandbox.plan(root, scratch, inputs, {})
  local unveil = assert(plan.sandbox.unveil)
  assert(plan.over == 0 and plan.sandbox.offline == true)
  -- Held from running the program, it has the store beneath nothing its hold grants.
  assert(support.holds(unveil.reads, support.build_dir(root) .. "/cosmic.db") and
      (unveil.at or {})[support.build_dir(root) .. "/cosmic.db"] == test_sandbox.held_store and
      plan.store == test_sandbox.held_store)
  assert(support.holds(unveil.reads, root .. "/a/x.tl") and (unveil.at or {})[root .. "/a/x.tl"] == "/tree/a/x.tl")
  assert(support.holds(unveil.reads, root .. "/data") and (unveil.at or {})[root .. "/data"] == "/tree/data")
  assert(not support.holds(unveil.reads, root .. "/a/missing.tl"))
  for _, path in ipairs(unveil.reads) do
    assert(path:find("outside", 1, true) == nil, "a read that climbs out of the tree: " .. path)
  end
  assert(support.holds(unveil.reads, host) and (unveil.at or {})[host] == nil)
  assert(#(unveil.writes or {}) == 1 and (unveil.writes or {})[1] == scratch and
      (unveil.at or {})[scratch] == test_sandbox.scratch)
  assert(plan.trouble == "", plan.trouble)
  -- The runtime's own paths (/dev/null: a path that is not there is not
  -- given), but not the system's own, which it is not given undeclared,
  -- nor the host's /proc, which a policy's sandbox has one of its own for.
  assert(support.holds(unveil.reads, "/dev/null") and not support.holds(unveil.reads, "/proc"))
  assert(not support.holds(unveil.reads, "/usr"))
  -- Declaring `system` gives the system's own paths too: see
  -- internal/build/test_sandbox_system_test.tl, whose worker has them to give.
  -- Given the store of its closure, a worker held from running the
  -- program has it at [`test_sandbox.held_store`], and the projection
  -- nowhere; declaring `store` keeps the projection, at its build
  -- directory's cosmic.db.
  assert(Fs.mkdirs(support.build_dir(root) .. "/stores"))
  local closure_store = support.build_dir(root) .. "/stores/closure.db"
  assert(Fs.write(closure_store, "c"))
  local closed = test_sandbox.plan(root, scratch, inputs, {}, closure_store)
  assert((assert(closed.sandbox.unveil).at or {})[closure_store] == test_sandbox.held_store and
      not support.holds(assert(closed.sandbox.unveil).reads, support.build_dir(root) .. "/cosmic.db"))
  inputs.store = true
  local whole = test_sandbox.plan(root, scratch, inputs, {}, closure_store)
  assert((assert(whole.sandbox.unveil).at or {})[support.build_dir(root) .. "/cosmic.db"] == test_sandbox.output .. "/cosmic.db" and
      whole.store == test_sandbox.output .. "/cosmic.db" and
      not support.holds(assert(whole.sandbox.unveil).reads, closure_store))
  inputs.store = false
  -- A declared path not there yet is given nothing.
  local later = test_sandbox.plan(root, scratch, { ...inputs, reads = { "data/", "later/x" } }, {})
  assert(not support.holds(assert(later.sandbox.unveil).reads, root .. "/later/x"))
  -- A declared cache is given to write at its own name, made first.
  inputs.cache_paths = { tmp .. "/caches/zig-global" }
  local cached = test_sandbox.plan(root, scratch, inputs, {})
  assert(cached.trouble == "", cached.trouble)
  assert(support.holds(assert(cached.sandbox.unveil).writes or {}, tmp .. "/caches/zig-global") and
      (assert(cached.sandbox.unveil).at or {})[tmp .. "/caches/zig-global"] == nil)
  do
    assert(assert(Fs.status(tmp .. "/caches/zig-global")).exists)
  end
  -- A file a declared cache holds is given through the cache alone, not
  -- bound again on top of it: there its mount point would be the host's
  -- own file, and a mount onto one renamed over as it is made fails
  -- the worker's start (the stamp beside this program's core, in the
  -- cores directory the `bootstrap` cache is).
  local stamp = tmp .. "/caches/cores/.verified-core"
  assert(Fs.mkdirs(tmp .. "/caches/cores"))
  assert(Fs.write(stamp, "s"))
  inputs.host = { stamp }
  inputs.cache_paths = { tmp .. "/caches/cores" }
  local nested = test_sandbox.plan(root, scratch, inputs, {})
  assert(nested.trouble == "", nested.trouble)
  assert(support.holds(assert(nested.sandbox.unveil).writes or {}, tmp .. "/caches/cores") and
      not support.holds(assert(nested.sandbox.unveil).reads, stamp))
  -- The `bootstrap` cache: cores of its own, made in its scratch
  -- directory before it starts -- a ruleset that holds it walks what is
  -- there then -- and named to it, not the host's, which the cores
  -- directory this program's core is in stays.
  local own_cores = test_sandbox.plan(root, scratch, { ...inputs, caches = { "bootstrap" } },
    { COSMIC_PORTABLE_CACHE = tmp .. "/caches/cores" })
  assert(own_cores.trouble == "", own_cores.trouble)
  assert(own_cores.env["COSMIC_PORTABLE_CACHE"] == test_sandbox.scratch .. "/cores",
    tostring(own_cores.env["COSMIC_PORTABLE_CACHE"]))
  local cores = assert(sys.stat(scratch .. "/cores"))
  assert(cores.kind == "dir" and cores.mode & 511 == 448, tostring(cores.mode))
  assert(not support.holds(assert(own_cores.sandbox.unveil).writes or {}, tmp .. "/caches/cores") and
      support.holds(assert(own_cores.sandbox.unveil).reads, stamp))
  inputs.cache_paths = {}
  local alone = test_sandbox.plan(root, scratch, inputs, {})
  assert(support.holds(assert(alone.sandbox.unveil).reads, stamp))
  inputs.host = { host }
  -- A host path where the sandbox has its own -- its scratch directory,
  -- or above it, or /tmp or /tree themselves -- cannot be given, and
  -- is named as declared.
  for _, own in ipairs({ scratch .. "/x", tmp, "/tmp", "/tree", "/" }) do
    inputs.host = { own }
    local refused = test_sandbox.plan(root, scratch, inputs, {})
    assert(refused.trouble:find(string.format("Test.policy grant of the host path %q: ", own),
      1, true) and
        refused.trouble:find("is where its sandbox has", 1, true), own .. ": " .. refused.trouble)
  end
  -- And by where it resolves: a link to the scratch directory.
  assert(Fs.symlink(scratch, tmp .. "/to-scratch"))
  inputs.host = { tmp .. "/to-scratch" }
  local linked = test_sandbox.plan(root, scratch, inputs, {})
  assert(linked.trouble:find("is where its sandbox has its scratch directory", 1, true),
    linked.trouble)
  inputs.host = { host }
  assert(test_sandbox.plan(root, scratch, inputs, {}).trouble == "")
  -- Offline, whatever it declares: the loopback addresses it may
  -- declare, its own loopback carries.
  for _, hosts in ipairs({ "", "127.0.0.1 127.0.0.2" }) do
    local network: mut {string:boolean} = {}
    for name in hosts:gmatch("%S+") do
      network[name] = true
    end
    local planned = test_sandbox.plan(root, scratch, { ...inputs, network = network }, {})
    assert(planned.sandbox.offline == true, hosts)
  end
  local tooled = test_sandbox.plan(root, scratch, { ...inputs, network = {}, tool = true }, {})
  -- No o/bin here to give.
  assert(not support.holds(assert(tooled.sandbox.unveil).reads, support.build_dir(root) .. "/bin"))
end

--- Runs `cosmic test --all` on `root` with `env`, returning what it
--- printed and whether it passed.
local function run(root: string, output: string, env: {string:string}): string, boolean
  local ran = fixture.run(root, output, env)
  return ran.text, ran.ok
end

--- A worker whose module does not declare `store` is refused a declared
--- read that holds every module by name -- the projection (o whole, or a
--- link that reaches it, or a checked run's own), the closure stores, a
--- host path or link to one -- and given a file of o beside them; one that
--- declares `store` may read o whole.
local function test_a_read_of_o_that_holds_the_projection_is_refused_without_store(tmp: string)
  local root, scratch = tmp .. "/root", scratch_in(tmp)
  local build = support.build_dir(root)
  assert(Fs.mkdirs(build .. "/fixtures"))
  assert(Fs.write(build .. "/cosmic.db", "x"))
  assert(Fs.write(build .. "/fixtures/data", "d"))
  assert(Fs.symlink(build, root .. "/shortcut"))
  local inputs = TestInputsFixture.effective({})
  assert(Fs.mkdirs(build .. "/stores"))
  assert(Fs.symlink("..", build .. "/fixtures/up"))
  for _, read in ipairs({ "o", "o/", "o/cosmic.db", "o/stores", "o/fixtures/up", "shortcut" }) do
    local whole = test_sandbox.plan(root, scratch, { ...inputs, reads = { read } }, {})
    assert(whole.trouble:find("every module by name", 1, true) ~= nil and
        whole.trouble:find("`store`", 1, true) ~= nil, read .. ": " .. whole.trouble)
  end
  -- A checked run's projection is its own, beside the plain one, which it is refused too.
  local checked = test_sandbox.plan(root, scratch, { ...inputs, reads = { "o/cosmic.db" } }, {}, nil,
    build .. "/cosmic.checked.db")
  assert(checked.trouble:find("every module by name", 1, true) ~= nil, checked.trouble)
  -- A host path that is the projection, by its name or a link to it.
  assert(Fs.symlink(build .. "/cosmic.db", tmp .. "/projection-link"))
  for _, host in ipairs({ build .. "/cosmic.db", tmp .. "/projection-link" }) do
    local named = test_sandbox.plan(root, scratch, { ...inputs, host = { host } }, {})
    assert(named.trouble:find("every module by name", 1, true) ~= nil, host .. ": " .. named.trouble)
  end
  local file = test_sandbox.plan(root, scratch, { ...inputs, reads = { "o/fixtures/data" } }, {})
  assert(file.trouble == "", file.trouble)
  assert((assert(file.sandbox.unveil).at or {})[build .. "/fixtures/data"] == test_sandbox.output .. "/fixtures/data")
  local stored = test_sandbox.plan(root, scratch, { ...inputs, reads = { "o" }, store = true }, {})
  assert(stored.trouble == "", stored.trouble)
  assert((assert(stored.sandbox.unveil).at or {})[build] == test_sandbox.output)
end

--- End to end: a `host` path that is the tree's fails each of its tests
--- before it starts, naming it, sandboxed or not.
local function test_a_host_path_that_is_the_trees_is_refused_in_either_mode(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local root, product = base .. "/root", base .. "/product"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(product))
  assert(Fs.write(product .. "/given.txt", "given"))
  assert(Fs.write(product .. "/sibling.txt", "sibling"))
  local env = Test.environment()
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  env["COSMIC_SANDBOX"] = nil
  env["COSMIC_TEST_SANDBOX"] = nil
  -- The tree's: refused before the test starts, in either mode.
  fixture.host_test(root, product, root .. "/suite/given.txt")
  for _, mode in ipairs({ "0", "" }) do
    env["COSMIC_TEST_SANDBOX"] = mode ~= "" and mode or nil -- checked: and_ternary
    local inside, inside_ok = run(root, tmp .. "/inside" .. mode, env)
    assert(not inside_ok and inside:find(root .. "/suite/given.txt is the tree's", 1, true) ~= nil and
        not inside:find("read|", 1, true), inside)
    assert(not inside:find("could not be supervised", 1, true), inside)
  end
end

--- End to end, the half of a sandboxed run's checks that needs no sandbox:
--- with the switch off (`COSMIC_TEST_SANDBOX=0`) a worker reads all of the
--- tree and the host but only the variables it declares, and the run says
--- it is keyed by what it declares and shares no verdict. Then, where this
--- platform gives no sandbox at all, the run says so and runs its workers
--- unsandboxed, and with the switch on it fails. A platform that gives one
--- returns here: its runs are `test_sandbox_run_tool_test.tl`'s
--- (`requires`), which a host with none does not run.
local function test_an_unsandboxed_run_reads_the_tree_and_a_platform_with_no_sandbox_says_so(tmp: string)
  local root, hidden = tmp .. "/root", tmp .. "/hidden"
  fixture.view_suite(tmp, root, hidden)
  local env = Test.environment()
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  env["COSMIC_SANDBOX"] = nil
  env["DECLARED_VAR"] = "d"
  env["UNDECLARED_VAR"] = "u"
  env["HOME"] = assert(Fs.absolute(tmp)) .. "/runner-home"
  env["XDG_DATA_HOME"] = assert(Fs.absolute(tmp)) .. "/runner-data"
  env["XDG_CACHE_HOME"] = assert(Fs.absolute(tmp)) .. "/runner-cache"
  local real_root = assert(Fs.absolute(root))
  env["COSMIC_TEST_SANDBOX"] = "0"
  local text, ok = run(root, tmp .. "/plain", env)
  assert(not ok, text)
  assert(text:find("; unsandboxed (COSMIC_TEST_SANDBOX=0), keyed by declared inputs, " ..
      "sharing no verdicts\n", 1, true), text)
  assert(text:find("rerun: COSMIC_TEST_SANDBOX=0 cosmic test suite/view_test.tl:test_view", 1,
    true), text)
  local seen = text:match("seen|([^\n]*)|end")
  assert(seen ~= nil, text)
  local fields: mut {string} = {}
  for field in (seen .. "|"):gmatch("([^|]*)|") do
    fields[#fields + 1] = field
  end
  assert(fields[1] == real_root and fields[3] == "declared" and fields[4] == "undeclared" and
      fields[5] == "true" and fields[6] == "d" and fields[7] == "nil" and
      fields[8] == "declaredundeclared/d/", seen)
  -- Unsandboxed too, its home is its own, beneath its scratch directory
  -- (TMPDIR), and no XDG variable names the runner's: a program's data
  -- lands there, never in the runner's home.
  assert(fields[9] ~= nil and fields[9] ~= "nil", seen)
  local home = fields[9]! .. "/home"
  assert(fields[10] == home and fields[11] == "nil" and fields[12] == "nil" and
      fields[13] == home .. "/.local/share/x", seen)
  for _, runner in ipairs({ "/runner-home", "/runner-data", "/runner-cache" }) do
    assert(not Fs.status(tmp .. runner)!.exists, runner .. ": the runner's home is not touched")
  end
  -- Branches on the platform: where it can sandbox, the run does, and that
  -- is checked by the module that requires a nest.
  if assert(sys.uname()).sysname ~= "Linux" then
    env["COSMIC_TEST_SANDBOX"] = nil
    text, ok = run(root, tmp .. "/sandboxed", env)
    assert(not ok, text)
    -- And why, in the head line alone: the summary points back to it rather
    -- than say the probe's explanation again.
    assert(text:find("test: running unsandboxed: no worker can be sandboxed here: ", 1, true), text)
    local summary = text:match("[^\n]*; unsandboxed, as no worker can be sandboxed here[^\n]*\n")
    assert(summary ~= nil, text)
    assert(summary:find("; unsandboxed, as no worker can be sandboxed here " ..
        "(see the head line), keyed by declared inputs, sharing no verdicts\n", 1, true) ~= nil and
        #summary < 300, summary)
    -- Required, the run fails instead.
    env["COSMIC_TEST_SANDBOX"] = "1"
    local required: string? = nil
    required, ok = run(root, tmp .. "/required", env)
    assert(not ok and required:find("COSMIC_TEST_SANDBOX=1, but no worker can be sandboxed here",
      1, true) ~= nil, required)
  end
end
