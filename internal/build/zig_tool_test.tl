--- [`internal/build/zig.tl`]'s tests that start this program: bin/zig itself, to
--- see the status a zig that cannot run exits with, and a build that
--- settles or passes on a signal the fake zig ([`cosmic.fake`])
--- sends. Apart from internal/build/zig_test.tl's so those stand while the tree
--- moves.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local rebuild_lock = require("internal.build.rebuild_lock")
local Fake = require("cosmic.fake")
local Json = require("cosmic.json")
local _ = require("internal.build.tool_fake")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
-- The script bin/zig runs, which its tests copy and start: of the
-- closure, so its source is there to read.
local Zig = require("internal.build.zig")
local build_paths = require("internal.build.paths")

--- A source whose build a test interrupts, and the program itself, which
--- its tests start. bin/zig is started with an environment of the
--- test's own, and the fake reads none of the one it inherits.
--- internal/build/zig_fetch.tl is the script a cache miss starts.
Test.policy{
  profiles = { "cosmic" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "internal/build/patch.tl", letters = "r" },
    { path = "internal/build/paths.tl", letters = "r" },
    { path = "internal/build/retire.tl", letters = "r" },
    { path = "internal/build/zig_fetch.tl", letters = "r" },
  },
}

--- [`bin/zig`] exits as a shell would when the zig it is given cannot
--- run: 127 when there is none on PATH, 126 when there is one that is
--- not executable.
local function test_main_exits_127_for_no_zig_and_126_for_an_unrunnable_one(tmp: string)
  local script = assert(Fs.absolute("internal/build/zig.tl"))
  local function run(): Child.Result
    local started = Test.cosmic({ "--standalone", script, "version" }, {
      env = { COSMIC_ZIG = "zig-for-test", PATH = tmp, XDG_CACHE_HOME = tmp .. "/cache" },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
    })
    return (assert(Child.run(started.argv, started.options)))
  end
  local missing = run()
  assert(missing.code == 127, tostring(missing.stderr))
  local missing_err = missing.stderr or ""
  assert(missing_err:find("zig-for-test: not found", 1, true), missing_err)
  assert(Fs.write(tmp .. "/zig-for-test", "not executable", 0x1a4))
  local denied = run()
  assert(denied.code == 126, tostring(denied.stderr))
  local denied_err = denied.stderr or ""
  assert(denied_err:find("zig-for-test: permission denied", 1, true), denied_err)
end

--- A cache miss runs internal/build/zig_fetch.tl in a process of its own, whose
--- trouble comes back as ensure_installed's: a pin with no sha256 for
--- the host fails there before any download, and leaves no scratch
--- directory in the cache it was given.
local function test_a_cache_miss_reports_the_fetch_scripts_trouble(tmp: string)
  local root = assert(Fs.absolute("."))
  local cache = tmp .. "/cache"
  local pin: Zig.Pin = { version = "0.16.0", shas = {} }
  local zig, trouble = Zig.ensure_installed(root, cache, cache .. "/0.16.0-x86_64-linux", pin,
    "x86_64-linux")
  assert(zig == nil, "a pin with no sha256 installed a zig")
  assert(trouble:find("names no sha256 for x86_64-linux", 1, true) ~= nil, trouble)
  local left = assert(Fs.list(cache))
  assert(#left == 1 and left[1] == ".scratch-gate",
    "unexpected cache entries after failed fetch: " .. table.concat(left, ", "))
  assert(assert(Fs.stat(cache .. "/.scratch-gate")).kind == "file",
    "the persistent scratch gate is not a regular file")
end

--- internal/build/zig_fetch.tl run without the words it needs exits 2, naming
--- them.
local function test_the_fetch_script_refuses_missing_words()
  local script = assert(Fs.absolute("internal/build/zig_fetch.tl"))
  local started = Test.cosmic({ "--standalone", script, "/cache" }, {
    env = {}, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
  })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 2, tostring(result.stderr))
  assert((result.stdout or ""):find("usage: internal/build/zig_fetch.tl", 1, true), result.stdout)
end

--- A root of its own under `tmp` for [`internal/build/zig.tl`] to build from: the
--- script and the patch applier it runs first, and no vendored tree to
--- patch. Returns the script's path there.
local function bare_root(tmp: string): string
  assert(Fs.mkdirs(tmp .. "/root/internal/build"))
  assert(Fs.mkdirs(tmp .. "/root/vendor"))
  for _, name in ipairs({ "zig.tl", "patch.tl", "paths.tl", "retire.tl" }) do
    assert(Fs.write(tmp .. "/root/internal/build/" .. name, (assert(Fs.read("internal/build/" .. name)))))
  end
  return tmp .. "/root/internal/build/zig.tl"
