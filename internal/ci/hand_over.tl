--- Checks a branch as a pull request is checked, and hands it to a train in one command:
---
---     bin/cosmic cmd/ci hand-over
---     bin/cosmic cmd/ci hand-over --title "area: summary" --body FILE
---
--- Both forms merge `origin/main` into the branch, check the whole tree, run the changed test modules with
--- `--check-types` and again unsandboxed, as macOS runs them, and run the whole suite. Every check runs, so one call
--- reports what failed in each check (in at most 40 lines) and names the file holding the rest. With `--title` and
--- `--body`, a passing branch is pushed and its pull request is opened, or the open pull request's text is updated.
--- Unless `--draft` is given, the pull request is ready for a train ([`internal/ci/train.tl`] takes it once
--- its `gate` is green). Review comes between the two forms: run the first form before review. With `--no-suite`,
--- either form leaves the whole suite to the pull request's own checks.
---
--- With `--title` and `--body`, a branch on GitHub that the push could not move forward is refused before the checks
--- run. The exception is a branch left at the head of a closed pull request, with none open from it: the push replaces
--- it, because threads use one branch name again and again.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Failures = require("internal.ci.failures")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local Shape = require("cosmic.shape")
local Url = require("cosmic.url")

local record HandOver
  --- Result of running a command: whether it exited 0, and its standard output and standard error.
  record Ran
    ok: boolean
    output: string
    errors: string
  end
  record Context
    --- Runs a command line in the checkout.
    run: function(argv: {string}): Ran
    --- Returns the API client; called only when a pull request is to be opened.
    client: function(): GithubApi.Client
    --- `owner/name`.
    repository: string
    --- Where each check's whole output is kept.
    logs: string
  end
  --- A check step: its log name and command line.
  record Step
    name: string
    argv: {string}
  end
  --- Pull request fields sent to GitHub; `head`, `base` and `draft` are set only when opening a new pull request.
  record Fields
    title: string
    body: string
    head?: string
    base?: string
    draft?: boolean
  end
  --- Pull request to open; pass nil to run checks only.
  record Request
    title: string
    body: string
    draft: boolean
  end
end

--- Pull request fields read from GitHub.
local record PullItem
  number: integer
  html_url: string
  draft: boolean
end
local PULL <const> = Shape.record_of("PullItem")

--- A pull request's head commit.
local record Head
  sha: string
end

--- Pull request fields that tell whether a branch is still in use.
local record BranchPull
  number: integer
  state: string
  head: Head
end
local BRANCH_PULL <const> = Shape.record_of("BranchPull")

--- Maximum number of changed test modules run locally; any beyond this are left to the train, matching a pull
--- request's `check` job.
local MOST <const> = 30

--- The step in which a test can write into the checkout.
local UNSANDBOXED <const> = "changed-unsandboxed"

--- Maximum time in minutes that one command may run.
local LIMIT_MINUTES <const> = 60

--- Number of trailing lines shown when a check fails with no line recognized by [`Failures.pick`].
local TAIL <const> = 10

