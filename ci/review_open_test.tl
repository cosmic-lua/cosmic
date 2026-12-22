local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local ReviewOpen = require("ci.review_open")

local base <const> = "https://api.test/repos/owner/repo"

--- What a fake git and API saw, and how the git answers.
local record Seen
  git: mut {string}
  --- The environment each push was given.
  pushes: mut {{string:string}}
  api: mut {string}
  warned: mut {string}
  --- The argument a failing git command holds, "" for none.
  mut failing: string
  --- What the API answers a new pull request with.
  mut status: integer
  --- What `rev-list --count` and `diff --name-only` answer, for each ref.
  counts: mut {string:string}
  diffs: mut {string:string}
end

local function new_seen(): Seen
  return { git = {}, pushes = {}, api = {}, warned = {}, failing = "", status = 201, counts = {}, diffs = {} }
end

local function context(seen: Seen, fixes: string): ReviewOpen.Context
  local client: GithubApi.Client = {
    base = "https://api.test",
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local line = request.method .. " " .. request.url:sub(#base + 1) .. " " .. (request.body or "")
      seen.api[#seen.api + 1] = line
      return { status = seen.status, headers = {}, body = '{"number":1}' }, ""
    end,
    fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
  }
  return {
    client = client, repository = "owner/repo", fixes = fixes, token = "app-token",
    git = function(argv: {string}, env?: {string:string}): ReviewOpen.Ran
      local line = table.concat(argv, " ")
      seen.git[#seen.git + 1] = line
      if env ~= nil then seen.pushes[#seen.pushes + 1] = env end
      if seen.failing ~= "" and line:find(seen.failing, 1, true) == 1 then
        return { ok = false, output = "" }
      end
      local ref = argv[#argv] or ""
      if argv[1] == "rev-list" then
        return { ok = true, output = (seen.counts[(ref:gsub("^HEAD%.%.", ""))] or "1") .. "\n" }
      end
      if argv[1] == "diff" then
        return { ok = true, output = seen.diffs[ref] or "cosmic/x.tl\0" }
      end
      return { ok = true, output = "" }
    end,
    warn = function(line: string) seen.warned[#seen.warned + 1] = line end,
  }
end

local function write_fixes(dir: string, items: {string}): string
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/fixes.json", '{"fixes":[' .. table.concat(items, ",") .. "]}"))
  assert(Fs.write(dir .. "/fixes.bundle", "bundle"))
  return dir
end

local function fix(name: string, title?: string): string
  return '{"branch":"weekly-review/' .. name .. '","title":"' .. (title or "Fix it") .. '","body":"Why."}'
end

--- A fix that holds is fetched from the bundle alone, pushed without
--- force with the token in git's environment alone, and opened as a draft.
local function test_a_fix_is_pushed_and_opened_as_a_draft(tmp: string)
  local seen = new_seen()
  local said = ReviewOpen.open(context(seen, write_fixes(tmp .. "/f", { fix("2026-12-13-fix-a-guard") })))
  assert(said == "opened 1 of the fixes (1): weekly-review/2026-12-13-fix-a-guard: opened", said)
  assert(seen.git[1] == "bundle verify --quiet " .. tmp .. "/f/fixes.bundle", seen.git[1])
  assert(seen.git[2] == "fetch --no-tags --no-write-fetch-head " .. tmp ..
      "/f/fixes.bundle refs/heads/weekly-review/2026-12-13-fix-a-guard:refs/review/1", seen.git[2])
  local push = assert(seen.git[6])
  assert(push == "push --no-verify --force-with-lease=refs/heads/weekly-review/2026-12-13-fix-a-guard: " ..
      "https://github.com/owner/repo.git refs/review/1:refs/heads/weekly-review/2026-12-13-fix-a-guard", push)
  assert(push:find("app-token", 1, true) == nil and push:find("+", 1, true) == nil)
  assert(seen.git[3] == "merge-base --is-ancestor HEAD refs/review/1" and
      seen.git[4] == "rev-list --count HEAD..refs/review/1", tostring(seen.git[3]))
  local env = assert(seen.pushes[1])
  assert(env["GIT_CONFIG_KEY_0"] == "http.https://github.com/.extraheader" and
      env["GIT_CONFIG_VALUE_0"] == "AUTHORIZATION: basic eC1hY2Nlc3MtdG9rZW46YXBwLXRva2Vu", tostring(env["GIT_CONFIG_VALUE_0"]))
  local post = assert(seen.api[1])
  assert(#seen.api == 1 and post:find("^POST /pulls ") ~= nil, table.concat(seen.api, "|"))
  for _, part in ipairs({ '"draft":true', '"base":"main"', '"head":"weekly-review/2026-12-13-fix-a-guard"' }) do
    assert(post:find(part, 1, true) ~= nil, part .. ": " .. post)
  end
  assert(#seen.warned == 0)
end

--- What the review may not open is skipped, with a warning, and the rest
--- are opened: a bad name, a multi-line title, a fix past the third.
local function test_a_fix_it_may_not_open_is_skipped(tmp: string)
  local seen = new_seen()
  local said = ReviewOpen.open(context(seen, write_fixes(tmp .. "/f", {
    fix("main"), fix("2026-12-13-ok-one"), fix("2026-12-13-two", "a\\nb"), fix("2026-12-13-ok-four") })))
  assert(said:find("^opened 1 of the fixes %(4%)") ~= nil, said)
  assert(said:find("weekly-review/2026-12-13-ok-four: skipped", 1, true) ~= nil, said)
  assert(#seen.warned == 3 and #seen.api == 1, table.concat(seen.warned, "|"))
  local upper = new_seen()
  said = ReviewOpen.open(context(upper, write_fixes(tmp .. "/g", { fix("2026-12-13-Bad"), fix("2026-12-13-a--b") })))
  assert(said:find("^opened 0 of the fixes %(2%)") ~= nil and #upper.warned == 2, said)
  for _, line in ipairs(seen.git) do
    assert(line:find("weekly-review/main", 1, true) == nil, line)
  end
  for _, line in ipairs(upper.git) do
    assert(line:find("^fetch") == nil, line)
  end
end

--- A fix is held to main: main in its history, 1 to 20 commits above
--- it, nothing under .github/ or ci/agents/ changed; a fix git cannot
--- fetch or push is skipped too, and nothing of it is opened.
local function test_a_fix_is_held_to_main(tmp: string)
  local cases: {string:string} = {
    ["main's commit the review started from is not in its history"] = "merge-base",
    ["the bundle holds no such branch"] = "fetch",
    ["the push failed"] = "push",
  }
  for why, failing in pairs(cases) do
    local seen = new_seen()
    seen.failing = failing
    local said = ReviewOpen.open(context(seen, write_fixes(tmp .. "/case-" .. failing, { fix("2026-12-13-a") })))
    assert(said:find("^opened 0 of the fixes %(1%)") ~= nil and (seen.warned[1] or ""):find(why, 1, true) ~= nil, why .. ": " .. said)
    assert(#seen.api == 0)
  end
  local far = new_seen()
  far.counts["refs/review/1"] = "21"
  ReviewOpen.open(context(far, write_fixes(tmp .. "/far", { fix("2026-12-13-a") })))
  assert((far.warned[1] or ""):find("past the most a fix may hold (20)", 1, true) ~= nil and #far.api == 0)
  -- ci/ and bin/cosmic-bootstrap whole: main's run with tokens that write.
  for _, path in ipairs({ ".github/workflows/ci.yml", "ci/agents/weekly-review.md", "ci/images/ubuntu/Dockerfile",
      "ci/images.tl", "ci/cosmic-driver.pin", "ci/ref_caches.tl", "ci/driver.tl", "ci/github_api.tl",
      "ci/bootstrap-files.txt", "bin/cosmic-bootstrap" }) do
    local edits = new_seen()
    edits.diffs["refs/review/1"] = "cosmic/x.tl\0" .. path .. "\0"
    ReviewOpen.open(context(edits, write_fixes(tmp .. "/edit", { fix("2026-12-13-a") })))
    assert((edits.warned[1] or ""):find("it changes " .. path, 1, true) ~= nil and #edits.api == 0,
      tostring(edits.warned[1]))
    for _, line in ipairs(edits.git) do
      assert(line:find("^push") == nil, line)
    end
  end
end

--- A fix that was pushed and not opened fails the job, after the rest were
--- tried: its branch alone is seen by no one.
local function test_a_pushed_fix_that_is_not_opened_fails(tmp: string)
  local seen = new_seen()
  seen.status = 403
  local dir = write_fixes(tmp .. "/fixes", { fix("2026-12-13-one"), fix("2026-12-13-two") })
  local called, why = pcall(ReviewOpen.open, context(seen, dir))
  assert(not called and tostring(why):find("not opened, as the warnings above say (2)", 1, true) ~= nil, tostring(why))
  assert(#seen.pushes == 2 and #seen.warned == 2, table.concat(seen.warned, "|"))
end

--- No list opens nothing; a bundle that does not verify fails the job.
local function test_no_fixes_open_nothing_and_a_bad_bundle_fails(tmp: string)
  local seen = new_seen()
  assert(ReviewOpen.open(context(seen, tmp .. "/none")) == "the review made no fix: nothing to open")
  assert(#seen.git == 0)
  local bad = new_seen()
  bad.failing = "bundle verify"
  local dir = write_fixes(tmp .. "/bad", { fix("2026-12-13-a") })
  local ok, why = pcall(ReviewOpen.open, context(bad, dir))
  assert(not ok and tostring(why):find("does not verify", 1, true) ~= nil, tostring(why))
  assert(ReviewOpen.command({}, context(bad, dir)) == 1)
end
