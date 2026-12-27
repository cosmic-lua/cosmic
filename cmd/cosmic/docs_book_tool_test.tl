--- `cosmic docs --book`, as a website reads it. The book is of the program's own database, so it needs `tool`, and runs in no project.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_the_book_is_one_object_whose_names_lead_to_pages(tmp: string)
  local program = Test.cosmic({ "docs", "--book" }, { cwd = tmp, stdout = "capture", timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(program.argv, program.options))
  assert(ran.ok)
  local book = assert(Json.decode_object(ran.stdout!))
  local pages, names = Json.object_of(book["pages"])!, Json.object_of(book["names"])!
  local page = Json.object_of(pages["docs/cosmic.csv"])!
  assert(Json.string_of(page["markdown"])!:find("## `Csv.decode`", 1, true) ~= nil)
  assert(names["Csv.decode"] == "docs/cosmic.csv#Csv.decode")
  for name, address in pairs(names) do
    assert(pages[Json.string_of(address)!:match("^[^#]*")!] ~= nil, name)
  end
  assert(Json.string_of(Json.object_of(book["programs"])!["cosmic.csv.decode"])!:find("^local Csv") ~= nil)
end

local function test_it_takes_nothing_else(tmp: string)
  for _, words in ipairs({ { "docs", "--book", "csv" }, { "docs", "--book", "--json" } }) do
    local program = Test.cosmic(words, { cwd = tmp, stderr = "capture", timeout_ns = Clock.seconds(60) })
    local ran = assert(Child.run(program.argv, program.options))
    assert(ran.code == 2 and ran.stderr!:find("takes nothing else", 1, true) ~= nil, ran.stderr)
  end
end
