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

local function test_a_store_of_before_opens_and_its_scripts_are_programs(tmp: string)
  local old = assert(Sqlite.open(tmp .. "/home.db", { writable = true }))
  assert(old:exec("CREATE TABLE file (path TEXT PRIMARY KEY, type TEXT NOT NULL, body BLOB NOT NULL, at INTEGER NOT NULL)"))
  assert(old:run("INSERT INTO file VALUES ('a.txt', 'text/plain', ?1, 7), ('run.sh', 'text/plain', ?2, 8)",
    { Sqlite.blob("a"), Sqlite.blob("#!/bin/sh\n") }))
  assert(old:close())
  for _ = 1, 2 do
    local _, files = assert(Home.open(tmp))
    local list = assert(files:list())
    assert(#list == 2 and list[1]!.mode == nil and list[2]!.mode == 493 and list[2]!.at == 8)
    assert(files:read("a.txt") == "a")
  end
end