--- Returns the last `count` lines of `text`.
local function last_lines(text: string, count: integer): {string}
  local lines: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    lines[#lines + 1] = line
    if #lines > count then table.remove(lines, 1) end
  end
  return lines
end

--- Runs `git` with `words` and returns its standard output without the trailing newline. Raises with git's output if
--- the command fails.
local function git(c: HandOver.Context, words: {string}): string
  local ran = c.run({ "git", table.unpack(words) })
  if not ran.ok then
    error("git " .. table.concat(words, " ") .. ": " .. ran.output .. ran.errors, 0)
  end
  return (ran.output:gsub("%s+$", ""))
end

--- Merges main into the branch to hand over and returns its name. Raises if the checkout holds anything that would
--- not be pushed.
local function merged_branch(c: HandOver.Context): string
  local branch = git(c, { "branch", "--show-current" })
  if branch == "" or branch == "main" then error("check out the change's own branch first", 0) end
  local dirty = git(c, { "status", "--porcelain" })
  if dirty ~= "" then error("commit or remove these first:\n" .. dirty, 0) end
  if c.run({ "git", "rev-parse", "--quiet", "--verify", "MERGE_HEAD" }).ok then
    error("finish the merge that is under way first", 0)
  end
  git(c, { "fetch", "--quiet", "origin", "main" })
  local merged = c.run({ "git", "merge", "--quiet", "--no-edit", "FETCH_HEAD" })
  if not merged.ok then
    c.run({ "git", "merge", "--abort" })
    error("main does not merge; merge origin/main by hand:\n" .. merged.output .. merged.errors, 0)
  end
  return branch
end

--- Returns the API path that lists the pull requests from `branch`, as `query` narrows them.
local function pulls_path(c: HandOver.Context, branch: string, query: string): string
  local owner = assert(c.repository:match("^[^/]+"))
  return "repos/" .. c.repository .. "/pulls?" .. query .. "&head=" .. owner .. ":" .. Url.escape(branch)
end

--- Returns the commit that the push of `branch` is to replace, or nil if GitHub has no such branch or the push moves it
--- forward. Raises if GitHub's branch holds commits that the checkout lacks, unless it is the head of a closed pull
--- request and no pull request from it is open.
local function replaced(c: HandOver.Context, client: GithubApi.Client, branch: string): string?
  local there = git(c, { "ls-remote", "origin", "refs/heads/" .. branch }):match("^%x+")
  if there == nil or c.run({ "git", "merge-base", "--is-ancestor", there, "HEAD" }).ok then
    return nil
  end
  local pulls = assert(Shape.decode_into((assert(GithubApi.get(client, pulls_path(c, branch, "state=all&per_page=100")))),
    Shape.list(BRANCH_PULL.spec)))
  local closed = false
  for _, pull in ipairs(pulls) do
    if pull.state == "open" then
      closed = false
      break
    end
    closed = closed or pull.head.sha == there
  end
  if closed then return there end
  error("origin's " .. branch .. " is at " .. there .. ", which this branch does not hold, so the push would be refused; " ..
      "merge it (git fetch origin " .. branch .. " && git merge FETCH_HEAD) or use another branch name", 0)
end

--- Returns the changed test modules that `cosmic test` runs (up to [`MOST`]) and the count of any additional changed
--- test modules beyond [`MOST`].
local function changed_tests(c: HandOver.Context): {string}, integer
  local files: mut {string} = {}
  local left_out = 0
  local listed = git(c, { "-c", "core.quotePath=false", "diff", "--name-only", "--diff-filter=d", "FETCH_HEAD...HEAD" })
  for path in listed:gmatch("[^\n]+") do
    -- Files under testdata/ are test inputs, and files under internal/ci/fixtures/ run only under the CI driver.
    if path:find("_test%.tl$") ~= nil and path:find("^internal/ci/fixtures/") == nil and not ("/" .. path):find("/testdata/", 1, true) then
      if #files < MOST then files[#files + 1] = path else left_out = left_out + 1 end
    end
  end
  return files, left_out
end

--- Runs every check, without the whole suite if `no_suite`, and returns the failure summary lines (empty if all
--- checks pass) and the number of changed test modules not run by themselves.
local function check(c: HandOver.Context, no_suite: boolean): {string}, integer
  local steps: mut {HandOver.Step} = { { name = "check", argv = { "bin/cosmic", "check", "." } } }
  local tests, left_out = changed_tests(c)
  if #tests > 0 then
    steps[#steps + 1] = { name = "changed-types",
      argv = { "bin/cosmic", "test", "--check-types", table.unpack(tests) } }
    -- A pull request's `check` job does this under the macOS leg's promises and limits too
    -- (internal/ci/orchestration.tl's `phase_changed_unsandboxed`), which a machine of a person need not keep. Every
    -- test runs, because a pass that stands would hide that the test writes into the checkout.
    steps[#steps + 1] = { name = UNSANDBOXED,
      argv = { "env", "COSMIC_TEST_SANDBOX=0", "COSMIC_TEST_PLATFORM=other", "bin/cosmic", "test", "--all", table.unpack(tests) } }
  end
  if not no_suite then
    steps[#steps + 1] = { name = "suite", argv = { "bin/cosmic", "test", "--quiet" } }
  end
  local said: mut {string} = {}
  for _, step in ipairs(steps) do
    local ran = c.run(step.argv)
    if not ran.ok then
      local log = c.logs .. "/" .. step.name .. ".log"
      local whole = ran.output .. "\n" .. ran.errors
      assert(Fs.write(log, whole))
      said[#said + 1] = step.name .. " failed; full log: " .. log
      local picked = Failures.pick(whole)
      if #picked == 0 then picked = last_lines(whole, TAIL) end
      for _, line in ipairs(picked) do
        said[#said + 1] = "  " .. line
      end
    end
    if step.name == UNSANDBOXED then
      -- The checkout was clean before the checks.
      local wrote = git(c, { "status", "--porcelain" })
      if wrote ~= "" then
        said[#said + 1] = step.name .. ": the checkout changed during the checks; a test may not write into it:\n" .. wrote
      end
    end
  end
  return said, left_out
end

--- Opens a pull request for `branch` or updates the existing open pull request with `request`'s title and body, and
--- returns a status message.
local function open(c: HandOver.Context, client: GithubApi.Client, branch: string, request: HandOver.Request): string
  local pulls = "repos/" .. c.repository .. "/pulls"
  local found = assert(Shape.decode_into((assert(GithubApi.get(client, pulls_path(c, branch, "state=open&base=main")))),
    Shape.list(PULL.spec)))[1]
  local method = if found == nil then "POST" else "PATCH" end
  local path = if found == nil then pulls else pulls .. "/" .. tostring(found.number) end
  local fields: HandOver.Fields = { title = request.title, body = request.body }
  if found == nil then
    fields = { title = request.title, body = request.body, head = branch, base = "main", draft = request.draft }
  end
  local pull = assert(Shape.decode_into((assert(GithubApi.object(client, method, path, fields))), PULL.spec))
  local said = pull.html_url
  if request.draft and not pull.draft then
    said = said .. " is already ready: make it a draft to keep it from a train"
  elseif pull.draft and not request.draft then
    said = said .. " is a draft: mark it ready to hand it to a train"
  end
  return said
end

--- Checks the branch, without the whole suite if `no_suite`, and, if `request` is given, pushes it and opens or
--- updates its pull request. Returns a status message, or raises with the failure details.
function HandOver.hand_over(c: HandOver.Context, request?: HandOver.Request, no_suite?: boolean): string
  -- Report a missing token now instead of after the checks run.
  local client = if request == nil then nil else c.client() end
  local branch = merged_branch(c)
  local tested = git(c, { "rev-parse", "HEAD" })
  -- Report a push that GitHub would refuse now too.
  local old = if client == nil then nil else replaced(c, client, branch) end
  local failed, left_out = check(c, no_suite == true)
  if #failed > 0 then error(table.concat(failed, "\n"), 0) end
  local rest = if left_out == 0 then "" else
    "; changed test files not run by themselves: " .. tostring(left_out) end
  if no_suite == true then rest = rest .. "; the whole suite did not run here" end
  if request == nil or client == nil then
    return branch .. (if no_suite == true then " passed its checks" else " passed every check" end) .. rest
  end
  -- An edit or a commit made while the checks ran was not tested.
  if git(c, { "status", "--porcelain" }) ~= "" or git(c, { "rev-parse", "HEAD" }) ~= tested then
    error("the checkout changed while its checks ran; run this again", 0)
  end
  local push: mut {string} = { "push", "--quiet", "--set-upstream" }
  -- The lease refuses the push if the branch moved meanwhile.
  if old ~= nil then push[#push + 1] = "--force-with-lease=refs/heads/" .. branch .. ":" .. old end
  push[#push + 1] = "origin"
  push[#push + 1] = tested .. ":refs/heads/" .. branch
  git(c, push)
  local opened, said = pcall(open, c, client, branch, request)
  if not opened then
    error(branch .. " passed and is pushed, but its pull request was not opened or updated: " .. tostring(said), 0)
  end
  return tostring(said) .. rest
end

--- Returns the command-line options for `cosmic-ci hand-over`.
function HandOver.spec(): {string:Flags.Option}
  return {
    ["--title"] = { value = "title", about = "the pull request's title, `area: summary`; with --body, push and open it" },
    ["--body"] = { value = "file", about = "the file that holds the pull request's description" },
    ["--draft"] = { about = "open the pull request as a draft, which no train takes" },
    ["--no-suite"] = { about = "leave the whole suite to the pull request's checks; the changed tests still run" },
  }
end

--- Runs a command line in the working directory. Only git is given the token: no check needs one.
local function run_here(argv: {string}): HandOver.Ran
  local env: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    if argv[1] == "git" or (name ~= "GH_TOKEN" and name ~= "GITHUB_TOKEN") then
      env[name] = value
    end
  end
  local result, why = Child.run({ "/usr/bin/env", table.unpack(argv) },
    { env = env, stdin = "null", stdout = "capture", stderr = "capture", timeout_ns = Clock.minutes(LIMIT_MINUTES) })
  if result == nil then return { ok = false, output = "", errors = tostring(why) } end
  local late = if result.timed_out then "\nended after " .. tostring(LIMIT_MINUTES) .. " minutes\n" else "" end
  return { ok = result.ok, output = result.stdout or "", errors = (result.stderr or "") .. late }
end

--- Runs `cosmic-ci hand-over` and returns 0 if the branch passes (and is handed over when requested), 1 if a check or
--- GitHub fails, or 2 for invalid options. `context` overrides the live context.
function HandOver.command(got: Flags.Parsed, context?: HandOver.Context): integer
  local title, file = got.values["--title"], got.values["--body"]
  if #got.words > 0 or (title == nil) ~= (file == nil) or (title == nil and got.set["--draft"] == true) then
    local _, _ = Descriptor.put(Descriptor.stderr, "cosmic-ci hand-over: takes --title and --body together, with or without --draft, or neither; --no-suite goes with both forms\n")
    return 2
  end
  local passed, said = pcall(function(): string
    local request: HandOver.Request? = nil
    if title ~= nil and file ~= nil then
      request = { title = title, body = assert(Fs.read(file)), draft = got.set["--draft"] == true }
    end
    local env = Env.all()
    local repository = env["GITHUB_REPOSITORY"] or ""
    return HandOver.hand_over(context or {
      run = run_here,
      client = function(): GithubApi.Client return (assert(GithubApi.live(env))) end,
      repository = if repository == "" then "cosmic-lua/cosmic" else repository end,
      logs = assert(Fs.mkdtemp("hand-over")),
    }, request, got.set["--no-suite"] == true)
  end)
  local _, _ = Descriptor.put(if passed then Descriptor.stdout else Descriptor.stderr end, "hand-over: " .. tostring(said) .. "\n")
  return if passed then 0 else 1 end
end

return HandOver
