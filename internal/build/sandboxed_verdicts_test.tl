--- End to end: a sandboxed run keys each verdict by its test's
--- declared inputs (internal/build/declared_key.tl). A verdict stands while
--- nothing declared changes -- whatever else of the tree does (standing
--- in another checkout, through the shared cache, is
--- internal/build/shared_verdicts_tool_test.tl's); a
--- test runs again when what it declares changes, and every test runs
--- under `--all`. Where this host cannot sandbox a worker -- one
--- nested in this test's own confinement, three deep, which the kernel
--- refuses root (core/sandbox_root.c's `map_ids`) -- the run says so, and
--- there is nothing more to check, unless the run is held to
--- sandboxing ([`skip_if_unsandboxed`]): then it fails. A test that runs this
--- program undeclared is refused it, sandboxed, and one that declares
--- `tool` runs again when the tool does -- when what the tool runs as
--- does, not when only the rows every edit of the tree moves do.

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local artifact = require("internal.build.artifact")
local build_paths = require("internal.build.paths")
local harness_epoch = require("internal.build.harness_epoch")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")
local await = require("internal.build.await_fixture").await
local SandboxedFixture = require("internal.build.sandboxed_fixture")

--- What a sandboxed run of `cosmic test` needs of the host, the
--- program it runs, roots of their own for its workers (`nests`), and
--- the variables [`skip_if_unsandboxed`] reads, which hold a run to sandboxing.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/dev/urandom", letters = "r" },
    { path = "core/vector.c", letters = "r" }, { calls = "nest" } },
  env = { "COSMIC_TEST_SANDBOX" },
  -- The filter that holds this test's sockets holds those of the runs it starts too.
  loopback = { "127.0.0.1" },
  -- Each test runs `cosmic test` once to several times, each run bounded at 60 s: on a loaded runner the
  -- default 10 s ended a test that was still working.
  timeout = 120,
}

--- A checkout of the suite at `root`: a test that reads a declared
--- directory, one that reads a declared variable, one that loads a
--- module of the tree, and a file nothing declares.
local function checkout(root: string)
  assert(Fs.mkdirs(root .. "/suite/data"))
  assert(Fs.write(root .. "/suite/data/f", "one\n"))
  assert(Fs.write(root .. "/suite/unrelated.txt", "u\n"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/data_test.tl", [[
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/data/", letters = "r" } } }

local function test_data()
  assert(Fs.read("suite/data/f"))
end
]]))
  assert(Fs.write(root .. "/suite/flavour_test.tl", [[
local Env = require("cosmic.env")
local Test = require("cosmic.test")

Test.policy { env = { "FLAVOUR" } }

local function test_flavour()
  assert(Env.get("FLAVOUR") ~= "sour")
end
]]))
  assert(Fs.write(root .. "/suite/plain_test.tl", [[
local lib = require("suite.lib")

local function test_plain()
  assert(lib.value > 0)
end
]]))
end

local skip_if_unsandboxed = SandboxedFixture.skip_if_unsandboxed

--- The environment a sandboxed run of the suite is started with, its
--- shared cache at `cache` and `harness_salt` where given.
local function environment(cache: string, harness_salt?: string): mut {string:string}
  local env = Test.environment()
  if harness_salt ~= nil then env["COSMIC_TEST_HARNESS_SALT"] = harness_salt end
  env["COSMIC_VERDICT_CACHE"] = cache
  env["COSMIC_TEST_ALL"] = nil
  env["COSMIC_TEST_NO_SHARED"] = nil
  -- Sandboxed where it can be, whatever this run's own switch says:
  -- this test's worker, unsandboxed, may start runs that are.
  env["COSMIC_TEST_SANDBOX"] = nil
  env["FLAVOUR"] = "sweet"
  return env
end

--- Runs `cosmic test` on `root` with `words` after it, returning what it
--- printed, which must say it passed -- unless `unchecked`, for a run that
--- may have sandboxed nothing. Either way it must have started: a run
--- that did not printed nothing, which reads as one that sandboxed
--- nothing ([`skip_if_unsandboxed`]).
local function run(root: string, output: string, env: {string:string}, words?: {string},
                   unchecked?: boolean): string
  local out = assert(Fs.open_write(output))
  local args: mut {string} = { "test" }
  for _, word in ipairs(words or {}) do
    args[#args + 1] = word
  end
  local started = Test.cosmic(args, {
    cwd = root, env = env, stdout = out.fd, stderr = out.fd, process_group = true, timeout_ns = Clock.seconds(60),
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(out:close())
  local text = assert(Fs.read(output))
  assert(result ~= nil, tostring(trouble) .. text)
  assert(unchecked == true or result.ok, tostring(trouble) .. text)
  return text
end

local type Said = function(string, arg2?: {string}): string

--- A checkout of the suite in `tmp`, run once, sandboxed: the
--- environment its runs take, and a check of a run after the last one
--- -- what it says, with `words` after `test` -- and the root it runs
--- in, the test skipped where no worker could be sandboxed. Each case below seeds
--- its own, so none starts more nested runs than a test's bound (10 s
--- in CI) holds under load.
local function seeded(tmp: string): mut {string:string}, Said, string
  local root = tmp .. "/root"
  checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  local step = 0
  local function said(wanted: string, words?: {string}): string
    step = step + 1
    local text = run(root, tmp .. "/" .. tostring(step) .. ".out", env, words)
    assert(text:find(wanted, 1, true), tostring(step) .. ": " .. text)
    return text
  end
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("3 ran, 0 stood", 1, true) and first:find("; sandboxed", 1, true), first)
  return env, said, root
end

--- Nothing changed, or only a file no test declares: every test stands,
--- and none is assumed or runs every time. A file beneath a declared
--- directory that changes runs the test that declares it. That each other
--- input moves a key (a module of the closure, a variable's value, the
--- declaration) is internal/build/declared_key_test.tl's, and a run that an edited
--- module or another variable moves is below
--- ([`test_a_store_is_keyed_by_its_bytes_not_its_address`]) and in
--- internal/build/shared_verdicts_tool_test.tl.
local function test_a_sandboxed_verdict_stands_until_what_it_declares_changes(tmp: string)
  local _, said, root = seeded(tmp)
  local again = said("0 ran, 3 stood")
  assert(not again:find("assumed", 1, true) and not again:find("every time", 1, true), again)
  -- A file no test declares.
  assert(Fs.write(root .. "/suite/unrelated.txt", "changed\n"))
  said("0 ran, 3 stood")
  assert(Fs.write(root .. "/suite/data/f", "two\n"))
  said("1 ran, 2 stood")
end

--- A run reaches the same keys from the stamps the tool carries
--- ([`internal.build.stamp`]) as from the identities it works out without them
--- (COSMIC_STAMPS=0): every verdict the first reached stands for the
--- second, which compiles nothing again. A stamp that is not what the
--- tool works out would move a key: the harness's and the sealed
--- program's every verdict's, the checker's code every compile's.
local function test_a_run_reaches_the_same_keys_from_the_tools_stamps_as_without_them(tmp: string)
  local env, said, _ = seeded(tmp)
  env["COSMIC_STAMPS"] = "0"
  local without = said("0 ran, 3 stood")
  assert(without:find("(0 compiled, ", 1, true) ~= nil and without:find(" parsed", 1, true) == nil, without)
end

--- A run of a tree in which nothing a build reads has moved since the last one takes the build that one left, and
--- looks at no compile; a run after a file is added builds again.
local function test_a_run_nothing_moved_for_takes_the_last_build(tmp: string)
  local _, said, root = seeded(tmp)
  -- A test whose key holds its module's graph key, which the last build gives too.
  assert(Fs.write(root .. "/suite/program_test.tl", "local Test = require(\"cosmic.test\")\n\nTest.policy { profiles = " ..
      "{ \"cosmic\" } }\n\nlocal function test_program()\n  assert(#\"a\" == 1)\nend\n"))
  said("1 ran, 3 stood")
  -- With no compile kept, here or in the cache every checkout shares, a build would compile every module again.
  local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db", { writable = true }))
  assert(db:exec("DELETE FROM compiled"))
  assert(db:close())
  local again = said("0 ran, 4 stood")
  assert(again:find("(0 compiled, ", 1, true) ~= nil and again:find("another checkout; ", 1, true) == nil, again)
  local one = said("0 ran, 1 stood", { "suite/plain_test.tl" })
  assert(one:find("(0 compiled, ", 1, true) ~= nil, one)
  assert(Fs.write(root .. "/suite/more_test.tl", "local function test_more()\n  assert(#\"a\" == 1)\nend\n"))
  local _ = said("1 ran, 4 stood")
  local _ = said("0 ran, 5 stood")
end

--- A run of one file that writes no closure store leaves every one there; one that writes a store, its file edited,
--- leaves those of the modules it did not select and takes out what no module names, as a run of the whole suite does.
local function test_a_run_of_one_file_leaves_the_stores_of_the_others(tmp: string)
  local _, said, root = seeded(tmp)
  -- A module given each of the other kinds of store ([`test_inputs.store_kind`]).
  for name, policy in pairs({ program = "profiles = { \"cosmic\" }", source = "store_text = true" }) do
    assert(Fs.write(root .. "/suite/" .. name .. "_test.tl", "local Test = require(\"cosmic.test\")\n\nTest.policy { " ..
        policy .. " }\n\nlocal function test_" .. name .. "()\n  assert(#\"a\" == 1)\nend\n"))
  end
  said("2 ran, 3 stood")
  local directory = support.build_dir(root) .. "/stores"
  local function listed(): {string}
    local entries: mut {string} = {}
    for i, entry in ipairs(assert(Fs.list(directory))) do
      entries[i] = entry
    end
    table.sort(entries)
    return entries
  end
  local seeded_stores = listed()
  local all = table.concat(seeded_stores, " ")
  local stray = directory .. "/" .. ("0"):rep(64) .. ".db"
  assert(Fs.write(stray, ""))
  said("0 ran, 1 stood", { "suite/plain_test.tl" })
  assert(#listed() == #seeded_stores + 1, "a run that wrote no store swept: " .. table.concat(listed(), " "))
  local plain = assert(Fs.read(root .. "/suite/plain_test.tl"))
  assert(Fs.write(root .. "/suite/plain_test.tl", "local _edited = 1\n" .. plain))
  said("1 ran, 0 stood", { "suite/plain_test.tl" })
  local after = listed()
  local kept = 0
  for _, entry in ipairs(after) do
    if all:find(entry, 1, true) ~= nil then kept = kept + 1 end
  end
  assert(#after == #seeded_stores and kept == #seeded_stores - 1,
    "a run that wrote a store left " .. table.concat(after, " ") .. " of " .. all)
  assert(Fs.write(stray, ""))
  said("0 ran, 5 stood")
  assert(table.concat(listed(), " ") == table.concat(after, " "), "a whole run left " .. table.concat(listed(), " "))
end

--- A run that runs no test writes a closure store again, to hold it to its digest, where the row that says what the last
--- sample was of names another projection or other digests; and writes none after a sample of the same.
local function test_a_standing_run_samples_a_store_only_where_one_may_have_moved(tmp: string)
  local _, said, root = seeded(tmp)
  local records = support.build_dir(root) .. "/build.db"
  local stores = build_paths.resolve(root).stores
  local function sampled(): string
    local _ = said("0 ran, 3 stood")
    local db = assert(Sqlite.open(records))
    local row = assert(db:one("SELECT value FROM meta WHERE key = 'store_sample'"), "no sample was recorded")
    assert(db:close())
    return row:text(1)
  end
  -- The first run wrote its stores, which is sample enough of them: the one after it takes the first.
  local first = sampled()
  -- A sample is written into the stores' directory and removed, which moves its times.
  local before = assert(sys.stat(stores))
  assert(sampled() == first)
  local same = assert(sys.stat(stores))
  assert(same.mtime == before.mtime and same.mtime_ns == before.mtime_ns, "a sample was taken where nothing moved")
  -- A module no test loads moves the projection and no key.
  assert(Fs.write(root .. "/suite/apart.tl", "local record apart\nend\nreturn apart\n"))
  assert(sampled() ~= first, "no sample was taken of another projection")
  local after = assert(sys.stat(stores))
  assert(after.mtime ~= before.mtime or after.mtime_ns ~= before.mtime_ns, "the row moved with no sample taken")
end

--- Forced, by `--all` or COSMIC_TEST_ALL, every test runs.
local function test_a_forced_run_runs_every_sandboxed_test(tmp: string)
  local env, said, _ = seeded(tmp)
  said("3 ran, 0 stood", { "--all" })
  env["COSMIC_TEST_ALL"] = "1"
  said("3 ran, 0 stood")
end

--- A test reaches loopback alone: a module that declares another host
--- fails the build, naming its line and the rule, and one that declares
--- loopback addresses runs offline, in a network namespace of its own --
--- not the run's -- where a closed port is refused as on the host's,
--- and its verdict stands as any other's.
local function test_a_test_that_declares_loopback_addresses_runs_offline_and_stands(tmp: string)
  local source = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Test = require("cosmic.test")

Test.policy { loopback = { HOSTS } }

local function test_refused()
  local response, trouble = Http.open("http://127.0.0.1:1/", { timeout_ns = Clock.seconds(60), connect_timeout_ns = Clock.seconds(2) })
  assert(response == nil and tostring(trouble):find("onnection refused", 1, true) ~= nil, tostring(trouble))
  if PROBE then local ns, _ = Fs.readlink("/proc/self/ns/net") error("NAME in " .. tostring(ns) .. " |") end
end
]]
  local function suite(root: string, name: string, hosts: string, probe: boolean)
    assert(Fs.mkdirs(root .. "/suite"))
    local text = source:gsub("HOSTS", hosts):gsub("PROBE", tostring(probe)):gsub("NAME", name)
    assert(Fs.write(root .. "/suite/" .. name .. "_test.tl", text))
  end
  local env = environment(tmp .. "/cache/verdicts.db")
  suite(tmp .. "/beyond", "beyond", '"127.0.0.1", "example.com"', false)
  local refused = run(tmp .. "/beyond", tmp .. "/beyond.out", env, nil, true)
  assert(refused:find('suite/beyond_test.tl:6:1: test.policy: loopback "example.com": loopback ' ..
      "takes loopback addresses 127.a.b.c only", 1, true) ~= nil and
      not refused:find("test: %d+ tests? passed in "), refused)
  suite(tmp .. "/root", "loopback", '"127.0.0.1", "127.0.0.2"', false)
  local first = run(tmp .. "/root", tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("1 ran, 0 stood", 1, true), first)
  local again = run(tmp .. "/root", tmp .. "/again.out", env)
  assert(again:find("0 ran, 1 stood", 1, true) ~= nil and not again:find("every time", 1, true), again)
  suite(tmp .. "/probe", "loopback", '"127.0.0.1"', true)
  local probed = run(tmp .. "/probe", tmp .. "/probe.out", env, nil, true)
  local offline = probed:match("loopback in (%S+) |")
  local own = assert(Fs.readlink("/proc/self/ns/net"))
  assert(offline ~= nil and offline:find("^net:") ~= nil and offline ~= own, probed .. own)
