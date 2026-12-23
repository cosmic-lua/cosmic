--- The cases of internal/build/shared_verdicts_test.tl that run `cosmic test`
--- end to end: a verdict one checkout of a tree reached stands in
--- another checkout of the same content, at another path with its own
--- o/, through the cache `COSMIC_VERDICT_CACHE` names, by its declared
--- key (internal/build/declared_key.tl), while a changed file or variable its
--- module declares, or `--all`, runs it again. Sharing across checkout
--- paths requires sandboxed workers: those cases stop where the host
--- cannot sandbox one ([`skip_unless_shared`]). Failure cases run unsandboxed with an
--- explicit cache: their assertions concern cache handling, not isolation.
--- They declare `tool` because they start this program.

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local shared_verdicts = require("internal.build.shared_verdicts")
local confine = require("internal.build.confine")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local build_paths = require("internal.build.paths")
local support = require("internal.build.test_support_fixture")

--- The program itself, which its tests start, roots of their own for
--- the sandboxed workers of the runs they start (`nests`), and the
--- variables [`skip_unless_shared`] reads, which hold a run to sandboxing.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_TEST_SANDBOX" },
}

--- Runs `cosmic test` on `root` with `words` after it, returning what
--- it printed.
local function run(root: string, output: string, env: {string:string},
                   words?: {string}, fails?: boolean): string
  local fd = assert(Fs.open_write(output)):release()
  local args: mut {string} = { "test" }
  for _, word in ipairs(words or {}) do
    args[#args + 1] = word
  end
  local started = Test.cosmic(args, {
    cwd = root, env = env, stdout = fd, stderr = fd,
    process_group = true, timeout_ns = Clock.seconds(60),
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(Fs.close(fd))
  local text = assert(Fs.read(output))
  assert(result ~= nil and (result.ok == fails) ~= true, tostring(trouble) .. text)
  return text
end

--- Ends the running test as skipped ([`Test.skip`]) where the run that
--- printed `text` shared no verdicts. Only a run whose workers are
--- sandboxed shares any. The workers nest in this test's own sandbox,
--- which a host may refuse (the kernel lets root nest one only two deep:
--- core/sandbox_root.c's `map_ids`); the case then says it is skipped: CI's
--- unprivileged runners nest them.
local function skip_unless_shared(text: string)
  if text:find("; sandboxed", 1, true) ~= nil then return end
  if assert(sys.uname()).sysname == "Linux" then
    Test.skip(confine.unsandboxed_reason(text), "nest")
  end
  Test.skip("this platform sandboxes no worker")
end

--- The environment a run of the suite is started with: the pinned one,
--- its workers sandboxed where they can be, whatever this run's own
--- switch says -- this test's worker, unsandboxed, may start runs that
--- are, and a run sandboxed and required to be may start runs that
--- cannot be, which [`skip_unless_shared`] holds it to.
local function environment(): mut {string:string}
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = nil
  return env
end

--- When the file an outside test reads was last written: `unready`
--- fails it, and `ready` does not. A declared key holds what a file
--- holds, not when it was written, so a checkout that failed and one
--- that passed on it meet under one key, as a flaky test's runs do.
local ready <const> = 1700000000
local unready <const> = 1600000000

--- A checkout of the suite at `root`, its data file holding `data`, its
--- outside test reading the file f in the directory beside `root` named
--- outside, and failing where f was last written at `unready`.
local function checkout(root: string, data: string)
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/data.txt", data))
  assert(Fs.write(root .. "/suite/reads_test.tl", [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/", letters = "r" } }, env = { "FLAVOUR" } }

local function test_reads_data()
  assert(Fs.read("suite/data.txt"))
  assert(assert(Fs.status("suite/data.txt")).exists)
  assert(Fs.list("suite"))
end

local function test_reads_flavour()
  assert(Env.get("FLAVOUR") ~= "sour")
end

local function test_reads_everything()
  assert(Env.all()["FLAVOUR"] ~= nil)
end

local function test_plain()
  assert(1 + 1 == 2)
end
]]))
  assert(Fs.write(root .. "/suite/outside_test.tl", [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "]] .. Fs.dirname(root) ..
      [[/outside/f", letters = "r" } }, env = { "OUTSIDE" } }

local function test_reads_outside()
  local f = assert(Env.get("OUTSIDE")) .. "/f"
  assert(assert(Fs.stat(f)).mtime ~= ]] .. tostring(unready) .. [[)
  assert(assert(Fs.read(f)) == "out\n")
end
]]))
end

local type Said = function(string, string, string, arg4?: {string}): string

--- A shared cache seeded by a first checkout's run under `tmp`: the
--- environment its runs are given, a `said` that runs `cosmic test` on
--- a checkout and checks what it printed, and that first run's output,
--- the test skipped where the run shared nothing. Each case
--- below seeds its own, so none starts more nested runs than a test's
--- bound (10 s in CI) holds under load.
local function seeded(tmp: string): mut {string:string}, Said, string
  -- Resolved: a sandbox gives a host path its suite declares at the
  -- name it resolves to, and the one this test was handed is a link.
  tmp = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(tmp .. "/outside"))
  assert(Fs.write(tmp .. "/outside/f", "out\n"))
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["OUTSIDE"] = tmp .. "/outside"
  env["FLAVOUR"] = "sweet"
  env["COSMIC_TEST_ALL"] = nil
  local function said(name: string, root: string, wanted: string, words?: {string}): string
    local text = run(root, tmp .. "/" .. name .. ".out", env, words)
    assert(text:find(wanted, 1, true), name .. ": " .. text)
    return text
  end
  checkout(tmp .. "/first", "one\n")
  local first = said("first", tmp .. "/first", "5 ran, 0 stood")
  skip_unless_shared(first)
  return env, said, first
end

local function test_a_second_checkout_stands_on_the_first_ones_verdicts(tmp: string)
  local _, said, first = seeded(tmp)
  tmp = assert(Fs.absolute(tmp))
  -- Every file of the second has an inode and times of its own.
  checkout(tmp .. "/second", "one\n")
  local second = said("second", tmp .. "/second",
    "0 ran, 5 stood, 5 of them on another checkout's verdict")
  -- Credited the lines the first run's tests hit.
  local covered = first:match("coverage [^\n]*")
  assert(covered ~= nil and covered == second:match("coverage [^\n]*"), first .. second)
  -- Now its own: its o/ holds them, the read of the whole environment's
  -- too, keyed on the environment its worker saw rather than the one
  -- the run that started it sees.
  local again = said("again", tmp .. "/second", "0 ran, 5 stood")
  assert(not again:find("another checkout", 1, true), again)
  -- And credited the same lines from the rows it kept, which hold them as the cache does.
  assert(covered == again:match("coverage [^\n]*"), second .. again)
end

--- A checkout started after the tool rebuilt itself, from a shell that
--- was elsewhere before its last `cd`, stands on the first one's
--- verdicts: nothing a test is given differs.
local function test_a_rebooted_run_stands_on_the_first_ones_verdicts(tmp: string)
  local env, said, _ = seeded(tmp)
  tmp = assert(Fs.absolute(tmp))
  env["COSMIC_REBOOTED"] = "1"
  env["COSMIC_REBOOTED_TOOL"] = tmp .. "/rebooted/o/bin/cosmic"
  env["OLDPWD"] = tmp .. "/elsewhere"
  checkout(tmp .. "/rebooted", "one\n")
  said("rebooted", tmp .. "/rebooted", "0 ran, 5 stood")
end

--- A checkout runs what no shared verdict covers: a file a module
--- declares that differs, or an edit in the checkout itself.
local function test_a_checkout_runs_what_no_shared_verdict_answers_for(tmp: string)
  local _, said, _ = seeded(tmp)
  tmp = assert(Fs.absolute(tmp))
  -- A file beneath what a module declares differs: its tests run.
  checkout(tmp .. "/changed", "two\n")
  said("changed", tmp .. "/changed", "4 ran, 1 stood, 1 of them on another checkout's verdict")
  -- An edit to one module's input in a checkout runs that module's
  -- tests, looked up in the cache and not found there, while the rest
  -- stand on the checkout's own verdicts: no key of the run moved but
  -- theirs, so it says nothing of the cache.
  assert(Fs.write(tmp .. "/first/suite/data.txt", "three\n"))
  local edited = said("edited", tmp .. "/first", "4 ran, 1 stood")
  assert(not edited:find("shared verdicts: none of", 1, true), edited)
  -- Asked (--census), a run after the same kind of edit says it, though
  -- the module's tests ran in this checkout before, as CI's checked
  -- suite does in a checkout the local suite ran in. Where an artifact
  -- runs the tool, the launcher is among the parts it names; and so is
  -- what every closure store holds alike, by its bytes, which moves the
  -- key of every test that does not declare `store` when it moves.
  assert(Fs.write(tmp .. "/first/suite/data.txt", "five\n"))
  local asked = said("asked", tmp .. "/first", "4 ran, 1 stood", { "--census" })
  assert(asked:find("test: shared verdicts: none of 4 tests looked up stood", 1, true) ~= nil and
      asked:find("runtime %x+, compiler %x+, harness %x+") ~= nil and
      asked:find("launcher %x+") ~= nil and asked:find(", store " .. ("%x"):rep(12)) ~= nil,
    asked)
  -- With nothing looked up, it says the parts alone.
  local parts = said("parts", tmp .. "/first", "0 ran, 5 stood", { "--census" })
  assert(parts:find("test: key parts: host kernel %x+, host %x+, system %x+, runtime %x+") ~= nil and
      not parts:find("shared verdicts: none of", 1, true), parts)
  -- And what the cache held: rows under the parts the runs keeping
  -- them said, these among them.
  local said_parts = parts:match("test: key parts: ([^\n]*)")
  assert(said_parts ~= nil, parts)
  assert(parts:find("test: census: %d+ rows? under ") ~= nil and
      parts:find("under " .. said_parts, 1, true) ~= nil, parts)
end

--- A run that chooses only an edited module runs its tests and says
--- nothing of the cache either, and a checkout whose variable a module
--- declares differs runs that module's tests.
local function test_a_chosen_edited_module_or_another_variable_runs(tmp: string)
  local env, said, _ = seeded(tmp)
  tmp = assert(Fs.absolute(tmp))
  -- Chosen alone, the edited module's every test is looked up, and
  -- none is missing from the cache for want of a run: each ran in this
  -- checkout before.
  assert(Fs.write(tmp .. "/first/suite/data.txt", "four\n"))
  local chosen = said("chosen", tmp .. "/first", "4 ran, 0 stood", { "suite/reads_test.tl" })
  assert(not chosen:find("shared verdicts: none of", 1, true), chosen)
  -- A variable a module declares differs: its tests run.
  env["FLAVOUR"] = "salty"
  checkout(tmp .. "/salty", "one\n")
  said("salty", tmp .. "/salty", "4 ran, 1 stood")
end

--- Asked for every test, or told to stand on no shared verdict, a
--- checkout runs everything.
local function test_asked_for_or_told_to_share_nothing_every_test_runs(tmp: string)
  local _, said, _ = seeded(tmp)
  tmp = assert(Fs.absolute(tmp))
  -- Asked for, every test runs, whatever stands.
  checkout(tmp .. "/all", "one\n")
  said("all", tmp .. "/all", "5 ran, 0 stood", { "--all" })
  -- Told to stand on none of them, a checkout runs everything.
  checkout(tmp .. "/unshared", "one\n")
  said("unshared", tmp .. "/unshared", "5 ran, 0 stood", { "--no-shared" })
end

--- Without the cache, a checkout runs everything.
local function test_without_the_cache_a_checkout_runs_everything(tmp: string)
  local env, said, _ = seeded(tmp)
  tmp = assert(Fs.absolute(tmp))
  env["COSMIC_VERDICT_CACHE"] = "0"
  checkout(tmp .. "/alone", "one\n")
  said("alone", tmp .. "/alone", "5 ran, 0 stood")
end

--- A database a test declares and reads through [`cosmic.sqlite`], in
--- SQLite's C, is keyed by its contents as any declared file is: a
--- checkout whose database holds something else runs the test again,
--- and fails it, while one whose database is the same stands on the
--- first one's verdict.
local function test_a_database_sqlite_reads_is_keyed_by_its_contents(tmp: string)
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  local function database_checkout(root: string, value: string)
    assert(Fs.mkdirs(root .. "/suite"))
    local db = assert(Sqlite.open(root .. "/suite/data.db", { writable = true }))
    assert(db:exec("CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('" .. value .. "')"))
    assert(db:close())
    assert(Fs.write(root .. "/suite/database_test.tl", [[
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/data.db", letters = "r" } } }

local function test_reads_a_database()
  local db = assert(Sqlite.open("suite/data.db"))
  local rows = assert(db:rows("SELECT v FROM t"))
  assert(db:close())
  local row = assert(rows[1])
  assert(row:text(1) == "one", row:text(1))
end
]]))
  end
  database_checkout(tmp .. "/first", "one")
  local first = run(tmp .. "/first", tmp .. "/first.out", env)
  assert(first:find("1 ran, 0 stood", 1, true), first)
  skip_unless_shared(first)
  database_checkout(tmp .. "/same", "one")
  local same = run(tmp .. "/same", tmp .. "/same.out", env)
  assert(same:find("0 ran, 1 stood", 1, true), same)
  database_checkout(tmp .. "/changed", "two")
  local changed = run(tmp .. "/changed", tmp .. "/changed.out", env, nil, true)
  assert(changed:find("1 of 1 test failed", 1, true), changed)
end

--- A checkout at `root` whose tests read what `suite/link` is and
--- where it leads: a link to `target`, or a file where it is nil.
local function link_checkout(root: string, target: string?)
  assert(Fs.mkdirs(root .. "/suite"))
  if target ~= nil then
    assert(Fs.symlink(target, root .. "/suite/link"))
  else
    assert(Fs.write(root .. "/suite/link", "a"))
  end
  assert(Fs.write(root .. "/suite/link_test.tl", [[
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/", letters = "r" } } }

local function test_reads_the_links_target()
  local target = sys.readlink("suite/link")
  assert(target == "a", tostring(target))
end

local function test_reads_what_the_link_is()
  local st = assert(sys.lstat("suite/link"))
  assert(st.kind == "link", st.kind)
end
]]))
end

--- The environment the link cases run in, sharing through a cache in
--- `tmp`, once a first checkout whose link leads to "a" has run and
--- shared its verdicts, the test skipped where it shared nothing.
local function linked(tmp: string): mut {string:string}
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  link_checkout(tmp .. "/first", "a")
  local first = run(tmp .. "/first", tmp .. "/first.out", env)
  assert(first:find("2 ran, 0 stood", 1, true), first)
  skip_unless_shared(first)
  return env
end

--- A declared link is keyed by what it is and where it leads,
--- unfollowed, as `lstat` and `readlink` return: a checkout whose link
--- leads elsewhere runs what read it again, and fails it, while one the
--- same stands on the first one's verdicts.
local function test_a_link_a_test_reads_is_keyed_by_what_it_is(tmp: string)
  local env = linked(tmp)
  link_checkout(tmp .. "/same", "a")
  local same = run(tmp .. "/same", tmp .. "/same.out", env)
  assert(same:find("0 ran, 2 stood", 1, true), same)
  link_checkout(tmp .. "/retargeted", "b")
  local retargeted = run(tmp .. "/retargeted", tmp .. "/retargeted.out", env, nil, true)
  assert(retargeted:find("1 of 2 tests failed", 1, true), retargeted)
end

--- A checkout whose link is a file instead runs both tests that read
--- it again, and fails them.
local function test_a_link_made_a_file_runs_what_read_it_again(tmp: string)
  local env = linked(tmp)
  link_checkout(tmp .. "/file", nil)
  local file = run(tmp .. "/file", tmp .. "/file.out", env, nil, true)
  assert(file:find("2 of 2 tests failed", 1, true), file)
end

--- A database a test attaches through the store ([`cosmic.store`]'s
--- `attach`) is read by SQLite in C too: a checkout whose database
--- holds something else runs the test again, and fails it, while one
--- whose database is the same stands on the first one's verdict. A
--- module that declares the working database, which every run
--- rewrites, runs every time.
local function test_a_database_attached_through_the_store_is_keyed_by_its_contents(tmp: string)
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  local function attached_checkout(root: string, value: string)
    assert(Fs.mkdirs(root .. "/suite"))
    local db = assert(Sqlite.open(root .. "/suite/data.db", { writable = true }))
    assert(db:exec("CREATE TABLE meta (key TEXT, value TEXT); " ..
        "INSERT INTO meta VALUES ('v', '" .. value .. "')"))
    assert(db:close())
    assert(Fs.write(root .. "/suite/attached_test.tl", [[
local Store = require("cosmic.store")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/data.db", letters = "r" } } }

local function test_reads_an_attached_database()
  assert(Store.attach("suite/data.db", { unchecked_bytecode = true }))
  -- Through the store's own lookup, which searches a database the test
  -- attached ahead of the rest.
  local value = Store.meta("v")
  assert(value == "one", tostring(value))
end
]]))
    assert(Fs.write(root .. "/suite/working_test.tl", [[
local Env = require("cosmic.env")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local Store = require("cosmic.store")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "o/build.db", letters = "r" } } }

-- The tree's build directory, named as internal/build/paths.tl names it, under
-- the base the runner gives a worker.
local built = assert(Env.get("COSMIC_BUILD_HOME")) .. "/" .. Hash.hex_sha256((assert(sys.realpath("."))))

-- Through the store's own lookup, which searches a database the test
-- attached ahead of the rest.
local function test_reads_the_working_database()
  assert(Store.attach(built .. "/build.db", { unchecked_bytecode = true }))
  assert(Store.meta("schema") ~= nil, "the working database records its schema")
end
]]))
  end
  attached_checkout(tmp .. "/first", "one")
  local first = run(tmp .. "/first", tmp .. "/first.out", env)
  assert(first:find("2 ran, 0 stood", 1, true), first)
  skip_unless_shared(first)
  attached_checkout(tmp .. "/same", "one")
  local same = run(tmp .. "/same", tmp .. "/same.out", env)
  assert(same:find("1 ran, 1 stood", 1, true), same)
  attached_checkout(tmp .. "/changed", "two")
  local changed = run(tmp .. "/changed", tmp .. "/changed.out", env, nil, true)
  assert(changed:find("1 of 2 tests failed", 1, true), changed)
