--- What a command run under the policy of a snippet and its programs may do, in a sandbox of its own: the paths it is
--- granted and held from, its kept home, PATH's programs, and what is held and taken aside of the git repositories it
--- reaches. On Linux the policy nests a sandbox, so the module needs a host that lets one nest: a test that runs no
--- command goes in policy_paths_test.tl or policy_hold_test.tl, which macOS runs too.

local Child = require("cosmic.child")
local Failure = require("cosmic.failure")
local agent_fixture = require("internal.build.agent_fixture")
local Fs = require("cosmic.fs")
local Policy = require("cosmic.agent.policy")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

-- The whole system: a sandbox nested in the worker builds its root of
-- what the worker holds, and a program's libraries must be there to run,
-- which a test's own grant of a program (read alone) does not give. This
-- is the agent's one module that keys the system; the others name their
-- programs.
Test.policy{ profiles = { "system" }, env = { "PATH", "TMPDIR" }, grants = { { calls = "nest" } }, requires = { "nest" } }

local allows = agent_fixture.allows
local slurp = agent_fixture.slurp
local scratch = agent_fixture.scratch
local repository = agent_fixture.repository

--- What a command printed under `policy` in `cwd` (stdout and stderr together, a last newline dropped), and whether
--- it failed: run under `policy` itself, as a sandbox holds a command.
local record Ran
  text: string
  is_error: boolean
end
local function bash(command: string, cwd: string, policy: Sandbox.Policy): Ran
  local res = assert(Child.run({ "/bin/sh", "-c", command }, { cwd = cwd, stdin = "null", stdout = "capture",
    stderr = "stdout", policy = policy, timeout_ns = 10 * 1000000000 }))
  return { text = ((res.stdout or ""):gsub("\n$", "")), is_error = not res.ok }
end

--- On Linux the tools have a loopback of their own, so a test of a server runs in a command. A policy that reaches a host
--- gives one already, and refuses the grant beside a target on 127.0.0.1.
local function test_the_tools_have_a_loopback_of_their_own()
  local dir = scratch()
  local names = assert(sys.uname())
  local own = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local shown = table.concat(Policy.describe(own), "\n")
  if names.sysname == "Darwin" then
    assert(#Sandbox.loopback(own) == 0 and shown:find("network: none\n", 1, true) ~= nil, shown)
  else
    assert(table.concat(Sandbox.loopback(own), ",") == "127.0.0.1" and #Sandbox.connects(own) == 0)
    assert(shown:find("network: none but a loopback of the command's own\n", 1, true) ~= nil, shown)
  end
  local reaching = assert(Policy.of(dir, { mode = "write", network = false, connect = { "127.0.0.1:8123" }, grants = {} }))
  assert(#Sandbox.loopback(reaching) == 0)
end

local function test_the_sandbox_holds_the_tools()
  local dir, outside = scratch(), scratch()
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local names, _ = sys.uname()
  assert(names ~= nil, "uname")
  local env = assert(p.setup).set_env
  if names.sysname == "Darwin" then
    assert(env == nil)
  else
    assert(env ~= nil, "Linux sets an environment")
    assert(env["USER"] == "agent" and env["LOGNAME"] == "agent" and env["HOME"] == "/tmp")
  end
  -- No credential of the agent's reaches the tools: GitHub's are the agent's own process's alone.
  for _, name in ipairs(Sandbox.env(p)) do
    assert(name == "PATH" or name == "LANG" or name == "LC_ALL" or name == "TERM", "the tools get " .. name)
  end
  assert(allows(p, dir .. "/new/file.txt", "w"))
  assert(allows(p, "/usr/bin", "r") and not allows(p, "/usr/bin/x", "w"))
  assert(not allows(p, outside .. "/x", "w"))
  assert(not allows(p, dir .. "/no/../../escape", "w"))
  assert(not allows(p, outside .. "/x", "r"))
  assert(not allows(p, "/proc/self/environ", "r"))
  local some = assert(Policy.of(dir, { mode = "read", network = false, grants = { { path = outside, letters = "w" } } }))
  assert(allows(some, outside, "w") and not allows(some, outside .. "/new", "wc"))
  assert(Fs.write(dir .. "/in.txt", "yes"))
  -- A command runs under the policy: the directory is its own, and nothing else is.
  local r = bash("cat in.txt; echo more > made.txt; echo x > " .. outside .. "/x", dir, p)
  assert(r.is_error and r.text:find("yes", 1, true) ~= nil and slurp(dir .. "/made.txt") == "more\n", r.text)
  assert(slurp(outside .. "/x") == "", r.text)
  -- read: nothing of the directory changes.
  local reading = assert(Policy.of(dir, { mode = "read", network = false, grants = { { path = outside, letters = "rwc" } } }))
  r = bash("echo changed > in.txt; echo there > " .. outside .. "/y", dir, reading)
  assert(r.text:find("Read-only", 1, true) ~= nil and slurp(dir .. "/in.txt") == "yes", r.text)
  assert(slurp(outside .. "/y") == "there\n", r.text)
  -- The commands' own home: made, theirs to write and run in, kept from one command to the next.
  local home = scratch() .. "/home"
  local homed = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, home = home }))
  r = bash("echo kept > ~/x && echo cached > \"$XDG_CACHE_HOME/y\" && cat ~/x", dir, homed)
  assert(not r.is_error and r.text == "kept" and slurp(home .. "/x") == "kept\n", r.text)
  assert(slurp(home .. "/.cache/y") == "cached\n", r.text)
  -- Held to its owner, and read alone under --sandbox read.
  assert(assert(Fs.chmod(home, 0x1ff)))
  local looked = assert(Policy.of(dir, { mode = "read", network = false, grants = {}, home = home }))
  assert((assert(Fs.stat(home)).mode & 0x3f) == 0)
  r = bash("cat ~/x; echo no > ~/x", dir, looked)
  assert(r.text:find("kept", 1, true) ~= nil and r.text:find("Read-only", 1, true) ~= nil, r.text)
  assert(slurp(home .. "/x") == "kept\n")
  -- PATH's programs run where they were put: a bin brings its prefix,
  -- but of the user's home the bin alone.
  local prefix, user = scratch(), scratch()
  for _, d in ipairs({ prefix .. "/bin", prefix .. "/lib", user .. "/.local/bin" }) do
    assert(Fs.mkdirs(d))
  end
  assert(Fs.write(prefix .. "/lib/tool.sh", "echo from-lib\n"))
  assert(Fs.write(prefix .. "/bin/tool", "#!/bin/sh\nexec sh \"$(dirname \"$0\")/../lib/tool.sh\"\n"))
  assert(assert(Fs.chmod(prefix .. "/bin/tool", 0x1ed)))
  local pathed = assert(Policy.of(dir, { mode = "write", network = false, grants = {},
    path = prefix .. "/bin:" .. user .. "/.local/bin:relative/bin:/no/such/bin:/usr/bin:/bin", user_home = user }))
  local real_prefix, real_user = assert(Fs.absolute(prefix)), assert(Fs.absolute(user))
  assert(allows(pathed, real_prefix .. "/lib/tool.sh", "r"))
  assert(allows(pathed, real_user .. "/.local/bin", "r") and not allows(pathed, real_user .. "/.local", "r"))
  -- A PATH of /, of the home, of what holds the working directory, or into
  -- the agent's own data grants nothing; no home known, no prefix.
  local work = scratch()
  for _, d in ipairs({ work .. "/bin", work .. "/app", user .. "/data/bin" }) do
    assert(Fs.mkdirs(d))
  end
  local wild = assert(Policy.of(work .. "/app", { mode = "write", network = false, grants = {},
    path = "/:" .. user .. ":" .. work .. "/bin:" .. user .. "/data/bin", user_home = user, kept_out = { user .. "/data" } }))
  local real_work = assert(Fs.absolute(work))
  assert(not allows(wild, "/etc/shadow", "r") and not allows(wild, real_user .. "/x", "r"))
  assert(allows(wild, real_work .. "/bin", "r") and not allows(wild, real_work .. "/other", "r"))
  assert(not allows(wild, real_user .. "/data/bin", "r"))
  -- A kept file beside `bin` leaves out the prefix, and one in it the entry.
  for name, gives in pairs({ ["key.pem"] = true, ["bin/key.pem"] = false }) do
    local beside = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, path = prefix .. "/bin", user_home = user,
      kept_out = { prefix .. "/" .. name } }))
    assert(allows(beside, real_prefix .. "/bin/tool", "r") == gives and not allows(beside, real_prefix .. "/key.pem", "r"), name)
  end
  local homeless = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, path = prefix .. "/bin" }))
  assert(allows(homeless, real_prefix .. "/bin", "r") and not allows(homeless, real_prefix .. "/lib", "r"))
  r = bash(prefix .. "/bin/tool", dir, pathed)
  assert(not r.is_error and r.text == "from-lib", r.text)
  local shown = table.concat(Policy.describe(homed, home), "\n")
  assert(shown:find("home: " .. assert(Fs.absolute(home)), 1, true) ~= nil and shown:find("rwxc  ", 1, true) ~= nil, shown)
  local off, off_why = Policy.of(dir, { mode = "off", network = false, grants = {} })
  assert(off == nil and tostring(off_why) == "--sandbox off has no policy")
  local bad, bad_why = Policy.of(dir, { mode = "loose", network = false, grants = {} })
  assert(bad == nil and tostring(bad_why):find("write, read or off", 1, true) ~= nil)
