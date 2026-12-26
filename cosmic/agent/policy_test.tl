--- What a command run under the policy of a snippet and its programs may do, in a sandbox of its own: the paths it is
--- granted and held from, its kept home and PATH's programs. On Linux the policy nests a sandbox, so the module needs a host that lets one nest: a test that runs no
--- command goes in policy_paths_test.tl, which macOS runs too.

local Child = require("cosmic.child")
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