end

--- Runs [`internal/build/zig.tl`] from `script` as bin/zig, building with the
--- fake `tmp/zig-for-test`, and returns how it ended. Once it has
--- started, `tmp/zig-pid` exists, for the fake to wait for before it
--- signals its parent or its process group (which [`bin/zig`] leads; the fake is a member).
local function build_with_fake(tmp: string, script: string): Child.Result
  local started = Test.cosmic({ "--standalone", script, "build" }, { timeout_ns = Child.FOREVER,
    env = { COSMIC_ZIG = "zig-for-test", PATH = tmp, XDG_CACHE_HOME = tmp .. "/cache" },
    stdout = "capture", stderr = "capture",
  })
  local h = assert(Child.start(started.argv, started.options))
  assert(Fs.write(tmp .. "/zig-pid", tostring(h.pid)))
  return (assert(h:wait(Clock.seconds(30))))
end

--- Whether the file at `path` holds `text` within twenty seconds.
local function holds(path: string, text: string): boolean
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  while Clock.monotonic_ns() < deadline do
    if Fs.read(path) == text then return true end
    assert(Clock.sleep(Clock.ms(20)))
  end
  return false
end

--- A Ctrl-C that reached zig and [`bin/zig`] both, which zig caught and
--- exited cleanly from before [`bin/zig`] passed it on, is settled by
--- zig's status, as bash settles it: [`bin/zig`] exits 0 rather than
--- dying of the SIGINT. The stub signals its whole group, as a terminal
--- does, and exits at once, well inside the pass-on window.
local function test_run_answers_a_caught_ctrl_c_by_the_childs_status(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  -- Child.start starts bin/zig in a group of its own, so the SIGINT to
  -- that group stays inside it.
  assert(Fake.place(probe, tmp .. "/zig-for-test", assert(Json.encode_any({ trap = 0,
    wait_for = tmp .. "/zig-pid", signal = "INT", to = "group" }))))
  local result = build_with_fake(tmp, script)
  assert(result.signal == nil and result.code == 0,
    tostring(result.code) .. " " .. tostring(result.signal) .. ": " .. tostring(result.stderr))
end

--- A SIGTERM sent to [`bin/zig`] alone that its child exits before being
--- passed is not swallowed: [`bin/zig`] ends of it, as it would have had
--- it not been running a build.
local function test_run_reraises_a_signal_its_child_never_got(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", assert(Json.encode_any({
    wait_for = tmp .. "/zig-pid", signal = "TERM", to = "parent" }))))
  local result = build_with_fake(tmp, script)
  assert(result.signal == sys.SIGTERM,
    tostring(result.code) .. " " .. tostring(result.signal) .. ": " .. tostring(result.stderr))
end

--- A SIGINT sent to [`bin/zig`] alone ends what its child started too: the
--- fake zig dies of it, as zig's maker does, and the compile it left
--- running hears of it, as does the clang that one started. The test
--- itself, of the same process group, is sent nothing.
local function test_a_signal_passed_on_reaches_what_the_child_started(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/clang", assert(Json.encode_any({ trap = 0, sleep_ms = 20000,
    started = tmp .. "/compiling", trapped = tmp .. "/clang-ended" }))))
  assert(Fake.place(probe, tmp .. "/compile", assert(Json.encode_any({ trap = 0, sleep_ms = 20000,
    starts = tmp .. "/clang", trapped = tmp .. "/ended" }))))
  assert(Fake.place(probe, tmp .. "/zig-for-test", assert(Json.encode_any({
    starts = tmp .. "/compile", sleep_ms = 20000 }))))
  local started = Test.cosmic({ "--standalone", script, "build" }, { timeout_ns = Child.FOREVER,
    env = { COSMIC_ZIG = "zig-for-test", PATH = tmp, XDG_CACHE_HOME = tmp .. "/cache" },
    stdout = "capture", stderr = "capture", process_group = false,
  })
  local h <close> = assert(Child.start(started.argv, started.options))
  assert(holds(tmp .. "/compiling", ""), "the compile never started")
  assert(sys.kill(h.pid, sys.SIGINT))
  local result = assert(h:wait(Clock.seconds(20)))
  assert(result.signal == sys.SIGINT, tostring(result.code) .. " " .. tostring(result.stderr))
  -- The SIGINT itself, and not the SIGTERM a fake's end sends what it started.
  for _, ended in ipairs({ "/ended", "/clang-ended" }) do
    assert(holds(tmp .. ended, tostring(sys.SIGINT)), ended .. ": the signal passed on did not end it")
  end
