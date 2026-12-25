--- cosmic.git on a repository the git program made once and that is
--- kept in testdata/git/scratch (testdata/git/record.tl makes it
--- again). The tests run no git: what git said of that repository, and
--- of the commits these tests make with fixed names and dates, is held
--- here as literals.

local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Codec = require("cosmic.codec")
local Hash = require("cosmic.hash")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Child = require("cosmic.child")
local fixture = require("internal.build.child_lua_fixture")
local Bench = require("cosmic.bench")
local GitFixture = require("internal.build.git_fixture")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "testdata/git", letters = "r" }, { path = "/etc/passwd", letters = "r" }, { calls = "setid" } } }

--- HEAD, HEAD~1 and HEAD~2 of the scratch repository, its tag `v1`
--- (an annotated tag, so its own object) and HEAD~2's a.txt.
local THIRD <const> = "3ab7507e4992b4aa44687aecc2574bb09d6cf168"
local SECOND <const> = "b3209d672ef8550a275cec65a026cb24b8df9ca0"
local FIRST <const> = "f0f5f8b007a63964697ba58b7f7b0119a6b800f6"
local TAG <const> = "282b19966d72a810b3332c2f7f2305c8934d14ea"
local FIRST_A <const> = "5626abf0f72e58d7a153368ba57db4c673c0e171"

--- The identity of the commits these tests make, so git's ids for them
--- are known.
local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

local put = GitFixture.put

--- A copy of the scratch repository at `tmp`/repo: two commits on
--- `main`, packed, a third left loose, and a tag on the first.
local function scratch(tmp: string): string
  local root = tmp .. "/repo"
  assert(Fs.copy_tree("testdata/git/scratch", root))
  assert(Fs.rename(root .. "/dotgit", root .. "/.git"))
  return root
end

--- An empty repository at `root` whose HEAD names `branch`, as
--- `git init` makes one, with the scratch identity.
local function empty(root: string, branch: string)
  put(root, ".git/HEAD", "ref: refs/heads/" .. branch .. "\n")
  put(root, ".git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" ..
      "[user]\n\tname = Test\n\temail = test@example.com\n")
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
end

--- The oid at `path` (slash-separated) under the tree `tree`.
local function at(repo: Git.Repo, tree: string, path: string): string?
  local oid = tree
  for name in path:gmatch("[^/]+") do
    local found: string? = nil
    for _, entry in ipairs(assert(repo:tree(oid))) do
      if entry.name == name then found = entry.oid end
    end
    if found == nil then return nil end
    oid = found
  end
  return oid
end

--- The author of HEAD, as `name <email>`.
local function author(root: string): string
  local commits = assert(assert(Git.open(root)):log({ limit = 1 }))
  local who = commits[1]!.author
  return who.name .. " <" .. who.email .. ">"
end

local function clean(status: Git.Status): boolean
  return #status.staged == 0 and #status.unstaged == 0 and #status.untracked == 0
end

