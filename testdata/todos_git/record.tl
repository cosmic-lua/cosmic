--- Records what the system's git prints, for internal/build/todos_git_test.tl to replay, into this directory's scenarios:
---
---     bin/cosmic - < testdata/todos_git/record.tl
---
--- Each scenario is a repository built with fixed names and dates, so a run records the same hashes again. Each step it
--- records holds what `cosmic todos` asks of git at that HEAD:
---
--- - `head`: `git rev-parse --verify -q HEAD`
--- - `ancestors`: `git rev-list HEAD`, from which the replay decides `merge-base --is-ancestor`
--- - `diff-<old>`: `git diff --name-only --no-renames --relative <old> HEAD --`
--- - `<file>.blame`: `git blame --line-porcelain -L <n>,<n>... [--ignore-revs-file F] -- <file>` (a "/" in the file's
---   name is "_")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local OUT <const> = "testdata/todos_git"

local program = assert(Proc.find("git"), "no git on PATH")
local work = assert(Fs.mkdtemp("todos-record-"))
local tick = 1767225600

--- Runs git in `root` with no user or system config, and returns what it printed.
local function git(root: string, ...: string): string
  local date = tostring(tick) .. " +0000"
  local result = assert(Child.run({ program, "-C", root, "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", ... }, {
    stdout = "capture", timeout_ns = Clock.seconds(30),
    env = { PATH = Env.get("PATH") or "/usr/bin:/bin", HOME = work, LC_ALL = "C", GIT_CONFIG_GLOBAL = "/dev/null",
      GIT_CONFIG_SYSTEM = "/dev/null", GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@example.com", GIT_COMMITTER_NAME = "t",
      GIT_COMMITTER_EMAIL = "t@example.com", GIT_AUTHOR_DATE = date, GIT_COMMITTER_DATE = date } }))
  assert(result.ok, "git " .. table.concat({ ... }, " ") .. " failed")
  return result.stdout or ""
end

--- Commits everything in `repo` one minute after the last commit, and returns the hash of the commit.
local function commit(repo: string, message: string, ...: string): string
  tick = tick + 60
  local _ = git(repo, "add", "-A")
  _ = git(repo, "commit", "-q", "-m", message, ...)
  return String.trim(git(repo, "rev-parse", "HEAD"))
end

--- What a step records beside the blame of its files.
local record Step
  --- The heads recorded before it, each diffed against its own.
  earlier?: {string}
  --- The file of commits that blame passes over.
  ignore?: string
  --- The lines blamed, as the verb asks for one range a TODO: line 1 by default.
  lines?: {integer}
end

--- Records what git prints for `files` of the tree at `root` (a repository, a directory in it or a worktree of it).
local function capture(name: string, root: string, files: {string}, step?: Step)
  local to = OUT .. "/" .. name
  local how: Step = step or {}
  assert(Fs.mkdirs(to))
  assert(Fs.write(to .. "/head", git(root, "rev-parse", "--verify", "-q", "HEAD")))
  assert(Fs.write(to .. "/ancestors", git(root, "rev-list", "HEAD")))
  for _, old in ipairs(how.earlier or {}) do
    assert(Fs.write(to .. "/diff-" .. old, git(root, "diff", "--name-only", "--no-renames", "--relative", old, "HEAD", "--")))
  end
  local options: mut {string} = {}
  if how.ignore ~= nil then
    options[#options + 1] = "--ignore-revs-file"
    options[#options + 1] = how.ignore
  end
  for _, line in ipairs(how.lines or { 1 }) do
    options[#options + 1] = "-L"
    options[#options + 1] = ("%d,%d"):format(line, line)
  end
  options[#options + 1] = "--"
  for _, file in ipairs(files) do
    options[#options + 1] = file
    assert(Fs.write(to .. "/" .. file:gsub("/", "_") .. ".blame", git(root, "blame", "--line-porcelain", table.unpack(options))))
    options[#options] = nil
  end
end

--- Makes an empty repository for the scenario `name`, and returns its path.
local function repository(name: string): string
  local repo = work .. "/" .. name
  assert(Fs.mkdirs(repo))
  local _ = git(repo, "init", "-q")
  return repo
end

--- carries: blame moves on across commits that leave a file alone, and is made again for one they touch and for every
--- file after an amended commit.
local function carries()
  local repo, files = repository("carries"), { "a.tl", "b.tl" }
  assert(Fs.write(repo .. "/a.tl", "-- TODO: first\n"))
  assert(Fs.write(repo .. "/b.tl", "-- TODO: second\n"))
  local one = commit(repo, "one")
  capture("carries/1", repo, files)
  assert(Fs.write(repo .. "/c.tl", "local c = 3\n"))
  local two = commit(repo, "two")
  capture("carries/2", repo, files, { earlier = { one } })
  assert(Fs.write(repo .. "/b.tl", "-- TODO: second, reworded\n"))
  local three = commit(repo, "three")
  capture("carries/3", repo, files, { earlier = { one, two } })
  local _ = commit(repo, "three again", "--amend")
  capture("carries/4", repo, files, { earlier = { one, two, three } })
end

--- ignores: a commit .git-blame-ignore-revs lists is passed over.
local function ignores()
  local repo = repository("ignores")
  assert(Fs.write(repo .. "/a.tl", "-- TODO: see `x`\n"))
  local _ = commit(repo, "one")
  assert(Fs.write(repo .. "/a.tl", "-- TODO: see [`x`]\n"))
  local sweep = commit(repo, "sweep")
  capture("ignores/1", repo, { "a.tl" })
  local list = repo .. "/.git-blame-ignore-revs"
  assert(Fs.write(list, sweep .. "\n"))
  _ = commit(repo, "ignore the sweep")
  capture("ignores/2", repo, { "a.tl" }, { earlier = { sweep }, ignore = list })
end

--- placed: a tree below its repository's root, and a worktree's checkout.
local function placed()
  local repo = repository("placed")
  assert(Fs.mkdirs(repo .. "/sub"))
  assert(Fs.write(repo .. "/sub/a.tl", "-- TODO: below the root\n"))
  local _ = commit(repo, "one")
  capture("placed/below", repo .. "/sub", { "a.tl" })
  _ = git(repo, "worktree", "add", "-q", work .. "/worktree")
  capture("placed/worktree", work .. "/worktree", { "sub/a.tl" })
end

--- pair: one file's two TODOs, from two commits, blamed in one call.
local function pair()
  local repo = repository("pair")
  assert(Fs.write(repo .. "/a.tl", "-- TODO: first\n"))
  local _ = commit(repo, "one")
  assert(Fs.write(repo .. "/a.tl", "-- TODO: first\nlocal x = 1\n-- TODO: third\n"))
  _ = commit(repo, "two")
  capture("pair/1", repo, { "a.tl" }, { lines = { 1, 3 } })
end

carries()
ignores()
placed()
pair()
assert(Fs.remove_tree(work))
print("recorded " .. OUT)
