--- What a policy says of a path, where no command is run: what it grants, holds and refuses in a checkout, a worktree
--- and beside the agent's own data, and what the session around the tools has. It needs no nested sandbox, so macOS runs
--- it too, but for the session, which macOS does not hold; cosmic/agent/policy_test.tl runs commands under a policy.

local agent_fixture = require("internal.build.agent_fixture")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Policy = require("cosmic.agent.policy")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

local allows = agent_fixture.allows
local scratch = agent_fixture.scratch

local function test_a_worktree_reaches_its_repository()
  -- The repository, its .git directory holding the worktrees' gitdirs, as git links them.
  local repo = scratch()
  local common = repo .. "/.git"
  assert(Fs.write(repo .. "/tracked.txt", "x"))
  assert(Fs.mkdirs(common))
  assert(Fs.write(common .. "/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(common .. "/config", "[core]\n\tbare = false\n"))
  local function worktree(name: string, dotgit_text?: string): string
    local at = scratch()
    local gitdir = common .. "/worktrees/" .. name
    assert(Fs.mkdirs(gitdir))
    assert(Fs.write(gitdir .. "/HEAD", "ref: refs/heads/" .. name .. "\n"))
    assert(Fs.write(gitdir .. "/commondir", "../..\n"))
    assert(Fs.write(gitdir .. "/gitdir", assert(Fs.absolute(at)) .. "/.git\n"))
    assert(Fs.write(at .. "/.git", dotgit_text or ("gitdir: " .. gitdir .. "\n")))
    return at
  end
  local tree = worktree("wt")
  local rel = worktree("rel", "gitdir: ../" .. Fs.basename(repo) .. "/.git/worktrees/rel\n")
  for _, at in ipairs({ tree, rel }) do
    local w = assert(Policy.of(at, { mode = "write", network = false, grants = {} }))
    -- Read alone, as a plain checkout's .git is; the agent writes there for Host.git.
    assert(allows(w, common .. "/HEAD", "r") and not allows(w, common .. "/HEAD", "w"), at)
    assert(not allows(w, common .. "/objects/ab/cd", "c"), at)
    assert(allows(w, common .. "/worktrees/wt/index", "r"), at)
    assert(not allows(w, at .. "/.git", "w") and allows(w, at .. "/new.txt", "rwc"), at)
    local held = assert(Policy.session(w, { work = at, keeps = {}, reads = {}, connect = {}, env = {}, servers = {} }))
    assert(allows(held, common .. "/objects/ab/cd", "rwc") and allows(held, at .. "/.git", "rw"), at)
    -- The repository's own checkout is not the worktree's.
    assert(not allows(w, repo .. "/tracked.txt", "r"), at)
    local r = assert(Policy.of(at, { mode = "read", network = false, grants = {} }))
    assert(allows(r, common .. "/HEAD", "r"), at)
    assert(not allows(r, common .. "/HEAD", "w"), at)
    assert(not allows(r, common .. "/new", "c"), at)
  end
  local function grants_none(at: string, why: string)
    local p = assert(Policy.of(at, { mode = "write", network = false, grants = {} }))
    assert(not allows(p, common .. "/HEAD", "r"), why)
    assert(not allows(p, repo .. "/tracked.txt", "r"), why)
  end
  -- A .git that names another worktree's gitdir: its gitdir file names that worktree, not this one.
  local thief = scratch()
  assert(Fs.write(thief .. "/.git", "gitdir: " .. common .. "/worktrees/wt\n"))
  grants_none(thief, "another worktree's gitdir")
  -- A gitdir whose commondir points elsewhere, or that is not in <common>/worktrees.
  local odd = worktree("odd")
  assert(Fs.write(common .. "/worktrees/odd/commondir", "/\n"))
  grants_none(odd, "commondir /")
  local stray = scratch()
  local loose = stray .. "/loose"
  assert(Fs.mkdirs(loose))
  assert(Fs.write(loose .. "/HEAD", "ref: refs/heads/x\n"))
  assert(Fs.write(loose .. "/commondir", common .. "\n"))
  assert(Fs.write(loose .. "/gitdir", assert(Fs.absolute(stray)) .. "/.git\n"))
  assert(Fs.write(stray .. "/.git", "gitdir: " .. loose .. "\n"))
  grants_none(stray, "a gitdir outside <common>/worktrees")
  -- No gitdir back-pointer.
  local lone = worktree("lone")
  assert(Fs.remove(common .. "/worktrees/lone/gitdir"))
  grants_none(lone, "no gitdir file")
  -- What is malformed, or no git directory, grants nothing.
  local bad = scratch()
  for _, text in ipairs({ "", "gitdir:", "gitdir: /no/such/dir", "nonsense " .. common,
      "gitdir: " .. repo .. "/tracked.txt", "gitdir: " .. repo, "gitdir: " .. common }) do
    assert(Fs.write(bad .. "/.git", text))
    grants_none(bad, text)
  end
  -- A plain checkout's .git is a directory in it, and nothing is added.
  local plain = scratch()
  assert(Fs.mkdirs(plain .. "/.git"))
  local p = assert(Policy.of(plain, { mode = "write", network = false, grants = {} }))
  assert(allows(p, plain .. "/.git/HEAD", "r") and not allows(p, plain .. "/.git/HEAD", "w"))
  assert(not allows(p, plain .. "/.git/hooks/pre-commit", "c") and not allows(p, common .. "/HEAD", "r"))
  assert(allows(p, plain .. "/a.txt", "rwc"))
end

--- The program that runs the agent is read and run: what holds it in the working directory is capped to rx, so a
--- snippet cannot change what the next run runs; one outside every grant is granted rx.
local function test_the_agents_own_program_is_read_and_run()
  local dir, beside = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.write(dir .. "/bin/cosmic", "x"))
  assert(Fs.write(beside .. "/cosmic", "x"))
  local inside = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, executable = dir .. "/bin/cosmic" }))
  assert(allows(inside, dir .. "/bin/cosmic", "rx") and not allows(inside, dir .. "/bin/cosmic", "w"))
  assert(not allows(inside, dir .. "/bin/other", "c") and allows(inside, dir .. "/src.tl", "rwc"))
  -- The agent's own process writes the capped .git, and still runs its program: no grant of its own
  -- for the program's cap leaves bin noexec there.
  local held = assert(Policy.session(inside, { work = dir, keeps = {}, reads = {}, connect = {}, env = {}, servers = {} }))
  assert(allows(held, dir .. "/bin/cosmic", "rx"))
  local outside = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, executable = beside .. "/cosmic" }))
  assert(allows(outside, beside .. "/cosmic", "rx") and not allows(outside, beside .. "/cosmic", "w"))
  assert(not allows(outside, beside .. "/other", "r"))
