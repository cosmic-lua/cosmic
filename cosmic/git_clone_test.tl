--- cosmic.git's init, clone and switch: the repositories they make, read back, and what they refuse. The remote is a
--- carrier over a repository on disk. No git runs, and no network is reached.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/git", letters = "r" } } }

local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local URL <const> = "https://git.test/owner/repo.git"
local ANN <const>: Git.Person = { name = "Ann", email = "ann@example.com", time = 1700000000, tz = "+0000" }

--- Tells `refs` and brings every object of `oids` from `from`.
local class Disk is Git.Carrier
  from: Git.Repo
  told: Git.RemoteRefs
  oids: {string}

  function refs(self): (Git.RemoteRefs) | (nil, Failure)
    return self.told
  end

  function bring(self, _: Git.Wanted): (Git.Carried) | (nil, Failure)
    local objects: mut {Git.Carried.Item} = {}
    for _, oid in ipairs(self.oids) do
      local object = assert(self.from:read(oid))
      objects[#objects + 1] = { kind = object.kind, data = object.data }
    end
    return { objects = objects, cut = {}, uncut = {} }
  end

  function send(self, _: Git.Repo, _: {string}, _: Git.Update): (true) | (nil, Failure)
    return nil, Failure.new(self.told.head or "no push")
  end
end

--- Every object the commit `tip` of `repo` reaches.
local function reached(repo: Git.Repo, tip: string): {string}
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local function tree(oid: string)
    if seen[oid] == true then return end
    seen[oid] = true
    out[#out + 1] = oid
    for _, e in ipairs(assert(repo:tree(oid))) do
      if e.mode == "40000" then
        tree(e.oid)
      elseif seen[e.oid] == nil then
        seen[e.oid] = true
        out[#out + 1] = e.oid
      end
    end
  end
  for _, c in ipairs(assert(repo:log({ from = tip }))) do
    out[#out + 1] = c.oid
    tree(c.tree)
  end
  return out
end

local function options(from: Git.Repo, tip: string, branch?: string): Git.CloneOptions
  local refs = { ["refs/heads/main"] = tip, ["refs/heads/other"] = THIRD }
  local disk: Disk = { from = from, told = { refs = refs, head = "refs/heads/main" }, oids = reached(from, tip) }
  return { carrier = disk, timeout_ns = Clock.seconds(30), branch = branch }
end

--- An empty repository takes a first commit on the branch asked for, and leaves files that were there untracked.
local function test_init_makes_a_repository_a_commit_fits_in(tmp: string)
  GitFixture.put(tmp, "new/dir/a.txt", "a\n")
  local repo = assert(Git.init(tmp .. "/new/dir", "trunk"))
  assert(repo:head() == false and repo:head_ref() == "refs/heads/trunk")
  assert(assert(repo:status()).untracked[1] == "a.txt")
  assert(repo:add({ "a.txt" }))
  local oid = assert(repo:commit({ message = "First\n", author = ANN, committer = ANN }))
  assert(assert(Git.open(tmp .. "/new/dir")):head() == oid)
  local again, why = Git.init(tmp .. "/new/dir")
  assert(again == nil and tostring(why):find("holds a repository already", 1, true) ~= nil, tostring(why))
  for _, name in ipairs({ "-x", "a..b", "" }) do
    assert(Git.init(tmp .. "/bad", name) == nil, name)
  end
end

--- A clone has the remote's branches, its config names where it came from, and the branch asked for is checked out.
local function test_clone_checks_out_a_branch(tmp: string)
  local from = assert(Git.open(GitFixture.scratch(tmp, "from")))
  local repo = assert(Git.clone(URL, tmp .. "/one", options(from, THIRD)))
  assert(repo:head_ref() == "refs/heads/main" and repo:head() == THIRD)
  assert(repo:remote_url("origin") == URL)
  assert(repo:ref_value("refs/remotes/origin/other") == THIRD)
  assert(repo:ref_value("refs/remotes/origin/HEAD") == "ref: refs/remotes/origin/main")
  local other = assert(Git.clone(URL, tmp .. "/two", options(from, THIRD, "other")))
  assert(other:head_ref() == "refs/heads/other")
end

--- A clone into a directory that holds something, or of a branch the remote lacks, is refused and leaves what was there.
local function test_clone_refuses_and_leaves_nothing(tmp: string)
  local from = assert(Git.open(GitFixture.scratch(tmp, "from")))
  GitFixture.put(tmp, "full/a.txt", "a\n")
  local _, full = Git.clone(URL, tmp .. "/full", options(from, THIRD))
  assert(tostring(full):find("exists and is not empty", 1, true) ~= nil, tostring(full))
  assert(Git.clone(URL, tmp .. "/gone", options(from, THIRD, "gone")) == nil)
  assert(not assert(Fs.status(tmp .. "/gone")).exists)
  assert(Fs.mkdirs(tmp .. "/empty"))
  assert(Git.clone(URL, tmp .. "/empty", options(from, THIRD, "gone")) == nil)
  assert(#assert(Fs.list(tmp .. "/empty")) == 0)
end

--- Where the file system keeps neither links nor modes, a link is a file of its target's text and both are clean; the
--- file changed is a changed link, and stays a link in the next commit.
local function test_a_tree_with_no_links_and_no_modes(tmp: string)
  local root = tmp .. "/repo"
  GitFixture.empty(root)
  local target, script = GitFixture.loose(root, "blob", "a/target"), GitFixture.loose(root, "blob", "#!/bin/sh\n")
  local tip = GitFixture.loose_commit(root, { { "120000", "link", target }, { "100755", "run", script } })
  assert(Fs.write(root .. "/.git/config", "[core]\n\tfilemode = false\n\tsymlinks = false\n"))
  local repo = assert(Git.open(root))
  assert(repo:fast_forward(tip, ANN))
  assert(assert(sys.lstat(root .. "/link")).kind == "file")
  assert(Fs.read(root .. "/link") == "a/target")
  assert(Fs.chmod(root .. "/run", 420))
  assert(#assert(repo:status()).unstaged == 0)
  assert(Fs.write(root .. "/link", "b"))
  assert(assert(repo:status()).unstaged[1]!.kind == "modified")
  assert(repo:add({ "link", "run" }))
  local made = assert(repo:commit({ message = "m\n", author = ANN, committer = ANN }))
  local files = assert(repo:files(made))
  assert(files["link"]!.mode == "120000" and files["run"]!.mode == "100755")
end

--- `switch` moves the files, the index and HEAD, makes a branch the remote has, and refuses a changed worktree and a
--- branch that is nowhere.
local function test_switch_between_branches(tmp: string)
  local from = assert(Git.open(GitFixture.scratch(tmp, "from")))
  local repo = assert(Git.clone(URL, tmp .. "/repo", options(from, THIRD)))
  assert(repo:branch("topic", ANN))
  GitFixture.put(tmp .. "/repo", "topic.txt", "t\n")
  assert(repo:add({ "topic.txt" }))
  local tip = assert(repo:commit({ message = "T\n", author = ANN, committer = ANN }))
  assert(repo:switch("main", ANN))
  assert(repo:head() == THIRD and not assert(Fs.status(tmp .. "/repo/topic.txt")).exists)
  assert(repo:switch("topic", ANN))
  assert(repo:head() == tip and Fs.read(tmp .. "/repo/topic.txt") == "t\n")
  assert(#assert(repo:status()).unstaged == 0)
  assert(repo:switch("other", ANN))
  assert(repo:head_ref() == "refs/heads/other" and repo:ref_value("refs/heads/other") == THIRD)
  assert(Fs.write(tmp .. "/repo/a.txt", "changed\n"))
  local before = repo:head_ref()
  local _, nowhere = repo:switch("nowhere", ANN)
  assert(tostring(nowhere):find("no branch nowhere", 1, true) ~= nil, tostring(nowhere))
  local path = next(assert(repo:files("HEAD")))!
  assert(Fs.write(tmp .. "/repo/" .. path, "changed\n"))
  assert(repo:switch("topic", ANN) == nil)
  assert(repo:head_ref() == before)
end

--- A value set in a config file is read back as it was, quotes and all, and takes the place of the one before it.
local function test_set_config(tmp: string)
  local repo = assert(Git.init(tmp .. "/repo"))
  local file = repo.gitdir .. "/config"
  assert(Git.set_config(file, "user.name", "First"))
  assert(Git.set_config(file, "user.name", 'A "B" \\ #c'))
  assert(Git.set_config(file, "user.email", "a@example.com"))
  GitFixture.put(tmp .. "/repo", "a.txt", "a\n")
  repo = assert(Git.open(tmp .. "/repo"))
  assert(repo:add({ "a.txt" }))
  local made = assert(repo:commit({ message = "m\n" }))
  local author = assert(repo:commit_info(made)).author
  assert(author.name == 'A "B" \\ #c' and author.email == "a@example.com", author.name)
  assert(Git.set_config(file, "name", "x") == nil and Git.set_config(file, "user.name", "a\nb") == nil)
end
