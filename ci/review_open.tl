--- What review.yml's `open` job does with the fixes the weekly review's
--- agent made (`driver.tl review-open`). The agent runs in a job of its
--- own with no GitHub write token: it commits each fix on a branch
--- `weekly-review/<name>` and says its title and body in files, and that
--- job packs the branches into a git bundle beside a list of them
--- (ci/review.tl). This job, on a fresh runner with a clean checkout of
--- the commit of main the review started from and its ci/, holds each fix
--- to what the review may open before it pushes the branch and opens the
--- draft pull request, with a token the agent never held:
---
--- - at most 3 fixes, each named `weekly-review/<date>-<words>`;
--- - each a branch of that commit (HEAD here): it in its history, 1 to 20
---   commits above it;
--- - none changing `.github/`, `ci/` or bin/cosmic-bootstrap: the
---   workflows, the review's own instructions and the driver CI runs,
---   some of it with a token that writes before a person merges;
--- - a title of one line, a body of bounded size.
---
--- A fix that fails one is skipped, with a warning, and the rest are
--- opened; one that was pushed and could not be opened fails the job once
--- the rest were tried. A push makes its branch and refuses one that exists already
--- (a lease on no value), so no earlier branch, nor its pull request,
--- takes commits. It reads FIXES (the directory the artifact was downloaded
--- to), REPOSITORY, GITHUB_WORKSPACE (the checkout), GH_TOKEN and
--- GITHUB_API_URL.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")

local record ReviewOpen
  --- One fix, as the review's list names it.
  record Fix
    branch: string
    title: string
    body: string
  end
  record Fixes
    fixes: {Fix}
  end
  --- What a run of git answers: whether it succeeded, and its standard output.
  record Ran
    ok: boolean
    output: string
  end
  --- Runs git with `argv` in the checkout; `env` adds variables to its environment.
  type Git = function(argv: {string}, env?: {string:string}): Ran
  --- Whether `name` may name a fix's branch below `weekly-review/`: a
  --- date, then words of lower-case letters and digits joined by `-`.
  fix_name: function(name: string): boolean
  record Context
    client: GithubApi.Client
    repository: string
    --- The directory holding fixes.json and fixes.bundle.
    fixes: string
    --- The token, for git's push alone.
    token: string
    git: Git
    warn: function(line: string)
  end
end

local FIXES <const> = Shape.record_of("ReviewOpen.Fixes")

--- How many fixes a run may open, and how far above main one may reach.
local MOST_FIXES <const> = 3
local MOST_COMMITS <const> = 20
local MOST_TITLE <const> = 200
local MOST_BODY <const> = 60000

