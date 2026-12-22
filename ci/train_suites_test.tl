--- `train-suites`, against a git that answers from a table and an output
--- kept in a list; no test runs the host's git.
local ChangedPaths = require("ci.changed_paths")
local GithubFake = require("ci.github_fake")
local Regex = require("cosmic.regex")
local TrainSuites = require("ci.train_suites")

local BASE <const> = ("a1"):rep(20)

--- What `train-suites` says to $GITHUB_OUTPUT, and its status, for a HEAD
--- whose message is `message` and which changed `paths`; `texts` holds
--- the files a search meets, by `<commit>:<path>`, and `broken` starts the git command that fails.
local function chosen(message: string, paths: {string}, texts: {string:string}, broken: string, alone?: boolean): string, integer
  local fake = GithubFake.new(function(_path: string, _nth: integer): string? return nil end)
  local code = TrainSuites.choose({ BASE = BASE,
    GITHUB_REF = if alone == true then "refs/heads/train/main-5-1" else "refs/heads/train/run-5-1" end }, fake.host, function(argv: {string}, _seconds: integer): ChangedPaths.Ran
      local line = table.concat(argv, " ")
      if broken ~= "" and line:sub(1, #broken) == broken then return { ok = false, output = "" } end
      if argv[1] == "log" then return { ok = true, output = message } end
      if argv[1] == "fetch" then return { ok = true, output = "" } end
      if argv[1] == "diff" then
        return { ok = true, output = if #paths == 0 then "" else table.concat(paths, "\0") .. "\0" end }
      end
      if argv[1] == "show" then return { ok = true, output = "# why\ncore/listed_test.tl\n" } end
      assert(argv[1] == "grep", line)
      local rev = if line:find(" " .. BASE .. " -- ", 1, true) ~= nil then BASE else "HEAD" end
      assert(line:find(" " .. rev .. " -- ", 1, true) ~= nil, line)
      -- The pattern itself is asked, as git would.
      local pattern = assert(Regex.compile(assert(line:match("^grep %-l %-z %-I %-%-full%-name %-E %-e (.-) " .. rev .. " %-%- "))))
      local found = rev .. ":core/spawn.c\0"
      for place, text in pairs(texts) do
        if place:sub(1, #rev + 1) == rev .. ":" and pattern:test(text) then
          found = found .. place .. "\0"
        end
      end
      return { ok = true, output = found }
    end)
  return table.concat(fake.outputs, "\n"), code
end

local SHARE <const> = "Fix (#1)\n\nWhy.\n\nChecked-share: 2/4\nLanded-from: #1 at aa1\n"
local QUARTER <const> = '{"name": "linux-x86_64-checked-2of4", "phase": "checked", "worker": "linux-x86_64-checked", "shard": "2/4"}'
local NARROWING <const> = '{"name": "linux-x86_64-checked-narrowing-2of4", "phase": "narrowing", "worker": "linux-x86_64-checked-narrowing", "shard": "2/4"}'

--- A train runs the share its last commit names of both suites; a change to
--- what the core is built from runs the checked suite whole and macOS, one
--- to code for macOS runs macOS, and a wide share asks for both.
local function test_a_train_runs_its_share_and_what_its_change_reaches()
  local quarter = "checked=[" .. QUARTER .. ", " .. NARROWING .. "]"
  local record Case
    paths: {string}
    texts?: {string:string}
    message?: string
    whole?: boolean
    macos?: boolean
    alone?: boolean
  end
  local darwin <const> = 'if Os.name() == "Darwin" then'
  local cases: mut {Case} = {
    { paths = { "lang/x.tl", "core/x_test.tl", "doc/macos.md", "internal/build/patch_test.tl", "build.zig.md" } },
    { paths = {} },
    { paths = {}, message = "Test main alone\n\nChecked-share: 2/4\n", alone = true },
    { paths = {}, message = "Test main alone\n\nChecked-share: 2/4 wide\n", whole = true, macos = true, alone = true },
    { paths = { "lang/x.tl" }, message = (SHARE:gsub("2/4", "2/4 wide")), whole = true, macos = true },
    -- A file whose code for macOS the change adds or removes counts too.
    { paths = { "cosmic/net.tl" }, texts = { ["HEAD:cosmic/net.tl"] = darwin }, macos = true },
    { paths = { "cosmic/net.tl" }, texts = { [BASE .. ":cosmic/net.tl"] = darwin }, macos = true },
    { paths = { "cosmic/net.tl" }, texts = { ["HEAD:other.tl"] = darwin } },
    { paths = { "cosmic/net.tl" }, texts = { ["HEAD:cosmic/net.tl"] = "-- as macOS and Darwin do" } },
    { paths = { "vendor/onecrl.md", ".github/x.yml", "a.md" }, whole = true, macos = true },
    { paths = { "cosmic/child_seatbelt_test.tl" }, macos = true },
    { paths = { "core/listed_test.tl" }, macos = true },
    { paths = { "ci/darwin-tests.txt" }, macos = true },
  }
  for _, path in ipairs({ "core/x.c", "vendor/lua/lvm.c", "patch/zig-lib/a.patch", "build.zig", "bin/zig.pin", "internal/build/patch.tl" }) do
    cases[#cases + 1] = { paths = { "lang/x.tl", path }, whole = true, macos = true }
  end
  for _, text in ipairs({ "#ifdef __APPLE__", "Sandbox.on_macos()", "  Darwin) os=macos ;;", "darwin*)", 'os = "macos"', '"Darwin"', '"darwin"', "Darwin_x", "darwin_words", "fork_darwin",
      "aarch64-macos", "seatbelt", "Seatbelt", "sandbox-exec", "bin/verify-codesign" }) do
    cases[#cases + 1] = { paths = { "a.tl" }, texts = { ["HEAD:a.tl"] = "x " .. text .. " y" }, macos = true }
  end
  for i, case in ipairs(cases) do
    local said, code = chosen(case.message or SHARE, case.paths, case.texts or {}, if case.alone == true then "fetch" else "" end, case.alone)
    local where = "case " .. tostring(i) .. " " .. table.concat(case.paths, " ") .. ": " .. said
    local whole = case.whole == true
    assert(code == 0, where)
    assert((said:find(quarter, 1, true) ~= nil) == (not whole), where)
    assert((said:find('"shard": "3/3"}, ' .. NARROWING .. "]", 1, true) ~= nil) == whole, where)
    assert((said:find("join=run", 1, true) ~= nil) == whole, where)
    assert((said:find("macos=run", 1, true) ~= nil) == (case.macos == true), where)
    assert((said:find("alone=run", 1, true) ~= nil) == (case.alone == true), where)
  end
end

--- Where git cannot say what changed, everything runs; where it cannot read
--- HEAD, the step fails. A HEAD that names no share leaves ci.yml its own list.
local function test_what_it_cannot_tell_runs_whole()
  for _, broken in ipairs({ "fetch", "diff", "grep", "show" }) do
    local said, code = chosen(SHARE, { "lang/x.tl" }, {}, broken)
    assert(code == 0 and said:find('"3/3"', 1, true) ~= nil and said:find("join=run", 1, true) ~= nil and
        said:find("macos=run", 1, true) ~= nil and said:find("alone", 1, true) == nil, broken .. ": " .. said)
  end
  local _, failed = chosen(SHARE, { "lang/x.tl" }, {}, "log")
  assert(failed == 1)
  local said, code = chosen("Fix\n", { "lang/x.tl" }, {}, "")
  assert(code == 0 and said:find("checked=", 1, true) == nil and said:find("join=run", 1, true) ~= nil and
      said:find("macos", 1, true) == nil, said)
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
