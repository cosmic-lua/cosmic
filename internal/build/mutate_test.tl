local Sqlite = require("cosmic.sqlite")
local mutate = require("internal.build.mutate")

local SOURCE <const> = [[
local M = {}

function M.f(x: string?, n: integer): string?, string
  if x == nil then return nil, "no x" end
  if n < 0 then
    return nil, "n is " ..
      tostring(n)
  end
  -- mutation: redundant: the caller refuses it first
  if n > 9 then error("too big") end
  if n == 3 then return "three", "" end
  -- if n == 4 then return nil, "four" end
  if n == 5 then return refuse("five") end
  if n == 6 then
    local y = n
    return nil, tostring(y)
  end
  return x, ""
end

return M
]]

local function test_sites_are_the_ifs_whose_body_is_one_refusal()
  local sites = mutate.sites(SOURCE)
  local lines: mut {integer} = {}
  for _, site in ipairs(sites) do
    lines[#lines + 1] = site.line
  end
  -- Not line 11 (a return of a value), 12 (a comment) or 14 (two statements).
  assert(table.concat(lines, ",") == "4,5,10,13", table.concat(lines, ","))
  assert(sites[3]!.accepted == "redundant" and sites[3]!.why == "the caller refuses it first")
  assert(sites[1]!.accepted == nil and sites[4]!.accepted == nil)
end

local function test_a_mutant_turns_off_the_condition_alone()
  local sites = mutate.sites(SOURCE)
  local text = mutate.mutant(SOURCE, { sites[2]! })
  assert(text:find("\n  if (n < 0) and false then\n", 1, true) ~= nil, text)
  local _, changed = SOURCE:gsub("\n", "\n")
  local _, after = text:gsub("\n", "\n")
  assert(changed == after, "the mutant has another count of lines")
  assert(text:gsub("%(n < 0%) and false", "n < 0") == SOURCE, "the mutant changed more than its condition")
end

local function test_a_refusal_is_marked_on_each_line_it_counts()
  local refusal = table.concat({
    "lib/m.tl:7:17: `x` is `string?`, so it may be nil (nil_not_allowed): test it first",
    "lib/m.tl: 2 errors of nil_not_allowed in its bodies on line 7, marked 0; follow the fix above rather than add a marker",
    "lib/m.tl: 1 error of unused_name in its scopes on line 3, marked 0; follow the fix above rather than add a marker",
    "lib/m.tl: 2 errors of map_field in its bodies on line 4, marked 1; follow the fix above rather than add a marker",
    "lib/m.tl: 1 error of call in its calls on line 5, marked 0; follow the fix above rather than add a marker",
    "lib/other.tl: 1 error of nil_not_allowed in its bodies on line 1, marked 0; follow the fix above",
  }, "\n")
  local text = "a\nb\nc\nd -- checked: map_field\ne\nf\ng\n"
  local marked = assert(mutate.marked(text, "lib/m.tl", refusal))
  assert(marked == "a\nb\nc -- scoped: unused_name\nd -- checked: map_field -- checked: map_field\ne -- untyped: call\nf\n" ..
      "g -- checked: nil_not_allowed*2\n", marked)
  assert(mutate.marked(text, "lib/m.tl", "lib/m.tl: 1 error of x in its bodies on line 1; follow the fix above") == nil,
    "a project's refusal, which no marker holds, was marked")
end

local function test_a_verdict_reads_the_run()
  local site = mutate.sites(SOURCE)[1]!
  local caught = mutate.judged(site, { ok = false, timed_out = false, code = 1,
    output = "test: sandbox\ntest: FAIL  m_test test_x: no\ntest: 1 of 2 tests failed" })
  assert(caught.kind == "caught" and caught.detail == "test: FAIL  m_test test_x: no", caught.detail)
  assert(mutate.judged(site, { ok = true, timed_out = false, code = 0, output = "" }).kind == "survived")
  local accepted = mutate.sites(SOURCE)[3]!
  local kept = mutate.judged(accepted, { ok = true, timed_out = false, code = 0, output = "" })
  assert(kept.kind == "accepted" and kept.detail == "redundant: the caller refuses it first", kept.detail)
  assert(mutate.judged(accepted, { ok = false, timed_out = false, code = 1, output = "test: FAIL  a b: c" }).kind ==
      "marked but caught")
  local refused = mutate.judged(site, { ok = false, timed_out = false, code = 4,
    output = "cosmic: m.tl: the compiler refused it\nm.tl:7:1: `x` is nil (nil_not_allowed): fix\n" })
  assert(refused.kind == "not compiled" and refused.detail == "m.tl:7:1: `x` is nil (nil_not_allowed): fix",
    refused.detail)
  assert(mutate.judged(site, { ok = false, timed_out = true, output = "" }).kind == "timed out")
  assert(mutate.judged(site, { ok = false, timed_out = false, code = 5, output = "boom" }).kind == "error")
end

--- The forms a refusal takes: an `elseif`'s, one with a blank line before its `end`, one whose text holds `then` and
--- `end`, one whose condition is on more lines than one, and two on one line.
local FORMS <const> = [==[
local function f(x: string, y: integer): string?, string
  if y == 1 then
    print(x)
  elseif y == 2 then
    return nil, "two"
  -- mutation: race: only a race reaches it
  elseif y == 3 then return nil, "three"
  end
  if y == 4 then
    return nil, "then the end"

  end
  if x == "a" or
      x == "b" -- the second
  then
    return nil, "a or b"
  end
  if y == 5 then return m.refusal("five") elseif y == 6 then return m:problem("six") end
  --[[
  if y == 7 then return nil, "seven" end
  ]]
  return x, ""
end
]==]

local function test_each_form_of_a_refusal_is_a_site()
  local sites = mutate.sites(FORMS)
  local found: mut {string} = {}
  for i, site in ipairs(sites) do
    found[i] = tostring(site.line) .. " " .. FORMS:sub(site.from, site.to)
  end
  assert(table.concat(found, "; ") == "4 y == 2; 7 y == 3; 9 y == 4; 13 x == \"a\" or\n      x == \"b\"; 18 y == 5; 18 y == 6",
    table.concat(found, "; "))
  assert(sites[2]!.accepted == "race" and sites[1]!.accepted == nil)
  -- The lines a run that takes the arm reaches: the body's, or the whole refusal's where they share a line.
  local reached: mut {string} = {}
  for i, site in ipairs(sites) do
    reached[i] = tostring(site.first) .. "-" .. tostring(site.last)
  end
  assert(table.concat(reached, " ") == "5-5 7-7 10-10 16-16 18-18 18-18", table.concat(reached, " "))
  local text = mutate.mutant(FORMS, { sites[1]! })
  assert(text:find("\n  elseif (y == 2) and false then\n", 1, true) ~= nil, text)
  text = mutate.mutant(FORMS, { sites[4]! })
  assert(text:find("if (x == \"a\" or\n      x == \"b\") and false -- the second\n  then\n", 1, true) ~= nil, text)
end

--- What looks like a refusal and is none: an `else` that does more, a return of a value named like a refusal, a call of
--- a method named `error`, a line inside a long string.
local function test_lookalikes_are_no_sites()
  for _, text in ipairs({
      "if x then print(x) else return nil end\n",
      "if x then log:error(x) end\n",
      "if x then return end\n",
      "if x then return failover_host end\n",
      "if x then return false or y end\n",
      "local t = [[\nif x then return nil end\n]]\n",
  }) do
    assert(#mutate.sites(text) == 0, text)
  end
  local commented = mutate.sites("if x then return nil end -- why\nif y then -- why\n  return fail(y)\nend\n")
  assert(#commented == 2, "a refusal with a comment beside it was missed")
end

--- A finding on a line that ends inside a long string cannot be held by a trailing marker: none is written.
local function test_a_finding_inside_a_long_string_is_not_marked()
  local text = "local s = [[\nabc\n]]\n"
  assert(mutate.marked(text, "m.tl", "m.tl: 1 error of nil_not_allowed in its bodies on line 1, marked 0; fix") == nil)
end

--- A child run starts with no mark of the reboot that entered this process, is not told to stop at its first failure,
--- and has every other variable.
local function test_a_child_takes_no_reboot_mark()
  local env = mutate.child_environment({ COSMIC_REBOOTED = "1", COSMIC_REBOOTED_TOOL = "/t", COSMIC_TEST_BAIL = "1", PATH = "/bin" })
  assert(env["COSMIC_REBOOTED"] == nil and env["COSMIC_REBOOTED_TOOL"] == nil and env["COSMIC_TEST_BAIL"] == nil and env["PATH"] == "/bin")
  assert(env["COSMIC_TEST_ON_CHECKED"] == "0", "a mutant would be judged on the checked core")
end

--- The tests are the modules whose imports reach the module, those that import it first, then those named like it; in
--- cosmic's own tree also those that start the program, and no fixture of the CI driver.
local function test_the_tests_are_chosen_nearest_first(tmp: string)
  local path = tmp .. "/cosmic.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec([==[
CREATE TABLE modules (path TEXT PRIMARY KEY, file TEXT, kind TEXT, source BLOB);
CREATE TABLE imports (path TEXT, requires TEXT);
INSERT INTO modules SELECT column1, column2, column3, deflate(column4) FROM (VALUES
  ('serve', 'cmd/cosmic/serve.tl', 'module', ''), ('main', 'cmd/cosmic/main.tl', 'module', ''),
  ('serve_test', 'cmd/cosmic/serve_test.tl', 'test', ''), ('main_test', 'cmd/cosmic/main_test.tl', 'test', ''),
  ('serve_more_test', 'cmd/cosmic/serve_more_test.tl', 'test', ''),
  ('ci.fixtures.f_test', 'ci/fixtures/f_test.tl', 'test', ''),
  ('alone_test', 'cosmic/serve_alone_test.tl', 'test', ''),
  ('serve_tool_test', 'cmd/cosmic/serve_tool_test.tl', 'test', 'Test.policy{ profiles = { "system", "cosmic" } }'),
  ('other_tool_test', 'cmd/cosmic/other_tool_test.tl', 'test', 'Test.policy{ timeout = 3, profiles = {
    "cosmic" } }'));
INSERT INTO imports VALUES ('main', 'serve'), ('serve_test', 'serve'), ('main_test', 'main'),
  ('serve_more_test', 'main'), ('ci.fixtures.f_test', 'serve');
]==]))
  assert(db:close())
  local function told(stages: {{string}}): string
    local out: mut {string} = {}
    for i, stage in ipairs(stages) do
      out[i] = table.concat(stage, ",")
    end
    return table.concat(out, "; ")
  end
  local own = told((assert(mutate.chosen(path, "cmd/cosmic/serve.tl", true))))
  assert(own == "cmd/cosmic/serve_test.tl; cmd/cosmic/serve_more_test.tl,cmd/cosmic/serve_tool_test.tl; " ..
      "cmd/cosmic/main_test.tl; cmd/cosmic/other_tool_test.tl", own)
  local project = told((assert(mutate.chosen(path, "cmd/cosmic/serve.tl", false))))
  assert(project == "cmd/cosmic/serve_test.tl,ci/fixtures/f_test.tl; cmd/cosmic/serve_more_test.tl; " ..
      "cmd/cosmic/main_test.tl", project)
  local none, _ = mutate.chosen(path, "nope.tl", true)
  assert(none == nil, "a file that is no module has no tests")
