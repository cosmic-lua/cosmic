local GithubApi = require("ci.github_api")
local Prerelease = require("ci.prerelease")
local ReleasePromote = require("ci.release_promote")

local base <const> = "https://api.test/repos/owner/repo"

--- Two commits' 40 hex digits, and the commit main names.
local older_sha <const> = string.rep("a", 40)
local newer_sha <const> = string.rep("b", 40)
local tip_sha <const> = string.rep("c", 40)

--- What a fake client was asked, and what it answers.
local record Fake
  calls: mut {string}
  bodies: mut {string}
end

--- What a fake client answers beside the list of releases.
local record Answers
  --- `releases/latest`; "{}" where nil.
  latest?: string
  --- A PATCH's status; 200 where nil.
  status?: integer
  --- How main compares with any commit; "ahead" where nil, a 404 where "".
  history?: string
  --- The committer date of any commit; the day of the tag that names it where nil.
  date?: string
  --- The commit any tag points at; the one its name gives where nil.
  tagged?: string
end

--- A client whose `send` returns `releases` for the list of releases and
--- `answers` for the rest, and records each request as "METHOD path" and
--- each body.
local function fake(releases: string, answers?: Answers): GithubApi.Client, Fake
  local given: Answers = answers or {}
  local latest, status, history, date = given.latest, given.status, given.history, given.date
  local seen: Fake = { calls = {}, bodies = {} }
  return {
    base = "https://api.test",
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local path = request.url:sub(#base + 1)
      seen.calls[#seen.calls + 1] = request.method .. " " .. path
      seen.bodies[#seen.bodies + 1] = request.body or ""
      if request.method == "PATCH" then
        return { status = status or 200, headers = {}, body = "{}" }, ""
      end
      if path == "/releases/latest" then
        return { status = 200, headers = {}, body = latest or "{}" }, ""
      end
      if path == "/branches/main" then
        return { status = 200, headers = {}, body = '{"name":"main","commit":{"sha":"' .. tip_sha .. '"}}' }, ""
      end
      if path:find("^/compare/") ~= nil then
        if history == "" then
          return { status = 404, headers = {}, body = '{"message":"Not Found"}' }, ""
        end
        return { status = 200, headers = {}, body = '{"status":"' .. (history or "ahead") .. '"}' }, ""
      end
      local tag = path:match("^/git/ref/tags/(.+)$")
      if tag ~= nil then
        return { status = 200, headers = {}, body = '{"ref":"refs/tags/' .. tag .. '","object":{"type":"commit","sha":"' ..
            (given.tagged or tag:sub(-40)) .. '"}}' }, ""
      end
      local commit = path:match("^/commits/(%x+)$")
      if commit ~= nil then
        local day = (releases:match("(%d+)%-" .. commit) or ""):gsub("^(%d%d%d%d)(%d%d)(%d%d)$", "%1-%2-%3")
        return { status = 200, headers = {}, body = '{"commit":{"committer":{"date":"' ..
            (date or day .. "T09:00:00Z") .. '"}}}' }, ""
      end
      return { status = 200, headers = {}, body = releases }, ""
    end,
    fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
  }, seen
end

--- Each asset `publish` uploads, uploaded.
local function uploaded(): string
  local items: mut {string} = {}
  for _, name in ipairs(Prerelease.assets()) do
    items[#items + 1] = '{"name":"' .. name .. '","state":"uploaded"}'
  end
  return "[" .. table.concat(items, ",") .. "]"
end
local all <const> = uploaded()

--- A release of the list, as JSON.
local function release(id: integer, tag: string, prerelease: boolean, published: string, assets?: string,
                       draft?: boolean): string
  local at = if published == "" then "null" else '"' .. published .. '"' end
  return '{"id":' .. tostring(id) .. ',"tag_name":"' .. tag .. '","draft":' .. tostring(draft == true) ..
    ',"prerelease":' .. tostring(prerelease) .. ',"published_at":' .. at .. ',"assets":' .. (assets or all) .. "}"
end

local function list(...: string): string
  local items: mut {string} = {}
  for _, item in ipairs({ ... }) do
    items[#items + 1] = item
  end
  return "[" .. table.concat(items, ",") .. "]"
end

local function context(client: GithubApi.Client, dry?: boolean): ReleasePromote.Context
  return { client = client, repository = "owner/repo", dry_run = dry == true, sleep = function(_ns: integer)
  end }
end

--- The newest prerelease is made the latest release, and read back.
local function test_the_newest_prerelease_is_promoted()
  local tag = "20261205-" .. newer_sha
  local client, seen = fake(list(release(1, "20261204-" .. older_sha, true, "2026-12-04T10:00:00Z"),
    release(2, tag, true, "2026-12-05T10:00:00Z")), { latest = '{"tag_name":"' .. tag .. '"}' })
  local said = ReleasePromote.promote(context(client))
  assert(said == tag .. " is promoted: it is the latest release", said)
  assert(seen.calls[6] == "PATCH /releases/2", table.concat(seen.calls, "|"))
  local body = seen.bodies[6]!
  assert(body:find('"prerelease":false', 1, true), body)
  assert(body:find('"make_latest":"true"', 1, true), body)
  assert(seen.calls[7] == "GET /releases/latest", table.concat(seen.calls, "|"))
end

--- The weekly case: last week's promoted release is older than the
--- newest prerelease, which is promoted. An asset with no `state` counts.
local function test_a_newer_prerelease_than_the_promoted_one_is_promoted()
  local tag = "20261212-" .. newer_sha
  local bare = (all:gsub(',"state":"uploaded"', ""))
  local client, seen = fake(list(release(2, tag, true, "2026-12-12T10:00:00Z", bare),
    release(1, "20261205-" .. older_sha, false, "2026-12-05T10:00:00Z")), { latest = '{"tag_name":"' .. tag .. '"}' })
  local said = ReleasePromote.promote(context(client))
  assert(said == tag .. " is promoted: it is the latest release", said)
  assert(seen.calls[6] == "PATCH /releases/2", table.concat(seen.calls, "|"))
end

--- A required asset named twice or missing, or an asset not yet uploaded, is no release `publish` finished.
local function test_a_release_of_other_assets_is_passed_over()
  local twice = '[{"name":"cosmic"},{"name":"cosmic"},{"name":"SHA256SUMS"},{"name":"source.json"}]'
  local missing = '[{"name":"cosmic"},{"name":"source.json"},{"name":"cosmic-linux-x86_64"}]'
  local open = all:sub(1, -2) .. ',{"name":"cosmic-macos-arm64","state":"open"}]'
  local client, seen = fake(list(release(1, "20261205-" .. newer_sha, true, "2026-12-05T10:00:00Z", twice),
    release(2, "20261205-" .. older_sha, true, "2026-12-05T11:00:00Z", missing),
    release(3, "20261204-" .. older_sha, true, "2026-12-04T11:00:00Z", open)))
  local said = ReleasePromote.promote(context(client))
  assert(said:find("nothing to do", 1, true), said)
  assert(#seen.calls == 1, table.concat(seen.calls, "|"))
end

--- Assets beyond the required three are passed over: a release from before the host programs, and one with an asset a
--- later publish adds, are each promoted.
local function test_a_release_with_more_or_fewer_extra_assets_is_promoted()
  local three = '[{"name":"cosmic"},{"name":"SHA256SUMS"},{"name":"source.json"}]'
  local more = all:sub(1, -2) .. ',{"name":"cosmic-plan9-mips","state":"uploaded"}]'
  for _, assets in ipairs({ three, more }) do
    local tag = "20261205-" .. newer_sha
    local client, _ = fake(list(release(1, tag, true, "2026-12-05T10:00:00Z", assets)), { latest = '{"tag_name":"' .. tag .. '"}' })
    local said = ReleasePromote.promote(context(client))
    assert(said == tag .. " is promoted: it is the latest release", said)
  end
end

--- Where the newest release is already no prerelease, nothing is edited.
local function test_an_already_promoted_release_is_left_alone()
  local tag = "20261205-" .. newer_sha
  local client, seen = fake(list(release(1, "20261204-" .. older_sha, true, "2026-12-04T10:00:00Z"),
    release(2, tag, false, "2026-12-05T10:00:00Z")))
  local said = ReleasePromote.promote(context(client))
  assert(said:find("no prerelease: nothing to do", 1, true), said)
  assert(#seen.calls == 5, table.concat(seen.calls, "|"))
end

--- With no candidate, nothing is edited: a draft, one with an asset not
--- uploaded or missing, a vendor-libs release and an old `next-` one are
--- none.
local function test_no_candidate_does_nothing()
  local partial = '[{"name":"cosmic","state":"uploaded"},{"name":"SHA256SUMS","state":"starter"},' ..
    '{"name":"source.json","state":"uploaded"}]'
  local client, seen = fake(list(release(1, "20261205-" .. newer_sha, true, "", nil, true),
    release(2, "20261204-" .. older_sha, true, "2026-12-04T10:00:00Z", partial),
    release(3, "20261203-" .. older_sha, true, "2026-12-03T10:00:00Z", '[{"name":"cosmic"}]'),
    release(4, "vendor-libs-" .. older_sha, true, "2026-12-05T10:00:00Z"),
    release(5, "next-" .. older_sha, true, "2026-12-05T10:00:00Z")))
  local said = ReleasePromote.promote(context(client))
  assert(said:find("nothing to do", 1, true), said)
  assert(#seen.calls == 1, table.concat(seen.calls, "|"))
end

--- A later day wins over a later publication; within a day, the later
--- publication wins.
local function test_the_newest_is_by_day_then_publication()
  local client, seen = fake(list(release(1, "20261204-" .. older_sha, true, "2026-12-06T10:00:00Z"),
    release(2, "20261205-" .. newer_sha, true, "2026-12-05T10:00:00Z"),
    release(3, "20261205-" .. older_sha, true, "2026-12-05T09:00:00Z")))
  local said = ReleasePromote.promote(context(client, true))
  assert(said:find("20261205-" .. newer_sha, 1, true), said)
  assert(said:find("would promote", 1, true), said)
  assert(#seen.calls == 5, "a dry run edited: " .. table.concat(seen.calls, "|"))
end

--- A refused edit, or a latest release that is not the one promoted,
--- fails the command.
local function test_a_refused_or_unseen_promotion_fails()
  local tag = "20261205-" .. newer_sha
  local listed = list(release(2, tag, true, "2026-12-05T10:00:00Z"))
  local refused = fake(listed, { status = 403 })
  local ok, why = pcall(ReleasePromote.promote, context(refused))
  assert(not ok, "a refused edit passed")
  assert(tostring(why):find("403", 1, true), tostring(why))
  assert(ReleasePromote.command({}, context(refused)) == 1)
  local other, other_seen = fake(listed, { latest = '{"tag_name":"20261204-' .. older_sha .. '"}' })
  ok, why = pcall(ReleasePromote.promote, context(other))
  assert(not ok, "an unseen promotion passed")
  assert(tostring(why):find("the latest release is 20261204-", 1, true), tostring(why))
  -- The list, main, the comparison, the commit, the tag and the edit, then three reads of the latest release.
  assert(#other_seen.calls == 9 and other_seen.calls[9] == "GET /releases/latest", table.concat(other_seen.calls, "|"))
  assert(ReleasePromote.command({ "extra" }, context(other)) == 1)
end

--- A newest release whose commit GitHub does not hold, or that main's
--- history does not, is refused and not edited, and the older release is
--- not promoted in its place: a dry run says so too, and so does a run
--- that finds it promoted already.
local function test_a_release_off_main_is_refused()
  local tag = "20261205-" .. newer_sha
  local older = release(1, "20261204-" .. older_sha, true, "2026-12-04T10:00:00Z")
  local cases: {string:string} = { [""] = "404", diverged = "not in main's history", behind = "not in main's history" }
  for history, said in pairs(cases) do
    for _, prerelease in ipairs({ true, false }) do
      local listed = list(release(2, tag, prerelease, "2026-12-05T10:00:00Z"), older)
      for _, dry in ipairs({ false, true }) do
        local client, seen = fake(listed, { history = history })
        local ok, why = pcall(ReleasePromote.promote, context(client, dry))
        assert(not ok, "took a release main is '" .. history .. "' of")
        assert(tostring(why):find(said, 1, true) ~= nil and tostring(why):find(tag, 1, true) ~= nil, tostring(why))
        assert(table.concat(seen.calls, "|") == "GET /releases?per_page=100|GET /branches/main|GET /compare/" ..
            newer_sha .. "..." .. tip_sha .. "?per_page=1", table.concat(seen.calls, "|"))
        assert(ReleasePromote.command({}, context(client, dry)) == 1)
      end
    end
  end
end

--- A tag of a commit of main, but of another day than the commit's, is
--- none `publish` gives, so an old commit named so is not promoted as the
--- newest.
local function test_a_tag_of_another_day_than_its_commit_is_refused()
  local client, seen = fake(list(release(2, "20991231-" .. older_sha, true, "2026-12-05T10:00:00Z")),
    { latest = '{"tag_name":"20991231-' .. older_sha .. '"}', date = "2026-12-04T23:59:59Z" })
  local ok, why = pcall(ReleasePromote.promote, context(client))
  assert(not ok and tostring(why):find("is named 20261204-" .. older_sha, 1, true) ~= nil, tostring(why))
  assert(not table.concat(seen.calls, "|"):find("PATCH", 1, true), table.concat(seen.calls, "|"))
end

--- A tag that points at another commit than its name gives is refused,
--- whatever that other one is.
local function test_a_tag_that_points_elsewhere_is_refused()
  local tag = "20261205-" .. newer_sha
  local client, seen = fake(list(release(2, tag, true, "2026-12-05T10:00:00Z")),
    { latest = '{"tag_name":"' .. tag .. '"}', tagged = older_sha })
  local ok, why = pcall(ReleasePromote.promote, context(client))
  assert(not ok and tostring(why):find("its tag points at " .. older_sha, 1, true) ~= nil, tostring(why))
  assert(not table.concat(seen.calls, "|"):find("PATCH", 1, true), table.concat(seen.calls, "|"))
end

--- The release of main's own tip is promoted, with no comparison.
local function test_the_release_of_mains_tip_is_promoted()
  local tag = "20261205-" .. tip_sha
  local client, seen = fake(list(release(1, tag, true, "2026-12-05T10:00:00Z")),
    { latest = '{"tag_name":"' .. tag .. '"}' })
  assert(ReleasePromote.promote(context(client)) == tag .. " is promoted: it is the latest release")
  assert(not table.concat(seen.calls, "|"):find("compare", 1, true), table.concat(seen.calls, "|"))
end

--- A tag names a day only in prerelease.yml's form.
local function test_a_tag_names_a_day_only_in_its_form()
  assert(ReleasePromote.tag_day("20261205-" .. newer_sha) == "20261205")
  assert(ReleasePromote.tag_day("20261205-" .. newer_sha:sub(2)) == nil)
  assert(ReleasePromote.tag_day("20261205-" .. string.rep("B", 40)) == nil)
  assert(ReleasePromote.tag_day("2026-09-09-ce5747f") == nil)
end

--- DRY_RUN is true, false or unset; anything else is refused.
local function test_dry_run_takes_true_or_false()
  local env = { REPOSITORY = "owner/repo", GH_TOKEN = "t", DRY_RUN = "true" }
  assert(ReleasePromote.context(env).dry_run == true)
  env.DRY_RUN = ""
  assert(ReleasePromote.context(env).dry_run == false)
  env.DRY_RUN = "yes"
  local ok, why = pcall(ReleasePromote.context, env)
  assert(not ok, "DRY_RUN=yes passed")
  assert(tostring(why):find("not true or false", 1, true), tostring(why))
end
