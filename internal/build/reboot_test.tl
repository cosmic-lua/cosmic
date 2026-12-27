local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local type Log = require("cosmic.log")
local paths = require("internal.build.paths")
local reboot = require("internal.build.reboot")
local FreshTool = require("internal.build.fresh_tool")
local Proc = require("cosmic.proc")
local tree = require("internal.build.tree")
local stale_reason = require("internal.build.stale_reason")
local rebuild = require("internal.build.rebuild")
local rebuild_lock = require("internal.build.rebuild_lock")
local artifact = require("internal.build.artifact")
local Fake = require("cosmic.fake")
local Json = require("cosmic.json")
local _ = require("internal.build.tool_fake")
local logger = require("internal.build.logger")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local sys = require("cosmic.sys")
local identity = require("internal.build.identity")
local importer = require("internal.build.importer")
local code_identity = require("internal.build.code_identity")

--- A core change boots unless COSMIC_AUTO_BOOT is "0".
--- How the test runner's tool, which is not built from any tree of a test, is seen at `root`, a tree it is told was
--- its own: it carries `root` as the tree it was built from.
local function seen_of(root: string): reboot.Seen
  return { tool = assert(Proc.executable()), environment = {}, meta = { built_from = assert(tree.built_from(root)) } }
end

local function test_auto_boot_unless_told_not_to()
  assert(reboot.auto_boot({}))
  assert(reboot.auto_boot({ COSMIC_AUTO_BOOT = "1" }))
  assert(not reboot.auto_boot({ COSMIC_AUTO_BOOT = "0" }))
end

--- The words a boot this tool starts hands bin/zig, after "bin/zig": its own
--- kind's ([`reboot.boot_command`]), as its prefix says it: a placeholder in
--- it, which the tool CI verifies has none, is a host-only boot's.
local function boot_words(): string
  local prefix, _ = artifact.trusted_prefix()
  local words = reboot.boot_command("bin/zig", prefix ~= nil and artifact.host_only(prefix))
  return table.concat(words, " "):sub(#"bin/zig " + 1)
end

--- A boot of a stale core never changes what its tool carries: a tool of
--- the host's core alone boots for it alone, any other for every core, as
--- every boot did before there was a choice.
local function test_a_boot_keeps_the_cores_the_tool_carries()
  assert(table.concat(reboot.boot_command("zig", true), " ") == "zig build boot")
  assert(table.concat(reboot.boot_command("zig", false), " ") == "zig build boot -Dboot-cores=all")
end

--- A tree whose bin/zig is a fake that records how it was run and
--- exits with `status`, with the mark of a stage that refused the tree where `refused`.
local function tree_with_zig(tmp: string, status: integer, refused?: boolean): string
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/bin"))
  local layout = paths.resolve(root)
  assert(Fs.mkdirs(layout.bin))
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, root .. "/bin/zig", assert(Json.encode_any({
    write_args = root .. "/bin/ran", stdout = "built\n", code = status,
    started = if refused == true then layout.refused else nil end }))))
  return root
end

--- What `run` returns, as text, and what the logger is given to
--- complain of while it runs, a line each.
local function complaints(run: function(): string): string, string
  local said: {string} = {}
  local log = logger.log
  local complain = log.complain
  log.complain = function(_: Log.Logger, line: string): Failure?
    table.insert(said, line) -- checked: overload_none
    return nil
  end
  local ran, answer = pcall(run)
  log.complain = complain
  assert(ran, tostring(answer))
  return tostring(answer), table.concat(said, "\n")
end

--- A boot that fails is reported, not re-entered.
local function test_boot_into_reports_a_failed_boot(tmp: string)
  local root = tree_with_zig(tmp, 1)
  local trouble = reboot.boot_into(root, { "test" }, {})
  assert(trouble:find("bin/zig " .. boot_words() .. " failed", 1, true), trouble)
  assert(assert(Fs.read(root .. "/bin/ran")) == boot_words() .. "\n")
end

--- A process that goes on after a boot that failed does not make it again at each check, while the checkout is as it was.
local function test_a_recheck_boots_an_unchanged_checkout_once(tmp: string)
  local checkout = tree_with_zig(tmp, 1)
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  local layout = paths.resolve(checkout)
  assert(Fs.mkdirs(layout.bin))
  local own: reboot.Seen = { tool = layout.tool, environment = {}, meta = { built_from = assert(tree.built_from(checkout)) } }
  local function boots(): boolean
    local _, _ = Fs.remove(checkout .. "/bin/ran")
    local code, said = complaints(function(): string
      return tostring(reboot.recheck({ "lsp" }, project, own))
    end)
    assert(code == "3" and reboot.unchecked(project), code .. ": " .. said)
    return assert(Fs.status(checkout .. "/bin/ran")).exists
  end
  assert(boots(), "the first check booted nothing")
  assert(not boots(), "a checkout that had not changed was booted again")
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return { 1 }\n"))
  assert(boots(), "a checkout that changed was not booted")
  -- A file the tool does not carry can be what a rebuild was refused for.
  assert(Fs.mkdirs(checkout .. "/internal/ci"))
  assert(Fs.write(checkout .. "/internal/ci/job.tl", "return {}\n"))
  assert(boots(), "a checkout whose internal/ci/ changed was not booted")
  assert(Fs.write(checkout .. "/bin/cosmic-bootstrap", "#!/bin/sh\n"))
  assert(boots(), "a checkout whose bootstrap launcher changed was not booted")
end

--- A binding header the boot would refuse is refused before bin/zig
--- starts, naming the header, where the tree reads headers as this tool
--- does; where the tree's reader differs, the boot goes on, saying so.
local function test_boot_into_refuses_a_refused_header_before_zig(tmp: string)
  local root = tree_with_zig(tmp, 1)
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/core/socket.h", table.concat({
    "/*",
    " * --- Does a thing.",
    " * ---@return boolean|nil ok what it made",
    " * ---@return string error what went wrong",
    " * ---@return integer errno the error number",
    " */",
    "COSMIC_SYSCALL(thing, 0);",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/internal/build/gen_syscalls.tl", assert(Store.source("internal.build.gen_syscalls"))))
  local trouble = reboot.boot_into(root, { "test" }, {})
  assert(trouble:find("^core/socket%.h: thing: .*never boolean|nil; fix it") ~= nil, trouble)
  assert(Fs.read(root .. "/bin/ran") == nil, "bin/zig ran")
  assert(Fs.write(root .. "/internal/build/gen_syscalls.tl", "-- another reader\n"))
  local failed, said = complaints(function(): string
    return reboot.boot_into(root, { "test" }, {})
  end)
  assert(failed:find("bin/zig " .. boot_words() .. " failed", 1, true), failed)
  assert(said:find("core/socket.h: thing:", 1, true) ~= nil and said:find("booting all the same", 1, true) ~= nil,
    said)
end

