--- Records what the system's git prints for internal/ci/changed_paths.tl, for internal/ci/changed_paths_test.tl to replay:
---
---     bin/cosmic - < internal/ci/testdata/changed_paths/record.tl
---
--- A branch off main's base commit, with fixed names and dates (so the base is the same hash each time), is diffed
--- against that base as the driver does, `git diff --no-renames --name-only -z <base> HEAD --`, once for each change the
--- test makes: edited.z (an edit, a removal and an added path holding a space), none.z (an empty commit) and
--- linebreak.z (those with a path holding a line break too). `base` holds the commit's hash.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local OUT <const> = "internal/ci/testdata/changed_paths"
local DATE <const> = "1767225600 +0000"

local program = assert(Proc.find("git"), "no git on PATH")
local work = assert(Fs.mkdtemp("changed-paths-record-"))

--- Runs git in the scratch repository with no user or system config, and returns what it printed.
local function git(...: string): string
  local result = assert(Child.run({ program, "-C", work, "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main", ... }, {
    stdout = "capture", timeout_ns = Clock.seconds(30),
    env = { PATH = Env.get("PATH") or "/usr/bin:/bin", HOME = work, LC_ALL = "C", GIT_CONFIG_GLOBAL = "/dev/null",
      GIT_CONFIG_SYSTEM = "/dev/null", GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@example.com", GIT_COMMITTER_NAME = "t",
      GIT_COMMITTER_EMAIL = "t@example.com", GIT_AUTHOR_DATE = DATE, GIT_COMMITTER_DATE = DATE } }))
  assert(result.ok, "git " .. table.concat({ ... }, " ") .. " failed")
  return result.stdout or ""
end

local function put(path: string, text: string)
  assert(Fs.mkdirs(Fs.dirname(work .. "/" .. path)))
  assert(Fs.write(work .. "/" .. path, text))
end

local _ = git("init", "-q")
for _, name in ipairs({ "kept", "edited", "removed" }) do
  put(name .. ".tl", "return 1\n")
end
_ = git("add", ".")
_ = git("commit", "-q", "-m", "base")
local printed = git("rev-parse", "HEAD")
assert(Fs.write(OUT .. "/base", printed))
local base = String.trim(printed)

--- Commits what the scratch repository holds, records its diff as `name`.z, and goes back to the base.
local function record_change(name: string)
  local _ = git("add", "-A")
  _ = git("commit", "-q", "--allow-empty", "-m", name)
  assert(Fs.write(OUT .. "/" .. name .. ".z", git("diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--")))
  _ = git("reset", "-q", "--hard", base)
end

--- Edits a file, removes one and adds one whose path holds a space.
local function edit()
  put("edited.tl", "return 2\n")
  assert(Fs.remove(work .. "/removed.tl"))
  put("doc/a b.md", "added\n")
end

_ = git("checkout", "-q", "-b", "branch")
record_change("none")
edit()
record_change("edited")
edit()
put("two\nlines.tl", "return 3\n")
record_change("linebreak")
assert(Fs.remove_tree(work))
print("recorded " .. OUT)