--- Reading agrees with git: HEAD, revisions, the log, the trees.
local function test_read_agrees_with_git(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root .. "/dir"))
  assert(repo.worktree == Fs.absolute(root)!, repo.worktree .. " against " .. root)
  assert(repo:head()! == THIRD)
  local ref = repo:head_ref()!
  assert(ref == "refs/heads/main", tostring(ref))
  for _, case in ipairs({ { "HEAD~1", SECOND }, { "HEAD^", SECOND }, { "HEAD~2", FIRST }, { "main", THIRD },
      { "v1", TAG }, { "refs/tags/v1", TAG }, { SECOND:sub(1, 7), SECOND } }) do
    local spec, want = case[1]!, case[2]!
    local got = repo:rev(spec)!
    assert(got == want, spec .. ": " .. got .. " against " .. want)
  end
  local log = assert(repo:log())
  local since = assert(repo:log({ without = { FIRST } }))
  assert(#since == 2 and since[1]!.oid == THIRD and since[2]!.oid == SECOND)
  assert(#assert(repo:log({ without = { THIRD } })) == 0)
  assert(assert(repo:log({ without = { FIRST }, limit = 1 }))[1]!.oid == THIRD)
  local got: mut {string} = {}
  for _, c in ipairs(log) do
    got[#got + 1] = c.oid
  end
  assert(table.concat(got, ",") == THIRD .. "," .. SECOND .. "," .. FIRST, table.concat(got, ","))
  local newest, oldest = log[1]!, log[3]!
  assert(newest.message == "third\n" and oldest.parents[1] == nil, newest.message)
  assert(newest.author.email == "test@example.com", newest.author.email)
  local tree = assert(repo:tree(newest.tree))
  local names: mut {string} = {}
  for _, entry in ipairs(tree) do
    names[#names + 1] = entry.mode .. " " .. entry.name
  end
  assert(table.concat(names, ",") == "100644 a.txt,40000 dir-x,40000 dir", table.concat(names, ","))
  assert(at(repo, oldest.tree, "a.txt") == FIRST_A)
  local blob = assert(repo:read(FIRST_A))
  assert(blob.kind == "blob" and blob.data == "one\n", blob.data)
  assert(not repo:has(string.rep("0", 40)))
end

--- Status sees a staged change, an unstaged edit and a deletion.
local function test_status_agrees_with_git(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  assert(clean(assert(repo:status())))
  put(root, "a.txt", "staged\n")
  assert(repo:add({ "a.txt" }))
  put(root, "dir/b.txt", "edited\n")
  assert(Fs.remove(root .. "/dir-x/c.txt"))
  local status = assert(repo:status())
  assert(status.branch == "main", tostring(status.branch))
  assert(#status.staged == 1 and status.staged[1].path == "a.txt" and status.staged[1].kind == "modified")
  local unstaged: mut {string} = {}
  for _, c in ipairs(status.unstaged) do
    unstaged[#unstaged + 1] = c.kind .. " " .. c.path
  end
  assert(table.concat(unstaged, ",") == "deleted dir-x/c.txt,modified dir/b.txt", table.concat(unstaged, ","))
end

--- The stat data the index at `root` records for `path`, in the order the entry holds it (ctime, ctime_ns, mtime,
--- mtime_ns, dev, ino, mode, uid, gid, size), and the offset of the first. The index is version 2, as `add` writes
--- one in an empty repository.
local function entry_stat(root: string, path: string): ({integer}, integer)
  local data = assert(Fs.read(root .. "/.git/index"))
  assert(data:sub(1, 4) == "DIRC" and string.unpack(">I4", data, 5) == 2, "a version 2 index")
  local offset = 13
  for _ = 1, string.unpack(">I4", data, 9) do
    local nul = assert(data:find("\0", offset + 62, true))
    if data:sub(offset + 62, nul - 1) == path then
      return { string.unpack(">I4I4I4I4I4I4I4I4I4I4", data, offset) }, offset
    end
    local len = nul - offset
    offset = offset + ((len + 8) // 8) * 8
  end
  error("no entry for " .. path)
end

--- `fields` with those of `changes` (by place) in place of theirs.
local function with_fields(fields: {integer}, changes: {integer:integer}): {integer}
  local out: mut {integer} = {}
  for i = 1, 10 do
    out[#out + 1] = changes[i] or assert(fields[i])
  end
  return out
end

--- Writes `fields` (as [`entry_stat`] gives them) into the index at `root` for `path`, with a checksum to match.
local function set_entry_stat(root: string, path: string, fields: {integer})
  local data = assert(Fs.read(root .. "/.git/index"))
  local _, offset = entry_stat(root, path)
  local packed: mut {string} = {}
  for i = 1, 10 do
    packed[#packed + 1] = string.pack(">I4", assert(fields[i]))
  end
  local body = data:sub(1, offset - 1) .. table.concat(packed) .. data:sub(offset + 40, -21)
  assert(Fs.write(root .. "/.git/index", body .. Hash.digest("unsafe-sha1", body)))
end

--- A file just added keeps its size in the index: its stat data holds, and status trusts it rather than read the file.
local function test_an_added_file_keeps_its_stat_data(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "a.txt", "hello\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "a.txt" }))
  local fields = entry_stat(root, "a.txt")
  assert(fields[10] == 6, "size " .. tostring(fields[10]))
end

--- The files of `root`'s packs whose names match `ending`.
local function pack_files(root: string, ending: string): {string}
  local out: mut {string} = {}
  for _, name in ipairs(assert(Fs.walk(root .. "/.git/objects/pack"))) do
    if name:find(ending) ~= nil then out[#out + 1] = root .. "/.git/objects/pack/" .. name end
  end
  return out
end

--- The new objects of a large `add` and a large tree go in the store as one pack each, and those of a small one as loose
--- objects; what is there already is not stored again.
local function test_a_large_add_makes_one_pack(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local names: mut {string} = {}
  for i = 1, 40 do
    names[i] = ("d%d/f"):format(i)
    -- Two files of one text are one object.
    put(root, names[i]!, "text " .. tostring(i // 2) .. "\n")
  end
  put(root, "large", ("x"):rep(600000))
  names[#names + 1] = "large"
  local repo = assert(Git.open(root))
  local function stored(): integer, integer
    local packs, loose = 0, 0
    for _, path in ipairs(assert(Fs.walk(root .. "/.git/objects"))) do
      if path:find("%.pack$") ~= nil then packs = packs + 1 end
      if path:find("^%x%x/") ~= nil then loose = loose + 1 end
    end
    return packs, loose
  end
  assert(repo:add(names))
  local packs, loose = stored()
  assert(packs == 0 and loose == 22, ("%d packs, %d loose"):format(packs, loose))
  for i = 1, 40 do
    put(root, names[i]!, "other " .. tostring(i) .. "\n")
  end
  assert(repo:add(names))
  packs, loose = stored()
  assert(packs == 1 and loose == 22, ("%d packs, %d loose"):format(packs, loose))
  local who: Git.Person = { name = "A", email = "a@b", time = 1700000000, tz = "+0000" }
  local commit = assert(repo:commit({ message = "m", author = who, committer = who }))
  packs, loose = stored()
  -- The top tree waits with the forty; the commit is loose.
  assert(packs == 2 and loose == 23, ("%d packs, %d loose"):format(packs, loose))
  assert(repo:add(names))
  packs, loose = stored()
  assert(packs == 2 and loose == 23, ("%d packs, %d loose"):format(packs, loose))
  local files = assert(assert(Git.open(root)):files(commit))
  for i = 1, 40 do
    assert(assert(repo:read(files[names[i]!]!.oid)).data == "other " .. tostring(i) .. "\n")
  end
  local seen = 0
  -- What a reader of the pack makes of it is the index that stands beside it.
  for _, path in ipairs(pack_files(root, "%.pack$")) do
    empty(tmp .. "/other", "main")
    local pack = assert(Fs.read(path))
    -- The pack of the trees names blobs that are not there.
    local taken = assert(Git.open(tmp .. "/other")):index_pack(pack)
    if taken ~= nil then
      local index = (Fs.basename(path):gsub("pack$", "idx"))
      assert(assert(Fs.read(tmp .. "/other/.git/objects/pack/" .. index)) ==
          assert(Fs.read((path:gsub("pack$", "idx")))))
      seen = seen + 1
    end
  end
  assert(seen == 1)
end

--- A pack that is there with a damaged index, or none but its index, is no reason to leave its objects out.
local function test_a_damaged_pack_is_written_again(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local names: mut {string} = {}
  for i = 1, 40 do
    names[#names + 1] = "f" .. tostring(i)
    put(root, names[i]!, "text " .. tostring(i) .. "\n")
  end
  assert(assert(Git.open(root)):add(names))
  local index, path = pack_files(root, "%.idx$")[1]!, pack_files(root, "%.pack$")[1]!
  local pack = assert(Fs.read(path))
  local sound = assert(Fs.read(index))
  local function added(repo: Git.Repo)
    assert(Fs.remove(root .. "/.git/index"))
    assert(repo:add(names))
  end
  local function taken(repo: Git.Repo) assert(repo:index_pack(pack) == 40) end
  local function read_whole(repo: Git.Repo): boolean
    for i = 1, 40 do
      if repo:read(GitFixture.blob_oid("text " .. tostring(i) .. "\n")) == nil then return false end
    end
    return true
  end
  local function heals(harm: function(), store: function(Git.Repo))
    harm()
    -- Lists the packs with the damage there.
    local before = assert(Git.open(root))
    assert(not read_whole(before))
    store(assert(Git.open(root)))
    assert(read_whole(before))
    assert(read_whole(assert(Git.open(root))))
    assert(#pack_files(root, "%.pack$") == 1)
  end
  for _, store in ipairs({ added, taken }) do
    heals(function() assert(Fs.write(index, "")) end, store)
    heals(function() assert(Fs.remove(path)) end, store)
  end
  -- A name in the index is another's: past its header and its counts by first byte, 8 and 1024 bytes.
  heals(function()
    assert(Fs.write(index, sound:sub(1, 1040) .. ("\0"):rep(12) .. sound:sub(1053)))
  end, taken)
  -- A cut pack: a handle opened then keeps its size, so it is a new one that reads.
  assert(Fs.write(path, ""))
  taken(assert(Git.open(root)))
  assert(read_whole(assert(Git.open(root))))
end

--- A repository opened before another one's large `add` sees the objects at once.
local function test_the_pack_of_another_add_is_seen(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local before, too = assert(Git.open(root)), assert(Git.open(root))
  local names: mut {string} = {}
  for i = 1, 40 do
    names[i] = "f" .. tostring(i)
    put(root, names[i]!, "text " .. tostring(i) .. "\n")
  end
  local first, second = GitFixture.blob_oid("text 1\n"), GitFixture.blob_oid("text 2\n")
  -- Lists the packs, of which there is none.
  assert(not too:has(first) and before:rev(second:sub(1, 12)) == nil)
  assert(assert(Git.open(root)):add(names))
  assert(before:rev(second:sub(1, 12)) == second)
  assert(too:has(first))
end

--- Status writes back the stat data of a file it found holds what the index records, as git status does, so the next
--- status does not read it again; a file it found changed stays one whose content is read.
local function test_status_writes_back_stale_stat_data_and_keeps_a_racy_change_seen(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "a.txt", "aaaa\n")
  put(root, "b.txt", "same\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "a.txt", "b.txt" }))
  -- b.txt's entry says nothing of its file (size 0), and a.txt changes with stat data the index still matches: it
  -- changed in the same tick the index was written, the racy case.
  set_entry_stat(root, "b.txt", with_fields(entry_stat(root, "b.txt"), { [10] = 0 }))
  put(root, "a.txt", "bbbb\n")
  local st = assert(Fs.stat(root .. "/a.txt"))
  local u32 = 0xFFFFFFFF
  set_entry_stat(root, "a.txt", with_fields(entry_stat(root, "a.txt"), {
    [1] = st.ctime & u32, [2] = st.ctime_ns & u32, [3] = st.mtime & u32, [4] = st.mtime_ns & u32, [6] = st.ino & u32,
    [10] = st.size & u32,
  }))
  assert(Fs.set_mtime(root .. "/.git/index", st.mtime, st.mtime_ns))
  local function unstaged(): string
    local got: mut {string} = {}
    for _, c in ipairs(assert(repo:status()).unstaged) do
      got[#got + 1] = c.kind .. " " .. c.path
    end
    return table.concat(got, ",")
  end
  assert(unstaged() == "modified a.txt", unstaged())
  assert(entry_stat(root, "b.txt")[10] == 5, "b.txt's stat data is written back")
  -- The index is newer than a.txt now: only a.txt's smudged size keeps its change from looking clean.
  assert(entry_stat(root, "a.txt")[10] == 0, "a.txt is smudged")
  assert(unstaged() == "modified a.txt", unstaged())
end

--- Gives `path`'s entry in the index at `root` the stat data its file has now, and the index the file's mtime: the
--- file changed in the tick the index was written, which its stat data cannot show.
local function make_racy(root: string, path: string)
  local st = assert(Fs.stat(root .. "/" .. path))
  local u32 = 0xFFFFFFFF
  set_entry_stat(root, path, with_fields(entry_stat(root, path), {
    [1] = st.ctime & u32, [2] = st.ctime_ns & u32, [3] = st.mtime & u32, [4] = st.mtime_ns & u32, [6] = st.ino & u32,
    [10] = st.size & u32,
  }))
  assert(Fs.set_mtime(root .. "/.git/index", st.mtime, st.mtime_ns))
end

--- The unstaged changes status sees, as "kind path" joined by commas.
local function unstaged_of(repo: Git.Repo): string
  local got: mut {string} = {}
  for _, c in ipairs(assert(repo:status()).unstaged) do
    got[#got + 1] = c.kind .. " " .. c.path
  end
  return table.concat(got, ",")
end

--- An add of another file writes a newer index: a racily clean entry it carries is smudged, so its change still shows.
local function test_an_add_keeps_a_racy_change_of_another_file_seen(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "a.txt", "aaaa\n")
  put(root, "b.txt", "b\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "a.txt" }))
  put(root, "a.txt", "bbbb\n")
  make_racy(root, "a.txt")
  assert(repo:add({ "b.txt" }))
  assert(entry_stat(root, "a.txt")[10] == 0, "a.txt is smudged")
  assert(unstaged_of(repo) == "modified a.txt", unstaged_of(repo))
end

--- A smudged entry's size of 0 says nothing: its file truncated to nothing, in the tick the index was written, still
--- shows as changed once status has written a newer index.
local function test_a_racy_truncation_stays_seen(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "a.txt", "aaaa\n")
  put(root, "b.txt", "same\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "a.txt", "b.txt" }))
  set_entry_stat(root, "b.txt", with_fields(entry_stat(root, "b.txt"), { [10] = 0 }))
  put(root, "a.txt", "")
  make_racy(root, "a.txt")
  assert(unstaged_of(repo) == "modified a.txt", unstaged_of(repo))
  assert(entry_stat(root, "b.txt")[10] == 5, "status wrote a newer index")
  assert(unstaged_of(repo) == "modified a.txt", unstaged_of(repo))
end

--- Status writes nothing where another holds the index's lock.
local function test_status_leaves_a_locked_index_alone(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "b.txt", "same\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "b.txt" }))
  set_entry_stat(root, "b.txt", with_fields(entry_stat(root, "b.txt"), { [10] = 0 }))
  put(root, ".git/index.lock", "")
  assert(#assert(repo:status()).unstaged == 0)
  assert(entry_stat(root, "b.txt")[10] == 0, "the index is as it was")
  assert(Fs.read(root .. "/.git/index.lock") == "", "the lock is another's")
end

--- `ignored` lists what the tree's own `.gitignore` files ignore: files by path, a whole directory once as `dir/`, a
--- tracked file never, and a rule a deeper file negates not at all. No `info/exclude` is read.
local function test_ignored_lists_what_the_trees_gitignore_files_ignore(tmp: string)
  local root = scratch(tmp)
  put(root, ".gitignore", "*.log\nout/\n")
  put(root, "dir/.gitignore", "!keep.log\n")
  put(root, "x.log", "x\n")
  put(root, "dir/y.log", "y\n")
  put(root, "dir/keep.log", "k\n")
  put(root, "out/gen.txt", "g\n")
  put(root, "src/other.txt", "o\n")
  assert(Fs.write(root .. "/.git/info/exclude", "src/\n"))
  put(root, "vendor/lib/a.log", "nested\n")
  assert(Fs.mkdirs(root .. "/vendor/lib/.git/objects"))
  assert(Fs.mkdirs(root .. "/vendor/lib/.git/refs"))
  put(root, "vendor/lib/.git/HEAD", "ref: refs/heads/main\n")
  local repo = assert(Git.open(root, { plain = true }))
  local found = assert(repo:ignored())
  assert(table.concat(found, ",") == "dir/y.log,out/,x.log", table.concat(found, ","))
end

--- Add and commit make the commit git makes of the same change with the
--- same names and dates: the same id, so the same bytes in each object.
--- Status is clean after it, HEAD's reflog names it, and a second
--- commit reads the index the first wrote.
local function test_commit_is_one_git_accepts(tmp: string)
  local root = scratch(tmp)
  put(root, "a.txt", "changed\n")
  put(root, "dir/new/d.txt", "added\n")
  put(root, "dir.txt", "sorts between dir and dir-x\n")
  assert(Fs.remove(root .. "/dir-x/c.txt"))
  local repo = assert(Git.open(root))
  assert(repo:add({ "a.txt", "dir/new/d.txt", "dir.txt", "dir-x/c.txt" }))
  local oid = assert(repo:commit({ message = "made by cosmic.git", author = WHO, committer = WHO }))
  assert(oid == "4afaf17e8a8dd182ebd58047766757406b6b4fdc", oid)
  local made = assert(repo:commit_info(oid))
  assert(made.tree == "ed90be39df3b0bed713c95135719991dda99ec3f", made.tree)
  assert(made.parents[1] == THIRD)
  assert(clean(assert(repo:status())))
  assert(repo:head()! == oid)
  local blob = assert(repo:read(at(repo, made.tree, "dir/new/d.txt")!))
  assert(blob.data == "added\n", blob.data)
  local reflog = assert(Fs.read(root .. "/.git/logs/HEAD"))
  assert(reflog:find(THIRD .. " " .. oid .. " Test <test@example.com> 1767225900 +0000\tcommit: made by cosmic.git\n", 1,
    true) ~= nil, reflog)
  put(root, "a.txt", "again\n")
  assert(repo:add({ "a.txt" }))
  local after = assert(repo:commit({ message = "after", author = WHO, committer = WHO }))
  assert(repo:rev("HEAD~1")! == oid and repo:head()! == after)
end

--- `merge_base` names the newest commit two histories share, `shallow` reads the `shallow` file, and `files` lists
--- every file of a commit by its path.
local function test_merge_base_shallow_and_files(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  assert(repo:merge_base("HEAD", "HEAD~2")! == FIRST)
  assert(repo:merge_base("HEAD~2", "HEAD")! == FIRST)
  assert(repo:merge_base("HEAD", "HEAD")! == THIRD)
  -- A branch that left at the second commit, and a commit on main after it.
  put(root, ".git/refs/heads/side", SECOND .. "\n")
  put(root, "a.txt", "main moved\n")
  assert(repo:add({ "a.txt" }))
  local moved = assert(repo:commit({ message = "moved", author = WHO, committer = WHO }))
  assert(repo:merge_base("main", "side")! == SECOND)
  assert(repo:merge_base("side", moved)! == SECOND)
  assert(not repo:shallow())
  put(root, ".git/shallow", FIRST .. "\n")
  local cut = assert(Git.open(root))
  assert(cut:shallow())
  local files = assert(repo:files("HEAD~3"))
  assert(files["a.txt"]!.oid == FIRST_A and files["a.txt"]!.mode == "100644" and files["a.txt"]!.name == "a.txt")
  local now = assert(repo:files("HEAD"))
  assert(now["dir/b.txt"] ~= nil and now["dir-x/c.txt"] ~= nil and now["dir"] == nil)
  local refused, _ = repo:merge_base("HEAD", "no-such-branch")
  assert(refused == nil)
end

--- Writes a commit of the empty tree as a loose object of the repository at `root`, with `parents` and the
--- committer time `time`, as `git commit-tree` does, and returns its oid.
local function raw_commit(root: string, parents: {string}, time: integer): string
  local tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  local lines: mut {string} = { "tree " .. tree }
  for _, parent in ipairs(parents) do
    lines[#lines + 1] = "parent " .. parent
  end
  local who = "Test <test@example.com> " .. tostring(time) .. " +0000"
  lines[#lines + 1] = "author " .. who
  lines[#lines + 1] = "committer " .. who
  local body = table.concat(lines, "\n") .. "\n\nm" .. tostring(time) .. "\n"
  local whole = "commit " .. tostring(#body) .. "\0" .. body
  local oid = Codec.hex(assert(Hash.sha1dc(whole)))
  local dir = root .. "/.git/objects/" .. oid:sub(1, 2)
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/" .. oid:sub(3), assert(Compress.encode("zlib", whole)), 0x124))
  return oid
end

--- With clock skew a base's descendant can be older than its ancestor: `merge_base` still names the base git does (the
--- newest of equally good ones in a criss-cross merge), and an empty `shallow` file marks a shallow repository.
local function test_merge_base_with_skew_and_criss_cross(tmp: string)
  local root = tmp .. "/skew"
  empty(root, "main")
  local o = raw_commit(root, {}, 1000)
  local b = raw_commit(root, { o }, 2000)
  local f = raw_commit(root, { o }, 1500)
  local e = raw_commit(root, { b }, 50)
  local d = raw_commit(root, { e, f }, 100000)
  local a = raw_commit(root, { b }, 5000)
  local repo = assert(Git.open(root, { plain = true }))
  -- Old-timed e hides the base b behind f, which reaches o first.
  assert(repo:merge_base(a, d)! == b)
  assert(repo:merge_base(d, a)! == b)
  local x = raw_commit(root, { o }, 2000)
  local y = raw_commit(root, { o }, 2100)
  local m1 = raw_commit(root, { x, y }, 3000)
  local m2 = raw_commit(root, { y, x }, 3100)
  assert(repo:merge_base(m1, m2)! == y)
  assert(repo:merge_base(m2, m1)! == y)
  assert(not repo:shallow())
  put(root, ".git/shallow", "")
  assert(assert(Git.open(root, { plain = true })):shallow())
end

--- Runs the Teal `chunk` in a child of this program, in `cwd`, with `env` added to its environment and `args` as its
--- `...`, and returns what it wrote to stdout: how a test sets the process environment (TZ, GIT_DIR, HOME).
local function with_env(chunk: string, args: {string}, env: {string:string}, cwd: string): string
  local started = fixture.lua(chunk, args, { timeout_ns = Child.FOREVER, cwd = cwd, env = env, stdout = "capture" })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.ok, tostring(ran.stderr))
  return ran.stdout or ""
end

--- `ignored` reads core.ignorecase from the repository's own files: a user's global configuration changes nothing, and
--- the repository's own setting folds the rules' case and the tracked paths' case.
local function test_ignored_ignores_the_global_ignorecase(tmp: string)
  local root = tmp .. "/fold"
  empty(root, "main")
  put(root, ".gitignore", "*.log\nOut/\n")
  put(root, "x.LOG", "x\n")
  put(root, "OUT/gen.txt", "g\n")
  put(root, "home/.gitconfig", "[core]\n\tignorecase = true\n")
  local chunk = 'local Git = require("cosmic.git") local Fs = require("cosmic.fs") ' ..
    'local found = assert(assert(Git.open(..., { plain = true })):ignored()) assert(Fs.stdout:write(table.concat(found, ",")))'
  local plain = with_env(chunk, { root }, { HOME = tmp .. "/nowhere" }, tmp)
  local from_home = with_env(chunk, { root }, { HOME = tmp .. "/fold/home", GIT_CONFIG_GLOBAL = tmp .. "/fold/home/.gitconfig" }, tmp)
  assert(plain == "" and from_home == plain, plain .. " | " .. from_home)
  local folded = tmp .. "/folded"
  empty(folded, "main")
  put(folded, ".git/config", "[core]\n\trepositoryformatversion = 0\n\tignorecase = true\n")
  put(folded, ".gitignore", "*.log\nOut/\n")
  put(folded, "x.LOG", "x\n")
  put(folded, "OUT/gen.txt", "g\n")
  local found = assert(assert(Git.open(folded, { plain = true })):ignored())
  assert(table.concat(found, ",") == "OUT/,x.LOG", table.concat(found, ","))
end

--- The environment says where the repository is and what zone a commit is written in: GIT_DIR from a directory outside
--- the tree, and TZ in the commit's offset.
local function test_git_dir_and_tz_in_the_environment(tmp: string)
  local root = tmp .. "/env"
  empty(root, "main")
  put(root, "a.txt", "a\n")
  local chunk = 'local Git = require("cosmic.git") local Fs = require("cosmic.fs") ' ..
    'local repo = assert(Git.open()) assert(repo:add({ "a.txt" })) ' ..
    'local oid = assert(repo:commit({ message = "m", allow_empty = true })) ' ..
    'assert(Fs.stdout:write(assert(repo:commit_info(oid)).committer.tz))'
  local elsewhere = tmp .. "/elsewhere"
  assert(Fs.mkdirs(elsewhere))
  local tz = with_env(chunk, {}, { GIT_DIR = root .. "/.git", GIT_WORK_TREE = root, TZ = "PST8" }, elsewhere)
  assert(tz == "-0800", tz)
  local utc = with_env(chunk, {}, { GIT_DIR = root .. "/.git", GIT_WORK_TREE = root, TZ = "UTC0" }, elsewhere)
  assert(utc == "+0000", utc)
end

--- A submodule as `git submodule add` makes one: its files under the superproject's .git/modules, `core.worktree` there
--- naming its directory and the .git file there naming them. It opens as any repository, and a linked worktree of it
--- does. One whose `core.worktree` names another directory is refused, whoever wrote it.
local function test_open_a_submodule_that_git_made(tmp: string)
  local top = assert(Fs.absolute(tmp)) .. "/super"
  empty(top, "main")
  local made = scratch(tmp)
  local sub = top .. "/app/sub"
  local gitdir = top .. "/.git/modules/app/sub"
  assert(Fs.mkdirs(Fs.dirname(gitdir)))
  assert(Fs.mkdirs(Fs.dirname(sub)))
  assert(Fs.rename(made .. "/.git", gitdir))
  assert(Fs.rename(made, sub))
  put(sub, ".git", "gitdir: ../../.git/modules/app/sub\n")
  local config = assert(Fs.read(gitdir .. "/config"))
  local function names(worktree: string)
    put(gitdir, "config", config .. "[core]\n\tworktree = " .. worktree .. "\n")
  end
  names("../../../../app/sub")
  local repo = assert(Git.open(sub, { plain = true }))
  assert(repo.worktree == sub and repo:head() == THIRD, repo.worktree)
  assert(assert(Git.open(sub .. "/dir", { plain = true })).worktree == sub)
  put(sub, "new.txt", "new\n")
  assert(repo:add({ "new.txt" }))
  assert(repo:commit({ message = "in a submodule", author = WHO, committer = WHO }))
  local st = assert(repo:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "status is not clean")
  -- A linked worktree has the submodule's config, which names the main one.
  local wt = assert(repo:worktree_add(tmp .. "/wt", THIRD))
  assert(assert(Git.open(tmp .. "/wt", { plain = true })):head() == THIRD)
  local none, why = wt:worktree_add(sub, "HEAD")
  assert(none == nil and tostring(why):find("main worktree", 1, true) ~= nil, tostring(why))
  -- With extensions.worktreeConfig git takes core.worktree for the linked one too.
  put(gitdir, "config", assert(Fs.read(gitdir .. "/config")) .. "[extensions]\n\tworktreeConfig = true\n")
  assert(Git.open(sub, { plain = true }))
  local other, other_why = Git.open(tmp .. "/wt", { plain = true })
  assert(other == nil and tostring(other_why):find("core.worktree is ../../../../app/sub, not", 1, true) ~= nil,
    tostring(other_why))
  -- Its own config.worktree names it, a relative path from its own files.
  put(gitdir, "worktrees/wt/config.worktree", "[core]\n\tworktree = " .. string.rep("../", 7) .. "wt\n")
  assert(Git.open(tmp .. "/wt", { plain = true }))
  for _, elsewhere in ipairs({ "../../../..", tmp, "../../../../app/none", "." }) do
    names(elsewhere)
    local refused, trouble = Git.open(sub, { plain = true })
    assert(refused == nil and tostring(trouble):find("core.worktree is " .. elsewhere, 1, true) ~= nil, tostring(trouble))
  end
end

--- The main worktree is kept from a removal of a linked one it is in, wherever its config names it: a submodule's, by
--- the config or the config.worktree that `git sparse-checkout` moves the name to.
local function test_worktree_remove_keeps_a_main_worktree_its_config_names(tmp: string)
  local made = scratch(tmp)
  local top = assert(Fs.absolute(tmp))
  local gitdir = top .. "/modules/sub"
  assert(Fs.mkdirs(top .. "/modules"))
  assert(Fs.rename(made .. "/.git", gitdir))
  put(made, ".git", "gitdir: " .. gitdir .. "\n")
  local config = assert(Fs.read(gitdir .. "/config"))
  put(gitdir, "config", config .. "[core]\n\tworktree = " .. made .. "\n")
  local repo = assert(Git.open(made, { plain = true }))
  assert(repo:worktree_add(top .. "/big", "HEAD"))
  local from = assert(repo:worktree_add(top .. "/other", "HEAD"))
  assert(Fs.rename(made, top .. "/big/main"))
  local named = "[core]\n\tworktree = " .. top .. "/big/main\n"
  local function kept()
    local gone, why = from:worktree_remove(top .. "/big", { force = true })
    assert(gone == nil and tostring(why):find("main worktree", 1, true) ~= nil, tostring(why))
    assert(assert(Fs.status(top .. "/big/main/a.txt")).exists)
  end
  put(gitdir, "config", config .. named)
  kept()
  put(gitdir, "config", config .. "[extensions]\n\tworktreeConfig = true\n")
  put(gitdir, "config.worktree", named)
  kept()
  -- A config that cannot be read names no main worktree: nothing is removed, and the worktrees are still listed.
  put(gitdir, "config.worktree", "worktree\n")
  assert(#assert(from:worktrees()) == 2)
  assert(#assert(from:worktree_prune()) == 0)
  assert(from:worktree_remove(top .. "/big", { force = true }) == nil)
  assert(assert(Fs.status(top .. "/big/main/a.txt")).exists)
end

--- Where the common directory is named .git and its config names another directory than the one it is in, that one is
--- the main worktree.
local function test_worktree_remove_keeps_the_main_worktree_of_a_dot_git_elsewhere(tmp: string)
  local made = scratch(tmp)
  local top = assert(Fs.absolute(tmp))
  local repo = assert(Git.open(made, { plain = true }))
  assert(repo:worktree_add(top .. "/big", "HEAD"))
  local from = assert(repo:worktree_add(top .. "/other", "HEAD"))
  put(top, "big/main/a.txt", "mine\n")
  local config = assert(Fs.read(made .. "/.git/config"))
  put(made, ".git/config", config .. "[core]\n\tworktree = " .. top .. "/big/main\n")
  local gone, why = from:worktree_remove(top .. "/big", { force = true })
  assert(gone == nil and tostring(why):find("main worktree", 1, true) ~= nil, tostring(why))
  assert(Fs.read(top .. "/big/main/a.txt") == "mine\n")
end

--- An index with one submodule entry (mode 160000) and no checksum, which `read_index` accepts: `status` names the
--- submodule modified once its checked-out commit differs from the recorded one.
local function test_status_of_a_gitlink(tmp: string)
  local root = tmp .. "/link"
  empty(root, "main")
  local recorded = string.rep("ab", 20)
  local path = "sub"
  local entry = string.pack(">I4I4I4I4I4I4I4I4I4I4c20I2", 0, 0, 0, 0, 0, 0, 0xE000 | 0, 0, 0, 0,
    assert(Codec.unhex(recorded)), #path) .. path .. "\0"
  entry = entry .. string.rep("\0", (8 - #entry % 8) % 8)
  assert(Fs.write(root .. "/.git/index", "DIRC" .. string.pack(">I4I4", 2, 1) .. entry .. string.rep("\0", 20)))
  local function sub_head(commit: string)
    put(root, "sub/.git/HEAD", commit .. "\n")
    assert(Fs.mkdirs(root .. "/sub/.git/objects"))
    assert(Fs.mkdirs(root .. "/sub/.git/refs"))
  end
  sub_head(recorded)
  local at_rest = assert(assert(Git.open(root, { plain = true })):status())
  for _, c in ipairs(at_rest.unstaged) do
    assert(c.path ~= "sub", "at_rest submodule listed " .. c.kind)
  end
  sub_head(string.rep("cd", 20))
  local moved = assert(assert(Git.open(root, { plain = true })):status())
  local kinds: mut {string} = {}
  for _, c in ipairs(moved.unstaged) do
    kinds[#kinds + 1] = c.kind .. " " .. c.path
  end
  assert(table.concat(kinds, ",") == "modified sub", table.concat(kinds, ","))
  -- A .git without objects is no repository, so git does not call the
  -- submodule modified.
  assert(Fs.remove_tree(root .. "/sub/.git/objects"))
  local bare_head = assert(assert(Git.open(root, { plain = true })):status())
  for _, c in ipairs(bare_head.unstaged) do
    assert(c.path ~= "sub", "a .git of a HEAD alone listed " .. c.kind)
  end
  assert(Fs.remove_tree(root .. "/sub"))
  put(root, "sub", "a file\n")
  local replaced = assert(assert(Git.open(root, { plain = true })):status())
  assert(replaced.unstaged[1]!.kind == "typechange" and #replaced.untracked == 0)
  assert(Fs.remove(root .. "/sub"))
  assert(Fs.symlink("elsewhere", root .. "/sub"))
  replaced = assert(assert(Git.open(root, { plain = true })):status())
  assert(replaced.unstaged[1]!.kind == "typechange" and #replaced.untracked == 0)
end

--- `diff` writes what `git diff HEAD` writes of the same changes (made here, and held as a literal): a modified, a new,
--- an empty, a binary, a linked, an unterminated and a deleted file, and a mode change; a directory names its changes.
local function test_diff_is_what_git_writes(tmp: string)
  local root = scratch(tmp)
  put(root, "a.txt", "changed\n")
  put(root, "new.txt", "n\n")
  put(root, "empty.txt", "")
  put(root, "bin.dat", "bin\0x\n")
  put(root, "nonl.txt", "no newline")
  assert(Fs.symlink("a.txt", root .. "/link"))
  assert(Fs.remove(root .. "/dir-x/c.txt"))
  assert(Fs.chmod(root .. "/dir/b.txt", 0x1ED))
  local repo = assert(Git.open(root))
  assert(repo:add({ "new.txt", "empty.txt", "link", "bin.dat", "nonl.txt" }))
  local expected = table.concat({
    "diff --git a/a.txt b/a.txt\n",
    "index 9a72323..5ea2ed4 100644\n",
    "--- a/a.txt\n",
    "+++ b/a.txt\n",
    "@@ -1,2 +1 @@\n",
    "-one\n",
    "-more\n",
    "+changed\n",
    "diff --git a/bin.dat b/bin.dat\n",
    "new file mode 100644\n",
    "index 0000000..67d4ba2\n",
    "Binary files /dev/null and b/bin.dat differ\n",
    "diff --git a/dir-x/c.txt b/dir-x/c.txt\n",
    "deleted file mode 100644\n",
    "index 2bdf67a..0000000\n",
    "--- a/dir-x/c.txt\n",
    "+++ /dev/null\n",
    "@@ -1 +0,0 @@\n",
    "-three\n",
    "diff --git a/dir/b.txt b/dir/b.txt\n",
    "old mode 100644\n",
    "new mode 100755\n",
    "diff --git a/empty.txt b/empty.txt\n",
    "new file mode 100644\n",
    "index 0000000..e69de29\n",
    "diff --git a/link b/link\n",
    "new file mode 120000\n",
    "index 0000000..8d14cbf\n",
    "--- /dev/null\n",
    "+++ b/link\n",
    "@@ -0,0 +1 @@\n",
    "+a.txt\n",
    "\\ No newline at end of file\n",
    "diff --git a/new.txt b/new.txt\n",
    "new file mode 100644\n",
    "index 0000000..8ba3a16\n",
    "--- /dev/null\n",
    "+++ b/new.txt\n",
    "@@ -0,0 +1 @@\n",
    "+n\n",
    "diff --git a/nonl.txt b/nonl.txt\n",
    "new file mode 100644\n",
    "index 0000000..20cbb4d\n",
    "--- /dev/null\n",
    "+++ b/nonl.txt\n",
    "@@ -0,0 +1 @@\n",
    "+no newline\n",
    "\\ No newline at end of file\n",
  })
  local got = assert(repo:diff())
  assert(got == expected, got)
  local under = assert(repo:diff({ "dir-x", "dir/" }))
  assert(under:find("diff --git a/dir-x/c.txt b/dir-x/c.txt\ndeleted file mode 100644\n", 1, true) == 1, under)
  assert(under:find("old mode 100644\nnew mode 100755\n", 1, true) ~= nil and under:find("a.txt", 1, true) == nil, under)
  -- "." names every path; a file staged and put back as HEAD has it is not a change.
  assert(assert(repo:diff({ "." })) == got)
  assert(assert(repo:diff({ "./" })) == got)
end

--- Names git writes in quotes, as `git diff HEAD` of git 2.43 wrote them: no name forges a line of the diff.
local function test_diff_quotes_names_as_git_does(tmp: string)
  local root = scratch(tmp)
  local names = { "a\n+++ b/x", "a b", "q\"", "\xC3\xA9", "\x01\x7F\t" }
  for _, name in ipairs(names) do
    put(root, name, "x\n")
  end
  local repo = assert(Git.open(root))
  assert(repo:add(names))
  local function headers(): string
    local found: mut {string} = {}
    for line in assert(assert(Git.open(root)):diff()):gmatch("([^\n]*)\n") do
      if line:find("^diff") ~= nil or line:find("^%+%+%+") ~= nil then
        found[#found + 1] = line .. "\n"
      end
    end
    return table.concat(found)
  end
  local quoted = headers()
  assert(quoted == [[
diff --git "a/\001\177\t" "b/\001\177\t"
+++ "b/\001\177\t"
diff --git "a/a\n+++ b/x" "b/a\n+++ b/x"
+++ "b/a\n+++ b/x"	
diff --git a/a b b/a b
+++ b/a b	
diff --git "a/q\"" "b/q\""
+++ "b/q\""
diff --git "a/\303\251" "b/\303\251"
+++ "b/\303\251"
]], quoted)
  local config = assert(Fs.read(root .. "/.git/config"))
  put(root, ".git/config", config .. "[core]\n\tquotePath = false\n")
  local plain = headers()
  assert(plain:find("diff --git a/\xC3\xA9 b/\xC3\xA9\n+++ b/\xC3\xA9\n", 1, true) ~= nil, plain)
  assert(plain:find('+++ "b/a\\n+++ b/x"\t\n', 1, true) ~= nil, plain)
end

--- `branch` makes a branch at HEAD and moves HEAD to it, as `git switch -c` does: the next commit lands there and the
--- branch left behind stays. A branch that exists, a name git refuses and an unborn HEAD are refused.
local function test_branch_moves_head_to_a_new_branch(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  assert(repo:branch("agent/work", WHO))
  assert(repo:head_ref()! == "refs/heads/agent/work")
  assert(repo:head()! == THIRD and clean(assert(repo:status())))
  local reflog = assert(Fs.read(root .. "/.git/logs/HEAD"))
  assert(reflog:find(THIRD .. " " .. THIRD .. " Test <test@example.com> 1767225900 +0000\tcheckout: moving from main to agent/work\n",
    1, true) ~= nil, reflog)
  local made = assert(Fs.read(root .. "/.git/logs/refs/heads/agent/work"))
  assert(made:find("\tbranch: Created from HEAD\n", 1, true) ~= nil, made)
  put(root, "a.txt", "on the branch\n")
  assert(repo:add({ "a.txt" }))
  local oid = assert(repo:commit({ message = "on the branch", author = WHO, committer = WHO }))
  assert(repo:rev("agent/work")! == oid and repo:rev("main")! == THIRD)
  for _, bad in ipairs({ "main", "agent/work", "", "-x", "a..b", "HEAD", "a b" }) do
    local refused, why = repo:branch(bad, WHO)
    assert(refused == nil, bad)
    assert(tostring(why):find("git: ", 1, true) ~= nil, tostring(why))
    if bad == "main" or bad == "agent/work" then
      assert(tostring(why):find("the branch " .. bad .. " exists", 1, true) ~= nil, tostring(why))
    end
  end
  local unborn = tmp .. "/unborn"
  empty(unborn, "trunk")
  local none, none_why = assert(Git.open(unborn)):branch("x", WHO)
  assert(none == nil and tostring(none_why):find("no commit", 1, true) ~= nil, tostring(none_why))
end

--- The first commit of an unborn branch has no parent and an initial
--- reflog line.
local function test_first_commit_of_an_empty_repository(tmp: string)
  local root = tmp .. "/empty"
  empty(root, "trunk")
  put(root, "x.txt", "x\n")
  local repo = assert(Git.open(root))
  assert(repo:head()! == false)
  assert(repo:add({ "x.txt" }))
  local oid = assert(repo:commit({ message = "root", author = WHO, committer = WHO }))
  assert(oid == "62db62a29621bbcfca3f6c6c42e710d0a120c510", oid)
  assert(repo:rev("trunk")! == oid)
  local reflog = assert(Fs.read(root .. "/.git/logs/HEAD"))
  assert(reflog:find("\tcommit (initial): root\n", 1, true) ~= nil, reflog)
end

--- What it refuses: an empty commit, a directory to add, a path in
--- `.git` or outside, a repository with an extension it does not know.
local function test_refusals(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  local none, none_why = repo:commit({ message = "nothing" })
  assert(none == nil and tostring(none_why):find("nothing", 1, true) ~= nil, tostring(none_why))
  local empty_oid = assert(repo:commit({ message = "empty on purpose", allow_empty = true }))
  local made = assert(repo:commit_info(empty_oid))
  assert(made.tree == assert(repo:commit_info(THIRD)).tree and made.parents[1] == THIRD)
  local dir, dir_why = repo:add({ "dir" })
  assert(dir == nil, tostring(dir_why))
  local inside, inside_why = repo:add({ ".git/config" })
  assert(inside == nil, tostring(inside_why))
  local outside, outside_why = repo:add({ "../elsewhere" })
  assert(outside == nil, tostring(outside_why))
  local alone, alone_why = Git.open(tmp)
  assert(alone == nil, tostring(alone_why))
  local config = assert(Fs.read(root .. "/.git/config"))
  assert(Fs.write(root .. "/.git/config", (config:gsub("repositoryformatversion = 0", "repositoryformatversion = 1")) ..
      "[extensions]\n\tunheardof = true\n"))
  local strange, strange_why = Git.open(root)
  assert(strange == nil and tostring(strange_why):find("unheardof", 1, true) ~= nil, tostring(strange_why))
end

--- A `.git` directory with no HEAD is no repository, as for git: the error says so, not that a file of it is missing.
local function test_an_empty_dot_git_is_no_repository(tmp: string)
  local dir = tmp .. "/emptygit"
  assert(Fs.mkdirs(dir .. "/.git"))
  local repo, why = Git.open(dir, { plain = true })
  assert(repo == nil and tostring(why):find("not inside a git worktree", 1, true) ~= nil, tostring(why))
end

--- The refusals a hostile worktree or repository meets: a path through
--- a link, `.git` in another spelling (HFS+ ignorable code points
--- included), a linked `.gitmodules`, a HEAD
--- that names a file outside refs/, and an identity that would forge a
--- header line.
local function test_hostile_inputs_are_refused(tmp: string)
  local root = scratch(tmp)
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  assert(Fs.write(tmp .. "/elsewhere/secret", "secret\n"))
  assert(Fs.symlink(tmp .. "/elsewhere", root .. "/linked"))
  local repo = assert(Git.open(root))
  local through, through_why = repo:add({ "linked/secret" })
  assert(through == nil and tostring(through_why):find("symbolic link", 1, true) ~= nil, tostring(through_why))
  for _, path in ipairs({ ".GIT/config", "dir/.Git./x", "GIT~1/config", "dir/../a.txt", "./",
      ".g\u{200c}it/config", "\u{feff}.Git/hooks/pre-commit", "dir/.gi\u{206f}t\u{202e}/x",
      ".git::$INDEX_ALLOCATION/config", "git~1:stream/config" }) do
    local got, why = repo:add({ path })
    local said = tostring(why)
    assert(got == nil and (said:find("path holds", 1, true) ~= nil or said:find("empty path", 1, true) ~= nil),
      path .. ": " .. said)
  end
  for _, name in ipairs({ ".gitmodules", ".git\u{200d}modules", "GITMOD~2", "gi7eba~1", ".gitmodules:x" }) do
    assert(Fs.symlink("a.txt", root .. "/" .. name))
    local modules, modules_why = repo:add({ name })
    assert(modules == nil and tostring(modules_why):find(".gitmodules may not be a symbolic link", 1, true) ~= nil,
      name .. ": " .. tostring(modules_why))
    assert(Fs.remove(root .. "/" .. name))
  end
  local forged, forged_why = repo:commit({ message = "forged", allow_empty = true,
    author = { name = "Test", email = "t@example.com>\ncommitter Evil <e@example.com", time = 1, tz = "+0000" } })
  assert(forged == nil and tostring(forged_why):find("identity", 1, true) ~= nil, tostring(forged_why))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/../config\n"))
  local head, head_why = repo:head()
  assert(head == nil and tostring(head_why):find("malformed", 1, true) ~= nil, tostring(head_why))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(repo:head()! == THIRD)
end

--- Each part rule of a path, alone, on files that are there: `.git`
--- in another case (as a case-folding file system reads it) or with a
--- trailing dot or space (as Windows reads it), its 8.3 name, a `.` or
--- `..` part through a real directory, an empty part, and a NUL. Nothing
--- reaches the index. Each name is apart from the repository's own
--- `.git` on a file system that folds case.
local function test_add_refuses_each_hostile_part_of_a_path_that_exists(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  local before = assert(Fs.read(root .. "/.git/index"))
  for _, case in ipairs({
      { "dir/.GIT/x", '".GIT" part' }, { "dir/.Git/hooks/x", '".Git" part' }, { "GIT~1/config", '"GIT~1" part' },
      { "dir/.git./x", '".git." part' }, { "dir/.git /x", '".git " part' }, { "dir/.GIT. ./x", '".GIT. ." part' },
  }) do
    local path, want = case[1]!, case[2]!
    put(root, path, "hostile\n")
    local got, why = repo:add({ path })
    assert(got == nil and tostring(why):find(want, 1, true) ~= nil, path .. ": " .. tostring(why))
  end
  -- dir/b.txt is the scratch repository's, so each of these names a file that is there.
  for _, case in ipairs({
      { "dir/../a.txt", '".." part' }, { "dir/./b.txt", '"." part' }, { "dir//b.txt", "empty part" },
      { "a.txt\0x", "NUL" },
  }) do
    local path, want = case[1]!, case[2]!
    local got, why = repo:add({ path })
    assert(got == nil and tostring(why):find(want, 1, true) ~= nil, path .. ": " .. tostring(why))
  end
  assert(assert(Fs.read(root .. "/.git/index")) == before)
end

--- What a hostile store, config or index holds is refused where it is
--- read: an object name that is no name (a path out of the store), a
--- loose object whose header says another size than it holds, a HEAD
--- naming a malformed ref where a commit reads it, includes that nest
--- deeper than git allows or read too many files, a ref storage other
--- than files, and an index extension git requires that is not known.
local function test_a_hostile_store_config_and_index_are_refused(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  local none, why = repo:read("../../../config")
  assert(none == nil and tostring(why):find("not an object name", 1, true) ~= nil, tostring(why))
  local text = "blob 9\0abc"
  local oid = Codec.hex(Hash.digest("unsafe-sha1", text))
  put(root, ".git/objects/" .. oid:sub(1, 2) .. "/" .. oid:sub(3), assert(Compress.encode("zlib", text)))
  none, why = repo:read(oid)
  assert(none == nil and tostring(why):find("loose object size mismatch", 1, true) ~= nil, tostring(why))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/../config\n"))
  local made, made_why = repo:commit({ message = "on a malformed HEAD", allow_empty = true })
  assert(made == nil and tostring(made_why):find("HEAD names a malformed ref", 1, true) ~= nil, tostring(made_why))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  local config = assert(Fs.read(root .. "/.git/config"))
  put(root, ".git/loop.inc", "[include]\n\tpath = loop.inc\n")
  assert(Fs.write(root .. "/.git/config", config .. "[include]\n\tpath = loop.inc\n"))
  local deep, deep_why = Git.open(root)
  assert(deep == nil and tostring(deep_why):find("nest deeper than git allows", 1, true) ~= nil, tostring(deep_why))
  assert(Fs.write(root .. "/.git/config", config .. "[include]\n" .. string.rep("\tpath = absent.inc\n", 1001)))
  local wide, wide_why = Git.open(root)
  assert(wide == nil and tostring(wide_why):find("read more than 1000 in all", 1, true) ~= nil, tostring(wide_why))
  assert(Fs.write(root .. "/.git/config", (config:gsub("repositoryformatversion = 0", "repositoryformatversion = 1")) ..
      "[extensions]\n\trefStorage = reftable\n"))
  local tabled, tabled_why = Git.open(root)
  assert(tabled == nil and tostring(tabled_why):find("ref storage reftable is not supported", 1, true) ~= nil,
    tostring(tabled_why))
  assert(Fs.write(root .. "/.git/config", config))
  -- A lowercase signature is an extension git requires readers to know,
  -- one with no bytes of its own at the index's end too.
  for _, payload in ipairs({ "", "xyz" }) do
    local body = "DIRC" .. string.pack(">I4I4", 2, 0) .. "abcd" .. string.pack(">I4", #payload) .. payload
    assert(Fs.write(root .. "/.git/index", body .. Hash.digest("unsafe-sha1", body)))
    local status, status_why = assert(Git.open(root)):status()
    assert(status == nil and tostring(status_why):find('index extension "abcd" is not supported', 1, true) ~= nil,
      tostring(status_why))
  end
  -- An index another tool wrote, with a .gitmodules that is a link, or
  -- a path that holds a backslash: no tree or commit is made of it.
  for _, bad in ipairs({ { path = ".gitmodules", mode = 0xA000, want = ".gitmodules that is a symbolic link" },
      { path = "a\\b", mode = 0x81A4, want = "path holds a backslash" },
      { path = "../outside", mode = 0x81A4, want = "path holds a \"..\" part" } }) do
    local entry = string.pack(">I4I4I4I4I4I4I4I4I4I4c20I2", 0, 0, 0, 0, 0, 0, bad.mode, 0, 0, 0,
      assert(Codec.unhex(oid)), #bad.path) .. bad.path .. "\0"
    entry = entry .. string.rep("\0", (8 - #entry % 8) % 8)
    assert(Fs.write(root .. "/.git/index", "DIRC" .. string.pack(">I4I4", 2, 1) .. entry .. string.rep("\0", 20)))
    local opened = assert(Git.open(root))
    local tree, tree_why = opened:write_tree()
    assert(tree == nil and tostring(tree_why):find(bad.want, 1, true) ~= nil, tostring(tree_why))
    local commit, commit_why = opened:commit({ message = "from a hostile index", allow_empty = true })
    assert(commit == nil and tostring(commit_why):find(bad.want, 1, true) ~= nil, tostring(commit_why))
    if bad.mode ~= 0xA000 then
      local status, status_why = opened:status()
      assert(status == nil and tostring(status_why):find(bad.want, 1, true) ~= nil, tostring(status_why))
    end
  end
  -- An index left mid-merge, a path at stage 2: no tree is made of it.
  local path = "a.txt"
  local entry = string.pack(">I4I4I4I4I4I4I4I4I4I4c20I2", 0, 0, 0, 0, 0, 0, 0x81A4, 0, 0, 0,
    assert(Codec.unhex(oid)), (2 << 12) | #path) .. path .. "\0"
  entry = entry .. string.rep("\0", (8 - #entry % 8) % 8)
  assert(Fs.write(root .. "/.git/index", "DIRC" .. string.pack(">I4I4", 2, 1) .. entry .. string.rep("\0", 20)))
  local merging = assert(Git.open(root))
  local tree, tree_why = merging:write_tree()
  assert(tree == nil and tostring(tree_why):find("the index has unmerged paths: a.txt", 1, true) ~= nil, tostring(tree_why))
end

--- A linked worktree, as `git worktree add --detach` makes one: its
--- files under worktrees/<name> in git's layout, HEAD detached at the
--- commit, the commit's files written and status clean; a path taken,
--- not empty or the repository's own is refused; remove refuses changes
--- unless forced; prune takes out a worktree whose directory is gone
--- and leaves a locked one.
local function test_worktree_add_remove_and_prune(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  local path = tmp .. "/wt"
  local wt = assert(repo:worktree_add(path, "HEAD~1"))
  -- As the files name them: with no link on the way.
  path = assert(Fs.absolute(path))
  local admin = repo.commondir .. "/worktrees/wt"
  assert(Fs.read(path .. "/.git") == "gitdir: " .. admin .. "\n")
  assert(Fs.read(admin .. "/gitdir") == path .. "/.git\n")
  assert(Fs.read(admin .. "/commondir") == "../..\n")
  assert(Fs.read(admin .. "/HEAD") == SECOND .. "\n")
  assert(not assert(Fs.status(admin .. "/locked")).exists)
  assert(wt:head() == SECOND and wt:head_ref() == false)
  for file, e in pairs(assert(repo:files(SECOND))) do
    assert(Fs.read(path .. "/" .. file) == assert(repo:read(e.oid)).data, file)
  end
  local st = assert(wt:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "status is not clean")
  -- Opened again from its directory, it is the same worktree.
  local again = assert(Git.open(path, { plain = true }))
  assert(again:head() == SECOND and again.commondir == repo.commondir)
  local listed = assert(repo:worktrees())
  assert(#listed == 1 and listed[1]!.name == "wt" and listed[1]!.path == path)
  -- Refused: a path a worktree is at, one that is not empty, the repository's own.
  local none, why = repo:worktree_add(path, "HEAD")
  assert(none == nil and tostring(why):find("already the worktree wt", 1, true) ~= nil, tostring(why))
  put(tmp, "full/x", "x\n")
  none, why = repo:worktree_add(tmp .. "/full", "HEAD")
  assert(none == nil and tostring(why):find("is not empty", 1, true) ~= nil, tostring(why))
  none, why = repo:worktree_add(root .. "/.git/inside", "HEAD")
  assert(none == nil and tostring(why):find("own files", 1, true) ~= nil, tostring(why))
  none, why = repo:worktree_add(tmp .. "/nowhere", "no-such-rev")
  assert(none == nil)
  assert(not assert(Fs.status(tmp .. "/nowhere")).exists)
  -- A second of the same name is numbered; an empty directory is taken.
  assert(Fs.mkdirs(tmp .. "/other/wt"))
  local second = assert(repo:worktree_add(tmp .. "/other/wt", THIRD))
  assert(second:head() == THIRD and Fs.read(tmp .. "/other/wt/.git") == "gitdir: " .. repo.commondir .. "/worktrees/wt1\n")
  -- Remove refuses an untracked file unless forced.
  put(path, "scratch.txt", "mine\n")
  local kept, kept_why = repo:worktree_remove(path)
  assert(kept == nil and tostring(kept_why):find("{ force = true }", 1, true) ~= nil, tostring(kept_why))
  assert(Fs.read(path .. "/scratch.txt") == "mine\n")
  assert(repo:worktree_remove(path, { force = true }))
  assert(not assert(Fs.status(path)).exists and not assert(Fs.status(admin)).exists)
  local refused, refused_why = repo:worktree_remove(root)
  assert(refused == nil and tostring(refused_why):find("no linked worktree", 1, true) ~= nil, tostring(refused_why))
  -- Prune: a worktree whose directory is gone goes; a locked one stays.
  local third = tmp .. "/third"
  assert(repo:worktree_add(third, "HEAD"))
  assert(Fs.write(repo.commondir .. "/worktrees/wt1/locked", "on a removable disk\n"))
  assert(Fs.remove_tree(third))
  assert(Fs.remove_tree(tmp .. "/other/wt"))
  local pruned = assert(repo:worktree_prune())
  assert(#pruned == 1 and pruned[1] == "third", table.concat(pruned, ","))
  local left = assert(repo:worktrees())
  assert(#left == 1 and left[1]!.name == "wt1" and left[1]!.locked == "on a removable disk\n")
  assert(not assert(Fs.status(repo.commondir .. "/worktrees/third")).exists)
  local locked, locked_why = repo:worktree_remove(tmp .. "/other/wt", { force = true })
  assert(locked == nil and tostring(locked_why):find("locked: on a removable disk", 1, true) ~= nil, tostring(locked_why))
end

--- Worktree files another tool wrote, or that were changed by hand, as
--- git reads them: a gitdir file with CRLF or a blank line names a live
--- worktree, a locked that is no file still locks, and a failure after
--- the worktree's files are made takes out what it made and leaves an
--- empty directory given to it. Remove refuses a modified file, a .git
--- that is a link or names other files, and a worktree file that names
--- a directory holding the main worktree; it takes out the files of a
--- worktree whose directory is gone.
local function test_worktree_files_written_by_others(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  local common = repo.commondir
  local live = tmp .. "/live"
  assert(repo:worktree_add(live, "HEAD"))
  live = assert(Fs.absolute(live))
  assert(Fs.write(common .. "/worktrees/live/gitdir", live .. "/.git\r\n\n"))
  assert(#assert(repo:worktree_prune()) == 0)
  assert(assert(repo:worktrees())[1]!.path == live)
  -- A locked that is a directory still locks.
  local held = tmp .. "/held"
  assert(repo:worktree_add(held, "HEAD"))
  assert(Fs.mkdirs(common .. "/worktrees/held/locked"))
  assert(Fs.remove_tree(held))
  assert(#assert(repo:worktree_prune()) == 0)
  assert(assert(Fs.status(common .. "/worktrees/held")).exists)
  assert(Fs.remove_tree(common .. "/worktrees/held"))
  -- A failure after its files are made (a blob the store lacks) takes
  -- them out, and an empty directory given stays, empty.
  local broken = GitFixture.loose_commit(root, { { "100644", "gone.txt", string.rep("ab", 20) } })
  assert(Fs.mkdirs(tmp .. "/given"))
  local none, why = repo:worktree_add(tmp .. "/given", broken)
  assert(none == nil, "a worktree of a commit whose blob is missing")
  assert(#assert(Fs.list(tmp .. "/given")) == 0, tostring(why))
  assert(not assert(Fs.status(common .. "/worktrees/given")).exists)
  -- Remove refuses a modified tracked file unless forced.
  local name = next(assert(repo:files("HEAD")))!
  assert(Fs.write(live .. "/" .. name, "changed\n"))
  local kept, kept_why = repo:worktree_remove(live)
  assert(kept == nil and tostring(kept_why):find("{ force = true }", 1, true) ~= nil, tostring(kept_why))
  -- A .git that is a link, or that names another worktree's files, is refused.
  local other = tmp .. "/other"
  assert(repo:worktree_add(other, "HEAD"))
  local dotgit = assert(Fs.read(live .. "/.git"))
  assert(Fs.remove(live .. "/.git"))
  assert(Fs.symlink(other .. "/.git", live .. "/.git"))
  local linked, linked_why = repo:worktree_remove(live, { force = true })
  assert(linked == nil and tostring(linked_why):find("not a regular file", 1, true) ~= nil, tostring(linked_why))
  assert(Fs.remove(live .. "/.git"))
  assert(Fs.write(live .. "/.git", "gitdir: " .. common .. "/worktrees/other\n"))
  local crossed, crossed_why = repo:worktree_remove(live, { force = true })
  assert(crossed == nil and tostring(crossed_why):find("not the worktree's files", 1, true) ~= nil, tostring(crossed_why))
  assert(Fs.write(live .. "/.git", dotgit))
  -- A worktree file that names the directory holding the main worktree.
  assert(Fs.mkdirs(common .. "/worktrees/evil"))
  assert(Fs.write(common .. "/worktrees/evil/gitdir", tmp .. "/.git\n"))
  local evil, evil_why = repo:worktree_remove(tmp, { force = true })
  assert(evil == nil and tostring(evil_why):find("main worktree", 1, true) ~= nil, tostring(evil_why))
  assert(assert(Fs.status(root .. "/.git")).exists)
  assert(Fs.remove_tree(common .. "/worktrees/evil"))
  -- A worktree whose directory is gone: its files are taken out.
  assert(Fs.remove_tree(other))
  assert(repo:worktree_remove(other))
  assert(not assert(Fs.status(common .. "/worktrees/other")).exists)
  assert(repo:worktree_remove(live, { force = true }))
end

--- Untracked files as `git status -uall` lists them: ignore rules from
--- `.gitignore` at each level, `info/exclude`, negation, anchors,
--- directory-only rules and `**`, a nested repository, and a tracked
--- file turned into a directory.
local function test_untracked_agrees_with_git(tmp: string)
  local root = scratch(tmp)
  put(root, ".gitignore", "*.log\n!keep.log\ninternal/build/\n/top-only\ndeep/**/x\n# a comment\n\\#hash\n")
  put(root, "keep.log", "kept\n")
  put(root, "drop.log", "dropped\n")
  put(root, "internal/build/out", "built\n")
  put(root, "top-only", "ignored at the top\n")
  put(root, "dir/top-only", "not ignored below\n")
  put(root, "deep/a/b/x", "ignored\n")
  put(root, "deep/x", "ignored too\n")
  put(root, "deep/y", "kept\n")
  put(root, "#hash", "ignored\n")
  put(root, "dir/.gitignore", "*.tmp\n!/dir-only.tmp\n")
  put(root, "dir/a.tmp", "ignored\n")
  put(root, "dir/dir-only.tmp", "kept\n")
  put(root, "dir-x/excluded", "excluded\n")
  put(root, ".git/info/exclude", "excluded\n")
  put(root, "nested/x.txt", "nested\n")
  empty(root .. "/nested", "main")
  assert(Fs.remove(root .. "/a.txt"))
  put(root, "a.txt/inside", "a file where a file was\n")
  local status = assert(assert(Git.open(root)):status())
  local want = ".gitignore,a.txt/inside,deep/y,dir/.gitignore,dir/dir-only.tmp,dir/top-only,keep.log,nested/"
  assert(table.concat(status.untracked, ",") == want, table.concat(status.untracked, ","))
  local unstaged: mut {string} = {}
  for _, c in ipairs(status.unstaged) do
    unstaged[#unstaged + 1] = c.kind .. " " .. c.path
  end
  assert(table.concat(unstaged, ",") == "deleted a.txt", table.concat(unstaged, ","))
end

--- Config as git reads it: a value continued over lines, `include`,
--- and `includeIf` on the gitdir and the branch.
local function test_config_includes_agree_with_git(tmp: string)
  local root = scratch(tmp)
  put(root, ".git/extra.inc", "[user]\n\tname = Inc\\\n luded\n")
  put(root, ".git/branch.inc", "[user]\n\temail = branch@example.com\n")
  put(root, ".git/never.inc", "[user]\n\temail = never@example.com\n")
  local config = assert(Fs.read(root .. "/.git/config"))
  assert(Fs.write(root .. "/.git/config", config ..
      "[include]\n\tpath = extra.inc\n" ..
      "[includeIf \"gitdir:" .. Fs.absolute(root)! .. "/\"]\n\tpath = branch.inc\n" ..
      "[includeIf \"onbranch:other\"]\n\tpath = never.inc\n"))
  local repo = assert(Git.open(root))
  put(root, "a.txt", "by an included identity\n")
  assert(repo:add({ "a.txt" }))
  assert(repo:commit({ message = "included" }))
  local got = author(root)
  assert(got == "Inc luded <branch@example.com>", got)
end

--- What git's untracked list leaves out or keeps where it is easy to
--- differ: a .gitignore that is a symbolic link (git reads none), POSIX
--- classes, a bracket left open (it matches nothing), a BOM, and a
--- `.git` file that names no repository (the directory is walked).
local function test_untracked_edge_cases_agree_with_git(tmp: string)
  local root = scratch(tmp)
  put(root, "secret", "*\n")
  put(root, "linked/f", "kept, as git reads no linked .gitignore\n")
  assert(Fs.symlink("../secret", root .. "/linked/.gitignore"))
  put(root, ".gitignore", "\xEF\xBB\xBFbom\n[[:digit:]]x\n[a-\n*[\n[[:nonsense:]]y\n")
  put(root, "bom", "ignored, past the BOM\n")
  put(root, "1x", "ignored\n")
  put(root, "[a-", "kept\n")
  put(root, "a[", "kept\n")
  put(root, "zy", "kept\n")
  put(root, "fake/.git", "gitdir: /nonexistent\n")
  put(root, "fake/f", "listed, as fake is no repository\n")
  local status = assert(assert(Git.open(root)):status())
  local want = ".gitignore,[a-,a[,fake/f,linked/.gitignore,linked/f,secret,zy"
  assert(table.concat(status.untracked, ",") == want, table.concat(status.untracked, ","))
end

--- A config value as git 2.46 and later reads it (CRLF, whitespace in
--- and around quotes, a continuation), a line git refuses, and an
--- `includeIf` gitdir pattern that names the gitdir itself rather than
--- below it. (Before 2.46, git read each whitespace byte between words
--- as one space.)
local function test_config_values_agree_with_git(tmp: string)
  local root = scratch(tmp)
  local base = assert(Fs.read(root .. "/.git/config"))
  local function name(extra: string): string?
    assert(Fs.write(root .. "/.git/config", base .. extra))
    local repo, _ = Git.open(root)
    if repo == nil then return nil end
    put(root, "a.txt", "changed for " .. extra .. "\n")
    assert(repo:add({ "a.txt" }))
    assert(repo:commit({ message = "values" }))
    return author(root)
  end
  for _, case in ipairs({
      { "[user]\r\n\tname = a \\\r\n\tb\r\n", "a \tb" },
      { "[user]\n\tname = a \\\n\tb\n", "a \tb" },
      { "[user]\n\tname = \"x  \"  y \t# a comment\n", "x    y" },
      { "[user]\n\tname = \"\"  lead\n", "lead" },
  }) do
    local config, want = case[1]!, case[2]! .. " <test@example.com>"
    local got = name(config)
    assert(got == want, (config:gsub("\n", "\\n")) .. ": " .. tostring(got) .. " against " .. want)
  end
  for _, case in ipairs({ "[user]\n\tna\\\nme = a\n", "[user\\\n]\n\tname = a\n", "[user]\n\t9name = a\n" }) do
    local got = name(case)
    assert(got == nil, case .. ": read as " .. tostring(got))
  end
  put(root, ".git/i.inc", "[user]\n\tname = Included\n")
  local got = name("[includeIf \"gitdir:./\"]\n\tpath = i.inc\n")
  assert(got == "Test <test@example.com>", tostring(got))
end

--- Each word git reads as false turns core.filemode off, so a file made
--- executable is no change; a number reads as its truth.
local function test_config_false_words_turn_filemode_off(tmp: string)
  local root = scratch(tmp)
  local base = assert(Fs.read(root .. "/.git/config"))
  assert(Fs.chmod(root .. "/a.txt", 0x1ED))
  local function changed(value: string): boolean
    assert(Fs.write(root .. "/.git/config", base .. "[core]\n\tfilemode = " .. value .. "\n"))
    local st = assert(assert(Git.open(root)):status())
    return #st.unstaged > 0
  end
  for _, word in ipairs({ "false", "No", "off", "", "0" }) do
    assert(not changed(word), word)
  end
  for _, word in ipairs({ "true", "1" }) do
    assert(changed(word), word)
  end
end

--- A pack whose index cannot be read is skipped: the rest of the store
--- still reads, and a missing object names the skipped pack.
local function test_a_damaged_pack_index_is_skipped(tmp: string)
  local root = scratch(tmp)
  put(root, ".git/objects/pack/pack-0000000000000000000000000000000000000000.idx", "not an index")
  local repo = assert(Git.open(root))
  assert(repo:rev("HEAD~2")! == FIRST)
  assert(repo:read(FIRST))
  local _, why = repo:read(string.rep("1", 40))
  assert(tostring(why):find("skipped", 1, true) ~= nil, tostring(why))
end

--- Commit holds the index's lock: while git holds it, commit is
--- refused and leaves the lock and HEAD as they were.
local function test_commit_waits_for_no_index_lock(tmp: string)
  local root = scratch(tmp)
  put(root, ".git/index.lock", "")
  local repo = assert(Git.open(root))
  local made, why = repo:commit({ message = "locked out", allow_empty = true })
  assert(made == nil and tostring(why):find("lock", 1, true) ~= nil, tostring(why))
  assert(Fs.read(root .. "/.git/index.lock")! == "")
  assert(repo:head()! == THIRD)
  assert(Fs.remove(root .. "/.git/index.lock"))
  assert(repo:commit({ message = "unlocked", allow_empty = true }))
  local lock, _ = Fs.read(root .. "/.git/index.lock")
  assert(lock == nil)
end

--- A repository whose `index.version` is 4 keeps it: `add` writes version 4 with prefix-compressed paths, and the
--- index reads back, so status is clean and a commit holds every path.
local function test_index_version_4_round_trips(tmp: string)
  local root = tmp .. "/v4"
  empty(root, "main")
  local config = assert(Fs.read(root .. "/.git/config"))
  put(root, ".git/config", config .. "[index]\n\tversion = 4\n")
  put(root, "dir/sub/one.txt", "1\n")
  put(root, "dir/sub/two.txt", "2\n")
  put(root, "dir/subx.txt", "3\n")
  put(root, "a.txt", "a\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "dir/sub/one.txt", "dir/sub/two.txt", "dir/subx.txt", "a.txt" }))
  local raw = assert(Fs.read(root .. "/.git/index"))
  assert(raw:sub(1, 8) == "DIRC\0\0\0\4", "not index version 4")
  -- A first entry that drops more bytes of the path before it than any path has, in a count of many bytes.
  local head, rest = raw:sub(1, 12 + 62), raw:sub(12 + 62 + 2, -21)
  local hostile = head .. ("\xff"):rep(9) .. "\x7f" .. rest
  assert(Fs.write(root .. "/.git/index", hostile .. Hash.digest("unsafe-sha1", hostile)))
  local _, malformed = assert(Git.open(root)):status()
  assert(tostring(malformed):find("index entry is malformed", 1, true) ~= nil, tostring(malformed))
  assert(Fs.write(root .. "/.git/index", raw))
  local again = assert(Git.open(root))
  local before = assert(again:status())
  assert(#before.staged == 4 and #before.unstaged == 0, "staged " .. tostring(#before.staged))
  local oid = assert(again:commit({ message = "v4", author = WHO, committer = WHO }))
  local made = assert(again:commit_info(oid))
  assert(at(again, made.tree, "dir/sub/two.txt") ~= nil)
  assert(at(again, made.tree, "dir/subx.txt") ~= nil)
  -- A later add keeps the version it read.
  put(root, "dir/sub/one.txt", "changed\n")
  assert(again:add({ "dir/sub/one.txt" }))
  assert(assert(Fs.read(root .. "/.git/index")):sub(1, 8) == "DIRC\0\0\0\4")
  assert(clean(assert(assert(Git.open(root)):status())) == false)
  assert(#assert(assert(Git.open(root)):status()).staged == 1)
end

--- What `git update-index --split-index` left (git 2.43), after a, b and d/c were added and then a was changed, b
--- taken out and f added: the index, and the shared index it names.
local SPLIT_INDEX <const> = "4449524300000002000000036b2a08882de7ccf16b2a08882de7ccf10000fe00000dc1e1000081a4000000000000000000000003" ..
  "c1827f07e114c20547dc6a7296588870a4b5b62c000000006b2a08882d806ed56b2a08882d806ed50000fe00000dc201000081a4" ..
  "000000000000000000000002f2ad6c76f0115a6ba5b00456a849810e7ec0af20000000006b2a08882e678c026b2a08882e678c02" ..
  "0000fe00000dc213000081a40000000000000000000000026a69f92020f5df77af6e8813ff1232493383b708000166006c696e6b" ..
  "0000004cb5994fc6d9664a708e3c465d1a9471c639103f8c00000002000000020000000200000000000000000000000200000000" ..
  "000000030000000200000002000000000000000000000005000000005452454500000033003320310a6eaf86fbb6b9b9e4a7b555" ..
  "a0f7ec287e46207a0364003120300a1933da329284aca10dab8dc2fdd54213acd39be5678e2fb792910e85092d56816181ccee6f" ..
  "b0c59d"
local SHARED_INDEX <const> = "4449524300000002000000036b2a08882d806ed56b2a08882d806ed50000fe00000dc1e1000081a4000000000000000000000002" ..
  "78981922613b2afb6025042ff6bd878ac1994e85000161006b2a08882d806ed56b2a08882d806ed50000fe00000dc1f1000081a4" ..
  "00000000000000000000000261780798228d17af2d34fce4cfbdf35556832472000162006b2a08882d806ed56b2a08882d806ed5" ..
  "0000fe00000dc201000081a4000000000000000000000002f2ad6c76f0115a6ba5b00456a849810e7ec0af200003642f63000000" ..
  "00000000b5994fc6d9664a708e3c465d1a9471c639103f8c"
local SHARED_NAME <const> = "sharedindex.b5994fc6d9664a708e3c465d1a9471c639103f8c"

--- A split index reads as git reads it: the shared entries less those deleted, with those replaced, and those added.
--- `git write-tree` gave the tree. An add then writes the index whole, naming no shared one.
local function test_a_split_index_reads_as_git_reads_it(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  for path, text in pairs({ ["a"] = "a2\n", ["d/c"] = "c\n", ["f"] = "f\n" }) do
    put(root, path, text)
  end
  put(root, ".git/index", Codec.unhex(SPLIT_INDEX)!)
  put(root, ".git/" .. SHARED_NAME, Codec.unhex(SHARED_INDEX)!)
  local repo = assert(Git.open(root))
  assert(repo:write_tree()! == "6eaf86fbb6b9b9e4a7b555a0f7ec287e46207a03")
  put(root, "b", "back\n")
  assert(repo:add({ "b" }))
  assert(not assert(Fs.read(root .. "/.git/index")):find("link", 1, true), "the index is still split")
  assert(Fs.remove(root .. "/.git/" .. SHARED_NAME))
  local st = assert(repo:status())
  assert(#st.staged == 4 and #st.unstaged == 0 and #st.untracked == 0, tostring(#st.staged))
end

--- A split index is refused where its shared index is missing, is another's bytes, or is named by a link extension that
--- is cut short, names an entry the shared index lacks, or goes with entries it does not count.
local function test_a_damaged_split_index_is_refused(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local whole, shared = Codec.unhex(SPLIT_INDEX)!, Codec.unhex(SHARED_INDEX)!
  local link_at = assert(whole:find("link", 1, true))
  local length = string.unpack(">I4", whole, link_at + 4)
  local link = whole:sub(link_at + 8, link_at + 7 + length)
  local function refused(index: string, beside: string?, want: string)
    local body = index:sub(1, -21)
    put(root, ".git/index", body .. Hash.digest("unsafe-sha1", body))
    assert(Fs.remove(root .. "/.git/" .. SHARED_NAME))
    if beside ~= nil then put(root, ".git/" .. SHARED_NAME, beside) end
    local status, why = assert(Git.open(root)):status()
    assert(status == nil and tostring(why):find(want, 1, true) ~= nil, want .. ": " .. tostring(why))
  end
  local function linked(bytes: string): string
    return whole:sub(1, link_at + 3) .. string.pack(">s4", bytes) .. whole:sub(link_at + 8 + length)
  end
  refused(whole, nil, "No such file")
  refused(whole, shared:sub(1, -21) .. string.rep("\0", 20), "not the one its name says")
  refused(linked(link:sub(1, 19)), shared, "link extension is malformed")
  refused(linked(link:sub(1, -2)), shared, "link extension is malformed")
  refused(linked(link .. "x"), shared, "link extension is malformed")
  -- No bitmaps: the entries with no path replace nothing.
  refused(linked(link:sub(1, 20)), shared, "link extension is malformed")
  refused(linked(string.rep("\0", 20)), shared, "link extension is malformed")
  local function bitmaps(deletes: {integer}, replaces: {integer}): string
    local parts: mut {string} = { link:sub(1, 20) }
    for _, words in ipairs({ deletes, replaces }) do
      parts[#parts + 1] = string.pack(">I4I4", 3, #words)
      for _, word in ipairs(words) do
        parts[#parts + 1] = string.pack(">i8", word)
      end
      parts[#parts + 1] = string.pack(">I4", 0)
    end
    return table.concat(parts)
  end
  -- One literal word after a marker, as git writes it, reads.
  local literal = 1 << 33
  put(root, ".git/index", (function(): string
    local body = linked(bitmaps({ literal, 2 }, { literal, 5 })):sub(1, -21)
    return body .. Hash.digest("unsafe-sha1", body)
  end)())
  assert(assert(Git.open(root)):write_tree()! == "6eaf86fbb6b9b9e4a7b555a0f7ec287e46207a03")
  -- An entry past the shared index's three, a run of 2^32 - 1 words of set bits, and a word that is not there.
  refused(linked(bitmaps({ literal, 8 }, { literal, 5 })), shared, "link extension is malformed")
  refused(linked(bitmaps({ 0x1FFFFFFFF }, { literal, 5 })), shared, "link extension is malformed")
  refused(linked(bitmaps({ literal * 2, 2 }, { literal, 5 })), shared, "link extension is malformed")
  -- One replacement more, and one fewer, than the entries with no path.
  refused(linked(bitmaps({ literal, 0 }, { literal, 7 })), shared, "link extension is malformed")
  refused(linked(bitmaps({ literal, 2 }, { literal, 1 })), shared, "link extension is malformed")
end

--- Puts `extensions` at the end of the index at `root`.
local function extend_index(root: string, extensions: string)
  local body = assert(Fs.read(root .. "/.git/index")):sub(1, -21) .. extensions
  assert(Fs.write(root .. "/.git/index", body .. Hash.digest("unsafe-sha1", body)))
end

--- What follows the entries of the index at `root`, less the checksum.
local function extensions_of(root: string): string
  local data = assert(Fs.read(root .. "/.git/index"))
  local offset = 13
  for _ = 1, string.unpack(">I4", data, 9) do
    local nul = assert(data:find("\0", offset + 62, true))
    offset = offset + ((nul - offset + 8) // 8) * 8
  end
  return data:sub(offset, -21)
end

local function ext(signature: string, data: string): string
  return string.pack(">c4s4", signature, data)
end

--- A write of the index keeps the extensions that hold: a status that writes back stat data keeps the cache tree, the
--- resolve-undo list and the untracked cache as they are; an add of a tracked file marks its directories' trees not
--- known, and no other; one of a new file drops the untracked cache; and one of a file where a directory was drops the
--- directory's tree. What git makes of each was checked with git 2.43.
local function test_an_index_write_keeps_the_extensions_that_hold(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  for _, path in ipairs({ "a", "d/b", "d/e/c", "f/g" }) do
    put(root, path, path .. "\n")
  end
  local repo = assert(Git.open(root))
  assert(repo:add({ "a", "d/b", "d/e/c", "f/g" }))
  assert(extensions_of(root) == "")
  local one, two, three, four = string.rep("1", 20), string.rep("2", 20), string.rep("3", 20), string.rep("4", 20)
  local tree = ext("TREE", "\0" .. "4 2\n" .. one .. "d\0" .. "2 1\n" .. two .. "e\0" .. "1 0\n" .. three ..
      "f\0" .. "1 0\n" .. four)
  local others = ext("REUC", "undo") .. ext("UNTR", "cache")
  extend_index(root, tree .. ext("FSMN", "token") .. others)
  set_entry_stat(root, "a", with_fields(entry_stat(root, "a"), { [10] = 0 }))
  assert(#assert(repo:status()).unstaged == 0)
  assert(entry_stat(root, "a")[10] == 2, "status wrote no index")
  assert(extensions_of(root) == tree .. others)
  put(root, "d/b", "changed\n")
  assert(repo:add({ "d/b" }))
  local kept = ext("TREE", "\0" .. "-1 2\n" .. "d\0" .. "-1 1\n" .. "e\0" .. "1 0\n" .. three ..
      "f\0" .. "1 0\n" .. four)
  assert(extensions_of(root) == kept .. others)
  put(root, "new", "new\n")
  assert(repo:add({ "new" }))
  assert(extensions_of(root) == kept .. ext("REUC", "undo"))
  assert(Fs.remove_tree(root .. "/d"))
  put(root, "d", "a file\n")
  assert(repo:add({ "d" }))
  assert(extensions_of(root) == ext("TREE", "\0" .. "-1 1\n" .. "f\0" .. "1 0\n" .. four) .. ext("REUC", "undo"))
  assert(repo:write_tree())
  -- One cut short is dropped.
  extend_index(root, "")
  local entries_end = assert(Fs.read(root .. "/.git/index")):sub(1, -21 - #extensions_of(root))
  put(root, ".git/index", entries_end .. string.rep("\0", 20))
  extend_index(root, ext("TREE", "\0" .. "4 2\n" .. one))
  put(root, "a", "again\n")
  assert(repo:add({ "a" }))
  assert(extensions_of(root) == "")
end

--- The umask alone cuts the modes of what a commit and a new worktree
--- make, as in git: 002 leaves them to the group, 077 to no one else.
local function test_the_umask_cuts_each_mode(tmp: string)
  local before = sys.umask(2)
  local _ <close> = Defer.new(function() sys.umask(before) end)
  for _, mask in ipairs({ 2, 0x3f }) do
    sys.umask(mask)
    local root = tmp .. "/repo" .. tostring(mask)
    local top_of_worktree = tmp .. "/wt" .. tostring(mask)
    empty(root, "main")
    put(root, "a", "a\n")
    put(root, "sub/run", "#!/bin/sh\n")
    assert(sys.chmod(root .. "/sub/run", 0x1c0))
    local repo = assert(Git.open(root))
    --- The files and directories beneath `top`, `top` itself as "".
    local function beneath(top: string): mut {string:boolean}
      local names: mut {string:boolean} = { [""] = true }
      for _, name in ipairs(assert(Fs.walk(top, { skip = function(dir: string): boolean
        names[dir] = true
        return false
      end }))) do
        names[name] = true
      end
      return names
    end
    local had = beneath(root)
    assert(repo:add({ "a", "sub/run" }))
    assert(repo:commit({ message = "one", author = WHO, committer = WHO }))
    assert(repo:worktree_add(top_of_worktree, "HEAD"))
    local function check(top: string, made: {string:boolean}, was: {string:boolean}): integer
      local n = 0
      for name in pairs(made) do
        if was[name] == nil then
          n = n + 1
          local st = assert(Fs.stat(top .. "/" .. name))
          local want = 0x1b6
          if st.kind == "dir" or name == "sub/run" then
            want = 0x1ff
          elseif name:find("^%.git/objects/") ~= nil then
            want = 0x124
          end
          want = want & ~mask
          assert((st.mode & 0xfff) == want, string.format("%s/%s is %o, not %o", top, name, st.mode & 0xfff, want))
        end
      end
      return n
    end
    assert(check(root, beneath(root), had) > 20, "too little was made")
    assert(check(top_of_worktree, beneath(top_of_worktree), {}) == 5, "the worktree holds .git, a, sub and sub/run")
  end
end

--- core.sharedRepository gives the index the mode git gives it: what the group or all may do is added to the umask's
--- mode, and an octal mode stands alone.
local function test_shared_repository_gives_the_index_its_mode(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "a", "a\n")
  local config = assert(Fs.read(root .. "/.git/config"))
  local plain = 0
  local function mode(value: string): integer
    put(root, ".git/config", config .. "[core]\n\tsharedRepository" .. value .. "\n")
    assert(assert(Git.open(root)):add({ "a" }))
    return assert(Fs.stat(root .. "/.git/index")).mode & 0xFFF
  end
  plain = mode(" = umask")
  -- What the umask leaves of 0666, as git's lock files start.
  local fd = assert(sys.open(tmp .. "/made", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x1b6))
  assert(sys.close(fd))
  assert(plain == (assert(Fs.stat(tmp .. "/made")).mode & 0xFFF))
  for _, value in ipairs({ " = false", " = 0" }) do
    assert(mode(value) == plain, value)
  end
  for value, want in pairs({ [" = group"] = 0x1B0, [" = true"] = 0x1B0, [""] = 0x1B0, [" = 1"] = 0x1B0,
      [" = all"] = 0x1B4, [" = world"] = 0x1B4, [" = everybody"] = 0x1B4, [" = 2"] = 0x1B4 }) do
    assert(mode(value) == (plain | want), value .. " gave " .. string.format("%o", mode(value)))
  end
  assert(mode(" = 0640") == 0x1A0 and mode(" = 0660") == 0x1B0, "an octal mode")
  put(root, ".git/config", config .. "[core]\n\tsharedRepository = 0060\n")
  local added, why = assert(Git.open(root)):add({ "a" })
  assert(added == nil and tostring(why):find("core.sharedRepository is 0060", 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(root .. "/.git/index.lock")).exists, "the lock is left")
end

--- core.sharedRepository gives what git shares of a repository the mode git gives it: loose objects, packs, refs, reflogs,
--- a linked worktree's HEAD, and each directory made for them, with its setgid bit. One that was there keeps its mode.
local function test_shared_repository_covers_the_store_and_the_logs(tmp: string)
  -- A system may refuse the setgid bit, or drop it, where the directory's group is not this user's.
  assert(Fs.mkdirs(tmp .. "/probe"))
  assert(sys.chmod(tmp .. "/probe", 0x1F8))
  local _, _ = sys.chmod(tmp .. "/probe", 0x5F8)
  local refused = 0x400 & ~assert(Fs.stat(tmp .. "/probe")).mode
  local packs = "testdata/git/scratch/dotgit/objects/pack/"
  local pack = ""
  for _, name in ipairs(assert(Fs.list(packs))) do
    if name:sub(-5) == ".pack" then pack = assert(Fs.read(packs .. name)) end
  end
  for value, want in pairs({ ["group"] = { dir = 0x5F8, file = 0x1B0, object = 0x120 },
      ["all"] = { dir = 0x5FD, file = 0x1B4, object = 0x124 }, ["0640"] = { dir = 0x5E8, file = 0x1A0, object = 0x120 },
      ["0600"] = { dir = 0x1C0, file = 0x180, object = 0x100 } }) do
    local root = tmp .. "/" .. value
    empty(root, "main")
    local config = assert(Fs.read(root .. "/.git/config"))
    put(root, ".git/config", config .. "[core]\n\tsharedRepository = " .. value .. "\n")
    local before = assert(Fs.stat(root .. "/.git/refs/heads")).mode
    put(root, "a", value .. "\n")
    local repo = assert(Git.open(root))
    assert(repo:add({ "a" }))
    local oid = assert(repo:commit({ message = "one", author = WHO, committer = WHO }))
    assert(repo:branch("x/y", WHO))
    assert(repo:index_pack(pack))
    assert(repo:worktree_add(tmp .. "/p-" .. value .. "/wt-" .. value, "HEAD"))
    --- Raises unless `path` has the bits a named value adds, or exactly those of an octal one.
    local function has(path: string, bits: integer)
      local mode = assert(Fs.stat(root .. "/.git/" .. path)).mode & 0xFFF
      assert(if value:sub(1, 1) == "0" then mode == bits else (mode & bits) == bits end,
        value .. " " .. path .. " " .. string.format("%o", mode))
    end
    local object = "objects/" .. oid:sub(1, 2)
    for _, dir in ipairs({ object, "objects/pack", "logs", "logs/refs/heads", "logs/refs/heads/x", "refs/heads/x", "worktrees" }) do
      has(dir, (want.dir & ~refused) | (before & 0x400))
    end
    for _, dir in ipairs({ "p-" .. value, "p-" .. value .. "/wt-" .. value }) do
      has("../../" .. dir, (want.dir & ~refused) | (before & 0x400))
    end
    for _, file in ipairs({ "index", "logs/HEAD", "logs/refs/heads/main", "refs/heads/main", "refs/heads/x/y",
        "worktrees/wt-" .. value .. "/HEAD", "worktrees/wt-" .. value .. "/index" }) do
      has(file, want.file)
    end
    has(object .. "/" .. oid:sub(3), want.object)
    for _, name in ipairs(assert(Fs.list(root .. "/.git/objects/pack"))) do
      has("objects/pack/" .. name, want.object)
      assert((assert(Fs.stat(root .. "/.git/objects/pack/" .. name)).mode & 0x92) == 0, name .. " is writable")
    end
    assert(assert(Fs.stat(root .. "/.git/refs/heads")).mode == before, "a directory that was there")
    assert(sys.chmod(root .. "/.git/logs/HEAD", 0x1A4))
    put(root, "a", "two\n")
    assert(repo:add({ "a" }))
    assert(repo:commit({ message = "two", author = WHO, committer = WHO }))
    has("logs/HEAD", want.file)
  end
  -- The mode is set before the file has its name, so a mode refused leaves no file.
  local root = tmp .. "/refused"
  empty(root, "main")
  assert(Fs.mkdirs(root .. "/.git/objects/pack"))
  put(root, ".git/config", assert(Fs.read(root .. "/.git/config")) .. "[core]\n\tsharedRepository = 0040\n")
  local kept, why = assert(Git.open(root)):index_pack(pack)
  assert(kept == nil and tostring(why):find("core.sharedRepository is 0040", 1, true) ~= nil, tostring(why))
  assert(#assert(Fs.list(root .. "/.git/objects/pack")) == 0, "a file is left")
end

--- A checkout records what the tree holds and the stat data of the file it wrote, with no second read of it: where
--- core.filemode is off an executable stays one, and no entry is smudged.
local function test_a_checkout_records_the_trees_entries(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, "run", "#!/bin/sh\n")
  put(root, "d/plain", "text\n")
  assert(sys.chmod(root .. "/run", 0x1ed))
  assert(Fs.symlink("run", root .. "/link"))
  local repo = assert(Git.open(root))
  assert(repo:add({ "run", "d/plain", "link" }))
  assert(repo:commit({ message = "one", author = WHO, committer = WHO }))
  put(root, ".git/config", assert(Fs.read(root .. "/.git/config")) .. "[core]\n\tfilemode = false\n")
  local wt = assert(assert(Git.open(root)):worktree_add(tmp .. "/wt", "HEAD"))
  local st = assert(wt:status())
  assert(#st.staged == 0 and #st.unstaged == 0 and #st.untracked == 0, "staged " .. tostring(#st.staged))
  assert((assert(Fs.stat(tmp .. "/wt/run")).mode & 0x40) ~= 0)
end

--- A file added where a directory was takes the directory's entries out of the index, and one added beneath what was a
--- file takes that file's; entries whose names only start alike stay.
local function test_an_add_replaces_a_directory_and_a_file(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local paths = { "a/b/c", "a/b/d", "a/b.txt", "a/bb/c", "x", "xy" }
  for _, path in ipairs(paths) do
    put(root, path, path)
  end
  local repo = assert(Git.open(root))
  assert(repo:add(paths))
  assert(Fs.remove_tree(root .. "/a/b"))
  put(root, "a/b", "file")
  assert(Fs.remove(root .. "/x"))
  put(root, "x/y/z", "deep")
  assert(repo:add({ "a/b", "x/y/z" }))
  local staged: mut {string} = {}
  local st = assert(repo:status())
  for _, c in ipairs(st.staged) do
    staged[#staged + 1] = c.path
  end
  assert(table.concat(staged, " ") == "a/b a/b.txt a/bb/c x/y/z xy", table.concat(staged, " "))
  assert(#st.unstaged == 0)
end

--- The changes `status` tells at `root`, as `git status --porcelain -uall` tells them, one letter for each kind.
local function told(root: string): string
  local st = assert(assert(Git.open(root)):status())
  local out: mut {string} = {}
  for _, c in ipairs(st.staged) do
    out[#out + 1] = "staged " .. c.kind .. " " .. c.path
  end
  for _, c in ipairs(st.unstaged) do
    out[#out + 1] = c.kind .. " " .. c.path
  end
  for _, path in ipairs(st.untracked) do
    out[#out + 1] = "untracked " .. path
  end
  return table.concat(out, ", ")
end

--- A directory that a link or a file replaced holds none of its files, wherever the link leads, and a file that a
--- directory replaced is gone. Each path status lists can be given to `add`, which stages what git's does.
local function test_what_replaces_a_directory_or_a_file(tmp: string)
  local root = scratch(tmp)
  assert(Fs.rename(root .. "/dir", tmp .. "/away"))
  assert(Fs.symlink("../away", root .. "/dir"))
  assert(Fs.remove_tree(root .. "/dir-x"))
  put(root, "dir-x", "a file\n")
  assert(Fs.remove(root .. "/a.txt"))
  put(root, "a.txt/in", "x\n")
  assert(told(root) == "deleted a.txt, deleted dir-x/c.txt, deleted dir/b.txt, untracked a.txt/in, untracked dir, " ..
      "untracked dir-x", told(root))
  local repo = assert(Git.open(root))
  local diff = assert(repo:diff())
  assert(diff:find("diff --git a/dir/b.txt b/dir/b.txt\ndeleted file mode 100644\n", 1, true) ~= nil, diff)
  local made, why = repo:add({ "dir/other.txt" })
  assert(made == nil and tostring(why):find("symbolic link", 1, true) ~= nil, tostring(why))
  assert(repo:add({ "a.txt", "dir-x/c.txt", "dir/b.txt", "a.txt/in", "dir", "dir-x" }))
  assert(told(root) == "staged deleted a.txt, staged added a.txt/in, staged added dir, staged added dir-x, " ..
      "staged deleted dir-x/c.txt, staged deleted dir/b.txt", told(root))
  -- With no file of the directory named, the file it replaced goes all the same.
  local other = tmp .. "/other"
  empty(other, "main")
  put(other, "f", "x\n")
  local second = assert(Git.open(other))
  assert(second:add({ "f" }))
  assert(Fs.remove(other .. "/f"))
  assert(Fs.mkdirs(other .. "/f"))
  assert(second:add({ "f" }))
  assert(told(other) == "", told(other))
  -- A repository in a file's place is a submodule once it has a commit, as git has it.
  assert(Fs.remove_tree(other .. "/f"))
  put(other, "f", "x\n")
  assert(second:add({ "f" }))
  local outer = assert(second:commit({ message = "f", author = WHO, committer = WHO }))
  assert(Fs.remove(other .. "/f"))
  empty(other .. "/f", "main")
  assert(told(other) == "deleted f, untracked f/", told(other))
  put(other, "f/in", "x\n")
  local inner = assert(Git.open(other .. "/f"))
  assert(inner:add({ "in" }))
  local oid = assert(inner:commit({ message = "in", author = WHO, committer = WHO }))
  assert(told(other) == "typechange f", told(other))
  -- What its HEAD names is told as git tells it: by a ref that names another, but not past a loose ref that is empty.
  local ref = other .. "/f/.git/refs/heads/main"
  assert(Fs.write(other .. "/f/.git/refs/heads/o", oid .. "\n"))
  assert(Fs.write(ref, "ref: refs/heads/o\n"))
  assert(told(other) == "typechange f", told(other))
  assert(Fs.write(other .. "/f/.git/packed-refs", oid .. " refs/heads/main\n"))
  assert(Fs.write(ref, ""))
  assert(told(other) == "deleted f, untracked f/", told(other))
  assert(Fs.write(ref, "abc\n"))
  assert(told(other) == "deleted f, untracked f/", told(other))
  assert(Fs.remove(ref))
  assert(told(other) == "typechange f", told(other))
  assert(assert(second:diff()):find("+Subproject commit " .. oid .. "\n", 1, true) ~= nil)
  local refused, refused_why = second:add({ "f" })
  assert(refused == nil and tostring(refused_why):find("not a file", 1, true) ~= nil, tostring(refused_why))
  -- A pipe where a repository keeps a file is not waited for.
  assert(Fs.write(ref, oid .. "\n"))
  for _, name in ipairs({ "commondir", "refs/heads/main", "packed-refs" }) do
    local _, _ = Fs.remove(other .. "/f/.git/" .. name)
    assert(sys.mkfifo(other .. "/f/.git/" .. name))
    local waited, _ = second:add({ "f" })
    assert(waited == nil, name)
    assert(told(other) == (if name == "commondir" then "typechange f" else "deleted f, untracked f/" end), name .. ": " .. told(other))
    assert(Fs.remove(other .. "/f/.git/" .. name))
  end
  -- A linked worktree is a repository too.
  assert(Fs.remove_tree(other .. "/f"))
  assert(second:worktree_add(other .. "/f", outer))
  assert(second:worktree_add(other .. "/wt", outer))
  assert(told(other) == "typechange f, untracked wt/", told(other))
end

--- A path `git add -N` named is a file to add, which `diff` shows and a commit leaves out; it is told as deleted where
--- its file is gone, and a path HEAD has as taken out of the index too.
local function test_an_intent_to_add_is_told(tmp: string)
  local root = scratch(tmp)
  put(root, "new.txt", "n\n")
  put(root, "z.txt", "z\n")
  local repo = assert(Git.open(root))
  assert(repo:add({ "new.txt", "z.txt" }))
  local data = assert(Fs.read(root .. "/.git/index"))
  -- The entries of a.txt, new.txt and z.txt marked so, as `git rm --cached a.txt; git add -N` leaves them.
  local out: mut {string} = {}
  local offset = 13
  for _ = 1, string.unpack(">I4", data, 9) do
    local nul = assert(data:find("\0", offset + 62, true))
    local path = data:sub(offset + 62, nul - 1)
    local entry = data:sub(offset, nul - 1)
    if path == "a.txt" or path == "new.txt" or path == "z.txt" then
      entry = entry:sub(1, 40) .. Codec.unhex("e69de29bb2d1d6434b8b29ae775ad8c2e48c5391")! ..
        string.pack(">I2I2", 0x4000 | #path, 0x2000) .. path
    end
    out[#out + 1] = entry .. ("\0"):rep(8 - #entry % 8)
    offset = offset + ((nul - offset + 8) // 8) * 8
  end
  local body = "DIRC" .. string.pack(">I4", 3) .. data:sub(9, 12) .. table.concat(out)
  assert(Fs.write(root .. "/.git/index", body .. Hash.digest("unsafe-sha1", body)))
  assert(Fs.remove(root .. "/z.txt"))
  assert(told(root) == "staged deleted a.txt, added a.txt, added new.txt, deleted z.txt", told(root))
  local diff = assert(repo:diff())
  assert(diff == "diff --git a/new.txt b/new.txt\nnew file mode 100644\nindex 0000000..8ba3a16\n--- /dev/null\n" ..
      "+++ b/new.txt\n@@ -0,0 +1 @@\n+n\n", diff)
  assert(repo:add({ "new.txt", "z.txt", "a.txt" }))
  assert(told(root) == "staged added new.txt", told(root))
end

--- [`Git.valid_ref`] tells a ref name git takes from one it does not.
local function test_valid_ref_is_gits_rule()
  for _, name in ipairs({ "HEAD", "refs/heads/main", "refs/heads/a.b/c-d", "refs/tags/v1" }) do
    assert(Git.valid_ref(name), name)
  end
  for _, name in ipairs({ "", "main", "refs/heads/", "refs/heads/a..b", "refs/heads/.a", "refs/heads/a.lock",
      "refs/heads/a.lock/b", "refs/heads//a", "refs/heads/a.", "refs/heads/a b", "refs/heads/a@{b", "refs/heads/a\\b" }) do
    assert(not Git.valid_ref(name), name)
  end
end

--- [`Git.Repo`]'s `ref_value` gives a ref's own value: a symbolic one's text, one kept in packed-refs, and false for none.
local function test_ref_value_follows_nothing(tmp: string)
  local root = scratch(tmp)
  put(root, ".git/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/main\n")
  put(root, ".git/packed-refs", "# pack-refs with: peeled fully-peeled sorted\n" .. SECOND .. " refs/remotes/origin/main\n")
  local repo = assert(Git.open(root))
  assert(repo:ref_value("refs/remotes/origin/HEAD")! == "ref: refs/remotes/origin/main")
  assert(repo:ref_value("refs/remotes/origin/main")! == SECOND)
  assert(repo:ref_value("refs/remotes/origin/gone") == false)
end

--- A file that git would convert or filter on `add` is one cosmic.git refuses: it cannot run the filter, and
--- recording the raw bytes would store what git would not.
local function test_add_refuses_what_a_filter_would_change(tmp: string)
  local root = scratch(tmp)
  put(root, ".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n*.id ident\n")
  put(root, "big.bin", "payload\n")
  put(root, "tag.id", "$Id$\n")
  put(root, "plain.txt", "fine\n")
  local repo = assert(Git.open(root))
  local made, why = repo:add({ "big.bin" })
  assert(made == nil and tostring(why):find("big.bin", 1, true) ~= nil, tostring(why))
  made, why = repo:add({ "tag.id" })
  assert(made == nil and tostring(why):find("tag.id", 1, true) ~= nil, tostring(why))
  assert(repo:add({ "plain.txt" }))
  -- A nested file overrides the root's line, as git ranks them.
  put(root, "sub/.gitattributes", "*.bin -filter\n")
  put(root, "sub/ok.bin", "raw\n")
  assert(repo:add({ "sub/ok.bin" }))
  -- core.autocrlf converts a file holding CR, so a CRLF file is refused and an LF file is not.
  local config = assert(Fs.read(root .. "/.git/config"))
  put(root, ".git/config", config .. "[core]\n\tautocrlf = true\n")
  put(root, "win.txt", "a\r\nb\r\n")
  put(root, "unix.txt", "a\nb\n")
  local crlf = assert(Git.open(root))
  made, why = crlf:add({ "win.txt" })
  assert(made == nil and tostring(why):find("win.txt", 1, true) ~= nil, tostring(why))
  assert(crlf:add({ "unix.txt" }))
  -- Auto mode leaves a file it takes for binary (a lone CR).
  put(root, "lone.txt", "a\rb\n")
  assert(crlf:add({ "lone.txt" }))
end

--- A macro stands for its settings by its last definition, wherever a later line does not say, as git ranks them;
--- macros that name each other many times over settle each name once, and one below the top is none.
local function test_attribute_macros_as_git_expands_them(tmp: string)
  local root = scratch(tmp)
  local lines: mut {string} = { "[attr]m0 ident", "*.txt m40", "*.off m40 -ident", "*.late later", "[attr]later ident",
    "*.un m40", "*.un -m40", "*.bin binary", "[attr] -text ident" }
  for i = 1, 40 do
    lines[#lines + 1] = ("[attr]m%d m%d m%d"):format(i, i - 1, i - 1)
  end
  put(root, ".gitattributes", table.concat(lines, "\n") .. "\n")
  put(root, "sub/.gitattributes", "[attr]low ident\n*.low low\n")
  for _, path in ipairs({ "x.txt", "x.off", "x.late", "x.un", "sub/x.low" }) do
    put(root, path, "$Id$\n")
  end
  put(root, "x.bin", "a\r\n")
  local config = assert(Fs.read(root .. "/.git/config"))
  put(root, ".git/config", config .. "[core]\n\tautocrlf = true\n")
  local repo = assert(Git.open(root))
  for _, path in ipairs({ "x.txt", "x.late" }) do
    local made, why = repo:add({ path })
    assert(made == nil and tostring(why):find("ident", 1, true) ~= nil, path .. ": " .. tostring(why))
  end
  -- A `[attr]` with no name joined to it is a pattern: a file of one of its letters.
  put(root, "r", "$Id$\n")
  local one, one_why = repo:add({ "r" })
  assert(one == nil and tostring(one_why):find("ident", 1, true) ~= nil, tostring(one_why))
  assert(repo:add({ "x.off", "x.un", "x.bin", "sub/x.low" }))
  -- info/attributes ranks above the worktree's files, its macros too.
  put(root, ".git/info/attributes", "[attr]later text\n")
  assert(repo:add({ "x.late" }))
end

--- What git ignores of a line that ends in spaces: a backslash keeps the first of them, unless it is quoted itself.
local function test_ignore_lines_that_end_in_spaces(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, ".gitignore", "plain   \nkept\\  \nslash\\\\  \n   \n")
  for _, name in ipairs({ "plain", "kept ", "kept", "slash\\" }) do
    put(root, name, "")
  end
  local listed = assert(assert(Git.open(root)):status()).untracked
  assert(table.concat(listed, ",") == ".gitignore,kept", table.concat(listed, ","))
end

--- What git takes odd runs of stars for, as `git ls-files -o` of git 2.43 told it.
local function test_odd_stars_as_git_reads_them(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, ".gitignore", "d/***/x\na**/y\nq/*****\ne**f\n/s**\nz\\\n")
  for _, name in ipairs({ "d/x", "d/a/b/x", "dx", "ay", "a/b/y", "ab/c/y", "b/y", "q/a/b", "eaf", "e/f", "sa/b", "z\\" }) do
    put(root, name, "")
  end
  local listed = assert(assert(Git.open(root)):status()).untracked
  assert(table.concat(listed, ",") == ".gitignore,b/y,dx,e/f,z\\", table.concat(listed, ","))
end

--- An attributes line is matched so too: git gives `ay` and `ab/c/y` what `a**/y` says, and `b/y` not.
local function test_odd_stars_of_an_attributes_line(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, ".gitattributes", "a**/y ident\n")
  local repo = assert(Git.open(root))
  for _, name in ipairs({ "ay", "ab/c/y", "b/y" }) do
    put(root, name, "$Id$\n")
    local added, why = repo:add({ name })
    assert((added ~= nil) == (name == "b/y"), name .. ": " .. tostring(why))
  end
end

--- What git takes a bracket for where a range or a class in it is odd, as `git check-ignore` of git 2.43 told it.
local function test_odd_brackets_as_git_reads_them(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  put(root, ".gitignore", "x[b-a]\ny[a-\\c]\nz[[:a]\nw[[-:]\n")
  for _, name in ipairs({ "xa", "xb", "yb", "y\x5D", "z[", "za", "zb", "w[", "w:" }) do
    put(root, name, "")
  end
  local listed = assert(assert(Git.open(root)):status()).untracked
  assert(table.concat(listed, ",") == ".gitignore,w:,xa,y],zb", table.concat(listed, ","))
end

--- An ignore file past the most this module reads of one is refused by name, not read in part.
local function test_a_large_ignore_file_is_refused(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local repo = assert(Git.open(root))
  for _, name in ipairs({ "sub/.gitignore", ".git/info/exclude" }) do
    put(root, name, ("*.x\n"):rep(1 << 18))
    assert(repo:status())
    put(root, name, ("*.x\n"):rep(1 << 18) .. "\n")
    local status, why = repo:status()
    assert(status == nil and tostring(why):find("1 MiB", 1, true) ~= nil and
        tostring(why):find(name, 1, true) ~= nil, tostring(why))
    if name == "sub/.gitignore" then
      local ignored, ignored_why = repo:ignored()
      assert(ignored == nil and tostring(ignored_why):find(name, 1, true) ~= nil, tostring(ignored_why))
    end
    assert(Fs.remove(root .. "/" .. name))
  end
  -- The files that hold for one directory count together, and those beside it do not.
  for _, dir in ipairs({ "sub", "sub/in", "beside" }) do
    put(root, dir .. "/.gitignore", ("*.x\n"):rep(150000))
  end
  local status, why = repo:status()
  assert(status == nil and tostring(why):find("sub/in/.gitignore", 1, true) ~= nil, tostring(why))
  assert(Fs.remove(root .. "/sub/in/.gitignore"))
  assert(repo:status())
end

--- A tree deeper than git goes (core.maxTreeDepth, 2048) is refused, and one as deep is read.
local function test_a_tree_past_gits_depth_is_refused(tmp: string)
  local root = tmp .. "/repo"
  empty(root, "main")
  local tree = GitFixture.loose(root, "tree", "100644 f\0" .. Codec.unhex(GitFixture.loose(root, "blob", "x"))!)
  for _ = 1, 2047 do
    tree = GitFixture.loose(root, "tree", "40000 d\0" .. Codec.unhex(tree)!)
  end
  local repo = assert(Git.open(root))
  local whole = GitFixture.loose_commit(root, { { "40000", "d", tree } })
  assert(assert(repo:files(whole))[("d/"):rep(2048) .. "f"] ~= nil)
  local long, long_why = repo:worktree_add(tmp .. "/w", whole)
  assert(long == nil and tostring(long_why):find("longer than 4095 bytes", 1, true) ~= nil, tostring(long_why))
  local deeper = GitFixture.loose(root, "tree", "40000 d\0" .. Codec.unhex(tree)!)
  local files, why = repo:files(GitFixture.loose_commit(root, { { "40000", "d", deeper } }))
  assert(files == nil and tostring(why):find("more than 2048 directories deep", 1, true) ~= nil, tostring(why))
  local made, add_why = repo:worktree_add(tmp .. "/w", GitFixture.loose_commit(root, { { "40000", "d", deeper } }))
  assert(made == nil and tostring(add_why):find("2048", 1, true) ~= nil, tostring(add_why))
end

--- An add ends at its time limit, and one a file is too large for is refused before it is read; neither leaves the
--- index's lock.
local function test_an_add_that_fails_leaves_no_lock(tmp: string)
  local root = scratch(tmp)
  local repo = assert(Git.open(root))
  put(root, "a.txt", "changed\n")
  local made, why = repo:add({ "a.txt" }, { timeout_ns = 0 })
  assert(made == nil and why.kind == "timeout", tostring(why))
  assert(not assert(Fs.status(root .. "/.git/index.lock")).exists)
  put(root, "large", "")
  local fd = assert(sys.open(root .. "/large", sys.O_WRONLY))
  -- The time is up in the middle of the only file.
  assert(sys.ftruncate(fd, 64 << 20))
  made, why = repo:add({ "large" }, { timeout_ns = 20000000 })
  assert(made == nil and why!.kind == "timeout", tostring(why))
  assert(#assert(repo:status()).staged == 0)
  assert(not assert(Fs.status(root .. "/.git/index.lock")).exists)
  assert(sys.ftruncate(fd, 200 << 30))
  assert(sys.close(fd))
  made, why = repo:add({ "large" })
  assert(made == nil and tostring(why):find("256 MiB", 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(root .. "/.git/index.lock")).exists)
  assert(Fs.remove(root .. "/large"))
  put(root, ".gitattributes", ("*.x y\n"):rep(200000))
  made, why = repo:add({ "a.txt" })
  assert(made == nil and tostring(why):find("past 1 MiB", 1, true) ~= nil, tostring(why))
  assert(assert(repo:status()).filtered[1] == "a.txt")
  assert(Fs.remove(root .. "/.gitattributes"))
  assert(repo:add({ "a.txt" }, { timeout_ns = 60000000000 }))
end

--- Benches. A copy of the scratch repository with 100 files more and 30 commits more on `main`, each of one changed
--- file: opening it, `status`, `log`, a revision, the packed first commit's tree and a blob of it, an add, a commit and
--- a checkout.

--- The bench repository at `dir`/repo, and the repository open.
local function sample_repo(dir: string): (string, Git.Repo)
  local root = scratch(dir)
  local repo = assert(Git.open(root))
  local paths: mut {string} = {}
  for i = 1, 100 do
    local path = "f" .. tostring(i) .. ".txt"
    put(root, path, "file " .. tostring(i) .. "\n")
    paths[#paths + 1] = path
  end
  assert(repo:add(paths))
  assert(repo:commit({ message = "files", author = WHO, committer = WHO }))
  for i = 1, 30 do
    put(root, "f1.txt", "edit " .. tostring(i) .. "\n")
    assert(repo:add({ "f1.txt" }))
    assert(repo:commit({ message = "edit", author = WHO, committer = WHO }))
  end
  return root, repo
end

local function bench_open(b: Bench.B)
  local root = sample_repo(b.dir)
  b.reset()
  for _ = 1, b.n do
    assert(Git.open(root))
  end
end

local function bench_rev_head_10(b: Bench.B)
  local _, repo = sample_repo(b.dir)
  b.reset()
  for _ = 1, b.n do
    assert(repo:rev("HEAD~10"))
  end
end

local function bench_log_all(b: Bench.B)
  local _, repo = sample_repo(b.dir)
  b.reset()
  for _ = 1, b.n do
    assert(repo:log({ limit = 200 }))
  end
end

local function bench_status(b: Bench.B)
  local _, repo = sample_repo(b.dir)
  b.reset()
  for _ = 1, b.n do
    assert(repo:status())
  end
end

--- The tree of the repository's first commit, which is in its pack, and a blob of that tree.
local function packed(repo: Git.Repo): (string, string)
  local commits = assert(repo:log({ limit = 200 }))
  local tree = commits[#commits]!.tree
  local blob = ""
  for _, entry in ipairs(assert(repo:tree(tree))) do
    if entry.mode == "100644" then blob = entry.oid end
  end
  assert(blob ~= "", "the first tree holds no file")
  return tree, blob
end

local function bench_read_tree(b: Bench.B)
  local _, repo = sample_repo(b.dir)
  local tree = packed(repo)
  b.reset()
  for _ = 1, b.n do
    assert(repo:tree(tree))
  end
end

local function bench_read_blob(b: Bench.B)
  local _, repo = sample_repo(b.dir)
  local _, blob = packed(repo)
  b.reset()
  for _ = 1, b.n do
    assert(repo:read(blob))
  end
end

--- An add of many files, each held already: its cost is linear in them.
local function bench_add_many_held(b: Bench.B)
  local root, repo = sample_repo(b.dir)
  local paths: mut {string} = {}
  for i = 1, if b.n == 1 then 50 else 2000 end do
    paths[i] = string.format("many/%02d/%d.txt", i % 40, i)
    put(root, paths[i]!, tostring(i))
  end
  assert(repo:add(paths))
  b.reset()
  for _ = 1, b.n do
    assert(repo:add(paths))
  end
end

local function bench_add_and_commit(b: Bench.B)
  local root, repo = sample_repo(b.dir)
  b.reset()
  for i = 1, b.n do
    put(root, "f2.txt", "edit " .. tostring(i) .. "\n")
    assert(repo:add({ "f2.txt" }))
    assert(repo:commit({ message = "edit", author = WHO, committer = WHO }))
  end
end

--- A checkout of many files in directories three deep, each file and directory made.
local function bench_worktree_add(b: Bench.B)
  local root, repo = sample_repo(b.dir)
  local paths: mut {string} = {}
  for i = 1, if b.n == 1 then 20 else 500 end do
    paths[i] = string.format("many/%02d/in/%d.txt", i % 40, i)
    put(root, paths[i]!, tostring(i))
  end
  assert(repo:add(paths))
  assert(repo:commit({ message = "many", author = WHO, committer = WHO }))
  b.reset()
  for i = 1, b.n do
    assert(repo:worktree_add(b.dir .. "/wt" .. tostring(i), "HEAD"))
  end
end

--- Benches over a packed history: 1100 commits on the scratch
--- repository's 3, each changing one of 50 files, kept as one pack (no
--- loose objects) in a fresh store. The pack is made once per process
--- and history length, and each batch keeps it in its own directory. A
--- plain `cosmic test` calls each bench once (`b.n` 1), and then a
--- history of 60 commits stands in, so the suite does not pay for 1100.
local HISTORY <const> = 1100

--- The pack of a history and its tip.
local record History
  pack: string
  tip: string
end
local histories: mut {integer: History} = {}

--- How many commits a bench's history has: the whole for a timed run.
local function history_length(b: Bench.B): integer
  return if b.n == 1 then 60 else HISTORY end
end

--- A repository at `dir`/packed whose main is the tip of a packed history
--- of `commits` commits, its objects in the one pack; and the tip.
local function packed_history(dir: string, commits: integer): (Git.Repo, string)
  local made = histories[commits]
  if made == nil then
    assert(Fs.mkdirs(dir .. "/source"))
    local root = scratch(dir .. "/source")
    local repo = assert(Git.open(root))
    for i = 1, commits do
      local path = "f" .. tostring(i % 50) .. ".txt"
      put(root, path, "edit " .. tostring(i) .. "\n" .. string.rep("same line\n", 20))
      assert(repo:add({ path }))
      assert(repo:commit({ message = "edit " .. tostring(i), author = WHO, committer = WHO }))
    end
    local tip, why = repo:head()
    assert(tip is string, tostring(why))
    made = { pack = (assert(repo:pack({ tip }, {}))), tip = tip }
    histories[commits] = made
  end
  local root = dir .. "/packed"
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/refs/heads/main", made.tip .. "\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n"))
  local repo = assert(Git.open(root))
  assert(repo:index_pack(made.pack))
  return repo, made.tip
end

local function bench_log_packed_history(b: Bench.B)
  local commits = history_length(b)
  local repo = packed_history(b.dir, commits)
  b.reset()
  for _ = 1, b.n do
    assert(#assert(repo:log({})) > commits)
  end
end

--- HEAD~1000 of the whole history; most of the short one.
local function bench_rev_deep_in_packed_history(b: Bench.B)
  local commits = history_length(b)
  local repo = packed_history(b.dir, commits)
  local back = "HEAD~" .. tostring((commits * 10) // 11)
  b.reset()
  for _ = 1, b.n do
    assert(repo:rev(back))
  end
end

--- What config files name: each include, its own includes too, whatever an `includeIf` asks, there or not; and each
--- hooks directory. A device is passed over, a cycle ends, and what cannot be read as git reads it is refused.
local function test_config_paths_names_includes_and_hooks(tmp: string)
  assert(Fs.mkdirs(tmp))
  local function write(name: string, text: string)
    assert(Fs.write(tmp .. "/" .. name, text))
  end
  write("a", "[core]\n\thooksPath = .githooks\n[include]\n\tpath = b\n\tpath = gone\n\tpath = /dev/zero\n" ..
      "[includeIf \"onbranch:never\"]\n\tpath = c\n")
  write("b", "[include]\n\tpath = a\n")
  write("c", "[core]\n\thooksPath = :(optional)/srv/hooks\n\thooksPath =\n\tworktree = ../..\n")
  local paths = assert(Git.config_paths({ tmp .. "/a", tmp .. "/none" }))
  local want = { tmp .. "/a", tmp .. "/b", tmp .. "/gone", "/dev/zero", tmp .. "/c", tmp .. "/none" }
  assert(table.concat(paths.files, "\n") == table.concat(want, "\n"), table.concat(paths.files, "\n"))
  assert(table.concat(paths.hooks, " ") == ".githooks /srv/hooks", table.concat(paths.hooks, " "))
  assert(#paths.worktrees == 1 and paths.worktrees[1] == "../..")
  local refusals: {string: string} = { ["[include]\npath = ~cosmic-test-absent/x\n"] = "not found",
    ["[core]\nhooksPath = ~cosmic-test-absent/x\n"] = "not found", [("#"):rep(1024 * 1024 + 1)] = "larger than 1 MiB" }
  for text, want_why in pairs(refusals) do
    write("bad", text)
    local got, why = Git.config_paths({ tmp .. "/bad" })
    assert(got == nil and tostring(why):find(want_why, 1, true) ~= nil, text:sub(1, 40) .. ": " .. tostring(why))
  end
  -- `~name/` is the home the account service gives the account, whatever HOME says; the rest is as written.
  local kept = assert(assert(Proc.user("root")).home)
  write("home", "[include]\npath = ~root/x\n[core]\nhooksPath = ~root\n")
  local homed = assert(Git.config_paths({ tmp .. "/home" }))
  assert(homed.files[2] == kept .. "/x" and homed.hooks[1] == kept, tostring(homed.files[2]))
  -- A subsection may hold a bracket, a quote or a backslash, and a line several headers.
  write("odd", '[branch "a]b"] remote = x\n[branch "a\\"[\\\\"]\n\tremote = y\n[x] [core] hooksPath = odd\n')
  assert(assert(Git.config_paths({ tmp .. "/odd" })).hooks[1] == "odd")
  -- A line git refuses, or that this reader alone does, hides nothing below it.
  write("bad", 'x\n[ "y"]\nz = 1\n[core\n[core]\n?\nhooksPath = odd\0x\n')
  assert(assert(Git.config_paths({ tmp .. "/bad" })).hooks[1] == "odd")
  -- Conditional includes past git's depth are not read, but where one is met again less deep, what it includes is.
  for i = 1, 14 do
    write("n" .. tostring(i), "[includeIf \"onbranch:x\"]\n\tpath = n" .. tostring(i + 1) .. "\n")
  end
  assert(#assert(Git.config_paths({ tmp .. "/n1" })).files == 11)
  write("again", "[include]\n\tpath = n1\n\tpath = n9\n")
  local again = assert(Git.config_paths({ tmp .. "/again" })).files
  assert(again[#again] == tmp .. "/n15", table.concat(again, "\n"))
end