end

--- A run's mark is in the policy its commands are held to, so that the
--- run's end finds what they leave.
local function test_a_runs_mark_is_in_its_policy()
  local dir = scratch()
  local mark = assert(Sandbox.mark())
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, mark = mark }))
  assert(assert(p.setup).mark == mark)
end

--- In a checkout, the launcher is read and run too: bin, and internal/build/paths.tl that names what to run. Elsewhere
--- nothing of the sort is capped.
local function test_a_checkouts_launcher_is_held()
  local dir, plain = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.mkdirs(dir .. "/internal/build"))
  assert(Fs.write(dir .. "/bin/cosmic", "x"))
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  assert(Fs.write(dir .. "/internal/build/paths.tl", "x"))
  assert(Fs.write(dir .. "/internal/build/other.tl", "x"))
  -- Under an executable beside it, as a checkout run by a release's binary is.
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, executable = plain .. "/cosmic" }))
  for _, name in ipairs({ "bin/cosmic", "bin/cosmic-bootstrap", "internal/build/paths.tl" }) do
    assert(allows(p, dir .. "/" .. name, "r") and not allows(p, dir .. "/" .. name, "w"), name)
  end
  assert(not allows(p, dir .. "/bin/new", "c"), "nothing new in bin")
  assert(Fs.mkdirs(plain .. "/bin"))
  assert(Fs.write(plain .. "/bin/cosmic", "x"))
  local q = assert(Policy.of(plain, { mode = "write", network = false, grants = {} }))
  assert(allows(q, plain .. "/bin/cosmic", "w"), "no bootstrap, no checkout")
end

--- The commands, and the agent's own process around them, may hold more files open than a policy's default of 1024,
--- as far as this process may.
local function test_the_tools_may_hold_many_files_open()
  local function limit_of(): integer
    local work = scratch()
    local tools = assert(Policy.of(work, { mode = "write", network = false, grants = {} }))
    local session = assert(Policy.session(tools, { work = work, keeps = {}, reads = {}, connect = {}, env = {}, servers = {} }))
    local given = assert(assert(tools.limits).open_files)
    assert(assert(session.limits).open_files == given, tostring(given))
    local shown = table.concat(Policy.describe(tools), "\n")
    assert(shown:find("open files: at most " .. tostring(given) .. " in each process", 1, true) ~= nil, shown)
    return given
  end
  local held = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
  assert(limit_of() == math.min(held.soft, 4096))
  -- The hard limit may be one the system refuses, as macOS does past kern.maxfilesperproc: the soft one is held.
  assert(sys.setrlimit(sys.RLIMIT_NOFILE, 200, held.hard))
  local lowered = limit_of()
  assert(sys.setrlimit(sys.RLIMIT_NOFILE, held.soft, held.hard))
  assert(lowered == 200, tostring(lowered))
end