end

--- The modules of a run's failed tests, each once, whatever else the run printed.
local function test_a_runs_failed_modules_are_read()
  local failed = mutate.failed_modules("test: sandbox\ntest: FAIL  a.b_test test_x: no\n  test: FAIL  c_test t\n" ..
      "test: FAIL  a.b_test test_y: no\ntest: FAIL  bad_test: the module failed to load\ntest: 2 of 3 tests failed\n")
  local names: mut {string} = {}
  for name in pairs(failed) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(table.concat(names, ",") == "a.b_test,bad_test", table.concat(names, ","))
end

--- Several refusals are turned off in one text, one inside the condition of another too.
local function test_a_mutant_turns_off_each_refusal_it_is_given()
  local text = "if x then return nil end\nif y then return nil end\nif z then return nil end\n"
  local sites = mutate.sites(text)
  assert(mutate.mutant(text, { sites[3]!, sites[1]! }) == "if (x) and false then return nil end\n" ..
      "if y then return nil end\nif (z) and false then return nil end\n")
  assert(mutate.mutant(text, {}) == text)
  local nested = "if f(function() if a then return nil end end) then return nil end\n"
  assert(mutate.mutant(nested, mutate.sites(nested)) ==
      "if (f(function() if (a) and false then return nil end end)) and false then return nil end\n")