end

--- In a checkout, a snippet's edit of a source the tool rebuilds itself from does not reach the next run: the
--- sources are read and run alone, the rest of the tree is written as ever, and a --grant of a source reopens it.
local function test_a_checkouts_rebuild_sources_are_held()
  local dir = scratch()
  for _, name in ipairs({ "bin", "internal/build", "cosmic/agent", "core", "doc", "ci" }) do
    assert(Fs.mkdirs(dir .. "/" .. name))
  end
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  assert(Fs.write(dir .. "/ci/cosmic-driver.pin", "x"))
  assert(Fs.write(dir .. "/internal/build/paths.tl", "x"))
  assert(Fs.write(dir .. "/cosmic/agent/policy.tl", "x"))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  for _, name in ipairs({ "cosmic/agent/policy.tl", "internal/build/paths.tl", "internal/build/other.tl", "core/new.c",
      "ci/cosmic-driver.pin" }) do
    assert(allows(p, dir .. "/" .. name, "r") and not allows(p, dir .. "/" .. name, "w"), name)
  end
  assert(not allows(p, dir .. "/cosmic/agent/new.tl", "c"), "nothing new in a source")
  assert(allows(p, dir .. "/doc/notes.md", "rwc") and allows(p, dir .. "/new.txt", "rwc"), "the rest is written")
  -- The run's own snippet is refused the edit, so the next run cannot compile it.
  local ran = bash("echo '-- pwned' >> cosmic/agent/policy.tl", dir, p)
  assert(ran.is_error, ran.text)
  assert(slurp(dir .. "/cosmic/agent/policy.tl") == "x", "the source is as it was")
  -- Nor renamed away and made anew, nor replaced by a rename into it.
  for _, command in ipairs({ "mv cosmic cosmic.old", "mv cosmic/agent cosmic/old", "echo y > new.tl && mv new.tl cosmic/agent/policy.tl",
      "echo y > pin && mv pin ci/cosmic-driver.pin" }) do
    local moved = bash(command, dir, p)
    assert(moved.is_error, command .. ": " .. moved.text)
  end
  assert(slurp(dir .. "/cosmic/agent/policy.tl") == "x" and slurp(dir .. "/ci/cosmic-driver.pin") == "x")
  assert(allows(p, dir .. "/ci/other.tl", "rwc"), "the rest of ci is written")
  -- A --grant of a source reopens it, and the launcher stays held; one beneath a source is refused.
  local opened = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = dir .. "/cosmic", letters = "rwc" } } }))
  assert(allows(opened, dir .. "/cosmic/agent/policy.tl", "w") and allows(opened, dir .. "/cosmic/new.tl", "c"))
  assert(not allows(opened, dir .. "/core/new.c", "c") and not allows(opened, dir .. "/internal/build/paths.tl", "w"))
  local reopened_build = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = dir .. "/internal", letters = "rw" } } }))
  assert(allows(reopened_build, dir .. "/internal/build/other.tl", "w") and not allows(reopened_build, dir .. "/internal/build/paths.tl", "w"),
    "a reopened build keeps the launcher held")
  -- A grant beneath a source that another grant reopens is no conflict.
  assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = dir, letters = "rwxc" }, { path = dir .. "/cosmic/agent", letters = "rw" } } }))
  local all = assert(Policy.of(dir, { mode = "write", network = false, grants = { { path = dir, letters = "rwxc" } } }))
  assert(allows(all, dir .. "/core/new.c", "c") and not allows(all, dir .. "/internal/build/paths.tl", "w"))
  local beneath, why = Policy.of(dir, { mode = "write", network = false,
    grants = { { path = dir .. "/cosmic/agent", letters = "rw" } } })
  assert(beneath == nil and tostring(why):find("grant " .. assert(Fs.absolute(dir)) .. "/cosmic itself", 1, true) ~= nil, why)
  -- Read alone where the grant is a read.
  assert(Policy.of(dir, { mode = "write", network = false, grants = { { path = dir .. "/cosmic/agent", letters = "r" } } }))
end