end

--- SQLite names a file with its links resolved: a database a test
--- makes in its own directory is its own still where the system temp
--- directory is reached through a link, as macOS's /var is, and the
--- test's verdict stands.
local function test_a_database_in_a_tests_own_directory_through_a_linked_temp_stands(tmp: string)
  assert(Fs.mkdirs(tmp .. "/real-temp"))
  assert(Fs.symlink("real-temp", tmp .. "/temp"))
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  env["TMPDIR"] = tmp .. "/temp"
  -- Unsandboxed, as on macOS, whose /var the link stands for: a
  -- sandboxed worker's directory is in its scratch directory, reached
  -- through no link.
  env["COSMIC_TEST_SANDBOX"] = "0"
  local root = tmp .. "/checkout"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/own_database_test.tl", [[
local Sqlite = require("cosmic.sqlite")

local function test_makes_a_database(tmp: string)
  local db = assert(Sqlite.open(tmp .. "/own.db", { writable = true }))
  assert(db:exec("CREATE TABLE t (v TEXT)"))
  assert(db:close())
end
]]))
  local first = run(root, tmp .. "/first.out", env)
  assert(first:find("1 ran, 0 stood", 1, true), first)
  local again = run(root, tmp .. "/again.out", env)
  assert(again:find("0 ran, 1 stood", 1, true), again)
