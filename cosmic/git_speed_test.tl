--- cosmic.git reads the ignore and attributes files of a hostile worktree in time that grows with their size, not with
--- its square.
local Git = require("cosmic.git")
local GitFixture = require("internal.build.git_fixture")
local Speed = require("lang.speed")
local Test = require("cosmic.test")

Test.policy{}

local put = GitFixture.put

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
