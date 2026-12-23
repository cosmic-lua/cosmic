--- Checks a branch the way its pull request will be, and hands it to a train, in one command:
---
---     bin/cosmic ci/driver.tl hand-over
---     bin/cosmic ci/driver.tl hand-over --title "area: summary" --body FILE
---
--- Both merge `origin/main` into the branch, check the whole tree, run the
--- test modules the branch changed with `--check-types`, then the whole suite. Every one of them runs,
--- so one call names all that fails, a line for each failure, and the file that holds the rest.
--- With `--title` and `--body` a branch that passed is pushed and its pull request opened,
--- ready for a train ([`ci/train.tl`] takes it once its `gate` is green), or the open one's text replaced.
--- The review comes between the two: run the first form before it.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failures = require("ci.failures")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Shape = require("cosmic.shape")

local record HandOver
  --- What a command came to: whether it exited 0, and all it wrote.
  record Ran
    ok: boolean
    output: string
  end
  record Context
    --- Runs a command line in the checkout.
    run: function(argv: {string}): Ran
    --- The API's client, asked for only where a pull request is to be opened.
    client: function(): GithubApi.Client
    --- `owner/name`.
    repository: string
    --- Where each check's whole output is kept.
    logs: string
  end
  --- A check: what its log is named after, and its command line.
  record Step
    name: string
    argv: {string}
  end
  --- What is sent of one: the last three where it is opened.
  record Fields
    title: string
    body: string
    head?: string
    base?: string
    draft?: boolean
  end
  --- The pull request to open: nil to check alone.
  record Request
    title: string
    body: string
  end
end

--- What is read of a pull request.
local record PullItem
  number: integer
  html_url: string
  draft: boolean
end
local PULL <const> = Shape.record_of("PullItem")

--- Test modules changed past this many are left to the train, as a pull request's `check` job leaves them.
local MOST <const> = 30

--- How long one command may run.
local LIMIT_MINUTES <const> = 60

--- The last lines said of a check that failed with no line [`Failures.pick`] knows.
local TAIL <const> = 10

