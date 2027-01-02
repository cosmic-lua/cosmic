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

  function bring(self, wanted: Git.Wanted): (Git.Carried) | (nil, Failure)
    for _, oid in ipairs(self.oids) do
      local object = assert(self.from:read(oid))
      wanted.take(object.kind, object.data)
    end
    return { cut = {}, uncut = {} }
  end

  function holds(self, oid: string): (boolean) | (nil, Failure)
    return self.told.refs["refs/heads/main"] == oid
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
  -- A backslash that ends a comment does not carry it on: the next line is a section.
  local kept = "[user]\n\tname = a\n# C:\\\n[credential]\n\tname = keep\n"
  assert(Fs.write(tmp .. "/comment", kept))
  assert(Git.set_config(tmp .. "/comment", "user.name", "New"))
  assert(Fs.read(tmp .. "/comment") == kept .. '[user]\n\tname = "New"\n')
  assert(sys.symlink("nowhere", tmp .. "/dangling"))
  assert(Git.set_config(tmp .. "/dangling", "user.name", "New") == nil)
  assert(assert(sys.lstat(tmp .. "/dangling")).kind == "link")
  assert(Fs.write(tmp .. "/hand", "[user]\n\temail = a@example.com\n[core]\n\tpager = cat", 384))
  assert(sys.symlink("hand", tmp .. "/linked"))
  assert(Git.set_config(tmp .. "/linked", "user.name", "Ann"))
  assert(Git.set_config(tmp .. "/linked", "User.Email", "b@example.com"))
  assert(Fs.read(tmp .. "/hand") ==
      '[user]\n\tEmail = "b@example.com"\n[core]\n\tpager = cat\n[user]\n\tname = "Ann"\n')
  assert((assert(sys.lstat(tmp .. "/hand")).mode & 0x1FF) == 384 and assert(sys.lstat(tmp .. "/linked")).kind == "link")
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

--- A name git would read as a comment stays whole in the clone's config, and with a depth no ref names a branch that did
--- not come.
local function test_a_cut_clone_of_an_odd_name(tmp: string)
  local from = assert(Git.open(GitFixture.scratch(tmp, "from")))
  local disk: Disk = { from = from, oids = reached(from, THIRD),
    told = { refs = { ["refs/heads/main"] = THIRD, ["refs/heads/fix#12;x"] = THIRD, ["refs/heads/HEAD"] = THIRD },
      head = "refs/heads/main" } }
  local opts: Git.CloneOptions = { carrier = disk, timeout_ns = Clock.seconds(30), branch = "fix#12;x", depth = 1 }
  local repo = assert(Git.clone(URL, tmp .. "/repo", opts))
  local text = assert(Fs.read(repo.gitdir .. "/config"))
  assert(text:find('fetch = "+refs/heads/fix#12;x:refs/remotes/origin/fix#12;x"', 1, true) ~= nil, text)
  assert(repo:ref_value("refs/remotes/origin/HEAD") == false)
  local whole = assert(Git.clone(URL, tmp .. "/whole", { carrier = disk, timeout_ns = Clock.seconds(30) }))
  assert(whole:ref_value("refs/remotes/origin/HEAD") == "ref: refs/remotes/origin/main")
end

--- A repository with no commit gives an empty one that knows where it came from.
local function test_clone_of_an_empty_repository(tmp: string)
  local from = assert(Git.open(GitFixture.scratch(tmp, "from")))
  local disk: Disk = { from = from, told = { refs = {}, head = nil }, oids = {} }
  local repo = assert(Git.clone(URL, tmp .. "/repo", { carrier = disk, timeout_ns = Clock.seconds(30) }))
  assert(repo:head() == false and repo:remote_url("origin") == URL)
end

--- A switch that cannot make its branch, or whose branch another worktree is on, changes nothing.
local function test_switch_that_is_refused_changes_nothing(tmp: string)
  local from = assert(Git.open(GitFixture.scratch(tmp, "from")))
  local tip = assert(from:rev("HEAD"))
  local opts = options(from, tip)
  local repo = assert(Git.clone(URL, tmp .. "/repo", opts))
  assert(Fs.write(repo.gitdir .. "/refs/heads/feat", tip .. "\n"))
  assert(Fs.mkdirs(repo.gitdir .. "/refs/remotes/origin/feat"))
  assert(Fs.write(repo.gitdir .. "/refs/remotes/origin/feat/x", THIRD .. "\n"))
  local _, beside = repo:switch("feat/x", ANN)
  assert(tostring(beside):find("feat/x cannot be a branch beside feat", 1, true) ~= nil, tostring(beside))
  assert(repo:head_ref() == "refs/heads/main" and #assert(repo:status()).staged == 0)
  local other = assert(repo:worktree_add(tmp .. "/other", "HEAD"))
  assert(other:switch("feat", ANN))
  local _, taken = repo:switch("feat", ANN)
  assert(tostring(taken):find("another worktree", 1, true) ~= nil, tostring(taken))
  local _, main = other:switch("main", ANN)
  assert(tostring(main):find("another worktree", 1, true) ~= nil, tostring(main))
  local _, made = repo:branch("feat/z", ANN)
  assert(tostring(made):find("feat/z cannot be a branch beside feat", 1, true) ~= nil, tostring(made))
  assert(Fs.mkdirs(repo.gitdir .. "/refs/heads/other/a/b"))
  assert(repo:switch("other", ANN))
  assert(assert(Fs.read(repo.gitdir .. "/config")):find('[branch "other"]\n\tremote = origin', 1, true) ~= nil)
end

--- What git ends with a commit of its own is not ended with another.
local function test_commit_in_the_middle_of_a_merge(tmp: string)
  local repo = assert(Git.open(GitFixture.scratch(tmp, "repo")))
  assert(Fs.write(repo.gitdir .. "/MERGE_HEAD", THIRD .. "\n"))
  local _, why = repo:commit({ message = "m\n", author = ANN, committer = ANN, allow_empty = true })
  assert(tostring(why):find("in the middle of a merge", 1, true) ~= nil, tostring(why))
end