end

--- A checkout whose tests run this program: one that declares `tool`,
--- and one that does not, which must find it refused.
local function tool_checkout(root: string)
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  assert(Fs.write(support.build_dir(root) .. "/bin/stand-in", "one\n"))
  local started = [[
local Child = require("cosmic.child")
local Test = require("cosmic.test")

local function started(args: {string}): Child.Result?, string
  local start = Test.cosmic(args, { timeout_ns = Child.FOREVER })
  local result, why = Child.run(start.argv, start.options)
  if result == nil then return nil, tostring(why) end
  return result, ""
end
]]
  assert(Fs.write(root .. "/suite/tool_test.tl", started .. [[
Test.policy { profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_runs_the_tool()
  local result = assert(started({ "-e", "" }))
  assert(result.ok)
end
]]))
  local refused = [[
local Proc = require("cosmic.proc")

local function test_is_refused_the_tool()
  -- The program is not given it at all, and its core is refused it,
  -- the artifact's descriptor with it.
  local relaunch = Test.relaunch()
  local result, trouble = Child.run({ assert(Proc.executable()), "-e", "" }, { timeout_ns = Child.FOREVER })
  assert(result == nil, "the program ran undeclared")
  -- Not there at all, or, for a worker on a sealed database, whose
  -- program's name is its core's, not run.
  local wanted = if relaunch.database ~= nil then "ermission denied" else "o such file" end
  assert(tostring(trouble):find(wanted, 1, true), tostring(trouble))
  if relaunch.database ~= nil then
    -- A worker on a sealed database has no descriptor of the program to
    -- be refused, and its core, which it is not granted to run, is.
    local sealed, sealed_trouble = started({ "-e", "" })
    assert(sealed == nil and tostring(sealed_trouble):find("ermission denied", 1, true) ~= nil,
      tostring(sealed_trouble))
  else
    local ok, why = pcall(started, { "-e", "" })
    assert(not ok, "the program's core ran undeclared")
    assert(tostring(why):find("retained artifact descriptor", 1, true), tostring(why))
  end
  local core, core_trouble = Child.run({ assert(relaunch.argv[1]), "-e", "" }, { timeout_ns = Child.FOREVER })
  assert(core == nil, "the program's core ran undeclared")
  assert(tostring(core_trouble):find("ermission denied", 1, true), tostring(core_trouble))
  local exe, exe_trouble = Child.run({ "/proc/self/exe", "-e", "" }, { timeout_ns = Child.FOREVER })
  assert(exe == nil, "the program ran through /proc/self/exe")
  local _ = exe_trouble
end
]]
  assert(Fs.write(root .. "/suite/undeclared_test.tl", started .. refused))
end

--- Sandboxed, a test that runs this program undeclared is refused it,
--- and one that declares `tool` runs again when the tool changes -- the
--- tool's own modules, which it runs, are none of its closure's -- where
--- the other stands, keyed by nothing of it.
local function test_a_sandboxed_test_runs_the_tool_only_declared(tmp: string)
  local root = tmp .. "/root"
  tool_checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env, nil, true)
  skip_if_unsandboxed(first)
  assert(first:find("test: %d+ tests? passed in ") and first:find("2 ran, 0 stood", 1, true), first)
  local again = run(root, tmp .. "/again.out", env)
  assert(again:find("0 ran, 2 stood", 1, true), again)
  -- The tool rebuilt: what declares it runs again.
  assert(Fs.write(support.build_dir(root) .. "/bin/stand-in", "two\n"))
  local rebuilt = run(root, tmp .. "/rebuilt.out", env)
  assert(rebuilt:find("1 ran, 1 stood", 1, true), rebuilt)
end

--- This program, rebuilt at `path` with `statements` run on the
--- database it carries ([`artifact.split`]), as a rebuild of the tool
--- moves it: a host program of this program's core
--- ([`artifact.host_program`]), which the kernel runs itself, with no
--- launcher and no shell of the system's to find.
local function rebuilt(tmp: string, path: string, statements: string)
  local executable = assert(Proc.executable())
  local parts = assert(artifact.split((assert(Fs.read(executable)))))
  local db_path = tmp .. "/carried.db"
  local _, _ = Fs.remove(db_path)
  assert(Fs.write(db_path, parts.database))
  local db = assert(Sqlite.open(db_path, { writable = true }))
  assert(db:exec(statements))
  assert(db:close())
  local program = assert(artifact.host_program(assert(artifact.trusted_core()),
    (assert(Fs.read(db_path)))))
  local _, _ = Fs.remove(path)
  assert(Fs.write(path, program))
  assert(sys.chmod(path, 493)) -- 0o755
