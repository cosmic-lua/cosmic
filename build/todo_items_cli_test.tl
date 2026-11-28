local Fs = require("cosmic.fs")
local Items = require("build.todo_items_cli")
local Test = require("cosmic.test")

--- Nothing beyond its closure: the tests write only to their own temp folders.
Test.policy{}

local ADD = {
  "add", "--title", "json-skip-bom", "--area", "json", "--source", "a test",
  "--what", "Decode skips a UTF-8 BOM at the start.",
  "--why", "Files from Windows tools start with one.",
  "--check", "cosmic/json_test.tl decodes a BOM file",
}

local function with_dir(dir: string, words: {string}): {string}
  local argv: mut {string} = { "add", "--dir", dir }
  for index = 2, #words do argv[#argv + 1] = words[index] end
  return argv
end

local function test_items_add_list_show_and_done()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items(with_dir(dir, ADD)) == 0)
  assert(Items({ "list", "--dir", dir }) == 0)
  assert(Items({ "show", "--dir", dir, "json-skip-bom" }) == 0)
  assert(Items({ "search", "--dir", dir, "BOM" }) == 0)
  assert(Items({ "done", "--dir", dir, "--ref", "#1", "json-skip-bom" }) == 0)
  -- A second stamp is refused, not repeated.
  assert(Items({ "done", "--dir", dir, "--ref", "#1", "json-skip-bom" }) ~= 0)
end

local function test_items_refuses_a_near_duplicate_and_an_unknown_command()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items(with_dir(dir, ADD)) == 0)
  assert(Items(with_dir(dir, ADD)) ~= 0)
  assert(Items({ "nope" }) ~= 0)
end