end

--- What the build left in its build directory, which a grant names
--- `o/`, is an input like any file of the tree: a checkout whose build
--- directory holds the same bytes stands on a sibling's verdict of a
--- test that read it, one whose holds other bytes runs it, and a test
--- that read the working database, which every run rewrites, runs
--- every time.
local function test_a_read_of_the_builds_output_is_keyed_by_its_bytes(tmp: string)
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  local function said(name: string, tool: string, wanted: string): string
    local root = tmp .. "/" .. name
    assert(Fs.mkdirs(root .. "/suite"))
    assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
    assert(Fs.write(support.build_dir(root) .. "/bin/tool", tool))
    assert(Fs.write(root .. "/suite/output_test.tl", [[
local Env = require("cosmic.env")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "o/bin/tool", letters = "r" } } }

-- The tree's build directory, named as internal/build/paths.tl names it, under
-- the base the runner gives a worker.
local built = assert(Env.get("COSMIC_BUILD_HOME")) .. "/" .. Hash.hex_sha256((assert(sys.realpath("."))))

local function test_reads_the_tool()
  local tool = built .. "/bin/tool"
  assert(Fs.read(tool))
  assert(assert(Fs.status(tool)).exists)
end
]]))
    assert(Fs.write(root .. "/suite/working_test.tl", [[
local Env = require("cosmic.env")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "o/build.db", letters = "r" } } }

-- The tree's build directory, named as internal/build/paths.tl names it, under
-- the base the runner gives a worker.
local built = assert(Env.get("COSMIC_BUILD_HOME")) .. "/" .. Hash.hex_sha256((assert(sys.realpath("."))))

local function test_reads_the_working_database()
  assert(Fs.read(built .. "/build.db"))
end
]]))
    local text = run(root, tmp .. "/" .. name .. ".out", env)
    assert(text:find(wanted, 1, true), name .. ": " .. text)
    return text
  end
  skip_unless_shared(said("first", "one", "2 ran, 0 stood"))
  said("same", "one", "1 ran, 1 stood")
  said("other", "two", "2 ran, 0 stood")
