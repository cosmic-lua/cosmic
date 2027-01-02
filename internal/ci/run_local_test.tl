--- The tests of [`internal/ci/run-local`]. Its git calls go to a stand-in git ([`stand_in_git`]), and its phases to
--- a stand-in tool ([`stand_in_phases`]), both in this process: the calls the snapshot makes, the index each is given,
--- and what a phase is given are what the tests check.
--- On a root host the test that hands files to the driver's user for real
--- runs only unsandboxed (`COSMIC_TEST_SANDBOX=0`): a sandbox maps no other user.
---
--- [`internal/ci/run-local`]: run-local
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Local = require("internal.ci.run_local")
local Maps = require("internal.ci.maps")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "system", "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, env = { "PATH" } }

--- A number a stand-in keeps.
local record Count
  mut value: integer
end

--- A string a stand-in keeps.
local record Text
  mut value: string
end

--- A stand-in git: the run's git calls are answered in this process, so the tests need no git.
---
--- Its index is a file of tracked paths, one a line, under the header [`INDEX`]; a file without the header is a
--- corrupt index, which git refuses. A tree and a commit are what the tracked files held when they were
--- written. A worktree is the files of its commit, and a `.git` file that names the commit, as a real
--- worktree's `.git` file names its git directory. As git does, it remembers each worktree it added until it is
--- removed or pruned (`registered`), and adds none at a path it remembers, even where that path is gone.
local FAKE_GIT = "/fake/bin/git"
local INDEX = "fake git index\n"

--- One call the run made of the stand-in git.
local record GitCall
  words: {string}
  --- `GIT_INDEX_FILE` as the call was given it, or "" when it was not.
  index: string
end

--- The stand-in git's trees and commits, by id, and its calls, in order.
local record FakeGit
  mut made: integer
  trees: mut {string:{string:string}}
  calls: mut {GitCall}
  --- The worktrees added and not yet removed or pruned, by path.
  registered: mut {string:boolean}
end

local fake: FakeGit = { made = 0, trees = {}, calls = {}, registered = {} }

--- Whether `.gitignore`'s lines name `name`: a line names a file of that name, or with a trailing `/` a
--- directory of it.
local function ignored(root: string, name: string, is_dir: boolean): boolean
  local rules = Fs.read(root .. "/.gitignore") or ""
  for line in rules:gmatch("[^\n]+") do
    if line == name or (is_dir and line == name .. "/") then return true end
  end
  return false
end

--- The paths under `root` that `git add -A` takes, not counting what the index already holds.
local function untracked(root: string, under: string, into: mut {string:boolean})
  local directory = if under == "" then root else root .. "/" .. under:sub(1, -2) end
  for _, name in ipairs((assert(Fs.list(directory)))) do
    local path = under .. name
    local status = assert(Fs.status(root .. "/" .. path))
    if name ~= ".git" and not ignored(root, name, status.is_dir == true) then
      if status.is_dir then untracked(root, path .. "/", into) else into[path] = true end
    end
  end
end