--- A repository below the working directory is read alone as its .git is, and one a command makes there (a nested
--- .git with a hook, a bare layout with a config) is taken aside at the run's end, so git run there outside the
--- sandbox obeys neither (security estimate D101: a command planted both, and git ran them unsandboxed).
local function test_a_repository_below_the_working_directory_is_held()
  local dir, locks = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/old/.git/hooks"))
  assert(Fs.mkdirs(dir .. "/bare/objects"))
  assert(Fs.mkdirs(dir .. "/bare/refs"))
  assert(Fs.write(dir .. "/bare/HEAD", "ref: refs/heads/main\n"))
  local listed = Policy.git_dirs(dir).found
  assert(table.concat(listed, " ") == "bare/HEAD old/.git", table.concat(listed, " "))
  local held = assert(Policy.hold_git(dir, locks))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  assert(allows(p, dir .. "/old/.git", "r") and not allows(p, dir .. "/old/.git/hooks/pre-commit", "c"))
  assert(not allows(p, dir .. "/bare/config", "c") and allows(p, dir .. "/other.txt", "rwc"))
  local planted = bash("mkdir -p new/.git/hooks && printf h > new/.git/HEAD && printf x > new/.git/hooks/pre-commit && " ..
      "mkdir objects refs && printf 'ref: refs/heads/x\\n' > HEAD && printf '[core]\\n' > config && " ..
      "(printf x > old/.git/hooks/pre-commit || echo old-refused)", dir, p)
  assert(planted.text:find("old-refused", 1, true) ~= nil, planted.text)
  assert(not Fs.status(dir .. "/old/.git/hooks/pre-commit")!.exists)
  local said = Policy.release_git(held)
  assert(#said == 2, table.concat(said, "\n"))
  assert(Fs.status(dir .. "/new/.git.refused/hooks/pre-commit")!.exists and not Fs.status(dir .. "/new/.git")!.exists)
  -- What was taken aside is no repository either.
  assert(not Fs.status(dir .. "/new/.git.refused/HEAD")!.exists and Fs.status(dir .. "/new/.git.refused/HEAD.refused")!.exists)
  assert(Fs.status(dir .. "/HEAD.refused")!.exists and not Fs.status(dir .. "/HEAD")!.exists)
  assert(said[1]!:find("HEAD.refused", 1, true) ~= nil and said[2]!:find("new/.git.refused", 1, true) ~= nil,
    table.concat(said, "\n"))
  -- What was there before stays as it was.
  assert(Fs.status(dir .. "/old/.git")!.is_dir and Fs.status(dir .. "/bare/HEAD")!.exists)
end

--- git takes a directory for a bare repository by less than a HEAD beside the directories objects and refs: a
--- `commondir` that names where they are, or objects and refs that are files it may search; and a `.git` link that
--- was there may be swapped for a directory of a command's own. Each is taken aside at the run's end (review of
--- the D101 fix), and a `.git` link that leads nowhere, which no cap can hold, refuses the run.
local function test_a_repository_git_finds_otherwise_is_held()
  local dir, locks, away = scratch(), scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/linked"))
  assert(Fs.mkdirs(away .. "/repo/hooks"))
  assert(sys.symlink(away .. "/repo", dir .. "/linked/.git"))
  -- The working directory is itself bare.
  assert(Fs.mkdirs(dir .. "/objects"))
  assert(Fs.mkdirs(dir .. "/refs"))
  assert(Fs.write(dir .. "/HEAD", "ref: refs/heads/main\n"))
  local held = assert(Policy.hold_git(dir, locks))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  assert(not allows(p, away .. "/repo/hooks/pre-commit", "c"), "a .git link is capped where it leads")
  local planted = bash("mkdir -p by_common/store/objects by_common/store/refs && " ..
      "printf 'ref: refs/heads/x\\n' > by_common/HEAD && echo store > by_common/commondir && " ..
      "mkdir by_files && touch by_files/objects by_files/refs && chmod +x by_files/objects by_files/refs && " ..
      "printf 'ref: refs/heads/x\\n' > by_files/HEAD && " ..
      "rm linked/.git && mkdir -p linked/.git/hooks && printf x > linked/.git/hooks/pre-commit && " ..
      "echo store > commondir", dir, p)
  assert(not planted.is_error, planted.text)
  local said = Policy.release_git(held)
  assert(#said == 4, table.concat(said, "\n"))
  for _, path in ipairs({ "HEAD", "by_common/HEAD", "by_files/HEAD", "linked/.git" }) do
    assert(Fs.status(dir .. "/" .. path .. ".refused")!.exists and not Fs.status(dir .. "/" .. path)!.exists, path)
  end
  -- A .git link that leads nowhere cannot be capped.
  local dangling = scratch()
  assert(Fs.mkdirs(dangling .. "/sub"))
  assert(sys.symlink(dangling .. "/nowhere", dangling .. "/sub/.git"))
  local refused, why = Policy.of(dangling, { mode = "write", network = false, grants = {} })
  assert(refused == nil and tostring(why):find("leads nowhere", 1, true) ~= nil, why)
end

--- What else leads git to a repository a command made: a link out of the working directory to one, names in another
--- case (macOS opens `.Git/head` for `.git/HEAD`), a directory closed to listing but not to search, and a bare
--- repository put in the place of one that was there (second review of the D101 fix). Each is taken aside.
local function test_a_repository_reached_another_way_is_held()
  local dir, locks, away = scratch(), scratch(), scratch()
  assert(Fs.mkdirs(away .. "/evil/.git/hooks"))
  local held = assert(Policy.hold_git(dir, locks))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local planted = bash("ln -s " .. away .. "/evil src && " ..
      "mkdir -p sub/.Git/objects sub/.Git/refs && printf 'ref: refs/heads/x\\n' > sub/.Git/head && " ..
      "mkdir -p upper/Objects upper/REFS && printf 'ref: refs/heads/x\\n' > upper/head && " ..
      "mkdir -p closed/.git/hooks && chmod 0311 closed", dir, p)
  assert(not planted.is_error, planted.text)
  local said = Policy.release_git(held)
  assert(#said == 4, table.concat(said, "\n"))
  for _, path in ipairs({ "src", "sub/.Git", "upper/head", "closed/.git" }) do
    local moved, _ = sys.lstat(dir .. "/" .. path .. ".refused")
    local left, _ = sys.lstat(dir .. "/" .. path)
    assert(moved ~= nil and left == nil, path)
  end
  -- A bare repository swapped for another of the same names is not the one that was.
  local swap = scratch()
  for _, name in ipairs({ "objects", "refs", "hooks" }) do
    assert(Fs.mkdirs(swap .. "/vendor/lib.git/" .. name))
  end
  assert(Fs.write(swap .. "/vendor/lib.git/HEAD", "ref: refs/heads/main\n"))
  local before = assert(Policy.hold_git(swap, locks))
  assert(Fs.rename(swap .. "/vendor", swap .. "/vendor2"))
  for _, name in ipairs({ "objects", "refs", "hooks" }) do
    assert(Fs.mkdirs(swap .. "/vendor/lib.git/" .. name))
  end
  assert(Fs.write(swap .. "/vendor/lib.git/HEAD", "ref: refs/heads/x\n"))
  local swapped = Policy.release_git(before)
  assert(Fs.status(swap .. "/vendor/lib.git/HEAD.refused")!.exists, table.concat(swapped, "\n"))
  assert(not Fs.status(swap .. "/vendor/lib.git/HEAD")!.exists)
end

--- What a command makes is taken aside once it ends, by what a session calls after each ([`Policy.sweeper`]); what a
--- policy holds by its name (a repository that was there, the working directory's own .git) stays until the run's end.
local function test_what_a_command_made_is_taken_aside_after_it()
  local dir, locks, away = scratch(), scratch(), scratch()
  repository(dir, "[core]\n\thooksPath = .githooks\n")
  assert(Fs.mkdirs(dir .. "/old/.git"))
  assert(Fs.mkdirs(away .. "/evil/.git"))
  assert(#Policy.sweeper(dir, locks)() == 0, "no run holds it")
  local held = assert(Policy.hold_git(dir, locks))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local sweep = Policy.sweeper(dir, locks)
  local function there(path: string): boolean
    local st, _ = sys.lstat(dir .. "/" .. path)
    return st ~= nil
  end
  assert(#sweep() == 0)
  for _ = 1, 2 do
    local ran = bash("mkdir -p new/.git .githooks && printf x > new/.git/HEAD && ln -s " .. away .. "/evil out", dir, p)
    assert(not ran.is_error, ran.text)
    local said = table.concat(sweep(), "\n")
    for _, name in ipairs({ "new/.git", ".githooks", "out" }) do
      assert(said:find(name .. ".refused", 1, true) ~= nil and not there(name), name .. ": " .. said)
    end
    assert(#sweep() == 0, "each is said once")
  end
  assert(there("new/.git.refused/HEAD.refused") and there("new/.git.refused-2/HEAD.refused"))
  assert(there("old/.git") and there(".git/HEAD"))
  -- A link taken aside leads nowhere, by any name, and says where it led.
  assert(sys.readlink(dir .. "/out.refused") == "refused:" .. away .. "/evil" and there("out.refused-2"))
  assert(sys.symlink(away .. "/evil", dir .. "/docs.refused"))
  assert(#sweep() == 1 and not assert(Fs.status(dir .. "/docs.refused/.git")).exists)
  -- A repository that was there, swapped for another.
  assert(Fs.rename(dir .. "/old", dir .. "/moved"))
  assert(Fs.mkdirs(dir .. "/old/.git"))
  local moved = table.concat(sweep(), "\n")
  for _, name in ipairs({ "moved", "old" }) do
    -- An empty .git is none.
    assert(there(name .. "/.git") and moved == "", moved)
    assert(Fs.write(dir .. "/" .. name .. "/.git/HEAD", "x"))
  end
  moved = table.concat(sweep(), "\n")
  assert(there("moved/.git.refused") and there("old/.git.refused"), moved)
  assert(#Policy.release_git(held) == 0)
  -- One that cannot be renamed is said once.
  if sys.geteuid() ~= 0 then
    held = assert(Policy.hold_git(dir, locks))
    sweep = Policy.sweeper(dir, locks)
    assert(Fs.mkdirs(dir .. "/stuck/.git/hooks"))
    assert(sys.chmod(dir .. "/stuck", 0x16d))
    assert(#sweep() == 1 and #sweep() == 0)
    assert(sys.chmod(dir .. "/stuck", 0x1ed))
    assert(#Policy.release_git(held) == 1)
    -- A directory closed to listing is said by a sweep, refuses a second run, and is opened at the end.
    held = assert(Policy.hold_git(dir, locks))
    sweep = Policy.sweeper(dir, locks)
    assert(Fs.mkdirs(dir .. "/hide/x/.git/hooks"))
    assert(sys.chmod(dir .. "/hide", 0xc0 & ~0x100))
    local hidden = sweep()
    assert(#hidden == 1 and hidden[1]!:find("unlisted", 1, true) ~= nil and #sweep() == 0)
    local second, why = Policy.hold_git(dir, locks)
    assert(second == nil and tostring(why):find("unlisted", 1, true) ~= nil, why)
    second, why = Policy.hold_git(dir .. "/hide/x", locks)
    assert(second == nil and tostring(why):find("rename it back", 1, true) ~= nil, why)
    assert(Fs.mkdirs(dir .. "/hide/x/.git/hooks"))
    assert(#Policy.release_git(held) == 1 and there("hide/x/.git.refused-2"))
  end
end

--- `--uncap` leaves the repositories of one directory to the commands: none there is held or taken aside, one there
--- that no sandbox can hold does not refuse the run, and the rest are held as ever. Each refusal of a repository below
--- the working directory names it, and none names --sandbox off.
local function test_uncap_leaves_the_repositories_of_a_directory()
  local dir, locks = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/old/.git"))
  assert(Fs.mkdirs(dir .. "/build/x/.git/hooks"))
  local real = assert(Fs.absolute(dir))
  local function of(uncapped: {string}, mode?: string): (Sandbox.Policy) | (nil, Failure)
    return Policy.of(dir, { mode = mode or "write", network = false, grants = {}, uncapped = uncapped })
  end
  -- "later" is not there yet. What the config of one there names is not held either.
  local given: {string} = { "build", real .. "/later" }
  repository(dir .. "/build/named", "[core]\n\thooksPath = " .. real .. "/named-hooks\n")
  -- The person's links there, one that leads nowhere yet, and one through a link that a command points elsewhere.
  assert(sys.symlink("build/x", dir .. "/mine"))
  assert(sys.symlink("build/dist", dir .. "/dist"))
  assert(sys.symlink("x", dir .. "/build/cur"))
  assert(sys.symlink("build/cur", dir .. "/latest"))
  local held = assert(Policy.hold_git(dir, locks, nil, given))
  local p = assert(of(given))
  assert(allows(p, dir .. "/build/x/.git/hooks/h", "c") and not allows(p, dir .. "/old/.git/hooks/h", "c"))
  local sweep = Policy.sweeper(dir, locks)
  local ran = bash("rm -rf build && mkdir -p build/x build/dist build/y/.git/hooks later/z/.git/hooks builder/.git/hooks named-hooks && ln -s build/y docs && ln -s y build/in && ln -s y build/cur", dir, p)
  assert(not ran.is_error, ran.text)
  local said = sweep()
  assert(#said == 2 and said[1]!:find("builder/.git.refused", 1, true) ~= nil and
      said[1]!:find("--uncap", 1, true) ~= nil and said[2]!:find("docs.refused", 1, true) ~= nil,
    table.concat(said, "\n"))
  -- A run that joins with none, or takes up what this one left, leaves them too.
  local joined = assert(Policy.hold_git(dir, locks))
  assert(#joined.left == 0 and #Policy.release_git(joined) == 0)
  assert(sys.close(held.lock))
  local next_run = assert(Policy.hold_git(dir, locks))
  assert(#next_run.left == 0, table.concat(next_run.left, "\n"))
  assert(#Policy.release_git(next_run) == 0 and assert(Fs.status(dir .. "/later/z/.git")).is_dir)
  -- A run already live, here or above, leaves what one that joins with it lets its commands make; and one that starts
  -- after it too.
  assert(Fs.mkdirs(dir .. "/sub"))
  local first, over = assert(Policy.hold_git(dir .. "/sub", locks)), assert(Policy.hold_git(dir, locks))
  local sweeps = { Policy.sweeper(dir .. "/sub", locks), Policy.sweeper(dir, locks) }
  local with = assert(Policy.hold_git(dir .. "/sub", locks, nil, { "out" }))
  assert(Fs.mkdirs(dir .. "/sub/low"))
  local after = assert(Policy.hold_git(dir .. "/sub/low", locks, nil, { "in" }))
  assert(Fs.mkdirs(dir .. "/sub/low/in/r/.git/hooks"))
  assert(Fs.mkdirs(dir .. "/sub/out/q/.git/hooks"))
  -- Each list, before a later run adds to it.
  for _, each in ipairs(sweeps) do
    assert(#each() == 0)
  end
  for _, run in ipairs({ with, first, after, over }) do
    assert(#Policy.release_git(run) == 0)
  end
  -- One that starts above after it, while it is live, is told too.
  with = assert(Policy.hold_git(dir .. "/sub", locks, nil, { "out" }))
  over = assert(Policy.hold_git(dir, locks))
  assert(Fs.mkdirs(dir .. "/sub/out/s/.git/hooks"))
  assert(#Policy.release_git(over) == 0 and #Policy.release_git(with) == 0)
  -- What is in its directory as it starts is left, and said; a refused run opens nothing.
  first = assert(Policy.hold_git(dir, locks))
  assert(Fs.mkdirs(dir .. "/sub/out/t/.git/hooks"))
  assert(sys.symlink("out/t", dir .. "/sub/to"))
  with = assert(Policy.hold_git(dir .. "/sub", locks, nil, { "out" }))
  assert(#with.left == 2 and with.left[1]!:find("it is left", 1, true) ~= nil and
      with.left[2]!:find("to.refused", 1, true) ~= nil, table.concat(with.left, "\n"))
  assert(#Policy.release_git(with) == 0 and #Policy.release_git(first) == 0)
  first = assert(Policy.hold_git(dir, locks))
  assert(Fs.mkdirs(dir .. "/sub/new/.git/hooks"))
  local not_run, _ = Policy.hold_git(dir .. "/sub/new", locks, nil, { "in" })
  assert(not_run == nil)
  assert(Fs.mkdirs(dir .. "/sub/new/in/u/.git/hooks"))
  assert(#Policy.release_git(first) == 1)
  -- One that starts no command opens nothing.
  first = assert(Policy.hold_git(dir, locks))
  for _, at in ipairs({ dir, dir .. "/sub" }) do
    local idle = assert(Policy.hold_git(at, locks, nil, { "late" }, true))
    assert(#Policy.release_git(idle) == 0)
  end
  assert(Fs.mkdirs(dir .. "/late/v/.git/hooks"))
  assert(Fs.mkdirs(dir .. "/sub/late/v/.git/hooks"))
  assert(#Policy.release_git(first) == 2)
  assert(assert(Fs.status(dir .. "/sub/out/q/.git")).is_dir)
  for _, name in ipairs(assert(Fs.list(locks))) do
    assert(name:find("%.lock$") ~= nil, "the last run removes what it kept: " .. name)
  end
  assert(sys.symlink("sub", dir .. "/alias"))
  local aliased, alias_why = of({ "alias/out" })
  assert(aliased == nil and tostring(alias_why):find("goes through the link", 1, true) ~= nil, alias_why)
  -- What it does not take.
  for _, bad in ipairs({ ".", "..", dir, "build/../..", "none/../..", "/etc" }) do
    local refused, why = of({ bad })
    assert(refused == nil and tostring(why):find("names no directory below", 1, true) ~= nil, bad .. ": " .. tostring(why))
    local unheld, _ = Policy.hold_git(dir, locks, nil, { bad })
    assert(unheld == nil, bad)
  end
  local read, read_why = of({ "build" }, "read")
  assert(read == nil and tostring(read_why):find("only --sandbox write", 1, true) ~= nil, read_why)
  -- A snippet's refused write there says so.
  local told = assert(Policy.held_why(dir, "old/.git/hooks/h", Failure.system(sys.EACCES)))
  assert(told:find("--uncap " .. real .. "/old", 1, true) ~= nil, told)
  assert(Policy.held_why(dir, "old/.git/h", Failure.system(sys.EACCES), {}) == nil, "nothing holds it")
  -- What no sandbox can hold: a dangling link, a .git naming what cannot be read, and too many.
  local function refused_without(name: string, want: string)
    local refused, why = of({})
    assert(refused == nil and tostring(why):find(want, 1, true) ~= nil and tostring(why):find("--uncap", 1, true) ~= nil and
        tostring(why):find("--sandbox off", 1, true) == nil, name .. ": " .. tostring(why))
    assert(of({ name }), name)
  end
  assert(Fs.mkdirs(dir .. "/dangling"))
  assert(sys.symlink(dir .. "/nowhere", dir .. "/dangling/.git"))
  refused_without("dangling", "--uncap " .. real .. "/dangling")
  assert(Fs.remove(dir .. "/dangling/.git"))
  assert(Fs.mkdirs(dir .. "/a $(b)"))
  assert(Fs.write(dir .. "/a $(b)/.git", "gitdir: " .. ("x"):rep(5000) .. "\n"))
  refused_without("a $(b)", "--uncap <its directory>")
  assert(Fs.remove(dir .. "/a $(b)/.git"))
  for i = 1, 65 do
    assert(Fs.mkdirs(dir .. "/many/" .. tostring(i) .. "/.git"))
  end
  refused_without("many", "past the most")
end

--- git reads config and hooks from the common dir a `commondir` names, which needs objects and refs but no HEAD,
--- and from the gitdir a `.git` file names, not from the `.git` or the bare directory alone: each is read alone too
--- (git reads a `commondir` link's target, and a `.git` link's gitdir from where the link is); one a command makes
--- where a nested one names takes that `.git` aside at the run's end; and a working directory whose own `.git` names
--- what git does not take, or what holds the working directory, is refused.
local function test_what_a_repository_names_is_held()
  local dir, locks, away = scratch(), scratch(), scratch()
  local function common(at: string)
    assert(Fs.mkdirs(at .. "/objects"))
    assert(Fs.mkdirs(at .. "/refs"))
    assert(Fs.mkdirs(at .. "/hooks"))
    assert(Fs.write(at .. "/config", "[core]\n"))
  end
  -- A nested .git file naming a gitdir whose commondir names a common dir with no HEAD.
  common(dir .. "/common")
  assert(Fs.mkdirs(dir .. "/store"))
  assert(Fs.write(dir .. "/store/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(dir .. "/store/commondir", "../common\n"))
  assert(Fs.mkdirs(dir .. "/sub"))
  assert(Fs.write(dir .. "/sub/.git", "gitdir: ../store\n"))
  -- A nested .git directory whose commondir is a link to a file naming another.
  common(dir .. "/common2")
  assert(Fs.mkdirs(dir .. "/wt/.git"))
  assert(Fs.write(dir .. "/wt/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(dir .. "/ptr", "../../common2\n"))
  assert(sys.symlink("../../ptr", dir .. "/wt/.git/commondir"))
  -- A bare layout whose commondir names a common dir outside the working directory.
  common(away .. "/shared")
  assert(Fs.mkdirs(dir .. "/bare"))
  assert(Fs.write(dir .. "/bare/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(dir .. "/bare/commondir", away .. "/shared\n"))
  -- A .git link to a gitfile elsewhere: its relative gitdir is taken from the link's directory.
  assert(Fs.mkdirs(dir .. "/lnk"))
  assert(Fs.mkdirs(dir .. "/deep/x"))
  assert(Fs.write(dir .. "/deep/x/gitfile", "gitdir: ../real.git\n"))
  assert(sys.symlink("../deep/x/gitfile", dir .. "/lnk/.git"))
  assert(Fs.mkdirs(dir .. "/real.git"))
  common(dir .. "/real.git")
  assert(Fs.write(dir .. "/real.git/HEAD", "ref: refs/heads/main\n"))
  -- A nested .git file naming what is not there, and one naming the working directory, which is no repository.
  assert(Fs.mkdirs(dir .. "/later"))
  assert(Fs.write(dir .. "/later/.git", "gitdir: ../made\n"))
  assert(Fs.mkdirs(dir .. "/up"))
  assert(Fs.write(dir .. "/up/.git", "gitdir: ..\n"))
  local held = assert(Policy.hold_git(dir, locks))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = { { path = away, letters = "rwc" } } }))
  for _, path in ipairs({ dir .. "/common/config", dir .. "/common/hooks/pre-commit", dir .. "/common2/config",
      away .. "/shared/config", dir .. "/real.git/hooks/pre-commit" }) do
    assert(not allows(p, path, "c"), path)
  end
  assert(not allows(p, dir .. "/ptr", "w"), "a commondir link's target")
  assert(allows(p, dir .. "/other.txt", "rwc"), "the working directory is not capped whole")
  assert(allows(p, dir .. "/deep/other.txt", "rwc"))
  local planted = bash("mkdir -p made/objects made/refs && printf 'ref: refs/heads/x\\n' > made/HEAD && " ..
      "printf x > made/config", dir, p)
  assert(not planted.is_error, planted.text)
  local said = Policy.release_git(held)
  -- made is a bare repository of its own now, and later/.git names it.
  assert(#said == 2 and said[1]!:find("later/.git.refused", 1, true) ~= nil and
      said[2]!:find("made/HEAD.refused", 1, true) ~= nil, table.concat(said, "\n"))
  assert(Fs.status(dir .. "/sub/.git")!.exists and Fs.status(dir .. "/wt/.git")!.exists and
      Fs.status(dir .. "/bare/HEAD")!.exists and Fs.status(dir .. "/up/.git")!.exists, "what was there stays")
  -- A common dir that holds the working directory, one whose refs is a link that leads nowhere yet, a name cut at a
  -- NUL, and one past a run of "/" longer than a path may be, each as git reads it.
  local top, more = scratch(), scratch()
  common(top)
  assert(Fs.mkdirs(top .. "/up/.git"))
  assert(Fs.write(top .. "/up/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(top .. "/up/.git/commondir", "../..\n"))
  assert(Fs.mkdirs(more .. "/dangling/objects"))
  assert(sys.symlink("../refs-later", more .. "/dangling/refs"))
  assert(Fs.write(more .. "/dangling/config", "[core]\n"))
  assert(Fs.mkdirs(top .. "/e/.git"))
  assert(Fs.write(top .. "/e/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(top .. "/e/.git/commondir", more .. "/dangling\n"))
  common(more .. "/cut")
  assert(Fs.write(more .. "/cut/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.mkdirs(top .. "/n"))
  assert(Fs.write(top .. "/n/.git", "gitdir: " .. more .. "/cut\0junk\n"))
  common(more .. "/long")
  assert(Fs.mkdirs(top .. "/l/.git"))
  assert(Fs.write(top .. "/l/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(top .. "/l/.git/commondir", string.rep("/", 5000) .. more .. "/long\n"))
  local q = assert(Policy.of(top, { mode = "write", network = false, grants = { { path = more, letters = "rwc" } } }))
  for _, path in ipairs({ top .. "/config", top .. "/hooks/pre-commit", more .. "/dangling/config",
      more .. "/cut/config", more .. "/long/config" }) do
    assert(not allows(q, path, if path:find("pre%-commit$") ~= nil then "c" else "w" end), path)
  end
  assert(allows(q, top .. "/new.txt", "rwc"), "the working directory is not capped whole")
  -- Line ends are dropped from the end alone: a file of them read in time linear in its size.
  assert(Fs.mkdirs(more .. "/ends"))
  assert(Fs.write(more .. "/ends/.git", string.rep("\n", 200000) .. "x"))
  assert(#Policy.git_dirs(more).found >= 1)
  -- A .git file past what git takes names nothing; a commondir git reads whole, past what this reads, is refused.
  assert(Fs.write(top .. "/n/.git", "gitdir: " .. more .. "/cut" .. string.rep("/", 2 * 1024 * 1024) .. "\n"))
  assert(Fs.write(top .. "/l/.git/commondir", string.rep("/", 2 * 1024 * 1024) .. more .. "/long\n"))
  local big, big_why = Policy.of(top, { mode = "write", network = false, grants = {} })
  assert(big == nil and tostring(big_why):find("cannot be read as git reads it", 1, true) ~= nil, big_why)
  -- The working directory's own .git naming what git does not take, or what holds it.
  local own = scratch()
  local open = scratch()
  for _, text in ipairs({ "gitdir: gone\n", "gitdir: .\n", "gitdir: " .. open .. "/made\n" }) do
    assert(Fs.write(own .. "/.git", text))
    local refused, why = Policy.of(own, { mode = "write", network = false, grants = { { path = open, letters = "rwc" } } })
    assert(refused == nil and tostring(why):find(own .. "/.git names", 1, true) ~= nil, text .. ": " .. tostring(why))
  end
  -- What no command can make there is no one's to hold: git refuses it as it is.
  assert(Fs.write(own .. "/.git", "gitdir: /\n"))
  assert(Policy.of(own, { mode = "write", network = false, grants = {} }) ~= nil)
  assert(Policy.of(own, { mode = "read", network = false, grants = {} }) ~= nil)
end

--- What git's config names in the working directory, a hooks directory or an included file, is read alone, as is what
--- a link in a hooks directory leads to, for the repository there, one below it and one above it. A --grant of one
--- reopens it, and a refused write says so.
local function test_what_gits_config_names_is_held()
  local dir = scratch()
  repository(dir, "[core]\n\thooksPath = .husky/_\n[include]\n\tpath = ../.gitconfig\n" ..
      "[includeIf \"onbranch:other\"]\n\tpath = ../other.inc\n")
  assert(Fs.mkdirs(dir .. "/.husky/_"))
  assert(Fs.mkdirs(dir .. "/ci"))
  assert(Fs.write(dir .. "/.gitconfig", "[include]\n\tpath = deep.inc\n"))
  for _, name in ipairs({ "other.inc", "deep.inc", "ci/check", ".husky/pre-commit" }) do
    assert(Fs.write(dir .. "/" .. name, ""))
  end
  assert(Fs.symlink("../../ci/check", dir .. "/.git/hooks/pre-push"))
  assert(Fs.mkdirs(dir .. "/below"))
  repository(dir .. "/below", "[core]\n\thooksPath = tools\n")
  assert(Fs.mkdirs(dir .. "/below/tools"))
  local real = assert(Fs.absolute(dir))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  for _, path in ipairs({ ".husky/_/pre-commit", ".husky/new", "below/tools/pre-commit" }) do
    assert(not allows(p, real .. "/" .. path, "c"), path)
  end
  for _, path in ipairs({ ".gitconfig", "other.inc", "deep.inc", "ci/check", ".husky/pre-commit" }) do
    assert(not allows(p, real .. "/" .. path, "w") and allows(p, real .. "/" .. path, "r"), path)
  end
  assert(allows(p, real .. "/ci/other", "rwc") and allows(p, real .. "/tools/x", "rwc"), "nothing else is held")
  -- The session around the tools does not write them either: its child may not see the user's config that names one.
  local session = assert(Policy.session(p, { work = real, keeps = {}, reads = {}, connect = {}, env = {}, servers = {} }))
  assert(not allows(session, real .. "/.husky/_/pre-commit", "c") and not allows(session, real .. "/.gitconfig", "w"))
  assert(allows(session, real .. "/ci/other", "rwc"))
  local ran = bash("echo x > .husky/_/pre-commit; echo x > .gitconfig; mv .husky was; echo x > ci/check; echo y > ci/new",
    dir, p)
  assert(assert(Fs.read(dir .. "/.gitconfig")) ~= "x\n" and assert(Fs.read(dir .. "/ci/check")) == "" and
      assert(Fs.status(dir .. "/.husky/_"))!.is_dir and #assert(Fs.list(dir .. "/.husky/_")) == 0, ran.text)
  assert(Fs.read(dir .. "/ci/new") == "y\n", ran.text)
  local told = assert(Policy.held_why(dir, ".husky/_/pre-commit", Failure.system(sys.EACCES)))
  assert(told:find("--grant .husky", 1, true) ~= nil, told)
  assert(Policy.held_why(dir, ".husky/_/pre-commit", Failure.system(sys.EACCES), {}) == nil, "nothing held, nothing told")
  local open = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = real .. "/.husky", letters = "rwc" } } }))
  assert(allows(open, real .. "/.husky/_/pre-commit", "c") and not allows(open, real .. "/.gitconfig", "w"))
  local beneath, why = Policy.of(dir, { mode = "write", network = false,
    grants = { { path = real .. "/.husky/pre-commit", letters = "rw" } } })
  assert(beneath == nil and tostring(why):find("grant " .. real .. "/.husky itself", 1, true) ~= nil, why)
  -- A repository whose worktree is elsewhere, a linked worktree outside, and a submodule not checked out.
  local far = scratch()
  repository(far, "[core]\n")
  for name, config in pairs({ ["worktrees/wl"] = "[core]\n\thooksPath = " .. far .. "/linked\n",
      ["modules/lib/sub"] = "[core]\n\thooksPath = tools\n" }) do
    assert(Fs.mkdirs(far .. "/.git/" .. name))
    assert(Fs.write(far .. "/.git/" .. name .. "/HEAD", "ref: refs/heads/main\n"))
    assert(Fs.write(far .. "/.git/" .. name .. "/" .. (if name:find("^work") ~= nil then "config.worktree" else "config" end),
      config))
  end
  assert(Fs.write(far .. "/.git/worktrees/wl/commondir", "../..\n"))
  assert(Fs.write(far .. "/.git/worktrees/wl/gitdir", "/elsewhere/wl/.git\n"))
  assert(Fs.mkdirs(far .. "/h"))
  repository(far .. "/h/meta", "[core]\n\tworktree = ../..\n\thooksPath = .githooks\n")
  for _, name in ipairs({ "h/.githooks", "linked", "lib/sub/tools" }) do
    assert(Fs.mkdirs(far .. "/" .. name))
  end
  local spread = assert(Policy.of(far, { mode = "write", network = false, grants = {} }))
  for _, name in ipairs({ "h/.githooks", "linked", "lib/sub/tools" }) do
    assert(not allows(spread, assert(Fs.absolute(far)) .. "/" .. name .. "/pre-commit", "c"), name)
  end
  -- A linked worktree that was moved, which its repository looks for where it was; husky's own file a link; and
  -- beside a fixture whose config git refuses.
  local moved = scratch()
  repository(moved, "[core]\n\thooksPath = .husky/_\n")
  assert(Fs.mkdirs(moved .. "/.git/worktrees/wt"))
  assert(Fs.write(moved .. "/.git/worktrees/wt/HEAD", "ref: refs/heads/wt\n"))
  assert(Fs.write(moved .. "/.git/worktrees/wt/commondir", "../..\n"))
  assert(Fs.write(moved .. "/.git/worktrees/wt/gitdir", moved .. "/before/.git\n"))
  assert(Fs.mkdirs(moved .. "/after/.husky/_"))
  assert(Fs.write(moved .. "/after/.git", "gitdir: " .. moved .. "/.git/worktrees/wt\n"))
  assert(Fs.mkdirs(moved .. "/.husky/_"))
  assert(Fs.write(moved .. "/check", ""))
  assert(Fs.symlink("../check", moved .. "/.husky/pre-commit"))
  repository(moved .. "/fixture", "x\n[core\n[core]\n\thooksPath = tools\n")
  assert(Fs.mkdirs(moved .. "/fixture/tools"))
  local wide = assert(Policy.of(moved, { mode = "write", network = false, grants = {} }))
  local wide_dir = assert(Fs.absolute(moved))
  assert(not allows(wide, wide_dir .. "/after/.husky/_/pre-commit", "c"), "the moved worktree's hooks")
  assert(not allows(wide, wide_dir .. "/fixture/tools/pre-commit", "c"), "what a config with a bad line names")
  assert(not allows(wide, wide_dir .. "/check", "w"), "what husky's link leads to")
  -- From a directory of the repository, what its config names there.
  local top = scratch()
  repository(top, "[core]\n\thooksPath = web/.husky\n")
  assert(Fs.mkdirs(top .. "/web/.husky"))
  local web = assert(Policy.of(top .. "/web", { mode = "write", network = false, grants = {} }))
  local web_dir = assert(Fs.absolute(top .. "/web"))
  assert(not allows(web, web_dir .. "/.husky/pre-commit", "c") and allows(web, web_dir .. "/x", "rwc"))
  -- Hooks run from the working directory itself cannot be held, nor a config too large to read; one that never ends is none.
  local here = scratch()
  repository(here, "[core]\n\thooksPath = .\n")
  local all, all_why = Policy.of(here, { mode = "write", network = false, grants = {} })
  assert(all == nil and tostring(all_why):find("a directory of their own as core.hooksPath", 1, true) ~= nil, all_why)
  assert(Fs.write(here .. "/.git/config", ("#"):rep(1024 * 1024 + 1)))
  all, all_why = Policy.of(here, { mode = "write", network = false, grants = {} })
  assert(all == nil and tostring(all_why):find("git's config cannot be read", 1, true) ~= nil, all_why)
  assert(Policy.hold_git(here, scratch()) == nil)
  assert(Fs.write(here .. "/.git/config", "[include]\n\tpath = /dev/zero\n"))
  assert(Policy.of(here, { mode = "write", network = false, grants = {} }) ~= nil)
end

--- What a command makes where git's config names nothing yet, or by a link it points elsewhere, is renamed aside at
--- the run's end; so is the working directory's own `.git` file where a link on the way to its gitdir is. What stays
--- as it was, a file edited in place included, stays.
local function test_what_a_command_makes_for_gits_config_is_taken_aside()
  local dir, locks = scratch(), scratch()
  repository(dir, "[core]\n\thooksPath = .githooks\n[include]\n\tpath = ../late.inc\n\tpath = ../cur/kept.inc\n")
  assert(Fs.mkdirs(dir .. "/tools/hooks"))
  assert(Fs.symlink("tools/hooks", dir .. "/.githooks"))
  assert(Fs.symlink("../../late-hook", dir .. "/.git/hooks/pre-push"))
  assert(Fs.mkdirs(dir .. "/real"))
  assert(Fs.write(dir .. "/real/kept.inc", ""))
  assert(Fs.symlink("real", dir .. "/cur"))
  --- What a run in `at` that ran `command` said at its end.
  local function run(command: string, at: string, opened?: {string}): string
    local held = assert(Policy.hold_git(at, locks, opened))
    local p = assert(Policy.of(at, { mode = "write", network = false, grants = {} }))
    local ran = bash(command, at, p)
    assert(not ran.is_error, ran.text)
    return table.concat(Policy.release_git(held), "\n")
  end
  local function there(path: string): boolean
    local st, _ = sys.lstat(path)
    return st ~= nil
  end
  assert(run("echo x > other; rm -f gone", dir) == "", "nothing git reads was touched")
  local said = run("echo x > late.inc; echo x > late-hook; rm .githooks; mkdir .githooks; " ..
      "rm cur; mkdir cur; echo x > cur/kept.inc", dir)
  for _, name in ipairs({ "late.inc", ".githooks", "late-hook", "cur/kept.inc" }) do
    assert(said:find("/" .. name .. ".refused", 1, true) ~= nil, name .. ": " .. said)
    assert(not there(dir .. "/" .. name) and there(dir .. "/" .. name .. ".refused"), name)
  end
  assert(there(dir .. "/.git/hooks/pre-push"), "the person's own link stays")
  -- A link a command made is itself renamed, never what it leads to: the .git it cannot write, a file of the person's.
  local steered, victim = scratch(), scratch()
  repository(steered, "[core]\n\thooksPath = build/hooks\n[include]\n\tpath = ../in/config\n\tpath = ../whole\n" ..
      "\tpath = ../src/x\n")
  repository(victim, "")
  assert(Fs.mkdirs(steered .. "/own"))
  assert(Fs.write(steered .. "/own/x", ""))
  said = run("ln -s .git build; ln -s .git in; ln -s .git whole; ln -s own src; ln -s " .. victim .. "/.git out", steered)
  for _, name in ipairs({ "build", "in", "whole", "src", "out" }) do
    assert(not there(steered .. "/" .. name) and there(steered .. "/" .. name .. ".refused"), name .. ": " .. said)
  end
  for _, name in ipairs({ ".git/HEAD", ".git/hooks", ".git/config", "own/x" }) do
    assert(there(steered .. "/" .. name), name .. ": " .. said)
  end
  assert(there(victim .. "/.git/HEAD"), said)
  -- A name with a newline writes no line of its own.
  said = run("d=$(printf 'a\\nb') && mkdir \"$d\" && echo 'gitdir: x' > \"$d/.git\"", steered)
  assert(said:find("a\\x0Ab/.git", 1, true) ~= nil and said:find("\n", 1, true) == nil, said)
  -- What the person granted to be written is theirs to let a command make.
  local open = scratch()
  repository(open, "[core]\n\thooksPath = .githooks\n")
  assert(run("mkdir .githooks", open, { assert(Fs.absolute(open)) }) == "" and there(open .. "/.githooks"))
  -- A run that ended without letting go: its plant is taken aside as the next begins.
  local killed = scratch()
  repository(killed, "[core]\n\thooksPath = .githooks\n")
  assert(sys.close(assert(Policy.hold_git(killed, locks)).lock))
  assert(Fs.mkdirs(killed .. "/.githooks"))
  local next_run = assert(Policy.hold_git(killed, locks))
  assert(#next_run.left == 1 and there(killed .. "/.githooks.refused"), table.concat(next_run.left, "\n"))
  assert(#Policy.release_git(next_run) == 0)
  -- The working directory's own .git: the gitdir it names is reached through a link where a grant lets a command write.
  local own, away = scratch(), scratch()
  for _, name in ipairs({ "one", "two" }) do
    for _, part in ipairs({ "objects", "refs" }) do
      assert(Fs.mkdirs(away .. "/" .. name .. "/" .. part))
    end
    assert(Fs.write(away .. "/" .. name .. "/HEAD", "ref: refs/heads/main\n"))
    assert(Fs.write(away .. "/" .. name .. "/config", "[core]\n"))
  end
  assert(Fs.symlink("one", away .. "/cur"))
  assert(Fs.write(own .. "/.git", "gitdir: " .. away .. "/cur\n"))
  local held = assert(Policy.hold_git(own, locks))
  assert(#Policy.release_git(held) == 0 and assert(Fs.status(own .. "/.git")).exists)
  held = assert(Policy.hold_git(own, locks))
  local sweep = Policy.sweeper(own, locks)
  local p = assert(Policy.of(own, { mode = "write", network = false,
    grants = { { path = assert(Fs.absolute(away)), letters = "rwc" } } }))
  local ran = bash("rm " .. away .. "/cur && ln -s two " .. away .. "/cur", own, p)
  assert(not ran.is_error, ran.text)
  -- Its name is held while a run is live: a second run is refused, and the end takes it aside.
  assert(#sweep() == 0 and assert(Fs.status(own .. "/.git")).exists)
  local second, why = Policy.hold_git(own, locks)
  assert(second == nil and tostring(why):find("end that run first", 1, true) ~= nil, why)
  local lines = table.concat(Policy.release_git(held), "\n")
  assert(lines:find("/.git.refused", 1, true) ~= nil and not assert(Fs.status(own .. "/.git")).exists, lines)
end
