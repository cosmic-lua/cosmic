--- cosmic.git reads the ignore and attributes files of a hostile worktree in time that grows with their size, not with
--- its square.
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Speed = require("lang.speed")
local Test = require("cosmic.test")

Test.policy{}

local put = GitFixture.put
local WHO: Git.Person = { name = "T", email = "t@example.com", time = 1767225900, tz = "+0000" }

--- A repository at `root` whose one file is `path`, its text not staged, with `text` in the file `rules`.
local function repository(root: string, path: string, rules: string, text: string): Git.Repo
  GitFixture.empty(root)
  put(root, path, "x\n")
  put(root, rules, text)
  return assert(Git.open(root))
end

--- An ignore line of `n` trailing spaces.
local function test_trailing_spaces_of_an_ignore_line(tmp: string)
  local function reads(n: integer): function()
    local repo = repository(tmp .. "/" .. tostring(n), "f", ".gitignore", "a" .. (" "):rep(n) .. "\n")
    return function() assert(repo:status()) end
  end
  local ok, why = Speed.within(reads(100000), reads(400000), 10)
  assert(ok, why)
end

--- An ignore line with one bracket of `n` starts of a class, none ended.
local function test_a_bracket_of_many_classes(tmp: string)
  local function reads(n: integer): function()
    local repo = repository(tmp .. "/" .. tostring(n), "f", ".gitignore", "[" .. ("[:"):rep(n) .. "x]\n")
    return function() assert(repo:status()) end
  end
  local ok, why = Speed.within(reads(50000), reads(200000), 10)
  assert(ok, why)
end

--- Attributes lines whose pattern has `n` stars, which almost matches a name of a few letters more. The name leaves room
--- in the 255 bytes a name may have for the ending of the temporary file it is written through.
local function test_a_pattern_of_many_stars(tmp: string)
  local function adds(n: integer): function()
    local name = ("a"):rep(2 * n)
    local repo = repository(tmp .. "/" .. tostring(n), name, ".gitattributes", (("*a"):rep(n) .. "b x\n"):rep(100))
    return function() assert(repo:add({ name })) end
  end
  local ok, why = Speed.within(adds(25), adds(100), 10)
  assert(ok, why)
end

--- A merge that replaces the only file of each of `n` directories.
local function test_a_merge_of_many_replaced_directories(tmp: string)
  local function merges(n: integer): function()
    local root = tmp .. "/" .. tostring(n)
    GitFixture.empty(root)
    local repo = assert(Git.open(root))
    local old, new: mut {string}, mut {string} = {}, {}
    for i = 1, n do
      old[i], new[i] = "d" .. tostring(i) .. "/a", "d" .. tostring(i) .. "/b"
      put(root, old[i]!, "old " .. tostring(i) .. "\n")
    end
    assert(repo:add(old))
    local before = assert(repo:commit({ message = "a", author = WHO, committer = WHO }))
    for i = 1, n do
      assert(Fs.remove(root .. "/" .. old[i]!))
      put(root, new[i]!, "new " .. tostring(i) .. "\n")
    end
    assert(repo:add(old))
    assert(repo:add(new))
    local after = assert(repo:commit({ message = "b", author = WHO, committer = WHO }))
    local wt = assert(repo:worktree_add(root .. "-wt", before))
    return function() assert(wt:merge(after)) end
  end
  local ok, why = Speed.within(merges(200), merges(1600), 10, merges(1))
  assert(ok, why)
end

--- A merge with `n` files of 100 lines renamed and changed on one side.
local function test_a_merge_of_many_renamed_files(tmp: string)
  local function merges(n: integer): function()
    local root = tmp .. "/" .. tostring(n)
    GitFixture.empty(root)
    local repo = assert(Git.open(root))
    local function text(i: integer, side: string): string
      local lines: mut {string} = {}
      for j = 1, 100 do
        lines[j] = tostring(i) .. (if j % 5 == 0 then side else "" end) .. " " .. tostring(j) .. "\n"
      end
      return table.concat(lines)
    end
    local old, new: mut {string}, mut {string} = {}, {}
    for i = 1, n do
      old[i], new[i] = "a" .. tostring(i), "b" .. tostring(i)
      put(root, old[i]!, text(i, "ours"))
    end
    assert(repo:add(old))
    local base = assert(repo:commit({ message = "a", author = WHO, committer = WHO }))
    for i = 1, n do
      assert(Fs.rename(root .. "/" .. old[i]!, root .. "/" .. new[i]!))
      put(root, new[i]!, text(i, "theirs"))
    end
    assert(repo:add(old))
    assert(repo:add(new))
    local theirs = assert(repo:commit({ message = "b", author = WHO, committer = WHO }))
    local wt = assert(repo:worktree_add(root .. "-wt", base))
    put(root .. "-wt", "own", "x\n")
    assert(wt:add({ "own" }))
    assert(wt:commit({ message = "c", author = WHO, committer = WHO }))
    return function() assert(wt:merge(theirs)) end
  end
  local ok, why = Speed.within(merges(12), merges(96), 14, merges(1))
  assert(ok, why)
end
