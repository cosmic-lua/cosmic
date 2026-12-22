--- [`internal/build/zig.tl`]'s parts that need no network: pin parsing, the host
--- triple, argument rewriting, root detection, `PATH` lookup, the exit
--- statuses a failed exec means, the cache hit, and the snapshots that
--- catch a source edited while a build runs, the rebuild lock a boot
--- holds, and what [`Zig.run`] returns for a fake zig
--- ([`cosmic.fake`]). The tests
--- that start bin/zig are internal/build/zig_tool_test.tl's.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")
local rebuild_lock = require("internal.build.rebuild_lock")
local Fake = require("cosmic.fake")
local Json = require("cosmic.json")
local _ = require("internal.build.tool_fake")
local Zig = require("internal.build.zig")
local Child = require("cosmic.child")
local test_child = require("internal.build.test_child")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- The program itself (`tool`), which runs the child below, started past its launcher so that no host program is read.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_read_pin_parses_version_and_hosts()
  local pin = assert(Zig.read_pin(
    "version 0.16.0\n" ..
      "x86_64-linux 70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00\n" ..
      "aarch64-macos b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489\n"))
  assert(pin.version == "0.16.0")
  assert(pin.shas["x86_64-linux"] ==
      "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00")
  assert(pin.shas["aarch64-macos"] ==
      "b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489")
  assert(pin.shas["aarch64-linux"] == nil)
end

local function test_read_pin_ignores_trailing_blanks_and_keeps_the_first_line()
  local pin = assert(Zig.read_pin(
    "version 0.16.0  \r\nx86_64-linux abc \r\nx86_64-linux def\nversion 9\n"))
  assert(pin.version == "0.16.0")
  assert(pin.shas["x86_64-linux"] == "abc")
end

local function test_read_pin_requires_a_version_line()
  local pin, trouble = Zig.read_pin("x86_64-linux abc\n")
  assert(pin == nil)
  assert(trouble:find("version", 1, true) ~= nil)
end

local function test_host_normalizes_uname()
  assert(Zig.host("Linux", "x86_64") == "x86_64-linux")
  assert(Zig.host("Linux", "aarch64") == "aarch64-linux")
  assert(Zig.host("Linux", "amd64") == "x86_64-linux")
  assert(Zig.host("Darwin", "arm64") == "aarch64-macos")
end

local function test_host_refuses_what_zig_is_not_pinned_for()
  local triple, trouble = Zig.host("Windows_NT", "x86_64")
  assert(triple == nil and trouble:find("Windows_NT", 1, true) ~= nil)
  triple, trouble = Zig.host("Linux", "riscv64")
  assert(triple == nil and trouble:find("riscv64", 1, true) ~= nil)
end

local function test_host_agrees_with_the_running_host()
  local names = assert(sys.uname())
  local triple = assert(Zig.host(names.sysname, names.machine))
  assert(triple:match("^[%w_]+%-[%w_]+$") ~= nil)
end