--- The boot a run holding the rebuild lock starts is handed that lock
--- (internal/build/zig.tl takes it otherwise, and would wait on its parent for
--- good); one started by a run that holds none is handed nothing.
local function test_boot_into_hands_on_the_lock_it_holds(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  local layout = paths.resolve(root)
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.mkdirs(layout.directory))
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, root .. "/bin/zig", assert(Json.encode_any({
    handed = root .. "/bin/handed", code = 1 }))))
  local _ = reboot.boot_into(root, { "test" }, {})
  assert(assert(Fs.read(root .. "/bin/handed")) == "[]\n", assert(Fs.read(root .. "/bin/handed")))
  assert(rebuild_lock.take(root, 0, "test") == "held")
  local trouble = reboot.boot_into(root, { "test" }, {})
  rebuild_lock.release()
  assert(trouble:find("bin/zig " .. boot_words() .. " failed", 1, true), trouble)
  assert(assert(Fs.read(root .. "/bin/handed")) == "[" .. layout.lock .. "]\n",
    assert(Fs.read(root .. "/bin/handed")))
end

--- A boot for a `cosmic test` of named files is told to leave the tests uncompiled; one for any other line, which may
--- read the whole tree, is told nothing, whatever this process was told.
local function test_a_boot_for_named_tests_leaves_the_tests_out(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/bin"))
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  assert(Fake.place(probe, root .. "/bin/zig", assert(Json.encode_any({ tests = root .. "/bin/told", code = 1 }))))
  for line, told in pairs({ ["test cosmic/url_test.tl"] = "[0]\n", ["test --all ./cosmic/url_test.tl:test_x"] = "[0]\n",
      ["test"] = "[]\n", ["test cosmic/"] = "[]\n", ["check cosmic/url_test.tl"] = "[]\n",
      ["fix cosmic/url_test.tl"] = "[]\n" }) do
    local argv: mut {string} = {}
    for word in line:gmatch("%S+") do
      argv[#argv + 1] = word
    end
    local _ = reboot.boot_into(root, argv, { COSMIC_BOOT_TESTS = "0" })
    assert(assert(Fs.read(root .. "/bin/told")) == told, line)
  end
end

--- After a boot, the tool it wrote is what runs the command again; one
--- that is not there is reported rather than silently skipped.
local function test_boot_into_enters_the_booted_tool(tmp: string)
  local root = tree_with_zig(tmp, 0)
  local trouble = reboot.boot_into(root, { "test" }, {})
  assert(assert(Fs.read(root .. "/bin/ran")) == boot_words() .. "\n")
  assert(trouble ~= "", "boot_into returned without a reason")
end

--- A tool still stale after its own boot refuses instead of booting
--- again. Its bin/zig cannot start, so no fake need be built: a
--- boot would have been refused with another reason.
local function test_boot_into_boots_once(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.write(root .. "/bin/zig", "#!/nonexistent/interpreter\n", 0x1ed))
  local trouble = reboot.boot_into(root, { "test" },
    { COSMIC_REBOOTED = "1" })
  assert(trouble == "the tool is still stale after a reboot", trouble)
end

--- The marker holds only in the process the reboot entered: one that process starts inherits it and boots, while the
--- process it names refuses.
local function test_boot_into_holds_the_marker_only_for_the_process_it_names(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.write(root .. "/bin/zig", "#!/nonexistent/interpreter\n", 0x1ed))
  local child = reboot.boot_into(root, { "test" },
    { COSMIC_REBOOTED = "1", COSMIC_REBOOTED_PROCESS = tostring(Proc.pid() + 1) })
  assert(child ~= "the tool is still stale after a reboot" and child ~= "", child)
  local own = reboot.boot_into(root, { "test" },
    { COSMIC_REBOOTED = "1", COSMIC_REBOOTED_PROCESS = tostring(Proc.pid()) })
  assert(own == "the tool is still stale after a reboot", own)
end

--- A checkout in `tmp` whose bin/zig is a fake that records how it was
--- run and exits 0, and that checkout's own tool as a run in a project sees
--- it. A test makes one and uses it for each of its cases: a fake is a
--- copy of the core twice over, and a worker's scratch holds few of a
--- checked core's.
local function checkout_with_zig(tmp: string): string, reboot.Seen
  local checkout = tree_with_zig(tmp, 0)
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local layout = paths.resolve(checkout)
  assert(Fs.mkdirs(layout.bin))
  return checkout, { tool = layout.tool, environment = {}, meta = { built_from = assert(tree.built_from(checkout)) } }
end

local every_core_words <const> = "build boot -Dboot-cores=all\n"

--- A command that needs every core, on a checkout's own tool that carries
--- the host's alone, boots every core in that checkout, whatever the tool
--- carries, and enters the tool the boot wrote; a boot that fails is
--- reported.
local function test_every_core_into_boots_every_core_in_the_checkout(tmp: string)
  local checkout, own = checkout_with_zig(tmp)
  local trouble, said = complaints(function(): string
    return tostring(reboot.every_core_into({ "build" }, own, {}))
  end)
  assert(assert(Fs.read(checkout .. "/bin/ran")) == every_core_words, assert(Fs.read(checkout .. "/bin/ran")))
  assert(said:find("running bin/zig build boot -Dboot-cores=all", 1, true), said)
  -- The fake wrote no tool, so there is none to enter.
  assert(trouble ~= "nil" and trouble ~= "", trouble)

  -- The same fake, told to fail.
  assert(Fs.write(checkout .. "/bin/zig.do", '{"code":1}'))
  local failed = reboot.every_core_into({ "build" }, own, {})
  assert(failed == "bin/zig build boot -Dboot-cores=all failed; fix what it reports and run this again",
    tostring(failed))
end

--- A tool both stale and host-only, as one is after an edit or a pull, is
--- rebuilt or booted as it was and entered again first; the command that
--- needs every core then boots them in that same run, whichever of the
--- two entered it.
local function test_every_core_into_boots_a_tool_a_stale_reboot_entered(tmp: string)
  local checkout, renewed = checkout_with_zig(tmp)
  for _, entered in ipairs({ "1", "2" }) do
    local trouble = reboot.every_core_into({ "build" }, renewed, { COSMIC_REBOOTED = entered })
    assert(trouble ~= nil, "a tool a reboot entered (" .. entered .. ") answered nil")
    assert(assert(Fs.read(checkout .. "/bin/ran")) == every_core_words,
      "a tool a reboot entered (" .. entered .. ") did not boot every core")
    assert(Fs.remove(checkout .. "/bin/ran"))
  end
end

--- The tool the boot of every core wrote is entered marked as that boot's,
--- and a process so entered boots nothing more, its tool still host-only:
--- the command boots every core once, whatever came before.
local function test_every_core_into_boots_every_core_once(tmp: string)
  local checkout, own = checkout_with_zig(tmp)
  local environment: mut {string:string} = { COSMIC_REBOOTED = "1" }
  assert(reboot.every_core_into({ "build" }, own, environment) ~= nil)
  assert(assert(Fs.read(checkout .. "/bin/ran")) == every_core_words)
  assert(Fs.remove(checkout .. "/bin/ran"))
  -- What the tool it enters runs in, the fake having written none to enter.
  assert(environment["COSMIC_REBOOTED"] ~= "1" and environment["COSMIC_REBOOTED"] ~= "2",
    "the boot of every core entered its tool as a stale reboot does")
  assert(environment["COSMIC_REBOOTED_PROCESS"] == tostring(Proc.pid()),
    "the boot of every core did not name the process it entered: " .. tostring(environment["COSMIC_REBOOTED_PROCESS"]))
  assert(reboot.every_core_into({ "build" }, own, environment) == nil, "booted every core a second time")
  local ran, _ = Fs.read(checkout .. "/bin/ran")
  assert(ran == nil, "booted every core a second time")
end

--- A boot of every core says nothing of what the process it entered starts: that one inherits the marker and boots
--- every core of its own checkout.
local function test_every_core_into_boots_where_the_marker_names_another_process(tmp: string)
  local checkout, own = checkout_with_zig(tmp)
  local environment: mut {string:string} = { COSMIC_REBOOTED = "cores", COSMIC_REBOOTED_PROCESS = tostring(Proc.pid() + 1) }
  assert(reboot.every_core_into({ "build" }, own, environment) ~= nil)
  assert(assert(Fs.read(checkout .. "/bin/ran")) == every_core_words, "a marker naming another process held here")
end

--- It boots nothing, and returns nil, where the tool is told not to boot
--- or is no checkout's own. Nor where another run holds the checkout's
--- rebuild lock, which the boot would wait on.
local function test_every_core_into_boots_only_where_the_tool_boots(tmp: string)
  local checkout, own = checkout_with_zig(tmp)
  assert(reboot.every_core_into({ "build" }, own, { COSMIC_AUTO_BOOT = "0" }) == nil)
  local ran, _ = Fs.read(checkout .. "/bin/ran")
  assert(ran == nil, "booted although told not to")

  local copy: reboot.Seen = { tool = tmp .. "/elsewhere/cosmic", environment = {}, meta = own.meta }
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  assert(reboot.every_core_into({ "build" }, copy, {}) == nil)
  ran, _ = Fs.read(checkout .. "/bin/ran")
  assert(ran == nil, "a copy of the tool booted its checkout")

  local layout = paths.resolve(checkout)
  local other = assert(sys.open(layout.lock, sys.O_RDWR | sys.O_CREAT, 0x1a4))
  assert(sys.flock(other, "exclusive"))
  local waited = reboot.every_core_into({ "build" }, own, {})
  assert(sys.close(other))
  assert(waited == nil, tostring(waited))
  ran, _ = Fs.read(checkout .. "/bin/ran")
  assert(ran == nil, "booted a checkout another run holds")

  -- The same tool, with none of those in its way, boots: each case above held it back.
  assert(reboot.every_core_into({ "build" }, own, {}) ~= nil)
  assert(assert(Fs.read(checkout .. "/bin/ran")) == every_core_words, "the tool held back above does not boot at all")
end

--- A rebuild whose compile failed because the compiler moved boots, as a
--- core change does, and re-enters the tool the boot wrote. (That a
--- rebuild tells such a failure from the tree's own is held by
--- internal/ci/fixtures/self_rebuild_test.tl, on a stale tool.)
local function test_rebuild_failed_boots_when_the_compiler_moved(tmp: string)
  local root = tree_with_zig(tmp, 1)
  local code = reboot.rebuild_failed(root, { "test" },
    "checker: T (unresolved generic)", true, {})
  assert(code == 3, code)
  assert(assert(Fs.read(root .. "/bin/ran")) == boot_words() .. "\n")
end

--- A boot that then fails says the compile failure it was to mend, which
--- would otherwise be lost to the boot's own trouble.
local function test_rebuild_failed_says_the_compile_failure_of_a_failed_boot(tmp: string)
  local root = tree_with_zig(tmp, 1)
  local code, all = complaints(function(): string
    return tostring(reboot.rebuild_failed(root, { "test" },
      "checker: T (unresolved generic)", true, {}))
  end)
  assert(code == "3", code)
  assert(all:find("checker: T (unresolved generic)", 1, true), all)
  assert(all:find("bin/zig " .. boot_words() .. " failed", 1, true), all)
end

--- A boot whose own checker refused the tree (bin/zig exits 4 and the stage left its mark) has said
--- why: the stale tool's compile failure is not said again after it. Any other failure still says it, a 4 among them
--- that left no mark (the pinned release refusing internal/build/zig.tl), whatever an earlier boot left.
local function test_rebuild_failed_says_a_refused_boot_s_findings_once(tmp: string)
  local other = tree_with_zig(tmp .. "/other", 4)
  assert(Fs.write(paths.resolve(other).refused, ""))
  local _, said = complaints(function(): string
    return tostring(reboot.rebuild_failed(other, { "test" }, "checker: T (unresolved generic)", true, {}))
  end)
  assert(said:find("checker: T (unresolved generic)", 1, true), said)
  local root = tree_with_zig(tmp .. "/refused", 4, true)
  local code, all = complaints(function(): string
    return tostring(reboot.rebuild_failed(root, { "test" },
      "checker: T (unresolved generic)", true, {}))
  end)
  assert(code == "3", code)
  assert(not all:find("checker: T (unresolved generic)", 1, true), all)
  assert(all:find("bin/zig " .. boot_words() .. " refused the tree with its own checker", 1, true), all)
end

--- A failure while the compiler has not moved is the tree's own error: nothing boots, and nothing says to, whether or
--- not a boot may start by itself.
local function test_rebuild_failed_does_not_boot_while_the_compiler_stands(tmp: string)
  for _, auto_boot in ipairs({ "1", "0" }) do
    local root = tree_with_zig(tmp .. "/" .. auto_boot, 0)
    local code, all = complaints(function(): string
      return tostring(reboot.rebuild_failed(root, { "test" }, "a type error in the tree", false,
        { COSMIC_AUTO_BOOT = auto_boot }))
    end)
    assert(code == "3", code)
    assert(all:find("a type error in the tree", 1, true) ~= nil and all:find("build boot", 1, true) == nil, all)
    local ran, _ = Fs.read(root .. "/bin/ran")
    assert(ran == nil, "a failure of the tree's own booted")
  end
end

--- A file run the tree's own error stops says how to run the file without the tree; a verb's does not.
local function test_rebuild_failed_of_a_file_run_names_standalone(tmp: string)
  local root = tree_with_zig(tmp, 0)
  local code, all = complaints(function(): string
    return tostring(reboot.rebuild_failed(root, { "scratch.tl" }, "a type error in the tree", false, {}))
  end)
  assert(code == "3", code)
  assert(all:find("`cosmic --standalone scratch.tl`", 1, true), all)
  local _, verb = complaints(function(): string
    return tostring(reboot.rebuild_failed(root, { "test" }, "a type error in the tree", false, {}))
  end)
  assert(not verb:find("standalone", 1, true), verb)
end

--- COSMIC_AUTO_BOOT=0 refuses, exit 3, in place of the boot.
local function test_rebuild_failed_refuses_when_told_not_to_boot(tmp: string)
  local root = tree_with_zig(tmp, 0)
  local code = reboot.rebuild_failed(root, { "test" },
    "checker: T (unresolved generic)", true, { COSMIC_AUTO_BOOT = "0" })
  assert(code == 3, code)
  local ran, _ = Fs.read(root .. "/bin/ran")
  assert(ran == nil, "booted although told not to")
end

--- Only a binary under the tree's o/ is its own tool, judged by the
--- path it was started as, its directory resolved: a link into the
--- build directory from outside is outside, a name in it is inside even
--- when the file is gone (renamed or removed while it runs), and a
--- directory link into it counts. A tree with no build directory has no
--- tool of its own to judge, and a removed file read through /proc/self/exe is refused.
local function test_own_tool_is_a_binary_under_the_trees_outputs(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  local layout = paths.resolve(root)
  local sanitized = paths.under(layout.sanitized)
  assert(Fs.mkdirs(layout.bin))
  assert(Fs.mkdirs(sanitized.bin))
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  for _, path in ipairs({ layout.tool, sanitized.tool, tmp .. "/elsewhere/cosmic" }) do
    assert(Fs.write(path, "binary", 0x1ed))
  end
  assert(Fs.symlink(layout.tool, tmp .. "/elsewhere/into"))
  assert(Fs.symlink(layout.bin, tmp .. "/bin-link"))
  local cases: {string:boolean} = {
    [layout.tool] = true,
    [sanitized.tool] = true,
    [layout.bin .. "/gone"] = true,
    [tmp .. "/bin-link/cosmic"] = true,
    [tmp .. "/elsewhere/into"] = false,
    [tmp .. "/elsewhere/cosmic"] = false,
  }
  for path, want in pairs(cases) do
    local own, trouble = tree.own_tool(root, path)
    assert(own == want, path .. ": " .. tostring(own) .. " " .. trouble)
  end
  -- A root whose build directory is not made holds no tool.
  local none, missing = tree.own_tool(tmp .. "/elsewhere", tmp .. "/elsewhere/cosmic")
  assert(none == false, missing)
  -- The name /proc/self/exe reads once the running file is removed is refused, not rebuilt over; a file that has that
  -- name is a name like any.
  local removed, why = tree.own_tool(root, layout.tool .. " (deleted)")
  assert(removed == nil and why:find("this tool's file " .. layout.tool .. " was removed while it runs", 1, true) ~= nil,
    tostring(removed) .. " " .. why)
  local release, release_why = tree.own_tool(root, tmp .. "/elsewhere/cosmic (deleted)")
  assert(release == false, "a removed tool outside the build directory runs on: " .. tostring(release) .. release_why)
  assert(Fs.write(layout.bin .. "/odd (deleted)", "binary", 0x1ed))
  local named, named_why = tree.own_tool(root, layout.bin .. "/odd (deleted)")
  assert(named == true, tostring(named) .. " " .. named_why)
end

--- A refusal of a file of the checker or the compiler that HEAD holds otherwise, or not at all, is taken for a fault of
--- the edit: not one of a file as HEAD has it, whose tool may be of before a merge, nor of a module the checker does not
--- run, which it may take by a rule the running tool lacks. Without a git checkout nothing is told of an edit.
local function test_an_edited_file_of_the_checker_is_told_from_one_as_head_has_it(tmp: string)
  local files: {string:string} = {
    ["internal/build/pipeline.tl"] = "local held = require(\"internal.build.held\")\nlocal edited = require(\"internal.build.edited\")\n" ..
      "return { held, edited }\n",
    ["internal/build/held.tl"] = "return {}\n",
    ["internal/build/edited.tl"] = "return {}\n",
    ["internal/build/plans.tl"] = "return {}\n",
    ["cmd/cosmic/docs.tl"] = "return {}\n",
  }
  for name, text in pairs(files) do
    assert(Fs.mkdirs(tmp .. "/" .. Fs.dirname(name)))
    assert(Fs.write(tmp .. "/" .. name, text))
  end
  local function edited(names: {string}): string?
    local handle = assert(work.open(tmp))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local answer = reboot.edited_reader(handle, names)
    assert(work.close(handle))
    return answer
  end
  local every: {string} = { "cmd/cosmic/docs.tl", "internal/build/held.tl", "internal/build/edited.tl" }
  assert(edited(every) == nil, "a tree with no git checkout told of an edit")
  assert(Fs.mkdirs(tmp .. "/.git/objects"))
  assert(Fs.mkdirs(tmp .. "/.git/refs/heads"))
  assert(Fs.write(tmp .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(tmp .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  local repo = assert(Git.open(tmp, { plain = true }))
  local who: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }
  local named: mut {string} = {}
  for name in pairs(files) do
    named[#named + 1] = name
  end
  assert(repo:add(named))
  assert(repo:commit({ message = "base", author = who, committer = who }))
  assert(edited(every) == nil, "a file as HEAD has it was told of")
  assert(Fs.write(tmp .. "/cmd/cosmic/docs.tl", "return { 1 }\n"))
  assert(edited(every) == nil, "a module the checker does not run was told of")
  assert(Fs.write(tmp .. "/internal/build/edited.tl", "return { 1 }\n"))
  assert(edited(every) == "internal/build/edited.tl", tostring(edited(every)))
  assert(Fs.write(tmp .. "/internal/build/plans.tl", "return { 1 }\n"))
  assert(edited({ "internal/build/plans.tl" }) == "internal/build/plans.tl", "a module of the compiler was not told of")
  assert(Fs.write(tmp .. "/internal/build/held.tl", "return require(\"internal.build.added\")\n"))
  assert(Fs.write(tmp .. "/internal/build/added.tl", "return {}\n"))
  assert(edited({ "internal/build/added.tl" }) == "internal/build/added.tl", "a module HEAD lacks was not told of")
end

--- A tool carries a tree's code when every module and main of the tree
--- is one it carries with the same source ([`reboot.carries_tree_code`]),
--- whatever its fingerprint says: a tree of this binary's own
--- internal.build.bind does, and not once that source is edited, nor once the
--- tree holds a module the binary does not carry. A tree with no module
--- proves nothing.
local function test_carries_tree_code_compares_every_module(tmp: string)
  local function carries(): boolean
    local handle = assert(work.open(tmp))
    assert(work.stage(handle, { own = true }))
    local answer = reboot.carries_tree_code(handle)
    assert(work.close(handle))
    return answer
  end
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(not carries(), "a tree with no module carried the tree's code")
  local source = assert(Store.source("internal.build.bind"))
  assert(Fs.write(tmp .. "/internal/build/bind.tl", source))
  assert(carries(), "the binary's own internal.build.bind did not carry the tree's code")
  assert(Fs.write(tmp .. "/internal/build/bind_test.tl", "local function test_nothing() end\n"))
  assert(carries(), "a test module, which no tool carries, was held against it")
  assert(Fs.write(tmp .. "/internal/build/bind.tl", source .. "-- edited\n"))
  assert(not carries(), "an edited module carried the tree's code")
  assert(Fs.write(tmp .. "/internal/build/bind.tl", source))
  assert(Fs.mkdirs(tmp .. "/internal/ci"))
  assert(Fs.write(tmp .. "/internal/ci/job.tl", "return {}\n"))
  assert(carries(), "a module under internal/ci/, which no tool carries, was held against it")
  assert(Fs.write(tmp .. "/internal/build/nowhere.tl", "return {}\n"))
  assert(not carries(), "a module the binary does not carry carried the tree's code")
end

--- The line that says why the tool is stale names the modules of the tree
--- the binary does not carry as the tree has them, the edited ones ahead of
--- the new, a few and a count of the rest; it says nothing where none
--- moved, and counts no module under internal/ci/, which no tool carries.
local function test_the_reason_names_the_modules_that_moved(tmp: string)
  local function why(): string
    local handle = assert(work.open(tmp))
    assert(work.stage(handle, { own = true }))
    local answer = stale_reason.of(handle)
    assert(work.close(handle))
    return answer
  end
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  local source = assert(Store.source("internal.build.bind"))
  assert(Fs.write(tmp .. "/internal/build/bind.tl", source))
  assert(why() == "", "a module the binary carries moved")
  assert(Fs.write(tmp .. "/internal/build/bind.tl", source .. "-- edited\n"))
  assert(why() == " (1 module moved: internal.build.bind)", why())
  for _, name in ipairs({ "a", "b", "c", "d", "e" }) do
    assert(Fs.write(tmp .. "/internal/build/" .. name .. ".tl", "return {}\n"))
  end
  local many = why()
  assert(many:find("6 modules moved: internal.build.bind, internal.build.a, internal.build.b and 3 more", 1, true), many)
  -- A module under internal/ci/, which no tool carries, is no reason for the tool to be stale.
  for _, name in ipairs({ "a", "b", "c", "d", "e" }) do
    assert(Fs.remove(tmp .. "/internal/build/" .. name .. ".tl"))
  end
  assert(Fs.mkdirs(tmp .. "/internal/ci"))
  assert(Fs.write(tmp .. "/internal/ci/job.tl", "return {}\n"))
  assert(why() == " (1 module moved: internal.build.bind)", why())
end

--- A rebuilt tool carries the running binary's web assets; from a binary
--- from before the table it takes the vendored trees', and a tree with
--- none (a project's) leaves it with none.
local function test_web_assets_fall_back_to_the_vendored_trees_for_an_older_binary(tmp: string)
  assert(Fs.mkdirs(tmp .. "/vendor/htmx/dist"))
  assert(Fs.write(tmp .. "/vendor/htmx/PIN", "version 9.9.9\nurl x\n"))
  assert(Fs.write(tmp .. "/vendor/htmx/dist/htmx.min.js", "vendored"))
  assert(Fs.mkdirs(tmp .. "/vendor/htmx-ext-sse/dist"))
  assert(Fs.write(tmp .. "/vendor/htmx-ext-sse/PIN", "version 8.8.8\nurl x\n"))
  assert(Fs.write(tmp .. "/vendor/htmx-ext-sse/dist/sse.min.js", "sse"))
  local older = assert(Sqlite.memory())
  local fallen = assert(reboot.web_assets(older, tmp))
  assert(#fallen == 2 and fallen[2].name == "htmx.min.js" and fallen[2].version == "9.9.9" and
      fallen[2].data == "vendored", "an older binary's rebuild took the tree's files")
  local bare = assert(reboot.web_assets(older, tmp .. "/nowhere"))
  assert(#bare == 0, "a tree with no vendor/ leaves none")
  assert(older:close())

  local newer = assert(Sqlite.memory())
  assert(newer:exec("CREATE TABLE web_assets (name TEXT PRIMARY KEY NOT NULL, data BLOB NOT NULL, " ..
      "sha256 TEXT NOT NULL, sha384 TEXT NOT NULL, version TEXT NOT NULL)"))
  assert(newer:exec("INSERT INTO web_assets VALUES ('htmx.min.js', x'01', 'a', 'b', '1.0.0')"))
  local kept = assert(reboot.web_assets(newer, tmp))
  assert(#kept == 1 and kept[1].version == "1.0.0", "the binary's own files are kept")
  assert(newer:close())
end

--- How many builds the working database of `root` records.
local function builds_of(root: string): integer
  local db = assert(Sqlite.open(paths.resolve(root).working))
  local rows = assert(db:rows("SELECT count(*) FROM builds"))
  assert(db:close())
  return assert(rows[1]):integer(1)
end

--- The check before a verb that only reads waits for no run that holds
--- the working database of cosmic's own tree: that run checks the tool
--- against the same tree, and the verb goes on at once.
local function test_a_reading_verbs_check_waits_for_no_run_holding_the_database(tmp: string)
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(Fs.write(tmp .. "/internal/build/importer.tl", "return {}\n"))
  assert(work.close((assert(work.open(tmp)))))
  local held = assert(Sqlite.open(paths.under((assert(paths.directory(tmp)))).working, { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  local started = Clock.monotonic_ns()
  local code = reboot.stale_exit({ [1] = "docs", [2] = "Fs.read" }, true, tmp, seen_of(tmp)) -- checked: literal_shape
  local took = Clock.monotonic_ns() - started
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(code == nil, tostring(code))
  assert(took < Clock.seconds(10), tostring(took) .. " ns")
  -- Unchecked, the tool's code may be older than the tree's: a lookup
  -- there builds nothing, though the lock is free now.
  assert(reboot.unchecked(tmp), "the skipped check is not remembered")
  -- Nor does `cosmic lsp`'s stage derive with it, for the life of the
  -- process.
  local staged = assert(rebuild.stage(tmp))
  assert(staged.unchecked, "lsp's stage staged with a tool the check skipped")
  local before = builds_of(tmp)
  assert(rebuild.here("docs", false, tmp))
  assert(builds_of(tmp) == before, "a lookup built with a tool the check skipped")
end

--- Where no run holds the working database, the check before a verb
--- that only reads is the check before any verb: it stages the tree and
--- holds the tool to it. The test runner's tool is not the tree's own
--- ([`tree.own_tool`]), so it refuses, and rebuilds nothing.
local function test_a_reading_verbs_check_holds_the_tool_to_the_tree_when_the_lock_is_free(tmp: string)
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(Fs.write(tmp .. "/internal/build/importer.tl", "return {}\n"))
  assert(work.close((assert(work.open(tmp)))))
  local code = reboot.stale_exit({ [1] = "docs", [2] = "Fs.read" }, true, tmp, seen_of(tmp)) -- checked: literal_shape
  assert(code == 3, tostring(code))
  local db = assert(Sqlite.open(paths.under((assert(paths.directory(tmp)))).working))
  local rows = assert(db:rows("SELECT path FROM files WHERE path = 'internal/build/importer.tl'"))
  assert(db:close())
  assert(#rows == 1, "the tree is staged")
end

--- The checked suite's sanitized tool, stale against its tree, neither rebuilds nor boots: either would write the
--- shared build directory under any `cosmic test` running there. It refuses, saying what to run.
local function test_a_stale_sanitized_tool_refuses_rather_than_rebuild(tmp: string)
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(Fs.write(tmp .. "/internal/build/importer.tl", "return {}\n"))
  assert(work.close((assert(work.open(tmp)))))
  local sanitized = paths.under(paths.resolve(tmp).sanitized)
  assert(Fs.mkdirs(sanitized.bin))
  assert(Fs.write(sanitized.tool, "binary", 0x1ed))
  local seen: reboot.Seen = { tool = sanitized.tool, environment = {},
    meta = { built_from = assert(tree.built_from(tmp)) } }
  local argv: {string} = { "docs", "Fs.read" }
  local code, said = complaints(function(): string
    return tostring(reboot.stale_exit(argv, true, tmp, seen))
  end)
  assert(code == "3", code .. " " .. said)
  -- The boot of the running tool's own kind.
  local prefix, _ = artifact.trusted_prefix()
  local host_only = prefix ~= nil and artifact.host_only(prefix)
  assert(said:find("run bin/zig build sanitized", 1, true), said)
  assert((said:find("run bin/zig build sanitized -Dboot-cores=all", 1, true) == nil) == host_only, said)
  local written, _ = Fs.status(paths.resolve(tmp).tool)
  assert(written == nil or not written.exists, "the refusal wrote the shared tool")
  assert(reboot.every_core_into({ "test" }, seen, {}) == nil, "a sanitized tool booted every core")
end

--- The working database of a tree like cosmic's own at `tmp`, made and
--- then stamped with another schema, as another tool's would be: its path.
local function own_tree_of_another_schema(tmp: string): string
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(Fs.write(tmp .. "/internal/build/importer.tl", "return {}\n"))
  local made = assert(work.open(tmp))
  assert(made.db:run("UPDATE meta SET value = 'another' WHERE key = 'schema'"))
  local path = made.dir .. "/build.db"
  assert(work.close(made))
  return path
end

--- Where no run holds a working database of another schema, the check
--- before a verb that only reads is the check before any verb: it makes
--- the file again as a build does, stages the tree and holds the tool to
--- it, so a stale tool rebuilds rather than going on with its own code.
--- The test runner's tool is not the tree's own ([`tree.own_tool`]),
--- so it refuses.
local function test_a_reading_verbs_check_holds_the_tool_to_the_tree_over_a_free_database_of_another_schema(tmp: string)
  local path = own_tree_of_another_schema(tmp)
  local code = reboot.stale_exit({ [1] = "docs", [2] = "Fs.read" }, true, tmp, seen_of(tmp)) -- checked: literal_shape
  assert(code == 3, tostring(code))
  local db = assert(Sqlite.open(path))
  local schema = assert(db:rows("SELECT value FROM meta WHERE key = 'schema'"))
  local rows = assert(db:rows("SELECT path FROM files WHERE path = 'internal/build/importer.tl'"))
  assert(db:close())
  assert(assert(schema[1]):text(1) ~= "another", "the file of another schema was kept")
  assert(#rows == 1, "the tree is staged")
end

--- Where another run holds a working database of another schema, the
--- check before a verb that only reads is skipped, and says the file is
--- of another schema, which the verb then reads none of, rather than that
--- it reads what that run last committed. The file is left where it is.
local function test_a_reading_verbs_check_says_a_held_database_is_of_another_schema(tmp: string)
  local path = own_tree_of_another_schema(tmp)
  local before = assert(Fs.stat(path)).ino
  local held = assert(Sqlite.open(path, { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  local code, all = complaints(function(): string
    return tostring(reboot.stale_exit({ [1] = "docs", [2] = "Fs.read" }, true, tmp, seen_of(tmp))) -- checked: literal_shape
  end)
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(code == "nil", code)
  assert(all:find("docs: " .. path .. " is of schema another", 1, true), all)
  assert(not all:find("reading what it last committed", 1, true), all)
  assert(assert(Fs.stat(path)).ino == before, "the file was removed")
end

--- A lookup's own build ([`rebuild.here`]) that finds the working
--- database of another schema builds nothing in it, writes no projection
--- and leaves the file where it is, saying it is of another schema rather
--- than that another run holds it. Here, beside the check before the
--- lookup, which says the same.
local function test_a_lookups_build_leaves_a_database_of_another_schema(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  local made = assert(work.open(root))
  assert(made.db:run("UPDATE meta SET value = 'another' WHERE key = 'schema'"))
  assert(work.close(made))
  assert(Fs.write(root .. "/a.tl", "return {}\n"))
  local layout = paths.resolve(root)
  local before = assert(Fs.stat(layout.working)).ino
  local _, all = complaints(function(): string
    local built, trouble = rebuild.here("docs", false, root)
    assert(built, trouble)
    return trouble
  end)
  assert(all:find("docs: " .. layout.working .. " is of schema another", 1, true), all)
  assert(assert(Fs.stat(layout.working)).ino == before, "the file was removed")
  assert(not assert(Fs.status(layout.projection)).exists, "a projection was written")
  local db = assert(Sqlite.open(layout.working))
  local rows = assert(db:rows("SELECT path FROM inputs"))
  assert(db:close())
  assert(#rows == 0, "staged " .. tostring(#rows) .. " files in it")
end

--- Each kind of line said of a working database ([`work.tell_busy`],
--- [`work.tell_other_schema`]) is said once a process, and one kind said
--- does not keep another from being said.
local function test_each_kind_of_line_about_a_working_database_is_said_once(tmp: string)
  local path = tmp .. "/build.db"
  local _, said = complaints(function(): string
    for _ = 1, 2 do
      work.tell_busy("docs", path)
      work.tell_other_schema("docs", path, "another")
    end
    return ""
  end)
  local _, busy = said:gsub("holds the write lock", "")
  local _, other = said:gsub("is of schema another", "")
  assert(busy == 1 and other == 1, said)
end

--- What is said of a working database of another schema names the project
--- and the command that writes it again, not only the build directory's own
--- path, which names no project.
local function test_a_line_about_another_schema_names_the_project_and_the_remedy(tmp: string)
  local _, said = complaints(function(): string
    work.tell_other_schema("docs", tmp .. "/build.db", "29", "/some/project")
    return ""
  end)
  assert(said:find("`cd /some/project && cosmic test` writes it again", 1, true), said)
  assert(said:find("a `cosmic test` of this tool", 1, true) == nil, said)
  -- A newer tool's file is that tool's first.
  local _, newer = complaints(function(): string
    work.tell_other_schema("docs", tmp .. "/newer.db", "99999", "/some/project")
    return ""
  end)
  assert(newer:find("a newer tool wrote it; use that tool in /some/project, or, for this one, `cd /some/project && cosmic test`", 1, true) ~= nil, newer)
  -- A checkout's file is its own tool's, and no other runs its tests.
  assert(Fs.mkdirs(tmp .. "/checkout/bin"))
  assert(Fs.write(tmp .. "/checkout/bin/cosmic", ""))
  local _, checkout = complaints(function(): string
    work.tell_other_schema("docs", tmp .. "/checkout.db", "99999", tmp .. "/checkout")
    return ""
  end)
  assert(checkout:find("run bin/cosmic in " .. tmp .. "/checkout", 1, true) ~= nil and
      checkout:find("cosmic test", 1, true) == nil, checkout)
end

--- Whether the working database of `root` has staged `path`.
local function staged_in(root: string, path: string): boolean
  local exists_status, _ = Fs.status(paths.resolve(root).working)
  local exists = exists_status ~= nil and exists_status.exists
  if exists ~= true then
    return false
  end
  local db = assert(Sqlite.open(paths.resolve(root).working))
  local rows = assert(db:rows("SELECT path FROM files WHERE path = '" .. path .. "'"))
  assert(db:close())
  return #rows == 1
end

--- A run in a project (`bin/cosmic x.tl` from outside the checkout) holds
--- a tool older than the checkout it was built from to that checkout, as
--- a run in the checkout does: it stages the checkout and reaches the
--- guard, which here refuses, the tool seen as one a reboot already
--- entered, rather than rebuild. It does so once in a process, and again
--- at [`reboot.recheck`]. A copy of the tool run from elsewhere is no
--- checkout's own and runs on in the project unchecked.
local function test_a_project_run_holds_the_tool_to_the_checkout_it_was_built_from(tmp: string)
  local checkout = tmp .. "/checkout"
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/x.tl", 'print("x")\n'))
  local layout = paths.resolve(checkout)
  assert(Fs.mkdirs(layout.bin))
  local built_from = assert(tree.built_from(checkout))
  local argv: {string} = { "x.tl" }

  local copy: reboot.Seen = { tool = tmp .. "/elsewhere/cosmic", environment = { COSMIC_REBOOTED = "1" },
    meta = { built_from = built_from } }
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  local copied = reboot.recheck(argv, project, copy)
  assert(copied == nil, tostring(copied))
  assert(not staged_in(checkout, "internal/build/importer.tl"), "a copy of the tool staged its checkout")

  local own: reboot.Seen = { tool = layout.tool, environment = { COSMIC_REBOOTED = "1" },
    meta = { built_from = built_from } }
  local code = reboot.recheck(argv, project, own)
  assert(code == 3, "a project run went on with a tool older than its checkout: " .. tostring(code))
  assert(staged_in(checkout, "internal/build/importer.tl"), "the checkout is not staged")
  -- Once in a process: the verb's own check after dispatch's goes on.
  local again = reboot.stale_exit(argv, true, project, own)
  assert(again == nil, tostring(again))
  -- The check dispatch makes before a file run or `test` in a project.
  local rechecked = reboot.recheck(argv, project, own)
  assert(rechecked == 3, tostring(rechecked))
  -- A session's root need be no project: one the build directories are below has none of its own to leave unchecked.
  local above = reboot.recheck(argv, "/", own)
  assert(above == 3 and not reboot.unchecked("/"), tostring(above))
  -- In the checkout itself the verb's own guard checks, not this.
  local inside = reboot.checkout_exit(argv, checkout, own)
  assert(inside == nil, tostring(inside))
end

--- Only a lean tool is held back before its command runs, and one whose checkout is gone refuses rather than run
--- with what it lacks. `--version` runs on it as it is, so a tool the tree refuses still says which build it is.
local function test_a_lean_tool_runs_nothing_before_it_builds_itself_again(tmp: string)
  local checkout = tmp .. "/checkout"
  assert(Fs.mkdirs(checkout .. "/core"))
  local built_from = assert(tree.built_from(checkout))
  local argv: {string} = { "help" }
  local whole: reboot.Seen = { tool = tmp .. "/cosmic", environment = {}, meta = { built_from = built_from } }
  assert(reboot.lean_exit(argv, whole) == nil, "a tool that is not lean was held back")
  assert(Fs.remove_tree(checkout))
  local lean: reboot.Seen = { tool = tmp .. "/cosmic", environment = {},
    meta = { built_from = built_from, [writer.lean_key] = "1" } }
  local code, said = complaints(function(): string
    return tostring(reboot.lean_exit(argv, lean))
  end)
  assert(code == "3", code)
  assert(said:find("lean", 1, true) ~= nil, said)
  local version_code, version_said = complaints(function(): string
    return tostring(reboot.lean_exit({ "--version" }, lean))
  end)
  assert(version_code == "nil" and version_said == "", version_code .. ": " .. version_said)
end

--- While another run holds the checkout's rebuild lock -- a `cosmic test`
--- there, whose tests start this program in projects of their own,
--- unsandboxed ones reaching the checkout's build directory through their
--- build home -- or its working database, a project run neither checks
--- the tool against the checkout nor stages it, and says nothing of it:
--- what it would say is not about the project.
local function test_a_project_run_leaves_a_checkout_another_run_holds_alone(tmp: string)
  local checkout = tmp .. "/checkout"
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  local layout = paths.resolve(checkout)
  assert(Fs.mkdirs(layout.bin))
  local own: reboot.Seen = { tool = layout.tool, environment = { COSMIC_REBOOTED = "1" },
    meta = { built_from = assert(tree.built_from(checkout)) } }
  local argv: {string} = { "x.tl" }

  -- The rebuild lock, held by another open file of it, as another run's is.
  local other = assert(sys.open(layout.lock, sys.O_RDWR | sys.O_CREAT, 0x1a4))
  assert(sys.flock(other, "exclusive"))
  local code, said = complaints(function(): string
    return tostring(reboot.recheck(argv, project, own))
  end)
  -- A lean tool lacks what a session asks of it, so that it is not built again now is told.
  local lean: reboot.Seen = { tool = own.tool, environment = {}, meta = { built_from = assert(own.meta["built_from"]), lean = "1" } }
  local lean_code, lean_said = complaints(function(): string
    return tostring(reboot.recheck(argv, project, lean))
  end)
  assert(sys.close(other))
  assert(lean_code == "3" and lean_said:find("another run may hold the checkout", 1, true) ~= nil, lean_code .. lean_said)
  assert(not reboot.unchecked(project), "a project is not staged for what a lean tool lacks")
  assert(code == "nil", code)
  assert(said == "", said)
  assert(not staged_in(checkout, "internal/build/importer.tl"), "a project run staged a checkout another run holds")

  -- The working database, held by another run's write.
  assert(work.close((assert(work.open(checkout)))))
  local held = assert(Sqlite.open(layout.working, { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  local busy, busy_said = complaints(function(): string
    return tostring(reboot.recheck(argv, project, own))
  end)
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(busy == "nil", busy)
  assert(busy_said == "", busy_said)
  assert(not staged_in(checkout, "internal/build/importer.tl"), "a project run staged a checkout whose database is held")
end

--- A checkout in `tmp`, staged and fingerprinted as the check before a verb
--- leaves a tree whose tool is fresh, a project beside it, and the tool
--- as a run in the project sees it: settled, its database written and
--- compiled by the code it carries, and holding `stamp_of` as the row that
--- binds its stamps ("" for a tool that carries none).
local function fresh_tool(tmp: string, stamp_of: string): reboot.Seen, string, paths.Layout
  local checkout = tmp .. "/checkout"
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  local layout = paths.resolve(checkout)
  assert(Fs.mkdirs(layout.bin))
  local handle = assert(work.open(checkout))
  -- A stage that sees a clock past the settle window trusts the files' stats.
  local real_now = work.now_ns
  work.now_ns = function(): integer return real_now() + Clock.seconds(3) end
  local ran, staged, why = pcall(work.stage, handle, { own = true })
  work.now_ns = real_now
  assert(ran, staged)
  assert(staged, why)
  local fingerprint = assert(identity.record_fingerprint(handle.db, checkout))
  assert(work.close(handle))
  local settled: {string:string} = { built_from = assert(tree.built_from(checkout)), boot_hash = fingerprint.boot,
    written_by = "this writer", writer = "this writer",
    compiled_by = code_identity.coded(), stamp_of = stamp_of }
  return { tool = layout.tool, environment = {}, meta = settled }, project, layout
end

--- A project run whose tool is fresh against its checkout leaves the
--- checkout's working database as it was, byte for byte: it reads it
--- without opening it as a stage does, which would count a run and commit.
--- CI hashes that file across the steps after its suite, which a project
--- run (the integrity check's `cosmic work_db_integrity.tl`, in a directory
--- of its own) must not change.
local function test_a_fresh_project_run_leaves_the_checkouts_database_unwritten(tmp: string)
  local own, project, layout = fresh_tool(tmp, "these rows")
  local before = assert(Fs.read(layout.working))
  local code, said = complaints(function(): string
    return tostring(reboot.recheck({ "x.tl" }, project, own))
  end)
  assert(code == "nil" and said == "", code .. " " .. said)
  assert(assert(Fs.read(layout.working)) == before, "a project run with a fresh tool wrote the checkout's database")
  local logged_status, _ = Fs.status(layout.working .. "-wal")
  local logged = logged_status ~= nil and logged_status.exists
  assert(logged ~= true, "a project run left a write-ahead log beside the checkout's database")
end

--- `cosmic --version` and `-e` hold the tool to no tree, so a tool older than its checkout answers from old code. They
--- say so, from a read of the checkout's database that writes nothing: nothing for a fresh tool, a note once a
--- file the tool is made of moved, and nothing for a copy of the tool, which records no checkout.
local function test_a_run_held_to_no_tree_says_where_the_tool_is_older_than_its_checkout(tmp: string)
  local own, _, layout = fresh_tool(tmp, "these rows")
  local before = assert(Fs.read(layout.working))
  assert(FreshTool.stale_note(own) == nil, "a fresh tool was called stale")
  -- What cmd/cosmic/stale.tl's checkout check goes on without internal.build.reboot for: the same answer
  -- reboot.recheck gives a fresh, settled tool.
  assert(FreshTool.checkout(own) ~= nil and FreshTool.reads_fresh(assert(FreshTool.checkout(own)), own) and
      not FreshTool.unsettled(own), "a fresh, settled tool would load internal.build.reboot to run in a project")
  assert(assert(Fs.read(layout.working)) == before, "the note's check wrote the checkout's database")
  assert(Fs.write(tmp .. "/checkout/internal/build/importer.tl", "return { moved = true }\n"))
  local note = FreshTool.stale_note(own)
  assert(note ~= nil and note:find("may be older than ", 1, true) ~= nil, tostring(note))
  assert(assert(Fs.read(layout.working)) == before, "the note's check wrote the checkout's database")
  local copy: reboot.Seen = { tool = tmp .. "/elsewhere/cosmic", environment = {}, meta = own.meta }
  assert(FreshTool.stale_note(copy) == nil, "a copy of the tool was called stale")
end

--- The own tool of a checkout names the commit it is at; one of a checkout with no repository, and a copy, name none.
local function test_the_tool_of_a_checkout_names_its_commit(tmp: string)
  local own = fresh_tool(tmp, "these rows")
  assert(FreshTool.commit(own) == nil, "a checkout with no .git named a commit")
  local root = tmp .. "/checkout"
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  local who: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }
  assert(Fs.write(root .. "/note.txt", "one\n"))
  local repo = assert(Git.open(root, { plain = true }))
  assert(repo:add({ "note.txt" }))
  local oid = assert(repo:commit({ message = "one", author = who, committer = who }))
  assert(FreshTool.commit(own) == "20260101-" .. oid .. "+checkout", tostring(FreshTool.commit(own)))
  local copy: reboot.Seen = { tool = tmp .. "/elsewhere/cosmic", environment = {}, meta = own.meta }
  assert(FreshTool.commit(copy) == nil, "a copy of the tool named a commit")
end

--- A tool a stale tool wrote without stamps, the tree having moved the
--- code that works them out, is not what a boot writes. Where its own
--- writer and compiler wrote the rest, it writes its stamps alone (here it
--- cannot, a test's worker carrying no portable prefix), building nothing
--- again; where another writer wrote it, it builds its database again.
local function test_a_fresh_tool_that_carries_no_stamps_builds_its_database_again(tmp: string)
  local own, project, _ = fresh_tool(tmp, "")
  local _, said = complaints(function(): string
    return tostring(reboot.recheck({ "x.tl" }, project, own))
  end)
  assert(not said:find("building it again", 1, true), said)
  local meta: mut {string:string} = {}
  for key, value in pairs(own.meta) do
    meta[key] = value
  end
  meta["written_by"] = "another writer"
  local other: reboot.Seen = { tool = own.tool, environment = own.environment, meta = meta }
  local _, rebuilt = complaints(function(): string
    return tostring(reboot.recheck({ "x.tl" }, project, other))
  end)
  assert(rebuilt:find("the tool's database was built by other code than its own; building it again", 1, true),
    rebuilt)
end
