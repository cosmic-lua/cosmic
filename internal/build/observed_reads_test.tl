--- A test that runs this program is told what the processes it starts read of the program's own modules
--- (core/coverage.c's `observed_path`), with what its worker read itself, in its report
--- ([`worker.Report`]'s `child_loads`): each module read by name, or why one read every module. A worker started by
--- hand, as `cosmic test` starts one, on a test of this file says so.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Fs = require("cosmic.fs")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local LibraryNames = require("internal.cosmic.library_names")
local process = require("internal.cosmic.process")
local build_paths = require("internal.build.paths")
local status_of = require("internal.build.fork_fixture").status_of
local test_inputs = require("internal.build.test_inputs")
local worker = require("internal.build.test_worker")

--- The program itself, which it starts as a worker, and which that worker's test starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "/bin/sh", letters = "r" }, { path = "o/bin", letters = "rx" } } }

--- What a worker of this file is to have read of its policy, as the runner hands it over: the policy above.
local function needs(): string
  local stands = assert(Test.needs_of({ profiles = { "cosmic" },
    grants = { { path = "/bin/sh", letters = "r" }, { path = "o/bin", letters = "rx" } } }))
  return test_inputs.canonical(test_inputs.as_declared(stands))
end

--- What a worker started by hand on this file's `test` reports, with `children` its directory for what the
--- processes its test starts tell.
local function report_of(tmp: string, test: string): worker.Report
  local root = assert(Fs.absolute("."))
  assert(Fs.mkdirs(tmp .. "/tmp"))
  local started = Test.cosmic({ "test", "--worker", root, "internal.build.observed_reads_test",
    test, tmp .. "/tmp", tmp .. "/children", needs(), "--store", build_paths.resolve(root).projection }, {
      cwd = root, stdin = "null", stdout = "capture", stderr = "stdout",
      fds = { [worker.report_fd] = "capture" }, timeout_ns = Clock.seconds(60),
    })
  local result = assert(Child.run(started.argv, started.options))
  local sent = result.captured[worker.report_fd]
  assert(sent ~= nil, tostring(result.stdout))
  local report = worker.decode(sent)
  assert(report ~= nil, tostring(result.stdout))
  assert(report.passed, report.message .. "\n" .. tostring(result.stdout))
  return report
end

--- Starts this program on a script that requires one module of it, which it reads by name, as checking the script
--- reads the stubs it names.
local function test_starts_one_that_reads_cbor()
  local started = Test.cosmic({ "-e", "local Cbor = require('cosmic.cbor') assert(Cbor.encode(Cbor.integer(1)) == '\\1')" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- Starts this program on a script that reads every module's source, as a scan of the modules does.
local function test_starts_one_that_reads_every_module()
  local started = Test.cosmic({ "-e", [[
local Store = require("cosmic.store")
local databases = Store.databases()
local binary = assert(databases[#databases])
assert(binary:rows("SELECT path, length(source) FROM modules"))
]] }, { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- Starts this program on a script that reads a module and is then killed, as a process a test stops is.
local function test_starts_one_that_is_killed()
  local started = Test.cosmic({ "-e",
    "local Cbor = require('cosmic.cbor') local sys = require('cosmic.sys') " ..
      "assert(Cbor.encode(Cbor.integer(1)) == '\\1') local _, _, _ = sys.kill(sys.getpid(), sys.SIGKILL)" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code ~= 0, tostring(result.stdout))
end

--- Starts this program on a script that holds itself from every file but the program's, and then reads a module.
local function test_starts_one_that_holds_itself()
  local started = Test.cosmic({ "-e", "local Sandbox = require('cosmic.sandbox') " ..
      "local held, why = Sandbox.restrict({ grants = {} }) assert(held, tostring(why)) " ..
      "local Cbor = require('cosmic.cbor') assert(Cbor.encode(Cbor.integer(1)) == '\\1')" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- Starts this program held from every file but its own, on a script that reads a module. It sees no descriptor of the
--- file it tells its reads in.
local function test_starts_one_that_is_held()
  local started = Test.cosmic({ "-e", "local sys = require('cosmic.sys') assert(not sys.fstat(3), 'it was left a descriptor') " ..
      "local Cbor = require('cosmic.cbor') assert(Cbor.encode(Cbor.integer(1)) == '\\1')" },
    { policy = { grants = {} }, stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- Starts this program on a script that closes every descriptor it can, and then reads a module.
local function test_starts_one_that_closes_its_descriptors()
  local started = Test.cosmic({ "-e", "local sys = require('cosmic.sys') " ..
      "for fd = 3, 300 do local _, _ = pcall(sys.close, fd) end " ..
      "local Cbor = require('cosmic.cbor') assert(Cbor.encode(Cbor.integer(1)) == '\\1')" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- A process tells each read as it makes it: one that is killed, is held or holds itself from its files,
--- or closes its descriptors has told its test all it read.
local function test_a_process_tells_its_reads_however_it_ends(tmp: string)
  for _, test in ipairs({ "test_starts_one_that_is_killed", "test_starts_one_that_is_held", "test_starts_one_that_holds_itself",
      "test_starts_one_that_closes_its_descriptors", "test_starts_one_killed_after_a_failed_exec" }) do
    local loads = assert(report_of(tmp .. "/" .. test, test).child_loads, test .. ": nothing was told")
    assert(loads.all == "", test .. ": " .. loads.all)
    local read = false
    for _, name in ipairs(loads.modules) do
      read = read or name == "cosmic.cbor"
    end
    assert(read, test .. ": cosmic.cbor is not among what was read: " .. table.concat(loads.modules, ", "))
  end
end

--- Starts `cosmic test` in a project whose one test kills that run: the run took nothing its worker read into its own
--- account.
local function test_starts_a_test_run_that_is_killed(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/kills_test.tl", [[
local sys = require("cosmic.sys")
local function test_kills_its_run()
  local _, _, _ = sys.kill(sys.getppid(), sys.SIGKILL)
  assert(true)
end
]]))
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  local started = Test.cosmic({ "test", "--jobs", "1", "kills_test.tl" },
    { cwd = root, env = env, stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.signal == sys.SIGKILL, tostring(result.stdout))
end

--- Starts a shell, which tells nothing of what it reads or starts.
local function test_starts_a_shell()
  local result = assert(Child.run({ "/bin/sh", "-c", ":" }, { timeout_ns = Clock.seconds(30) }))
  assert(result.code == 0, "the shell failed")
end

--- Starts a shell that replaces itself with this program, given no directory to tell its reads in.
local function test_starts_one_through_a_shell_that_drops_the_directory()
  local started = Test.cosmic({ "-e", "return 0" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run({ "/bin/sh", "-c", "unset COSMIC_COVERAGE_CHILDREN; exec \"$@\"", "sh",
    table.unpack(started.argv) }, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- Starts a program that is not there.
local function test_starts_nothing()
  for _, program in ipairs({ "/nowhere/at/all", "no-such-program" }) do
    local result, _ = Child.run({ program }, { timeout_ns = Clock.seconds(30) })
    assert(result == nil, "a program that is not there started")
  end
end

--- Runs `cosmic test` on a project whose one test reads the program's file, which its worker alone does. Its
--- workers run unsandboxed, since this test's own sandbox nests none.
local function test_runs_tests_that_read_the_program(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/reads_test.tl", [[
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
Test.policy { profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }
local function test_reads_the_program_file()
  assert(Fs.read(assert(Proc.executable())))
end
]]))
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  local started = Test.cosmic({ "test", "--jobs", "1", "reads_test.tl" },
    { cwd = root, env = env, stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- What the workers of a `cosmic test` a test starts read is told as that run's own.
local function test_a_test_run_tells_what_its_workers_read(tmp: string)
  local loads = assert(report_of(tmp, "test_runs_tests_that_read_the_program").child_loads)
  assert(loads.all:find("the worker: it opened the program's file", 1, true) ~= nil,
    "a nested worker's read was not told: " .. loads.all)
end

--- Runs `ended` in a copy of this process (a fork), and waits for it.
local function copied(ended: function())
  local pid, why = process.fork(false)
  if pid == 0 then
    ended()
    sys.exit(0)
  end
  assert(pid ~= nil, why)
  local _ = status_of(pid)
end

--- Copies this process, the copy reading nothing more before it exits.
local function test_starts_a_copy()
  copied(function() end)
  assert(true)
end

--- Copies this process, the copy killed.
local function test_starts_a_copy_that_is_killed()
  copied(function()
    local _, _, _ = sys.kill(sys.getpid(), sys.SIGKILL)
  end)
  assert(true)
end

--- The directory the worker of a test handed `tmp` gathers its processes' reports in ([`report_of`]).
local function gathered(tmp: string): string
  return Fs.dirname(tmp) .. "/children"
end

--- Starts this program while the directory it is to tell its reads in is not there.
local function test_starts_one_with_nowhere_to_tell(tmp: string)
  local directory = gathered(tmp)
  assert(Fs.remove_tree(directory))
  test_starts_one_that_reads_cbor()
  assert(Fs.mkdirs(directory))
end

--- Starts this program where it tells its reads in another directory than its worker gathers.
local function test_starts_one_that_tells_elsewhere(tmp: string)
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  Coverage.children(tmp .. "/elsewhere")
  test_starts_one_that_reads_cbor()
end

--- Leaves a report its worker cannot read: a directory of a report's name.
local function test_leaves_a_report_that_cannot_be_read(tmp: string)
  assert(Fs.mkdirs(gathered(tmp) .. "/1.0.loads.unread"))
end

--- Starts this program on a script that tries to become this program with an argument no exec takes, reads a module
--- more, and is killed.
local function test_starts_one_killed_after_a_failed_exec()
  local started = Test.cosmic({ "-e", "local sys = require('cosmic.sys') " ..
      "local own = assert(require('cosmic.proc').executable()) " ..
      "assert(not sys.execve(own, { own, ('x'):rep(4000000) }, {})) local Cbor = require('cosmic.cbor') " ..
      "assert(Cbor.encode(Cbor.integer(1)) == '\\1') local _, _, _ = sys.kill(sys.getpid(), sys.SIGKILL)" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.signal == sys.SIGKILL, tostring(result.stdout))
end

--- A copy of a process, killed or not, tells what it read as a process of its own does. A `cosmic test` that is
--- killed, a process with nowhere to tell or that tells elsewhere, and a report that cannot be read are each a read of
--- every module.
local function test_what_cannot_be_told_is_a_read_of_every_module(tmp: string)
  local cases: {{string}} = {
    { "test_starts_a_copy", "" },
    { "test_starts_a_copy_that_is_killed", "" },
    { "test_starts_a_test_run_that_is_killed", "a process's report of its reads was cut short" },
    { "test_starts_one_with_nowhere_to_tell", "the worker: a process it started had no file to tell its reads in" },
    { "test_starts_one_that_tells_elsewhere",
      "the worker: it had its processes tell their reads in another directory than it gathers" },
    { "test_leaves_a_report_that_cannot_be_read", "a process's report of its reads was cut short" },
  }
  for _, case in ipairs(cases) do
    local test, wanted = assert(case[1]), assert(case[2])
    local loads = assert(report_of(tmp .. "/" .. test, test).child_loads)
    assert(loads.all == wanted, test .. ": " .. loads.all)
    if wanted == "" then assert(loads.processes == 1, "the copy told nothing") end
  end
end

--- Another program tells nothing, whatever it reads of this one or starts, so starting one is a read of every
--- module.
local function test_another_program_is_a_read_of_every_module(tmp: string)
  local tests = { "test_starts_a_shell", "test_starts_one_through_a_shell_that_drops_the_directory" }
  for index, test in ipairs(tests) do
    local report = report_of(tmp .. "/" .. tostring(index), test)
    local loads = assert(report.child_loads, test .. ": the report says nothing of what was read")
    assert(loads.all ~= "", test .. ": the start of another program was not told")
  end
end

--- The start of a program that is not there is no read.
local function test_a_failed_start_reads_nothing(tmp: string)
  local loads = report_of(tmp, "test_starts_nothing").child_loads
  assert(loads == nil or loads.all == "", "a failed start was told as a read: " .. (if loads ~= nil then loads.all else "" end))
end

--- Starts this program on a script that reads the stamp of every module's rows.
local function test_starts_one_that_reads_a_stamp_of_every_module()
  local started = Test.cosmic({ "-e", "assert(require('internal.build.stamp').read('stamp_of'))" },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- A stamp that stands for every module is a read of every module, though the stamps' check reads none.
local function test_a_stamp_of_every_module_is_a_read_of_every_one(tmp: string)
  local report = report_of(tmp, "test_starts_one_that_reads_a_stamp_of_every_module")
  local loads = assert(report.child_loads, "the report says nothing of what was read")
  assert(loads.all == "it read the program's stamp_of", loads.all)
end

local function test_a_process_tells_the_modules_it_read(tmp: string)
  local report = report_of(tmp, "test_starts_one_that_reads_cbor")
  local loads = assert(report.child_loads, "the report says nothing of what was read")
  assert(loads.processes >= 1, "no process told what it read")
  assert(loads.all == "", "a process read every module: " .. loads.all)
  local read: mut {string:boolean} = {}
  for _, name in ipairs(loads.modules) do
    read[name] = true
  end
  assert(read["cosmic.cbor"] == true, "cosmic.cbor is not among what was read: " .. table.concat(loads.modules, ", "))
  assert(read["cosmic.web"] ~= true, "cosmic.web, which nothing read, is among what was read")
end

--- Starts this program on a script that reads other parts of it: a table by a query, an index by a search, the list of
--- the modules, one row of meta by its key, and one through a stamp.
local function test_starts_one_that_reads_other_parts()
  local started = Test.cosmic({ "-e", [[
local Store = require("cosmic.store")
local databases = Store.databases()
local binary = assert(databases[#databases])
assert(binary:rows("SELECT count(*) FROM Uses"))
assert(binary:rows("SELECT rowid FROM docs_fts WHERE docs_fts MATCH 'json' LIMIT 1"))
assert(binary:rows("SELECT path FROM modules"))
assert(Store.meta("stamper"))
assert(Store.requires("cosmic.xml"))
assert(Store.stamped())
assert(require("internal.build.stamp").read("stamp_coded"))
]] }, { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- What a process reads of the program apart from its modules is told by the name `ProgramParts` holds it by, and
--- nothing it did not read is.
local function test_a_process_tells_the_other_parts_it_read(tmp: string)
  local loads = assert(report_of(tmp, "test_starts_one_that_reads_other_parts").child_loads)
  assert(loads.all == "", "a process read every module: " .. loads.all)
  local read: mut {string:boolean} = {}
  for _, name in ipairs(loads.modules) do
    read[name] = true
  end
  for _, name in ipairs({ "table uses", "table docs_fts", "list modules", "meta stamper", "meta stamp_coded",
      "cosmic.xml" }) do
    assert(read[name] == true, name .. " is not among what was read: " .. table.concat(loads.modules, ", "))
  end
  for _, name in ipairs({ "table meta", "table links", "table imports", "table decl_imports", "table modules",
      "meta stamp_of" }) do
    assert(read[name] ~= true, name .. ", which nothing read, is among what was read")
  end
end

--- Starts this program on a script that seals a module with all it requires, names what a module requires by type alone,
--- and seals a module that nothing else in it reads.
local function test_starts_one_that_seals_a_closure(tmp: string)
  local started = Test.cosmic({ "-e", ([[
local Store = require("cosmic.store")
assert(Store.seal(Store.closure({ "cosmic.xml" }), %q, { data = false }))
assert(#Store.closure({ "cosmic.csv" }, { types = true }) > 0)
assert(Store.seal({ "cosmic.web.htmx" }, %q, { data = false }))
]]):format(tmp .. "/sealed.db", tmp .. "/alone.db") }, { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- A walk of what modules require and a seal of modules read each of those modules by its name, not every module.
local function test_a_seal_of_a_closure_tells_its_modules(tmp: string)
  local loads = assert(report_of(tmp, "test_starts_one_that_seals_a_closure").child_loads)
  assert(loads.all == "", "a process read every module: " .. loads.all)
  local read: mut {string:boolean} = {}
  for _, name in ipairs(loads.modules) do
    read[name] = true
  end
  for _, name in ipairs(Store.closure({ "cosmic.xml" })) do
    assert(read[name] == true, name .. ", which it sealed, is not among what was read")
  end
  assert(read["cosmic.web.htmx"] == true, "a module sealed alone is not among what was read")
  assert(read["cosmic.csv"] == true and read["list modules"] == true, "what it walked is not among what was read")
  assert(read["cosmic.web"] ~= true, "cosmic.web, which nothing read, is among what was read")
end

--- Starts this program on a script that counts the rows two tables share by a column's name, which SQLite reports as a
--- read of neither.
local function test_starts_one_that_joins_by_name()
  local started = Test.cosmic({ "-e", [[
local databases = require("cosmic.store").databases()
local binary = assert(databases[#databases])
assert(binary:rows("SELECT count(*) FROM origins natural join members"))
]] }, { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

local function test_a_join_by_name_is_a_read_of_every_module(tmp: string)
  local loads = assert(report_of(tmp, "test_starts_one_that_joins_by_name").child_loads)
  assert(loads.all == "a query joined tables by their columns' names", loads.all)
end

--- Starts this program on a script that builds a program, whose database takes the standard library from this one's.
local function test_starts_one_that_builds_a_program(tmp: string)
  assert(Fs.mkdirs(tmp .. "/tree/cmd/ok"))
  assert(Fs.write(tmp .. "/tree/cmd/ok/main.tl", "return function(): integer return 0 end\n"))
  local started = Test.cosmic({ "-e", ("assert(require('internal.build.embed').tree(%q, true))"):format(tmp .. "/tree") },
    { stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end

--- A build of a program reads the modules and declarations it copies, each by its name, and none of the build's own
--- but those it runs.
local function test_a_build_of_a_program_tells_the_library_it_copied(tmp: string)
  local loads = assert(report_of(tmp, "test_starts_one_that_builds_a_program").child_loads)
  assert(loads.all == "", "a process read every module: " .. loads.all)
  local read: mut {string:boolean} = {}
  for _, name in ipairs(loads.modules) do
    read[name] = true
  end
  local databases = Store.databases()
  local binary = assert(databases[#databases])
  local looked = 0
  for _, sql in ipairs({ "SELECT path FROM modules WHERE " .. LibraryNames.where("path"),
      "SELECT path FROM decls" }) do
    for _, row in ipairs(assert(binary:rows(sql))) do
      assert(read[row:text(1)] == true, row:text(1) .. ", which it copied, is not among what was read")
      looked = looked + 1
    end
  end
  assert(looked > 0, "no module of the library was looked for")
  assert(read["list modules"] == true and read["list decls"] == true, "the lists of what it copied are not told")
  assert(#assert(binary:rows("SELECT 1 FROM modules WHERE path = 'cmd.cosmic.refresh'")) == 1, "the tool has no such module")
  assert(read["cmd.cosmic.refresh"] ~= true, "a module of the tool that nothing read is among what was read")
end

local function test_a_scan_of_the_modules_is_a_read_of_every_one(tmp: string)
  local report = report_of(tmp, "test_starts_one_that_reads_every_module")
  local loads = assert(report.child_loads, "the report says nothing of what was read")
  assert(loads.all:find("a query read ", 1, true) ~= nil, "a scan was not told as a read of every module: " ..
      loads.all)
end

--- This process's own account of what it read names each module once, and has loaded this test's module by name.
local function test_this_process_tells_what_it_read()
  local own = worker.observed()
  local names, all = own.modules, own.all
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    assert(seen[name] ~= true, name .. " is told twice")
    seen[name] = true
  end
  assert(all ~= "" or seen["internal.build.test_worker"] == true,
    "no module is told, nor a read of every one: " .. table.concat(names, ", "))
end

--- What the processes it started read is this process's too, once it takes it in.
local function test_a_process_takes_in_what_its_processes_read()
  worker.fold({ processes = 1, modules = { "cosmic.cbor" }, all = "" })
  local read: mut {string:boolean} = {}
  for _, name in ipairs(worker.observed().modules) do
    read[name] = true
  end
  assert(read["cosmic.cbor"] == true, "what a process read was not taken in")
end

--- A read through a value that stands for modules, as a stamp of their rows does, is told as theirs.
local function test_a_read_through_a_stamp_is_told()
  Store.reads({ "cosmic.json" })
  local read: mut {string:boolean} = {}
  for _, name in ipairs(worker.observed().modules) do
    read[name] = true
  end
  assert(read["cosmic.json"] == true, "a module read through a stamp was not told")
  Store.reads({}, "a test told it")
  assert(worker.observed().all ~= "", "a read of every module through a stamp was not told")
end

--- What a report says of the reads goes through its text and back, and a process's account cut short is a read
--- of every module.
local function test_a_report_carries_what_was_read()
  local report: worker.Report = { loaded = true, passed = true, message = "", elapsed_ns = 1, load_hits = {},
    test_hits = {}, modules = {}, child_loads = { processes = 2, modules = { "cosmic.a", "cosmic.b" }, all = "" } }
  local back = assert(worker.decode(worker.encode(report)))
  local loads = assert(back.child_loads)
  assert(loads.processes == 2 and loads.all == "" and table.concat(loads.modules, ",") == "cosmic.a,cosmic.b")
  report.child_loads = { processes = 1, modules = {}, all = "a query read modules.source" }
  back = assert(worker.decode(worker.encode(report)))
  assert(assert(back.child_loads).all == "a query read modules.source")
  report.child_loads = nil
  assert(assert(worker.decode(worker.encode(report))).child_loads == nil)
end