--- In a checkout, the commands read the pinned release and zig of the user's own cosmic cache, and nothing else of it,
--- and are told where it is; elsewhere, in mode read or with no home to copy them into, they are given none of it.
local function test_a_checkout_reads_the_pinned_tools_of_the_users_cache()
  local dir, plain, cache, home = scratch(), scratch(), scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  for _, name in ipairs({ "bootstrap", "zig", "agent" }) do
    assert(Fs.mkdirs(cache .. "/" .. name))
  end
  local function seed_of(p: Sandbox.Policy): string?
    local setup = p.setup
    local env = if setup ~= nil then setup.set_env else nil end
    return if env ~= nil then env["COSMIC_CACHE_SEED"] else nil end
  end
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, home = home, seed = cache,
    kept_out = { cache } }))
  assert(seed_of(p) == assert(Fs.absolute(cache)), tostring(seed_of(p)))
  for _, name in ipairs({ "bootstrap", "zig" }) do
    local at = cache .. "/" .. name .. "/x"
    assert(allows(p, at, "r") and not allows(p, at, "w") and not allows(p, at, "x"), name)
  end
  assert(not allows(p, cache .. "/agent/x", "r"), "the rest of the cache is not given")
  local others: {Sandbox.Policy} = {
    assert(Policy.of(plain, { mode = "write", network = false, grants = {}, home = home, seed = cache })),
    assert(Policy.of(dir, { mode = "read", network = false, grants = {}, home = home, seed = cache })),
    (assert(Policy.of(dir, { mode = "write", network = false, grants = {}, seed = cache }))),
  }
  for i, other in ipairs(others) do
    assert(seed_of(other) == nil and not allows(other, cache .. "/zig/x", "r"), tostring(i))
  end
end

--- Where there is no .git, the policy holds an empty one read alone.
local function test_an_absent_dot_git_is_held_empty()
  local dir = scratch()
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  assert(Fs.status(dir .. "/.git")!.is_dir)
  assert(allows(p, dir .. "/.git", "r") and not allows(p, dir .. "/.git/config", "c"))
  assert(allows(p, dir .. "/a.txt", "rwc"))
  local read = scratch()
  assert(Policy.of(read, { mode = "read", network = false, grants = {} }))
  assert(not Fs.status(read .. "/.git")!.exists, "a read session makes nothing")
end

--- A refused write of what a checkout holds says which name holds it and the --grant that reopens it; other failures
--- and other paths say nothing more.
local function test_a_refused_write_says_what_holds_it()
  local dir = scratch()
  for _, name in ipairs({ "bin", "cosmic/agent", "doc" }) do
    assert(Fs.mkdirs(dir .. "/" .. name))
  end
  local refused = Failure.system(sys.EPERM)
  assert(Policy.held_why(dir, "cosmic/agent/x.tl", refused) == nil, "not a checkout yet")
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  local source = assert(Policy.held_why(dir, "cosmic/agent/x.tl", refused))
  assert(source:find("cosmic is read-only", 1, true) ~= nil and source:find("--grant cosmic:rwc", 1, true) ~= nil, source)
  local absolute = assert(Policy.held_why(dir, dir .. "/cosmic/agent/x.tl", Failure.system(sys.EACCES)))
  assert(absolute == source, absolute)
  local launcher = assert(Policy.held_why(dir, "bin/cosmic", Failure.system(sys.EACCES)))
  assert(launcher:find("launcher", 1, true) ~= nil and launcher:find("no --grant", 1, true) ~= nil, launcher)
  assert(Policy.held_why(dir, "doc/notes.md", refused) == nil, "doc is not held")
  local deep = assert(Policy.held_why(dir, "cosmic/new/dir/x.tl", refused), "a directory not there yet")
  assert(deep == source, deep)
  assert(Policy.held_why(dir, "doc/../cosmic/x.tl", refused) == source, "through ..")
  assert(Policy.held_why(dir, "cosmic/agent/x.tl", Failure.new("no match")) == nil, "not a system call's")
end

