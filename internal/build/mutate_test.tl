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
  assert(sites[1]!.last == 4 and sites[2]!.last == 8, "a block's last line is its end")
  assert(sites[3]!.accepted == "redundant" and sites[3]!.why == "the caller refuses it first")
  assert(sites[1]!.accepted == nil and sites[4]!.accepted == nil)
end

local function test_a_mutant_turns_off_the_condition_alone()
  local sites = mutate.sites(SOURCE)
  local text = mutate.mutant(SOURCE, sites[2]!)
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

--- What looks like a refusal and is none: a statement with an `end` or `else` of its own, a return of a value named
--- like a refusal, a line inside a long string.
local function test_lookalikes_are_no_sites()
  for _, text in ipairs({
      "if x then return nil, (function() return 1 end)() end\n",
      "if x then return nil else return 1 end\n",
      "if x then return failover_host end\n",
      "if x then return false or y end\n",
      "local t = [[\nif x then return nil end\n]]\n",
  }) do
    assert(#mutate.sites(text) == 0, text)
  end
  local commented = mutate.sites("if x then return nil end -- why\nif y then -- why\n  return fail(y)\nend\n")
  assert(#commented == 2 and commented[2]!.last == 4, "a refusal with a comment beside it was missed")
end

--- A finding on a line that ends inside a long string cannot be held by a trailing marker: none is written.
local function test_a_finding_inside_a_long_string_is_not_marked()
  local text = "local s = [[\nabc\n]]\n"
  assert(mutate.marked(text, "m.tl", "m.tl: 1 error of nil_not_allowed in its bodies on line 1, marked 0; fix") == nil)
end

--- A child run starts with no mark of the reboot that entered this process and no startup test handshake, and every
--- other variable.
local function test_a_child_takes_no_reboot_mark()
  local env = mutate.child_environment({ COSMIC_REBOOTED = "1", COSMIC_REBOOTED_TOOL = "/t", PATH = "/bin",
    COSMIC_PORTABLE_STARTUP_TEST_READY = "3", COSMIC_PORTABLE_STARTUP_TEST_GO = "4" })
  assert(env["COSMIC_REBOOTED"] == nil and env["COSMIC_REBOOTED_TOOL"] == nil and env["PATH"] == "/bin")
  assert(env["COSMIC_PORTABLE_STARTUP_TEST_READY"] == nil and env["COSMIC_PORTABLE_STARTUP_TEST_GO"] == nil)
end

--- The tests chosen are the test modules whose imports reach the module, nearest first; in cosmic's own tree, less a
--- fixture of the CI driver, which `cosmic test` there never runs.
local function test_the_closure_holds_the_importers_nearest_first(tmp: string)
  local path = tmp .. "/cosmic.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec([[
CREATE TABLE modules (path TEXT PRIMARY KEY, file TEXT, kind TEXT);
CREATE TABLE imports (path TEXT, requires TEXT);
INSERT INTO modules VALUES ('a', 'a.tl', 'module'), ('b', 'b.tl', 'module'), ('a_test', 'a_test.tl', 'test'),
  ('z_test', 'z_test.tl', 'test'), ('ci.fixtures.f_test', 'ci/fixtures/f_test.tl', 'test'), ('c_test', 'c_test.tl', 'test');
INSERT INTO imports VALUES ('b', 'a'), ('a_test', 'a'), ('z_test', 'b'), ('ci.fixtures.f_test', 'a');
]]))
  assert(db:close())
  local found = assert(mutate.closure_tests(path, "a.tl", true))
  assert(table.concat(found, ",") == "a_test.tl,z_test.tl", table.concat(found, ","))
  local project = assert(mutate.closure_tests(path, "a.tl", false))
  assert(table.concat(project, ",") == "a_test.tl,ci/fixtures/f_test.tl,z_test.tl", table.concat(project, ","))
  local none, _ = mutate.closure_tests(path, "nope.tl", true)
  assert(none == nil, "a file that is no module has no closure")
end
