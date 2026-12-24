--- Worked examples for [`cosmic.git`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Fs = require("cosmic.fs")
local Git = require("cosmic.git")

local record Example
end

--- Who commits, and when, given here so the examples need no `user.name` of
--- the host. A program leaves it out: `commit` takes `user.name` and
--- `user.email`, as git does.
local ADA <const>: Git.Person = { name = "Ada", email = "ada@example.com", time = 1767225600, tz = "+0000" }

--- A new repository under `root`, enough for [`Git.open`]: the
--- module has no call that makes one, so a program runs `git init`. The `true`
--- keeps GIT_DIR, which a git hook sets, from naming another repository.
local function init(root: string): Git.Repo
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  return assert(Git.open(root, { plain = true }))
end

--- Commits `text` as the file `path`.
local function save(repo: Git.Repo, root: string, path: string, text: string, message: string): string
  assert(Fs.write(root .. "/" .. path, text))
  assert(repo:add({ path }))
  return assert(repo:commit({ message = message, author = ADA, committer = ADA }))
end

--- Files staged and committed, then read back from the history: the
--- newest commit first, and a file as an older commit holds it.
function Example.commit()
  local tmp = assert(Fs.mkdtemp("cosmic-git-example-"))
  local repo = init(tmp)
  save(repo, tmp, "notes.txt", "one\n", "Start the notes")
  local second = save(repo, tmp, "notes.txt", "one\ntwo\n", "Add a line")
  local log = assert(repo:log({ limit = 10 }))
  for _, commit in ipairs(log) do
    print(commit.oid:sub(1, 7), commit.author.name, (commit.message:gsub("\n.*", "")))
  end
  assert(#log == 2 and assert(log[1]).oid == second and assert(log[2]).message == "Start the notes\n")
  local held = assert(assert(repo:files("HEAD~1"))["notes.txt"])
  assert(assert(repo:read(held.oid)).data == "one\n")
  assert(Fs.remove_tree(tmp))
end

--- What a commit would take, and what it would leave out: a file changed
--- since it was staged, and one never staged.
function Example.status()
  local tmp = assert(Fs.mkdtemp("cosmic-git-example-"))
  local repo = init(tmp)
  save(repo, tmp, "notes.txt", "one\n", "Start the notes")
  assert(Fs.write(tmp .. "/notes.txt", "one\ntwo\n"))
  assert(Fs.write(tmp .. "/draft.txt", "not yet\n"))
  local status = assert(repo:status())
  print(status.branch, #status.staged, #status.unstaged, status.untracked[1]) -- main  0  1  draft.txt
  assert(status.branch == "main" and #status.staged == 0)
  local changed = assert(status.unstaged[1])
  assert(#status.unstaged == 1 and changed.path == "notes.txt" and changed.kind == "modified")
  assert(#status.untracked == 1 and status.untracked[1] == "draft.txt")
  local diff = assert(repo:diff({ "notes.txt" }))
  print(diff)
  assert(diff:find("\n+two\n", 1, true) ~= nil)
  assert(Fs.remove_tree(tmp))
end

--- A branch made and committed to, and a commit made beside it in a second
--- worktree merged into it. That worktree is on no branch, so the commit is
--- merged by its id. Sides that changed the same line conflict: the merge is
--- refused, naming the file, and changes nothing.
function Example.merge()
  local root = assert(Fs.mkdtemp("cosmic-git-example-"))
  local tmp, other = root .. "/topic", root .. "/beside"
  local repo = init(tmp)
  local base = save(repo, tmp, "a.txt", "one\n", "Start")
  assert(repo:branch("topic", ADA))
  save(repo, tmp, "b.txt", "topic\n", "Add b")
  local beside = assert(repo:worktree_add(other, base))
  local ahead = save(beside, other, "a.txt", "one\ntwo\n", "Add a line")
  local _, did = assert(repo:merge(ahead, ADA))
  print(did) -- merge
  assert(did == "merge" and assert(Fs.read(tmp .. "/a.txt")) == "one\ntwo\n")
  assert(assert(Fs.read(tmp .. "/b.txt")) == "topic\n")

  local head = save(repo, tmp, "a.txt", "one\nTWO\n", "Shout")
  local clash = save(beside, other, "a.txt", "one\n2\n", "Count")
  local merged, why = repo:merge(clash, ADA)
  print(merged, why)
  assert(merged == nil and tostring(why):find("a.txt", 1, true) ~= nil)
  assert(repo:head() == head and assert(Fs.read(tmp .. "/a.txt")) == "one\nTWO\n")
  assert(Fs.remove_tree(root))
end

return Example
