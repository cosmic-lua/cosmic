--- The databases of a worker whose test declares no text of the store: a query of a table of text-derived rows fails in
--- each, and the failure says what the test is to declare (internal/build/test_key.tl's sealed database and
--- [`internal.build.closure_store`]'s pure store).
local Doc = require("cosmic.doc")
local Env = require("cosmic.env")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")

Test.policy{}

--- Skips the calling test where its worker holds a database with all the text. An unsandboxed worker (macOS,
--- COSMIC_TEST_SANDBOX=0) does: its stores are whole (doc/testing.md, "the pure store"). The runner marks every
--- sandboxed worker of this module ([`confine.held_variable`]). A worker not started on a sealed database does too: it
--- holds the program's own. Neither question asks the stores, so a store that wrongly holds text fails the test.
local function skip_unless_withheld()
  if Env.get(confine.held_variable) == nil then
    Test.skip("an unsandboxed worker's stores withhold no text", "sandbox")
  end
  if Test.relaunch().database == nil then
    Test.skip("this worker does not run on a sealed database", "relaunch")
  end
end

local function test_a_query_of_withheld_text_says_what_to_declare()
  skip_unless_withheld()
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

--- Whether a store documents anything is refused of one that withholds its documentation, and not answered no.
local function test_a_store_that_withholds_its_docs_is_not_taken_for_one_without()
  skip_unless_withheld()
  for _, db in ipairs(Store.databases()) do
    local ran, why = pcall(function(): boolean?
      local held, _ = Doc.documented(db)
      return held
    end)
    assert(not ran and tostring(why):find("store_text = true", 1, true) ~= nil, tostring(why))
  end
end
