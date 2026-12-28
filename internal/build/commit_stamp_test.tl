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

local put = GitFixture.put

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
  local repo = assert(Git.open(root, { plain = true }))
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
  local repo = assert(Git.open(root, { plain = true }))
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
  -- A way on through a part that is not there, or through a file, leads nowhere.
  link("nowhere/../../lib/x.tl", "app/past-none.tl")
  link("../lib/x.tl/../../lib", "app/past-file")
  link("../lib/x.tl/", "app/into-file.tl")
  local repo = assert(Git.open(root, { plain = true }))
  assert(repo:add(paths))
  local function commit(): string
    return "20260101-" .. assert(repo:commit({ message = "links", author = WHO, committer = WHO }))
  end
  local clean = commit()
  assert(commit_stamp.read(root .. "/app") == clean)
  assert(Fs.mkdirs(root .. "/app/nowhere"))
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified", "a way through a directory the commit does not have")
  assert(Fs.remove_tree(root .. "/app/nowhere"))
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
  local old = ((62 + #path) // 8) * 8 + 8
  local body = "DIRC" .. string.pack(">I4", 3) .. data:sub(9, 12) .. entry .. data:sub(13 + old, -21)
  assert(Fs.write(index, body .. Hash.digest("unsafe-sha1", body)))
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid)
  put(root, path, "return function(): integer return 2 end\n")
  assert(#assert(assert(Git.open(root, { plain = true })):status()).unstaged == 0, "status passes it over")
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid .. "+modified")
  assert(Fs.remove(root .. "/" .. path))
  assert(commit_stamp.read(root .. "/app") == "20260101-" .. oid .. "+modified", "gone")
end

--- An input of the commit that is not there counts where status does not say so: one in a directory a link
--- leads to, and one a link itself leads to.
local function test_a_source_that_is_gone_counts(tmp: string)
  local root, _ = committed(tmp)
  put(root, "lib/sub/x.tl", "return 1\n")
  put(root, "lib/sub/notes.log", "a log\n")
  put(root, "one.tl", "return 1\n")
  assert(Fs.symlink("../lib", root .. "/app/lib"))
  assert(Fs.symlink("../one.tl", root .. "/app/one.tl"))
  assert(Fs.symlink("..", root .. "/lib/sub/loop"))
  local repo = assert(Git.open(root, { plain = true }))
  assert(repo:add({ "lib/sub/x.tl", "lib/sub/notes.log", "lib/sub/loop", "one.tl", "app/lib", "app/one.tl" }))
  local clean = "20260101-" .. assert(repo:commit({ message = "two", author = WHO, committer = WHO }))
  assert(commit_stamp.read(root .. "/app") == clean)
  assert(Fs.remove(root .. "/lib/sub/notes.log"))
  assert(commit_stamp.read(root .. "/app") == clean, "a file the build does not read")
  for _, path in ipairs({ "lib/sub/x.tl", "one.tl" }) do
    assert(Fs.remove(root .. "/" .. path))
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", path)
    put(root, path, "return 1\n")
    assert(commit_stamp.read(root .. "/app") == clean, path .. " is back")
  end
end

--- An index entry of `path`, its stat data zero; with `skipped`, one git passes over (skip-worktree), which only an
--- index of version 3 has.
local function index_entry(path: string, oid: string, mode: string, skipped?: boolean): string
  local flags = if skipped == true then string.pack(">I2I2", #path | 0x4000, 0x4000) else string.pack(">I2", #path) end
  return string.rep("\0", 24) .. string.pack(">I4", math.tointeger(tonumber(mode, 8))!) .. string.rep("\0", 12) ..
    Codec.unhex(oid)! .. flags .. path .. string.rep("\0", 8 - (60 + #flags + #path) % 8)
end

--- Writes the index at `gitdir`/index: `count` entries, sorted by path.
local function put_index(gitdir: string, count: integer, entries: string, version?: integer)
  local index = "DIRC" .. string.pack(">I4I4", version or 2, count) .. entries
  put(gitdir, "index", index .. Hash.digest("unsafe-sha1", index))
end

--- A link that git passes over and that is gone, or leads elsewhere, counts where the build would read an input
--- through it at the commit, and where nothing says what it led to; one that led to no input does not.
local function test_a_link_that_is_not_the_commits_counts(tmp: string)
  local root = tmp .. "/repo"
  GitFixture.empty(root)
  local x = GitFixture.loose(root, "blob", "return 1\n")
  put(root, "lib/x.tl", "return 1\n")
  put(root, "logs/a.log", "return 1\n")
  --- The stamp's end once the commit's link `app/link` to `target` leads to `now`, or is gone; `on_way` is the target
  --- of a second link of the commit, `via`, which is gone.
  local function stamped(target: string, now?: string, on_way?: string): string
    local link = GitFixture.loose(root, "blob", target)
    local app = GitFixture.loose(root, "tree", "120000 link\0" .. Codec.unhex(link)!)
    local tree: mut {{string}} = { { "40000", "app", app },
      { "40000", "lib", GitFixture.loose(root, "tree", "100644 x.tl\0" .. Codec.unhex(x)!) },
      { "40000", "logs", GitFixture.loose(root, "tree", "100644 a.log\0" .. Codec.unhex(x)!) } }
    local entries = index_entry("app/link", link, "120000", true) .. index_entry("lib/x.tl", x, "100644") ..
      index_entry("logs/a.log", x, "100644")
    if on_way ~= nil then
      local via = GitFixture.loose(root, "blob", on_way)
      tree[#tree + 1] = { "120000", "via", via }
      entries = entries .. index_entry("via", via, "120000", true)
    end
    put(root, ".git/refs/heads/main", GitFixture.loose_commit(root, tree) .. "\n")
    put_index(root .. "/.git", #tree, entries, 3)
    local st = assert(assert(Git.open(root, { plain = true })):status())
    assert(#st.staged + #st.unstaged + #st.untracked == 0, "status passes it over")
    assert(Fs.mkdirs(root .. "/app"))
    if now ~= nil then assert(Fs.symlink(now, root .. "/app/link")) end
    local stamp, why = commit_stamp.read(root .. "/app")
    assert(stamp, why)
    if now ~= nil then assert(Fs.remove(root .. "/app/link")) end
    return stamp:match("%+modified$") or "clean"
  end
  assert(stamped("../lib", "../lib") == "clean")
  assert(stamped("../lib") == "+modified", "a link to a directory of inputs is gone")
  assert(stamped("../lib", "../logs") == "+modified", "it leads to a directory of none")
  assert(stamped("../lib", "nowhere") == "+modified", "it leads nowhere")
  assert(stamped("../via", "../via", "lib") == "+modified", "a link on its way is gone")
  assert(stamped("../logs") == "clean", "a link to a directory of no inputs is gone")
  assert(stamped("../logs", "nowhere") == "clean", "a link to a directory of no inputs leads nowhere")
  assert(stamped("nowhere", "../logs") == "clean", "a link to nothing leads to no input")
  assert(stamped("../../outside", "../../outside") == "clean", "a link out of the repository to nothing")
  assert(stamped("../../outside") == "+modified", "a link out of the repository is gone")
end

--- Links the submodule at `root`/`path` to its files at `gitdir`, as git does, but by absolute paths.
local function link_submodule(root: string, path: string, gitdir: string)
  put(root .. "/" .. path, ".git", "gitdir: " .. gitdir .. "\n")
  put(gitdir, "config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tworktree = " ..
      root .. "/" .. path .. "\n")
end

--- A repository at `root` whose one commit records the submodule `path`, checked out: the repository at `made`, moved
--- there. cosmic.git adds no submodule, so the commit and the index are written here.
local function with_submodule(root: string, path: string, made: string): string
  local at, why = assert(Git.open(made, { plain = true })):head()
  assert(at ~= nil and at ~= false, tostring(why))
  empty(root)
  assert(Fs.mkdirs(root .. "/.git/modules/" .. Fs.dirname(path)))
  assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
  assert(Fs.rename(made .. "/.git", root .. "/.git/modules/" .. path))
  assert(Fs.rename(made, root .. "/" .. path))
  link_submodule(root, path, root .. "/.git/modules/" .. path)
  local dir, leaf = path:match("^(.-)/?([^/]*)$")
  local entry = { "160000", leaf!, at }
  if dir ~= "" then
    entry = { "40000", dir!, GitFixture.loose(root, "tree", "160000 " .. leaf! .. "\0" .. Codec.unhex(at)!) }
  end
  local oid = GitFixture.loose_commit(root, { entry })
  put(root, ".git/refs/heads/main", oid .. "\n")
  put_index(root .. "/.git", 1, index_entry(path, at, "160000"))
  return oid
end

--- A submodule checked out at the commit recorded for it, and one in that, is as clean as its files are: a change, a
--- new file, an ignored source, a file gone or another commit in either makes the build `+modified`, and a log none.
local function test_a_submodule_checked_out_is_read(tmp: string)
  local top = assert(Fs.absolute(tmp))
  local lib = committed(top)
  put(lib, ".gitignore", "*.log\nmade*\n")
  local repo = assert(Git.open(lib, { plain = true }))
  assert(repo:add({ ".gitignore" }))
  assert(repo:commit({ message = "two", author = WHO, committer = WHO }))
  with_submodule(top .. "/mid", "inner", lib)
  local root = top .. "/super"
  local oid = with_submodule(root, "app/sub", top .. "/mid")
  link_submodule(root, "app/sub/inner", root .. "/.git/modules/app/sub/modules/inner")
  local clean = "19700101-" .. oid
  assert(commit_stamp.read(root .. "/app") == clean, commit_stamp.read(root .. "/app"))
  local inner = root .. "/app/sub/inner"
  local source = assert(Fs.read(inner .. "/app/cmd/hi/main.tl"))
  put(inner, "x.log", "seen\n")
  assert(commit_stamp.read(root .. "/app") == clean, "a log")
  for path, text in pairs({ ["app/cmd/hi/main.tl"] = "return 1\n", ["new.tl"] = "return 1\n",
      ["made.tl"] = "return 1\n", ["note.txt"] = "new\n" }) do
    put(inner, path, text)
    assert(commit_stamp.read(root .. "/app") == clean .. "+modified", path)
    assert(Fs.remove(inner .. "/" .. path))
    put(inner, "app/cmd/hi/main.tl", source)
  end
  assert(commit_stamp.read(root .. "/app") == clean, "all is back")
  assert(Fs.remove(inner .. "/app/cmd/hi/main.tl"))
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified", "a source is gone")
  put(inner, "app/cmd/hi/main.tl", source)
  local moved = assert(Git.open(inner, { plain = true }))
  put(inner, "more.tl", "return 2\n")
  assert(moved:add({ "more.tl" }))
  local later = assert(moved:commit({ message = "three", author = WHO, committer = WHO }))
  assert(commit_stamp.read(root .. "/app") == clean .. "+modified", "another commit")
  -- The submodule is a project of its own too.
  assert(commit_stamp.read(inner) == "20260101-" .. later)
end

--- A submodule outside the project counts where a link leads into it: a file there that is not the commit's, and one
--- checked out at another commit or not at all, whose files the build then passes over. Its other files do not.
local function test_a_link_into_a_submodule_counts(tmp: string)
  local top = assert(Fs.absolute(tmp))
  local lib = committed(top)
  assert(Fs.symlink("app", lib .. "/cur"))
  local repo = assert(Git.open(lib, { plain = true }))
  assert(repo:add({ "cur" }))
  local at = assert(repo:commit({ message = "two", author = WHO, committer = WHO }))
  local root = top .. "/super"
  with_submodule(root, "lib", lib)
  local link = GitFixture.loose(root, "blob", "../lib/cur")
  assert(Fs.mkdirs(root .. "/project"))
  assert(Fs.symlink("../lib/cur", root .. "/project/link"))
  local oid = GitFixture.loose_commit(root, { { "160000", "lib", at },
    { "40000", "project", GitFixture.loose(root, "tree", "120000 link\0" .. Codec.unhex(link)!) } })
  put(root, ".git/refs/heads/main", oid .. "\n")
  put_index(root .. "/.git", 2, index_entry("lib", at, "160000") .. index_entry("project/link", link, "120000"))
  local clean = "19700101-" .. oid
  local function stamp(): string?
    return (commit_stamp.read(root .. "/project"))
  end
  assert(stamp() == clean, stamp())
  put(root, "lib/new.tl", "return 1\n")
  assert(stamp() == clean, "a new file where no link leads")
  put(root, "lib/app/new.tl", "return 1\n")
  assert(stamp() == clean .. "+modified", "a new file where the link leads")
  assert(Fs.remove(root .. "/lib/app/new.tl"))
  -- Another commit, which lacks what the link names.
  local head = root .. "/.git/modules/lib/HEAD"
  local was = assert(Fs.read(head))
  assert(Fs.write(head, GitFixture.loose(root, "commit", "no commit of lib") .. "\n"))
  assert(Fs.rename(root .. "/lib/app", root .. "/lib/gone"))
  assert(stamp() == clean .. "+modified", "another commit")
  put(root, "lib/app", "a file\n")
  assert(stamp() == clean .. "+modified", "another commit, where the link leads to a file")
  assert(Fs.remove(root .. "/lib/app"))
  assert(Fs.write(head, was))
  assert(stamp() == clean .. "+modified", "the directory is gone")
  assert(Fs.remove_tree(root .. "/lib"))
  assert(Fs.mkdirs(root .. "/lib"))
  assert(stamp() == clean .. "+modified", "not checked out")
end

--- A submodule that is not checked out counts where the build looks, in the project or where a link leads; one
--- elsewhere, or in a hidden directory, does not. cosmic.git adds none, so the commit and the index are written here.
local function test_a_submodule_not_checked_out_counts(tmp: string)
  local function stamped(name: string, app: {{string}}, top: {{string}}, link?: string): boolean
    local root = tmp .. "/" .. name
    empty(root)
    assert(Fs.mkdirs(root .. "/app"))
    local modules = '[submodule "s"]\n\tpath = sub\n\turl = ../s\n'
    put(root, ".gitmodules", modules)
    local modules_oid = GitFixture.loose(root, "blob", modules)
    local under: mut {string} = {}
    for _, e in ipairs(app) do
      under[#under + 1] = e[1]! .. " " .. e[2]! .. "\0" .. Codec.unhex(e[3]!)!
    end
    if link ~= nil then
      GitFixture.loose(root, "blob", link)
      assert(Fs.symlink(link, root .. "/app/link"))
    end
    local entries: mut {{string}} = { { "100644", ".gitmodules", modules_oid } }
    if #app > 0 then
      entries[#entries + 1] = { "40000", "app", GitFixture.loose(root, "tree", table.concat(under)) }
    end
    for _, e in ipairs(top) do
      entries[#entries + 1] = e
    end
    local oid = GitFixture.loose_commit(root, entries)
    put(root, ".git/refs/heads/main", oid .. "\n")
    local index = ""
    local function entry(path: string, oid_there: string, mode: string)
      index = index .. index_entry(path, oid_there, mode)
      -- The empty directory a clone leaves for one.
      if mode == "160000" then assert(Fs.mkdirs(root .. "/" .. path)) end
    end
    entry(".gitmodules", modules_oid, "100644")
    for _, e in ipairs(app) do
      entry("app/" .. e[2]!, e[3]!, e[1]!)
    end
    for _, e in ipairs(top) do
      entry(e[2]!, e[3]!, e[1]!)
    end
    put_index(root .. "/.git", 1 + #app + #top, index)
    local st = assert(assert(Git.open(root, { plain = true })):status())
    assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, name .. ": the index is not the commit's")
    local stamp = assert(commit_stamp.read(root .. "/app"))
    assert(stamp == "19700101-" .. oid or stamp == "19700101-" .. oid .. "+modified", stamp)
    return stamp:find("+modified", 1, true) ~= nil
  end
  local sub = { "160000", "sub", string.rep("1", 40) }
  local link = { "120000", "link", GitFixture.loose(tmp, "blob", "../sub") }
  assert(stamped("inside", { sub }, {}), "in the project, not checked out")
  assert(stamped("linked", { link }, { sub }, "../sub"), "where a link leads")
  assert(not stamped("elsewhere", {}, { sub }), "outside the project")
  assert(not stamped("hidden", { { "160000", ".sub", string.rep("1", 40) } }, {}), "where the build does not look")
end

local function test_a_staged_change_under_the_project_is_modified(tmp: string)
  local root, oid = committed(tmp)
  put(root, "app/new.tl", "return 2\n")
  local repo = assert(Git.open(root, { plain = true }))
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
  assert(why:find("is not in a git checkout", 1, true) ~= nil, why)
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