end

--- A row stands only under the key this checkout reaches for it --
--- which holds the runtime, the module and everything it declares (see
--- `test_distinct_runtimes_never_share_a_key` for the runtime): one
--- whose key differs, its test and module the same, runs.
local function test_a_row_whose_key_this_checkout_does_not_reach_does_not_stand(tmp: string)
  local cache = tmp .. "/cache/verdicts.db"
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = cache
  env["FLAVOUR"] = "sweet"
  env["OUTSIDE"] = tmp
  checkout(tmp .. "/first", "one\n")
  local first = run(tmp .. "/first", tmp .. "/first.out", env, { "suite/reads_test.tl" })
  assert(first:find("4 ran, 0 stood", 1, true), first)
  skip_unless_shared(first)
  local db = assert(Sqlite.open(cache, { writable = true }))
  local tables = assert(db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'declared%'"))
  assert(#tables == 1, "one table")
  assert(db:exec("UPDATE " .. tables[1]:text(1) .. " SET key = 'another runtime ' || key"))
  assert(db:close())
  checkout(tmp .. "/second", "one\n")
  local second = run(tmp .. "/second", tmp .. "/second.out", env, { "suite/reads_test.tl" })
  assert(second:find("4 ran, 0 stood", 1, true), second)
  -- And says why: the cache held these very tests, under keys it no
  -- longer reaches.
  assert(second:find("none of 4 tests looked up stood, though " .. cache ..
      " holds 4 rows, 4 of them of those tests: none under the keys this run reached", 1, true), second)
  assert(second:find("host kernel %x+, host %x+, system %x+, runtime %x+") ~= nil, second)
end

--- A run whose workers nothing holds to what they declare shares through a cache it names, unless it was told to
--- share only what a sandbox held: an edit of a file no test declares may move what such a test says.
local function test_an_unsandboxed_run_may_be_told_to_share_nothing(tmp: string)
  local env = environment()
  env["COSMIC_TEST_SANDBOX"], env["FLAVOUR"], env["OUTSIDE"] = "0", "sweet", tmp
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/verdicts.db"
  env["COSMIC_TEST_NO_SHARED"] = "unsandboxed"
  checkout(tmp .. "/first", "one\n")
  local told = run(tmp .. "/first", tmp .. "/first.out", env, { "suite/reads_test.tl" })
  assert(told:find("sharing no verdicts", 1, true), told)
  assert(not assert(Fs.status(tmp .. "/verdicts.db")).exists, "the run kept verdicts")
  env["COSMIC_TEST_NO_SHARED"] = nil
  checkout(tmp .. "/second", "one\n")
  local untold = run(tmp .. "/second", tmp .. "/second.out", env, { "suite/reads_test.tl" })
  assert(not untold:find("sharing no verdicts", 1, true), untold)
  assert(assert(Fs.status(tmp .. "/verdicts.db")).exists, "the run kept no verdicts")
end

--- A cache whose pages are overwritten is said so once and done without: the run runs what it must, passes, and
--- empties the file in its place, which the next run fills.
local function test_a_damaged_cache_is_done_without_and_emptied(tmp: string)
  local env = environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["FLAVOUR"] = "sweet"
  env["OUTSIDE"] = tmp
  local corrupt = tmp .. "/corrupt/verdicts.db"
  env["COSMIC_VERDICT_CACHE"] = corrupt
  checkout(tmp .. "/first", "one\n")
  run(tmp .. "/first", tmp .. "/first.out", env, { "suite/reads_test.tl" })
  local bytes = assert(Fs.read(corrupt))
  assert(#bytes > 4096, "more than one page")
  assert(Fs.write(corrupt, bytes:sub(1, 4096) .. string.rep("\xff", #bytes - 4096)))
  local sibling = corrupt .. ".corrupt-older"
  assert(Fs.write(sibling, "earlier evidence"))
  checkout(tmp .. "/second", "one\n")
  local second = run(tmp .. "/second", tmp .. "/second.out", env, { "suite/reads_test.tl" })
  assert(second:find("4 ran, 0 stood", 1, true), second)
  local _, complaints = second:gsub("it was damaged, and is now empty for the next run to fill; running without them", "")
  assert(complaints == 1, second)
  assert(assert(Fs.read(sibling)) == "earlier evidence")
  checkout(tmp .. "/third", "one\n")
  local third = run(tmp .. "/third", tmp .. "/third.out", env, { "suite/reads_test.tl" })
  assert(third:find("4 ran, 0 stood", 1, true) and not third:find("shared verdicts: ", 1, true), third)
  checkout(tmp .. "/fourth", "one\n")
  local fourth = run(tmp .. "/fourth", tmp .. "/fourth.out", env, { "suite/reads_test.tl" })
  assert(fourth:find(corrupt .. " holds 4 rows, 4 of them of those tests", 1, true), "the emptied cache kept nothing: " .. fourth)
  -- One that does not open for it is left where what is damaged is its schema, and the run says what to do.
  local filled = assert(Fs.read(corrupt))
  assert(Fs.write(corrupt, ("\0"):rep(4096) .. filled:sub(4097)))
  local fifth = run(tmp .. "/fourth", tmp .. "/fifth.out", env, { "suite/reads_test.tl" })
  assert(fifth:find("if nothing else uses " .. corrupt .. ", remove it, and a run makes it again; running without them", 1,
    true), fifth)
end

--- A cache holding this format's table in the shape of none is said so
--- once and done without: the run runs what it must and passes.
local function test_a_cache_of_another_shape_is_done_without(tmp: string)
  local env = environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["FLAVOUR"] = "sweet"
  env["OUTSIDE"] = tmp
  local other = tmp .. "/other/malformed.db"
  assert(Fs.mkdirs(tmp .. "/other"))
  local db = assert(Sqlite.open(other, { writable = true }))
  local probe = assert(shared_verdicts.open(tmp .. "/probe/verdicts.db"))
  local named = assert(probe.db:rows(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'declared%'"))
  shared_verdicts.close(probe)
  assert(db:exec("CREATE TABLE " .. Array.at(named, 1):text(1) .. " (x TEXT)"))
  local before = assert(Fs.stat(other))
  env["COSMIC_VERDICT_CACHE"] = other
  checkout(tmp .. "/third", "one\n")
  local third = run(tmp .. "/third", tmp .. "/third.out", env, { "suite/reads_test.tl" })
  assert(third:find("4 ran, 0 stood", 1, true), third)
  local _, complaints = third:gsub("running without them", "")
  assert(complaints == 1, third)
  assert(assert(Fs.stat(other)).ino == before.ino)
  assert(db:exec("CREATE TABLE healthy (value TEXT)"))
  assert(db:exec("INSERT INTO healthy VALUES ('still usable')"))
  local reader = assert(Sqlite.open(other))
  assert(Array.at(assert(reader:rows("SELECT value FROM healthy")), 1):text(1) == "still usable")
  assert(reader:close())
  assert(db:close())
end

--- Rewrites `path` as it was, a moment later: its contents the same,
--- its modification time not.
local function touch(path: string)
  local data = assert(Fs.read(path))
  assert(Clock.sleep(10000000))
  assert(Fs.write(path, data))
end

--- A file touched in a checkout, its contents the same, runs nothing
--- again, with the shared cache on as off: a declared key holds what a
--- file holds, not when it was written.
local function test_a_touched_file_runs_nothing_again(tmp: string)
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["FLAVOUR"] = "sweet"
  env["OUTSIDE"] = tmp
  checkout(tmp .. "/first", "one\n")
  local words = { "suite/reads_test.tl" }
  local first = run(tmp .. "/first", tmp .. "/first.out", env, words)
  assert(first:find("4 ran, 0 stood", 1, true), first)
  skip_unless_shared(first)
  touch(tmp .. "/first/suite/data.txt")
  local touched = run(tmp .. "/first", tmp .. "/touched.out", env, words)
  assert(touched:find("0 ran, 4 stood", 1, true), touched)
  assert(not touched:find("another checkout", 1, true), touched)
  env["COSMIC_VERDICT_CACHE"] = "0"
  touch(tmp .. "/first/suite/data.txt")
  local alone = run(tmp .. "/first", tmp .. "/alone.out", env, words)
  assert(alone:find("0 ran, 4 stood", 1, true), alone)
end

--- A checkout made again at the path of one removed, with its build
--- directory, is another checkout: it stands on what the removed one
--- reached.
local function test_a_checkout_made_again_at_the_same_path_stands_on_the_last(tmp: string)
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["FLAVOUR"] = "sweet"
  env["OUTSIDE"] = tmp
  local words = { "suite/reads_test.tl" }
  checkout(tmp .. "/here", "one\n")
  local first = run(tmp .. "/here", tmp .. "/first.out", env, words)
  assert(first:find("4 ran, 0 stood", 1, true), first)
  skip_unless_shared(first)
  assert(Fs.remove_tree(build_paths.required(tmp .. "/here")))
  assert(Fs.remove_tree(tmp .. "/here"))
  checkout(tmp .. "/here", "one\n")
  local again = run(tmp .. "/here", tmp .. "/again.out", env, words)
  assert(again:find("0 ran, 4 stood, 4 of them on another checkout's verdict", 1, true), again)
end

--- A checkout's own evidence comes first: a test that failed here runs
--- again, whatever another checkout reached under the same key, and the
--- shared row goes.
local function test_a_failure_here_is_not_answered_from_elsewhere(tmp: string)
  -- Resolved: a sandbox gives a host path its suite declares at the
  -- name it resolves to, and the one this test was handed is a link.
  tmp = assert(Fs.absolute(tmp))
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  env["FLAVOUR"] = "sweet"
  assert(Fs.mkdirs(tmp .. "/outside"))
  env["OUTSIDE"] = tmp .. "/outside"
  assert(Fs.write(tmp .. "/outside/f", "out\n"))
  checkout(tmp .. "/first", "one\n")
  checkout(tmp .. "/second", "one\n")
  -- The second fails first: what it read outside is not what it wants.
  assert(Fs.set_mtime(tmp .. "/outside/f", unready))
  local failed = run(tmp .. "/second", tmp .. "/failed.out", env,
    { "suite/outside_test.tl" }, true)
  assert(failed:find("1 of 1 test failed", 1, true), failed)
  skip_unless_shared(failed)
  -- The first passes, and shares it.
  assert(Fs.set_mtime(tmp .. "/outside/f", ready))
  local first = run(tmp .. "/first", tmp .. "/first.out", env, { "suite/outside_test.tl" })
  assert(first:find("1 ran", 1, true), first)
  -- The second runs, its own failure standing against the shared pass
  -- under the same key.
  assert(Fs.set_mtime(tmp .. "/outside/f", unready))
  local again = run(tmp .. "/second", tmp .. "/again.out", env, {}, true)
  assert(again:find("1 of 5 tests failed", 1, true), again)
  -- ...and the row it would have stood on is gone: a third checkout
  -- runs the test too.
  assert(Fs.set_mtime(tmp .. "/outside/f", ready))
  checkout(tmp .. "/third", "one\n")
  local third = run(tmp .. "/third", tmp .. "/third.out", env, {})
  assert(third:find("1 ran, 4 stood", 1, true), third)
end

--- Two checkouts, first and second, of a suite whose one test stops
--- at its first read -- of f in the directory OUTSIDE names -- where f
--- was last written at `unready`, and the environment they run in,
--- sharing through a cache in `tmp`; and `tmp` resolved.
local function early_suite(tmp: string): mut {string:string}, string
  -- Resolved: a sandbox gives a host path its suite declares at the
  -- name it resolves to, and the one this test was handed is a link.
  tmp = assert(Fs.absolute(tmp))
  local env = environment()
  env["COSMIC_VERDICT_CACHE"] = tmp .. "/cache/verdicts.db"
  env["COSMIC_TEST_ALL"] = nil
  assert(Fs.mkdirs(tmp .. "/outside"))
  assert(Fs.write(tmp .. "/outside/f", "out\n"))
  env["OUTSIDE"] = tmp .. "/outside"
  for _, name in ipairs({ "first", "second" }) do
    local root = tmp .. "/" .. name
    assert(Fs.mkdirs(root .. "/suite"))
    assert(Fs.write(root .. "/suite/c.txt", "c\n"))
    assert(Fs.write(root .. "/suite/early_test.tl", [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy {
  grants = { { path = "suite/c.txt", letters = "r" }, { path = "]] .. tmp .. [[/outside/f", letters = "r" } },
  env = { "OUTSIDE" },
}

local function test_stops_early()
  assert(assert(Fs.stat(assert(Env.get("OUTSIDE")) .. "/f")).mtime ~= ]] .. tostring(unready) .. [[)
  assert(assert(Fs.read("suite/c.txt")) == "c\n")
end
]]))
  end
  return env, tmp
end

--- A test that failed here runs until it passes here, though its
--- failing run stopped short of a read the passing one elsewhere made
--- under the same key.
local function test_a_failure_that_read_less_is_not_answered_from_elsewhere(tmp: string)
  local env, resolved = early_suite(tmp)
  tmp = resolved
  assert(Fs.set_mtime(tmp .. "/outside/f", unready))
  local failed = run(tmp .. "/second", tmp .. "/failed.out", env, {}, true)
  assert(failed:find("1 of 1 test failed", 1, true), failed)
  skip_unless_shared(failed)
  assert(Fs.set_mtime(tmp .. "/outside/f", ready))
  local passed = run(tmp .. "/first", tmp .. "/passed.out", env, {})
  assert(passed:find("1 ran", 1, true), passed)
  assert(Fs.set_mtime(tmp .. "/outside/f", unready))
  local again = run(tmp .. "/second", tmp .. "/again.out", env, {}, true)
  assert(again:find("1 of 1 test failed", 1, true), again)
end

--- Without the cache too, a test that failed here runs until it passes
--- here.
local function test_a_failure_here_runs_again_without_the_cache(tmp: string)
  local env, resolved = early_suite(tmp)
  tmp = resolved
  assert(Fs.set_mtime(tmp .. "/outside/f", unready))
  local failed = run(tmp .. "/second", tmp .. "/failed.out", env, {}, true)
  assert(failed:find("1 of 1 test failed", 1, true), failed)
  skip_unless_shared(failed)
  env["COSMIC_VERDICT_CACHE"] = "0"
  local alone = run(tmp .. "/second", tmp .. "/alone.out", env, {}, true)
  assert(alone:find("1 of 1 test failed", 1, true), alone)
end

--- `base`'s variables but for `dropped`, with `added` set.
local function varied(base: {string:string}, dropped: {string}, added: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(base) do
    out[name] = value
  end
  for _, name in ipairs(dropped) do
    out[name] = nil
  end
  for name, value in pairs(added) do
    out[name] = value
  end
  return out
end

--- What the cases below hold: the environment of a run as host b, the
--- cache it and the cases' first run share, and the root of the cases.
local record AsAnotherHost
  env: {string:string}
  cache: string
  root: string
end

--- A cache seeded by a run as host `a` ("host-a" in COSMIC_HOST_ID) of
--- the checkout `first` under `tmp`, its rows then stamped with the rest
--- of host b's identity ("host-b"), as rows of a host of other features
--- (and not of another image) are: the same host in all but the
--- features, which a test cannot make differ. `extra` is written into
--- the checkout, beside reads_test.tl, before it runs, and `fails` says
--- whether the run fails. The test skips where the run shared nothing.
local function seeded_as_another_host(tmp: string, extra: {string:string},
                                      fails: boolean): AsAnotherHost
  local root = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(root .. "/outside"))
  assert(Fs.write(root .. "/outside/f", "out\n"))
  local cache = root .. "/cache/verdicts.db"
  local as_a = varied(environment(), { "COSMIC_TEST_ALL" }, {
    COSMIC_VERDICT_CACHE = cache, OUTSIDE = root .. "/outside", FLAVOUR = "sweet",
    COSMIC_HOST_ID = "host-a" })
  checkout(root .. "/first", "one\n")
  local words: mut {string} = { "suite/reads_test.tl" }
  for name, text in pairs(extra) do
    assert(Fs.write(root .. "/first/suite/" .. name, text))
    words[#words + 1] = "suite/" .. name
  end
  table.sort(words)
  local first = run(root .. "/first", root .. "/first.out", as_a, words, fails)
  skip_unless_shared(first)
  -- What host b says of itself, on a cache of its own.
  local probing = varied(as_a, {}, { COSMIC_HOST_ID = "host-b",
    COSMIC_VERDICT_CACHE = root .. "/cache-b/verdicts.db" })
  checkout(root .. "/probe", "one\n")
  local probe = run(root .. "/probe", root .. "/probe.out", probing,
    { "--census", "suite/reads_test.tl" })
  local identity, rest = probe:match("host identity (%x+), host rest (%x+)")
  assert(identity ~= nil and rest ~= nil, probe)
  local db = assert(Sqlite.open(cache, { writable = true }))
  local rows = assert(db:rows("SELECT DISTINCT parts FROM declared_v1"))
  assert(#rows == 1, "one set of parts")
  local named = shared_verdicts.host_of(assert(rows[1]):text(1))
  assert(named.identity ~= nil and named.identity ~= identity, "host a is host b")
  assert(named.rest ~= nil and named.rest ~= rest, "the hosts' ids differ in their rest")
  assert(db:run("UPDATE declared_v1 SET parts = replace(parts, ?1, ?2)",
    { { text = "host rest " .. named.rest }, { text = "host rest " .. rest } }))
  assert(db:close())
  return { env = varied(probing, {}, { COSMIC_VERDICT_CACHE = cache }), cache = cache, root = root }
end

--- A gathering run (COSMIC_TEST_FOREIGN_KERNEL=1) stands on the rows
--- another host of this host's rest reached, under that host's key;
--- the same run without it, as every local `cosmic test` is, runs the
--- tests.
local function test_a_gathering_run_stands_on_the_rows_of_a_host_of_other_features(tmp: string)
  local held = seeded_as_another_host(tmp, {}, false)
  local root = held.root
  checkout(root .. "/local", "one\n")
  local alone = run(root .. "/local", root .. "/local.out", held.env, { "suite/reads_test.tl" })
  assert(alone:find("4 ran, 0 stood", 1, true), alone)
  local gathering = varied(held.env, {}, { COSMIC_TEST_FOREIGN_KERNEL = "1" })
  checkout(root .. "/gather", "one\n")
  local gathered = run(root .. "/gather", root .. "/gather.out", gathering, { "suite/reads_test.tl" })
  assert(gathered:find("0 ran, 4 stood, 4 of them on another checkout's verdict", 1, true), gathered)
  -- The rows stay under host a's key and the run that ran them here
  -- under host b's: the gathering run made none of its own.
  local db = assert(Sqlite.open(held.cache))
  local rows = assert(db:rows("SELECT COUNT(*) FROM declared_v1"))
  assert(db:close())
  assert(assert(rows[1]):integer(1) == 8, "the gathering run made rows of this host's key")
end

--- The near misses of a gathering run: a file its module declares
--- differs (what the key holds apart from the host), a test that
--- failed on the other host and left no row, and a test no run there
--- reached.
local function test_a_gathering_run_runs_what_the_other_hosts_rows_do_not_answer_for(tmp: string)
  local held = seeded_as_another_host(tmp, {
    ["extra_test.tl"] = "local function test_extra() assert(1 == 1) end\n",
    ["fails_test.tl"] = "local function test_fails() assert(false) end\n",
  }, true)
  local root = held.root
  local gathering = varied(held.env, {}, { COSMIC_TEST_FOREIGN_KERNEL = "1" })
  checkout(root .. "/gather", "one\n")
  assert(Fs.write(root .. "/gather/suite/extra_test.tl", "local function test_extra() assert(1 == 1) end\n"))
  assert(Fs.write(root .. "/gather/suite/fails_test.tl", "local function test_fails() assert(false) end\n"))
  local failed = run(root .. "/gather", root .. "/gather.out", gathering,
    { "suite/extra_test.tl", "suite/fails_test.tl", "suite/reads_test.tl" }, true)
  -- Only that test ran, and failed (a failing summary does not count
  -- the tests that stood): the run found verdicts for the others.
  assert(failed:find("1 of 6 tests failed", 1, true) ~= nil, failed)
  assert(failed:find("shared verdicts: none of", 1, true) == nil, failed)
  assert(failed:find("test: FAIL  suite.fails_test", 1, true) ~= nil, failed)
  assert(select(2, failed:gsub("test: FAIL ", "")) == 1, failed)
  checkout(root .. "/edited", "two\n")
  local edited = run(root .. "/edited", root .. "/edited.out", gathering, { "suite/reads_test.tl" })
  assert(edited:find("4 ran, 0 stood", 1, true), edited)
  assert(Fs.write(root .. "/gather/suite/more_test.tl", "local function test_more() assert(2 == 2) end\n"))
  local more = run(root .. "/gather", root .. "/more.out", gathering,
    { "suite/more_test.tl", "suite/extra_test.tl" })
  assert(more:find("1 ran, 1 stood", 1, true), more)
end
