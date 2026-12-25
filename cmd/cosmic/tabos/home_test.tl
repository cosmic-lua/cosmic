--- What the tab keeps, and the stores of versions before this one.
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local Home = require("cmd.cosmic.tabos.home")

Test.policy{}

local function test_a_file_keeps_its_mode_until_one_is_given(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(files:write("run.sh", "one", "text/plain", 493))
  assert(files:write("run.sh", "two", "text/plain"))
  assert(files:write("a.txt", "a", "text/plain"))
  local list = assert(files:list())
  assert(list[1]!.mode == nil and list[2]!.mode == 493)
  assert(files:write("run.sh", "two", "text/plain", 420))
  assert(assert(files:list())[2]!.mode == 420)
end

local function test_a_store_of_before_opens_and_the_programs_of_its_repositories_are_ones(tmp: string)
  local old = assert(Sqlite.open(tmp .. "/home.db", { writable = true }))
  assert(old:exec("CREATE TABLE file (path TEXT PRIMARY KEY, type TEXT NOT NULL, body BLOB NOT NULL, at INTEGER NOT NULL)"))
  local function entry(mode: integer, name: string): string
    return string.rep("\0", 24) .. string.pack(">I4", mode) .. string.rep("\0", 32) .. string.pack(">I2", #name) .. name ..
      string.rep("\0", 8 - (62 + #name) % 8)
  end
  local index = "DIRC" .. string.pack(">I4I4", 2, 3) .. entry(33188, "lib.py") .. entry(33261, "bin/ab") .. entry(33261, "run.sh") ..
    string.rep("x", 20)
  local all = { "a.txt", "r/bin/ab", "r/lib.py", "r/run.sh", "run.sh" }
  for _, path in ipairs(all) do
    assert(old:run("INSERT INTO file VALUES (?1, 'text/plain', ?2, 8)", { path, Sqlite.blob("#!/bin/sh\n") }))
  end
  assert(old:run("INSERT INTO file VALUES ('r/.git/index', 'text/plain', ?1, 8)", { Sqlite.blob(index) }))
  assert(old:close())
  for _ = 1, 2 do
    local _, files = assert(Home.open(tmp))
    for _, path in ipairs(all) do
      local body, _, mode = files:read(path)
      assert(body == "#!/bin/sh\n")
      assert(mode == (if path == "r/bin/ab" or path == "r/run.sh" then 493 else nil end), path)
    end
  end
end