local function test_build_args_adds_cache_flags_only_for_build()
  local got = Zig.build_args("/repo", "/cache/zig-project", "/repo/o", { "build", "-Doptimize=ReleaseFast" }, 4)
  assert(#got == 10)
  assert(got[1] == "build")
  assert(got[2] == "--build-file" and got[3] == "/repo/build.zig")
  assert(got[4] == "--cache-dir" and got[5] == "/cache/zig-project")
  assert(got[6] == "--prefix" and got[7] == "/repo/o")
  assert(got[8] == "--cache-poison=disallowed")
  assert(got[9] == "-j8")
  assert(got[10] == "-Doptimize=ReleaseFast")
end

-- Twice the processors, at least 8: under zig's default the three targets'
-- vendored compiles run one after another.
local function test_build_args_run_steps_past_the_processor_count()
  assert(Zig.build_jobs(1) >= 8)
  assert(Zig.build_jobs(16) >= 32)
  local got = Zig.build_args("/repo", "/cache/zig-project", "/repo/o", { "build", "boot" }, 16)
  assert(got[9] == "-j" .. tostring(Zig.build_jobs(16)) and got[10] == "boot")
end

local function test_build_args_keep_the_callers_jobs()
  local got = Zig.build_args("/repo", "/cache/zig-project", "/repo/o", { "build", "-j2", "boot" }, 16)
  assert(#got == 10)
  assert(got[9] == "-j2" and got[10] == "boot")
end

--- A patched zig library is named by its records' names and bytes, in
--- name order whatever order they are given in, so an edit names a new one.
local function test_lib_key_names_the_records()
  local key = Zig.lib_key({ ["01-a.txt"] = "one", ["02-b.txt"] = "two" })
  assert(#key == 16 and key:match("^%x+$") ~= nil)
  assert(Zig.lib_key({ ["02-b.txt"] = "two", ["01-a.txt"] = "one" }) == key)
  assert(Zig.lib_key({ ["01-a.txt"] = "one", ["02-b.txt"] = "two!" }) ~= key)
  assert(Zig.lib_key({ ["01-a.txt"] = "one", ["03-b.txt"] = "two" }) ~= key)
  assert(Zig.lib_key({ ["01-a.txt"] = "one" }) ~= key)
end

--- Only `build boot` and nothing else is the boot a release's core can
--- stand in for: every core, the checked core and a flag of zig's are not.
local function test_only_a_plain_boot_is_tried_on_a_releases_core()
  assert(Zig.plain_boot({ "build", "boot" }))
  assert(not Zig.plain_boot({ "build", "boot", "-Dboot-cores=all" }))
  assert(not Zig.plain_boot({ "build", "sanitized" }))
  assert(not Zig.plain_boot({ "build", "boot", "--summary", "all" }))
  assert(not Zig.plain_boot({ "build" }))
  assert(not Zig.plain_boot({ "cc", "boot" }))
end

local function test_build_args_passes_other_subcommands_through()
  local got = Zig.build_args("/repo", "/cache/zig-project", "/repo/o", { "version" }, 4)
  assert(#got == 1 and got[1] == "version")
end

--- A zig command other than `build` runs with zig's caches where `build`
--- puts them, unless the caller names its own.
local function test_other_subcommands_use_the_build_s_caches()
  local got = Zig.passthrough_environment("/repo/o", { COSMIC_ZIG_GLOBAL_CACHE = "/g",
    COSMIC_ZIG_CACHE = "/p", PATH = "/bin" })
  assert(got["ZIG_GLOBAL_CACHE_DIR"] == "/g" and got["ZIG_LOCAL_CACHE_DIR"] == "/p" and
      got["PATH"] == "/bin")
  local kept = Zig.passthrough_environment("/repo/o", { COSMIC_ZIG_GLOBAL_CACHE = "/g",
    COSMIC_ZIG_CACHE = "/p", ZIG_GLOBAL_CACHE_DIR = "/mine" })
  assert(kept["ZIG_GLOBAL_CACHE_DIR"] == "/mine" and kept["ZIG_LOCAL_CACHE_DIR"] == "/p")
end

--- `zig build` finds its global cache only in the environment, and
--- uses the shared one whatever the caller named.
local function test_build_names_its_global_cache_in_the_environment()
  local got = Zig.build_environment("/g", "/zig", { ZIG_GLOBAL_CACHE_DIR = "/mine", PATH = "/bin" })
  assert(got["ZIG_GLOBAL_CACHE_DIR"] == "/g" and got["PATH"] == "/bin")
end

--- build.zig's link of the vendored libraries starts the zig that runs,
--- whatever the caller's variable names.
local function test_build_names_the_zig_that_runs()
  local got = Zig.build_environment("/g", "/pinned/zig", { COSMIC_ZIG_PROGRAM = "/mine" })
  assert(got["COSMIC_ZIG_PROGRAM"] == "/pinned/zig")
end

--- `zig build` compiles its maker in Debug, which a cache restored on
--- another CPU model compiles again in seconds rather than minutes.
local function test_build_compiles_its_maker_in_debug()
  assert(Zig.build_environment("/g", "/zig", {})["ZIG_DEBUG_CMD"] == "1")
end

-- The global cache is shared: named outright, else in this user's cache
-- directory, and in the checkout only when there is no cache directory.
local function test_global_cache_is_named_then_shared_then_local(tmp: string)
  assert(Zig.global_cache("/repo/o", { COSMIC_ZIG_GLOBAL_CACHE = "/ci/zig-global",
    XDG_CACHE_HOME = tmp }) == "/ci/zig-global")
  assert(Zig.global_cache("/repo/o", { XDG_CACHE_HOME = tmp }) == tmp .. "/cosmic/zig-global")
  assert(Zig.global_cache("/repo/o", {}) == "/repo/o/zig-global")
end

-- The project cache is shared as the global one is: a fresh worktree then
-- compiles nothing under vendor/ that another checkout already has.
local function test_project_cache_is_named_then_shared_then_local(tmp: string)
  assert(Zig.project_cache("/repo/o", { COSMIC_ZIG_CACHE = "/ci/zig-cache",
    XDG_CACHE_HOME = tmp }) == "/ci/zig-cache")
  assert(Zig.project_cache("/repo/o", { XDG_CACHE_HOME = tmp }) == tmp .. "/cosmic/zig-project")
  assert(Zig.project_cache("/repo/o", {}) == "/repo/o/zig-cache")
end

local function test_repo_root_from_the_scripts_own_path(tmp: string)
  assert(Fs.mkdirs(tmp .. "/repo/internal/build"))
  assert(Fs.write(tmp .. "/repo/internal/build/zig.tl", "-- fake"))
  local root = assert(Zig.repo_root(tmp .. "/repo/internal/build/zig.tl"))
  assert(root == assert(Fs.absolute(tmp .. "/repo")))
end

local function test_resolve_searches_path_for_a_bare_name(tmp: string)
  assert(Fs.mkdirs(tmp .. "/a"))
  assert(Fs.mkdirs(tmp .. "/b"))
  assert(Fs.write(tmp .. "/a/tool", "not executable", 0x1a4))
  assert(Fs.write(tmp .. "/b/tool", "#!/bin/sh\n", 0x1ed))
  local path = tmp .. "/missing:" .. tmp .. "/a:" .. tmp .. "/b"
  local found, _ = Zig.resolve("tool", path)
  assert(found == tmp .. "/b/tool", found)
  -- A name with a slash is used as it is, never searched for.
  local spelled, _ = Zig.resolve("./tool", path)
  assert(spelled == "./tool")
end

local function test_resolve_tells_a_missing_name_from_an_unrunnable_one(tmp: string)
  local none, missing = Zig.resolve("no-such-tool", tmp)
  assert(none == nil and missing == 127, tostring(missing))
  assert(Fs.write(tmp .. "/plain", "not executable", 0x1a4))
  local refused, denied = Zig.resolve("plain", tmp)
  assert(refused == nil and denied == 126, tostring(denied))
end

--- A seeded boot that booted, or whose stage the tree's checker refused (internal/build/seeded_boot.tl's `refused`),
--- ends the boot, the second with a status of its own; any other status leaves it to zig, which
--- would only say a refusal's findings again.
local function test_a_seeded_refusal_ends_the_boot()
  assert(Zig.seeded_status(0) == 0)
  assert(Zig.seeded_status(3) == Zig.refused_status and Zig.refused_status == 5)
  for _, status in ipairs({ 1, 2, 4 }) do
    assert(Zig.seeded_status(status) == nil, tostring(status))
  end
end

--- A boot with zig learns that its stage refused the tree from the mark the stage leaves in the build directory
--- (internal/build/paths.tl's [`Layout.refused`], where internal/build/boot.tl writes it), which zig's own exit of 1
--- does not say: no mark, no refusal.
local function test_a_stage_s_refusal_is_its_mark_in_the_build_directory(tmp: string)
  assert(not Zig.stage_refused(tmp), "a build directory with no mark was refused")
  assert(Fs.write(build_paths.under(tmp).refused, ""))
  assert(Zig.stage_refused(tmp), "the mark was not read as a refusal")
  assert(not Zig.stage_refused(tmp .. "/missing"), "a missing build directory was refused")
end

local function test_exec_status_is_the_shells()
  assert(Zig.exec_status(sys.ENOENT) == 127)
  assert(Zig.exec_status(sys.EACCES) == 126)
end

local SHA_A <const> = "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00"
local SHA_B <const> = "ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17"

local function test_install_name_holds_the_version_host_and_a_sha_prefix()
  local pin: Zig.Pin = { version = "0.16.0", shas = { ["x86_64-linux"] = SHA_A } }
  assert(Zig.install_name(pin, "x86_64-linux") == "0.16.0-x86_64-linux-70e49664a74374b4")
  local none, trouble = Zig.install_name(pin, "aarch64-linux")
  assert(none == nil and trouble == "names no sha256 for aarch64-linux", trouble)
  for _, malformed in ipairs({ "../../etc", SHA_A:sub(2), SHA_A .. "0" }) do
    pin.shas["aarch64-linux"] = malformed
    local bad, why = Zig.install_name(pin, "aarch64-linux")
    assert(bad == nil and why:find("64 hex digits", 1, true) ~= nil, malformed .. ": " .. why)
  end
  -- A sha written in capitals names the same install.
  pin.shas["aarch64-linux"] = SHA_A:upper()
  assert(Zig.install_name(pin, "aarch64-linux") == "0.16.0-aarch64-linux-70e49664a74374b4")
end

--- A root holding only a [`bin/zig.pin`] naming `sha256` for this host.
local function pinned_root(dir: string, version: string, sha256: string): string
  local names = assert(sys.uname())
  local host = assert(Zig.host(names.sysname, names.machine))
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.write(dir .. "/bin/zig.pin", "version " .. version .. "\n" .. host .. " " .. sha256 .. "\n"))
  return dir
end

local function test_a_pin_whose_sha256_alone_changed_names_another_install(tmp: string)
  local old = assert(Zig.pinned_install(pinned_root(tmp .. "/old", "0.16.0", SHA_A), "/cache"))
  local new = assert(Zig.pinned_install(pinned_root(tmp .. "/new", "0.16.0", SHA_B), "/cache"))
  assert(old.path ~= new.path, old.path)
  local again = assert(Zig.pinned_install(pinned_root(tmp .. "/again", "0.16.0", SHA_A), "/cache"))
  assert(again.path == old.path, again.path)
end

local function test_ensure_installed_is_a_cache_hit_when_zig_is_already_there(tmp: string)
  local install = tmp .. "/cache/0.16.0-x86_64-linux"
  assert(Fs.mkdirs(install))
  assert(Fs.write(install .. "/zig", "#!/bin/sh\necho fake\n", 0x1ed))
  -- No sha for the host and no root to fetch from: a miss would fail loudly.
  local pin: Zig.Pin = { version = "0.16.0", shas = {} }
  local zig = assert(Zig.ensure_installed(tmp .. "/root", tmp .. "/cache", install, pin, "x86_64-linux"))
  assert(zig == install .. "/zig")
end

--- A small tree shaped like the repository's, with a file in each
--- place a build reads and in each place it does not.
local function sources(tmp: string): string
  local root = tmp .. "/repo"
  for _, dir in ipairs({ "core", "vendor/lua", "test/portable", "doc/guides/internal/deep", "o", "ci",
      "bin", ".git" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  for _, file in ipairs({ "build.zig", "bin/zig.pin", "core/a.c", "vendor/lua/lua.c",
      "test/portable/probe.c", "test/unit_test.tl", "doc/guides/start.md", "doc/design.md",
      "doc/guides/internal/how.md", "doc/guides/internal/deep/far.md",
      "o/build.db", "ci/run.tl", "bin/zig", ".git/HEAD", "test/notes.txt" }) do
    assert(Fs.write(root .. "/" .. file, "text"))
  end
  return root
end

local function test_snapshot_holds_what_a_build_reads_and_nothing_else(tmp: string)
  local seen = assert(Zig.snapshot(sources(tmp)))
  local paths: mut {string} = {}
  for path in pairs(seen) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  assert(table.concat(paths, " ") == "bin/zig.pin build.zig core/a.c doc/guides/internal/how.md doc/guides/start.md " ..
      "test/portable/probe.c test/unit_test.tl vendor/lua/lua.c", table.concat(paths, " "))
end

local function test_snapshot_follows_a_link_as_staging_does(tmp: string)
  local root = sources(tmp)
  assert(Fs.mkdirs(tmp .. "/shared"))
  assert(Fs.write(tmp .. "/shared/b.c", "text"))
  assert(Fs.symlink("../../shared", root .. "/core/shared"))
  local seen = assert(Zig.snapshot(root))
  assert(seen["core/shared/b.c"] ~= nil, "a file reached through a link was not watched")
end

local function test_a_file_whose_size_changed_is_named(tmp: string)
  local root = sources(tmp)
  local before = assert(Zig.snapshot(root))
  assert(Fs.write(root .. "/core/a.c", "text, and a comment"))
  local moved = Zig.changed(before, (assert(Zig.snapshot(root))))
  assert(#moved == 1 and moved[1] == "core/a.c", table.concat(moved, " "))
end

local function test_a_file_whose_mtime_alone_changed_is_named(tmp: string)
  local root = sources(tmp)
  assert(Fs.set_mtime(root .. "/vendor/lua/lua.c", 1000000000))
  local before = assert(Zig.snapshot(root))
  assert(Fs.set_mtime(root .. "/vendor/lua/lua.c", 1000000001))
  local moved = Zig.changed(before, (assert(Zig.snapshot(root))))
  assert(#moved == 1 and moved[1] == "vendor/lua/lua.c", table.concat(moved, " "))
end

local function test_added_and_removed_files_are_named_and_unread_ones_are_not(tmp: string)
  local root = sources(tmp)
  local before = assert(Zig.snapshot(root))
  assert(Fs.write(root .. "/core/b.h", "new"))
  assert(Fs.remove(root .. "/test/portable/probe.c"))
  assert(Fs.write(root .. "/o/build.db", "the build's own output, rewritten"))
  assert(Fs.write(root .. "/doc/design.md", "prose, rewritten"))
  local moved = Zig.changed(before, (assert(Zig.snapshot(root))))
  assert(table.concat(moved, " ") == "core/b.h test/portable/probe.c", table.concat(moved, " "))
end

local function test_an_unchanged_tree_moves_nothing(tmp: string)
  local root = sources(tmp)
  local before = assert(Zig.snapshot(root))
  assert(#Zig.changed(before, (assert(Zig.snapshot(root)))) == 0)
end

local function test_race_report_names_five_paths_then_counts_the_rest()
  assert(Zig.race_report({ "core/a.c" }) ==
      "sources changed during the build: core/a.c; run it again")
  local many: mut {string} = {}
  for i = 1, 8 do
    many[i] = "core/" .. tostring(i) .. ".c"
  end
  assert(Zig.race_report(many) == "sources changed during the build: " ..
      "core/1.c, core/2.c, core/3.c, core/4.c, core/5.c and 3 more; run it again",
    Zig.race_report(many))
end

local function test_a_build_a_source_moved_during_is_run_again_and_only_so_often(tmp: string)
  local root = sources(tmp)
  local record Held
    mut runs: integer
    mut edits: integer
  end
  local held: Held = { runs = 0, edits = 0 }
  -- Each of the first `racing` runs is made to race an edit, as the
  -- command of one does in passing.
  local function build(racing: integer, status: integer): integer, integer
    held.runs, held.edits = 0, 0
    local result = Zig.watched_build(root, function(): {string}?
      held.edits = held.edits + 1
      if held.edits <= racing then
        assert(Fs.write(root .. "/core/a.c", "edit " .. tostring(held.edits)))
      end
      return { "zig" }
    end, function(_argv: {string}): integer
      held.runs = held.runs + 1
      return status
    end)
    return result, held.runs
  end
  local status, ran = build(0, 0)
  assert(status == 0 and ran == 1, "an undisturbed build ran " .. tostring(ran))
  status, ran = build(1, 0)
  assert(status == 0 and ran == 2, "a build disturbed once ran " .. tostring(ran))
  status, ran = build(9, 0)
  assert(status ~= 0 and ran == 3, "a build always disturbed ran " .. tostring(ran))
  status, ran = build(9, 7)
  assert(status == 7 and ran == 1, "a build that failed ran " .. tostring(ran))
end

local function test_run_answers_as_the_child_did(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  -- One copy, given each time anew: a checked core's copy is 39.5 MB.
  local zig = tmp .. "/zig"
  assert(Fake.place(probe, zig, "{}"))
  assert(Zig.run({ zig }) == 0)
  assert(Fs.write(zig .. ".do", '{"code":3}'))
  assert(Zig.run({ zig }) == 3)
  assert(Fs.write(zig .. ".do", '{"signal":"KILL"}'))
  assert(Zig.run({ zig }) == 128 + sys.SIGKILL)
end

local function test_run_passes_on_a_signal_sent_to_it_alone(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  -- The child has this process interrupted, as a `kill -INT` aimed at
  -- bin/zig alone would; the child hears of it only if it is passed on.
  assert(Fake.place(probe, tmp .. "/zig", assert(Json.encode_any({ trap = 42, signal = "INT",
    pid = sys.getpid(), sleep_ms = 10000 }))))
  local started = Clock.monotonic_ns()
  local status = Zig.run({ tmp .. "/zig" })
  assert(status == 42, tostring(status))
  assert(Clock.monotonic_ns() - started < 5 * 1000 * 1000 * 1000)
end

--- A build of the boot step holds the checkout's rebuild lock, as a
--- `cosmic test` run and a rebuild of the tool do (internal.build.rebuild_lock),
--- to its end; a build of any other step takes none.
local function test_boot_steps_need_the_rebuild_lock()
  assert(Zig.boots({ "build", "boot" }))
  assert(Zig.boots({ "build", "cores", "boot" }))
  assert(Zig.boots({ "build", "sanitized" }))
  assert(not Zig.boots({ "build", "cores" }))
  assert(not Zig.boots({ "boot" }))
end

--- internal/build/zig.tl, which keeps its own copy of internal/build/rebuild_lock.tl's
--- roles and of how it reads the holder file, names a holder of the lock
--- as that module does: each role, one it does not know, none, and a pid
--- no live process has or this one's own.
local function test_a_boot_names_a_holder_as_the_tool_does(tmp: string)
  local root = tmp .. "/tree"
  assert(support.build_dir(root))
  local contents: mut {string} = { "1\nnone\n", "1\n", "", "x\ntest\n",
    tostring(sys.getpid()) .. "\ntest\n" }
  for _, role in ipairs({ "test", "rebuild", "write" }) do
    contents[#contents + 1] = "1\n" .. role .. "\n"
  end
  for _, text in ipairs(contents) do
    local file = support.build_dir(root) .. "/rebuild.lock.pid"
    assert(Fs.write(file, text))
    -- Ten minutes old, as the time a holder has held the lock would be
    -- said; these pids name no process here, so neither says one.
    assert(Fs.set_mtime(file, Clock.now_ns() // Clock.seconds(1) - 600))
    local output = build_paths.required(root)
    assert(Zig.holder(output) == rebuild_lock.holder(root), text .. ": " ..
        Zig.holder(output) .. " against " .. rebuild_lock.holder(root))
  end
end

--- A boot names a live holder with how long it has held the lock, the
--- age of its file, as internal/build/rebuild_lock.tl does: whole minutes past
--- two, seconds before.
local function test_a_boot_says_how_long_a_holder_has_held_the_lock(tmp: string)
  local root = tmp .. "/tree"
  assert(support.build_dir(root))
  local started = Test.cosmic({ "-e", 'assert(require("cosmic.clock").sleep(60000000000))' },
    { timeout_ns = Child.FOREVER, cwd = tmp, env = Test.environment(), process_group = true })
  local sleeper <close> = assert(Child.start(started.argv, started.options))
  local file = support.build_dir(root) .. "/rebuild.lock.pid"
  assert(Fs.write(file, tostring(sleeper.pid) .. "\ntest\n"))
  local output = build_paths.required(root)
  local now = Clock.now_ns() // Clock.seconds(1)
  assert(Fs.set_mtime(file, now - 270))
  local long, tool_long = Zig.holder(output), rebuild_lock.holder(root)
  assert(Fs.set_mtime(file, now - 30))
  local short, tool_short = Zig.holder(output), rebuild_lock.holder(root)
  assert(long == "another cosmic run (pid " .. tostring(sleeper.pid) ..
      ") in this checkout is running its tests (it has held the lock for 4 min)", long)
  assert(long == tool_long, tool_long)
  for _, said in ipairs({ short, tool_short }) do
    assert(said:find("is running its tests (it has held the lock for 3", 1, true) and said:find(" s)", 1, true), said)
  end
end

--- A lock file this process cannot write would lock nothing (SQLite
--- opens it read-only), so a boot refuses it, saying why, rather than
--- build unheld. Run as root, which writes it anyway, the test is
--- skipped.
local function test_a_boot_refuses_a_lock_file_it_cannot_write(tmp: string)
  local root = tmp .. "/tree"
  assert(support.build_dir(root))
  assert(Fs.write(support.build_dir(root) .. "/rebuild.lock", "", 0x124))
  local fd, _ = sys.open(support.build_dir(root) .. "/rebuild.lock", sys.O_RDWR, 0)
  if fd ~= nil then
    assert(sys.close(fd))
    Test.skip("this process is root, which writes whatever the mode says, so a mode holds no root back")
    return
  end
  local status = Zig.with_lock(build_paths.required(root), {}, function(): integer
    error("a boot ran without a writable lock")
  end)
  assert(status == 1)
end

local function test_boot_lock_classifies_the_begin_result_not_its_reason(tmp: string)
  local real_open, real_kind = Sqlite.open, sys.flock_kind
  sys.flock_kind = function(_fd: integer): (string) | (nil, string, integer) -- checked: field_fixed
    return "apart"
  end
  local outcomes: {Failure} = {
    Failure.coded("another connection owns it", Sqlite.BUSY, Sqlite.BUSY),
    Failure.coded("database table is locked", 6, 6),
    Failure.coded("busy appears in this unrelated failure", 1, 1),
    Failure.coded("interrupted", Sqlite.BUSY, Sqlite.BUSY, "cancelled"),
  }
  local statuses, attempts, closures: mut {integer}, mut {integer}, mut {integer} = {}, {}, {}
  -- A handle is a userdata whose methods live in its metatable's `__index`,
  -- the one table every handle shares: the lock gets a real handle, and the
  -- three methods it calls return what the outcome says for this test alone.
  local sample = assert(Sqlite.memory())
  local methods = (assert(getmetatable(sample)) as {string:any}).__index as {string:any} -- checked: cast_refused*2
  local real_busy, real_exec, real_close = methods.busy_timeout, methods.exec, methods.close
  local calls = 0
  local closes = 0
  local outcome: Failure?
  methods.busy_timeout = function(_self: any, ns: integer) assert(ns >= 0) end
  methods.exec = function(_self: any, sql: string): (true) | (nil, Failure)
    assert(sql == "BEGIN IMMEDIATE")
    calls = calls + 1
    if calls == 1 then
      local first = outcome
      assert(first ~= nil, "the loop sets the outcome before it takes the lock")
      return nil, first
    end
    return true
  end
  methods.close = function(self: any): boolean, string
    closes = closes + 1
    return (real_close as function(any): boolean, string)(self) -- checked: cast_refused
  end
  -- [`Sqlite.memory`] opens through [`Sqlite.open`], so the fake opens through the real one.
  Sqlite.open = function(_path: string, _opts?: Sqlite.OpenOptions): (Sqlite.Handle) | (nil, Failure) -- checked: field_fixed
    return real_open(":memory:", { writable = true })
  end
  for i, each in ipairs(outcomes) do
    outcome, calls, closes = each, 0, 0
    statuses[i] = Zig.with_lock(support.build_dir(tmp .. "/" .. tostring(i)), {}, function(_env: {string:string}): integer
      return 7
    end)
    attempts[#attempts + 1] = calls
    closures[#closures + 1] = closes
  end
  methods.busy_timeout, methods.exec, methods.close = real_busy, real_exec, real_close
  assert(sample:close())
  Sqlite.open, sys.flock_kind = real_open, real_kind -- checked: field_fixed*2
  assert(statuses[1] == 7 and attempts[1] == 2)
  assert(statuses[2] == 1 and attempts[2] == 1)
  assert(statuses[3] == 1 and attempts[3] == 1)
  assert(statuses[4] == 1 and attempts[4] == 1 and closures[4] == 1)
  assert(closures[1] == 1 and closures[2] == 1 and closures[3] == 1)
end

local function test_snapshot_names_a_same_size_rewrite_with_preserved_mtime(tmp: string)
  local root = sources(tmp)
  local path = root .. "/core/a.c"
  assert(Fs.set_mtime(path, 0, 0))
  local stat = sys.stat
  local tick = 1
  sys.stat = function(name: string): (sys.Stat) | (nil, string, integer) -- checked: field_fixed
    local st, trouble, errno = stat(name)
    if st == nil then return nil, trouble, errno end
    if name == path then
      return { ...st, ctime = 100, ctime_ns = tick }
    end
    return st
  end
  local ok, trouble = pcall(function()
    local was = assert(Fs.stat(path))
    local before = assert(Zig.snapshot(root))
    local fd = assert(Fs.open_write(path)):release()
    assert(Fs.put(fd, "next"))
    assert(Fs.close(fd))
    assert(Fs.set_mtime(path, 0, 0))
    local after = assert(Fs.stat(path))
    assert(was.ino == after.ino and was.size == after.size and
        was.mtime == after.mtime and was.mtime_ns == after.mtime_ns)
    -- A nanosecond-only change is distinct even on a coarse filesystem.
    tick = 2
    assert(table.concat(Zig.changed(before, (assert(Zig.snapshot(root)))), " ") == "core/a.c")
  end)
  sys.stat = stat -- checked: field_fixed
  assert(ok, tostring(trouble))
end

local function test_selected_output_controls_installation_and_lock(tmp: string)
  local root, output = tmp .. "/tree", tmp .. "/output"
  local args = Zig.build_args(root, tmp .. "/cache", output, { "build", "boot" }, 1, {})
  assert(args[6] == "--prefix" and args[7] == output)
  local status = Zig.with_lock(output, {}, function(env: {string:string}): integer
    assert(env["COSMIC_REBUILD_LOCK_HANDED"] == output .. "/rebuild.lock")
    do
      assert(assert(Fs.status(output .. "/rebuild.lock")).exists)
    end
    assert(Zig.holder(output):find("is rebuilding the tool", 1, true))
    return 7
  end)
  assert(status == 7)
  assert(not assert(Fs.status(root .. "/o")).exists)
end

local function test_cache_fallbacks_follow_selected_output()
  assert(Zig.global_cache("/selected", {}) == "/selected/zig-global")
  assert(Zig.project_cache("/selected", {}) == "/selected/zig-cache")
  local environment = Zig.passthrough_environment("/selected", {})
  assert(environment["ZIG_GLOBAL_CACHE_DIR"] == "/selected/zig-global")
  assert(environment["ZIG_LOCAL_CACHE_DIR"] == "/selected/zig-cache")
end

--- A raised error in the callback of [`Zig.with_lock`] must still let go of the lock: a descriptor left open holds the
--- rebuild lock for the life of the process.
local function test_with_lock_lets_go_when_the_callback_raises(tmp: string)
  local output = support.build_dir(tmp .. "/tree")
  assert(Zig.with_lock(output, {}, function(_env: {string:string}): integer return 0 end) == 0)
  local before = support.descriptors()
  local ok, trouble = pcall(Zig.with_lock, output, {}, function(_env: {string:string}): integer
    error("the callback raised")
  end)
  assert(not ok and tostring(trouble):find("the callback raised", 1, true) ~= nil, tostring(trouble))
  assert(support.descriptors() == before, "a descriptor of the lock stayed open")
  assert(Zig.with_lock(output, {}, function(_env: {string:string}): integer return 3 end) == 3)
  assert(support.descriptors() == before, "the lock leaked on the normal path")
end

--- [`Zig.run`] with a start that sends this process SIGTERM, which the run's guard catches, and then raises: the child
--- of internal/build/zig_signal_tool_test.tl, which shows the guard closed (delivering the signal) and not released.
test_child.register("raises_after_a_signal", function(_args: {string}): integer
  Child.start = function(_argv: {string}, _options?: Child.Options): (Child.Handle) | (nil, Failure) -- checked: field_fixed
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    error("the start raised")
  end
  local _ok, _why = pcall(Zig.run, { "/bin/true" })
  return 0
end)

--- A raise that leaves the supervision of [`Zig.run`] must close the signal guard, which delivers the signal it caught,
--- and not release it, which keeps the signal: the child is sent SIGTERM as the supervised start raises, and dies of it
--- once the guard closes. A release instead leaves it alive, so it exits 0. A guard left open would keep the
--- signal too.
local function test_run_delivers_the_signal_it_caught_when_supervising_raises(tmp: string)
  local started = Test.cosmic(test_child.words(tmp, "internal.build.zig_test", "raises_after_a_signal"),
    { env = {}, cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.signal == sys.SIGTERM,
    "the guard did not deliver SIGTERM: code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
end

--- [`Zig.retire_unused`] removes an install no run used for thirty days, with its stamp, and keeps the one in use, a
--- recent one, a file, and what the pattern does not name; one with no stamp is dated, not removed. A second pass the
--- same day does nothing, and a pass a day later removes what aged since.
local function test_retire_unused_removes_what_no_run_used_for_thirty_days(tmp: string)
  local day = 24 * 3600
  local now = Clock.now_ns() // Clock.seconds(1)
  local function make(name: string, used_days_ago?: integer)
    assert(Fs.mkdirs(tmp .. "/" .. name .. "/lib"))
    if used_days_ago ~= nil then
      assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
      assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - used_days_ago * day, 0))
    end
  end
  make("0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa", 40)
  make("0.17.0-x86_64-linux", 31)
  make("0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb", 40)
  make("0.17.1-x86_64-linux-cccccccccccccccc", 2)
  make("0.15.0-x86_64-linux-dddddddddddddddd")
  make(".scratch.abcdef", 90)
  assert(Fs.write(tmp .. "/0.14.0-file", "not a directory"))
  local removed = Zig.retire_unused(tmp, "0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb", "^%d", now)
  assert(table.concat(removed, " ") == "0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa 0.17.0-x86_64-linux", table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired .scratch.abcdef .scratch.abcdef.used 0.14.0-file 0.15.0-x86_64-linux-dddddddddddddddd " ..
      "0.15.0-x86_64-linux-dddddddddddddddd.used 0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb " ..
      "0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb.used 0.17.1-x86_64-linux-cccccccccccccccc " ..
      "0.17.1-x86_64-linux-cccccccccccccccc.used", left)
  make("0.16.1-x86_64-linux-eeeeeeeeeeeeeeee", 40)
  local spared = Zig.retire_unused(tmp, "", "^%d", now + 3600)
  assert(#spared == 0, table.concat(spared, " "))
  local later = Zig.retire_unused(tmp, "0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb", "^%d", now + 29 * day)
  assert(table.concat(later, " ") == "0.16.1-x86_64-linux-eeeeeeeeeeeeeeee 0.17.1-x86_64-linux-cccccccccccccccc",
    table.concat(later, " "))
end

--- A pass that died left a directory aside: once its pid is gone and the aside is an hour old, the next pass removes
--- it; a younger one may be a live pass's in another pid namespace, and stays.
local function test_retire_unused_removes_what_a_dead_pass_left_aside(tmp: string)
  assert(Fs.mkdirs(tmp .. "/0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa.retiring-99999999/lib"))
  assert(Fs.mkdirs(tmp .. "/0.16.0-x86_64-linux-bbbbbbbbbbbbbbbb.retiring-1/lib"))
  local now = Clock.now_ns() // Clock.seconds(1)
  local _ = Zig.retire_unused(tmp, "", "^%d", now)
  local young = table.concat(assert(Fs.list(tmp)), " ")
  assert(young == ".retired 0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa.retiring-99999999 " ..
      "0.16.0-x86_64-linux-bbbbbbbbbbbbbbbb.retiring-1", young)
  local _ = Zig.retire_unused(tmp, "", "^%d", now + 2 * 24 * 3600)
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired 0.16.0-x86_64-linux-bbbbbbbbbbbbbbbb.retiring-1", left)
end

--- A stamp whose directory is gone -- removed by hand, or never written -- is removed once it is thirty days old; a
--- younger one, or one beside its directory, stays.
local function test_retire_unused_removes_a_stamp_whose_directory_is_gone(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  local function stamp(name: string, days_ago: integer)
    assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
    assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - days_ago * 24 * 3600, 0))
  end
  stamp("lib-0123456789abcdef", 40)
  stamp("lib-1111111111111111", 2)
  stamp("lib-2222222222222222", 40)
  stamp("other", 40)
  assert(Fs.mkdirs(tmp .. "/lib-1111111111111111"))
  local _ = Zig.retire_unused(tmp, "lib-2222222222222222", "^lib%-%x+$", now)
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired lib-1111111111111111 lib-1111111111111111.used lib-2222222222222222.used other.used", left)
end

--- In the patched vendor trees' directory, [`Zig.PATCHED_TREE`] names the trees alone -- a hyphenated name's too --
--- and not the manifests, the scratch, or the gate: only a stale tree and its stamp go.
local function test_retire_unused_takes_only_stale_patched_trees(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  local key = string.rep("ab", 32)
  for _, name in ipairs({ "sqlite-ext-" .. key, "lua-" .. key, ".scratch.abc", "short-abc" }) do
    assert(Fs.mkdirs(tmp .. "/" .. name))
    assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
    assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - 40 * 24 * 3600, 0))
  end
  assert(Fs.write(tmp .. "/manifest-" .. key .. ".tsv", ""))
  assert(Fs.write(tmp .. "/.scratch-gate", ""))
  local removed = Zig.retire_unused(tmp, "", Zig.PATCHED_TREE, now)
  assert(table.concat(removed, " ") == "lua-" .. key .. " sqlite-ext-" .. key, table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired .scratch-gate .scratch.abc .scratch.abc.used manifest-" .. key .. ".tsv short-abc " ..
      "short-abc.used", left)
end

--- Beside an install, the pattern for patched libraries names `lib-<key>` alone: not zig's own `lib`, a stamp, or
--- anything else the install holds.
local function test_retire_unused_takes_only_stale_patched_libraries(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  for _, name in ipairs({ "lib", "lib-0123456789abcdef", "lib-fedcba9876543210", "doc" }) do
    assert(Fs.mkdirs(tmp .. "/" .. name))
    assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
    assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - 60 * 24 * 3600, 0))
  end
  local removed = Zig.retire_unused(tmp, "lib-fedcba9876543210", "^lib%-%x+$", now)
  assert(table.concat(removed, " ") == "lib-0123456789abcdef", table.concat(removed, " "))
end
