--- The hold on the git repositories in a working directory, where no command is run: what runs in directories above and
--- below it settle, what is renamed aside and through what. It needs no nested sandbox, so macOS runs it too.

local agent_fixture = require("internal.build.agent_fixture")
local Fs = require("cosmic.fs")
local Policy = require("cosmic.agent.policy")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

local scratch = agent_fixture.scratch
local repository = agent_fixture.repository

--- What git took for a repository's own as the first live run in a directory began is kept on disk, beside the
--- lock: a run that ends without letting go (killed) leaves it, and the next run takes aside what its commands made
--- before it starts any; a run that starts while another is live holds to the first's.
local function test_a_killed_runs_repositories_are_taken_aside_at_the_next_start()
  local dir, locks = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/old/.git"))
  local killed = assert(Policy.hold_git(dir, locks))
  assert(#killed.left == 0)
  assert(Fs.mkdirs(dir .. "/planted/.git/hooks"))
  -- Killed: its lock goes with its process, and release_git never runs.
  assert(sys.close(killed.lock))
  local next_run = assert(Policy.hold_git(dir, locks))
  assert(#next_run.left == 1 and next_run.left[1]!:find("ended without letting go", 1, true) ~= nil,
    table.concat(next_run.left, "\n"))
  assert(Fs.status(dir .. "/planted/.git.refused")!.is_dir and not Fs.status(dir .. "/planted/.git")!.exists)
  assert(Fs.status(dir .. "/old/.git")!.is_dir)
  -- A run that starts while another is live holds to the first one's snapshot.
  assert(Fs.mkdirs(dir .. "/during/.git/hooks"))
  local later = assert(Policy.hold_git(dir, locks))
  -- What the live run's commands made so far is taken aside before the later run reads git's config.
  assert(#later.left == 1 and later.left[1]!:find("during/.git.refused", 1, true) ~= nil and
      later.left[1]!:find("still live", 1, true) ~= nil, table.concat(later.left, "\n"))
  assert(Fs.mkdirs(dir .. "/after/.git/hooks"))
  local said = Policy.release_git(later)
  assert(#said == 1 and said[1]!:find("after/.git.refused", 1, true) ~= nil, table.concat(said, "\n"))
  assert(#Policy.release_git(next_run) == 0)
  local kept, _ = Fs.list(locks)
  for _, name in ipairs(kept or {}) do
    assert(name:find("%.dirs$") == nil, "the last run removes the snapshot: " .. name)
  end
  -- One that cannot be renamed refuses the next run, and stays to be taken aside by a later one.
  if sys.geteuid() ~= 0 then
    local stuck = scratch()
    local first = assert(Policy.hold_git(stuck, locks))
    assert(Fs.mkdirs(stuck .. "/p/.git/hooks"))
    assert(sys.chmod(stuck .. "/p", 0x16d))
    assert(sys.close(first.lock))
    local refused, why = Policy.hold_git(stuck, locks)
    assert(refused == nil and tostring(why):find("could not be renamed", 1, true) ~= nil, why)
    assert(sys.chmod(stuck .. "/p", 0x1ed))
    local again = assert(Policy.hold_git(stuck, locks))
    assert(#again.left == 1 and Fs.status(stuck .. "/p/.git.refused")!.is_dir, table.concat(again.left, "\n"))
    assert(#Policy.release_git(again) == 0)
  end
  -- One that is not a snapshot refuses the run, rather than holding to nothing.
  local odd = scratch()
  assert(sys.close(assert(Policy.hold_git(odd, locks)).lock))
  for _, name in ipairs(assert(Fs.list(locks))) do
    if name:find("%.dirs$") ~= nil then assert(Fs.write(locks .. "/" .. name, "what\n")) end
  end
  local refused, why = Policy.hold_git(odd, locks)
  assert(refused == nil and tostring(why):find("not a whole snapshot", 1, true) ~= nil, why)
  -- So does one of an older format, one cut short, or one whose fields are not the snapshot's.
  local head <const> = '{"format":"cosmic agent git snapshot 4","id":"6161","root":"2f","root_identity":"61","own":"61",'
  local v3 <const> = head .. '"names":{},'
  for _, text in ipairs({ "cosmic agent git snapshot 1\nd\ta%25b\tdir 1:2\n", v3,
      v3 .. '"git_dirs":{"61":1},"closed":[]}\n', v3 .. '"git_dirs":{"zz":"6469"},"closed":[]}\n',
      v3 .. '"git_dirs":{"61":"dir 1:2"},"closed":[]}\n', v3 .. '"git_dirs":{"6A":"6469"},"closed":[]}\n',
      v3 .. '"git_dirs":{"61":null},"closed":[]}\n', v3 .. '"git_dirs":{},"closed":["61",null,"62"]}\n',
      '{"format":"cosmic agent git snapshot 3","names":{},"git_dirs":{},"closed":[]}\n',
      head .. '"git_dirs":{},"closed":[]}\n',
      (head:gsub('"root":"2f",', "")) .. '"names":{},"git_dirs":{},"closed":[]}\n',
      (head:gsub("6161", "2e2f")) .. '"names":{},"git_dirs":{},"closed":[]}\n',
      head .. '"names":{"61":1},"git_dirs":{},"closed":[]}\n',
      v3 .. '"git_dirs":{},"closed":[1]}\n', v3 .. '"git_dirs":[],"closed":[]}\n' }) do
    for _, name in ipairs(assert(Fs.list(locks))) do
      if name:find("%.dirs$") ~= nil then assert(Fs.write(locks .. "/" .. name, text)) end
    end
    refused, why = Policy.hold_git(odd, locks)
    assert(refused == nil and tostring(why):find("not a whole snapshot", 1, true) ~= nil, text .. ": " .. tostring(why))
  end
  -- It refuses a run in a directory below too, and one elsewhere is told of it.
  assert(Fs.mkdirs(odd .. "/sub"))
  refused, why = Policy.hold_git(odd .. "/sub", locks)
  assert(refused == nil and tostring(why):find("not a whole snapshot", 1, true) ~= nil, why)
  local elsewhere = assert(Policy.hold_git(scratch(), locks))
  assert(#elsewhere.left == 1 and elsewhere.left[1]!:find("not a whole snapshot", 1, true) ~= nil,
    table.concat(elsewhere.left, "\n"))
  assert(#Policy.release_git(elsewhere) == 0)
  for _, name in ipairs(assert(Fs.list(locks))) do
    if name:find("%.dirs$") ~= nil then assert(Fs.remove(locks .. "/" .. name)) end
  end
end

--- A repository whose path is not UTF-8 is kept as any other: a killed run's snapshot of it reads back, so the next
--- run takes it for one that was there, not one a command made.
local function test_a_killed_runs_paths_are_kept_by_their_bytes()
  local locks, bytes, away = scratch(), scratch(), scratch()
  local made, made_why = Fs.mkdirs(bytes .. "/a\xff\n%/.git")
  if not made and Sandbox.on_macos() then
    Test.skip("a file system whose names may be other than UTF-8")
  end
  assert(made, tostring(made_why))
  -- So is a `.git` link whose target, part of its identity, is not UTF-8.
  assert(Fs.mkdirs(bytes .. "/linked"))
  assert(Fs.mkdirs(away .. "/repo\xff/hooks"))
  assert(sys.symlink(away .. "/repo\xff", bytes .. "/linked/.git"))
  assert(sys.close(assert(Policy.hold_git(bytes, locks)).lock))
  local again = assert(Policy.hold_git(bytes, locks))
  assert(#again.left == 0, table.concat(again.left, "\n"))
  assert(Fs.status(bytes .. "/a\xff\n%/.git")!.is_dir)
  assert(#Policy.release_git(again) == 0)
end

--- A run takes up the snapshot a killed run in a directory above or below left: what that run's commands made is taken
--- aside, not taken for one that was there, and a working directory that is itself one refuses the run. So is what the
--- commands of a run still live above made.
local function test_a_run_takes_up_what_one_above_or_below_left()
  local dir, locks = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/sub/kept/.git"))
  local function kill(at: string)
    assert(sys.close(assert(Policy.hold_git(at, locks)).lock))
  end
  local function there(path: string): boolean
    local st, _ = sys.lstat(dir .. "/" .. path)
    return st ~= nil
  end
  kill(dir)
  assert(Fs.mkdirs(dir .. "/sub/planted/.git/hooks"))
  assert(Fs.mkdirs(dir .. "/beside/.git/hooks"))
  local below = assert(Policy.hold_git(dir .. "/sub", locks))
  assert(#below.left == 1 and there("sub/planted/.git.refused"), table.concat(below.left, "\n"))
  assert(there("sub/kept/.git") and not there("sub/planted/.git") and there("beside/.git"))
  assert(#Policy.release_git(below) == 0)
  -- What the person puts back stays, for a run there or above; what lies beside waited for one above.
  assert(Fs.rename(dir .. "/sub/planted/.git.refused", dir .. "/sub/planted/.git"))
  local again = assert(Policy.hold_git(dir .. "/sub", locks))
  assert(#again.left == 0 and #Policy.release_git(again) == 0 and there("sub/planted/.git"))
  again = assert(Policy.hold_git(dir, locks))
  assert(#again.left == 1 and there("beside/.git.refused") and there("sub/planted/.git"), table.concat(again.left, "\n"))
  assert(#Policy.release_git(again) == 0)
  -- One below, killed, then a run above it.
  kill(dir .. "/sub")
  assert(Fs.mkdirs(dir .. "/sub/again/.git/hooks"))
  local above = assert(Policy.hold_git(dir, locks))
  assert(#above.left == 1 and there("sub/again/.git.refused"), table.concat(above.left, "\n"))
  -- The run above is live: what its commands made is not the run below's to take for the person's.
  assert(Fs.mkdirs(dir .. "/live/.git/hooks"))
  local refused, why = Policy.hold_git(dir .. "/live", locks)
  assert(refused == nil and tostring(why):find("rename it back", 1, true) ~= nil and there("live/.git.refused"), why)
  local other = assert(Policy.hold_git(dir .. "/sub", locks))
  assert(#other.left == 0, table.concat(other.left, "\n"))
  assert(#Policy.release_git(other) == 0 and #Policy.release_git(above) == 0)
  -- A repository between the two directories is found by git run in the lower.
  assert(Fs.mkdirs(dir .. "/bare"))
  kill(dir)
  assert(Fs.mkdirs(dir .. "/mid/low"))
  assert(Fs.mkdirs(dir .. "/mid/.git/hooks"))
  assert(Fs.mkdirs(dir .. "/mid/by/.git/hooks"))
  refused, why = Policy.hold_git(dir .. "/mid/low", locks)
  assert(refused == nil and tostring(why):find("rename it back", 1, true) ~= nil and there("mid/.git.refused"), why)
  assert(there("mid/by/.git"))
  -- A bare one too.
  kill(dir .. "/bare")
  for _, name in ipairs({ "objects", "refs", "low" }) do
    assert(Fs.mkdirs(dir .. "/bare/in/" .. name))
  end
  assert(Fs.write(dir .. "/bare/in/HEAD", "x"))
  refused, why = Policy.hold_git(dir .. "/bare/in/low", locks)
  assert(refused == nil and tostring(why):find("rename it back", 1, true) ~= nil and there("bare/in/HEAD.refused"), why)
  assert(Fs.rename(dir .. "/bare/in/HEAD.refused", dir .. "/bare/in/HEAD"))
  local inner = assert(Policy.hold_git(dir .. "/bare/in/low", locks))
  assert(#inner.left == 0 and #Policy.release_git(inner) == 0 and there("bare/in/HEAD"))
  assert(#Policy.release_git((assert(Policy.hold_git(dir .. "/bare", locks)))) == 0 and there("bare/in/HEAD"))
  assert(Fs.rename(dir .. "/mid/.git.refused", dir .. "/mid/.git"))
  local low = assert(Policy.hold_git(dir .. "/mid/low", locks))
  assert(#low.left == 0 and #Policy.release_git(low) == 0 and there("mid/.git"))
  again = assert(Policy.hold_git(dir, locks))
  assert(#again.left == 1 and there("mid/by/.git.refused") and there("mid/.git"), table.concat(again.left, "\n"))
  assert(#Policy.release_git(again) == 0)
  -- A directory made anew, or a link in its place, is not the one the run was in: that is said, once, and nothing there
  -- is touched.
  for _, linked in ipairs({ false, true }) do
    kill(dir .. "/sub")
    assert(Fs.rename(dir .. "/sub", dir .. "/gone" .. tostring(linked)))
    local mine = dir .. "/sub"
    if linked then
      mine = scratch()
      assert(sys.symlink(mine, dir .. "/sub"))
    end
    assert(Fs.mkdirs(mine .. "/mine/.git/hooks"))
    local anew = assert(Policy.hold_git(dir, locks))
    assert(#anew.left == 1 and anew.left[1]!:find("made anew", 1, true) ~= nil, table.concat(anew.left, "\n"))
    assert(assert(Fs.status(mine .. "/mine/.git")).is_dir and #Policy.release_git(anew) == 0)
    if linked then assert(Fs.remove(dir .. "/sub")) end
  end
  assert(Fs.mkdirs(dir .. "/sub"))
  -- A sibling's name that begins with the same text is neither.
  kill(dir .. "/sub")
  assert(Fs.mkdirs(dir .. "/sub/third/.git/hooks"))
  assert(Fs.mkdirs(dir .. "/sub2"))
  local sibling = assert(Policy.hold_git(dir .. "/sub2", locks))
  assert(#sibling.left == 0 and there("sub/third/.git"), table.concat(sibling.left, "\n"))
  assert(#Policy.release_git(sibling) == 0)
end

--- What a command may do to keep a repository from being found or put aside: another name of HEAD in other letters
--- beside it, a HEAD.refused in the way, a repository in its .git; and a nested .git file that was there, whose gitdir
--- it makes, keeps its name until the run's end.
local function test_a_command_cannot_hide_what_it_plants()
  local dir, locks = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/wt"))
  assert(Fs.write(dir .. "/wt/.git", "gitdir: ../store\n"))
  local held = assert(Policy.hold_git(dir, locks))
  local sweep = Policy.sweeper(dir, locks)
  for i = 1, 12 do
    local at = dir .. "/evil" .. tostring(i)
    for _, name in ipairs({ "objects", "refs", "head", "heaD", "Head" }) do
      assert(Fs.mkdirs(at .. "/" .. name))
    end
    if not assert(Fs.status(at .. "/HEAD")).exists then
      assert(Fs.write(at .. "/HEAD", "ref: refs/heads/x\n"))
    end
  end
  assert(Fs.mkdirs(dir .. "/p/.git/HEAD.refused"))
  assert(Fs.write(dir .. "/p/.git/HEAD", "x"))
  for _, name in ipairs({ "objects", "refs" }) do
    assert(Fs.mkdirs(dir .. "/p/.git/modules/m/" .. name))
    assert(Fs.mkdirs(dir .. "/store/" .. name))
  end
  assert(Fs.write(dir .. "/p/.git/modules/m/HEAD", "x"))
  assert(Fs.write(dir .. "/store/HEAD", "x"))
  for _, at in ipairs({ "/n/.git/.git/.git", "/n/.git/.git/x/.git/modules/m" }) do
    for _, name in ipairs({ "objects", "refs" }) do
      assert(Fs.mkdirs(dir .. at .. "/" .. name))
    end
    assert(Fs.write(dir .. at .. "/HEAD", "x"))
  end
  local said = table.concat(sweep(), "\n")
  local left = Policy.git_dirs(dir).found
  assert(#left == 1 and left[1] == "wt/.git", table.concat(left, "\n"))
  for i = 1, 12 do
    local st, _ = sys.lstat(dir .. "/evil" .. tostring(i) .. "/HEAD")
    assert(st == nil or st.kind == "dir", said)
  end
  local put = dir .. "/p/.git.refused/"
  assert(assert(Fs.status(put .. "HEAD.refused-2")).exists and not assert(Fs.status(put .. "HEAD")).exists, said)
  assert(assert(Fs.status(put .. "modules/m/HEAD.refused")).exists, said)
  assert(#sweep() == 0 and assert(Fs.status(dir .. "/wt/.git")).exists)
  local lines = table.concat(Policy.release_git(held), "\n")
  assert(assert(Fs.status(dir .. "/wt/.git.refused")).exists, lines)
end

--- A run holds the name .git in a directory that has none with an empty one, which a run above does not take for a
--- repository; a .git a command makes once the one held was moved away is taken aside.
local function test_a_run_above_leaves_the_empty_dot_git_of_one_below()
  local dir, locks = scratch(), scratch()
  assert(Fs.mkdirs(dir .. "/sub"))
  local above = assert(Policy.hold_git(dir, locks))
  local below = assert(Policy.hold_git(dir .. "/sub", locks))
  assert(#Policy.sweeper(dir, locks)() == 0)
  local second = assert(Policy.hold_git(dir .. "/sub", locks))
  assert(#second.left == 0 and #Policy.release_git(second) == 0 and #Policy.release_git(above) == 0)
  assert(assert(Fs.status(dir .. "/sub/.git")).is_dir)
  local sweep = Policy.sweeper(dir .. "/sub", locks)
  local function swap()
    assert(Fs.rename(dir .. "/sub/.git", assert(Fs.mkdtemp("moved-")) .. "/git"))
    assert(Fs.mkdirs(dir .. "/sub/.git/hooks"))
  end
  swap()
  local refused, why = Policy.hold_git(dir .. "/sub", locks)
  assert(refused == nil and tostring(why):find("end that run first", 1, true) ~= nil, why)
  assert(#sweep() == 1 and assert(Fs.status(dir .. "/sub/.git.refused")).is_dir)
  assert(Fs.mkdirs(dir .. "/sub/.git/hooks"))
  local said = Policy.release_git(below)
  assert(#said == 1 and assert(Fs.status(dir .. "/sub/.git.refused-2")).is_dir, table.concat(said, "\n"))
end

--- What is renamed aside is reached through no link, so one swapped in on the way moves nothing it leads to.
local function test_nothing_is_put_aside_through_a_link()
  local dir, away = scratch(), scratch()
  assert(Fs.mkdirs(away .. "/mine/.git"))
  assert(sys.symlink(away .. "/mine", dir .. "/x"))
  local to, why = Policy.put_aside(assert(Fs.absolute(dir)) .. "/x/.git")
  assert(to == nil and tostring(why) ~= "" and assert(Fs.status(away .. "/mine/.git")).is_dir, why)
  -- A link longer than one with more before it may be.
  local long = ("d/"):rep(if Sandbox.on_macos() then 511 else 2045 end)
  assert(sys.symlink(long, dir .. "/long"))
  local put = assert(Policy.put_aside(assert(Fs.absolute(dir)) .. "/long", true))
  assert(assert(sys.readlink(put)):sub(1, 10) == "refused:d/")
end

--- A file system that folds case (macOS's) finds the hooks directory by a config's other spelling of the working
--- directory: it is held by its own name.
local function test_a_hooks_path_in_other_letters_is_held()
  local dir, locks = scratch() .. "/Work", scratch()
  assert(Fs.mkdirs(dir .. "/tools/hooks"))
  local other = Fs.dirname(dir) .. "/wORK"
  if not assert(Fs.status(other)).exists then
    Test.skip("a file system that tells letter case apart")
  end
  repository(dir, "[core]\n\thooksPath = " .. other .. "/TOOLS/hooks\n[include]\n\tpath = " .. other .. "/late.inc\n")
  local held = assert(Policy.hold_git(dir, locks))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local held_there, _ = Sandbox.permits(p, assert(Fs.absolute(dir)) .. "/tools/hooks/pre-commit", "create")
  assert(held_there == nil)
  assert(Fs.write(dir .. "/late.inc", "x"))
  local said = table.concat(Policy.release_git(held), "\n")
  assert(said:find("late.inc.refused", 1, true) ~= nil, said)
end
