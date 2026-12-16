--- What ci-images-prune.yml's weekly `prune` job does (`driver.tl
--- image-prune`): it deletes old versions of the CI images
--- (ci/images/*) from GHCR, keeping each image's newest 20 builds.
---
--- A build is the tags one ci-images run on main pushed for one commit:
--- `<commit>` (the index ci-images-publish.yml joins), and `<commit>-<arch>`
--- (each architecture's image the index names), or the same under
--- `<commit>-fresh-<run id>` for a weekly fresh build (ci/images.tl's
--- `tag`). A build is as new as its newest version.
---
--- Kept, whatever its age:
--- - each build of the newest 20, by when GHCR says it was created;
--- - each build that holds a digest a file under .github/ names as
---   `ghcr.io/<repo>-ci-<image>@sha256:...` (ci.yml's and fuzz.yml's
---   pins), with every version of that build, so a pinned index keeps the
---   architectures' images it names;
--- - each version with no tag, since GHCR lists an index's children
---   and other manifests untagged and the job cannot tell which a kept
---   index needs.
--- Every other version is deleted. The job fails before it deletes
--- anything where a pinned digest is not in its image's listing (the
--- listing is then not the one the pins were made from), where a pinned
--- version has no tag (a rerun of ci-images-publish.yml moved its tag
--- to a new index, and the job cannot tell which architectures' images
--- the old one names), or where a pin names an image IMAGES leaves out.
---
--- Untagged versions are rare: ci-images builds with --provenance=false
--- (ci/images.tl), so an index names only the tagged architectures'
--- images, and only a rerun of ci-images.yml or ci-images-publish.yml
--- on one commit, which moves a tag to a new version, leaves one behind.
--- The 2026-12-15 run listed none in either package, so the job does not
--- read manifests to tell which a kept index names.
---
--- With DRY_RUN=true it says what it would delete and deletes nothing.
---
--- It reads REPOSITORY, IMAGES (blank-separated, as "ubuntu alpine"),
--- PINS (the directory to read pins from, required: cosmic-ci runs from a
--- staged copy of ci/, so no path relative to it names the checkout) and
--- DRY_RUN from its environment, with the client GH_TOKEN makes. A
--- request GitHub refuses fails the job; the deletes before it stay done.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Images = require("ci.images")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")
local String = require("cosmic.string")

local record ImagesPrune
  --- What `prune` needs to list and delete versions.
  record Context
    client: GithubApi.Client
    repository: string
    images: {string}
    --- Each pinned image reference: `ghcr.io/<name>@sha256:<hex>`.
    pins: {string}
    --- Whether to say what would be deleted and delete nothing.
    dry_run: boolean
  end
  --- How many builds of each image are kept besides the pinned ones.
  keep: integer
end
ImagesPrune.keep = 20

--- What `prune` reads of a version in a `.../versions` response.
local record ContainerItem
  tags: {string}
end
local record MetadataItem
  container?: ContainerItem
end
local record VersionItem
  id: integer
  --- The version's digest, `sha256:<hex>`.
  name: string
  created_at: string
  metadata?: MetadataItem
end
local VERSIONS <const> = Shape.list(Shape.record_of("VersionItem").spec)

--- The architectures ci-images.yml builds, whose names end an image's tag.
local arches <const>: {string:boolean} = { amd64 = true, arm64 = true }

--- The build a tag belongs to: the tag less a trailing `-<arch>`.
function ImagesPrune.build_of(tag: string): string
  local head, arch = tag:match("^(.+)%-([%w]+)$")
  if head ~= nil and arch ~= nil and arches[arch] == true then return head end
  return tag
end

local function tags_of(version: VersionItem): {string}
  local metadata = version.metadata
  if metadata == nil then return {} end
  local container = metadata.container
  if container == nil then return {} end
  return container.tags
end

--- Every `ghcr.io/...@sha256:<hex>` reference in the files under `root`, sorted, once each.
function ImagesPrune.pins_in(root: string): {string}
  local files = assert(Fs.walk(root))
  local seen: mut {string:boolean} = {}
  local pins: mut {string} = {}
  for _, path in ipairs(files) do
    local text = assert(Fs.read(root .. "/" .. path))
    for name, digest in text:gmatch("(ghcr%.io/[%w%._/%-]+)[:%w%._%-]*@(sha256:%x+)") do
      local lowered = (name .. "@" .. digest):lower()
      if seen[lowered] ~= true then
        seen[lowered] = true
        pins[#pins + 1] = lowered
      end
    end
  end
  table.sort(pins)
  return pins
end

--- The digests of `name` (`ghcr.io/<repo>-ci-<image>`) that `pins` names.
local function pinned_of(name: string, pins: {string}): {string:boolean}
  local digests: mut {string:boolean} = {}
  local prefix = name .. "@"
  for _, pin in ipairs(pins) do
    if pin:sub(1, #prefix) == prefix then digests[pin:sub(#prefix + 1)] = true end
  end
  return digests
end

--- One image's plan: the versions to delete, and lines for the log.
local record Plan
  mut package: string
  doomed: {VersionItem}
  lines: {string}
end

--- What to delete of one image's `versions`, keeping what the module's comment says.
function ImagesPrune.plan(image: string, versions: {VersionItem}, pinned: {string:boolean}): Plan
  local newest: mut {string:string} = {}
  local held: mut {string:boolean} = {}
  local found: mut {string:boolean} = {}
  for _, version in ipairs(versions) do
    found[version.name] = true
    for _, tag in ipairs(tags_of(version)) do
      local build = ImagesPrune.build_of(tag)
      if version.created_at > (newest[build] or "") then newest[build] = version.created_at end
      if pinned[version.name] == true then held[build] = true end
    end
    if pinned[version.name] == true and #tags_of(version) == 0 then
      error(image .. ": the pinned " .. version.name .. " has no tag, so its build is not known; deleting nothing", 0)
    end
  end
  local missing: mut {string} = {}
  for digest in pairs(pinned) do
    if found[digest] ~= true then missing[#missing + 1] = digest end
  end
  table.sort(missing)
  if #missing > 0 then
    error(image .. ": the listing holds no version of the pinned " .. table.concat(missing, ", ") ..
        "; deleting nothing", 0)
  end
  local builds: mut {string} = {}
  for build in pairs(newest) do
    builds[#builds + 1] = build
  end
  table.sort(builds, function(a: string, b: string): boolean
    local at, bt = newest[a] or "", newest[b] or ""
    if at ~= bt then return at > bt end
    return a > b
  end)
  local kept: mut {string:boolean} = {}
  for i, build in ipairs(builds) do
    if i <= ImagesPrune.keep or held[build] == true then kept[build] = true end
  end
  local doomed: mut {VersionItem} = {}
  local untagged = 0
  for _, version in ipairs(versions) do
    local tags = tags_of(version)
    if #tags == 0 then
      untagged = untagged + 1
    elseif pinned[version.name] ~= true then
      local keep = false
      for _, tag in ipairs(tags) do
        if kept[ImagesPrune.build_of(tag)] == true then keep = true end
      end
      if not keep then doomed[#doomed + 1] = version end
    end
  end
  local held_count = 0
  for i, build in ipairs(builds) do
    if i > ImagesPrune.keep and held[build] == true then held_count = held_count + 1 end
  end
  local lines: {string} = {
    image .. ": " .. String.counted(#versions, "version") .. " in " .. String.counted(#builds, "build") ..
      "; keeping the newest " .. tostring(math.min(#builds, ImagesPrune.keep)) .. ", " .. tostring(held_count) ..
      " older pinned, and " .. String.counted(untagged, "untagged version") .. "; " .. tostring(#doomed) .. " to delete",
  }
  return { package = "", doomed = doomed, lines = lines }
end

--- Prunes each image, and says what it did, for the log.
function ImagesPrune.prune(c: ImagesPrune.Context): string
  local owner, repo = c.repository:match("^([^/]+)/([^/]+)$")
  assert(owner ~= nil and repo ~= nil, "REPOSITORY is " .. c.repository .. ", not owner/name")
  local listed: mut {string:boolean} = {}
  for _, image in ipairs(c.images) do
    listed[Images.name(c.repository, image)] = true
  end
  local prefix = Images.name(c.repository, "")
  for _, pin in ipairs(c.pins) do
    local name = pin:match("^([^@]+)@")
    if name ~= nil and name:sub(1, #prefix) == prefix and listed[name] ~= true then
      error(pin .. " names an image IMAGES leaves out; deleting nothing", 0)
    end
  end
  local plans: mut {Plan} = {}
  for _, image in ipairs(c.images) do
    local name = Images.name(c.repository, image)
    local package_name = (repo .. "-ci-" .. image):lower()
    local path = "orgs/" .. owner .. "/packages/container/" .. package_name .. "/versions?per_page=100"
    local pages = assert(GithubApi.pages(c.client, path, 300))
    local versions: mut {VersionItem} = {}
    for _, page in ipairs(pages) do
      for _, version in ipairs((assert(Shape.decode_into(page, VERSIONS)))) do
        versions[#versions + 1] = version
      end
    end
    local plan = ImagesPrune.plan(image, versions, pinned_of(name, c.pins))
    plan.package = package_name
    plans[#plans + 1] = plan
  end
  local said: mut {string} = {}
  for _, plan in ipairs(plans) do
    for _, line in ipairs(plan.lines) do
      said[#said + 1] = line
    end
    for _, version in ipairs(plan.doomed) do
      local what = plan.package .. " " .. version.name .. " (" .. table.concat(tags_of(version), ", ") .. ")"
      if c.dry_run then
        said[#said + 1] = "would delete " .. what
      else
        local path = "orgs/" .. owner .. "/packages/container/" .. plan.package .. "/versions/" .. tostring(version.id)
        assert(GithubApi.delete(c.client, path))
        said[#said + 1] = "deleted " .. what
      end
    end
  end
  return table.concat(said, "\n")
end

--- The context the job's environment `env` gives.
function ImagesPrune.context(env: {string:string}): ImagesPrune.Context
  local repository = env["REPOSITORY"] or ""
  assert(repository ~= "", "REPOSITORY is not set")
  local images: mut {string} = {}
  for image in (env["IMAGES"] or ""):gmatch("[^ \t\n]+") do
    images[#images + 1] = image
  end
  assert(#images > 0, "IMAGES is not set")
  local dry = env["DRY_RUN"] or ""
  assert(dry == "" or dry == "true" or dry == "false", "DRY_RUN is " .. dry .. ", not true or false")
  local root = env["PINS"] or ""
  assert(root ~= "", "PINS is not set")
  return { client = assert(GithubApi.live(env)), repository = repository, images = images,
    pins = ImagesPrune.pins_in(root), dry_run = dry == "true" }
end

--- `driver.tl image-prune`.
function ImagesPrune.command(argv: {string}, context?: ImagesPrune.Context): integer
  return StepEnv.run_command("image-prune", argv, function(): string
    return ImagesPrune.prune(context or ImagesPrune.context(Env.all()))
  end)
end

return ImagesPrune