local function index_paths(file: string): {string}?, string
  local text = Fs.read(file)
  if text == nil then return {}, "" end
  if text:sub(1, #INDEX) ~= INDEX then return nil, "fatal: index file corrupt" end
  local paths: mut {string} = {}
  for line in text:sub(#INDEX + 1):gmatch("[^\n]+") do
    paths[#paths + 1] = line
  end
  return paths, ""
end

local function write_index(file: string, set: {string:boolean})
  local paths: mut {string} = {}
  for path in pairs(set) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  assert(Fs.write(file, INDEX .. table.concat(paths, "\n") .. "\n", 0x1a4))
end

--- `git add -A` on `file`, the index: what it tracks and is still there, and what is there and not ignored.
local function add_all(root: string, file: string): string
  local held, corrupt = index_paths(file)
  if held == nil then return corrupt end
  local set: mut {string:boolean} = {}
  for _, path in ipairs(held) do
    if assert(Fs.status(root .. "/" .. path)).exists then set[path] = true end
  end
  untracked(root, "", set)
  write_index(file, set)
  return ""
end

local function answered(code: integer, stdout: string, stderr: string): Child.Result
  return { code = code, ok = code == 0, timed_out = false, stdout = stdout, stderr = stderr, captured = {},
    truncated = false }
end

local function fresh(prefix: string): string
  fake.made = fake.made + 1
  return prefix .. tostring(fake.made)
end

--- What the stand-in git answers `words` (after `git -C <root>`) with.
local function fake_git(root: string, words: {string}, env: {string:string}, input?: string): Child.Result
  local index = env["GIT_INDEX_FILE"] or (root .. "/.git/index")
  local verb = table.concat(words, " ", 1, math.min(#words, 2))
  if table.concat(words, " ") == "rev-parse --git-path index" then
    return answered(0, ".git/index\n", "")
  elseif verb == "add -A" then
    local trouble = add_all(root, index)
    if trouble ~= "" then return answered(128, "", trouble .. "\n") end
    return answered(0, "", "")
  elseif words[1] == "write-tree" then
    local paths, trouble = index_paths(index)
    if paths == nil then return answered(128, "", trouble .. "\n") end
    local files: mut {string:string} = {}
    for _, path in ipairs(paths) do
      files[path] = assert(Fs.read(root .. "/" .. path))
    end
    local id = fresh("tree-")
    fake.trees[id] = files
    return answered(0, id .. "\n", "")
  elseif words[1] == "commit-tree" and #words == 4 and words[3] == "-p" and words[4] == "HEAD" then
    local files = fake.trees[words[2]]
    if files == nil or input == nil or input == "" then
      return answered(128, "", "fatal: no tree or message\n")
    end
    local id = fresh("commit-")
    fake.trees[id] = files
    return answered(0, id .. "\n", "")
  elseif verb == "worktree add" and #words == 6 and words[3] == "--quiet" and words[4] == "--detach" then
    local at, commit = words[5]!, words[6]!
    local files = fake.trees[commit]
    if files == nil or assert(Fs.status(at)).exists then
      return answered(128, "", "fatal: cannot add " .. at .. "\n")
    end
    if fake.registered[at] == true then
      return answered(128, "", "fatal: '" .. at .. "' is a missing but already registered worktree\n")
    end
    fake.registered[at] = true
    for path, bytes in pairs(files) do
      assert(Fs.mkdirs(Fs.dirname(at .. "/" .. path)))
      assert(Fs.write(at .. "/" .. path, bytes, assert(Fs.stat(root .. "/" .. path)).mode & 0x1ff))
    end
    assert(Fs.write(at .. "/.git", "fake worktree of " .. commit .. "\n"))
    return answered(0, "", "")
  elseif verb == "worktree remove" and #words == 4 and words[3] == "--force" then
    local at = words[4]!
    if not assert(Fs.status(at .. "/.git")).exists then
      return answered(128, "", "fatal: not a worktree\n")
    end
    assert(Fs.remove_tree(at))
    fake.registered[at] = nil
    return answered(0, "", "")
  elseif verb == "worktree prune" and #words == 2 then
    for at in pairs(fake.registered) do
      if not assert(Fs.status(at)).exists then fake.registered[at] = nil end
    end
    return answered(0, "", "")
  end
  return answered(129, "", "fake git: not stood in for: " .. table.concat(words, " ") .. "\n")
end

--- Stand the fake git in for the real one in `seams`: its path is found, and a run of it is answered here.
--- Returns what puts the seams back.
local function stand_in_git(seams: Local.Calls): function()
  local find, run = seams.proc_find, seams.child_run
  seams.proc_find = function(name: string): string?, string
    if name == "git" then return FAKE_GIT, "" end
    return find(name)
  end
  seams.child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    if argv[1] ~= FAKE_GIT then return run(argv, options) end
    assert(argv[2] == "-C", "the run named no checkout for git")
    local words: mut {string} = {}
    for position = 4, #argv do
      words[#words + 1] = argv[position]
    end
    local env: {string:string} = (options and options.env) or {}
    fake.calls[#fake.calls + 1] = { words = words, index = env["GIT_INDEX_FILE"] or "" }
    local input: string? = nil
    if options then input = options.input end
    return fake_git(assert(argv[3]), words, env, input), ""
  end
  return function() seams.proc_find, seams.child_run = find, run end
end

--- The commit a worktree the stand-in git made holds.
local function head(worktree: string): string
  return assert((assert(Fs.read(worktree .. "/.git"))):match("^fake worktree of (%S+)\n$"))
end

--- Add `path` to the checkout's index, as `git add -f` does even for a path `.gitignore` names.
local function track(root: string, path: string)
  local paths = assert(index_paths(root .. "/.git/index"))
  local set: mut {string:boolean} = { [path] = true }
  for _, held in ipairs(paths) do
    set[held] = true
  end
  write_index(root .. "/.git/index", set)
end

--- What a phase says and ends with, where a test has it end another way than [`traced`].
local record Phase
  says: string
  code: integer
end

--- The phase the stand-in tool runs, or nil for [`traced`], and whether the tool is stood in for.
local record FakeTool
  mut phase?: Phase
  mut placed: boolean
end

local tool: FakeTool = { placed = false }

--- A phase that records what it was given beside `TRACE`, and fails if it is named `fail`.
local function traced(phase: string, options: Child.Options): Phase
  local env = assert(options.env)
  local trace = assert(env["TRACE"])
  local function given(name: string): string return env[name] or "unset" end
  assert(Fs.append(trace, phase .. "\n"))
  assert(Fs.write(trace .. ".env", table.concat({
    assert(env["GITHUB_WORKSPACE"]), assert(env["RUNNER_TEMP"]), assert(env["TARGET"]),
    assert(env["COSMIC_ZIG_CACHE_FROM"]), assert(env["COSMIC_ZIG_GLOBAL_CACHE"]), assert(env["XDG_CACHE_HOME"]),
    "fixed_point=" .. (env["COSMIC_CI_FIXED_POINT"] or ""), "core_salt=" .. (env["COSMIC_CORE_SALT"] or ""),
    "event=" .. given("COSMIC_CI_EVENT"), "declared=" .. given("COSMIC_CI_DECLARED_KEYS"),
    "verdicts=" .. given("COSMIC_VERDICT_CACHE"), "unheld=" .. given("COSMIC_TEST_NO_SHARED"),
    "zig=" .. given("COSMIC_ZIG_CACHE_SEED"),
  }, "\n") .. "\n"))
  assert(Fs.write(trace .. ".seed", "from=" .. assert(env["COSMIC_ZIG_CACHE_FROM"]) .. " named=" ..
      assert(env["COSMIC_ZIG_CACHE"])))
  local seed = assert(env["COSMIC_ZIG_CACHE_SEED"])
  assert(Fs.mkdirs(seed .. "/zig-cache"))
  if (env["NO_BOOT"] or "") ~= "" then assert(Fs.write(seed .. ".unfinished", "")) end
  assert(Fs.append(seed .. "/zig-cache/built", assert(env["GITHUB_WORKSPACE"]) .. "\n"))
  assert(Fs.write(trace .. ".cwd", assert(options.cwd) .. "\n"))
  if phase == "fail" then return { says = "error: selected phase failed\n", code = 23 } end
  return { says = "", code = 0 }
end

--- Answers the run of a phase in this process, for good, so the tests need no shell. A test's own stand-in for
--- `child_run` comes before it.
local function stand_in_phases()
  if tool.placed then return end
  tool.placed = true
  local seams = Local.calls()
  local run = seams.child_run
  seams.child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    if argv[2] ~= "cmd/ci/main.tl" then return run(argv, options) end
    assert(assert(argv[1]):sub(-13) == "/o/bin/cosmic" and argv[3] == "platform" and #argv == 4, table.concat(argv, " "))
    local given = assert(options)
    local ended = tool.phase or traced(assert(argv[4]), given)
    local out = given.stdout
    if out is integer then
      assert(given.stderr == out, "a phase's errors go elsewhere than its log")
      assert(Descriptor.put(out, ended.says))
    else
      error("a phase was given no log")
    end
    return answered(ended.code, "", ""), ""
  end
end

--- A checkout, every file but the ignored ones in its index, and a phase tool that records its inputs. Tests
--- of snapshot mechanics use the ordinary path; native CI separately
--- proves the unmodified root entry changes credentials.
local function checkout(tmp: string): string, {string:string}
  local root = tmp .. "/source tree"
  assert(Fs.mkdirs(root .. "/o/bin"))
  assert(Fs.mkdirs(root .. "/cmd/ci"))
  assert(Fs.mkdirs(root .. "/internal/ci"))
  assert(Fs.write(root .. "/cmd/ci/main.tl", "fixture driver\n"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  -- The checkout builds in its o/, where the phase tool is; a candidate under the cache its driver is given, as
  -- internal/build/paths.tl names a build directory outside its project.
  assert(Fs.write(root .. "/internal/build/paths.tl", [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local record Paths end
function Paths.main(argv: {string}): integer
  local project = assert(argv[1])
  local directory = project .. "/o"
  if Fs.basename(project) == "candidate" then
    directory = assert(Env.get("XDG_CACHE_HOME")) .. "/trees/candidate"
  end
  print(directory)
  return 0
end
return Paths
]]))
  assert(Fs.write(root .. "/tracked", "old\n"))
  assert(Fs.write(root .. "/internal/ci/run_local.tl", "fixture entry\n"))
  assert(Fs.write(root .. "/.gitignore", "o/\nignored\n"))
  assert(Fs.write(root .. "/o/bin/cosmic", "fixture tool\n", 0x1ed))
  stand_in_phases()
  assert(Fs.mkdirs(root .. "/.git"))
  assert(add_all(root, root .. "/.git/index") == "")
  local env = Maps.with(Env.all(), { COSMIC_CI_LOCAL = tmp .. "/private state", COSMIC_ZIG_CACHE = tmp .. "/seed",
    COSMIC_ZIG_GLOBAL_CACHE = tmp .. "/global cache", TRACE = tmp .. "/trace", TMPDIR = tmp })
  return root, env
end

local function invoke(root: string, env: {string:string}, phases: {string}, uid?: integer): integer, string
  local seams = Local.calls()
  local all, getuid, put, mkdtemp = seams.env_all, seams.sys_getuid, seams.fs_put, seams.sys_mkdtemp
  local restore_git = stand_in_git(seams)
  local messages: mut {string} = {}
  seams.env_all = function(): {string:string} return env end
  -- A credentialed run makes its runtime copy under /tmp, which a sandboxed
  -- test cannot write: it goes under the test's TMPDIR instead.
  seams.sys_mkdtemp = function(template: string): (string) | (nil, string, integer)
    local tmpdir = env["TMPDIR"]
    if template:sub(1, 26) == "/tmp/cosmic-local-runtime." and tmpdir ~= nil then
      return mkdtemp(tmpdir .. template:sub(5))
    end
    return mkdtemp(template)
  end
  -- This selects the ordinary path for snapshot tests on a root-only
  -- development host. It is not credential-transition evidence.
  seams.sys_getuid = function(): integer return uid or 1000 end
  seams.fs_put = function(fd: integer, bytes: string): boolean, string
    if fd == Descriptor.stderr then
      messages[#messages + 1] = bytes
      return true, ""
    end
    return put(fd, bytes)
  end
  local status: Count = { value = -1 }
  local called, raised = pcall(function()
    status.value = Local.run(phases, root .. "/internal/ci/run_local.tl")
  end)
  seams.env_all, seams.sys_getuid, seams.fs_put, seams.sys_mkdtemp = all, getuid, put, mkdtemp
  restore_git()
  assert(called, tostring(raised))
  return status.value, table.concat(messages)
end

--- What [`invoke`] came to, a raise caught.
local record Tried
  mut ok: boolean
  mut code: integer
  mut diagnostic: string
  mut raised: string
end

local function trying(root: string, env: {string:string}, phases: {string}, uid?: integer): Tried
  local tried: Tried = { ok = false, code = -1, diagnostic = "", raised = "" }
  local called, raised = pcall(function()
    local code, diagnostic = invoke(root, env, phases, uid)
    tried.code, tried.diagnostic = code, diagnostic
  end)
  tried.ok = called
  if not called then tried.raised = tostring(raised) end
  return tried
end

local function test_snapshot_keeps_working_changes_and_the_real_index(tmp: string)
  local root, env = checkout(tmp)
  assert(Fs.write(root .. "/tracked", "working\n"))
  assert(Fs.write(root .. "/untracked", "new\n"))
  assert(Fs.write(root .. "/ignored", "excluded\n"))
  local index = assert(Fs.read(root .. "/.git/index"))
  local first = #fake.calls + 1
  assert(invoke(root, env, { "build" }) == 0)
  local candidate = assert(Fs.absolute(assert(env["COSMIC_CI_LOCAL"]) .. "/candidate"))
  assert(assert(Fs.read(candidate .. "/tracked")) == "working\n")
  assert(assert(Fs.read(candidate .. "/untracked")) == "new\n")
  assert(assert(Fs.status(candidate .. "/ignored")).exists == false)
  assert(assert(Fs.read(root .. "/.git/index")) == index, "the snapshot changed the actual index")
  -- The index is staged in a private copy: only `add` and `write-tree` are given it, and never the real one.
  local made: mut {string} = {}
  for position = first, #fake.calls do
    local call = fake.calls[position]!
    local verb = assert(call.words[1])
    made[#made + 1] = verb
    if verb == "add" or verb == "write-tree" then
      assert(call.index ~= "" and Fs.basename(call.index) == "index" and
          Fs.basename(Fs.dirname(call.index)):match("^cosmic%-ci%-local%-index%.") ~= nil, verb .. ": " .. call.index)
    else
      assert(call.index == "", verb .. " was given the private index")
    end
  end
  assert(table.concat(made, " ") == "rev-parse add write-tree commit-tree worktree worktree", table.concat(made, " "))
  assert(assert(Fs.status(root .. "/internal/ci/o")).exists == false, "source CI database was created")
  local environment = assert(Fs.read(assert(env["TRACE"]) .. ".env"))
  assert(environment:find(candidate, 1, true) and environment:find(assert(env["COSMIC_ZIG_CACHE"]), 1, true) and
      environment:find(assert(env["COSMIC_ZIG_GLOBAL_CACHE"]), 1, true), "spaced paths or cache inputs changed")
end

local function test_snapshot_keeps_tracked_and_force_added_ignored_files(tmp: string)
  local root, env = checkout(tmp)
  assert(Fs.write(root .. "/tracked", "updated tracked\n"))
  assert(Fs.write(root .. "/.gitignore", "o/\ntracked\nforced\nignored\n"))
  assert(Fs.write(root .. "/forced", "forced staged\n"))
  track(root, "forced")
  local index = assert(Fs.read(root .. "/.git/index"))
  assert(invoke(root, env, { "build" }) == 0)
  local candidate = assert(Fs.absolute(assert(env["COSMIC_CI_LOCAL"]) .. "/candidate"))
  assert(assert(Fs.read(candidate .. "/tracked")) == "updated tracked\n")
  assert(assert(Fs.read(candidate .. "/forced")) == "forced staged\n")
  assert(assert(Fs.read(root .. "/.git/index")) == index, "private snapshot changed the actual index")
end

--- A candidate a stopped run left registered but gone (its directory removed, the worktree never pruned) does not
--- stop the next run: the run prunes before it adds the candidate again.
local function test_a_candidate_left_registered_but_gone_is_pruned(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "build" }) == 0)
  local candidate = assert(Fs.absolute(assert(env["COSMIC_CI_LOCAL"]) .. "/candidate"))
  assert(fake.registered[candidate] == true, "the stand-in git did not register the candidate")
  assert(Fs.remove_tree(candidate))
  assert(Fs.write(root .. "/tracked", "after the stop\n"))
  assert(invoke(root, env, { "build" }) == 0)
  assert(assert(Fs.read(candidate .. "/tracked")) == "after the stop\n")
end

--- A named rerun copies internal/ci/ afresh, the candidate kept; the driver's
--- database is in the project's build directory, outside the copy, and
--- an o/ an older driver left in it goes with the rest.
local function test_named_rerun_refreshes_ci_but_keeps_candidate(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "build" }) == 0)
  local state = env["COSMIC_CI_LOCAL"]
  assert(Fs.mkdirs(assert(state) .. "/ci/internal/ci/o"))
  assert(Fs.write(assert(state) .. "/ci/internal/ci/o/sentinel", "stale"))
  assert(Fs.write(assert(state) .. "/ci/obsolete", "remove"))
  assert(Fs.write(root .. "/cmd/ci/main.tl", "edited fixture\n"))
  assert(Fs.write(root .. "/tracked", "later\n"))
  assert(invoke(root, env, { "fixtures" }) == 0)
  assert(assert(Fs.read(assert(state) .. "/candidate/tracked")) == "old\n")
  assert(assert(Fs.read(assert(state) .. "/ci/cmd/ci/main.tl")) == "edited fixture\n")
  assert(assert(Fs.status(assert(state) .. "/ci/internal/ci/o")).exists == false)
  assert(assert(Fs.status(assert(state) .. "/ci/obsolete")).exists == false)
  assert(assert(Fs.read(assert(env["TRACE"]))) == "build\nfixtures\n")
end

--- `boot` makes a fresh candidate as `build` does, and asks the driver for no suite.
local function test_boot_makes_a_fresh_candidate(tmp: string)
  local root, env = checkout(tmp)
  local state = assert(env["COSMIC_CI_LOCAL"])
  assert(invoke(root, env, { "boot" }) == 0)
  assert(assert(Fs.read(state .. "/candidate/tracked")) == "old\n")
  assert(Fs.write(root .. "/tracked", "later\n"))
  assert(invoke(root, env, { "boot", "self-rebuild" }) == 0)
  assert(assert(Fs.read(state .. "/candidate/tracked")) == "later\n", "the last candidate was kept")
  assert(assert(Fs.read(assert(env["TRACE"]))) == "boot\nboot\nself-rebuild\n")
end

--- A run keeps a record of itself in its state while it runs and removes it however it ends, and says its status
--- last. A record left by a run killed outright is said of at the next: a host restarted under it, or its process
--- killed.
local function test_a_run_that_did_not_end_is_said_of_by_the_next(tmp: string)
  local root, env = checkout(tmp)
  local tried = trying(root, env, { "build" })
  assert(tried.ok and tried.code == 0, tried.raised)
  assert(tried.diagnostic:match("run%-local: exit 0%s*$") ~= nil, tried.diagnostic)
  local state = assert(env["COSMIC_CI_LOCAL"])
  assert(assert(Fs.status(state .. "/running")).exists == false, "an ended run left its record")
  assert(Fs.write(state .. "/running", "run-local\npid 2147483646\nstarted 1\nboot gone\nphases build\n"))
  local next_run = trying(root, env, { "fixtures" })
  assert(next_run.ok and next_run.code == 0, next_run.raised)
  assert(next_run.diagnostic:find("the last run here (phases build, ", 1, true) ~= nil, next_run.diagnostic)
  assert(assert(Fs.status(state .. "/running")).exists == false)
  local record = "run-local\npid 7\nstarted 600\nboot b1\nphases \n"
  local restarted = Local.unended(record, "b2", 1200)
  assert(restarted:find("^the last run here %(phases all, started 10 min ago%) did not end: the host restarted") ~=
      nil, restarted)
  assert(Local.unended(record, "b1", 1200):find("its process 7 was killed", 1, true) ~= nil)
  assert(Local.unended(record, "b1", 1200):find("restarted", 1, true) == nil)
  assert(Local.unended(record, "", 1200):find("its process 7 was killed.*, or the host restarted$") ~= nil)
  assert(Local.unended("not a record\n", "b1", 1200) == "")
  -- A record that names phases or a boot in other bytes than a run writes is no run's: none of it is said.
  assert(Local.unended("run-local\npid 7\nstarted 600\nboot b1\nphases \27[2J\n", "b1", 1200) == "")
  -- A link or a FIFO there is not read.
  local state_now = assert(env["COSMIC_CI_LOCAL"])
  assert(sys.mkfifo(state_now .. "/running", 0x180))
  local past_fifo = trying(root, env, { "fixtures" })
  assert(past_fifo.ok and past_fifo.code == 0, past_fifo.raised .. past_fifo.diagnostic)
  assert(past_fifo.diagnostic:find("the last run here", 1, true) == nil, past_fifo.diagnostic)
  assert(assert(Fs.status(state_now .. "/running")).exists == false, "the run left its record")
end

--- A run holds its state to its end: one started beside it is refused before it touches anything there, and the next
--- is not.
local function test_a_run_beside_a_live_one_is_refused(tmp: string)
  local root, env = checkout(tmp)
  local seams = Local.calls()
  local run = seams.child_run
  local state = assert(env["COSMIC_CI_LOCAL"])
  local beside: Tried = { ok = false, code = -1, diagnostic = "", raised = "" }
  local record: Text = { value = "" }
  seams.child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    if argv[2] == "cmd/ci/main.tl" then
      seams.child_run = run
      beside = trying(root, env, { "build" })
      record.value = Fs.read(state .. "/running") or ""
    end
    return run(argv, options)
  end
  local first = trying(root, env, { "build" })
  seams.child_run = run
  assert(first.ok and first.code == 0, first.raised .. first.diagnostic)
  assert(beside.ok and beside.code == 2 and beside.diagnostic:find("its record names process " .. tostring(sys.getpid()) ..
      ". Wait", 1, true) ~= nil, beside.raised .. beside.diagnostic)
  assert(record.value ~= "", "the refused run removed the live one's record")
  assert(assert(Fs.read(assert(env["TRACE"]))) == "build\n", "the refused run ran a phase")
  assert(invoke(root, env, { "fixtures" }) == 0)
end

--- A fresh candidate builds in a fresh build directory: what the last one built, outside its worktree, goes when
--- the worktree does, or the build phase refuses the database there. A named phase, which keeps the candidate,
--- keeps what it built, and the build directory of another project in the same cache is no candidate's.
local function test_a_fresh_candidate_clears_the_build_directory_of_the_last(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "build" }) == 0)
  local trees = assert(Fs.absolute(assert(env["COSMIC_CI_LOCAL"]))) .. "/cache/trees"
  for _, project in ipairs({ "candidate", "ci" }) do
    assert(Fs.mkdirs(trees .. "/" .. project))
    assert(Fs.write(trees .. "/" .. project .. "/build.db", "built\n"))
  end
  assert(invoke(root, env, { "fixtures" }) == 0)
  assert(assert(Fs.read(trees .. "/candidate/build.db")) == "built\n", "a named phase cleared what its candidate built")
  assert(invoke(root, env, { "build" }) == 0)
  assert(assert(Fs.status(trees .. "/candidate")).exists == false, "a fresh candidate kept the last one's build directory")
  assert(assert(Fs.read(trees .. "/ci/build.db")) == "built\n", "a fresh candidate cleared another project's build directory")
end

--- A candidate whose last build directory cannot be named is not left for a named phase to run on that build.
local function test_a_candidate_whose_build_directory_is_not_named_is_removed(tmp: string)
  local root, env = checkout(tmp)
  assert(Fs.write(root .. "/internal/build/paths.tl", [[
local Fs = require("cosmic.fs")
local record Paths end
function Paths.main(argv: {string}): integer
  local project = assert(argv[1])
  if Fs.basename(project) == "candidate" then return 1 end
  print(project .. "/o")
  return 0
end
return Paths
]]))
  local tried = trying(root, env, { "build" })
  assert(tried.ok and tried.code == 2 and tried.diagnostic:find("candidate build directory", 1, true) ~= nil,
    tried.diagnostic .. tried.raised)
  assert(assert(Fs.status(assert(env["COSMIC_CI_LOCAL"]) .. "/candidate")).exists == false, "the candidate was kept")
  assert(assert(Fs.status(assert(env["TRACE"]))).exists == false, "a phase ran")
end

local function test_default_phases_keep_the_workflow_order(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, {}) == 0)
  assert(assert(Fs.read(assert(env["TRACE"]))) ==
      "build\ndarwin-suite\nassemble\nfixtures\nportable\n")
end

local function test_fixed_point_is_skipped_unless_the_caller_runs_it(tmp: string)
  local root, env = checkout(tmp)
  local unset: mut {string:string} = {}
  for name, value in pairs(env) do
    if name ~= "COSMIC_CI_FIXED_POINT" then unset[name] = value end
  end
  local names_it <const> = "COSMIC_CI_FIXED_POINT=run runs it"
  local built, build_said = invoke(root, unset, { "build" })
  assert(built == 0 and build_said:find(names_it, 1, true) == nil, build_said)
  local trace = assert(env["TRACE"]) .. ".env"
  assert(assert(Fs.read(trace)):find("\nfixed_point=skip\n", 1, true), "an unset COSMIC_CI_FIXED_POINT was not skip")
  assert(assert(Fs.read(trace)):find("\ncore_salt=bytes\n", 1, true), "a phase's `cosmic check` would skip what main's passed")
  assert(invoke(root, Maps.with(unset, { COSMIC_CI_FIXED_POINT = "run" }), { "build" }) == 0)
  assert(assert(Fs.read(trace)):find("\nfixed_point=run\n", 1, true), "the caller's COSMIC_CI_FIXED_POINT was replaced")
  assert(invoke(root, Maps.with(unset, { COSMIC_CI_FIXED_POINT = "" }), { "build" }) == 0)
  assert(assert(Fs.read(trace)):find("\nfixed_point=\n", 1, true), "the caller's empty COSMIC_CI_FIXED_POINT was replaced")
  local fixed, fixtures_said = invoke(root, unset, { "fixtures" })
  assert(fixed == 0 and fixtures_said:find(names_it, 1, true) ~= nil, "a skip was not said: " .. fixtures_said)
  local ran, ran_said = invoke(root, Maps.with(unset, { COSMIC_CI_FIXED_POINT = "run" }), { "fixtures" })
  assert(ran == 0 and ran_said:find(names_it, 1, true) == nil, ran_said)
end

--- A run stands on the verdicts, and builds on the zig cache, that the checkout's last run left in its state, though
--- its candidate is a fresh one; a caller's COSMIC_CI_EVENT, even empty, is kept.
local function test_a_run_stands_on_what_the_last_one_left(tmp: string)
  local root, env = checkout(tmp)
  local bare = Maps.without(env, { "COSMIC_CI_EVENT", "COSMIC_CI_DECLARED_KEYS", "COSMIC_VERDICT_CACHE",
    "COSMIC_TEST_NO_SHARED" })
  local state = assert(env["COSMIC_CI_LOCAL"])
  local trace = assert(env["TRACE"]) .. ".env"
  assert(invoke(root, bare, { "build" }) == 0)
  local first = assert(Fs.read(trace))
  assert(first:find("\nevent=local\ndeclared=1\nverdicts=[^\n]*/private state/cache/verdicts/verdicts%.db\nunheld=unsandboxed\n") ~= nil, first)
  assert(first:find("\nzig=[^\n]*/private state/zig%-build\n") ~= nil, first)
  assert(invoke(root, bare, { "build" }) == 0)
  local again = assert(Fs.read(trace))
  assert(again:match("\nevent=.*$") == first:match("\nevent=.*$"), "a second run was given other caches")
  -- The kept cache is the one built in, and what it was started from is not read again: root's may be one the driver's
  -- user cannot.
  assert(assert(Fs.read(assert(env["TRACE"]) .. ".seed")) == "from= named=", "a second run was given the seed")
  local _, builds = assert(Fs.read(state .. "/zig-build/zig-cache/built")):gsub("\n", "")
  assert(builds == 2, "the second candidate lost the first one's zig cache")
  assert(invoke(root, Maps.with(bare, { COSMIC_CI_EVENT = "" }), { "build" }) == 0)
  assert(assert(Fs.read(trace)):find("\nevent=\n", 1, true) ~= nil, "the caller's empty COSMIC_CI_EVENT was replaced")
  -- A boot that did not end is not built on: the cache starts again from the seed.
  assert(invoke(root, Maps.with(bare, { NO_BOOT = "1" }), { "build" }) == 0)
  local _, before = assert(Fs.read(state .. "/zig-build/zig-cache/built")):gsub("\n", "")
  assert(before == 4, "a cache was dropped after a boot that ended")
  -- A named phase makes no candidate and clears nothing.
  assert(invoke(root, bare, { "fixtures" }) == 0)
  local _, said = invoke(root, bare, { "build" })
  assert(said:find("the last boot on it did not finish", 1, true) ~= nil, said)
  local _, after = assert(Fs.read(state .. "/zig-build/zig-cache/built")):gsub("\n", "")
  assert(after == 1, "a boot that did not end left its cache")
  assert(assert(Fs.read(assert(env["TRACE"]) .. ".seed")) == "from=" .. tmp .. "/seed named=", "the seed was not named again")
end

--- A state that has none starts with the compiles the checkout's own builds keep, what a build still writing them has
--- committed included; later candidates keep the state's, and a cache the caller names is not copied.
local function test_a_first_candidate_starts_with_the_checkouts_own_compiles(tmp: string)
  local root, env = checkout(tmp)
  local bare = Maps.with(Maps.without(env, { "COSMIC_BUILD_CACHE" }), { XDG_CACHE_HOME = tmp .. "/xdg" })
  local state = assert(env["COSMIC_CI_LOCAL"])
  local from, to = tmp .. "/xdg/cosmic/build/cache.db", state .. "/cache/cosmic/build/cache.db"
  local function copied(): boolean return assert(Fs.status(to)).exists end
  assert(invoke(root, bare, { "build" }) == 0, "a checkout with no compiles of its own was refused")
  assert(not copied())
  assert(Fs.mkdirs(Fs.dirname(from)))
  do
    local db <close> = assert(Sqlite.open(from, { writable = true, wal = true }))
    assert(db:exec("CREATE TABLE t (v TEXT)"))
    -- Committed to the write-ahead log alone, which a copy of the file would leave behind.
    assert(db:exec("INSERT INTO t VALUES ('first')"))
    assert(invoke(root, Maps.with(bare, { COSMIC_BUILD_CACHE = "0" }), { "build" }) == 0)
    assert(not copied(), "a cache was copied past the one the caller names")
    assert(invoke(root, bare, { "fixtures" }) == 0)
    assert(not copied(), "a named phase, which makes no candidate, copied a cache")
    assert(invoke(root, bare, { "build" }) == 0)
    assert(db:exec("INSERT INTO t VALUES ('second')"))
    assert(invoke(root, bare, { "build" }) == 0)
    local copy <close> = assert(Sqlite.open(to))
    local rows = assert(copy:rows("SELECT v FROM t"))
    assert(#rows == 1 and assert(rows[1]):text(1) == "first", "the state's own cache was replaced")
    assert((assert(Fs.stat(to)).mode & 0x3f) == 0, "others can open the copy")
  end
  -- One that cannot be copied costs time, not the run: a database whose later pages are no pages stops the copy half
  -- made, and a link to itself cannot be looked at.
  local whole = assert(Fs.read(from))
  for _, breaks in ipairs({
      function()
        assert(Fs.write(from, whole:sub(1, 4096) .. ("x"):rep(#whole)))
      end,
      function()
        assert(Fs.remove(from))
        assert(Fs.symlink(from, from))
      end,
  }) do
    assert(Fs.remove_tree(state .. "/cache"))
    breaks()
    local status, said = invoke(root, bare, { "build" })
    assert(status == 0 and said:find("could not copy " .. from, 1, true) ~= nil, said)
    local left, _ = Fs.list(Fs.dirname(to))
    assert(left == nil or #left == 0, "a copy that failed was left")
  end
end

local function test_phase_failure_stops_and_preserves_its_status(tmp: string)
  local root, env = checkout(tmp)
  local code, diagnostic = invoke(root, env, { "build", "fail", "fixtures" })
  assert(code == 23 and diagnostic:find("error: selected phase failed", 1, true) ~= nil)
  assert(assert(Fs.read(assert(env["TRACE"]))) == "build\nfail\n")
end

local function test_failed_log_is_bounded_and_never_read_whole(tmp: string)
  local root, env = checkout(tmp)
  tool.phase = { says = ("x"):rep(200000) .. "\nerror: too late\n", code = 29 }
  local seams = Local.calls()
  local read = seams.fs_read
  seams.fs_read = function(path: string): string?, string
    assert(not path:match("/logs/.*%.log$"), "failure log was read whole")
    return read(path)
  end
  local tried = trying(root, env, { "build" })
  seams.fs_read = read
  tool.phase = nil
  assert(tried.ok, tried.raised)
  assert(tried.code == 29 and #tried.diagnostic < 70000 and tried.diagnostic:find("log diagnostics stopped", 1, true) ~= nil)
end

local function test_state_paths_refuse_containment_and_symlink_roots(tmp: string)
  local root, env = checkout(tmp)
  for _, path in ipairs({ root .. "/state", root, tmp, "/", "relative" }) do
    assert(invoke(root, Maps.with(env, { COSMIC_CI_LOCAL = path }), { "build" }) == 2, "unsafe state accepted: " .. path)
  end
  local outside = tmp .. "/outside"
  assert(Fs.mkdirs(outside))
  assert(Fs.write(outside .. "/sentinel", "unchanged"))
  assert(Fs.chmod(outside, 0x1c0))
  local link = tmp .. "/state-link"
  assert(Fs.symlink(outside, link))
  assert(invoke(root, Maps.with(env, { COSMIC_CI_LOCAL = link }), { "build" }) == 2)
  assert(assert(Fs.read(outside .. "/sentinel")) == "unchanged" and (assert(Fs.stat(outside)).mode & 0x1ff) == 0x1c0)
end

local function test_default_base_symlink_is_refused_before_mutation(tmp: string)
  local root, env = checkout(tmp)
  local outside = tmp .. "/outside"
  assert(Fs.mkdirs(outside))
  assert(Fs.write(outside .. "/sentinel", "unchanged"))
  assert(Fs.chmod(outside, 0x1c0))
  assert(Fs.symlink(outside, tmp .. "/cosmic-ci-local-0"))
  assert(invoke(root, Maps.without(env, { "COSMIC_CI_LOCAL" }), { "build" }, 0) == 2)
  assert(assert(Fs.read(outside .. "/sentinel")) == "unchanged" and (assert(Fs.stat(outside)).mode & 0x1ff) == 0x1c0)
  assert(#assert(Fs.list(outside)) == 1, "refusal created state beneath symlink target")
end

--- The default base's name is known to every local user: one that another
--- user owns, or that others can write, is refused before anything is put
--- in it.
local function test_default_base_of_another_or_open_to_others_is_refused(tmp: string)
  local root, env = checkout(tmp)
  local uid = sys.getuid()
  local base = tmp .. "/cosmic-ci-local-" .. tostring(uid)
  assert(Fs.mkdirs(base))
  assert(Fs.chmod(base, 0x1ff))
  local default = Maps.without(env, { "COSMIC_CI_LOCAL" })
  assert(invoke(root, default, { "build" }, uid) == 2)
  assert(#assert(Fs.list(base)) == 0, "a refused base was written")
  assert(Fs.chmod(base, 0x1c0))
  local other = tmp .. "/cosmic-ci-local-" .. tostring(uid + 1)
  assert(Fs.mkdirs(other))
  assert(Fs.chmod(other, 0x1c0))
  assert(invoke(root, default, { "build" }, uid + 1) == 2)
  assert(#assert(Fs.list(other)) == 0, "another's base was written")
end

--- A run on the default base records its checkout beside its state, and removes each state whose recorded checkout
--- is gone. A state with no record, or one whose checkout is there, is kept.
local function test_a_default_run_removes_the_state_of_a_checkout_that_is_gone(tmp: string)
  -- The run takes the ordinary path as `uid`: as root it would hand its state to the driver's user, who cannot
  -- reach this test's directory, so it runs as user 1000, which owns the base. Root removes even the stuck state.
  local real = sys.getuid()
  local uid = if real == 0 then 1000 else real end
  local root, env = checkout(tmp)
  local base = tmp .. "/cosmic-ci-local-" .. tostring(uid)
  assert(Fs.mkdirs(base))
  assert(Fs.chmod(base, 0x1c0))
  if real == 0 then assert(sys.chown(base, uid, uid)) end
  local states: {string: string} = { ["11"] = tmp .. "/gone", ["22"] = root, ["33"] = "" }
  for key, source in pairs(states) do
    assert(Fs.mkdirs(base .. "/" .. key .. "/candidate"))
    assert(Fs.write(base .. "/" .. key .. "/candidate/held", "bytes\n"))
    if source ~= "" then assert(Fs.write(base .. "/" .. key .. ".source", source .. "\n")) end
  end
  -- A state that cannot be removed is said and left, and the run goes on.
  local stuck = base .. "/44/cache/ro"
  assert(Fs.mkdirs(stuck))
  assert(Fs.write(stuck .. "/held", "bytes\n"))
  assert(Fs.chmod(stuck, 0x16d))
  assert(Fs.write(base .. "/44.source", tmp .. "/also gone\n"))
  -- One a run still holds is left too.
  assert(Fs.mkdirs(base .. "/55"))
  assert(Fs.write(base .. "/55.source", tmp .. "/gone but run\n"))
  local live = assert(sys.open(base .. "/55", sys.O_RDONLY))
  assert(sys.flock(live, "exclusive", 0))
  local code, said = invoke(root, Maps.without(env, { "COSMIC_CI_LOCAL" }), { "build" }, uid)
  assert(Descriptor.close(live))
  assert(said:find("could not remove the state of " .. tmp .. "/gone but run, which is gone", 1, true) ~= nil and
      assert(Fs.status(base .. "/55.source")).exists and assert(Fs.status(base .. "/55")).exists, said)
  assert(Fs.remove(base .. "/55.source"))
  assert(Fs.remove_tree(base .. "/55"))
  if real ~= 0 then assert(Fs.chmod(stuck, 0x1ed)) end
  assert(code == 0, said)
  assert(said:find("removed the state of " .. tmp .. "/gone, which is gone", 1, true) ~= nil, said)
  if real ~= 0 then
    assert(said:find("could not remove the state of " .. tmp .. "/also gone, which is gone", 1, true) ~= nil, said)
    assert(assert(Fs.status(base .. "/44.source")).exists, "the record of a state left was removed")
  end
  assert(not assert(Fs.status(base .. "/11")).exists and not assert(Fs.status(base .. "/11.source")).exists)
  assert(assert(Fs.status(base .. "/22/candidate/held")).exists and assert(Fs.status(base .. "/33/candidate/held")).exists)
  local own: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(base))) do
    local key = name:match("^(%x+)%.source$")
    if key ~= nil and states[key] == nil and key ~= "44" then own[#own + 1] = name end
  end
  assert(#own == 1 and assert(Fs.read(base .. "/" .. own[1])) == assert(Fs.absolute(root)) .. "\n", table.concat(own, " "))
end

local function test_root_account_refusal_creates_no_state(tmp: string)
  local root, env = checkout(tmp)
  for _, name in ipairs({ "root", "cosmic-user-that-does-not-exist-95672" }) do
    assert(invoke(root, Maps.with(env, { COSMIC_CI_LOCAL_USER = name }), { "build" }, 0) == 2)
    assert(assert(Fs.status(assert(env["COSMIC_CI_LOCAL"]))).exists == false and assert(Fs.status(assert(env["TRACE"]))).exists == false)
  end
end

--- Root drops to "daemon" unless told otherwise, and to no account with an overflow id, user's or group's, which a
--- sandbox refuses for its user: the run ends before it makes anything, at the default place of its state too.
local function test_root_drops_to_daemon_and_to_no_overflow_id(tmp: string)
  local root, env = checkout(tmp)
  local bare = Maps.without(env, { "COSMIC_CI_LOCAL_USER", "SUDO_USER", "COSMIC_CI_LOCAL" })
  local seams = Local.calls()
  local original = seams.proc_user
  for _, ids in ipairs({ { 65534, 65532 }, { 65532, 65534 }, { 65535, 65532 } }) do
    local asked: Text = { value = "" }
    seams.proc_user = function(name: string): Proc.User?, string
      asked.value = name
      return { uid = assert(ids[1]), gid = assert(ids[2]) }, ""
    end
    local tried = trying(root, bare, { "build" }, 0)
    seams.proc_user = original
    assert(tried.ok and tried.code == 2, tried.diagnostic .. tried.raised)
    assert(asked.value == "daemon", asked.value)
    assert(tried.diagnostic:find("an overflow id", 1, true) ~= nil and
        tried.diagnostic:find("COSMIC_CI_LOCAL_USER", 1, true) ~= nil, tried.diagnostic)
    assert(assert(Fs.status(tmp .. "/cosmic-ci-local-0")).exists == false, "a state was made before the refusal")
  end
end

local function test_credential_setup_refusal_precedes_state_and_phase(tmp: string)
  local root, env = checkout(tmp)
  local seams = Local.calls()
  local user, run = seams.proc_user, seams.child_run
  seams.proc_user = function(_name: string): Proc.User?, string
    return { uid = 65532, gid = 65532 }, ""
  end
  seams.child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    if options and options.credentials then return nil, "injected credential refusal" end
    return run(argv, options)
  end
  local tried = trying(root, env, { "build" }, 0)
  seams.proc_user, seams.child_run = user, run
  assert(tried.ok, tried.raised)
  assert(tried.code == 2 and tried.diagnostic:find("injected credential refusal", 1, true) ~= nil)
  assert(assert(Fs.status(assert(env["COSMIC_CI_LOCAL"]))).exists == false and assert(Fs.status(assert(env["TRACE"]))).exists == false)
end

local function test_snapshot_error_cleans_private_index_and_keeps_old_candidate(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "build" }) == 0)
  local candidate = assert(Fs.absolute(assert(env["COSMIC_CI_LOCAL"]) .. "/candidate"))
  local snapshot = head(candidate)
  assert(Fs.write(root .. "/.git/index", "corrupt private-index source"))
  assert(invoke(root, env, { "build" }) == 2)
  assert(head(candidate) == snapshot)
  for _, entry in ipairs((assert(Fs.list(tmp)))) do
    assert(not entry:match("^cosmic%-ci%-local%-index%."), "private index scratch survived failure")
  end
end

local function test_missing_candidate_and_invalid_phase_are_refused(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "fixtures" }) == 2)
  assert(assert(Fs.status(assert(env["TRACE"]))).exists == false)
  assert(invoke(root, env, { "../escape" }) == 2)
  assert(assert(Fs.status(tmp .. "/escape.log")).exists == false)
end

local function test_state_ancestor_alias_cannot_place_state_inside_checkout(tmp: string)
  local root, env = checkout(tmp)
  assert(Fs.symlink(root, tmp .. "/checkout-alias"))
  assert(invoke(root, Maps.with(env, { COSMIC_CI_LOCAL = tmp .. "/checkout-alias/state" }), { "build" }) == 2)
  assert(assert(Fs.status(root .. "/state")).exists == false and assert(Fs.status(assert(env["TRACE"]))).exists == false)
end

local function test_phase_log_symlink_target_is_unchanged(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "build" }) == 0)
  local outside = tmp .. "/outside-log"
  assert(Fs.write(outside, "retain bytes"))
  assert(Fs.symlink(outside, assert(env["COSMIC_CI_LOCAL"]) .. "/logs/fixtures.log"))
  assert(invoke(root, env, { "fixtures" }) == 2)
  assert(assert(Fs.read(outside)) == "retain bytes" and assert(Fs.read(assert(env["TRACE"]))) == "build\n")
end

local function test_failure_diagnostics_stop_after_twenty_matching_lines(tmp: string)
  local root, env = checkout(tmp)
  local lines: mut {string} = {}
  for line = 1, 30 do
    lines[line] = "error: line " .. tostring(line) .. "\n"
  end
  tool.phase = { says = table.concat(lines), code = 31 }
  local code, diagnostic = invoke(root, env, { "build" })
  tool.phase = nil
  assert(code == 31 and diagnostic:find("error: line 20\n", 1, true) ~= nil and
      not diagnostic:find("error: line 21\n", 1, true))
  assert(assert(Fs.read(assert(env["COSMIC_CI_LOCAL"]) .. "/logs/build.log")):find("error: line 30\n", 1, true),
    "bounded diagnostics truncated the retained log")
end

--- Execute the copied runtime as the current user solely to check its
--- real startup/descriptor identity. The intercepted credential preflight
--- still returns refusal; native CI proves the unmodified dropped launch.
local function test_root_probe_grants_a_copy_without_mutating_cached_relaunch(tmp: string)
  local root, env = checkout(tmp)
  local launched = assert(Proc.relaunch())
  local slot = assert(math.tointeger(tonumber(launched.env["COSMIC_PORTABLE_CORE_FD"])))
  local borrowed = assert(launched.fds[slot])
  local original = assert(Fs.stat(assert(launched.argv[1])))
  local digest = Hash.hex_sha256((assert(Fs.read(assert(launched.argv[1])))))
  local argv_before = table.concat(launched.argv, "\0")
  local owner = sys.getuid()
  local at = assert(sys.lseek(borrowed, 0, sys.SEEK_CUR))
  assert(sys.lseek(borrowed, 13, sys.SEEK_SET))
  local seams = Local.calls()
  local user, run = seams.proc_user, seams.child_run
  local scratch: Text = { value = "" }
  local handed: Count = { value = -1 }
  local entered: Count = { value = 0 }
  seams.proc_user = function(_name: string): Proc.User?, string
    return { uid = 65532, gid = 65532 }, ""
  end
  seams.child_run = function(words: {string}, options?: Child.Options): Child.Result?, string
    if not options or not options.credentials then return run(words, options) end
    entered.value = entered.value + 1
    scratch.value = Fs.dirname(assert(words[1]))
    assert(words[1] ~= launched.argv[1] and (assert(Fs.stat(scratch.value)).mode & 0x1ff) == 0x1c9)
    local file = assert(Fs.stat(assert(words[1])))
    assert(file.uid == owner and (file.mode & 0x1ff) == 0x16d and file.size == original.size)
    assert(Hash.hex_sha256((assert(Fs.read(assert(words[1]))))) == digest)
    local option_fds, option_env = assert(options.fds), assert(options.env)
    local given = option_fds[slot]
    if given is integer then
      handed.value = given
    else
      error("the runtime grant is not a descriptor")
    end
    assert(handed.value ~= borrowed and assert(sys.fstat(handed.value)).ino == file.ino)
    for number, fd in pairs(launched.fds) do
      local expected = fd
      if number == slot then expected = handed.value end
      assert(option_fds[number] == expected, "another runtime grant changed")
    end
    for name, value in pairs(launched.env) do
      assert(option_env[name] == value)
    end
    local probe: mut {string} = {}
    for position, word in ipairs(words) do
      if position < #words then probe[#probe + 1] = word end
    end
    probe[#probe + 1] = "assert(assert(require('cosmic.proc').executable())==" ..
      string.format("%q", tostring((assert(Proc.executable())))) .. ")\nprint('copied runtime identity')"
    local result = assert(run(probe, { env = options.env, fds = options.fds, cwd = "/",
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(10) }))
    assert(result.ok and result.stdout == "copied runtime identity\n", result.stderr)
    return nil, "injected credential refusal after copied-runtime check"
  end
  local tried = trying(root, env, { "build" }, 0)
  seams.proc_user, seams.child_run = user, run
  local after_offset = assert(sys.lseek(borrowed, 0, sys.SEEK_CUR))
  assert(sys.lseek(borrowed, at, sys.SEEK_SET))
  assert(tried.ok, tried.raised)
  assert(tried.code == 2 and tried.diagnostic:find("injected credential refusal", 1, true) ~= nil and entered.value == 1)
  assert(after_offset == 13 and table.concat(launched.argv, "\0") == argv_before and launched.fds[slot] == borrowed)
  local after = assert(Fs.stat(assert(launched.argv[1])))
  assert(after.ino == original.ino and after.mode == original.mode and
      Hash.hex_sha256((assert(Fs.read(assert(launched.argv[1]))))) == digest)
  assert(scratch.value ~= "" and assert(Fs.status(scratch.value)).exists == false and sys.fstat(handed.value) == nil,
    "refusal leaked the runtime scratch or descriptor")
  assert(assert(Fs.status(assert(env["COSMIC_CI_LOCAL"]))).exists == false and assert(Fs.status(assert(env["TRACE"]))).exists == false)
end

local function test_runtime_copy_failure_cleans_up_before_any_credential_child(tmp: string)
  local root, env = checkout(tmp)
  local seams = Local.calls()
  local user, pread, mkdtemp = seams.proc_user, seams.sys_pread, seams.sys_mkdtemp
  local scratch: Text = { value = "" }
  seams.proc_user = function(_name: string): Proc.User?, string
    return { uid = 65532, gid = 65532 }, ""
  end
  seams.sys_mkdtemp = function(template: string): (string) | (nil, string, integer)
    local path, why, errno = mkdtemp(template)
    if path == nil then return nil, why, errno end
    if template:find("cosmic-local-runtime", 1, true) then scratch.value = path end
    return path
  end
  seams.sys_pread = function(_fd: integer, _count: integer, _offset: integer): (string) | (nil, string, integer)
    return nil, "injected runtime read failure", 5
  end
  local tried = trying(root, env, { "build" }, 0)
  seams.proc_user, seams.sys_pread, seams.sys_mkdtemp = user, pread, mkdtemp
  assert(tried.ok, tried.raised)
  assert(tried.code == 2 and tried.diagnostic:find("injected runtime read failure", 1, true) ~= nil)
  assert(scratch.value ~= "" and assert(Fs.status(scratch.value)).exists == false and assert(Fs.status(assert(env["COSMIC_CI_LOCAL"]))).exists == false)
end

local function test_ordinary_runner_creates_no_runtime_handoff(tmp: string)
  local root, env = checkout(tmp)
  local seams = Local.calls()
  local mkdtemp = seams.sys_mkdtemp
  local copies: Count = { value = 0 }
  seams.sys_mkdtemp = function(template: string): (string) | (nil, string, integer)
    if template:find("cosmic-local-runtime", 1, true) then copies.value = copies.value + 1 end
    return mkdtemp(template)
  end
  local tried = trying(root, env, { "build", "fixtures" })
  seams.sys_mkdtemp = mkdtemp
  assert(tried.ok, tried.raised)
  assert(tried.code == 0 and copies.value == 0)
end

local function test_cancelled_credential_probe_removes_its_runtime_grant(tmp: string)
  local root, env = checkout(tmp)
  local outer = assert(Signal.guard())
  local ran, raised = pcall(function()
    local seams = Local.calls()
    local user, run = seams.proc_user, seams.child_run
    local scratch: Text = { value = "" }
    seams.proc_user = function(_name: string): Proc.User?, string
      return { uid = 65532, gid = 65532 }, ""
    end
    seams.child_run = function(words: {string}, options?: Child.Options): Child.Result?, string
      if not options or not options.credentials then return run(words, options) end
      scratch.value = Fs.dirname(assert(words[1]))
      assert(sys.kill(sys.getpid(), sys.SIGTERM))
      return nil, "cancelled credential probe"
    end
    local tried = trying(root, env, { "build" }, 0)
    seams.proc_user, seams.child_run = user, run
    local signal = assert(outer:release())
    assert(tried.ok, tried.raised)
    assert(tried.code == 2 and signal == sys.SIGTERM and scratch.value ~= "" and assert(Fs.status(scratch.value)).exists == false)
    assert(assert(Fs.status(assert(env["COSMIC_CI_LOCAL"]))).exists == false)
  end)
  local _, _ = outer:close()
  if not ran then error(raised, 0) end
end

--- The open descriptors of this process, each with what it names.
local function descriptors(): string
  local out: mut {string} = {}
  -- /dev/fd where there is no /proc (macOS, the BSDs).
  local directory = "/proc/self/fd"
  if assert(Fs.status(directory)).is_dir ~= true then directory = "/dev/fd" end
  for _, number in ipairs((assert(Fs.list(directory)))) do
    local target, _ = Fs.readlink(directory .. "/" .. number)
    out[#out + 1] = number .. "=" .. (target or "?")
  end
  table.sort(out)
  return table.concat(out, "\n")
end

--- A run that ends well must let go of the phase logs it holds: [`Local.run`] releases what it holds on every path,
--- not only after an error.
local function test_a_successful_run_closes_the_descriptors_it_held(tmp: string)
  local root, env = checkout(tmp)
  assert(invoke(root, env, { "build" }) == 0)
  local before = descriptors()
  assert(invoke(root, env, { "build", "fixtures" }) == 0)
  assert(descriptors() == before, "a successful run left a descriptor open")
end

--- The run holds a signal guard for its whole length and closes it, on success and on a failed phase.
local function test_a_run_closes_its_signal_guard(tmp: string)
  local root, env = checkout(tmp)
  local seams = Local.calls()
  local real = seams.signal_guard
  local guards: mut {Signal.Guard} = {}
  seams.signal_guard = function(): Signal.Guard?, string
    local guard, trouble = real()
    if guard ~= nil then guards[#guards + 1] = guard end
    return guard, trouble
  end
  local ok = trying(root, env, { "build" })
  local failed = trying(root, env, { "fail" })
  seams.signal_guard = real
  assert(ok.ok and ok.code == 0, ok.raised)
  assert(failed.ok and failed.code == 23, failed.raised)
  assert(#guards == 2, "two runs opened " .. tostring(#guards) .. " guards")
  for _, guard in ipairs(guards) do
    assert(guard.state.closed, "a run left its guard open")
  end
end

local record CredentialedTally
  mut runs: integer
end

--- A credentialed run that ends well removes the copy of the runtime it made and closes its descriptor: the copy
--- is the whole core, left in /tmp (the test's TMPDIR here, [`invoke`]), and its descriptor stays open in a process that may go on to run more.
local function test_a_successful_credentialed_run_removes_its_runtime_copy(tmp: string)
  -- The run gives its state to the driver's user for real: only root can, and a sandbox maps no other user.
  assert(Fs.write(tmp .. "/owned", ""))
  local given, _, _ = sys.chown(tmp .. "/owned", 65532, 65532)
  if not given then
    Test.skip("this host cannot give a file to another user: not root, or a sandbox maps none")
  end
  local root, env = checkout(tmp)
  local seams = Local.calls()
  local user, run, mkdtemp = seams.proc_user, seams.child_run, seams.sys_mkdtemp
  local scratch: Text = { value = "" }
  local credentialed: CredentialedTally = { runs = 0 }
  seams.proc_user = function(_name: string): Proc.User?, string
    return { uid = 65532, gid = 65532 }, ""
  end
  seams.sys_mkdtemp = function(template: string): (string) | (nil, string, integer)
    local path, why, errno = mkdtemp(template)
    if path == nil then return nil, why, errno end
    if template:find("cosmic-local-runtime", 1, true) then scratch.value = path end
    return path
  end
  seams.child_run = function(words: {string}, options?: Child.Options): Child.Result?, string
    if options == nil or options.credentials == nil then return run(words, options) end
    credentialed.runs = credentialed.runs + 1
    local code = assert(words[#words])
    -- The preflight and the phase itself are stood in for; the probe that makes the phase directories runs as is.
    if code:find("getuid", 1, true) ~= nil or code == "success" then
      return answered(0, "", ""), ""
    end
    return run(words, { cwd = options.cwd, env = options.env, fds = options.fds, input = options.input,
      stdin = options.stdin, stdout = options.stdout, stderr = options.stderr, timeout_ns = options.timeout_ns,
      process_group = options.process_group, capture_limit = options.capture_limit })
  end
  -- Proc.relaunch opens the running core once and caches it.
  local _ = assert(Proc.relaunch())
  local before = descriptors()
  local tried = trying(root, env, { "build" }, 0)
  seams.proc_user, seams.child_run, seams.sys_mkdtemp = user, run, mkdtemp
  assert(tried.ok, tried.raised)
  assert(tried.code == 0 and credentialed.runs > 0, "the run did not end well: " .. tried.diagnostic)
  assert(scratch.value ~= "" and assert(Fs.status(scratch.value)).exists == false, "the runtime copy was left in /tmp")
  local after = descriptors()
  assert(after == before, "the runtime descriptor stayed open:\n" .. before .. "\n--\n" .. after)
end