end

--- A project whose one test declares `tool` and whose other does not,
--- in `tmp`, run once by a copy of this program in its o/bin, sandboxed:
--- how to rebuild that copy with statements run on the database it
--- carries, and a check of a run of it after the last one; nil for both
--- where no worker could be sandboxed.
-- The tree's own tool rebuilds for such an edit only in cosmic's own
-- tree, too big to copy here: the program run instead is this one's
-- core, as a host program, carrying this one's rows rewritten as each
-- rebuild would leave them.
local function tool_project(tmp: string): function(string), function(string): string
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  -- Its worker does not start the tool, which a sandbox nested in this
  -- test's confinement could not find at its name under this test's
  -- /tmp: what it declares is all its key turns on.
  assert(Fs.write(root .. "/suite/tool_test.tl",
    "local Test = require(\"cosmic.test\")\n\nTest.policy { profiles = { \"cosmic\" }, grants = { { path = \"o/bin\", letters = \"rx\" } } }\n\n" ..
      "local function test_tool()\n  assert(true)\nend\n"))
  assert(Fs.write(root .. "/suite/plain_test.tl", "local function test_plain()\n  assert(true)\nend\n"))
  -- Run from outside the project's build directory: a tool in it that records another tree than the project is
  -- the project's own tool of a tree it was not built from, which no command goes on with ([`internal.build.tree`]).
  assert(Fs.mkdirs(tmp .. "/runner"))
  local tool = tmp .. "/runner/cosmic"
  local function rebuild(statements: string)
    rebuilt(tmp, tool, statements)
  end
  rebuild("UPDATE meta SET value = 'one' WHERE key IN ('boot_hash', 'projected')")
  local env = environment(tmp .. "/cache/verdicts.db")
  env["COSMIC_VERDICT_CACHE"] = "0"
  local step = 0
  local function ran(wanted: string, unchecked?: boolean): string
    step = step + 1
    local file = assert(Fs.open_write(tmp .. "/" .. tostring(step) .. ".out"))
    local result, trouble = Child.run({ tool, "test" }, {
      cwd = root, env = env, stdout = file.fd, stderr = file.fd, process_group = true, timeout_ns = Clock.seconds(60),
    })
    assert(file:close())
    local text = assert(Fs.read(tmp .. "/" .. tostring(step) .. ".out"))
    assert(result ~= nil, tostring(trouble) .. text)
    assert(unchecked == true or result.ok, tostring(trouble) .. text)
    if wanted ~= "" then assert(text:find(wanted, 1, true), tostring(step) .. ": " .. text) end
    return text
  end
  local first = ran("", true)
  skip_if_unsandboxed(first)
  assert(first:find("test: %d+ tests? passed in ") and first:find("2 ran, 0 stood", 1, true), first)
  return rebuild, function(wanted: string): string return ran(wanted) end
end

