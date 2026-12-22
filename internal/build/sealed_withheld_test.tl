--- The databases of a worker whose test declares no text of the store: a query of a table of text-derived rows fails in
--- each, and the failure says what the test is to declare (internal/build/test_key.tl's sealed database and
--- [`internal.build.closure_store`]'s pure store).
local Store = require("cosmic.store")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_query_of_withheld_text_says_what_to_declare()
  if Test.relaunch().database == nil then
    Test.skip("this worker does not run on a sealed database")
  end
  local databases = Store.databases()
  assert(#databases > 0, "the worker has no database")
  for index, db in ipairs(databases) do
    for _, name in ipairs({ "docs", "docs_fts", "docs_words", "uses", "links", "examples", "examples_fts", "catalog",
        "catalog_fts", "places" }) do
      local rows, why = db:rows("SELECT * FROM " .. name)
      assert(rows == nil and tostring(why):find("store_text = true", 1, true) ~= nil,
        "database " .. tostring(index) .. " says of " .. name .. ": " .. tostring(why))
    end
  end
end
