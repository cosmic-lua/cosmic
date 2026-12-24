--- `cosmic sandbox --database`, `--modules` and `--closure` run as this
--- program: each runs the program on a sealed database, so what it may
--- `require` is the sealed modules and nothing else of this program, and a
--- database the run seals is removed with it. The command
--- line's own reading is in `sandbox_test.tl`, the rest of the verb's in
--- `sandbox_tool_test.tl` and the refusals that come before a child in
--- `sandbox_closure_tool_test.tl`. They start a sandboxed child, so a host
--- that gives no sandbox skips them where it could have given one, and
--- off Linux they are not applicable (`requires`).
---
--- They seal through [`Store.seal`], and [`Store.closure`] for the closure
--- of a main of the tree's: both read the store's modules, which the grant
--- of o/cosmic.db and the program's own database give.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")
local fixture = require("cmd.cosmic.sandbox_tool_fixture")

Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" } },
  requires = { "sandbox" },
}

--- Runs `cosmic <words>` in `dir` ([`cmd.cosmic.sandbox_tool_fixture`]'s `sealing`). Skips the test, where the host refused the
--- sandbox the start asked for.
local function cosmic(dir: string, words: {string}, tmpdir?: string): fixture.Ran
  local ran = fixture.sealing(dir, words, tmpdir)
  if ran.code == 125 and (ran.err:find("Landlock", 1, true) or ran.err:find("seccomp", 1, true) or
      ran.err:find("not implemented", 1, true)) ~= nil then
    Test.skip(ran.err)
  end
  return ran
end

local left_over = fixture.left_over

--- A script that requires one module of this program, probes another with `pcall(require, ...)`, which is followed as a
--- `require` is, and reports whether a `require` finds a third, whose name it builds inside a chunk of Lua: neither the
--- parser nor the closure's search of the generated code finds a name so made.
local SCRIPT <const> = [[
local Json = require("cosmic.json")
local text, _ = Json.encode({ a = 1 })
print("json", text)
print("args", arg[0], arg[1], arg[2])
local probed, _ = pcall(require, "cosmic.archive")
print("probed", probed)
local outside = assert(load("return (pcall(require, 'cosmic.' .. 'template'))", "=outside"))
print("outside", (outside()))
return function(args: {string}): integer
  print("main", args[1])
  return 3
end
]]

local function test_closure_runs_a_script_on_the_modules_it_requires(tmp: string)
  assert(Fs.write(tmp .. "/run.tl", SCRIPT))
  searchable.share(tmp .. "/run.tl")
  local program = (assert(Proc.executable()))
  local ran = cosmic(tmp, { "sandbox", "--closure", "--", program, "run.tl", "x", "y" })
  assert(ran.code == 3, tostring(ran.code) .. ": " .. ran.out .. ran.err)
  assert(ran.out == 'json\t{"a":1}\nargs\trun.tl\tx\ty\nprobed\ttrue\noutside\tfalse\nmain\tx\n', ran.out)
  -- No cache or directory was made for it beforehand, and none is left.
  assert(#left_over() == 0, table.concat(left_over(), " "))
  local again = cosmic(tmp, { "sandbox", "--closure", "--", program, "run.tl" })
  assert(again.code == 3 and again.out:find("main\tnil", 1, true) ~= nil, again.out .. again.err)
end

--- A script that says it runs, and then waits.
local WAITS <const> = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
return function(): integer
  assert(Fs.put(Fs.stdout, "up\n"))
  assert(Clock.sleep(Clock.seconds(60)))
  return 0
end
]]

