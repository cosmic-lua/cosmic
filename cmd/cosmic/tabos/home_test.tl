--- What the tab keeps.
local Test = require("cosmic.test")
local type Failure = require("cosmic.failure")
local Home = require("cmd.cosmic.tabos.home")
local Sqlite = require("cosmic.sqlite")

Test.policy{}

local function test_a_file_keeps_its_mode_until_one_is_given(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(files:write("run.sh", "one", 493))
  assert(files:write("run.sh", "two"))
  assert(files:write("a.txt", "a"))
  local list = assert(files:list())
  assert(list[1]!.mode == nil and list[2]!.mode == 493)
  assert(files:write("run.sh", "two", 420))
  assert(assert(files:list())[2]!.mode == 420)
end

local function test_a_link_leads_to_its_file(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(files:real("a/b.tl") == "a/b.tl")
  for path, to in pairs({ ["one.tl"] = "a/b.tl", ["l"] = "a", ["a/up"] = "../l/b.tl", ["all"] = "/home/tab/a", ["round"] = "round", ["out"] = "../x", ["away"] = "/etc", ["notes"] = "/root/notes", [".root/back"] = "../home/tab/l/b.tl" }) do
    assert(files:write(path, to, 0xA1FF))
  end
  for path, to in pairs({ ["one.tl"] = "a/b.tl", ["l/new"] = "a/new", ["l/up"] = "a/b.tl", ["all/b.tl"] = "a/b.tl", ["a/../l/."] = "a", ["l/new/"] = "a/new/", ["notes"] = ".root/notes",
      [".root/back"] = "a/b.tl" }) do
    assert(files:real(path) == to, path)
  end
  for _, path in ipairs({ "round", "out/y", "away/passwd" }) do
    assert(files:real(path) == nil, path)
  end
  -- What is written with no mode is a file, also where it has the bytes of the link.
  assert(files:has("one.tl", "a/b.tl", 0xA1FF) == true and files:has("one.tl", "a/b.tl") == false)
  assert(files:write("one.tl", "print(1)"))
  assert(files:real("one.tl") == "one.tl")
end

--- What gives `body`.
local function is(body: string): function(): (string) | (nil, Failure)
  return function(): (string) | (nil, Failure) return body end
end

--- The path of each file and whose it is, in a word.
local function whose(files: Home.Files): string
  local out: mut {string} = {}
  for i, file in ipairs(assert(files:list())) do
    out[i] = file.path .. (if file.agent then "*" else "" end) .. "=" .. assert((files:read(file.path)))
  end
  return table.concat(out, " ")
end

local function test_an_agents_change_keeps_what_was_there_once(tmp: string)
  local _, files = assert(Home.open(tmp))
  local function put(path: string, body: string, agent: boolean): Home.Saved
    return assert(files:save({ { path = path, body = is(body) } }, {}, agent))
  end
  put("a", "mine", false)
  local first = put("a", "its", true)
  assert(table.concat(first.theirs) == "a" and table.concat(first.changed, " ") == ".old/a a")
  assert(#put("a", "its 2", true).theirs == 0 and whose(files) == ".old/a=mine a*=its 2")
  assert(#put("a", "its 2", false).changed == 0 and whose(files) == ".old/a=mine a*=its 2", "what stays as it is stays whose it was")
  put("a", "mine 2", false)
  put("a", "its 3", true)
  assert(whose(files) == ".old/.1/a=mine .old/a=mine 2 a*=its 3", whose(files))
  for i = 3, 9 do
    put("a", "mine " .. tostring(i), false)
    put("a", "its", true)
  end
  assert(whose(files) == ".old/.1/a=mine 8 .old/.2/a=mine 7 .old/.3/a=mine 6 .old/.4/a=mine 5 .old/.5/a=mine 4 .old/a=mine 9 a*=its", whose(files))
  put(".root/x", "mine", false)
  put("r/.git/x", "mine", false)
  assert(#put(".root/x", "its", true).theirs == 0 and #put("r/.git/x", "its", true).theirs == 0)
end

local function test_undo_gives_one_for_the_other(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(files:save({ { path = "a", body = is("mine"), mode = 493 } }, {}, false))
  assert(files:save({ { path = "a", body = is("its"), mode = 420 } }, {}, true))
  assert(assert(files:undo("a")).agent == false and whose(files) == ".old/a*=its a=mine")
  assert(assert(files:list())[2]!.mode == 493)
  assert(assert(files:undo("a")).agent == true and whose(files) == ".old/a=mine a*=its")
  assert(files:undo("a"))
  assert(files:save({}, { "a" }, true))
  assert(whose(files):find("^%.old/%.1/a%*=its %.old/a=mine$") ~= nil, whose(files))
  assert(assert(files:undo("a")).agent == nil)
  local none, why = files:undo("b")
  assert(none == nil and tostring(why):find("no version of b", 1, true) ~= nil and files:read("a") == "mine")
end

local function test_a_refused_file_leaves_the_others(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(files:save({ { path = "a", body = is("mine") } }, {}, false))
  local saved = assert(files:save({ { path = "b", body = is("its") }, { path = ".old/a", body = is("its") }, { path = ".old", body = is("its") }, { path = ("x"):rep(201), body = is("") },
    { path = ".old/", body = is("") } }, { "a" }, true))
  assert(#saved.lost == 3 and saved.lost[1]!.path == ".old/a" and whose(files) == "a=mine b*=its", whose(files))
  assert(assert(files:save({ { path = "big", body = is(("x"):rep((64 << 20) + 1)) } }, {}, false)).lost[1]!.why:find("64 MB", 1, true) ~= nil)
  assert(#assert(files:save({}, { "a", "never", ".old/x/" }, true)).lost == 0 and whose(files) == ".old/a=mine b*=its", whose(files))
end

local function test_a_store_from_before_opens(tmp: string)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/home.db", { writable = true }))
    assert(db:exec("CREATE TABLE file (path TEXT PRIMARY KEY, type TEXT NOT NULL, body BLOB NOT NULL, at INTEGER NOT NULL, mode INTEGER); " ..
        "INSERT INTO file VALUES ('a', 'text/plain', x'6d', 1, NULL)"))
  end
  local _, files = assert(Home.open(tmp))
  assert(whose(files) == "a=m")
end

local function test_a_store_with_no_inode_numbers_opens(tmp: string)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/home.db", { writable = true }))
    assert(db:exec("CREATE TABLE file (path TEXT PRIMARY KEY, type TEXT NOT NULL, body BLOB NOT NULL, at INTEGER NOT NULL, mode INTEGER, agent INTEGER NOT NULL DEFAULT 0); " ..
        "CREATE INDEX listed ON file (path, type, length(body), at, mode, agent); INSERT INTO file VALUES ('a', 'text/plain', x'6d', 1, NULL, 1)"))
  end
  local _, files = assert(Home.open(tmp))
  local one = assert(files:list())[1]!
  assert(one.path == "a" and one.agent and one.ino == 1)
  assert(assert(files.db:rows("EXPLAIN QUERY PLAN " .. Home.LIST))[1]!:text(4):find("COVERING INDEX listed", 1, true) ~= nil)
end

local function test_a_file_keeps_its_time_and_its_number(tmp: string)
  local _, files = assert(Home.open(tmp))
  local function put(path: string, ino?: integer): Home.Put
    return { path = path, body = function(): (string) | (nil, Failure) return path end, at = 5, ino = ino }
  end
  assert(files:save({ put("a", 1 << 50) }, {}, false))
  local one = assert(files:list())[1]!
  assert(one.at == 5 and one.ino == (1 << 50))
  -- `a` goes to `b`, and stays, as the other name is refused: they are two files.
  assert(#assert(files:save({ put("b", 1 << 50), put("a\nb") }, { "a" }, false)).lost == 1)
  local both = assert(files:list())
  assert(#both == 2 and both[1]!.ino ~= both[2]!.ino)
end

local function test_the_list_reads_no_files_bytes(tmp: string)
  local _, files = assert(Home.open(tmp))
  assert(assert(files.db:rows("EXPLAIN QUERY PLAN " .. Home.LIST))[1]!:text(4):find("COVERING INDEX listed", 1, true) ~= nil)
end

local function test_a_store_that_takes_no_index_opens(tmp: string)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/home.db", { writable = true }))
    -- Its name is taken.
    assert(db:exec("CREATE TABLE listed (a)"))
  end
  local _, files = assert(Home.open(tmp))
  assert(files:write("a", "m"))
  assert(whose(files) == "a=m")
end