end

--- The failed tests of a run, as selectors of the ones it was given; nil where it does not tell them all.
local function test_a_runs_failed_tests_are_read()
  local function told(tests: {string}, output: string, timed_out?: boolean): string
    local failed = mutate.failed_tests(tests, { ok = false, timed_out = timed_out == true, output = output })
    return if failed == nil then "unknown" else table.concat(failed, " ") end
  end
  local tests = { "a/b_test.tl", "c_test.tl:test_x", "c_test.tl:test_y", "d_test.tl:test_z", "doc/guides/x.md" }
  assert(told(tests, "test: FAIL  a.b_test test_q: no\ntest: FAIL  a.b_test test_p: no: why\n" ..
      "test: FAIL  c_test test_y: no\n") == "a/b_test.tl:test_p a/b_test.tl:test_q c_test.tl:test_y")
  assert(told(tests, "test: FAIL  c_test: did not load\ntest: FAIL  doc.guides.x line 3: no\n") ==
      "c_test.tl:test_x c_test.tl:test_y doc/guides/x.md")
  assert(told(tests, "test: FAIL  12 more tests fail as these do\n") == "unknown")
  assert(told(tests, "test: FAIL  c_test test_y: no\ntest: ERROR  /x: no\n") == "unknown")
  assert(told(tests, "test: FAIL  c_test test_y: no\n", true) == "unknown")
  assert(told(tests, "a.tl:1:2: (nil_not_allowed): refused\n") == "unknown")
