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

--- A file git ignores counts where the build reads it, by whatever rule it is ignored: a source, on its own or in a
--- directory ignored whole, a static file, and a link to either. A log, a source the build passes over, and what an
--- earlier build wrote do not.
local function test_an_ignored_file_the_build_reads_is_modified(tmp: string)
  local root, _ = committed(tmp)
  put(root, ".gitignore", "*.log\nmade*\nout/\n.hidden/\n")
  local repo = assert(Git.open(root, true))
  assert(repo:add({ ".gitignore" }))
  local oid = assert(repo:commit({ message = "two", author = WHO, committer = WHO }))
  local clean = "20260101-" .. oid
  put(root, "app/run.log", "log\n")
  put(root, "app/made.txt", "text\n")
  put(root, "app/.hidden/x.tl", "return 1\n")
  put(root, "app/out/x.tl", "return 1\n")
  assert(commit_stamp.read(root .. "/app", root .. "/app/out") == clean)
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified", "app/out is not the build's own")
  assert(Fs.remove_tree(root .. "/app/out"))
  assert(commit_stamp.read(root .. "/app") == clean)
  local function counted(path: string)
    put(root, path, "return 1\n")
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", path)
    assert(Fs.remove(root .. "/" .. path))
    assert(commit_stamp.read(root .. "/app") == clean, path .. " is gone")
  end
  counted("app/made.tl")
  counted("app/made/deep/x.tl")
  counted("app/static/made.css")
  put(root, ".git/info/exclude", "app/own.tl\n")
  counted("app/own.tl")
  put(tmp, "elsewhere/lib.tl", "return 1\n")
  for _, target in ipairs({ tmp .. "/elsewhere", tmp .. "/elsewhere/lib.tl" }) do
    local link = root .. "/app/made-link" .. (if target:sub(-3) == ".tl" then ".tl" else "" end)
    assert(Fs.symlink(target, link))
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", target)
    assert(Fs.remove(link))
  end
end

--- A link the commit names is followed as the build follows it: what it leads to counts where that is not the commit's,
--- ignored, changed, or outside the repository, and a link to a directory with nothing the build reads never does.
local function test_what_a_link_leads_to_counts(tmp: string)
  local root, _ = committed(tmp)
  put(root, ".gitignore", "gen/\nmade*\n")
  put(root, "lib/x.tl", "return 1\n")
  put(root, "gen/y.tl", "return 1\n")
  local paths: mut {string} = { ".gitignore", "lib/x.tl" }
  local function link(target: string, path: string)
    assert(Fs.symlink(target, root .. "/" .. path))
    paths[#paths + 1] = path
  end
  link("../lib/x.tl", "app/x.tl")
  link("../lib", "app/lib")
  link("lib/x.tl", "app/through.tl")
  link("../lib/none.tl", "app/none.tl")
  local repo = assert(Git.open(root, true))
  assert(repo:add(paths))
  local function commit(): string
    return "20260101-" .. assert(repo:commit({ message = "links", author = WHO, committer = WHO }))
  end
  local clean = commit()
  assert(commit_stamp.read(root .. "/app") == clean)
  put(root, "lib/x.tl", "return 2\n")
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified", "a changed file outside the project")
  put(root, "lib/x.tl", "return 1\n")
  assert(commit_stamp.read(root .. "/app") == clean)
  put(root, "lib/made.tl", "return 1\n")
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified", "an ignored file in a linked directory")
  assert(Fs.remove(root .. "/lib/made.tl"))
  assert(Fs.mkdirs(root .. "/app/made-empty/logs"))
  assert(Fs.symlink("made-empty", root .. "/app/made-link"))
  assert(Fs.symlink("/", root .. "/app/made-top"))
  assert(Fs.symlink("..", root .. "/app/made-up"))
  assert(commit_stamp.read(root .. "/app") == clean, "an ignored link to nothing the build reads")
  for i, target in ipairs({ "../gen/y.tl", "../gen", tmp .. "/repo/lib/x.tl", "../../outside.tl", "made.tl" }) do
    put(tmp, "outside.tl", "return 1\n")
    if target == "made.tl" then assert(Fs.symlink("../lib/x.tl", root .. "/app/made.tl")) end
    local path = "app/bad" .. tostring(i) .. (if target:sub(-3) == ".tl" then ".tl" else "" end)
    assert(Fs.symlink(target, root .. "/" .. path))
    assert(repo:add({ path }))
    clean = commit()
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", target)
    assert(Fs.remove(root .. "/" .. path))
    if target == "made.tl" then assert(Fs.remove(root .. "/app/made.tl")) end
    assert(repo:add({ path }))
    clean = commit()
    assert(commit_stamp.read(root .. "/app") == clean, target .. " is gone")
  end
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
