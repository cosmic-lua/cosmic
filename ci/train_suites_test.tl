--- What a train runs of the slow suites, against a git that answers from a table and an output
--- kept in a list; no test runs the host's git.
local ChangedPaths = require("ci.changed_paths")
local GithubFake = require("ci.github_fake")
local TrainSuites = require("ci.train_suites")

local BASE <const> = ("a1"):rep(20)

--- What it says to $GITHUB_OUTPUT, and its status, for a HEAD
--- whose message is `message` and which changed `paths`; `broken`
--- starts the git command that fails.
local function chosen(message: string, paths: {string}, broken: string, alone?: boolean): string, integer
  local fake = GithubFake.new(function(_path: string, _nth: integer): string? return nil end)
  local code = TrainSuites.choose({ BASE = BASE,
    GITHUB_REF = if alone == true then "refs/heads/train/main-5-1" else "refs/heads/train/run-5-1" end }, fake.host, function(argv: {string}, _seconds: integer): ChangedPaths.Ran
      local line = table.concat(argv, " ")
      if broken ~= "" and line:sub(1, #broken) == broken then return { ok = false, output = "" } end
      if argv[1] == "log" then return { ok = true, output = message } end
      if argv[1] == "fetch" then return { ok = true, output = "" } end
      assert(argv[1] == "diff", line)
      return { ok = true, output = if #paths == 0 then "" else table.concat(paths, "\0") .. "\0" end }
    end)
  return table.concat(fake.outputs, "\n"), code
end

local SHARE <const> = "Fix (#1)\n\nWhy.\n\nChecked-share: 2/4\nLanded-from: #1 at aa1\n"
local QUARTER <const> = '{"name": "linux-x86_64-checked-2of4", "phase": "checked", "worker": "linux-x86_64-checked", "shard": "2/4"}'
local NARROWING <const> = '{"name": "linux-x86_64-checked-narrowing-2of4", "phase": "narrowing", "worker": "linux-x86_64-checked-narrowing", "shard": "2/4"}'

--- A train runs the share its last commit names of both suites; a change to
--- what the core is built from, or a wide share, runs the checked suite whole.
local function test_a_train_runs_its_share_and_what_its_change_reaches()
  local quarter = "checked=[" .. QUARTER .. ", " .. NARROWING .. "]"
  local record Case
    paths: {string}
    message?: string
    whole?: boolean
    alone?: boolean
  end
  local cases: mut {Case} = {
    { paths = { "lang/x.tl", "core/x_test.tl", "doc/macos.md", "internal/build/patch_test.tl", "build.zig.md" } },
    { paths = {} },
    { paths = {}, message = "Test main alone\n\nChecked-share: 2/4\n", alone = true },
    { paths = {}, message = "Test main alone\n\nChecked-share: 2/4 wide\n", whole = true, alone = true },
    { paths = { "lang/x.tl" }, message = (SHARE:gsub("2/4", "2/4 wide")), whole = true },
    { paths = { "vendor/onecrl.md", ".github/x.yml", "a.md" }, whole = true },
  }
  for _, path in ipairs({ "core/x.c", "vendor/lua/lvm.c", "patch/zig-lib/a.patch", "build.zig", "bin/zig.pin", "internal/build/patch.tl" }) do
    cases[#cases + 1] = { paths = { "lang/x.tl", path }, whole = true }
  end
  for i, case in ipairs(cases) do
    local said, code = chosen(case.message or SHARE, case.paths, if case.alone == true then "fetch" else "" end, case.alone)
    local where = "case " .. tostring(i) .. " " .. table.concat(case.paths, " ") .. ": " .. said
    local whole = case.whole == true
    assert(code == 0, where)
    assert((said:find(quarter, 1, true) ~= nil) == (not whole), where)
    assert((said:find('"shard": "3/3"}, ' .. NARROWING .. "]", 1, true) ~= nil) == whole, where)
    assert((said:find("join=run", 1, true) ~= nil) == whole, where)
    assert((said:find("alone=run", 1, true) ~= nil) == (case.alone == true), where)
  end
end

--- Where git cannot say what changed, the checked suite runs whole; where it
--- cannot read HEAD, the step fails. A HEAD that names no share runs both suites whole.
local function test_what_it_cannot_tell_runs_whole()
  for _, broken in ipairs({ "fetch", "diff" }) do
    local said, code = chosen(SHARE, { "lang/x.tl" }, broken)
    assert(code == 0 and said:find('"3/3"', 1, true) ~= nil and said:find("join=run", 1, true) ~= nil and
        said:find("alone", 1, true) == nil, broken .. ": " .. said)
  end
  local _, failed = chosen(SHARE, { "lang/x.tl" }, "log")
  assert(failed == 1)
  local said, code = chosen("Fix\n", { "lang/x.tl" }, "")
  assert(code == 0 and said:find('"linux-x86_64-checked-narrowing-3"', 1, true) ~= nil and said:find("join=run", 1, true) ~= nil, said)
end

--- The share is read from the train's own lines alone, and the next
--- follows it, so any four trains in a row hold all four.
local function test_the_share_is_the_trains_own_line()
  local named: {string:string} = {
    [SHARE] = "2 false", ["Test main alone\n\nChecked-share: 4/4\n"] = "4 false", ["Checked-share: 1/4"] = "1 false",
    ["Checked-share: 3/4 wide\nLanded-from: #1 at aa1\n"] = "3 true",
    ["Checked-share: 2/4\n\nLanded-from: #1 at aa1\n"] = "0 false", ["x\n\nChecked-share: 2/4\n\nmore\nLanded-from: #1 at aa1\n"] = "0 false",
    ["Checked-share: 5/4\n"] = "0 false", ["Checked-share: 0/4\n"] = "0 false", ["Checked-share: 1/3\n"] = "0 false",
    ["Checked-share: 1/4 wider\n"] = "0 false", ["My Checked-share: 1/4\n"] = "0 false", [""] = "0 false",
  }
  for message, want in pairs(named) do
    local share = TrainSuites.named(message)
    assert(tostring(share.number) .. " " .. tostring(share.wide) == want, message)
  end
  local seen = ""
  local share: TrainSuites.Share = { number = 0, wide = true }
  for _ = 1, 5 do
    share = TrainSuites.after(share)
    assert(not share.wide and TrainSuites.named(TrainSuites.line(share)).number == share.number)
    seen = seen .. tostring(share.number)
  end
  assert(seen == "12341", seen)
end
