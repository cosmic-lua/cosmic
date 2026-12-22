local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Poll = require("cosmic.poll")
local Review = require("ci.review")

--- What a fake host saw, and what its calls return.
local record Seen
  gets: mut {string}
  runs: mut {string}
  started: mut {{string}}
  mut env: {string:string}
  mut closed: integer
  mut waited: integer
  said: mut {string}
  warned: mut {string}
  --- The tokens `get` returns, one a call, in turn; "" makes it refuse.
  tokens: mut {string}
  --- How many waits time out before the agent exits, and its status then.
  timeouts: integer
  mut status: integer
  --- The wait after which a signal is caught, 0 for none.
  mut signal_after: integer
  mut userns: boolean
  --- The command `run` fails, "" for none.
  mut failing: string
  mut clock: integer
  --- What the agent writes to its standard error, "" for nothing.
  mut stderr: string
  mut log: string
  --- Each read_as and list_as, as "<user> <path>".
  reads: mut {string}
  --- Whether pgrep finds a process of the agent's user each time.
  mut lingering: boolean
end

local function result(code: integer): Child.Result
  return { code = code, ok = code == 0, timed_out = false, captured = {}, truncated = false }
end

local function fake(seen: Seen): Review.Host
  return {
    get = function(url: string, headers: {string:string}): Http.Body?, string
      local got = url .. " " .. tostring(headers["Authorization"])
      seen.gets[#seen.gets + 1] = got
      local token = table.remove(seen.tokens, 1)
      if token == nil or token == "" then return nil, "refused" end
      return { status = 200, body = '{"value":"' .. token .. '"}', headers = {} }, ""
    end,
    run = function(argv: {string}): Child.Result?, string
      local line = table.concat(argv, " ")
      seen.runs[#seen.runs + 1] = line
      if seen.failing ~= "" and line:find(seen.failing, 1, true) ~= nil then
        return result(1), ""
      end
      if argv[1] == "/usr/bin/pgrep" then return result(if seen.lingering then 0 else 1 end), "" end
      for i, word in ipairs(argv) do
        if word == "create" and argv[i - 1] == "bundle" then
          assert(Fs.write(assert(argv[i + 1]), "a bundle"))
        end
      end
      return result(0), ""
    end,
    start = function(argv: {string}, env: {string:string}, log: string): Review.Started?, string
      seen.started[#seen.started + 1] = argv
      seen.env = env
      seen.log = log
      if seen.stderr ~= "" then assert(Fs.write(log, seen.stderr)) end
      return {
        wait = function(ns: integer): Child.Result?, string
          seen.waited = seen.waited + 1
          seen.clock = seen.clock + ns
          if seen.waited <= seen.timeouts then return nil, Poll.TIMEOUT end
          return result(seen.status), ""
        end,
        close = function()
          seen.closed = seen.closed + 1
        end,
      }, ""
    end,
    exists = function(_path: string): boolean
      return seen.userns
    end,
    read_as = function(user: string, path: string): string?, string
      seen.reads[#seen.reads + 1] = user .. " " .. path
      local text, why = Fs.read(path)
      if text == nil then return nil, tostring(why) end
      return text, ""
    end,
    list_as = function(user: string, dir: string): {string}?, string
      seen.reads[#seen.reads + 1] = user .. " " .. dir
      local names, why = Fs.list(dir)
      if names == nil then return nil, tostring(why) end
      return names, ""
    end,
    now = function(): integer
      return seen.clock
    end,
    sleep = function(ns: integer)
      seen.clock = seen.clock + ns
    end,
    cancelled = function(): integer
      if seen.signal_after > 0 and seen.waited >= seen.signal_after then return 15 end
      return 0
    end,
    say = function(line: string)
      seen.said[#seen.said + 1] = line
    end,
    warn = function(line: string)
      seen.warned[#seen.warned + 1] = line
    end,
  }
end

local function new_seen(tokens: {string}, timeouts: integer): Seen
  local copy: mut {string} = {}
  for i, token in ipairs(tokens) do
    copy[i] = token
  end
  return { gets = {}, runs = {}, started = {}, env = {}, closed = 0, waited = 0,
    said = {}, warned = {}, tokens = copy, timeouts = timeouts, status = 3, signal_after = 0,
    userns = false, failing = "", clock = 0, stderr = "", log = "", reads = {}, lingering = false }
end

--- The job's environment, with what review-user.sh made: the agent's
--- home with its fixes directory, and the identity token's directory.
local function env(temp: string): mut {string:string}
  assert(Fs.mkdirs(temp .. "/home/fixes"))
  assert(Fs.mkdirs(temp .. "/identity"))
  return { RUNNER_TEMP = temp, ACTIONS_ID_TOKEN_REQUEST_URL = "https://mint/?x=1",
    ACTIONS_ID_TOKEN_REQUEST_TOKEN = "secret", GITHUB_WORKSPACE = "/work/cosmic",
    GH_TOKEN = "bot", HOME = "/home/runner", REVIEW_USER = "cosmic-review", REVIEW_HOME = temp .. "/home",
    REVIEW_IDENTITY = temp .. "/identity", ACTIONS_RUNTIME_TOKEN = "runtime", ACTIONS_CACHE_URL = "https://cache/",
    COSMIC_BUILD_CACHE = temp .. "/build-cache/cache.db", PATH = "/home/runner/work/_temp/bin:/usr/bin",
    ANTHROPIC_ORGANIZATION_ID = "org", ANTHROPIC_FEDERATION_RULE_ID = "rule", ANTHROPIC_SERVICE_ACCOUNT_ID = "account",
    ANTHROPIC_API_KEY = "key", ANTHROPIC_IDENTITY_TOKEN_FILE = "/elsewhere", GITHUB_REPOSITORY = "cosmic-lua/cosmic",
    GITHUB_SHA = "abc", GITHUB_REF = "refs/heads/main", GITHUB_EVENT_NAME = "schedule", GITHUB_ACTIONS = "true",
    CI = "true", LANG = "C.UTF-8", LC_ALL = "C.UTF-8", TERM = "dumb", TZ = "UTC" }
end

--- The runs that end the agent's user's processes, once none is left.
local KILL_ALL <const> = "/usr/bin/sudo -n -u cosmic-review -- /bin/kill -KILL -1"
local KILL <const> = "/usr/bin/sudo -n /usr/bin/pkill -KILL -U cosmic-review"
local LEFT <const> = "/usr/bin/pgrep -U cosmic-review"

--- Waits of a second for 9 minutes: a refresh at 4 and at 8.
local NINE_MINUTES <const> = 9 * 60

local function test_review_refreshes_the_token_every_four_minutes(tmp: string)
  local seen = new_seen({ "one", "two", "three" }, NINE_MINUTES)
  seen.userns = true
  assert(Review.review(env(tmp), fake(seen)) == 3)
  assert(#seen.gets == 3, tostring(#seen.gets))
  assert(seen.gets[1] == "https://mint/?x=1&audience=https://api.anthropic.com bearer secret")
  local file = tmp .. "/identity/token"
  assert(assert(Fs.read(file)) == "three")
  -- The agent's group reads it (D027).
  assert(assert(Fs.stat(file)).mode & 0x1ff == 0x1a0)
  assert(seen.said[1] == "::add-mask::one" and seen.said[3] == "::add-mask::three")
  assert(seen.runs[1] == "/usr/bin/sudo /usr/sbin/sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0" and
      seen.runs[2] == KILL_ALL and seen.runs[3] == KILL and seen.runs[4] == LEFT and #seen.runs == 4,
    table.concat(seen.runs, "|"))
  -- The pinned driver, as the agent's own user, in that user's copy of the tree (D027), which the shell enters
  -- once it is that user: the runner's may not (the review of 2026-12-20 never started).
  local argv = table.concat(assert(seen.started[1]), " ")
  assert(argv:find("/usr/bin/sudo -n --preserve-env -u cosmic-review /bin/sh -c umask 022 && cd \"$1\" && " ..
      "shift && exec \"$@\" sh " .. tmp .. "/home/cosmic /usr/local/bin/cosmic-review-driver agent ask ", 1, true) == 1,
    argv)
  assert(seen.log == tmp .. "/review-agent.log")
  assert(seen.env["ANTHROPIC_IDENTITY_TOKEN_FILE"] == file)
  assert(seen.env["REVIEW_FIXES"] == tmp .. "/home/fixes")
  assert(seen.env["ACTIONS_ID_TOKEN_REQUEST_URL"] == nil)
  assert(seen.env["ACTIONS_ID_TOKEN_REQUEST_TOKEN"] == nil)
  assert(seen.env["GH_TOKEN"] == "bot" and seen.env["HOME"] == tmp .. "/home")
  -- The allowlist alone, and the agent's own over the step's: no variable the runner
  -- added (its runtime token, a cache's address, a cache under its
  -- RUNNER_TEMP) reaches the agent's user.
  local names: mut {string} = {}
  for name, _ in pairs(seen.env) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(table.concat(names, " ") == "ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_IDENTITY_TOKEN_FILE ANTHROPIC_ORGANIZATION_ID " ..
      "ANTHROPIC_SERVICE_ACCOUNT_ID CI GH_TOKEN GITHUB_ACTIONS GITHUB_EVENT_NAME GITHUB_REF GITHUB_REPOSITORY GITHUB_SHA " ..
      "HOME LANG LC_ALL REVIEW_FIXES TERM TZ XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME",
    table.concat(names, " "))
  assert(seen.env["ANTHROPIC_ORGANIZATION_ID"] == "org" and seen.env["LANG"] == "C.UTF-8")
  assert(#seen.warned == 0 and seen.closed == 1)
end

local function test_review_skips_the_sysctl_where_the_kernel_has_none(tmp: string)
  local seen = new_seen({ "one" }, 0)
  assert(Review.review(env(tmp), fake(seen)) == 3)
  assert(#seen.runs == 3 and seen.runs[1] == KILL_ALL and seen.runs[2] == KILL, table.concat(seen.runs, "|"))
end

--- A process of the agent's user that outlives the kills fails the
--- review before anything it left is read: it could change it then.
local function test_a_process_left_fails_before_the_fixes_are_read(tmp: string)
  local seen = new_seen({ "one" }, 0)
  seen.status = 0
  seen.lingering = true
  assert(Review.review(env(tmp), fake(seen)) == 1)
  assert(#seen.runs == 30 and #seen.reads == 0, table.concat(seen.runs, "|"))
  assert(seen.warned[1] == "review: processes of cosmic-review outlived every kill (10)", seen.warned[1])
end

local function test_review_fails_before_the_agent_without_a_token(tmp: string)
  local seen = new_seen({}, 0)
  assert(Review.review(env(tmp), fake(seen)) == 1)
  assert(#seen.gets == 3, "each mint is tried 3 times")
  assert(#seen.started == 0 and #seen.runs == 0)
  assert(seen.warned[1] == "review: could not mint the identity token: refused")
end

local function test_a_mint_is_tried_again(tmp: string)
  local seen = new_seen({ "", "", "one" }, 0)
  assert(Review.review(env(tmp), fake(seen)) == 3)
  assert(#seen.warned == 0 and seen.clock >= Clock.seconds(10))
end

local function test_a_failed_refresh_keeps_the_last_token(tmp: string)
  local seen = new_seen({ "one", "", "", "", "", "", "", "two" }, 5 * 60)
  assert(Review.review(env(tmp), fake(seen)) == 3)
  assert(assert(Fs.read(tmp .. "/identity/token")) == "two")
  assert(#seen.gets == 8, "a failed refresh is made again 20 seconds on, not every second")
  assert(#seen.warned == 2 and seen.warned[1] == "review: could not refresh the identity token: refused")
end

local function test_a_failed_agent_says_only_its_complaints(tmp: string)
  local seen = new_seen({ "one" }, 0)
  seen.stderr = "bash git log --since=1.week\ncosmic: agent: federation: HTTP 401: denied\n"
  assert(Review.review(env(tmp), fake(seen)) == 3)
  assert(#seen.warned == 1 and seen.warned[1] == "cosmic: agent: federation: HTTP 401: denied", seen.warned[1])
  -- Why it never began, where sudo or the shell refused.
  local refused = new_seen({ "one" }, 0)
  refused.stderr = "sudo: a password is required\nsh: what a program the agent ran said\n"
  assert(Review.review(env(tmp), fake(refused)) == 3)
  assert(table.concat(refused.warned, "|") == "sudo: a password is required", table.concat(refused.warned, "|"))
end

--- A rehearsal passes only where the agent reached its credential and
--- the fix made for it was packed, and hands the agent no Claude variable.
local function test_a_rehearsal_holds_the_start_and_the_pack(tmp: string)
  local fix = "/home/fixes/2000-01-01-rehearsal"
  local function made(root: string): mut {string:string}
    local step = env(root)
    assert(Fs.mkdirs(root .. fix))
    assert(Fs.write(root .. fix .. "/title", "rehearsal\n"))
    assert(Fs.write(root .. fix .. "/body.md", "rehearsal\n"))
    return step
  end
  local seen = new_seen({ "one" }, 0)
  seen.status = 2
  seen.stderr = "cosmic: agent: ask: no credential: set ANTHROPIC_API_KEY\n"
  assert(Review.rehearse(made(tmp .. "/a"), fake(seen)) == 0, table.concat(seen.warned, "|"))
  assert(assert(seen.runs[1]):find("/usr/bin/sudo -n -H -u cosmic-review -- /bin/sh -c ", 1, true) == 1, seen.runs[1])
  assert(seen.env["ANTHROPIC_ORGANIZATION_ID"] == nil and seen.env["ANTHROPIC_FEDERATION_RULE_ID"] == nil)
  -- One that never began: the shell's own status 2 is no pass.
  local stopped = new_seen({ "one" }, 0)
  stopped.status = 2
  stopped.stderr = "sh: 1: cd: can't cd to /home/cosmic-review/cosmic\n"
  assert(Review.rehearse(made(tmp .. "/b"), fake(stopped)) == 1)
  assert(assert(stopped.warned[#stopped.warned]):find("did not reach its credential", 1, true) ~= nil)
  -- A fix that is not packed.
  local unpacked = new_seen({ "one" }, 0)
  unpacked.status = 2
  unpacked.stderr = seen.stderr
  unpacked.failing = " bundle create "
  assert(Review.rehearse(made(tmp .. "/c"), fake(unpacked)) == 1)
  assert(unpacked.warned[#unpacked.warned] == "review-rehearse: the agent's fix was not packed")
end

local function test_an_agent_that_succeeds_says_nothing_of_its_tools(tmp: string)
  local seen = new_seen({ "one" }, 0)
  seen.status = 0
  seen.stderr = "bash git log --since=1.week\ncosmic: agent: a note\n"
  assert(Review.review(env(tmp), fake(seen)) == 0)
  assert(#seen.warned == 0)
end

local function test_a_signal_ends_the_agent(tmp: string)
  local seen = new_seen({ "one" }, 1000)
  seen.signal_after = 2
  assert(Review.review(env(tmp), fake(seen)) == 128 + 15)
  assert(seen.waited == 2 and seen.closed == 1)
  assert(seen.warned[1] == "review: ended by signal 15")
end

local function test_a_failed_setup_starts_no_agent(tmp: string)
  local seen = new_seen({ "one" }, 0)
  seen.userns = true
  seen.failing = "sudo"
  assert(Review.review(env(tmp), fake(seen)) == 1)
  assert(#seen.started == 0)
  assert(seen.warned[1] == "review: /usr/bin/sudo /usr/sbin/sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0 failed: status 1")
end

local function test_a_missing_variable_is_named(tmp: string)
  local without = env(tmp)
  without["ACTIONS_ID_TOKEN_REQUEST_URL"] = nil
  local seen = new_seen({ "one" }, 0)
  assert(Review.review(without, fake(seen)) == 1)
  assert(#seen.gets == 0)
  assert(seen.warned[1] == "review: ACTIONS_ID_TOKEN_REQUEST_URL is not set: the job needs id-token: write")
end

--- The fixes the agent wrote are packed for `open`: a bundle of their
--- branches above main, and their list; a directory that is no fix is
--- left out with a warning, and none packs nothing.
local function test_the_agents_fixes_are_packed(tmp: string)
  local fixes = tmp .. "/home/fixes"
  assert(Fs.mkdirs(fixes .. "/2026-12-13-fix-a-guard"))
  assert(Fs.write(fixes .. "/2026-12-13-fix-a-guard/title", "Fix a guard\n"))
  assert(Fs.write(fixes .. "/2026-12-13-fix-a-guard/body.md", "What is wrong."))
  assert(Fs.mkdirs(fixes .. "/Not A Fix"))
  assert(Fs.mkdirs(fixes .. "/2026-12-13-no-body"))
  assert(Fs.write(fixes .. "/2026-12-13-no-body/title", "t"))
  local seen = new_seen({ "one" }, 0)
  seen.status = 0
  assert(Review.review(env(tmp), fake(seen)) == 0)
  local prefix = "/usr/bin/sudo -n -H -u cosmic-review -- /usr/bin/env GIT_CONFIG_GLOBAL=/dev/null " ..
    "GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor= -c core.hooksPath=/dev/null"
  local tree = tmp .. "/home/cosmic"
  assert(#seen.runs == 5 and seen.runs[4] == prefix .. " -C " .. tree .. " rev-parse --quiet --verify " ..
      "refs/heads/weekly-review/2026-12-13-fix-a-guard" and seen.runs[5] == prefix .. " -C " .. tree ..
      " bundle create " .. tmp .. "/home/fixes.bundle ^refs/remotes/origin/main " ..
      "refs/heads/weekly-review/2026-12-13-fix-a-guard",
    table.concat(seen.runs, "|"))
  -- Each file the agent left is read as its user (D027): a link to the
  -- runner's files reaches nothing.
  for _, read in ipairs(seen.reads) do
    assert(read:find("cosmic-review ", 1, true) == 1, read)
  end
  assert(assert(Fs.read(tmp .. "/review-out/fixes.bundle")) == "a bundle")
  local listed = assert(Fs.read(tmp .. "/review-out/fixes.json"))
  assert(listed:find('"branch":"weekly-review/2026-12-13-fix-a-guard"', 1, true) ~= nil and
      listed:find('"title":"Fix a guard"', 1, true) ~= nil and listed:find('"body":"What is wrong."', 1, true) ~= nil,
    listed)
  assert(#seen.warned == 2, table.concat(seen.warned, "|"))
  -- A branch git cannot find leaves its fix out, and packs nothing more.
  local missing = new_seen({ "one" }, 0)
  missing.status = 0
  missing.failing = " rev-parse "
  assert(Review.review(env(tmp), fake(missing)) == 0)
  assert(#missing.runs == 4, table.concat(missing.runs, "|"))
  -- No fix packs nothing, and writes no list.
  local empty = tmp .. "/empty"
  assert(Fs.mkdirs(empty))
  local quiet = new_seen({ "one" }, 0)
  quiet.status = 0
  assert(Review.review(env(empty), fake(quiet)) == 0)
  assert(#quiet.runs == 3 and not assert(Fs.status(empty .. "/review-out/fixes.json")).exists)
end