end

--- A build of the boot step holds the checkout's rebuild lock while zig
--- runs, so a `cosmic test` run or a rebuild in the checkout waits for
--- it, and hands it on to zig, whose bridge writes the projection holding
--- it (internal/build/writer.tl): the fake zig records the variable, and
--- waits while this test finds the lock busy.
local function test_a_boot_holds_the_lock_and_hands_it_on(tmp: string)
  local script = bare_root(tmp)
  local root = tmp .. "/root"
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", assert(Json.encode_any({
    handed = tmp .. "/handed", wait_for = tmp .. "/go" }))))
  local env: mut {string:string} = { COSMIC_ZIG = "zig-for-test", PATH = tmp, XDG_CACHE_HOME = tmp .. "/cache" }
  local build_home = Env.get("COSMIC_BUILD_HOME")
  if build_home ~= nil then env["COSMIC_BUILD_HOME"] = build_home end
  local started = Test.cosmic({ "--standalone", script, "build", "boot" }, { timeout_ns = Child.FOREVER,
    env = env,
    stdout = "capture", stderr = "capture",
  })
  local h = assert(Child.start(started.argv, started.options))
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  local handed: string? = nil
  while handed == nil and Clock.monotonic_ns() < deadline do
    local got, _ = Fs.read(tmp .. "/handed")
    handed = got
    if handed == nil then assert(sys.nanosleep(Clock.ms(20))) end
  end
  local taken, trouble = rebuild_lock.take(root, 0, "test")
  if taken == "held" then rebuild_lock.release() end
  assert(Fs.write(tmp .. "/go", ""))
  local result = assert(h:wait(Clock.seconds(20)))
  assert(result.ok, tostring(result.stderr))
  local named = tostring(handed):match("^%[(.*)%]\n$")
  local given, _ = sys.stat(named or "")
  local own, _ = sys.stat(build_paths.resolve(root).lock)
  assert(given ~= nil and own ~= nil and given.ino == own.ino and given.dev == own.dev,
    "the boot handed on no lock of its tree: " .. tostring(handed))
  assert(taken == "busy", "the boot's lock was taken under it: " .. tostring(taken) .. " " .. trouble)
  assert(rebuild_lock.take(root, 0, "test") == "held", "the boot left the lock held")
  rebuild_lock.release()
end

