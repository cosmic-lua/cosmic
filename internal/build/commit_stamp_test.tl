--- [`commit_stamp.read`] on repositories cosmic.git makes here, with fixed
--- names and dates, so the commit and its day are known.

local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Test = require("cosmic.test")
local commit_stamp = require("internal.build.commit_stamp")

Test.policy{ profiles = { "cosmic" } }

--- 2026-01-01 00:05 UTC, which is 2025-12-31 16:05 at -0800: the stamp's
--- day is the UTC one.
local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "-0800" }

--- Writes `text` at `root`/`path`, making its directories.
local function put(root: string, path: string, text: string)
  assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
  assert(Fs.write(root .. "/" .. path, text))
end

--- An empty repository at `root`, as `git init` makes one.
local function empty(root: string)
  put(root, ".git/HEAD", "ref: refs/heads/main\n")
  put(root, ".git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n")
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
end

--- A repository at `tmp`/repo with one commit of a project under app/
--- and a file beside it; returns its root and the commit.
local function committed(tmp: string): (string, string)
  local root = tmp .. "/repo"
  empty(root)
  put(root, "app/cmd/hi/main.tl", "return function(): integer return 0 end\n")
  put(root, "notes.txt", "beside the project\n")
  local repo = assert(Git.open(root, true))
  assert(repo:add({ "app/cmd/hi/main.tl", "notes.txt" }))
  local oid = assert(repo:commit({ message = "one", author = WHO, committer = WHO }))
  return root, oid
end

local function test_a_clean_checkout_is_stamped_with_the_utc_day_and_the_full_commit(tmp: string)
  local root, oid = committed(tmp)
  assert(#oid == 40, oid)
  local stamp, why = commit_stamp.read(root)
  assert(stamp == "20260101-" .. oid, tostring(stamp) .. " " .. why)
  local nested, nested_why = commit_stamp.read(root .. "/app")
  assert(nested == "20260101-" .. oid, tostring(nested) .. " " .. nested_why)
end

local function test_a_change_under_the_project_is_modified(tmp: string)
  local root, oid = committed(tmp)
  put(root, "app/cmd/hi/main.tl", "return function(): integer return 1 end\n")
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid .. "+modified")
end

local function test_an_untracked_file_under_the_project_is_modified(tmp: string)
  local root, oid = committed(tmp)
  put(root, "app/cmd/hi/extra.tl", "return 1\n")
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid .. "+modified")
  assert(commit_stamp.read(root) == "20260101-" .. oid .. "+modified")
end

local function test_a_staged_change_under_the_project_is_modified(tmp: string)
  local root, oid = committed(tmp)
  put(root, "app/new.tl", "return 2\n")
  local repo = assert(Git.open(root, true))
  assert(repo:add({ "app/new.tl" }))
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid .. "+modified")
end

--- A change elsewhere in the repository is not one of the project's files; a
--- directory whose name only starts like the project's is elsewhere too.
local function test_a_change_outside_the_project_is_not_modified(tmp: string)
  local root, oid = committed(tmp)
  put(root, "notes.txt", "changed\n")
  put(root, "application/stray.tl", "return 3\n")
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid)
  assert(commit_stamp.read(root) == "20260101-" .. oid .. "+modified")
end

local function test_no_checkout_is_refused_with_the_way_out(tmp: string)
  assert(Fs.mkdirs(tmp .. "/plain"))
  -- Held to the temporary directory, in case it is under some checkout.
  local stamp, why = commit_stamp.read(tmp .. "/plain")
  if stamp ~= nil then Test.skip("the temporary directory is in a git checkout: " .. stamp) end
  assert(why:find("is in no git checkout", 1, true) ~= nil, why)
  assert(why:find("build without --stamp", 1, true) ~= nil, why)
end

local function test_a_repository_with_no_commit_is_refused(tmp: string)
  empty(tmp .. "/repo")
  local stamp, why = commit_stamp.read(tmp .. "/repo")
  assert(stamp == nil)
  assert(why:find("has no commit yet", 1, true) ~= nil, why)
end

--- [`commit_stamp.head`] names the commit whatever the files hold, and nothing where there is no commit to name.
local function test_head_names_the_commit_of_a_changed_checkout(tmp: string)
  local root, oid = committed(tmp)
  put(root, "app/cmd/hi/main.tl", "return function(): integer return 1 end\n")
  assert(commit_stamp.head(root) == "20260101-" .. oid)
  empty(tmp .. "/none")
  assert(commit_stamp.head(tmp .. "/none") == nil)
end
