--- [`internal.build.test_selection`]: how a selector chooses a test and what one that matches nothing is told.

local Fs = require("cosmic.fs")
local support = require("internal.build.test_support_fixture")
local TestSelection = require("internal.build.test_selection")

local function test_a_run_that_names_tests_is_failed_by_the_refusals_of_the_files_it_names_alone()
  local lines = {
    "cosmic/removed_example.tl:279:3: `function Friendly:greet` is not in the grammar (method_in_record): declare it",
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
  }
  assert(#TestSelection.refusals_of(lines, {}) == 3, "a run that names nothing is failed by every refusal")
  assert(#TestSelection.refusals_of(lines, { "internal/build/other_test.tl" }) == 0)
  assert(#TestSelection.refusals_of(lines, { "internal/build/one_test.tl" }) == 1)
  assert(#TestSelection.refusals_of(lines, { "internal/build" }) == 2)
  assert(TestSelection.refusals_of(lines, { "cosmic" })[1] == lines[1])
  assert(#TestSelection.refusals_of(lines, { "internal/build/one_test.tl:test_it" }) == 1,
    "a selector that names a test is its module's")
end

local function test_a_named_file_that_did_not_compile_is_shown_the_refusals_it_rests_on_first()
  local lines = {
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/two.tl: the compiler refused it\ninternal/build/two.tl:1:1: also wrong (code): fix",
    "internal/build/mid.tl: not compiled: it requires internal.build.one, which did not build",
  }
  local roots = { ["internal/build/one_test.tl"] = { 2 }, ["internal/build/one.tl"] = { 2 }, ["internal/build/two.tl"] = { 3 },
    ["internal/build/mid.tl"] = { 2, 3 } }
  local explained = TestSelection.explained(lines, roots, { "internal/build/one_test.tl" })
  local shown = explained.lines
  assert(#shown == 2 and shown[1] == lines[2] and shown[2] == lines[1], table.concat(shown, "|"))
  assert(explained.matched["internal/build/one_test.tl"] == true)
  -- A directory choosing the root and its dependents shows each line once, roots ahead of dependents.
  local whole = TestSelection.explained(lines, roots, { "internal/build" }).lines
  assert(#whole == 4 and whole[1] == lines[2] and whole[2] == lines[3], table.concat(whole, "|"))
  local mid = TestSelection.explained(lines, roots, { "internal/build/mid.tl" }).lines
  assert(#mid == 3 and mid[1] == lines[2] and mid[2] == lines[3] and mid[3] == lines[4], table.concat(mid, "|"))
  local none = TestSelection.explained(lines, roots, { "internal/build/absent_test.tl" })
  assert(#none.lines == 0 and none.matched["internal/build/absent_test.tl"] == nil)
end

--- A run shows the refusals it fails for with the roots apart from the files that only require one: all of them for a
--- run that names nothing, and for one that names files, theirs and the roots they rest on.
local function test_a_run_shows_the_refusals_it_fails_for_roots_apart_from_dependents()
  local lines = {
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/two.tl: the compiler refused it\ninternal/build/two.tl:1:1: also wrong (code): fix",
    "internal/build/mid.tl: not compiled: it requires internal.build.one, which did not build",
  }
  local roots = { ["internal/build/one_test.tl"] = { 2 }, ["internal/build/one.tl"] = { 2 }, ["internal/build/two.tl"] = { 3 },
    ["internal/build/mid.tl"] = { 2, 3 } }
  local whole = TestSelection.cascade(lines, roots, {})
  assert(#whole.roots == 2 and whole.roots[1] == lines[2], table.concat(whole.roots, "|"))
  assert(table.concat(whole.dependents, " ") == "internal/build/one_test.tl internal/build/mid.tl")
  local named = TestSelection.cascade(lines, roots, { "internal/build/one_test.tl" })
  assert(#named.roots == 1 and named.roots[1] == lines[2] and table.concat(named.dependents) == "internal/build/one_test.tl")
end

local function test_selection_is_exact_or_at_a_directory_boundary()
  assert(TestSelection.matches("internal.build.test_test", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(TestSelection.matches("internal/build/test_test.tl", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(TestSelection.matches("./internal/build", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(TestSelection.matches("./internal/build/", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(TestSelection.matches(".", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(TestSelection.matches("./", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not TestSelection.matches("", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not TestSelection.matches("/", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not TestSelection.matches("test_test", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not TestSelection.matches("internal/build/test", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not TestSelection.matches("build", "builder.other_test", "builder/other_test.tl"))
end

--- `--shard I/N` names one of N shares, from 1; nothing else does.
local function test_a_shard_is_one_of_n_shares_from_one()
  local shard = assert(TestSelection.shard("2/3"))
  assert(shard.index == 2 and shard.count == 3)
  shard = assert(TestSelection.shard("1/1"))
  assert(shard.index == 1 and shard.count == 1)
  for _, text in ipairs({ "0/2", "3/2", "1/0", "2", "/2", "1/", "-1/2", "1.5/2",
      "1/2/3", " 1/2", "99999999999999999999/99999999999999999999" }) do
    local refused, why = TestSelection.shard(text)
    assert(refused == nil and why:find("--shard must be I/N", 1, true) ~= nil, text)
  end
end

--- The N shares of one run's tests hold each test once, whatever order
--- they come in, spread every module's tests across them, and hold
--- about as many each. A test's share turns on its own id alone: a
--- test added moves no other test to another share, so a share of a
--- merge-queue entry holds the tests the same share of its base did.
local function test_the_shares_deal_each_test_once()
  local ids: mut {string} = {}
  for module = 1, 5 do
    for name = 1, module * 60 do
      ids[#ids + 1] = string.format("m%d test_%03d", module, name)
    end
  end
  local reversed: mut {string} = {}
  for i = #ids, 1, -1 do
    reversed[#reversed + 1] = support.nth(ids, i)
  end
  local added: mut {string} = { "m0 test_added" }
  for _, id in ipairs(ids) do
    added[#added + 1] = id
  end
  for count = 1, 4 do
    local held: mut {string:integer} = {}
    local sizes: mut {integer} = {}
    for index = 1, count do
      local dealt = TestSelection.dealt(ids, { index = index, count = count })
      local again = TestSelection.dealt(reversed, { index = index, count = count })
      local more = TestSelection.dealt(added, { index = index, count = count })
      local size = 0
      local modules: mut {string:boolean} = {}
      for id in pairs(dealt) do
        assert(again[id] == true, id .. " is dealt by the order the ids came in")
        assert(more[id] == true, id .. " moved to another share when a test was added")
        held[id] = (held[id] or 0) + 1
        size = size + 1
        modules[assert(id:match("^(%S+)"), id .. " names a module")] = true
      end
      for id in pairs(again) do
        assert(dealt[id] == true, id)
      end
      sizes[#sizes + 1] = size
      -- m1's sixty tests reach every share.
      assert(modules["m1"] == true, "share " .. tostring(index) .. " of " .. tostring(count) .. " holds none of m1")
    end
    for _, id in ipairs(ids) do
      assert(held[id] == 1, id .. " is in " .. tostring(held[id]) .. " of " .. tostring(count) .. " shares")
    end
    table.sort(sizes)
    -- 900 tests: each share within a fifth of an even deal.
    local even = #ids // count
    assert(support.nth(sizes, 1) >= even * 4 // 5 and support.nth(sizes, #sizes) <= even * 6 // 5,
      "shares of " .. tostring(count) .. " are uneven: " .. tostring(support.nth(sizes, 1)) .. " to " ..
        tostring(support.nth(sizes, #sizes)))
  end
end

--- Whether `selector` chooses the test `name` of one module.
local function selects(selector: string, path: string, file: string, name: string): boolean
  for _, one in ipairs(TestSelection.matching(TestSelection.index({ selector }), path, file)) do
    if one.test == nil or one.test == name then return true end
  end
  return false
end

local function test_a_selector_can_name_one_test_of_one_module()
  local path, file = "internal.build.test_test", "internal/build/test_test.tl"
  assert(selects("internal/build/test_test.tl:test_a", path, file, "test_a"))
  assert(selects("./internal/build/test_test.tl:test_a", path, file, "test_a"))
  assert(selects("internal.build.test_test:test_a", path, file, "test_a"))
  assert(not selects("internal/build/test_test.tl:test_a", path, file, "test_b"))
  assert(not selects("internal/build/test_test.tl:test_a", path, file, "test_ab"))
  assert(selects("internal/build/test_test.tl", path, file, "test_b"))
  -- A named test is looked for in one module, never under a directory.
  assert(not TestSelection.matches("build:test_a", path, file))
  assert(not TestSelection.matches(".:test_a", path, file))
  assert(TestSelection.matches("internal/build/test_test.tl:test_a", path, file))
  assert(selects("cosmic/hash_example.tl:hex_sha256", "cosmic.hash_example",
    "cosmic/hash_example.tl", "hex_sha256"))
  assert(selects("cosmic/hash_example.tl:Example.hex_sha256", "cosmic.hash_example",
    "cosmic/hash_example.tl", "hex_sha256"))
  assert(not selects("cosmic/hash_example.tl:Example.hex_sha256",
    "cosmic.hash_example", "cosmic/hash_example.tl", "digest"))
end

local function test_an_index_gives_a_module_the_selectors_that_match_it_each_once()
  local selectors = { "a.b_test", "./a/b_test.tl", "a/b_test.tl:test_x", "a", "a/", "./", ".", "", "/", "a/b", "b_test",
    "a:test_x", ".:test_x", "c/d", "c/d/", "c", "/a", "a/b_test.tl/", "top_test.tl", "top_test" }
  local index = TestSelection.index(selectors)
  local modules = { ["a.b_test"] = "a/b_test.tl", ["c.d.e_test"] = "c/d/e_test.tl", ["top_test"] = "top_test.tl",
    ["c.dd_test"] = "c/dd_test.tl", ["a"] = "a", ["f_test"] = "/a/f_test.tl" }
  for path, file in pairs(modules) do
    local expected: mut {string} = {}
    for _, selector in ipairs(selectors) do
      if TestSelection.matches(selector, path, file) then expected[#expected + 1] = selector end
    end
    local got: mut {string} = {}
    for _, one in ipairs(TestSelection.matching(index, path, file)) do
      got[#got + 1] = one.selector
    end
    table.sort(expected)
    table.sort(got)
    assert(table.concat(got, "\n") == table.concat(expected, "\n"), file .. ": " .. table.concat(got, " "))
  end
end

local function test_only_a_name_after_the_last_colon_names_a_test()
  assert(selects("a:b/c_test.tl:test_a", "a:b.c_test", "a:b/c_test.tl", "test_a"))
  assert(not selects("a:b/c_test.tl:test_a", "a:b.c_test", "a:b/c_test.tl", "test_b"))
  -- Anything else after the last `:` leaves the selector a path whole:
  -- each one selects the module it spells, and not another's.
  for _, whole in ipairs({ "C:\\dir\\x_test.tl", "a:b/c_test.tl", ":test_a",
      "x_test.tl:", "x_test.tl:Other.a", "x_test.tl:1a" }) do
    assert(selects(whole, "x_test", whole, "test_a"), whole)
    assert(not TestSelection.matches(whole, "x_test", "x_test.tl"), whole)
  end
end

local function test_a_refused_name_is_shown_the_nearest_names_first()
  local near = TestSelection.nearest("test_rows", { "test_b", "test_rows_escaped", "test_a",
    "test_row" })
  assert(table.concat(near, " ") == "test_rows_escaped test_row test_a test_b",
    table.concat(near, " "))
  local many: mut {string} = {}
  for i = 1, 12 do
    many[i] = string.format("test_%02d", i)
  end
  near = TestSelection.nearest("test_12x", many)
  assert(#near == 10 and near[1] == "test_12" and near[2] == "test_10", near[2])
end

--- A named file no test module is (a source with no test file of its own, or a test file that does not exist) is
--- refused naming the tests beside it that most likely test it: those named for it and those that require its module
--- first; a test named only like it where there is neither.
local function test_an_unmatched_file_names_the_tests_beside_it(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/host_names.tl", "return {}\n"))
  assert(Fs.write(root .. "/suite/host_names_parse_test.tl", "local function test_a() assert(true) end\n"))
  assert(Fs.write(root .. "/suite/host_requires_test.tl", "local function test_a() assert(true) end\n"))
  assert(Fs.write(root .. "/suite/probes_test.tl",
    'local names = require("suite.host_names")\nlocal function test_a() assert(names) end\n'))
  assert(Fs.write(root .. "/suite/hostile_test.tl", "local function test_a() assert(true) end\n"))
  local near = table.concat(TestSelection.near("suite/host_names_test.tl", root), " ")
  assert(near == "suite/host_names_parse_test.tl suite/probes_test.tl", near)
  assert(table.concat(TestSelection.near("suite/host_names.tl", root), " ") == near)
  -- Where nothing is named for it or requires it, the tests that share its first word.
  assert(table.concat(TestSelection.near("suite/host_other.tl", root), " ") ==
      "suite/host_names_parse_test.tl suite/host_requires_test.tl")
  assert(#TestSelection.near("suite/nothing_like_it_test.tl", root) == 0)
  assert(#TestSelection.near("suite/_test.tl", root) == 0, "an empty stem named every test")
  assert(#TestSelection.near("suite.host_names", root) == 0, "a module name is no file to look beside")
  for index = 1, 7 do
    assert(Fs.write(root .. "/suite/many_" .. tostring(index) .. "_test.tl", "\n"))
  end
  assert(#TestSelection.near("suite/many.tl", root) == 7)
  assert(TestSelection.unmatched({ "suite/host_names_test.tl", "nowhere", "suite/many.tl" }, root) ==
      "test: no test module matches: suite/host_names_test.tl (tests nearby: suite/host_names_parse_test.tl, " ..
      "suite/probes_test.tl), nowhere, suite/many.tl (tests nearby: suite/many_1_test.tl, suite/many_2_test.tl, " ..
      "suite/many_3_test.tl, suite/many_4_test.tl, suite/many_5_test.tl and 2 more); name a file, a directory, a " ..
      "module, a test (test_x), or a test of a file (x_test.tl:test_x)")
end
