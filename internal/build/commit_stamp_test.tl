--- [`commit_stamp.read`] on repositories cosmic.git makes here, with fixed
--- names and dates, so the commit and its day are known.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Test = require("cosmic.test")
local GitFixture = require("internal.build.git_fixture")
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
  put(root, "app/out/hi", "a program\n")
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

--- What earlier builds wrote under --out does not count, and what the build reads there does, wherever --out is: a
--- changed source, an added one, one taken away.
local function test_a_source_counts_under_out_too(tmp: string)
  local root, oid = committed(tmp)
  local clean = "20260101-" .. oid
  put(root, "app/dist/hi", "a program\n")
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified")
  for _, out in ipairs({ "/app/dist", "/app", "" }) do
    assert(commit_stamp.read(root .. "/app", root .. out) == clean, out)
    put(root, "app/dist/x.tl", "return 1\n")
    assert(commit_stamp.read(root .. "/app", root .. out) == clean .. "+modified", "added, " .. out)
    assert(Fs.remove(root .. "/app/dist/x.tl"))
  end
  assert(Fs.remove_tree(root .. "/app/dist"))
  local main = assert(Fs.read(root .. "/app/cmd/hi/main.tl"))
  for _, out in ipairs({ "/app/cmd", "/app", "" }) do
    put(root, "app/cmd/hi/main.tl", main .. "-- more\n")
    assert(commit_stamp.read(root .. "/app", root .. out) == clean .. "+modified", "changed, " .. out)
    assert(Fs.remove(root .. "/app/cmd/hi/main.tl"))
    assert(commit_stamp.read(root .. "/app", root .. out) == clean .. "+modified", "removed, " .. out)
    put(root, "app/cmd/hi/main.tl", main)
    assert(commit_stamp.read(root .. "/app", root .. out) == clean, out)
  end
end

--- A file git was told to pass over counts by its bytes: the entry in the index is marked skip-worktree here, as
--- `git update-index --skip-worktree` marks it (version 3, and the bit in the entry's second flags).
local function test_a_file_git_passes_over_is_read(tmp: string)
  local root, oid = committed(tmp)
  local index = root .. "/.git/index"
  local data = assert(Fs.read(index))
  local path = "app/cmd/hi/main.tl"
  local at = assert(data:find(path, 1, true))
  assert(at == 12 + 62 + 1, "the first entry")
  local flags = string.unpack(">I2", data, at - 2)
  local entry = data:sub(13, at - 3) .. string.pack(">I2I2", flags | 0x4000, 0x4000) .. path
  entry = entry .. string.rep("\0", 8 - #entry % 8)
  local old = (62 + #path) // 8 * 8 + 8
  local body = "DIRC" .. string.pack(">I4", 3) .. data:sub(9, 12) .. entry .. data:sub(13 + old, -21)
  assert(Fs.write(index, body .. Hash.digest("unsafe-sha1", body)))
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid)
  put(root, path, "return function(): integer return 2 end\n")
  assert(#assert(assert(Git.open(root, true)):status()).unstaged == 0, "status passes it over")
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid .. "+modified")
end

--- A submodule's files count by its own commit, in the project or where a link leads: clean as checked out, and not
--- with one changed, added or ignored there, nor where the files are there with no checkout to name them.
local function test_a_submodules_files_count_by_its_commit(tmp: string)
  local root, _ = committed(tmp)
  local function commit(repo: Git.Repo): string
    return assert(repo:commit({ message = "m", author = WHO, committer = WHO }))
  end
  local subs: mut {string:string} = {}
  for _, place in ipairs({ "app/sub", "lib" }) do
    empty(root .. "/" .. place)
    put(root, place .. "/a.tl", "return 1\n")
    put(root, place .. "/.gitignore", "made.tl\n")
    local nested = assert(Git.open(root .. "/" .. place, true))
    assert(nested:add({ "a.tl", ".gitignore" }))
    subs[place] = commit(nested)
  end
  -- cosmic.git adds no submodule, so the commit and the index of the one around them are written here.
  local modules = '[submodule "s"]\n\tpath = app/sub\n\turl = ../s\n[submodule "l"]\n\tpath = lib\n\turl = ../l\n'
  put(root, ".gitmodules", modules)
  assert(Fs.remove_tree(root .. "/app/cmd"))
  assert(Fs.remove(root .. "/notes.txt"))
  assert(Fs.symlink("../lib", root .. "/app/lib"))
  local modules_oid, link_oid = GitFixture.loose(root, "blob", modules), GitFixture.loose(root, "blob", "../lib")
  local app = GitFixture.loose(root, "tree", "120000 lib\0" .. Codec.unhex(link_oid)! ..
      "160000 sub\0" .. Codec.unhex(subs["app/sub"]!)!)
  local oid = GitFixture.loose_commit(root, { { "100644", ".gitmodules", modules_oid }, { "40000", "app", app },
    { "160000", "lib", subs["lib"]! } })
  put(root, ".git/refs/heads/main", oid .. "\n")
  local index = "DIRC" .. string.pack(">I4I4", 2, 4)
  local function entry(path: string, oid_there: string, mode: integer)
    index = index .. string.rep("\0", 24) .. string.pack(">I4", mode) .. string.rep("\0", 12) ..
      Codec.unhex(oid_there)! .. string.pack(">I2", #path) .. path .. string.rep("\0", 8 - (62 + #path) % 8)
  end
  entry(".gitmodules", modules_oid, 0x81A4)
  entry("app/lib", link_oid, 0xA000)
  entry("app/sub", subs["app/sub"]!, 0xE000)
  entry("lib", subs["lib"]!, 0xE000)
  put(root, ".git/index", index .. Hash.digest("unsafe-sha1", index))
  local repo = assert(Git.open(root, true))
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "the index is not the commit's")
  local clean = "19700101-" .. oid
  assert(commit_stamp.read(root .. "/app") == clean)
  for place in pairs(subs) do
    put(root, place .. "/a.tl", "return 2\n")
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", place .. " changed")
    put(root, place .. "/a.tl", "return 1\n")
    put(root, place .. "/made.tl", "return 1\n")
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", place .. " ignored")
    assert(Fs.remove(root .. "/" .. place .. "/made.tl"))
    assert(commit_stamp.read(root .. "/app") == clean, place)
    assert(Fs.rename(root .. "/" .. place .. "/.git", tmp .. "/aside"))
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", place .. " not checked out")
    assert(Fs.rename(tmp .. "/aside", root .. "/" .. place .. "/.git"))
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