end

--- What a mutant runs of the tests that failed: those it was to run, a file standing for its tests on either side.
local function test_the_tests_two_choices_share()
  local function both(tests: {string}, failed: {string}): string
    return table.concat(mutate.both(tests, failed), " ")
  end
  assert(both({ "a_test.tl", "b_test.tl:test_x" }, { "a_test.tl:test_p", "b_test.tl:test_y" }) == "a_test.tl:test_p")
  assert(both({ "b_test.tl:test_x", "c_test.tl" }, { "b_test.tl", "c_test.tl" }) == "c_test.tl b_test.tl:test_x")
  assert(both({ "b_test.tl:test_x" }, { "b_test.tl:test_x" }) == "b_test.tl:test_x")
  assert(both({ "b_test.tl:test_x" }, {}) == "")
end

--- An edit's place is told where the text holds it once, overlaps counted, and its mutant holds it as it is written.
local function test_an_edit_is_made_where_its_text_is_once()
  local text = "a = 1\nb = aa%1\n"
  local site = assert(mutate.edited(text, { old = "aa%1", new = "%0" }))
  assert(site.line == 2 and mutate.mutant(text, { site }) == "a = 1\nb = %0\n")
  local over = assert(mutate.edited(text, { old = "1\nb", new = "" }))
  assert(over.line == 1 and mutate.mutant(text, { over }) == "a =  = aa%1\n")
  for old, times in pairs({ ["a"] = 3, ["zz"] = 0, [""] = 0 }) do
    local none, why = mutate.edited(text, { old = old, new = "x" })
    assert(none == nil and why:find("holds the text of --old " .. tostring(times) .. " times", 1, true) == 1, old .. why)
  end
  local _, overlapping = mutate.edited("xaaa", { old = "aa", new = "" })
  assert(overlapping:find("2 times", 1, true) ~= nil, overlapping)
end

--- A mutant that does not parse is told so, whichever of the tool and the tests' build met it first; a tool that did
--- not rebuild itself for another reason is an error.
local function test_a_mutant_that_does_not_parse_is_not_compiled()
  local site = assert(mutate.edited("x = 1\n", { old = "1", new = "=" }))
  local finding = "cosmic: the tool is stale\nm.tl:1:5: expected an expression (expected_expression): write one\n"
  for code, kind in pairs({ [3] = "not compiled", [4] = "not compiled", [5] = "error" }) do
    local verdict = mutate.judged(site, { ok = false, timed_out = false, code = code, output = finding })
    assert(verdict.kind == kind, tostring(code) .. " " .. verdict.kind)
  end
  local other = mutate.judged(site, { ok = false, timed_out = false, code = 3, output = "cosmic: no boot\n" })
  assert(other.kind == "error", other.kind)
end
