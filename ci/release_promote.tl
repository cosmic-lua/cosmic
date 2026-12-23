--- What promote.yml's `promote` job does each Monday (`driver.tl
--- release-promote`): it makes the newest `<YYYYMMDD>-<commit>`
--- prerelease the repository's latest release, so a reader of
--- `releases/latest` (and the releases page's "Latest" badge) gets the
--- newest prerelease of that day.
---
--- The candidates are the releases on the first page of 100 that
--- prerelease.yml's `publish` makes: a tag of the UTC day of its commit
--- and the commit's 40 hex digits, published (a draft is a prerelease
--- still being uploaded, or one a run gave up on), holding `cosmic`,
--- `SHA256SUMS` and `source.json` once each, and every asset uploaded.
--- Other assets (the host programs `cosmic-<system>`, or what a later
--- publish adds) need not be there, so a release from before them counts.
--- `publish` makes a release only from a ci run on main that tested all
--- four legs and passed, so one it made is a green one; a run still going
--- has no release yet, and the newest published one is taken. The newest
--- candidate is the one of the latest day, and of a day's the one
--- published last. Where it is a prerelease, it is edited to no longer be
--- one and to be the latest release, and `releases/latest` is read back to
--- check it is. Where it is no prerelease, it was promoted before, and
--- nothing is done. Where there is no candidate, nothing is done.
---
--- Whoever may write a release can give it such a tag, so before all
--- that the newest candidate is held to the commit in its tag's name:
--- main's history must hold it ([`MainBranch.holding`]), the tag must be
--- the name `publish` gives it, its own day included, and the tag's ref
--- must point at it. A candidate that fails one of these, or whose commit
--- GitHub no longer holds, fails the job, promoted already or not and in
--- a dry run too, and no older release is promoted in its place.
---
--- With DRY_RUN=true it says what it would promote and edits nothing.
---
--- It reads REPOSITORY and DRY_RUN from its environment, with the client
--- GH_TOKEN makes. A missing input, a request GitHub refuses or one that
--- gets no response fails the job.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local GithubApi = require("ci.github_api")
local MainBranch = require("ci.main_branch")
local Prerelease = require("ci.prerelease")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")

local record ReleasePromote
  --- What `promote` needs to find the release and edit it.
  record Context
    client: GithubApi.Client
    repository: string
    --- Whether to say what would be promoted and edit nothing.
    dry_run: boolean
    --- Waits between reads of `releases/latest`, or of a tag not found,
    --- in nanoseconds; [`Clock.sleep`] where nil. A test passes one that
    --- returns at once.
    sleep?: function(ns: integer)
  end
end

--- What `promote` reads of an asset and a release in a `.../releases` response.
local record AssetItem
  name: string
  state?: string
end
local record ReleaseItem
  id: integer
  tag_name: string
  draft: boolean
  prerelease: boolean
  published_at?: string
  assets: {AssetItem}
end
local RELEASE <const> = Shape.record_of("ReleaseItem")

--- The assets every published prerelease holds; it may hold others.
local required_assets <const>: {string} = { "cosmic", "SHA256SUMS", "source.json" }

--- The UTC day `tag` names, where it is `<YYYYMMDD>-<40 lowercase hex>`; nil otherwise.
function ReleasePromote.tag_day(tag: string): string?
  local day, commit = tag:match("^(%d%d%d%d%d%d%d%d)%-(%x+)$")
  if day == nil or commit == nil or #commit ~= 40 or commit:find("[A-F]") ~= nil then return nil end
  return day
end

--- Whether `release` is one `publish` made and finished: a tag of its
--- form, published, holding each required asset once, every asset uploaded.
local function finished(release: ReleaseItem): boolean
  if release.draft or release.published_at == nil or ReleasePromote.tag_day(release.tag_name) == nil then
    return false
  end
  local counts: mut {string:integer} = {}
  for _, asset in ipairs(release.assets) do
    if asset.state ~= nil and asset.state ~= "uploaded" then return false end
    counts[asset.name] = (counts[asset.name] or 0) + 1
  end
  for _, name in ipairs(required_assets) do
    if counts[name] ~= 1 then return false end
  end
  return true
end

--- Whether `a` is newer than `b`: of a later day, or of the same day and
--- published later (RFC 3339 UTC times compare as strings).
local function newer(a: ReleaseItem, b: ReleaseItem): boolean
  local a_day, b_day = ReleasePromote.tag_day(a.tag_name) or "", ReleasePromote.tag_day(b.tag_name) or ""
  if a_day ~= b_day then return a_day > b_day end
  return (a.published_at or "") > (b.published_at or "")
end

--- The newest finished release on the first page of the releases list,
--- prerelease or not; nil where there is none.
local function newest(c: ReleasePromote.Context): ReleaseItem?
  local text = assert(GithubApi.get(c.client, "repos/" .. c.repository .. "/releases?per_page=100"))
  local releases = assert(Shape.decode_into(text, Shape.list(RELEASE.spec)))
  local best: ReleaseItem? = nil
  for _, release in ipairs(releases) do
    if finished(release) and (best == nil or newer(release, best)) then best = release end
  end
  return best
end

--- What `releases/latest` is read for: its tag.
local record LatestItem
  tag_name: string
end
local LATEST <const> = Shape.record_of("LatestItem")

--- Promotes the newest prerelease, and says what it did, for the log.
function ReleasePromote.promote(c: ReleasePromote.Context): string
  local release = newest(c)
  if release == nil then
    return "no published prerelease on the first page of releases: nothing to do"
  end
  local tag = release.tag_name
  -- `newest` took only a tag of the form `<YYYYMMDD>-<commit>`.
  local commit = tag:sub(-40)
  MainBranch.holding(c.client, c.repository, commit, "release " .. tag)
  local named = Prerelease.release_name(c.client, c.repository, commit)
  assert(named == tag, "release " .. tag .. ": the release of its commit is named " .. named)
  local tagged = Prerelease.tagged(c.client, c.repository, tag, c.sleep)
  assert(tagged == commit, "release " .. tag .. ": its tag points at " .. tagged .. ", another commit")
  if not release.prerelease then
    return tag .. " is the newest release and no prerelease: nothing to do"
  end
  if c.dry_run then
    return tag .. " is the newest prerelease: a run without DRY_RUN would promote it"
  end
  local path = "repos/" .. c.repository .. "/releases/" .. tostring(release.id)
  assert(GithubApi.object(c.client, "PATCH", path, { prerelease = false, make_latest = "true" }))
  -- GitHub may serve the earlier latest release for a moment after the
  -- edit, so it is read up to three times, five seconds apart.
  local seen = ""
  for attempt = 1, 3 do
    if attempt > 1 then
      local wait = c.sleep
      if wait ~= nil then wait(Clock.seconds(5)) else assert(Clock.sleep(Clock.seconds(5))) end
    end
    local latest_text = assert(GithubApi.get(c.client, "repos/" .. c.repository .. "/releases/latest"))
    seen = assert(LATEST:decode_into(latest_text)).tag_name
    if seen == tag then return tag .. " is promoted: it is the latest release" end
  end
  error("promoted " .. tag .. ", but the latest release is " .. seen, 0)
end

--- The context the job's environment `env` gives.
function ReleasePromote.context(env: {string:string}): ReleasePromote.Context
  local repository = env["REPOSITORY"] or ""
  assert(repository ~= "", "REPOSITORY is not set")
  local dry = env["DRY_RUN"] or ""
  assert(dry == "" or dry == "true" or dry == "false", "DRY_RUN is " .. dry .. ", not true or false")
  return { client = assert(GithubApi.live(env)), repository = repository, dry_run = dry == "true" }
end

--- `driver.tl release-promote`.
function ReleasePromote.command(argv: {string}, context?: ReleasePromote.Context): integer
  return StepEnv.run_command("release-promote", argv, function(): string
    return ReleasePromote.promote(context or ReleasePromote.context(Env.all()))
  end)
end

return ReleasePromote