--- How `bin/zig build boot` from `script` ended, with `more` in its environment.
local function booted(tmp: string, script: string, more: {string:string}): Child.Result
  local env: mut {string:string} = { PATH = tmp, XDG_CACHE_HOME = tmp .. "/cache", COSMIC_BUILD_HOME = tmp .. "/builds" }
  for name, value in pairs(more) do
    env[name] = value
  end
  local started = Test.cosmic({ "--standalone", script, "build", "boot" }, { env = env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  return (assert(Child.run(started.argv, started.options)))
end

--- A boot on a release's core that a source moved under is run again, whatever it ended with, and ends the boot
--- itself. The stand-in for internal/build/seeded_boot.tl counts its runs in a file, and edits a source and fails in the first.
local function test_a_seeded_boot_a_source_moved_under_is_run_again(tmp: string)
  local script = bare_root(tmp)
  assert(Fs.write(tmp .. "/root/internal/build/seeded_boot.tl", string.format([[
local Fs = require("cosmic.fs")

local record SeededBoot
end

function SeededBoot.main(_argv: {string}): integer
  local runs = (Fs.read(%q) or "") .. "x"
  assert(Fs.write(%q, runs))
  if #runs > 1 then return 0 end
  assert(Fs.write(%q, "edited"))
  return 1
end

return SeededBoot
]], tmp .. "/runs", tmp .. "/runs", tmp .. "/root/build.zig")))
  local result = booted(tmp, script, {})
  assert(result.code == 0, result.stderr)
  assert(assert(Fs.read(tmp .. "/runs")) == "xx", result.stderr)
  assert((result.stderr or ""):find("sources changed during the build: build.zig; building again", 1, true), result.stderr)
end

--- A mark an earlier boot's stage left does not make a boot that failed before its own stage one that refused the tree.
local function test_a_boot_that_fails_forgets_an_earlier_refusal(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", '{"code":1}'))
  local environment = { COSMIC_ZIG = tmp .. "/zig-for-test" }
  assert(booted(tmp, script, environment).code == 1)
  local marks: mut {string} = {}
  for _, path in ipairs(assert(Fs.walk(tmp .. "/builds"))) do
    if String.ends_with(path, "/rebuild.lock") then
      marks[#marks + 1] = tmp .. "/builds/" .. path:gsub("rebuild%.lock$", "carried.db.refused")
    end
  end
  assert(#marks == 1, "one build directory was made")
  for _, mark in ipairs(marks) do
    assert(Fs.write(mark, ""))
  end
  local again = booted(tmp, script, environment)
  assert(again.code == 1, tostring(again.code) .. ": " .. tostring(again.stderr))
end

local function test_other_subcommands_accept_cache_directories_not_yet_created(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", "{}"))
  local project, shared = tmp .. "/new-project", tmp .. "/new-global"
  local started = Test.cosmic({ "--standalone", script, "version" }, {
    env = { COSMIC_ZIG = tmp .. "/zig-for-test", COSMIC_ZIG_CACHE = project,
      COSMIC_ZIG_GLOBAL_CACHE = shared }, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(30),
  })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, result.stderr)
  assert(not assert(Fs.status(project)).exists and not assert(Fs.status(shared)).exists)
  assert(not assert(Fs.status(tmp .. "/root/o")).exists)
end

local function test_a_build_repairs_a_manifest_whose_contents_do_not_match_its_name(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", "{}"))
  local project = tmp .. "/project"
  local started = Test.cosmic({ "--standalone", script, "build" }, {
    env = { COSMIC_ZIG = tmp .. "/zig-for-test", COSMIC_ZIG_CACHE = project,
      COSMIC_ZIG_GLOBAL_CACHE = tmp .. "/global", COSMIC_BUILD_HOME = tmp .. "/builds" },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
  })
  local first = assert(Child.run(started.argv, started.options))
  assert(first.ok, first.stderr)
  local manifest = project .. "/cosmic-vendor/manifest-" .. Hash.hex_sha256("") .. ".tsv"
  assert(assert(Fs.read(manifest)) == "")
  assert(Fs.write(manifest, "incomplete manifest"))
  local second = assert(Child.run(started.argv, started.options))
  assert(second.ok, second.stderr)
  assert(assert(Fs.read(manifest)) == "")
end

--- A build dates the manifest it names, and once a day removes the manifests and patched trees no build dated for
--- thirty days.
local function test_a_build_retires_the_manifests_and_trees_no_build_names(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", "{}"))
  local vendor = tmp .. "/project/cosmic-vendor"
  assert(Fs.mkdirs(vendor))
  local now = Clock.now_ns() // Clock.seconds(1)
  local tree = "lib-" .. ("b"):rep(64)
  assert(Fs.mkdirs(vendor .. "/" .. tree))
  local own = "manifest-" .. Hash.hex_sha256("") .. ".tsv"
  local old = "manifest-" .. ("a"):rep(64) .. ".tsv"
  for _, name in ipairs({ own, old, tree .. ".used", "notes.tsv" }) do
    assert(Fs.write(vendor .. "/" .. name, ""))
    assert(sys.utimensat(vendor .. "/" .. name, nil, nil, now - 40 * 24 * 3600, 0))
  end
  local started = Test.cosmic({ "--standalone", script, "build" }, {
    env = { COSMIC_ZIG = tmp .. "/zig-for-test", COSMIC_ZIG_CACHE = tmp .. "/project",
      COSMIC_ZIG_GLOBAL_CACHE = tmp .. "/global", COSMIC_BUILD_HOME = tmp .. "/builds" },
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
  })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, result.stderr)
  local left = " " .. table.concat(assert(Fs.list(vendor)), " ") .. " "
  assert(not left:find(old, 1, true) and not left:find(tree, 1, true), left)
  assert(left:find(" " .. own .. " ", 1, true) ~= nil and left:find(" notes.tsv ", 1, true) ~= nil, left)
  assert(assert(sys.lstat(vendor .. "/" .. own)).mtime >= now, "the manifest a build names was not dated")
end

local function test_boot_refuses_an_install_prefix_that_would_name_another_lock(tmp: string)
  local script = bare_root(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, tmp .. "/zig-for-test", "{}"))
  for _, args in ipairs({ { "build", "boot", "--prefix", tmp .. "/other" },
      { "build", "sanitized", "--prefix=" .. tmp .. "/other" },
      { "build", "boot", "-p", tmp .. "/other" } }) do
    local words = { "--standalone", script }
    for _, word in ipairs(args) do
      words[#words + 1] = word
    end
    local started = Test.cosmic(words, {
      env = { COSMIC_ZIG = tmp .. "/zig-for-test" },
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
    })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.code == 2)
    assert((result.stderr or ""):find("do not pass --prefix or -p", 1, true))
  end
  assert(not assert(Fs.status(tmp .. "/other")).exists)
  assert(not assert(Fs.status(tmp .. "/root/o")).exists)
end