--- A signal ends a run that sealed its program by that signal, and leaves neither the directory the program is sealed in
--- nor the one it is built in: one that comes as soon as there is a directory, and one that comes as the program runs.
local function test_a_signal_leaves_no_directory_of_a_sealed_program(tmp: string)
  local top = assert(sys.realpath(tmp)) .. "/top"
  assert(Fs.mkdirs(top))
  assert(Fs.write(tmp .. "/run.tl", WAITS))
  searchable.share(tmp .. "/run.tl")
  searchable.open(tmp)
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    env[name] = value
  end
  env["TMPDIR"] = top
  local words = { "sandbox", "--closure", "--", assert(Proc.executable()), "run.tl" }
  -- The running program first: a host that gives no sandbox skips the test there.
  for _, running in ipairs({ true, false }) do
    for _, signal in ipairs({ sys.SIGTERM, sys.SIGINT }) do
      local started = Test.cosmic(words, {
        cwd = tmp, env = env, stdin = "null", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60),
      })
      local run <close> = assert(Child.start(started.argv, started.options))
      if running then
        local said, _ = assert(run.stdout_stream):read(3)
        if said ~= "up\n" then
          local refused = assert(run:wait())
          if ChildPolicy.unsandboxable(refused.stderr or "") then
            Test.skip(refused.stderr or "")
          end
          assert(false, tostring(refused.code) .. ": " .. (refused.stderr or ""))
        end
      else
        while #assert(Fs.list(top)) == 0 do
          assert(not assert(run:try_wait()).finished, "the run ended before it made a directory")
        end
      end
      assert(sys.kill(run.pid, signal))
      local ended = assert(run:wait())
      assert(ended.signal == signal and ended.stderr == "", tostring(ended.code) .. ": " .. (ended.stderr or ""))
      local left = assert(Fs.list(top))
      assert(#left == 0, table.concat(left, " "))
    end
  end
end

--- So it is where the program is given the signal: on a terminal, after which this process ends by it too, and under a
--- nest with no terminal, where the program's status is the run's, or this process's end where the signal comes before
--- the program starts.
local function test_a_signal_passed_on_leaves_no_directory(tmp: string)
  local top = assert(sys.realpath(tmp)) .. "/top"
  assert(Fs.mkdirs(top))
  assert(Fs.write(tmp .. "/run.tl", WAITS))
  searchable.share(tmp .. "/run.tl")
  searchable.open(tmp)
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    env[name] = value
  end
  env["TMPDIR"] = top
  -- The running programs first: a host that gives no sandbox skips the test there.
  for _, case in ipairs({ "terminal", "nest", "early" }) do
    local terminal = case == "terminal"
    for _, signal in ipairs({ sys.SIGHUP, sys.SIGTERM, sys.SIGINT }) do
      local words: mut {string} = { "sandbox", "--closure", "--", assert(Proc.executable()), "run.tl" }
      local pty: sys.Pty? = nil
      if terminal then
        local opened, why = sys.openpty()
        if opened == nil then Test.skip("no pty: " .. why) end
        pty = opened
      else
        table.insert(words, 2, "--promise=nest")
        table.insert(words, 2, "--isolate=file")
      end
      local started = Test.cosmic(words, { cwd = tmp, env = env, stdin = if pty ~= nil then pty.slave else "null" end,
        stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) })
      local run <close> = assert(Child.start(started.argv, started.options))
      local said = ""
      if case == "early" then
        while #assert(Fs.list(top)) == 0 do
          assert(not assert(run:try_wait()).finished, "the run ended before it made a directory")
        end
      else
        local got, _ = assert(run.stdout_stream):read(3)
        if got is string then said = got end
      end
      if case == "early" or said == "up\n" then assert(sys.kill(run.pid, signal)) end
      local ended = assert(run:wait())
      if pty ~= nil then
        local _, _ = sys.close(pty.slave)
        local _, _ = sys.close(pty.master)
      end
      local err = ended.stderr or ""
      if said ~= "up\n" and ChildPolicy.unsandboxable(err) then
        Test.skip(err, ChildPolicy.need(err))
      end
      local told = "signal " .. tostring(signal) .. ": " .. tostring(ended.code) .. ", " .. tostring(ended.signal) .. ": " .. err
      assert(ended.signal == signal or (not terminal and ended.code == 128 + signal), told)
      local left = assert(Fs.list(top))
      assert(#left == 0, told .. table.concat(left, " "))
    end
  end
end

--- A script's top level is given the program's words, and an error blamed on its caller, there or in its main, names no
--- line, as no line of the script called it.
local function test_a_sealed_script_is_called_as_a_file_run_is(tmp: string)
  assert(Fs.write(tmp .. "/run.tl", [[
local first, second = ...
local count = select("#", ...)
if first == "top" then error("blamed", 2) end
if first == "here" then error("blamed") end
return function(args: {string}): integer
  if first == "main" then error("blamed", 2) end
  print(count, first, second, arg[0], arg[1], args[2])
  return 3
end
]]))
  searchable.share(tmp .. "/run.tl")
  local program = (assert(Proc.executable()))
  local ran = cosmic(tmp, { "sandbox", "--closure", "--", program, "run.tl", "x", "y" })
  assert(ran.code == 3 and ran.out == "2\tx\ty\trun.tl\tx\ty\n", tostring(ran.code) .. ": " .. ran.out .. ran.err)
  for where, says in pairs({ top = "cosmic: blamed\n", main = "cosmic: blamed\n", here = "cosmic: run.tl:4: blamed\n" }) do
    local raised = cosmic(tmp, { "sandbox", "--closure", "--", program, "run.tl", where })
    assert(raised.code == 1 and raised.err:sub(1, #says) == says, where .. ": " .. tostring(raised.code) .. raised.err)
  end
end

--- A script in the new grammar (`mut`) is compiled by the new checker, and the modules it requires are read from its syntax
--- tree: the closure is sealed from them.
local NEW_SCRIPT <const> = [[
local Json = require("cosmic.json")
local words: mut {string} = {}
local text, _ = Json.encode({ a = 1 })
words[#words + 1] = assert(text)
print("json", words[1])
local probed, _ = pcall(require, "cosmic.archive")
print("probed", probed)
return function(args: {string}): integer
  print("main", args[1])
  return 3
end
]]

local function test_closure_takes_the_requires_of_a_script_in_the_new_grammar_from_the_new_checker(tmp: string)
  assert(Fs.write(tmp .. "/new.tl", NEW_SCRIPT))
  searchable.share(tmp .. "/new.tl")
  local program = (assert(Proc.executable()))
  local ran = cosmic(tmp, { "sandbox", "--closure", "--", program, "new.tl", "x" })
  assert(ran.code == 3 and ran.out == 'json\t{"a":1}\nprobed\ttrue\nmain\tx\n', tostring(ran.code) .. ": " .. ran.out .. ran.err)
  assert(#left_over() == 0, table.concat(left_over(), " "))
end

--- An error nothing caught in a script sealed without [`cosmic.errors`] still names its place, but not beside a message that
--- names a line of the script already.
local function test_a_sealed_script_names_where_it_raised(tmp: string)
  local program = (assert(Proc.executable()))
  local function said(name: string, source: string): string
    assert(Fs.write(tmp .. "/" .. name, source))
    searchable.share(tmp .. "/" .. name)
    local ran = cosmic(tmp, { "sandbox", "--closure", "--", program, name })
    assert(ran.code == 1, tostring(ran.code) .. ran.out .. ran.err)
    return ran.err
  end
  assert(said("plain.tl", 'print("on")\nerror("plain", 0)\n') == "cosmic: plain\ncosmic: at plain.tl:2\n")
  assert(said("late.tl", 'error("... at 10:30: late", 0)\n') == "cosmic: ... at 10:30: late\ncosmic: at late.tl:1\n")
  assert(said("named.tl", 'error("named.tl: no words", 0)\n') == "cosmic: named.tl: no words\ncosmic: at named.tl:1\n")
  assert(said("blame.tl", 'local function f() error("two", 2) end\nf()\n') == "cosmic: blame.tl:2: two\n")
end

--- The core's own modules ([`cosmic.sys`]) are no database's, and a require
--- only of a type is not carried.
local function test_closure_takes_the_cores_modules_and_leaves_type_requires_out(tmp: string)
  assert(Fs.write(tmp .. "/sys.tl", [[
local sys = require("cosmic.sys")
local type Archive = require("cosmic.archive")
local Fs = require("cosmic.fs")
local _: Archive? = nil
local outside = assert(load("return (pcall(require, 'cosmic.' .. 'archive'))", "=outside"))
print("sys", type(sys.getpid), type(Fs.read), (outside()))
]]))
  searchable.share(tmp .. "/sys.tl")
  local ran = cosmic(tmp, { "sandbox", "--closure", "--", (assert(Proc.executable())), "sys.tl" })
  assert(ran.code == 0 and ran.out == "sys\tfunction\tfunction\tfalse\n", tostring(ran.code) .. ran.out .. ran.err)
end

--- A run under a umask that shuts every other user out seals a program its child still runs: a root caller's child,
--- another user, reads it as its group ([`cmd.cosmic.sandbox_nest_tool_test`] has the runs in a root of its own). The child starts
--- itself again on it, held to a policy of its own.
local function test_closure_runs_whatever_the_umask(tmp: string)
  assert(Fs.write(tmp .. "/run.tl", [[
local Child = require("cosmic.child")
local Proc = require("cosmic.proc")
return function(args: {string}): integer
  if args[1] == "inner" then print("inner ran") return 0 end
  local result = assert(Child.run({ assert(Proc.executable()), "inner" }, { timeout_ns = Child.FOREVER,
    stdout = "capture", stderr = "capture", policy = {} }))
  print(result.code, result.stdout, result.stderr)
  return 0
end
]]))
  searchable.share(tmp .. "/run.tl")
  local program = (assert(Proc.executable()))
  -- The core the child starts again is granted to run: a root caller's child has a copy of its own, which a run makes.
  local cores = "/run/cosmic-sandbox-cores"
  if sys.geteuid() ~= 0 then
    cores = Fs.dirname((assert(Child.core(), "a portable program has a core")))
  end
  assert(cosmic(tmp, { "sandbox", "--closure", "--", program, "run.tl", "inner" }).out == "inner ran\n")
  local before = sys.umask(63)
  local _ <close> = Defer.new(function()
    local _ = sys.umask(before)
  end)
  local ran = cosmic(tmp, { "sandbox", "--promise=fork", "--grant", cores .. ":rx", "--closure", "--", program, "run.tl" })
  local shown = cosmic(tmp, { "sandbox", "--explain", "--closure", "--", program, "run.tl" })
  assert(shown.code == 0, tostring(shown.code) .. shown.err)
  assert(ran.code == 0 and ran.out == "0\tinner ran\n\t\n", tostring(ran.code) .. ran.out .. ran.err)
end

--- A root caller's program cannot change the program it runs, even under a grant to write all of a TMPDIR every user
--- may search: neither write the file, change its mode, nor move its directory out of the run's cleanup.
local function test_a_root_callers_program_cannot_change_its_own(tmp: string)
  if sys.geteuid() ~= 0 then
    Test.skip("only a root caller's program runs as another user", "root")
  end
  assert(Fs.write(tmp .. "/run.tl", [[
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local own = assert(Proc.relaunch()).argv[3]!
local opened, _ = sys.open(own, sys.O_WRONLY)
local loosened, _ = sys.chmod(own, 511)
local moved, _ = sys.rename(Fs.dirname(own), Fs.dirname(own) .. "-moved")
local made, _ = sys.open(Fs.dirname(Fs.dirname(own)) .. "/made", sys.O_WRONLY | sys.O_CREAT, 384)
print(opened == nil, loosened == true, moved == true, made ~= nil)
]]))
  searchable.share(tmp .. "/run.tl")
  local given = assert(Test.environment()["TMPDIR"])
  searchable.open(given)
  -- Sticky and open to all, as /tmp is.
  assert(sys.chmod(given, 1023))
  for _, more in ipairs({ "--isolate=proc", "--isolate=file" }) do
    local ran = cosmic(tmp, { "sandbox", more, "--promise=fattr", "--cwd", tmp, "--grant", tmp .. ":r", "--grant",
      given .. ":rwc", "--closure", "--", (assert(Proc.executable())), "run.tl" })
    assert(ran.code == 0 and ran.out == "true\tfalse\tfalse\ttrue\n", more .. ": " .. tostring(ran.code) .. ran.out .. ran.err)
    assert(#left_over() == 0, table.concat(left_over(), " "))
    assert(Fs.remove(given .. "/made"))
  end
end

--- A program that a grant lets move the directory it runs from leaves nothing behind, whatever it put there: moved
--- within a TMPDIR of root's alone, which `isolate` file shows the program as its own, and where TMPDIR is named through
--- a link the program swaps for one of its own, which the run does not follow.
local function test_a_moved_program_is_removed_after_the_run(tmp: string)
  if sys.geteuid() ~= 0 then
    Test.skip("only a root caller's TMPDIR is shown to its program as its own")
  end
  assert(Fs.write(tmp .. "/run.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
return function(args: {string}): integer
  local top = args[1]!
  -- The start's own cosmic-root-* may still be beside it.
  local name = ""
  for _, found in ipairs(assert(Fs.list(top .. "/made"))) do
    if found:find("^sandbox%-") ~= nil then name = found end
  end
  assert(sys.rename(top .. "/made/" .. name, top .. "/moved"))
  assert(sys.rename(top .. "/way", top .. "/was"))
  assert(sys.symlink(top .. "/kept", top .. "/way"))
  assert(sys.rename(top .. "/kept/x", top .. "/kept/" .. name))
  print("moved")
  return 0
end
]]))
  searchable.share(tmp .. "/run.tl")
  local top = assert(sys.realpath(tmp)) .. "/top"
  assert(Fs.mkdirs(top .. "/made"))
  assert(Fs.mkdirs(top .. "/kept/x"))
  assert(Fs.write(top .. "/kept/x/file", "kept"))
  assert(sys.symlink(top .. "/made", top .. "/way"))
  assert(sys.chmod(top, 448))
  local ran = fixture.sealing(tmp, { "sandbox", "--isolate=file", "--promise=fattr", "--cwd", tmp, "--grant",
    tmp .. "/run.tl:r", "--grant", top .. ":rwc", "--closure", "--", (assert(Proc.executable())), "run.tl", top },
    top .. "/way")
  assert(ran.code == 0 and ran.out == "moved\n", tostring(ran.code) .. ran.out .. ran.err)
  local left: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(top))) do
    left[#left + 1] = name
  end
  table.sort(left)
  assert(table.concat(left, " ") == "kept made was way", table.concat(left, " "))
  local kept = assert(Fs.list(top .. "/kept"))
  assert(#kept == 1 and Fs.read(top .. "/kept/" .. kept[1]! .. "/file") == "kept", "the run removed what the link named")
end

--- The program's file is found where the program moved it, and a file the program put in its place is not removed.
--- No `isolate` file, whose bind of the file holds its name.
local function test_a_moved_program_file_is_removed_and_not_its_stand_in(tmp: string)
  if sys.geteuid() == 0 then
    Test.skip("a root caller's program runs as another user, which may not move the file")
  end
  assert(Fs.write(tmp .. "/run.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
return function(args: {string}): integer
  local top = args[1]!
  for _, found in ipairs(assert(Fs.list(top))) do
    if found:find("^sandbox%-") ~= nil then
      assert(sys.rename(top .. "/" .. found .. "/program.db", top .. "/moved"))
      assert(sys.rename(top .. "/other", top .. "/" .. found .. "/program.db"))
    end
  end
  print("moved")
  return 0
end
]]))
  local top = assert(sys.realpath(tmp)) .. "/top"
  assert(Fs.mkdirs(top))
  assert(Fs.write(top .. "/other", "kept"))
  local ran = cosmic(tmp, { "sandbox", "--promise=fattr", "--cwd", tmp, "--grant",
    tmp .. ":r", "--grant", top .. ":rwc", "--closure", "--", (assert(Proc.executable())), "run.tl", top }, top)
  assert(ran.code == 0 and ran.out == "moved\n", tostring(ran.code) .. ran.out .. ran.err)
  local left = assert(Fs.list(top))
  assert(#left == 1 and Fs.read(top .. "/" .. left[1]! .. "/program.db") == "kept", table.concat(left, " "))
end

--- What a root caller's program moves into its directory is not removed with it: root would remove what the program
--- itself could not. Its own file goes, though the program shut the directory.
local function test_what_a_program_moves_into_its_directory_stays(tmp: string)
  if sys.geteuid() ~= 0 then
    Test.skip("only a root caller's TMPDIR is shown to its program as its own")
  end
  assert(Fs.write(tmp .. "/run.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
return function(args: {string}): integer
  local top = args[1]!
  for _, found in ipairs(assert(Fs.list(top))) do
    if found:find("^sandbox%-") ~= nil then
      assert(sys.rename(top .. "/other", top .. "/" .. found .. "/other"))
      assert(sys.chmod(top .. "/" .. found, 0))
    end
  end
  print("moved")
  return 0
end
]]))
  searchable.share(tmp .. "/run.tl")
  local top = assert(sys.realpath(tmp)) .. "/top"
  assert(Fs.mkdirs(top .. "/other"))
  assert(Fs.write(top .. "/other/file", "kept"))
  assert(sys.chmod(top, 448))
  local ran = fixture.sealing(tmp, { "sandbox", "--isolate=file", "--promise=fattr", "--cwd", tmp, "--grant",
    tmp .. "/run.tl:r", "--grant", top .. ":rwc", "--closure", "--", (assert(Proc.executable())), "run.tl", top }, top)
  assert(ran.code == 0 and ran.out == "moved\n", tostring(ran.code) .. ran.out .. ran.err)
  local left = assert(Fs.list(top))
  assert(#left == 1, table.concat(left, " "))
  assert(table.concat(assert(Fs.list(top .. "/" .. left[1]!)), " ") == "other", "the program's file stayed, or the other went")
  assert(Fs.read(top .. "/" .. left[1]! .. "/other/file") == "kept")
end

--- A run leaves nothing in a TMPDIR it may write and search, but not read.
local function test_a_tmpdir_that_cannot_be_read_is_left_empty(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root reads every directory") end
  assert(Fs.write(tmp .. "/run.tl", "print('ran')\n"))
  searchable.share(tmp .. "/run.tl")
  assert(Fs.mkdirs(tmp .. "/drop"))
  assert(sys.chmod(tmp .. "/drop", 219))
  local ran = fixture.sealing(tmp, { "sandbox", "--closure", "--", (assert(Proc.executable())), "run.tl" }, tmp .. "/drop")
  assert(sys.chmod(tmp .. "/drop", 448))
  assert(ran.code == 0 and ran.out == "ran\n", tostring(ran.code) .. ran.out .. ran.err)
  assert(#assert(Fs.list(tmp .. "/drop")) == 0)
end

--- A descriptor the caller left closed is no way to the ones the run opens for itself, its directory's among them.
local function test_a_closed_descriptor_is_not_one_of_the_runs_own(tmp: string)
  assert(Fs.write(tmp .. "/run.tl", "print('ran')\n"))
  searchable.share(tmp .. "/run.tl")
  for number = 3, 9 do
    local ran = cosmic(tmp, { "sandbox", "--fd", tostring(number), "--closure", "--", (assert(Proc.executable())), "run.tl" })
    assert(ran.code == 125 and ran.err:find("--fd " .. tostring(number) .. ": ", 1, true) ~= nil,
      tostring(number) .. ": " .. tostring(ran.code) .. ran.out .. ran.err)
  end
end

--- A database that [`Store.seal`] wrote runs as it names, with no command
--- (this program) or with it, and a relative path is the one `--cwd` names.
local function test_database_runs_a_sealed_file(tmp: string)
  local chunk = assert(load("return function(args) print('db', args[1], pcall(require, 'cosmic.fs')) " ..
      "return 4 end", "=main"))
  assert(Store.seal({}, tmp .. "/p.db", { unchecked_bytecode = true, extra = { name = "main", bytecode = string.dump(chunk), -- checked: not_assignable
    source = "", requires = {} } }))
  searchable.share(tmp .. "/p.db")
  local program = (assert(Proc.executable()))
  local ran = cosmic(tmp, { "sandbox", "--database", "p.db", "--", program, "a" })
  assert(ran.code == 4 and ran.out:find("^db\ta\tfalse") ~= nil, tostring(ran.code) .. ran.out .. ran.err)
  local bare = cosmic(tmp, { "sandbox", "--database=" .. tmp .. "/p.db" })
  assert(bare.code == 4 and bare.out:find("^db\tnil\tfalse") ~= nil, tostring(bare.code) .. bare.out .. bare.err)
  assert(#left_over() == 0, "--database seals nothing")
  -- Only this program runs on a database.
  local other = cosmic(tmp, { "sandbox", "--system", "--database", "p.db", "--", "true" })
  assert(other.code == 125 and other.err:find("is not this program", 1, true) ~= nil, tostring(other.code) .. other.err)
end

--- A database whose way the caller cannot search is a start that failed, naming it.
local function test_a_database_the_caller_cannot_reach_is_refused(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root searches every directory") end
  assert(Fs.mkdirs(tmp .. "/shut"))
  assert(Fs.write(tmp .. "/shut/p.db", "never read\n"))
  assert(sys.chmod(tmp .. "/shut", 0))
  local shut = cosmic(tmp, { "sandbox", "--database", tmp .. "/shut/p.db" })
  assert(sys.chmod(tmp .. "/shut", 448))
  assert(shut.code == 125 and shut.err:find("shut", 1, true) ~= nil, tostring(shut.code) .. shut.err)
end

--- `--modules` seals exactly the modules it names, the first the main:
--- without the modules the main requires it cannot load, and with them it
--- runs -- the reply fake's main, which, with no replies beside the
--- program, says so and ends with 127.
local function test_modules_seals_exactly_the_named_modules(tmp: string)
  local program = (assert(Proc.executable()))
  local main = "internal.cosmic.fake_reply"
  local alone = cosmic(tmp, { "sandbox", "--modules", main, "--", program })
  assert(alone.code ~= 0 and alone.code < 125 and alone.err:find("cosmic.fs", 1, true) ~= nil,
    tostring(alone.code) .. alone.err)
  local names: mut {string} = { main }
  for _, name in ipairs(Store.closure({ main })) do
    if name ~= main then names[#names + 1] = name end
  end
  local whole = cosmic(tmp, { "sandbox", "--modules", table.concat(names, ","), "--", program })
  assert(whole.code == 127 and whole.err:find("no replies beside", 1, true) ~= nil,
    tostring(whole.code) .. ": " .. whole.out .. whole.err)
  assert(#left_over() == 0, "the sealed database goes with the run")
  -- The core's own module needs no database; as the main it has none to run.
  local core = cosmic(tmp, { "sandbox", "--modules", "cosmic.fs,cosmic.failure,cosmic.env,cosmic.sys", "--", program })
  assert(core.code ~= 125 and core.err:find("not a function", 1, true) ~= nil, tostring(core.code) .. core.err)
  local own = cosmic(tmp, { "sandbox", "--modules", "cosmic.sys,cosmic.fs,cosmic.env", "--", program })
  assert(own.code == 2 and own.err:find("cosmic.sys", 1, true) ~= nil, tostring(own.code) .. own.err)
  local missing = cosmic(tmp, { "sandbox", "--modules", "nowhere.module", "--", program })
  assert(missing.code == 2 and missing.err:find("nowhere.module", 1, true) ~= nil, tostring(missing.code) .. missing.err)
end