--- A host program is its own core, which a start of it as a cosmic child
--- grants `rx` to start, as it grants a relaunched core, and which the
--- layer the child boots under leaves out, unless the policy runs it
--- again: so a sandboxed worker of a host program whose test does not
--- declare `tool` reads none of the modules it carries, at its name or
--- through /proc/self/exe. Asked of the host program itself, which is
--- what such a start is of; told by [`Child.layers`], since a worker
--- started here finds the program beneath its scratch directory's name,
--- which it may read.
local function test_a_host_program_drops_its_own_file_at_boot(tmp: string)
  if assert(sys.uname()).sysname == "Darwin" then
    Test.skip("a Seatbelt profile holds a child on macOS, which has no layers to tell")
  end
  local program = tmp .. "/host/cosmic"
  assert(Fs.mkdirs(tmp .. "/host"))
  rebuilt(tmp, program, "SELECT 1")
  local said = tmp .. "/layers.out"
  local fd = assert(Fs.open_write(said)):release()
  local result, trouble = Child.run({ program, "-e", [[
local Child = require("cosmic.child")
local Proc = require("cosmic.proc")
local program = Proc.executable()!
local here = program:match("^(.*)/[^/]*$")!
for _, dir in ipairs({ "/dev/null", here }) do
  local letters = if dir == "/dev/null" then "r" else "rx" end
  local layers = Child.layers({ program, "-e", "" }, { policy = { grants = { { path = dir, letters = letters } } },
    timeout_ns = Child.FOREVER })!
  local start, boot: mut {string}, mut {string} = {}, {}
  for _, grant in ipairs(layers.landlock) do start[#start + 1] = grant.path .. "=" .. grant.letters end
  for _, grant in ipairs(layers.boot) do boot[#boot + 1] = grant.path .. "=" .. grant.letters end
  print(if dir == "/dev/null" then "plain" else "reruns" end, "start: " .. table.concat(start, " "), "boot: " .. table.concat(boot, " "))
end
]] }, { timeout_ns = Clock.seconds(60), stdout = fd, stderr = fd })
  assert(sys.close(fd))
  local text = assert(Fs.read(said))
  assert(result ~= nil and result.ok, tostring(trouble) .. text)
  local real = assert(sys.realpath(program))
  local plain = assert(text:match("plain[^\n]*"), text)
  local reruns = assert(text:match("reruns[^\n]*"), text)
  local given = real .. "=rx"
  local start, boot = plain:match("start: (.-)%sboot: (.*)$")
  assert(start ~= nil and boot ~= nil, plain)
  assert(start:find(given, 1, true), "the start does not run the program: " .. plain)
  assert(boot ~= "" and not boot:find(real, 1, true), "the boot layer keeps the program: " .. plain)
  local _, kept = reruns:match("start: (.-)%sboot: (.*)$")
  assert(kept ~= nil, reruns)
  assert(kept:find(given, 1, true), "a policy that runs the program again lost it at boot: " .. reruns)
end

--- A test that declares `tool` stands across a rebuild of the tool that
--- moved only `boot_hash` and `projected` -- what an edit to nothing a
--- binary carries moves, as a boot after a comment in a test does; so
--- does one that does not declare it.
local function test_a_tool_test_stands_across_a_rebuild_that_moved_nothing_it_carries(tmp: string)
  local rebuild, ran = tool_project(tmp)
  -- Rebuilt for an edit no binary carries: every byte of the program
  -- after its image moved, and nothing it runs.
  rebuild("UPDATE meta SET value = 'two' WHERE key IN ('boot_hash', 'projected')")
  ran("0 ran, 2 stood")
end

--- A test that declares `tool` stands across a rebuild of the tool at another path: CI places each commit's
--- checkout at a path of its own, and the tool records it (`built_from`). A sandboxed worker sees it only through /proc mount info, which no test reads.
local function test_a_tool_test_stands_across_a_rebuild_at_another_path(tmp: string)
  local rebuild, ran = tool_project(tmp)
  rebuild("INSERT OR REPLACE INTO meta (key, value) VALUES ('built_from', '/ci/one/checkout')")
  ran("0 ran, 2 stood")
  -- "/tree" is where a worker's own root is: a tool built there behaves differently in a sandbox.
  rebuild("INSERT OR REPLACE INTO meta (key, value) VALUES ('built_from', '/tree')")
  ran("1 ran, 1 stood")
end

--- A test that declares `tool` runs again when any byte of a module the
--- tool carries moves; one that does not declare it stands while the
--- module's source hash and bytecode, which its key holds, do not.
local function test_a_tool_test_runs_again_when_a_module_the_tool_carries_moves(tmp: string)
  local rebuild, ran = tool_project(tmp)
  rebuild("UPDATE modules SET source = deflate(CAST(inflate(source) AS TEXT) || " ..
      "char(10) || '-- edited' || char(10)) WHERE path = 'cosmic.json'")
  ran("1 ran, 1 stood")
end

--- Every test of a project runs again when a standard-library module or a declaration that its program carries moves,
--- whether it declares `tool` or not: its worker loads those from the program, and its closure, which is of the tree
--- alone, holds none of them. The program here is a host program, whose workers run on no sealed database: a key of one
--- that does holds no declaration.
local function test_every_test_runs_again_when_the_library_the_tool_carries_moves(tmp: string)
  local rebuild, ran = tool_project(tmp)
  rebuild("UPDATE modules SET source_hash = sha256('edited') WHERE path = 'cosmic.json'")
  ran("2 ran, 0 stood")
  rebuild("UPDATE modules SET source_hash = sha256('edited') WHERE path = 'cosmic.json'; " ..
      "UPDATE decls SET source = source || char(10) WHERE path = (SELECT min(path) FROM decls)")
  ran("2 ran, 0 stood")
end

--- Writes `data` over the file at `path` in place, as a sandbox that
--- was given the file itself sees it change.
local function overwrite(path: string, data: string)
  local fd = assert(sys.open(path, sys.O_WRONLY | sys.O_TRUNC))
  assert(sys.write(fd, data) == #data)
  assert(sys.close(fd))
end

--- Runs `cosmic test` with `words` in `root` under `env`, whose TMPDIR is `tmp .. "/t"`, its output to `out`: once
--- a test of it says it started (a file `started` in its directory, which is one of TMPDIR's, sandboxed or not),
--- `then_do` is given that directory, to move the test's input or stop it. What the run said, and whether it passed.
local function run_then(tmp: string, root: string, env: {string:string}, out: string, words: {string},
                        then_do: function(string)): string, boolean
  local opened = assert(Fs.open_write(out))
  local args: mut {string} = { "test" }
  for _, word in ipairs(words) do
    args[#args + 1] = word
  end
  local started = Test.cosmic(args, { timeout_ns = Child.FOREVER,
    cwd = root, env = env, stdout = opened.fd, stderr = opened.fd, process_group = true,
  })
  local handle <close> = assert(Child.start(started.argv, started.options))
  assert(opened:close())
  local deadline = Clock.monotonic_ns() + 30000000000
  local found = ""
  local ended = false
  -- A look that fails says nothing (nil), and the directory is passed over this time: a stat there failed once with
  -- EINVAL on macOS (run 46188127064), cause unknown. The last such failure goes in the message if none is found.
  local failed = ""
  local function there(path: string): boolean?
    local status, err = Fs.status(path)
    if status == nil then failed = path .. ": " .. tostring(err) end
    return if status == nil then nil else status.exists end
  end
  while found == "" and not ended and Clock.monotonic_ns() < deadline do
    local now, _ = handle:try_wait()
    ended = now ~= nil and now.finished
    local listed_names, _ = Fs.list(tmp .. "/t")
    for _, entry in ipairs(listed_names or {}) do
      for _, sub in ipairs({ "/real", "/tmp", "" }) do
        local dir = tmp .. "/t/" .. entry .. sub
        if there(dir .. "/started") == true and there(dir .. "/stop") == false then
          found = dir
        end
      end
    end
    if found == "" then assert(Clock.sleep(Clock.ms(5))) end
  end
  assert(found ~= "" or ended, "the test never started" .. (if failed == "" then "" else "; last failed look: " .. failed end) ..
      "\n" .. assert(Fs.read(out)))
  if found ~= "" then then_do(found) end
  local result = assert(handle:wait(Clock.seconds(60)))
  -- Its directory said it started: marked so the next run's is found.
  if found ~= "" then local _, _ = Fs.write(found .. "/stop", "") end
  return assert(Fs.read(out)), result.ok
end

--- A verdict reached while a declared input moved under the test is
--- kept under neither key: a pass is kept only when its inputs still
--- digest to the key it started from, and a failure takes a pass under
--- that key out, so the test runs again when they are back.
---
--- The test it runs holds its input still until told to stop -- a file
--- in its own directory -- or until it moves, so a run that moves
--- nothing costs no fixed wait: each run is started, and once the test
--- says it started, is either stopped or has its input moved under it.
local function test_a_verdict_whose_inputs_moved_as_it_ran_is_not_kept(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  -- A directory it reads, which keeps its worker's directory on the host,
  -- where this test finds it: with none in its root a worker has its
  -- directory in a tmpfs of its own (internal/build/test_sandbox.tl's `own_scratch`).
  assert(Fs.mkdirs(root .. "/keep"))
  assert(Fs.write(root .. "/suite/moving.txt", "one\n"))
  -- It says it started, and fails if what it reads moves before it is
  -- stopped (or 20 s pass, a bound no run here reaches).
  assert(Fs.write(root .. "/suite/moving_test.tl", [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy {
  grants = {
    { path = "suite/moving.txt", letters = "r" },
    { path = "keep", letters = "r" },
  },
}

local function test_moving(tmp: string)
  local was, _ = Fs.read("suite/moving.txt")
  assert(Fs.write(tmp .. "/started", "yes"))
  local deadline = Clock.monotonic_ns() + 20000000000
  while not assert(Fs.status(tmp .. "/stop")).exists and Clock.monotonic_ns() < deadline do
    local now, _ = Fs.read("suite/moving.txt")
    assert(now == was, "it moved")
    assert(Clock.sleep(2000000))
  end
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  env["COSMIC_VERDICT_CACHE"] = "0"
  assert(Fs.mkdirs(tmp .. "/t"))
  env["TMPDIR"] = assert(Fs.absolute(tmp .. "/t"))
  local step = 0
  local function run_then_here(words: {string}, then_do: function(string)): string, boolean
    step = step + 1
    return run_then(tmp, root, env, tmp .. "/" .. tostring(step) .. ".out", words, then_do)
  end
  local function stop(dir: string) assert(Fs.write(dir .. "/stop", "")) end
  local first, first_ok = run_then_here({}, stop)
  skip_if_unsandboxed(first)
  assert(first_ok and first:find("1 ran, 0 stood", 1, true) ~= nil, first)
  -- Forced, and moved as it runs: it fails.
  local forced, forced_ok = run_then_here({ "--all" }, function(_: string)
    overwrite(root .. "/suite/moving.txt", "two\n")
  end)
  assert(not forced_ok and forced:find("it moved", 1, true) ~= nil, forced)
  -- Back as it was: the pass its first run kept is gone with the
  -- failure, so it runs; then it stands.
  overwrite(root .. "/suite/moving.txt", "one\n")
  local back, back_ok = run_then_here({}, stop)
  assert(back_ok and back:find("1 ran, 0 stood", 1, true) ~= nil, back)
  local stands = run(root, tmp .. "/stands.out", env)
  assert(stands:find("0 ran, 1 stood", 1, true), stands)
end

--- A pass is not kept either where its input moved after other tests' verdicts were kept: the one look at the
--- inputs that keeps the tests that wait together ([`test_key.keep_waiting`]) covers no test that ends
--- after it. The test it runs passes whatever its input holds, so only the check of its key after it ended
--- stands between the moved input and a verdict under the key it started from.
local function test_a_look_that_kept_earlier_verdicts_keeps_no_later_one(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  -- A directory it reads keeps its worker's directory on the host, where this test finds it.
  assert(Fs.mkdirs(root .. "/keep"))
  assert(Fs.write(root .. "/suite/moving.txt", "one\n"))
  -- Two more quick tests than wait for one look: the verdicts of the first 64 are kept while the last test
  -- still runs, and the two after them wait with it for the look that follows.
  local quick: mut {string} = {}
  for number = 1, 66 do
    quick[number] = string.format(
      "local function test_a_quick_%02d()\n  assert(Fs.read(\"suite/moving.txt\"))\nend\n", number)
  end
  assert(Fs.write(root .. "/suite/moving_test.tl", [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy {
  grants = {
    { path = "suite/moving.txt", letters = "r" },
    { path = "keep", letters = "r" },
  },
  -- Past the 20 s the last test waits to be told to stop.
  timeout = 60,
}

]] .. table.concat(quick, "\n") .. [[

local function test_b_watching(tmp: string)
  assert(Fs.write(tmp .. "/started", "yes"))
  local deadline = Clock.monotonic_ns() + 20000000000
  while not assert(Fs.status(tmp .. "/stop")).exists and Clock.monotonic_ns() < deadline do
    assert(Clock.sleep(2000000))
  end
  assert(assert(Fs.status(tmp .. "/stop")).exists, "never told to stop")
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  env["COSMIC_VERDICT_CACHE"] = "0"
  assert(Fs.mkdirs(tmp .. "/t"))
  env["TMPDIR"] = assert(Fs.absolute(tmp .. "/t"))
  local function stop(dir: string) assert(Fs.write(dir .. "/stop", "")) end
  local moved, moved_ok = run_then(tmp, root, env, tmp .. "/moved.out", { "--jobs", "2" }, function(dir: string)
    -- The runner removes a worker's directory once it has taken in the worker's last test, so the quick tests
    -- that ran beside this one have ended once its directory is the only one.
    await(function(): string
      return "the quick tests to end: " .. assert(Fs.read(tmp .. "/moved.out"))
    end, function(): boolean
      local workers = 0
      for _, name in ipairs(assert(Fs.list(tmp .. "/t"))) do
        if name:find("^cosmic%-test%-") ~= nil then workers = workers + 1 end
      end
      return workers == 1
    end, Clock.seconds(15))
    overwrite(root .. "/suite/moving.txt", "two\n")
    stop(dir)
  end)
  skip_if_unsandboxed(moved)
  assert(moved_ok and moved:find("67 ran, 0 stood", 1, true) ~= nil, moved)
  -- Back as it was when the run keyed it: a pass kept under that key would stand, and the watching test not run.
  overwrite(root .. "/suite/moving.txt", "one\n")
  local watched = false
  local back, back_ok = run_then(tmp, root, env, tmp .. "/back.out", { "--jobs", "2" }, function(dir: string)
    -- Only the watching test calls this: its pass was not kept.
    watched = true
    stop(dir)
  end)
  assert(back_ok and watched, back)
end

--- The harness's epoch and its digest are in every sandboxed key, wired
--- through [`test_key.begin`]: a bump -- stood in for by
--- COSMIC_TEST_HARNESS_EPOCH, as a binary with another
--- internal/build/harness_epoch.tl would bring -- runs a test that shares nothing
--- else with it again, and so does an edit to the harness's code -- stood
--- in for by COSMIC_TEST_HARNESS_SALT, as a binary with other harness
--- bytecode would bring -- under which the same salt stands on the
--- verdicts it reached. That the timeout a worker runs under is in its key
--- too is internal/build/test_timeout_tool_test.tl's.
local function test_a_bump_of_the_epoch_or_an_edit_to_the_harness_runs_every_test_again(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("3 ran, 0 stood", 1, true), first)
  env["COSMIC_TEST_HARNESS_EPOCH"] = harness_epoch.epoch .. "0"
  local bumped = run(root, tmp .. "/bumped.out", env)
  assert(bumped:find("3 ran, 0 stood", 1, true), bumped)
  local salted = environment(tmp .. "/cache/verdicts.db", "another harness")
  local moved = run(root, tmp .. "/moved.out", salted)
  assert(moved:find("3 ran, 0 stood", 1, true), moved)
  local same = run(root, tmp .. "/same.out", salted)
  assert(same:find("0 ran, 3 stood", 1, true), same)
end

--- A compiler of another identity that makes the same bytecode --
--- stood in for by COSMIC_TEST_COMPILER_SALT, under which the tree is
--- compiled again -- moves no key but that of a test whose closure
--- reads the compiler's identity (internal/build/key_parts.tl's
--- `meta_readers`, which the fixture's [`internal.build.fresh_tool`]
--- stands in for by its name): the module's key the key holds is the
--- compiler's graph key, the store's bytes hold what the compiler made,
--- and the compiler itself only where it is read.
local function test_a_compiler_that_makes_the_same_bytecode_runs_only_its_readers(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/plain_test.tl", [[
local lib = require("suite.lib")

local function test_plain()
  assert(lib.value == 1)
end
]]))
  assert(Fs.write(root .. "/internal/build/fresh_tool.tl",
    "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/reads_test.tl", [[
local tool = require("internal.build.fresh_tool")

local function test_reads()
  assert(tool.value == 1)
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("2 ran, 0 stood", 1, true), first)
  env["COSMIC_TEST_COMPILER_SALT"] = "another compiler"
  local moved = run(root, tmp .. "/moved.out", env)
  assert(moved:find("1 ran, 1 stood", 1, true), moved)
  local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db"))
  local rows = assert(db:rows(
    "SELECT group_concat(path, ' ') FROM (SELECT path FROM runs " ..
      "WHERE run_at_ns = (SELECT max(run_at_ns) FROM runs) ORDER BY path)"))
  assert(db:close())
  local row = Array.at(rows, 1)
  assert(row:text(1) == "suite.reads_test", "ran under another compiler: " .. row:text(1))
end

--- A worker is given the digest of the core's inputs and the compiler's seed
--- files (`image_hash`) only where its closure holds a reader of it
--- (internal/build/key_parts.tl's `meta_readers`, which the fixture's
--- [`internal.build.reboot`] stands in for by its name): else its store holds a
--- `withheld_meta` row naming it in the value's place, in the closure store
--- and in the sealed database, and [`Store.meta`] raises for it where a nil
--- would read as a row never written. [`Store.seal`] in such a worker seals
--- the marker, without raising. A worker that is not sealed finds the closure
--- store ahead of the tool's own database and is refused alike: the module
--- that declares `tool` is such a worker, run sandboxed or not. (A run with
--- the sandbox off seals the others still when the tool is a portable artifact.)
local function test_a_worker_is_given_the_image_hash_only_where_its_closure_reads_it(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/reboot.tl", "local record Reboot\n  value: integer\nend\nlocal reboot: Reboot = { value = 1 }\nreturn reboot\n"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  -- The call is spelled apart, so this module's own source reads none.
  local function sourced(text: string): string
    return (text:gsub("READ", 'Store.' .. 'meta("image_' .. 'hash")'))
  end
  assert(Fs.write(root .. "/suite/plain_test.tl", sourced([[
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local lib = require("suite.lib")

local function test_a_read_is_refused()
  local ok, trouble = pcall(function(): string? return READ end)
  assert(not ok, "a closure that reads no such row was answered")
  assert(tostring(trouble):find("is withheld from this test's store", 1, true), tostring(trouble))
end

local function test_a_seal_hands_the_marker_on(tmp: string)
  assert(lib.value == 1)
  assert(Store.seal({ "suite.lib" }, tmp .. "/sealed.db"))
  local db = assert(Sqlite.open(tmp .. "/sealed.db"))
  local rows = assert(db:rows("SELECT key || '=' || CAST(value AS TEXT) FROM meta ORDER BY key"))
  assert(db:close())
  local seen: mut {string} = {}
  for _, row in ipairs(rows) do seen[#seen + 1] = row:text(1) end
  local text = table.concat(seen, " ")
  assert(text:find("withheld_meta=image_hash", 1, true), text)
  assert(not text:find("image_hash=", 1, true), text)
end
]])))
  -- A module that declares `tool` runs on the tool's own database, not a sealed one.
  assert(Fs.write(root .. "/suite/tool_test.tl", sourced([[
local Store = require("cosmic.store")
local Test = require("cosmic.test")

Test.policy { profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_a_read_is_refused_unsealed()
  local ok, trouble = pcall(function(): string? return READ end)
  assert(not ok, "a closure that reads no such row was answered")
  assert(tostring(trouble):find("is withheld from this test's store", 1, true), tostring(trouble))
end
]])))
  assert(Fs.write(root .. "/suite/reads_test.tl", sourced([[
local Store = require("cosmic.store")
local reboot = require("internal.build.reboot")

local function test_reads()
  assert(reboot.value == 1)
  assert(READ ~= nil, "a closure that reads the row was not given it")
  assert(Store.meta("withheld_meta") == nil, "a store that holds the row withholds it")
end
]])))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("4 ran, 0 stood", 1, true), first)
  env["COSMIC_TEST_SANDBOX"] = "0"
  local bare = run(root, tmp .. "/bare.out", env, { "--all" }, true)
  assert(bare:find("4 ran", 1, true) ~= nil and not bare:find("FAIL", 1, true), bare)
  assert(not bare:find("; sandboxed", 1, true), "the run was sandboxed, so it checked nothing unsealed: " .. bare)
end

--- A processor of other features (stood in for by COSMIC_TEST_CPU_SALT) runs only the modules that
--- declare `cpu_features`: a verdict earned on the first stands, here as it does across CI's runners
--- of one image, for every test whose key holds no processor, and not for the one whose key does.
local function test_a_processor_of_other_features_runs_only_the_modules_that_declare_them(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/plain_test.tl", [[
local lib = require("suite.lib")

local function test_plain()
  assert(lib.value == 1)
end
]]))
  assert(Fs.write(root .. "/suite/declared_test.tl", [[
local lib = require("suite.lib")
local Test = require("cosmic.test")

Test.policy { cpu_features = true }

local function test_declared()
  assert(lib.value == 1)
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("2 ran, 0 stood", 1, true), first)
  local other: mut {string:string} = {}
  for name, value in pairs(env) do
    other[name] = value
  end
  other["COSMIC_TEST_CPU_SALT"] = "another processor"
  local elsewhere = run(root, tmp .. "/elsewhere.out", other)
  assert(elsewhere:find("1 ran, 1 stood", 1, true), "the processor moved the wrong keys: " .. elsewhere)
  local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db"))
  local rows = assert(db:rows(
    "SELECT group_concat(path, ' ') FROM (SELECT path FROM runs " ..
      "WHERE run_at_ns = (SELECT max(run_at_ns) FROM runs) ORDER BY path)"))
  assert(db:close())
  local ran = assert(rows[1]):text(1)
  assert(ran == "suite.declared_test", "ran on another processor: " .. ran)
end

--- A run of the project in `tmp` whose test modules are `modules` (path to source), held to the
--- processor check as cosmic's own tree is: the project holds a copy of the core's vector C, which
--- the check reads the functions of, and COSMIC_TEST_DISPATCH_CHECK stands in for the tree being
--- cosmic's own. Returns what the run printed, which may say a test failed. The test is skipped
--- where no worker could be sandboxed, and where the core compiles no kernel for a processor feature
--- (aarch64, whose core/vector.c has none to select). The workers of an `open` run are not sandboxed.
local function run_held_to_the_processor_check(tmp: string, modules: {string:string}, open?: boolean): string
  if assert(sys.uname()).machine ~= "x86_64" then
    Test.skip("core/vector.c compiles its kernels for a processor feature on x86_64 alone")
  end
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/core/vector.c", (assert(Fs.read("core/vector.c")))))
  for path, source in pairs(modules) do
    assert(Fs.write(root .. "/suite/" .. path, source))
  end
  local env: mut {string:string} = {}
  for name, value in pairs(environment(tmp .. "/cache/verdicts.db")) do
    env[name] = value
  end
  env["COSMIC_TEST_DISPATCH_CHECK"] = "1"
  if open == true then env["COSMIC_TEST_SANDBOX"] = "0" end
  local text = run(root, tmp .. "/held.out", env, nil, true)
  if open ~= true then skip_if_unsandboxed(text) end
  return text
end

--- A search of an int8 corpus, which scores each row through the kernel the processor chose.
local SEARCH <const> = [[
local Vector = require("cosmic.vector")

local function search(): integer
  local corpus = Vector.corpus(3, { storage = "int8" })
  corpus:add(1, Vector.pack({ 1, 0, 0 }))
  corpus:add(2, Vector.pack({ 0, 1, 0 }))
  local hits = assert(corpus:search(Vector.pack({ 0.9, 0.1, 0 }), 1))
  return assert(hits.ids[1])
end
]]

--- A module that does not declare `cpu_features` fails for a test that runs the int8 kernel the
--- processor chose, naming the function and the declaration; the same test in a module that does
--- declare it passes. The check is the runner's wiring of internal/build/dispatch_sites.tl to the lines a
--- worker ran.
local function test_a_module_without_cpu_features_fails_for_a_test_that_runs_a_vector_kernel(tmp: string)
  local text = run_held_to_the_processor_check(tmp, {
    ["undeclared_test.tl"] = SEARCH .. [[

local function test_searches()
  assert(search() == 1)
end
]],
    ["declared_test.tl"] = [[
local Test = require("cosmic.test")

Test.policy { cpu_features = true }

]] .. SEARCH .. [[

local function test_searches()
  assert(search() == 1)
end
]],
  })
  assert(text:find("FAIL  suite.undeclared_test test_searches", 1, true) ~= nil, text)
  assert(text:find("core/vector.c:", 1, true) ~= nil, text)
  assert(text:find("declare cpu_features = true in the module's Test.policy", 1, true) ~= nil, text)
  assert(text:find("1 of 2 tests failed", 1, true) ~= nil, text)
end

--- Code a module runs as it loads is held to it too: a search at the top level of a module without
--- `cpu_features` fails its test, though the test itself runs no kernel.
local function test_a_module_that_runs_a_vector_kernel_as_it_loads_fails_without_cpu_features(tmp: string)
  local text = run_held_to_the_processor_check(tmp, {
    ["loading_test.tl"] = SEARCH .. [[

local found = search()

local function test_found_at_load()
  assert(found == 1)
end
]],
  })
  assert(text:find("FAIL  suite.loading_test test_found_at_load", 1, true) ~= nil, text)
  assert(text:find("core/vector.c:", 1, true) ~= nil, text)
  assert(text:find("1 of 1 test failed", 1, true) ~= nil, text)
end

--- The lines a test hit are held to the C as it was when the run started: a file edited while the tests run, here by
--- the test that runs the kernel, has its functions on other lines, and the hits would be of none of them.
local function test_a_c_file_edited_while_the_tests_run_moves_no_hit(tmp: string)
  local text = run_held_to_the_processor_check(tmp, {
    ["editing_test.tl"] = [[
local Fs = require("cosmic.fs")
]] .. SEARCH .. [[

local function test_searches()
  assert(search() == 1)
  local path = "]] .. tmp .. [[/root/core/vector.c"
  local source = assert(Fs.read(path))
  assert(Fs.write(path, string.rep("\n", 5000) .. source))
end
]],
  }, true)
  assert(text:find("FAIL  suite.editing_test test_searches", 1, true) ~= nil, text)
  assert(text:find("core/vector.c:", 1, true) ~= nil, text)
  assert(assert(Fs.read(tmp .. "/root/core/vector.c")):sub(1, 5000) == string.rep("\n", 5000), "no edit was made")
end

--- A checked run (`--check-types`) stands on verdicts of its own and on none of an unchecked
--- run's, and the reverse, even for a test whose closure compiles to the same bytes in both modes
--- and reads no compiler (the key holds the mode by name, `checks`): the hooks of a checked worker
--- can change an outcome without changing a byte of the closure (the fuzz budget). A checked run
--- stands on its own earlier run.
local function test_a_checked_runs_verdicts_never_stand_for_an_unchecked_run(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/plain_test.tl", [[
local lib = require("suite.lib")

local function test_plain()
  assert(lib.value == 1)
end
]]))
  assert(Fs.write(root .. "/core/allocation_test.tl", [[
local lib = require("suite.lib")

local function test_reads()
  assert(lib.value == 1)
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  local checked = run(root, tmp .. "/checked.out", env, { "--check-types" })
  skip_if_unsandboxed(checked)
  assert(checked:find("2 ran, 0 stood", 1, true), checked)
  local function ran_last(): string
    local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db"))
    local rows = assert(db:rows(
      "SELECT group_concat(path, ' ') FROM (SELECT path FROM runs " ..
        "WHERE run_at_ns = (SELECT max(run_at_ns) FROM runs) ORDER BY path)"))
    assert(db:close())
    return Array.at(rows, 1):text(1)
  end
  local plain = run(root, tmp .. "/plain.out", env)
  assert(plain:find("2 ran, 0 stood", 1, true), "a checked pass stood for an unchecked run: " .. plain)
  assert(ran_last() == "core.allocation_test suite.plain_test",
    "ran: " .. ran_last())
  local again = run(root, tmp .. "/checked-again.out", env, { "--check-types" })
  assert(again:find("0 ran, 2 stood", 1, true), "a checked run did not stand on its own pass: " .. again)
end

--- An edit to the hooks of a checked run moves the keys of a checked run and no others: the checks part holds the
--- harness digest of internal.build.test_worker, which COSMIC_TEST_HOOKS_SALT stands in for in a project. A checked
--- verdict does not stand across it, and an unchecked run's does.
local function test_an_edit_to_the_hooks_moves_a_checked_key_and_no_other(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/plain_test.tl", [[
local lib = require("suite.lib")

local function test_plain()
  assert(lib.value == 1)
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env, { "--check-types" })
  skip_if_unsandboxed(first)
  assert(first:find("1 ran, 0 stood", 1, true), first)
  local plain = run(root, tmp .. "/plain.out", env)
  assert(plain:find("1 ran, 0 stood", 1, true), plain)
  local edited: mut {string:string} = {}
  for name, value in pairs(env) do
    edited[name] = value
  end
  edited["COSMIC_TEST_HOOKS_SALT"] = "an edit to internal/build/test_worker.tl"
  local checked = run(root, tmp .. "/checked.out", edited, { "--check-types" })
  assert(checked:find("1 ran, 0 stood", 1, true), "an edit to the hooks left a checked verdict standing: " .. checked)
  local unchecked = run(root, tmp .. "/unchecked.out", edited)
  assert(unchecked:find("0 ran, 1 stood", 1, true), "an edit to the hooks moved an unchecked key: " .. unchecked)
  local back = run(root, tmp .. "/back.out", env, { "--check-types" })
  assert(back:find("0 ran, 1 stood", 1, true), "the checked verdict of the unedited hooks was lost: " .. back)
end

--- A module that declares `store` is given the whole projection at o/cosmic.db, and a checked run gives it the one the
--- run was compiled into, `cosmic.checked.db`. Its checked verdict is keyed by that file and not the tree's: a
--- second checked run stands on it, an unchecked run does not, and an edit to the module runs it again.
local function test_a_store_module_stands_on_its_checked_projection(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  local lib = "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"
  assert(Fs.write(root .. "/suite/lib.tl", lib))
  local text = [[
local Test = require("cosmic.test")
local lib = require("suite.lib")

Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local function test_store()
  assert(lib.value == 1)
end
]]
  assert(Fs.write(root .. "/suite/store_test.tl", text))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env, { "--check-types" })
  skip_if_unsandboxed(first)
  assert(first:find("1 ran, 0 stood", 1, true), first)
  local plain = run(root, tmp .. "/plain.out", env)
  assert(plain:find("1 ran, 0 stood", 1, true), "a checked verdict stood for an unchecked run: " .. plain)
  -- The tree's own projection is as the unchecked run left it; a module outside the closure, which moves the
  -- graph key of nothing, rewrites only the checked projection the next checked run is given. The store module's
  -- worker reads that file, so its key must follow it and not the tree's.
  local stood = run(root, tmp .. "/stood.out", env, { "--check-types" })
  assert(stood:find("0 ran, 1 stood", 1, true), "an unchecked run in between moved a checked key: " .. stood)
  assert(Fs.write(root .. "/suite/elsewhere.tl", "local record Elsewhere\n  value: integer\nend\nlocal e: Elsewhere = { value = 2 }\nreturn e\n"))
  local moved = run(root, tmp .. "/moved.out", env, { "--check-types" })
  assert(moved:find("1 ran, 0 stood", 1, true),
    "only the checked projection moved, and the store module's checked verdict stood: " .. moved)
  assert(Fs.write(root .. "/suite/lib.tl", lib .. "-- edited\n"))
  local edited = run(root, tmp .. "/edited.out", env, { "--check-types" })
  assert(edited:find("1 ran, 0 stood", 1, true), "an edit to the closure left the checked verdict standing: " .. edited)
end

--- A test whose module does not declare `store` is given the store of
--- its import closure at o/cosmic.db (internal/build/closure_store.tl's `write`), in
--- the projection's place: it holds none of the tree's modules outside
--- the closure, which a `require` is refused anyway, and its verdict
--- stands across an edit to one of them -- which rewrites the projection
--- -- and across a module added, which a `require` is refused too; while
--- one to a module of the closure runs it again. A store no module names
--- any longer is taken out.
local function test_a_test_is_given_the_store_of_its_closure_alone(tmp: string)
  local root = tmp .. "/root"
  -- The closures' stores, less the store of no module the census names
  -- (internal/build/test_key.tl's `base_name`).
  local function closure_stores(): {string}
    local out: mut {string} = {}
    local listed: {string} = assert(Fs.list(support.build_dir(root) .. "/stores"))
    for _, name in ipairs(listed) do
      if name:sub(1, 5) ~= "base-" then out[#out + 1] = name end
    end
    return out
  end
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/other.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/closed_test.tl", [[
local Env = require("cosmic.env")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local lib = require("suite.lib")

Test.policy { env = { "ADDED" } }

local function test_closed()
  assert(lib.value == 1)
  local lib_bytes, _ = Store.bytecode("suite.lib")
  assert(lib_bytes ~= nil, "the closure is not in the store")
  local bytes, _ = Store.bytecode("suite.other")
  assert(bytes == nil, "a module outside the closure is in the store")
  if Env.get("ADDED") == "1" then
    local added, _ = Store.bytecode("suite.added")
    assert(added == nil, "a module added outside the closure is in the store")
  end
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  -- Unchecked: where no worker can be sandboxed, the run is
  -- unsandboxed, its worker attaches the whole projection, and the
  -- test fails -- [`skip_if_unsandboxed`] then ends this one.
  local first = run(root, tmp .. "/first.out", env, nil, true)
  skip_if_unsandboxed(first)
  assert(first:find("test: %d+ tests? passed in ") and first:find("1 ran, 0 stood", 1, true), first)
  local projection = assert(Fs.read(support.build_dir(root) .. "/cosmic.db"))
  local stores = closure_stores()
  assert(#stores == 1, table.concat(stores, " "))
  -- Outside the closure: the projection moves, the verdict stands.
  assert(Fs.write(root .. "/suite/other.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 2 }\nreturn lib\n"))
  local outside = run(root, tmp .. "/outside.out", env)
  assert(outside:find("0 ran, 1 stood", 1, true), outside)
  assert(assert(Fs.read(support.build_dir(root) .. "/cosmic.db")) ~= projection, "the projection did not move")
  -- A module added: it stands, on the same store; told to look, it
  -- finds the new module not in it.
  assert(Fs.write(root .. "/suite/added.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 3 }\nreturn lib\n"))
  local added = run(root, tmp .. "/added.out", env)
  assert(added:find("0 ran, 1 stood", 1, true), added)
  assert(#closure_stores() == 1)
  env["ADDED"] = "1"
  local looked = run(root, tmp .. "/looked.out", env)
  assert(looked:find("1 ran, 0 stood", 1, true), looked)
  env["ADDED"] = nil
  -- Inside it: it runs again, given a store of its own, and the one
  -- before is taken out.
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nlocal _ = lib.value + 1\nreturn lib\n"))
  local inside = run(root, tmp .. "/inside.out", env)
  assert(inside:find("1 ran, 0 stood", 1, true), inside)
  local now = closure_stores()
  assert(#now == 1 and now[1] ~= stores[1], table.concat(now, " "))
end

--- A test is keyed by the bytes of the store of its closure, not by
--- where the store is: an edit to the code that writes it -- stood in
--- for by COSMIC_TEST_STORE_SALT, which moves every store's address, as
--- a comment in internal/build/schema.tl does -- or to the core that runs it
--- writes each store again, at its new address, and every test stands
--- on it; an edit to a module of a closure that changes what it does
--- (a comment moves nothing of the pure store), which moves its store's
--- bytes, runs its tests again. And a
--- checkout of the same content that has no store stands on the
--- verdicts another reached without writing one: the digest of each
--- store's bytes is kept by its address beside them.
local function test_a_store_is_keyed_by_its_bytes_not_its_address(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("3 ran, 0 stood", 1, true), first)
  env["COSMIC_TEST_STORE_SALT"] = "another writer"
  local rewritten = run(root, tmp .. "/rewritten.out", env)
  assert(rewritten:find("0 ran, 3 stood", 1, true) and
      rewritten:find("3 closure stores written", 1, true), rewritten)
  -- So does the core that runs that code -- SQLite, and its bindings --
  -- stood in for by COSMIC_TEST_STORE_RUNTIME.
  env["COSMIC_TEST_STORE_RUNTIME"] = "another core"
  local recored = run(root, tmp .. "/recored.out", env)
  assert(recored:find("0 ran, 3 stood", 1, true) and
      recored:find("3 closure stores written", 1, true), recored)
  assert(Fs.write(root .. "/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nlocal _ = lib.value + 1\nreturn lib\n"))
  local edited = run(root, tmp .. "/edited.out", env)
  assert(edited:find("1 ran, 2 stood", 1, true), edited)
  checkout(tmp .. "/second")
  assert(Fs.write(tmp .. "/second/suite/lib.tl", "local record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nlocal _ = lib.value + 1\nreturn lib\n"))
  local second = run(tmp .. "/second", tmp .. "/second.out", env)
  assert(second:find("0 ran, 3 stood", 1, true) ~= nil and
      not second:find("closure store", 1, true), second)
  local stores, _ = Fs.list(support.build_dir(tmp .. "/second") .. "/stores")
  assert(stores == nil or #stores == 0, "a checkout that stood wrote a store")
end

--- A sandboxed run gives a test the pure store ([`internal.build.closure_store`]), so it
--- keys a test by what its worker can observe of its closure: a comment
--- or a blank line in an imported module runs only the test that declares
--- `store_text`, which is given the text, and an edit to what the module
--- does runs every test that imports it.
local function test_a_pure_store_run_stands_on_a_comment_in_an_import(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  assert(Fs.write(root .. "/suite/text_test.tl", [[
local lib = require("suite.lib")
local Test = require("cosmic.test")

Test.policy { store_text = true }

local function test_text()
  assert(lib.value > 0)
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("4 ran, 0 stood", 1, true), first)
  assert(Fs.write(root .. "/suite/lib.tl",
    "-- a note\n\nlocal record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  local noted = run(root, tmp .. "/noted.out", env)
  assert(noted:find("1 ran, 3 stood", 1, true), noted)
  assert(Fs.write(root .. "/suite/lib.tl",
    "-- a note\n\nlocal record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 2 }\nreturn lib\n"))
  local changed = run(root, tmp .. "/changed.out", env)
  assert(changed:find("2 ran, 2 stood", 1, true), changed)
end

--- A sandboxed test given the pure store credits the lines of the module it imports: the store's chunk of it numbers
--- each instruction ([`internal.build.lua_tail`]'s `numbered`), which the run places at the module's lines in its text. A comment
--- above them moves no key, so the verdict stands, and its row, which keeps the instructions' numbers, is placed at the
--- lines of the text with the comment: every line the test ran is credited again, at the line it moved to, and the
--- figure is whole.
local function test_a_pure_store_run_credits_an_imports_lines_where_a_comment_moved_them(tmp: string)
  local _, said, root = seeded(tmp)
  local function lib_lines(): {string}
    local db = assert(Sqlite.open(support.build_dir(root) .. "/build.db"))
    local rows = assert(db:rows("SELECT line FROM coverage WHERE path = 'suite.lib' AND hit > 0 " ..
        "AND ran_at_ns = (SELECT max(ran_at_ns) FROM coverage) ORDER BY line"))
    local all = assert(db:rows("SELECT count(*) FROM coverage WHERE path = 'suite.lib' " ..
        "AND ran_at_ns = (SELECT max(ran_at_ns) FROM coverage)"))
    assert(db:close())
    local out: mut {string} = {}
    for _, row in ipairs(rows) do
      out[#out + 1] = assert(row:as_text(1), "a line is NULL")
    end
    assert(#out > 0 and #out == support.nth(all, 1):integer(1),
      "the import's lines the test ran are not all credited: " .. table.concat(out, ",") .. " of " ..
        tostring(support.nth(all, 1):integer(1)))
    return out
  end
  local first = lib_lines()
  assert(Fs.write(root .. "/suite/lib.tl",
    "-- a note\n\nlocal record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  local stood = said("0 ran, 3 stood")
  assert(stood:find("partial", 1, true) == nil, stood)
  local moved = lib_lines()
  -- The note and the blank line beneath it move every line two down.
  local shifted: mut {string} = {}
  for index, line in ipairs(first) do
    shifted[index] = tostring((math.tointeger(tonumber(line)) or 0) + 2)
  end
  assert(table.concat(moved, ",") == table.concat(shifted, ","),
    "the lines credited are not those of the text with the comment: " .. table.concat(first, ",") .. " then " ..
      table.concat(moved, ","))
end

--- A test whose closure holds a module that declares it reads any text (requires [`internal.build.reads.all`]) is given the store
--- of its closure with its text and keyed by its bytes, as one that declares `store_text` is: a comment in that module
--- runs it, where a comment in a module it imports only for what it does runs nothing.
local function test_a_test_importing_a_reader_of_all_text_is_not_given_the_pure_store(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  assert(Fs.mkdirs(root .. "/internal/build/reads"))
  assert(Fs.write(root .. "/internal/build/reads/all.tl", "--- @public\nlocal record all\nend\nlocal declared: all = {}\nreturn declared\n"))
  assert(Fs.write(root .. "/suite/reader.tl", 'local _ = require("internal.build.reads.all")\nlocal record Reader\nend\nreturn Reader\n'))
  assert(Fs.write(root .. "/suite/reader_test.tl", [[
local Reader = require("suite.reader")

local function test_reader()
  assert(type(Reader) == "table")
end
]]))
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  assert(first:find("4 ran, 0 stood", 1, true), first)
  assert(Fs.write(root .. "/suite/lib.tl",
    "-- a note\n\nlocal record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  local imported = run(root, tmp .. "/imported.out", env)
  assert(imported:find("0 ran, 4 stood", 1, true), imported)
  assert(Fs.write(root .. "/suite/reader.tl",
    '-- a note\nlocal _ = require("internal.build.reads.all")\nlocal record Reader\nend\nreturn Reader\n'))
  local noted = run(root, tmp .. "/noted.out", env)
  assert(noted:find("1 ran, 3 stood", 1, true), noted)
end

--- The pure store is held for a sandboxed worker alone: an unsandboxed worker reads the
--- real tree, so a comment in an imported module still runs the tests that import it.
local function test_a_pure_store_is_not_held_for_an_unsandboxed_run(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  env["COSMIC_TEST_SANDBOX"] = "0"
  local first = run(root, tmp .. "/first.out", env)
  assert(first:find("3 ran, 0 stood", 1, true), first)
  assert(Fs.write(root .. "/suite/lib.tl",
    "-- a note\n\nlocal record Lib\n  value: integer\nend\nlocal lib: Lib = { value = 1 }\nreturn lib\n"))
  local noted = run(root, tmp .. "/noted.out", env)
  assert(noted:find("1 ran, 2 stood", 1, true), noted)
end

--- A digest kept of a store's address that its bytes, here or written
--- again, do not match is an error of the run, never a key a verdict is
--- kept under: a test that runs is keyed again by the store it was
--- given, and the store is kept aside for a report.
local function test_a_store_whose_bytes_differ_from_its_kept_digest_fails_the_run(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  local function forge()
    local db = assert(Sqlite.open(tmp .. "/cache/verdicts.db", { writable = true }))
    assert(db:exec("UPDATE stores_v1 SET digest = 'not the digest of its bytes'"))
    assert(db:close())
  end
  -- Where the stores are here, as they were written: each is held to
  -- what the shared verdicts keep of its address. The run keeps its own
  -- digests in their place, and says so.
  forge()
  local here = run(root, tmp .. "/here.out", env, nil, true)
  assert(here:find("must follow from its address alone", 1, true) and
      here:find("the shared verdicts at", 1, true) and here:find("The next run keeps", 1, true) and
      here:find("test: %d+ of %d+ tests? failed"), here)
  -- Where they are not: the checkout takes the digests kept, and its
  -- tests, given stores that are not those bytes, are keyed again.
  forge()
  checkout(tmp .. "/second")
  local second = run(tmp .. "/second", tmp .. "/second.out", env, { "--all" }, true)
  assert(second:find("must follow from its address alone", 1, true) and
      second:find("test: %d+ of %d+ tests? failed"), second)
  local kept_aside = false
  local listed_names, _ = Fs.list(support.build_dir(tmp .. "/second") .. "/stores")
  for _, entry in ipairs(listed_names or {}) do
    if entry:match("%.mismatch%.db$") then kept_aside = true end
  end
  assert(kept_aside, "the store whose bytes differ was not kept aside")
end

--- A run that writes no store writes one again, aside, and holds it to
--- the store it keyed its tests by: a store here whose bytes no write of
--- its address makes, though the shared verdicts agree with it, is an
--- error of the run, naming both.
local function test_a_run_that_writes_no_store_checks_one(tmp: string)
  local root = tmp .. "/root"
  checkout(root)
  local env = environment(tmp .. "/cache/verdicts.db")
  local first = run(root, tmp .. "/first.out", env)
  skip_if_unsandboxed(first)
  -- Every store, and what the shared verdicts keep of it, made to agree
  -- on bytes no write makes.
  local db = assert(Sqlite.open(tmp .. "/cache/verdicts.db", { writable = true }))
  local listed: {string} = assert(Fs.list(support.build_dir(root) .. "/stores"))
  for _, entry in ipairs(listed) do
    local address = entry:match("^base%-(%x+)%.db$") or entry:match("^(%x+)%.db$")
    if address ~= nil then
      local path = support.build_dir(root) .. "/stores/" .. entry
      local data = assert(Fs.read(path)) .. "tampered"
      assert(Fs.write(path, data))
      assert(db:run("UPDATE stores_v1 SET digest = ?1 WHERE address = ?2",
        { { text = Hash.hex_sha256(data) }, { text = address } }))
    end
  end
  assert(db:close())
  local checked = run(root, tmp .. "/checked.out", env, nil, true)
  assert(checked:find("must follow from its address alone", 1, true) ~= nil and
      checked:find("%.db has %x+") ~= nil and checked:find("test: %d+ of %d+ tests? failed") ~= nil, checked)
end

--- A module of a project whose functions say what the database a worker runs on holds: whether it has a module, and how
--- many rows a table of data has. It reads that file itself, since a closure that requires [`cosmic.store`] is given the
--- whole library; and through the descriptor the worker's core has it open on, since a sandbox may give no such path.
local held_module = [[
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

local record held
end

local function count(sql: string, value: string): integer
  local relaunch = assert(Proc.relaunch())
  assert(relaunch.database ~= nil, "this worker runs on no sealed database")
  local _, fd = next(relaunch.fds)
  local parts: mut {string} = {}
  local offset = 0
  while true do
    local part = assert(sys.pread(assert(fd), 1 << 20, offset))
    if part == "" then break end
    parts[#parts + 1] = part
    offset = offset + #part
  end
  local copy = assert(Fs.mkdtemp("held-")) .. "/held.db"
  assert(Fs.write(copy, table.concat(parts)))
  local db = assert(Sqlite.open(copy))
  local row = assert(db:one(sql, { { text = value } }))
  assert(db:close())
  return row:integer(1)
end

function held.module(name: string): boolean
  return count("SELECT count(*) FROM modules WHERE path = ?1", name) == 1
end

function held.rows(name: string): integer
  return count("SELECT count(*) FROM " .. name .. " WHERE ?1 <> ''", name)
end

return held
]]

--- In a project's tree a sandboxed worker is given only the modules of the standard library that its closure requires,
--- directly or not, and those the library reaches by name alone. One that may reach any of them is given them all: one
--- whose module declares `lua` or `nests`, that is not sandboxed, or that requires a module of the project that
--- requires [`cosmic.store`].
local function test_a_projects_worker_is_given_the_library_its_closure_requires(tmp: string)
  local relaunched, _ = Proc.relaunch()
  if relaunched == nil or relaunched.argv[2] ~= "--artifact" then
    Test.skip("this program is no portable artifact, so its workers run on no sealed database", "relaunch")
  end
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/held.tl", held_module))
  assert(Fs.write(root .. "/suite/lib.tl",
    "local Json = require(\"cosmic.json\")\nlocal record Lib\n  one: string\nend\n" ..
      "local lib: Lib = { one = assert(Json.encode({ 1 })) }\nreturn lib\n"))
  assert(Fs.write(root .. "/suite/narrow_test.tl", [[
local Child = require("cosmic.child")
local held = require("suite.held")
local lib = require("suite.lib")

local function test_what_the_closure_requires_is_given()
  assert(lib.one == "[1]" and Child.FOREVER ~= 0, lib.one)
  for _, name in ipairs({ "cosmic.json", "cosmic.child", "internal.cosmic.relay_main", "cosmic.errors", "cosmic.removed" }) do
    assert(held.module(name), name .. " is not given")
  end
  assert(not held.module("cosmic.zip"), "a module nothing requires is given")
end
]]))
  -- The program's CA roots go with what verifies by them, with no module of HTTP there.
  assert(Fs.write(root .. "/suite/tls_test.tl", [[
local Tls = require("cosmic.tls")
local held = require("suite.held")

local function test_a_client_has_the_roots()
  local _ = assert(Tls.client())
  assert(not held.module("cosmic.http"), "the closure of cosmic.tls is another than this test is of")
  assert(held.rows("ca_roots") > 100 and held.rows("ca_revoked") > 0, "the roots given to a client are not all")
end
]]))
  assert(Fs.write(root .. "/suite/zones.tl",
    "local Store = require(\"cosmic.store\")\nlocal record zones\nend\n" ..
      "function zones.tokyo(): boolean\n  return Store.zoneinfo(\"Asia/Tokyo\") ~= nil\nend\nreturn zones\n"))
  local plain = "local held = require(\"suite.held\")\n\nlocal function test_the_library_is_given()\n" ..
    "  assert(held.module(\"cosmic.zip\") and held.rows(\"zoneinfo\") > 0 and held.rows(\"web_assets\") > 0)\nend\n"
  local policy = "local Test = require(\"cosmic.test\")\n\nTest.policy { %s }\n"
  local whole: {string:string} = {
    lua = policy:format("profiles = { \"cosmic\" }") .. plain,
    nests = policy:format("grants = { { calls = \"nest\" } }") .. plain,
    store = "local zones = require(\"suite.zones\")\n" .. plain .. "\nlocal function test_a_zone_is_read_by_name()\n" ..
      "  assert(zones.tokyo())\nend\n",
  }
  for name, source in pairs(whole) do
    assert(Fs.write(root .. "/suite/" .. name .. "_test.tl", source))
  end
  local env = environment(tmp .. "/cache/verdicts.db")
  local text = run(root, tmp .. "/first.out", env, nil, true)
  skip_if_unsandboxed(text)
  assert(text:find("6 ran, 0 stood", 1, true) and text:find("6 tests passed", 1, true), text)
  env["COSMIC_TEST_SANDBOX"] = "0"
  assert(Fs.write(root .. "/suite/narrow_test.tl", plain))
  local unsandboxed = run(root, tmp .. "/unsandboxed.out", env, { "suite/narrow_test.tl" })
  assert(unsandboxed:find("1 test passed", 1, true), unsandboxed)
end

--- A worker's start refused for memory is no test's failure: its tests are put back and each runs once, a module's
--- that share a worker and a lone one alike, by fewer workers. Refused with no worker running, the run stops on an
--- infrastructure error, and the tests it did not start are counted. No refused start leaves its directory.
local function test_a_start_refused_for_memory_is_put_back_and_fails_no_test(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(tmp .. "/dirs"))
  assert(Fs.write(root .. "/suite/four_test.tl", "local function test_a() assert(true) end\n" ..
      "local function test_b() assert(true) end\nlocal function test_c() assert(true) end\n" ..
      "local function test_d() assert(true) end\n"))
  assert(Fs.write(root .. "/suite/lone_test.tl", "local function test_alone() assert(true) end\n"))
  local env = environment(tmp .. "/cache/verdicts.db")
  env["TMPDIR"] = tmp .. "/dirs"
  -- Three jobs start two workers for the four tests, two tests each, and then the lone test's.
  local words = { "--all", "--jobs", "3" }
  for _, refused in ipairs({ "2-2", "3-3" }) do
    env["COSMIC_TEST_REFUSED_STARTS"] = refused
    local text = run(root, tmp .. "/" .. refused .. ".out", env, words, true)
    skip_if_unsandboxed(text)
    assert(text:find("1 worker's start refused for memory and put back", 1, true), text)
    assert(text:find("4 tests ran in copies of 2 workers", 1, true), text)
    assert(text:find("5 tests passed in 2 modules; 5 ran", 1, true), text)
  end
  env["COSMIC_TEST_REFUSED_STARTS"] = "1-9"
  local stopped = run(root, tmp .. "/stopped.out", env, words, true)
  assert(stopped:find("its worker could not start, with no other running: Out of memory", 1, true), stopped)
  assert(stopped:find("1 infrastructure error", 1, true) and
      stopped:find("5 not run after a worker's start was refused for memory", 1, true), stopped)
  local left = assert(Fs.list(tmp .. "/dirs"))
  assert(#left == 0, "left behind: " .. tostring(#left) .. " in " .. tmp .. "/dirs")
end