--- Paths a fix must not change: the workflows, and everything CI runs
--- as its driver rather than as the tree under test. ci/ and
--- bin/cosmic-bootstrap run with tokens that write once a change merges
--- (prerelease.yml, review.yml's `open`, ci-images.yml);
--- ci/agents/ is the review's own instructions. A fix there is a person's
--- to make.
local FORBIDDEN <const> = { "^%.github/", "^ci/", "^bin/cosmic%-bootstrap$" }

--- Why `fix` may not be opened, or nil where it may, before git reads it.
function ReviewOpen.fix_name(name: string): boolean
  return #name <= 80 and name:find("^%d%d%d%d%-%d%d%-%d%d%-[a-z0-9]+[a-z0-9%-]*$") ~= nil and
    name:find("%-%-") == nil and name:sub(-1) ~= "-"
end

local function malformed(fix: ReviewOpen.Fix): string?
  local name = fix.branch:match("^weekly%-review/(.+)$")
  if name == nil or not ReviewOpen.fix_name(name) then
    return "the branch is not weekly-review/<date>-<words>"
  end
  if fix.title == "" or #fix.title > MOST_TITLE or fix.title:find("[%c]") ~= nil then
    return "the title is empty, more than one line, or past the bytes a title may hold (" .. tostring(MOST_TITLE) .. ")"
  end
  if #fix.body > MOST_BODY then
    return "the body is past the bytes a body may hold (" .. tostring(MOST_BODY) .. ")"
  end
  return nil
end

--- Why the fetched fix at `ref` may not be opened, or nil where it may.
local function refused(c: ReviewOpen.Context, ref: string): string?
  if not c.git({ "merge-base", "--is-ancestor", "HEAD", ref }).ok then
    return "main's commit the review started from is not in its history"
  end
  local counted = c.git({ "rev-list", "--count", "HEAD.." .. ref })
  local commits = math.tointeger(tonumber((counted.output:gsub("%s+$", ""))))
  if not counted.ok or commits == nil or commits < 1 or commits > MOST_COMMITS then
    return "its commits above main are none, or past the most a fix may hold (" .. tostring(MOST_COMMITS) .. ")"
  end
  local changed = c.git({ "diff", "--name-only", "--no-renames", "-z", "HEAD", ref })
  if not changed.ok then return "git diff failed" end
  for path in changed.output:gmatch("[^%z]+") do
    for _, pattern in ipairs(FORBIDDEN) do
      if path:find(pattern) ~= nil then return "it changes " .. path end
    end
  end
  return nil
end

--- Pushes the fetched fix at `ref` to its branch, never forcing, with
--- the token in git's environment alone.
local function pushed(c: ReviewOpen.Context, ref: string, branch: string): boolean
  local header = "AUTHORIZATION: basic " .. Codec.base64("x-access-token:" .. c.token)
  local env: {string:string} = { GIT_CONFIG_COUNT = "1",
    GIT_CONFIG_KEY_0 = "http.https://github.com/.extraheader", GIT_CONFIG_VALUE_0 = header,
    GIT_TERMINAL_PROMPT = "0" }
  -- A lease on no value: the push makes the branch, and refuses one that
  -- exists, which a fast-forward would otherwise add commits to.
  return c.git({ "push", "--no-verify", "--force-with-lease=refs/heads/" .. branch .. ":",
    "https://github.com/" .. c.repository .. ".git", ref .. ":refs/heads/" .. branch }, env).ok
end

--- Opens what it may of the fixes, and says what it did, for the log.
function ReviewOpen.open(c: ReviewOpen.Context): string
  local listed = c.fixes .. "/fixes.json"
  local status = Fs.status(listed)
  if status == nil or not status.exists then return "the review made no fix: nothing to open" end
  local list = assert(FIXES:decode_into((assert(Fs.read(listed))))).fixes
  local bundle = c.fixes .. "/fixes.bundle"
  assert(c.git({ "bundle", "verify", "--quiet", bundle }).ok, "the fixes' bundle does not verify against main")
  local opened, unopened = 0, 0
  local said: mut {string} = {}
  for i, fix in ipairs(list) do
    local why = malformed(fix)
    if why == nil and i > MOST_FIXES then
      why = "it is past the most fixes a review may open (" .. tostring(MOST_FIXES) .. ")"
    end
    local ref = "refs/review/" .. tostring(i)
    if why == nil and not c.git({ "fetch", "--no-tags", "--no-write-fetch-head", bundle,
        "refs/heads/" .. fix.branch .. ":" .. ref }).ok then
      why = "the bundle holds no such branch"
    end
    if why == nil then why = refused(c, ref) end
    if why == nil and not pushed(c, ref, fix.branch) then
      why = "the push failed (does the branch exist?)"
    end
    if why == nil then
      local made, trouble = GithubApi.object(c.client, "POST", "repos/" .. c.repository .. "/pulls",
        { title = fix.title, head = fix.branch, base = "main", body = fix.body, draft = true })
      if made == nil then
        why = "opening the pull request failed: " .. trouble
        unopened = unopened + 1
      end
    end
    local named = fix.branch:sub(1, 120)
    if why ~= nil then
      c.warn("::warning::review-open: " .. named .. " is not opened: " .. why)
      said[#said + 1] = named .. ": skipped"
    else
      opened = opened + 1
      said[#said + 1] = named .. ": opened"
    end
  end
  -- A branch with no pull request is seen by no one, and its name is taken.
  assert(unopened == 0, "fixes were pushed and not opened, as the warnings above say (" .. tostring(unopened) ..
      "): do the repository's settings let Actions create pull requests?")
  return "opened " .. tostring(opened) .. " of the fixes (" .. tostring(#list) .. ")" ..
    (if #said > 0 then ": " .. table.concat(said, ", ") else "" end)
end

--- Git, run in `workspace` with this process's environment and `env`.
local function git_in(workspace: string, base: {string:string}): ReviewOpen.Git
  local program = Proc.find("git")
  return function(argv: {string}, env?: {string:string}): ReviewOpen.Ran
    if program == nil then return { ok = false, output = "" } end
    local words: mut {string} = { program }
    for _, word in ipairs(argv) do
      words[#words + 1] = word
    end
    local whole: mut {string:string} = {}
    for name, value in pairs(base) do
      whole[name] = value
    end
    for name, value in pairs(env or {}) do
      whole[name] = value
    end
    local result, _ = Child.run(words, { env = whole, cwd = workspace, stdin = "null", stdout = "capture",
      timeout_ns = Clock.minutes(5) })
    if result == nil or not result.ok then return { ok = false, output = "" } end
    return { ok = true, output = result.stdout or "" }
  end
end

--- The context the job's environment `env` gives.
function ReviewOpen.context(env: {string:string}): ReviewOpen.Context
  -- git gets no token but the one `pushed` hands it, and no gh helper.
  local base: mut {string:string} = {}
  for _, name in ipairs({ "PATH", "HOME", "LANG", "TMPDIR" }) do
    local value = env[name]
    if value ~= nil then base[name] = value end
  end
  return {
    client = assert(GithubApi.live(env)),
    repository = StepEnv.required(env, "REPOSITORY"),
    fixes = StepEnv.required(env, "FIXES"),
    token = StepEnv.required(env, "GH_TOKEN"),
    git = git_in(StepEnv.required(env, "GITHUB_WORKSPACE"), base),
    warn = function(line: string)
      local _, _ = Fs.put(Fs.stdout, line .. "\n")
    end,
  }
end

--- `driver.tl review-open`.
function ReviewOpen.command(argv: {string}, context?: ReviewOpen.Context): integer
  return StepEnv.run_command("review-open", argv, function(): string
    return ReviewOpen.open(context or ReviewOpen.context(Env.all()))
  end)
end

return ReviewOpen