--- Told what the sandbox holds read-only, a refused write is told as held only where the sandbox holds it: a source
--- a --grant reopened is not, and the launcher still is.
local function test_a_source_a_grant_reopened_is_not_told_as_held()
  local dir = scratch()
  for _, name in ipairs({ "bin", "cosmic/agent", "internal" }) do
    assert(Fs.mkdirs(dir .. "/" .. name))
  end
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  assert(Fs.write(dir .. "/bin/cosmic", "x"))
  local refused = Failure.system(sys.EACCES)
  local function held_of(grants: {Sandbox.Path}): {string}
    local p = assert(Policy.of(dir, { mode = "write", network = false, grants = grants }))
    local out: mut {string} = {}
    for _, cap in ipairs(Sandbox.caps(p)) do
      out[#out + 1] = cap.at_most
    end
    return out
  end
  local plain = held_of({})
  assert(Policy.held_why(dir, "cosmic/agent/x.tl", refused, plain) ~= nil, "held where no grant reopens it")
  local reopened = held_of({ { path = dir .. "/cosmic", letters = "rwc" } })
  assert(Policy.held_why(dir, "cosmic/agent/x.tl", refused, reopened) == nil, "a grant of cosmic:rwc reopens it")
  assert(Policy.held_why(dir, "internal/build/x.tl", refused, reopened) ~= nil, "another source stays held")
  local launcher = assert(Policy.held_why(dir, "bin/cosmic", refused, held_of({ { path = dir, letters = "rwxc" } })))
  assert(launcher:find("launcher", 1, true) ~= nil, launcher)
  assert(Policy.held_why(dir, "cosmic/agent/x.tl", refused, {}) == nil, "nothing held, nothing told")
end

--- A run holds an absent .git empty and takes it away at its end: the last of the runs in one directory removes it,
--- whichever made it, where it is still empty; one that was there before, or now holds anything, stays.
local function test_a_held_dot_git_goes_with_the_last_run()
  local dir, locks = scratch(), scratch()
  local first = assert(Policy.hold_git(dir, locks))
  assert(Fs.status(dir .. "/.git")!.is_dir)
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  assert(allows(p, dir .. "/.git", "r") and not allows(p, dir .. "/.git/config", "c"))
  local second = assert(Policy.hold_git(dir, locks))
  assert(#Policy.release_git(first) == 0)
  assert(Fs.status(dir .. "/.git")!.is_dir, "another run still holds it")
  assert(#Policy.release_git(second) == 0)
  assert(not Fs.status(dir .. "/.git")!.exists, "the last run removes it")
  -- One of the person's own, empty or not, stays.
  assert(Fs.mkdirs(dir .. "/.git"))
  assert(#Policy.release_git((assert(Policy.hold_git(dir, locks)))) == 0)
  assert(Fs.status(dir .. "/.git")!.is_dir, "an empty .git that was there stays")
  local filled = scratch()
  local held = assert(Policy.hold_git(filled, locks))
  assert(Fs.write(filled .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(#Policy.release_git(held) == 0)
  assert(Fs.status(filled .. "/.git/HEAD")!.exists, "a .git that holds anything stays")
  -- Its marker went with it: emptied later, it is the person's, and a later run leaves it.
  assert(Fs.remove(filled .. "/.git/HEAD"))
  assert(#Policy.release_git((assert(Policy.hold_git(filled, locks)))) == 0)
  assert(Fs.status(filled .. "/.git")!.is_dir)
end

--- A grant is made by its real path, and refused through a link an earlier
--- run's snippet may have left: one that leads out of the working directory,
--- the kept home or another grant. Beneath none of those a link is followed.
local function test_a_grant_through_a_link_out_of_what_is_granted_is_refused()
  local dir, open, away, home = assert(Fs.absolute(scratch())), assert(Fs.absolute(scratch())),
    assert(Fs.absolute(scratch())), assert(Fs.absolute(scratch()))
  assert(Fs.mkdirs(away .. "/in"))
  assert(Fs.mkdirs(open .. "/in"))
  for _, at in ipairs({ dir, open, home }) do
    assert(Fs.symlink(away, at .. "/out"))
  end
  assert(Fs.symlink("in", open .. "/inner"))
  assert(Fs.write(open .. "/in/f", "x"))
  assert(Fs.write(away .. "/in/f", "x"))
  for _, name in ipairs({ "up", "up2" }) do
    assert(Fs.symlink(Fs.dirname(open), open .. "/" .. name))
  end
  local function asked(mode: string, path: string, opened?: string): (Sandbox.Policy) | (nil, Failure)
    local grants: mut {Sandbox.Path} = { { path = path, letters = "rw" } }
    if opened ~= nil then grants[#grants + 1] = { path = open, letters = opened } end
    return Policy.of(dir, { mode = mode, network = false, home = home, grants = grants })
  end
  for _, mode in ipairs({ "write", "read" }) do
    for _, path in ipairs({ "out/in", dir .. "/out", home .. "/out/in" }) do
      local p, why = asked(mode, path)
      assert(p == nil and tostring(why):find("--grant " .. path .. ": reached through the link", 1, true) ~= nil, mode .. " " .. path .. ": " .. tostring(why))
    end
    for _, opened in ipairs({ "rwc", "r" }) do
      local p, why = asked(mode, open .. "/out/in", opened)
      assert(p == nil and tostring(why):find("reached through the link", 1, true) ~= nil, opened .. ": " .. tostring(why))
      local inside = assert(asked(mode, open .. "/inner", opened))
      assert(allows(inside, open .. "/in/f", "rw"), opened)
    end
    -- A link to a directory above it names a root that holds the link too, and so do two of them, each the other's.
    local grants: mut {Sandbox.Path} = { { path = open, letters = "rwc" }, { path = open .. "/up", letters = "rwc" } }
    for _ = 1, 2 do
      for _, outer in ipairs({ "rwc", "r" }) do
        local first: Sandbox.Path = { path = open, letters = outer }
        local p, why = Policy.of(dir, { mode = mode, network = false, home = home, grants = { first, table.unpack(grants, 2) } })
        assert(p == nil and tostring(why):find("/up\", which leads out of", 1, true) ~= nil, outer .. ": " .. tostring(why))
      end
      grants[#grants + 1] = { path = open .. "/up2", letters = "rwc" }
    end
    -- A link of the person's own is followed a link at a time.
    for _, over in ipairs({ dir .. "/out", home .. "/out" }) do
      local own = assert(Fs.absolute(scratch())) .. "/own"
      assert(Fs.symlink(over, own))
      for _, path in ipairs({ own, own .. "/in" }) do
        local p, why = asked(mode, path)
        assert(p == nil and tostring(why):find("/out\", which leads out of", 1, true) ~= nil, mode .. " " .. path .. ": " .. tostring(why))
      end
    end
    local own = assert(Fs.absolute(scratch())) .. "/own"
    assert(Fs.symlink(open .. "/inner", own))
    assert(allows(assert(asked(mode, own, "rwc")), open .. "/in/f", "rw"))
    -- Granted alone, the link is beneath no grant: a name of the person's own.
    local alone = assert(asked(mode, open .. "/out/in"))
    assert(allows(alone, away .. "/in/f", "rw") and not allows(alone, away .. "/f", "r"))
  end
end

--- What PATH and SSL_CERT_FILE name is granted by its real path, and not
--- through a link of the working directory that leads out of it.
local function test_a_path_entry_or_cert_through_a_link_out_of_the_tree_is_left_out()
  local dir, away = assert(Fs.absolute(scratch())), assert(Fs.absolute(scratch()))
  assert(Fs.mkdirs(dir .. "/real/bin"))
  assert(Fs.write(away .. "/f", "x"))
  assert(Fs.symlink(away, dir .. "/tools"))
  assert(Fs.symlink("real", dir .. "/venv"))
  assert(Fs.symlink(away .. "/f", dir .. "/ca.pem"))
  local own = assert(Fs.absolute(scratch())) .. "/own"
  assert(Fs.symlink(away, own))
  -- A grant named bin brings its prefix by its own name alone.
  local tools = assert(Fs.absolute(scratch())) .. "/tools"
  assert(Fs.mkdirs(tools .. "/bin"))
  assert(Fs.write(tools .. "/f", "x"))
  assert(Fs.symlink(".", tools .. "/bin/latest"))
  for name, brings in pairs({ ["/bin"] = true, ["/bin/latest"] = false }) do
    local made = assert(Policy.of(dir, { mode = "write", network = false, path = tools .. name, user_home = own,
      grants = { { path = tools .. "/bin", letters = "rwxc" } } }))
    assert(allows(made, tools .. "/f", "r") == brings, name)
  end
  for _, mode in ipairs({ "write", "read" }) do
    local function of(path: string, cert?: string): Sandbox.Policy
      local made = assert(Policy.of(dir, { mode = mode, network = true, grants = {}, path = path, cert_file = cert }))
      return made
    end
    assert(not allows(of(dir .. "/tools:" .. dir .. "/venv/bin"), away .. "/f", "r"), mode)
    assert(allows(of(own), away .. "/f", "r"), mode)
    assert(not allows(of("", dir .. "/ca.pem"), away .. "/f", "r"), mode)
    -- Each is told of once, and one that is granted, or not there, is not.
    local told = Policy.left_out(dir, { mode = mode, network = false, grants = {}, cert_file = dir .. "/ca.pem",
      path = table.concat({ dir .. "/tools", dir .. "/venv/bin", dir .. "/tools", dir .. "/gone" }, ":") })
    assert(#told == 2 and told[1]!:find("PATH's " .. dir .. "/tools is left out: reached through the link", 1, true) == 1 and
        told[2]!:find("SSL_CERT_FILE " .. dir .. "/ca.pem is left out: ", 1, true) == 1, table.concat(told, "\n"))
    assert(#Policy.left_out(dir, { mode = mode, network = false, path = dir .. "/tools",
      grants = { { path = away, letters = "rx" } } }) == 0, "one that a grant holds")
    assert(#Policy.left_out(dir, { mode = mode, network = false, path = dir .. "/tools",
      grants = { { path = away, letters = "r" } } }) == 1, "one that a grant only reads")
    for _, path in ipairs({ dir .. "/tools:" .. own, own .. ":" .. dir .. "/tools" }) do
      assert(#Policy.left_out(dir, { mode = mode, network = false, grants = {}, path = path }) == 0, path)
    end
    assert(allows(of("", away .. "/f"), away .. "/f", "r"), mode)
  end
end

--- The agent's own process writes the working directory's repository alone: not one that a nested checkout's .git
--- names, wherever that is.
local function test_the_session_writes_the_working_directorys_repository_alone()
  local dir, away = assert(Fs.absolute(scratch())), assert(Fs.absolute(scratch()))
  local function repository(at: string)
    assert(Fs.mkdirs(at .. "/objects"))
    assert(Fs.mkdirs(at .. "/refs"))
    assert(Fs.write(at .. "/HEAD", "ref: refs/heads/main\n"))
  end
  for _, at in ipairs({ dir .. "/.git", away .. "/linked", away .. "/named", away .. "/module" }) do
    repository(at)
  end
  assert(Fs.mkdirs(dir .. "/a"))
  assert(Fs.mkdirs(dir .. "/b"))
  assert(Fs.symlink(away .. "/linked", dir .. "/a/.git"))
  assert(Fs.write(dir .. "/b/.git", "gitdir: " .. away .. "/named\n"))
  local function session(work: string): Sandbox.Policy
    local tools = assert(Policy.of(work, { mode = "write", network = false, grants = {} }))
    local made = assert(Policy.session(tools, { work = work, keeps = {}, reads = {}, connect = {}, env = {}, servers = {} }))
    return made
  end
  local held = session(dir)
  assert(allows(held, dir .. "/.git/HEAD", "rwc"))
  for _, name in ipairs({ "linked", "named" }) do
    assert(allows(held, away .. "/" .. name .. "/HEAD", "r"), name)
    assert(not allows(held, away .. "/" .. name .. "/HEAD", "w") and
        not allows(held, away .. "/" .. name .. "/hooks/pre-commit", "c"), name)
  end
  -- What the session reads by a link out of the working directory is not reached; one beside it is, and one within.
  assert(Fs.write(dir .. "/note", "x"))
  assert(Fs.symlink("note", dir .. "/within"))
  assert(Fs.symlink(away .. "/linked/HEAD", dir .. "/out"))
  local config: Policy.Config = { mode = "write", network = false, grants = {} }
  local out, why = Policy.reach(dir, config, "out")
  assert(out == nil and why.errno == 0 and why.message:find("leads out of", 1, true) ~= nil, tostring(why))
  assert(Policy.reach(dir, config, "within") == dir .. "/note")
  assert(Policy.reach(dir, config, away .. "/linked/HEAD") == away .. "/linked/HEAD")
  local none, none_why = Policy.reach(dir, config, "absent")
  assert(none == nil and none_why.errno == sys.ENOENT, tostring(none_why))
  -- A submodule's own directory, whose .git names where its repository is.
  local module = assert(Fs.absolute(scratch()))
  assert(Fs.write(module .. "/.git", "gitdir: " .. away .. "/module\n"))
  assert(Fs.write(away .. "/module/config", "[core]\n\tworktree = " .. module .. "\n"))
  assert(allows(session(module), away .. "/module/HEAD", "rwc"))
end

--- The agent's own process writes the repository git set up for a directory, and no other.
local function test_the_agent_writes_a_directorys_own_repository()
  local function repository(gitdir: string, config: string)
    assert(Fs.mkdirs(gitdir .. "/objects/ab"))
    assert(Fs.mkdirs(gitdir .. "/refs/heads/x"))
    assert(Fs.mkdirs(gitdir .. "/logs"))
    assert(Fs.write(gitdir .. "/HEAD", "ref: refs/heads/main\n"))
    assert(Fs.write(gitdir .. "/config", config))
  end
  local other = assert(Fs.absolute(scratch()))
  repository(other .. "/.git", "[core]\n\tbare = false\n")
  local function held(work: string): Sandbox.Policy
    local tools = assert(Policy.of(work, { mode = "write", network = false, grants = {} }))
    return (assert(Policy.session(tools, { work = work, keeps = {}, reads = {}, connect = {}, env = {}, servers = {} })))
  end
  local function foreign(work: string): string?
    return Policy.foreign(assert(Git.open(work)))
  end
  local function refused(work: string, says: string)
    local why = foreign(work)
    assert(why ~= nil and why:find(says, 1, true) ~= nil, says .. ": " .. tostring(why))
  end
  local plain = assert(Fs.absolute(scratch()))
  repository(plain .. "/.git", "[core]\n\tbare = false\n")
  assert(Fs.symlink(other, plain .. "/.git/hooks"))
  assert(foreign(plain) == nil, "a link of hooks alone")
  for _, name in ipairs({ "/index", "/objects/cd", "/refs/heads/x/y", "/logs/refs" }) do
    assert(Fs.symlink(other, plain .. "/.git" .. name))
    refused(plain, "/.git" .. name .. " is a symbolic link")
    assert(Fs.remove(plain .. "/.git" .. name))
  end
  assert(Fs.write(plain .. "/.git/commondir", other .. "/.git\n"))
  refused(plain, "/.git/commondir names another repository")
  assert(not allows(held(plain), other .. "/.git/HEAD", "w"))
  -- A .git file: core.worktree must name the directory back, as a submodule's does.
  local apart = assert(Fs.absolute(scratch()))
  assert(Fs.write(apart .. "/.git", "gitdir: " .. other .. "/.git\n"))
  refused(apart, "run git config core.worktree " .. apart)
  assert(not allows(held(apart), other .. "/.git/HEAD", "w"))
  assert(Fs.write(other .. "/.git/config", "[core]\n\tworktree = " .. plain .. "\n"))
  assert(Git.open(apart) == nil, "a core.worktree of another directory")
  assert(Fs.write(other .. "/.git/config", "[core]\n\tworktree = ../../" .. Fs.basename(apart) .. "\n"))
  assert(foreign(apart) == nil, "a relative core.worktree")
  assert(allows(held(apart), other .. "/.git/HEAD", "rwc"))
  -- git keeps core.worktree in config.worktree where a submodule's checkout is sparse.
  assert(Fs.write(other .. "/.git/config", "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tworktreeConfig = true\n"))
  refused(apart, "core.worktree does not name")
  assert(Fs.write(other .. "/.git/config.worktree", "[core]\n\tworktree = " .. apart .. "\n"))
  assert(foreign(apart) == nil, "core.worktree in config.worktree")
  assert(Fs.symlink(plain, other .. "/.git/refs/heads/z"))
  refused(apart, "/refs/heads/z is a symbolic link")
  assert(Fs.remove(other .. "/.git/refs/heads/z"))
  -- A directory that cannot be listed may hold a link; root lists each.
  if sys.geteuid() ~= 0 then
    assert(sys.chmod(other .. "/.git/refs/heads/x", 0))
    refused(apart, "/refs/heads/x cannot be listed")
    assert(sys.chmod(other .. "/.git/refs/heads/x", 0x1ed))
  end
  -- What the repository opened uses counts, however the .git file is written.
  repository(plain .. "/.git", "[core]\n\tbare = false\n")
  assert(Fs.remove(plain .. "/.git/commondir"))
  assert(Fs.write(apart .. "/.git", "gitdir: " .. plain .. "/.git" .. (" "):rep(1200000) .. "\n"))
  refused(apart, "core.worktree does not name")
  repository(apart .. "/x ", "[core]\n\tworktree = ..\n")
  assert(Fs.symlink(plain .. "/.git", apart .. "/x"))
  assert(Fs.write(apart .. "/.git", "gitdir: x \n"))
  refused(apart, "core.worktree does not name")
  assert(Fs.write(apart .. "/.git", "gitdir: x /.\n"))
  refused(apart, "which the commands run here may change")
  -- What a link on the way to it leads to is settled when the repository is opened.
  local module = assert(Fs.absolute(scratch()))
  repository(module, "[core]\n\tworktree = " .. apart .. "\n")
  assert(Fs.symlink(module, apart .. "/l"))
  assert(Fs.write(apart .. "/.git", "gitdir: l\n"))
  local opened = assert(Git.open(apart))
  assert(Fs.remove(apart .. "/l"))
  assert(Fs.symlink(plain .. "/.git", apart .. "/l"))
  assert(Policy.foreign(opened) == nil and opened.gitdir == module and opened.commondir == module)
  -- A linked worktree's gitdir names it back.
  local gitdir = other .. "/.git/worktrees/wt"
  assert(Fs.mkdirs(gitdir))
  assert(Fs.write(gitdir .. "/HEAD", "ref: refs/heads/wt\n"))
  assert(Fs.write(gitdir .. "/commondir", "../..\n"))
  assert(Fs.write(gitdir .. "/gitdir", apart .. "/.git\n"))
  assert(Fs.write(apart .. "/.git", "gitdir: " .. gitdir .. "\n"))
  assert(foreign(apart) == nil, "a linked worktree")
  assert(Fs.write(gitdir .. "/commondir", plain .. "/.git" .. (" "):rep(1200000) .. "\n"))
  refused(apart, "git worktree repair")
  assert(Fs.write(gitdir .. "/commondir", "../..\n"))
  assert(Fs.write(gitdir .. "/gitdir", plain .. "/.git\n"))
  refused(apart, "git worktree repair")
  assert(Fs.remove(apart .. "/.git"))
  assert(Fs.symlink(other .. "/.git", apart .. "/.git"))
  refused(apart, "/.git is a symbolic link")
end

--- A grant that reaches what is kept out, or holds it, is refused: no tool may change the sessions or the MCP config.
local function test_a_grant_over_what_is_kept_out_is_refused()
  local dir, kept = scratch(), scratch()
  local config = kept .. "/cosmic"
  assert(Fs.mkdirs(config, 0x1c0))
  for _, path in ipairs({ config, kept, config .. "/mcp.json" }) do
    local p, why = Policy.of(dir, { mode = "write", network = false, grants = { { path = path, letters = "rw" } },
      kept_out = { config } })
    assert(p == nil and tostring(why):find("which no tool may change", 1, true) ~= nil, path .. ": " .. tostring(why))
  end
  local beside = scratch()
  assert(Policy.of(dir, { mode = "write", network = false, grants = { { path = beside, letters = "r" } },
    kept_out = { config } }))
end

--- With --network, the user's SSL_CERT_FILE is read and given to the tools, so a proxy's own root is trusted;
--- without it, neither.
local function test_the_cert_file_goes_with_the_network()
  local dir, certs = scratch(), scratch()
  local cert = certs .. "/roots.pem"
  assert(Fs.write(cert, "-----BEGIN CERTIFICATE-----\n"))
  local real = assert(Fs.absolute(cert))
  local p = assert(Policy.of(dir, { mode = "write", network = true, grants = {}, cert_file = cert }))
  assert((assert(p.setup).set_env or {})["SSL_CERT_FILE"] == real)
  local granted = false
  for _, g in ipairs(Sandbox.paths(p)) do
    if g.path == real and g.letters == "r" then granted = true end
  end
  assert(granted)
  local offline = assert(Policy.of(dir, { mode = "write", network = false, grants = {}, cert_file = cert }))
  assert((assert(offline.setup).set_env or {})["SSL_CERT_FILE"] == nil)
  -- One not there, or a directory, is given as none; one where the agent keeps its sessions is refused.
  local missing = assert(Policy.of(dir, { mode = "write", network = true, grants = {}, cert_file = certs .. "/none" }))
  assert((assert(missing.setup).set_env or {})["SSL_CERT_FILE"] == nil)
  local p_dir = assert(Policy.of(dir, { mode = "write", network = true, grants = {}, cert_file = certs }))
  assert((assert(p_dir.setup).set_env or {})["SSL_CERT_FILE"] == nil)
  local connected = assert(Policy.of(dir, { mode = "write", network = false, connect = { "example.com:443" },
    grants = {}, cert_file = cert }))
  assert((assert(connected.setup).set_env or {})["SSL_CERT_FILE"] == real)
  local p_kept, kept_why = Policy.of(dir, { mode = "write", network = true, grants = {}, cert_file = cert,
    kept_out = { certs } })
  assert(p_kept == nil and tostring(kept_why):find("keeps its sessions", 1, true) ~= nil, kept_why)
end

--- c is asked of the directory a file is made in.
local function test_a_file_is_made_only_where_its_directory_grants_c()
  local inside, outside = scratch(), scratch()
  assert(Fs.write(inside .. "/f.txt", "old"))
  -- A grant of the file alone lets it be changed, not made again beside a file of its own.
  local file: Sandbox.Policy = { grants = { { path = inside .. "/f.txt", letters = "rw" } } }
  assert(allows(file, inside .. "/f.txt", "rw") and not allows(file, inside .. "/f.txt", "wc"))
  local dir: Sandbox.Policy = { grants = { { path = inside, letters = "rwc" } } }
  assert(allows(dir, inside .. "/new.txt", "wc") and not allows(dir, outside .. "/new.txt", "wc"))
  -- A grant mapped from elsewhere grants nothing at the path it names outside the sandbox.
  local mapped: Sandbox.Policy = { grants = { { path = "/etc", letters = "r", from = inside } } }
  assert(not allows(mapped, "/etc/hostname", "r"))
  -- A policy that is none says so.
  local unmerged, why = allows({ grants = { { profile = "nosuch" } } }, inside, "r")
  assert(not unmerged and why:find("nosuch", 1, true) ~= nil, why)
end

--- The agent's own process is held around its tools' policy: what the
--- tools and its MCP servers have, what it keeps and reads, its API,
--- and nest, in a root of its own, marked held.
local function test_the_session_holds_what_its_tools_and_servers_have()
  if Sandbox.on_macos() then Test.skip("macOS holds no session: it has no nest") end
  local work = scratch()
  local kept = scratch()
  local served = scratch()
  local note = kept .. "/note.md"
  assert(Fs.write(note, "rules"))
  local tools = assert(Policy.of(work, { mode = "write", network = false, grants = {} }))
  local server: Sandbox.Policy = { grants = { { path = served, letters = "r" }, { connect = "mcp.test:443" },
    { credential = "SERVER_TOKEN", host = "held.test" } } }
  local p = assert(Policy.session(tools, { work = work, keeps = { kept }, reads = { note }, connect = { "api.test:443" },
    env = { "HOME" }, servers = { server } }))
  assert(allows(p, work .. "/a.txt", "rwc"))
  assert(allows(p, kept .. "/sessions.db", "rwc"))
  assert(allows(p, note, "r"))
  assert(allows(p, served .. "/x", "r"))
  assert(not allows(p, served .. "/x", "w"), "a server's read grant stays a read")
  local connect = table.concat(Sandbox.connects(p), " ")
  assert(connect:find("api.test:443", 1, true) and connect:find("mcp.test:443", 1, true) and
      connect:find("held.test:443", 1, true), connect)
  assert(#Sandbox.credentials(p) == 0, "the session is given the value, which the server is not")
  local calls = table.concat(Sandbox.calls(p), " ")
  for _, promise in ipairs({ "fork", "nest", "jit", "fattr" }) do
    assert(calls:find(promise, 1, true), promise .. " is not in " .. calls)
  end
  assert(p.isolate ~= nil and p.isolate[1] == "file")
  assert(assert(assert(p.setup).set_env)["COSMIC_AGENT_HELD"] == "1" and assert(p.setup).tmp == true)
  assert(Sandbox.env(p)[1] == "HOME")
end