--- The last `count` lines of `text`.
local function last_lines(text: string, count: integer): {string}
  local lines: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    lines[#lines + 1] = line
    if #lines > count then table.remove(lines, 1) end
  end
  return lines
end

--- What git printed for `words`, less its last newline. Raises with what it said where it fails.
local function git(c: HandOver.Context, words: {string}): string
  local ran = c.run({ "git", table.unpack(words) })
  local said = ran.output:gsub("%s+$", "")
  if not ran.ok then error("git " .. table.concat(words, " ") .. ": " .. said, 0) end
  return said
end

--- The branch to hand over, with main merged into it. Raises where the checkout holds what would not be pushed.
local function merged_branch(c: HandOver.Context): string
  local branch = git(c, { "branch", "--show-current" })
  if branch == "" or branch == "main" then error("check out the change's own branch first", 0) end
  local dirty = git(c, { "status", "--porcelain" })
  if dirty ~= "" then error("commit or remove these first:\n" .. dirty, 0) end
  git(c, { "fetch", "--quiet", "origin", "main" })
  local merged = c.run({ "git", "merge", "--quiet", "--no-edit", "FETCH_HEAD" })
  if not merged.ok then
    c.run({ "git", "merge", "--abort" })
    error("main does not merge; merge origin/main by hand:\n" .. merged.output, 0)
  end
  return branch
end

--- The test modules the branch changed that `cosmic test` runs.
local function changed_tests(c: HandOver.Context): {string}
  local files: mut {string} = {}
  local listed = git(c, { "diff", "--name-only", "--diff-filter=d", "FETCH_HEAD...HEAD" })
  for path in listed:gmatch("[^\n]+") do
    if path:find("_test%.tl$") ~= nil and path:find("^ci/fixtures/") == nil and path:find("^testdata/") == nil and #files < MOST then
      files[#files + 1] = path
    end
  end
  return files
end

--- Runs every check; the lines that say what failed, none where all passed.
local function check(c: HandOver.Context): {string}
  local steps: mut {HandOver.Step} = { { name = "check", argv = { "bin/cosmic", "check", "." } } }
  local tests = changed_tests(c)
  if #tests > 0 then
    steps[#steps + 1] = { name = "changed-types",
      argv = { "bin/cosmic", "test", "--check-types", table.unpack(tests) } }
  end
  steps[#steps + 1] = { name = "suite", argv = { "bin/cosmic", "test", "--quiet" } }
  local said: mut {string} = {}
  for _, step in ipairs(steps) do
    local ran = c.run(step.argv)
    if not ran.ok then
      local log = c.logs .. "/" .. step.name .. ".log"
      assert(Fs.write(log, ran.output))
      said[#said + 1] = step.name .. " failed; all it said: " .. log
      local picked = Failures.pick(ran.output)
      if #picked == 0 then picked = last_lines(ran.output, TAIL) end
      for _, line in ipairs(picked) do
        said[#said + 1] = "  " .. line
      end
    end
  end
  return said
end

--- Opens the pull request of `branch`, or gives the open one `request`'s text; what to say of it.
local function open(c: HandOver.Context, branch: string, request: HandOver.Request): string
  local client = c.client()
  local pulls = "repos/" .. c.repository .. "/pulls"
  local owner = assert(c.repository:match("^[^/]+"))
  local found = assert(Shape.decode_into((assert(GithubApi.get(client,
    pulls .. "?state=open&base=main&head=" .. owner .. ":" .. branch))), Shape.list(PULL.spec)))[1]
  local method = if found == nil then "POST" else "PATCH" end
  local path = if found == nil then pulls else pulls .. "/" .. tostring(found.number) end
  local fields: HandOver.Fields = { title = request.title, body = request.body }
  if found == nil then
    fields = { title = request.title, body = request.body, head = branch, base = "main", draft = false }
  end
  local pull = assert(Shape.decode_into((assert(GithubApi.object(client, method, path, fields))), PULL.spec))
  local said = pull.html_url
  if pull.draft then
    said = said .. " is a draft: mark it ready to hand it to a train"
  end
  return said
end

--- Checks the branch and, given a `request`, hands it over; what to say of it. Raises with what failed.
function HandOver.hand_over(c: HandOver.Context, request?: HandOver.Request): string
  local branch = merged_branch(c)
  local tested = git(c, { "rev-parse", "HEAD" })
  local failed = check(c)
  if #failed > 0 then error(table.concat(failed, "\n"), 0) end
  if request == nil then return branch .. " passed every check" end
  -- An edit or a commit made while the checks ran was not tested.
  if git(c, { "status", "--porcelain" }) ~= "" or git(c, { "rev-parse", "HEAD" }) ~= tested then
    error("the checkout changed while its checks ran; run this again", 0)
  end
  git(c, { "push", "--quiet", "--set-upstream", "origin", tested .. ":refs/heads/" .. branch })
  return open(c, branch, request)
end

--- The options of `driver.tl hand-over`.
function HandOver.spec(): {string:Flags.Option}
  return {
    ["--title"] = { value = "title", about = "the pull request's title, `area: summary`; with --body, push and open it" },
    ["--body"] = { value = "file", about = "the file that holds the pull request's description" },
  }
end

--- Runs a command line in the working directory, both its outputs as one.
local function run_here(argv: {string}): HandOver.Ran
  local result, why = Child.run({ "/usr/bin/env", table.unpack(argv) },
    { stdin = "null", stdout = "capture", stderr = "stdout", timeout_ns = Clock.minutes(LIMIT_MINUTES) })
  if result == nil then return { ok = false, output = tostring(why) } end
  local late = if result.timed_out then "\nended after " .. tostring(LIMIT_MINUTES) .. " minutes" else "" end
  return { ok = result.ok, output = (result.stdout or "") .. late }
end

--- `driver.tl hand-over`: 0 once the branch passed and, where asked, is handed over; 1 where a check or
--- GitHub refused it; 2 for a line it cannot read. `context` stands in for the live one.
function HandOver.command(got: Flags.Parsed, context?: HandOver.Context): integer
  local title, file = got.values["--title"], got.values["--body"]
  if #got.words > 0 or (title == nil) ~= (file == nil) then
    local _, _ = Fs.put(Fs.stderr, "driver.tl hand-over: takes --title and --body together, or neither\n")
    return 2
  end
  local passed, said = pcall(function(): string
    local request: HandOver.Request? = nil
    if title ~= nil and file ~= nil then
      request = { title = title, body = assert(Fs.read(file)) }
    end
    local env = Env.all()
    local repository = env["GITHUB_REPOSITORY"] or ""
    return HandOver.hand_over(context or {
      run = run_here,
      client = function(): GithubApi.Client return (assert(GithubApi.live(env))) end,
      repository = if repository == "" then "cosmic-lua/cosmic" else repository end,
      logs = assert(Fs.mkdtemp("hand-over")),
    }, request)
  end)
  local _, _ = Fs.put(if passed then Fs.stdout else Fs.stderr end, "hand-over: " .. tostring(said) .. "\n")
  return if passed then 0 else 1 end
end

return HandOver
