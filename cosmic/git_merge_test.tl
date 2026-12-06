--- cosmic.git's `merge` and `rebase`: the worktree, the index and the
--- branch after a clean merge, and that a refusal changes nothing. The
--- tests run no git and reach no network.

local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" } }

local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }
local THEM <const>: Git.Person = { name = "Other", email = "other@example.com", time = 1767225800, tz = "+0000" }

--- A change of one file: its new text, nil where it goes.
local record Change
  path: string
  text?: string
end

--- An empty repository at `root` whose HEAD names `main`.
local function empty(root: string)
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" ..
      "[user]\n\tname = Test\n\temail = test@example.com\n"))
end

--- Commits `changes` in `repo`, by `who`, and returns the commit.
local function commit(repo: Git.Repo, changes: {Change}, message: string, who: Git.Person): string
  local paths: mut {string} = {}
  for _, c in ipairs(changes) do
    local path = repo.worktree .. "/" .. c.path
    if c.text ~= nil then
      assert(Fs.mkdirs(Fs.dirname(path)))
      assert(Fs.write(path, c.text))
    else
      assert(Fs.remove(path))
    end
    paths[#paths + 1] = c.path
  end
  assert(repo:add(paths))
  return assert(repo:commit({ message = message, author = who, committer = who }))
end

local record Scene
  root: string
  repo: Git.Repo
  base: string
  ours: {string}
  theirs: {string}
end

--- A repository at `tmp`/mine whose main holds the commit of `base`, then
--- one of each of `ours`; and the commits of `theirs`, each on the last,
--- in a repository at `tmp`/theirs whose objects `mine` has too.
local function scene(tmp: string, base: {Change}, ours: {{Change}}, theirs: {{Change}}): Scene
  local other = tmp .. "/theirs"
  empty(other)
  local source = assert(Git.open(other))
  local base_oid = commit(source, base, "base", WHO)
  local theirs_oids: mut {string} = {}
  for i, changes in ipairs(theirs) do
    theirs_oids[#theirs_oids + 1] = commit(source, changes, "theirs " .. tostring(i), THEM)
  end
  local root = tmp .. "/mine"
  empty(root)
  local repo = assert(Git.open(root))
  assert(repo:index_pack((assert(source:pack({ theirs_oids[#theirs_oids] or base_oid }, {})))))
  assert(repo:fast_forward(base_oid, WHO) == base_oid)
  local ours_oids: mut {string} = {}
  for i, changes in ipairs(ours) do
    ours_oids[#ours_oids + 1] = commit(repo, changes, "ours " .. tostring(i), WHO)
  end
  return { root = root, repo = repo, base = base_oid, ours = ours_oids, theirs = theirs_oids }
end

local function read(root: string, path: string): string?
  local text = Fs.read(root .. "/" .. path)
  return text
end

--- The index and the worktree agree with HEAD.
local function clean(repo: Git.Repo)
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0 and #st.unmerged == 0,
    "staged " .. tostring(#st.staged) .. ", unstaged " .. tostring(#st.unstaged))
end

local function test_merge_of_disjoint_files_is_a_commit_of_both(tmp: string)
  local s = scene(tmp, { { path = "a.txt", text = "a\n" }, { path = "b.txt", text = "b\n" } },
    { { { path = "a.txt", text = "a2\n" } } },
    { { { path = "b.txt", text = "b2\n" }, { path = "dir/c.txt", text = "c\n" } } })
  local oid, result = assert(s.repo:merge(s.theirs[1]!, WHO))
  assert(result == "merge", result)
  assert(s.repo:head() == oid)
  local c = assert(s.repo:commit_info(oid))
  assert(#c.parents == 2 and c.parents[1] == s.ours[1] and c.parents[2] == s.theirs[1])
  assert(read(s.root, "a.txt") == "a2\n" and read(s.root, "b.txt") == "b2\n" and read(s.root, "dir/c.txt") == "c\n")
  clean(s.repo)
  local files = assert(s.repo:files("HEAD"))
  assert(files["dir/c.txt"] ~= nil)
end

local function test_merge_of_one_file_edited_in_different_places(tmp: string)
  local base = "1\n2\n3\n4\n5\n6\n7\n8\n"
  local s = scene(tmp, { { path = "f.txt", text = base } },
    { { { path = "f.txt", text = "one\n2\n3\n4\n5\n6\n7\n8\n" } } },
    { { { path = "f.txt", text = "1\n2\n3\n4\n5\n6\n7\neight\n" } } })
  local _, result = assert(s.repo:merge(s.theirs[1]!, WHO))
  assert(result == "merge")
  assert(read(s.root, "f.txt") == "one\n2\n3\n4\n5\n6\n7\neight\n")
  clean(s.repo)
end

local function test_merge_takes_deletions_and_additions(tmp: string)
  local s = scene(tmp, { { path = "gone.txt", text = "x\n" }, { path = "keep.txt", text = "k\n" } },
    { { { path = "mine.txt", text = "m\n" } } },
    { { { path = "gone.txt" }, { path = "new/t.txt", text = "t\n" } } })
  assert(s.repo:merge(s.theirs[1]!, WHO))
  assert(read(s.root, "gone.txt") == nil and read(s.root, "new/t.txt") == "t\n" and read(s.root, "mine.txt") == "m\n")
  clean(s.repo)
end

local function test_merge_conflict_is_refused_and_changes_nothing(tmp: string)
  local s = scene(tmp, { { path = "f.txt", text = "1\n2\n3\n" }, { path = "ok.txt", text = "o\n" } },
    { { { path = "f.txt", text = "1\ntwo\n3\n" }, { path = "ok.txt", text = "mine\n" } } },
    { { { path = "f.txt", text = "1\ndeux\n3\n" }, { path = "ok.txt", text = "o\n" }, { path = "new.txt", text = "n\n" } } })
  local got, why = s.repo:merge(s.theirs[1]!, WHO)
  assert(got == nil and tostring(why):find("conflicts in f.txt", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("ok.txt", 1, true) == nil, tostring(why))
  assert(s.repo:head() == s.ours[1])
  assert(read(s.root, "f.txt") == "1\ntwo\n3\n" and read(s.root, "ok.txt") == "mine\n" and read(s.root, "new.txt") == nil)
  clean(s.repo)
end

local function test_merge_with_a_changed_tracked_file_is_refused(tmp: string)
  local s = scene(tmp, { { path = "a.txt", text = "a\n" }, { path = "b.txt", text = "b\n" } },
    { { { path = "a.txt", text = "a2\n" } } }, { { { path = "b.txt", text = "b2\n" } } })
  assert(Fs.write(s.root .. "/a.txt", "dirty\n"))
  local got, why = s.repo:merge(s.theirs[1]!, WHO)
  assert(got == nil and tostring(why):find("changes to tracked files", 1, true) ~= nil, tostring(why))
  assert(s.repo:head() == s.ours[1] and read(s.root, "a.txt") == "dirty\n" and read(s.root, "b.txt") == "b\n")
  got, why = s.repo:rebase(s.theirs[1]!, WHO)
  assert(got == nil and tostring(why):find("changes to tracked files", 1, true) ~= nil, tostring(why))
end

local function test_merge_fast_forwards_and_knows_when_it_is_up_to_date(tmp: string)
  local s = scene(tmp, { { path = "a.txt", text = "a\n" } }, {}, { { { path = "a.txt", text = "a2\n" } } })
  local oid, result = assert(s.repo:merge(s.theirs[1]!, WHO))
  assert(result == "fast-forward" and oid == s.theirs[1] and s.repo:head() == oid)
  assert(read(s.root, "a.txt") == "a2\n")
  local again, how = assert(s.repo:merge(s.base, WHO))
  assert(how == "up to date" and again == oid)
  again, how = assert(s.repo:rebase(s.base, WHO))
  assert(how == "up to date" and again == oid)
  clean(s.repo)
end

local function test_rebase_replays_two_commits(tmp: string)
  local s = scene(tmp, { { path = "a.txt", text = "a\n" }, { path = "b.txt", text = "b\n" } },
    { { { path = "a.txt", text = "a2\n" } }, { { path = "c.txt", text = "c\n" } } },
    { { { path = "b.txt", text = "b2\n" } } })
  local oid, result = assert(s.repo:rebase(s.theirs[1]!, WHO))
  assert(result == "rebase", result)
  assert(s.repo:head() == oid)
  local log = assert(s.repo:log({ limit = 5 }))
  assert(#log == 4, tostring(#log))
  assert(log[1]!.message == "ours 2\n" and log[2]!.message == "ours 1\n" and log[3]!.message == "theirs 1\n")
  assert(log[1]!.parents[1] == log[2]!.oid and log[2]!.parents[1] == s.theirs[1] and #log[1]!.parents == 1)
  assert(log[1]!.author.name == "Test" and log[1]!.oid ~= s.ours[2])
  assert(read(s.root, "a.txt") == "a2\n" and read(s.root, "b.txt") == "b2\n" and read(s.root, "c.txt") == "c\n")
  clean(s.repo)
end

local function test_rebase_conflict_is_refused_and_changes_nothing(tmp: string)
  local s = scene(tmp, { { path = "f.txt", text = "1\n2\n3\n" } },
    { { { path = "x.txt", text = "x\n" } }, { { path = "f.txt", text = "1\ntwo\n3\n" } } },
    { { { path = "f.txt", text = "1\ndeux\n3\n" } } })
  local got, why = s.repo:rebase(s.theirs[1]!, WHO)
  assert(got == nil and tostring(why):find("ours 2", 1, true) ~= nil and tostring(why):find("f.txt", 1, true) ~= nil,
    tostring(why))
  assert(s.repo:head() == s.ours[2])
  assert(read(s.root, "f.txt") == "1\ntwo\n3\n" and read(s.root, "x.txt") == "x\n")
  clean(s.repo)
end
