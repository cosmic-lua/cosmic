local Fs = require("cosmic.fs")
local page_tool = require("internal.build.page_tool")
local Sqlite = require("cosmic.sqlite")

--- What the database at `path` records as the tree it was built from.
local function built_from(path: string): string?
  local db <close> = assert(Sqlite.open(path))
  local row = assert(db:one("SELECT value FROM meta WHERE key = 'built_from'"))
  return row:as_text(1)
end

local function test_a_copy_of_the_program_becomes_the_tool_of_a_tree(tmp: string)
  local own, root, tool = tmp .. "/own.db", tmp .. "/tree", tmp .. "/out/bin/cosmic"
  do
    local db <close> = assert(Sqlite.open(own, { writable = true }))
    assert(db:exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT); INSERT INTO meta VALUES ('built_from', '/elsewhere')"))
  end
  assert(Fs.mkdirs(root))
  assert(page_tool.put(own, root, tool) == nil)
  assert(built_from(tool) == Fs.absolute(root), "the copy is the tree's")
  assert(built_from(own) == "/elsewhere", "the program is as it was")
  assert(not assert(Fs.status(tool .. ".part")).exists)
end

local function test_outside_a_page_nothing_is_entered(tmp: string)
  assert(not page_tool.in_page)
  assert(page_tool.enter(tmp, { "test" }) == nil)
end
