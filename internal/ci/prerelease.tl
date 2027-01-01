-- The prerelease gate, for prerelease.yml's publish job: `stage` checks
-- the products every platform leg uploaded name the same bytes, which
-- each leg executed, and stages the release from them; `publish` makes
-- that release the immutable <YYYYMMDD>-<commit> prerelease, or verifies the
-- one already there. The candidate product is data here, but for one
-- sandboxed run of the staged tool ([`Prerelease.smoke`]). `publish` drives the GitHub API through
-- [`GithubApi`], whose token comes from GH_TOKEN or GITHUB_TOKEN, and which
-- sends it to the API and to the origin that takes release uploads alone.
--
-- A release holds `cosmic`, the host programs `cosmic-<system>`, the library
-- `native-host.tar.gz`, SHA256SUMS, source.json and notes.md. A host program is the attested tool with its
-- launcher taken out (`cosmic pack --without launcher --arch <system>`): each
-- lane writes and runs its own system's, and names it in
-- `executed-host.sha256`; `stage` holds each to its lane's digest, and the two
-- x86_64 Linux lanes to the same bytes. `stage` then writes the release's name
-- into the database of each (the `released_as` row of `meta`), and `publish`
-- refuses an executable that carries another name than the tag.
--
-- The tag's day is the UTC day of the commit's committer date, so a rerun of
-- one commit gives the same tag. `publish` resumes an interrupted draft only
-- by accepting assets identical to the staged ones. Nothing here marks a
-- release as the latest (internal/ci/release_promote.tl does), and nothing prunes old
-- ones.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local ArtifactRow = require("internal.ci.artifact_row")
local GithubApi = require("internal.ci.github_api")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sandbox = require("cosmic.sandbox")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")
local StepEnv = require("internal.ci.step_env")

local record Prerelease
  --- The platform legs, in the byte order of their products'
  --- directories' names, the order `stage` expects them in.
  lanes: function(): {string}
  --- The assets a published prerelease holds, and the order a resumed
  --- draft uploads the missing ones in.
  assets: function(): {string}
  --- The host programs a published prerelease holds, `cosmic-<system>`,
  --- in the order SHA256SUMS names them after `cosmic`.
  hosts: function(): {string}
  --- The `YYYYMMDD` of a committer date as the API writes it
  --- (`YYYY-MM-DDTHH:MM:SSZ`, UTC); raises on any other form.
  commit_day: function(date: string): string
  --- The name `commit` is released under, `<YYYYMMDD>-<commit>`: the UTC
  --- day of its committer date, which the API answers, then the commit.
  release_name: function(client: GithubApi.Client, repository: string, commit: string): string
  --- The commit the tag `tag` of `repository` names; raises where there is
  --- no such tag, or it names no commit. `wait` is [`Publish`]'s.
  tagged: function(client: GithubApi.Client, repository: string, tag: string, wait?: function(ns: integer)): string
  --- What `stage` reads from its environment: PRODUCTS, RELEASE,
  --- RELEASE_NAME, SOURCE_COMMIT and SOURCE_RUN_URL.
  record Stage
    mut products: string
    release: string
    --- The name the release is published under, which `next` read
    --- ([`Prerelease.release_name`]); the released tool carries it as its
    --- `released_as` row, for `cosmic --version` to print.
    name: string
    commit: string
    run_url: string
    --- Runs the released tool once, as the host that stages it can, and raises where it does not: the release is
    --- not the bytes any lane ran, so this is the first time they run.
    mut smoke: function(path: string)
  end
  --- What `publish` reads from its environment: REPOSITORY, RELEASE,
  --- SOURCE_COMMIT, SOURCE_RUN_PREFIX and RUNNER_TEMP, with the client
  --- its GH_TOKEN (else GITHUB_TOKEN) and GITHUB_API_URL make.
  record Publish
    client: GithubApi.Client
    repository: string
    release: string
    commit: string
    run_prefix: string
    mut temp: string
    --- The UTC day of the commit's committer date, `YYYYMMDD`, which
    --- names the tag; `publish` reads it from the API when nil.
    mut date?: string
    --- Waits `ns` between reads of a tag just made ([`Clock.sleep`]
    --- where nil): a test passes one that returns at once.
    mut wait?: function(ns: integer)
  end
  --- The release `publish` makes: a draft prerelease.
  record NewRelease
    tag_name: string
    name: string
    body: string
    draft: boolean
    prerelease: boolean
  end
  --- A host program a lane's executed-host.sha256 names: its asset name
  --- `cosmic-<system>` and the digest of the bytes the lane ran.
  record HostLine
    name: string
    digest: string
  end
  --- The ids of the drafts a page of the releases list holds, and
  --- whether the list's drafts end there.
  record Drafts
    ids: {integer}
    ends: boolean
  end
  --- A published release a commit is not ahead of: its commit, and how
  --- the commit compares with it (`behind`, `diverged`).
  record Behind
    commit: string
    status: string
  end
  --- What a commit is held against ([`Prerelease.behind`]): the newest
  --- release it is behind, nil where none, and the commits of the
  --- releases passed over, since the repository holds them no more.
  record Newest
    behind?: Prerelease.Behind
    gone: {string}
  end
end

--- The source.json a release holds: the commit and bytes it was made
--- from, and the run that made it.
local record Source
  commit: string
  digest: string
  run_url: string
end
local SOURCE <const> = Shape.record_of("Source")

local LANES <const>: {string} = { "alpine-x86_64", "linux-aarch64", "linux-x86_64", "macos-aarch64" }

function Prerelease.lanes(): {string}
  return LANES
end

--- The lane whose bytes every other lane's must equal.
local baseline_lane <const> = "linux-x86_64"

--- The system of the host program each lane writes and runs (internal/ci/orchestration.tl's phase_host), as
--- `cosmic pack --arch` names it: the release asset `cosmic-<system>`. Two lanes of one system write the same bytes.
local LANE_SYSTEMS <const>: {string:string} = { ["alpine-x86_64"] = "linux-x86_64",
  ["linux-aarch64"] = "linux-aarch64", ["linux-x86_64"] = "linux-x86_64", ["macos-aarch64"] = "macos-arm64" }

--- The host programs a release holds, in the order SHA256SUMS names them: the portable tool with its launcher taken
--- out (`cosmic pack --without launcher --arch <system>`), so that the kernel runs that system's core with no shell
--- or cache, keeping the other cores.
local HOSTS <const>: {string} = { "cosmic-linux-aarch64", "cosmic-linux-x86_64", "cosmic-macos-arm64" }

--- The library that runs the wasm core in the process of an app (core/native), for macOS and iOS: a job of its own in
--- ci.yml builds it, and uploads it as the artifact `native-library`. No lane runs it.
local LIBRARY <const> = "native-host.tar.gz"

local ASSETS <const>: {string} = { "cosmic", "cosmic-linux-aarch64", "cosmic-linux-x86_64", "cosmic-macos-arm64",
  LIBRARY, "SHA256SUMS", "source.json" }

--- The assets that are executables: the portable tool and the host programs.
local BINARIES <const>: {string} = { "cosmic", "cosmic-linux-aarch64", "cosmic-linux-x86_64", "cosmic-macos-arm64" }

function Prerelease.assets(): {string}
  return ASSETS
end

function Prerelease.hosts(): {string}
  return HOSTS
end

--- The type each asset is uploaded as, as gh guessed it from the name.
local asset_types: {string:string} = { ["source.json"] = "application/json",
  SHA256SUMS = "text/plain" }

local function read(path: string): string return (assert(Fs.read(path))) end

local function is_file(path: string): boolean
  local st, _ = Fs.stat(path)
  return st ~= nil and st.kind == "file"
end

--- `text` as a shell's `$(cat file)` gives it: without its trailing
--- newlines.
local function substituted(text: string): string
  return (text:gsub("\n+$", ""))
end

--- The digest an executed-cosmic.sha256 manifest names: its text,
--- trailing newlines aside, is exactly `<64 lowercase hex>  cosmic`.
--- nil and why otherwise.
function Prerelease.manifest_digest(text: string): string?, string
  local line = substituted(text)
  local digest = line:match("^([0-9a-f]+)  cosmic$")
  if digest == nil or #digest ~= 64 then
    return nil, "not `<sha256>  cosmic`"
  end
  return digest, ""
end

--- The host program an executed-host.sha256 manifest names: its text, trailing newlines aside, is exactly
--- `<64 lowercase hex>  cosmic-<system>`, a system of [`Prerelease.hosts`]. nil and why otherwise.
function Prerelease.host_line(text: string): Prerelease.HostLine?, string
  local digest, name = substituted(text):match("^([0-9a-f]+)  (cosmic%-[%w%-_]+)$")
  if digest == nil or name == nil or #digest ~= 64 then
    return nil, "not `<sha256>  cosmic-<system>`"
  end
  for _, host in ipairs(HOSTS) do
    if host == name then return { name = name, digest = digest }, "" end
  end
  return nil, name .. " is not a release host program"
end

--- SHA256SUMS for the staged release: the portable tool first, for a reader of its first
--- line alone, then each host program and the library, with its digest in `others` by name.
function Prerelease.sums(digest: string, others: {string:string}): string
  local lines: mut {string} = { digest .. "  cosmic\n" }
  for _, name in ipairs(HOSTS) do
    lines[#lines + 1] = assert(others[name], "no digest for " .. name) .. "  " .. name .. "\n"
  end
  lines[#lines + 1] = assert(others[LIBRARY], "no digest for " .. LIBRARY) .. "  " .. LIBRARY .. "\n"
  return table.concat(lines)
end

--- source.json for the staged release: the object laid out as `jq -n`
--- lays it out, keys in byte order. The layout is written here, each value
--- encoded alone: this file runs on the pinned release and on the tree,
--- whose [`Json.EncodeOptions`] name the layout differently (`pretty`,
--- `layout`).
function Prerelease.source_json(commit: string, digest: string, run_url: string): string
  local function member(key: string, value: string): string
    return "  " .. assert(Json.encode(key)) .. ": " .. assert(Json.encode(value))
  end
  return "{\n" .. member("commit", commit) .. ",\n" .. member("digest", digest) .. ",\n" ..
    member("run_url", run_url) .. "\n}\n"
end

function Prerelease.notes(commit: string, digest: string, run_url: string): string
  return "Prerelease of commit `" .. commit .. "` from [CI run](" .. run_url .. ").\n" ..
    "\n" ..
    "All four native workers tested the same Cosmic bytes: Linux x86_64, " ..
    "Linux aarch64, macOS aarch64, and Alpine x86_64, except for the row that names each " ..
    "checkout. The release (SHA-256 `" .. digest .. "`) is those bytes minus that row and plus one that names the " ..
    "release, normalized by a vacuum and three database header counters. " ..
    "Each worker uploaded its executed-byte attestation of them, and the provenance join " ..
    "verified all four hashes before publication.\n" ..
    "\n" ..
    "`cosmic` starts on every system through its shell launcher. Each `cosmic-<system>` is the same tool with " ..
    "the launcher taken out (`cosmic pack --without launcher --arch <system>`): the kernel runs that system's core " ..
    "directly, and the other cores stay inside. The worker of that system wrote and ran it, without the row " ..
    "that names the release, and SHA256SUMS lists each.\n" ..
    "\n" ..
    "`" .. LIBRARY .. "` has the library that runs this tool in the process of an app for macOS or iOS. " ..
    "The same run built it, and ran none of it.\n"
end

--- Whether a release's source.json names `commit` and `digest`, and a
--- run_url that is `run_prefix` and a run's numeric id. The run may be
--- an earlier one than this: a resumed draft keeps the source.json the
--- first attempt uploaded.
function Prerelease.source_valid(text: string, commit: string, digest: string,
                                 run_prefix: string): boolean, string
  local source, why = SOURCE:decode_into(text)
  if source == nil then return false, "source.json is not a source record: " .. tostring(why) end
  if source.commit ~= commit then return false, "source.json names another commit" end
  if source.digest ~= digest then return false, "source.json names another digest" end
  local run_url = source.run_url
  if not String.starts_with(run_url, run_prefix) or
      not run_url:sub(#run_prefix + 1):match("^[0-9]+$") then
    return false, "source.json's run_url is not " .. run_prefix .. "<run id>"
  end
  return true, ""
end

--- Whether `names`, a release's asset names, are exactly those a
--- published prerelease holds.
function Prerelease.complete_assets(names: {string}): boolean, string
  if #names ~= #ASSETS then
    return false, "the release holds " .. String.counted(#names, "asset") .. ", not " .. tostring(#ASSETS)
  end
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    seen[name] = true
  end
  for _, name in ipairs(ASSETS) do
    if seen[name] ~= true then return false, "the release holds no " .. name end
  end
  return true, ""
end

--- Whether a draft may hold an asset of this name when it is resumed.
function Prerelease.known_asset(name: string): boolean
  for _, known in ipairs(ASSETS) do
    if name == known then return true end
  end
  return false
end

--- One release of the releases list. The flags and ids are `any` so that a
--- release without them is refused by name ([`Prerelease.draft_ids`]).
local record ReleaseRow
  id?: any
  draft?: any
  tag_name?: any
end
local RELEASE_ROW <const> = Shape.record_of("ReleaseRow")

--- The ids of the drafts tagged `tag` on `page`, one page of 100 of the
--- releases list as the API's JSON, and whether the list's drafts end
--- there: the page holds a release that is no draft, or fewer than 100.
--- GitHub lists drafts before every other release, which nothing
--- documents; a draft after one that is no draft raises, since a draft
--- the scan would pass over unseen is one the publish would make again
--- beside it.
function Prerelease.draft_ids(page: string, tag: string): Prerelease.Drafts
  local items, why = Shape.decode_into(page, Shape.list(Shape.any))
  assert(items ~= nil, "a page of the releases list is not an array: " .. tostring(why))
  local ids: mut {integer} = {}
  local published = false
  for _, item in ipairs(items) do
    local release, trouble = RELEASE_ROW:into(item)
    assert(release ~= nil, "a release is not an object: " .. tostring(trouble))
    local draft = release.draft
    assert(draft is boolean, "release " .. tostring(release.tag_name) .. " has no draft flag")
    if not draft then
      published = true
    elseif published then
      error("the releases list holds draft " .. tostring(release.tag_name) ..
          " after a published release; draft search assumes drafts come first")
    elseif release.tag_name == tag then
      local id = release.id
      assert(id is integer, "release " .. tag .. " has no id")
      ids[#ids + 1] = id
    end
  end
  return { ids = ids, ends = published or #items < 100 }
end

local required <const> = StepEnv.required

--- The programs the tool's launcher (internal/build/launcher.tl, whose internal/build/launcher_test.tl lists them) runs on its first
--- start, which unpacks its core: the "system" profile lets them be read, and a grant of `x` alone lets them run.
--- Its shell, the script's interpreter, comes with the start.
local launcher_programs <const> = { "uname", "id", "mkdir", "stat", "mktemp", "dd", "head", "sha256sum", "chmod",
  "ln", "rm", "rmdir" }

--- The policy [`Prerelease.smoke`] runs the tool at `path` under, its cores unpacked in `cache`: it reads and runs
--- `path` and the programs its launcher runs, of those under /bin, /usr/bin and /sbin (where macOS keeps sha256sum),
--- writes `cache`, and nothing else, so it cannot touch the files whose lines set the environment of the job's later
--- steps (`GITHUB_ENV`, `GITHUB_PATH`), the publishing one among them, nor the driver that step runs; of the job's
--- variables it gets `PATH` and `HOME` alone, and the "system" profile. The launcher is a shell script that unpacks
--- its core and marks it executable: `fork` lets it run its programs, and `fattr` lets the tool change the mode of
--- any file its user owns, but not write one outside the cache. The cache's variable is set under `setup`.
function Prerelease.smoke_policy(path: string, cache: string): Sandbox.Policy
  local grants: mut {Sandbox.Grant} = { { profile = "system" }, { path = path, letters = "rx" },
    { path = cache, letters = "rwxc" } }
  for _, name in ipairs(launcher_programs) do
    for _, dir in ipairs({ "/bin/", "/usr/bin/", "/sbin/" }) do
      local program = dir .. name
      local found, _ = Fs.status(program)
      if found ~= nil and found.exists then
        table.insert(grants, { path = program, letters = "rx" })
      end
    end
  end
  -- The kernel's names of the OS and machine, which the launcher reads in uname's place.
  for _, name in ipairs({ "ostype", "arch" }) do
    local file = "/proc/sys/kernel/" .. name
    local found, _ = Fs.status(file)
    if found ~= nil and found.exists then
      table.insert(grants, { path = file, letters = "r" })
    end
  end
  table.insert(grants, { calls = "fork" })
  table.insert(grants, { calls = "fattr" })
  table.insert(grants, { env = "PATH" })
  table.insert(grants, { env = "HOME" })
  return { grants = grants, setup = { set_env = { COSMIC_PORTABLE_CACHE = cache } } }
end

--- Runs the tool at `path` with `help`, under [`Prerelease.smoke_policy`], and raises unless it succeeds. It fails
--- for root: the sandbox runs root's child as another user, who cannot open the 0700 cache. CI's runner is not root.
function Prerelease.smoke(path: string)
  local cache = assert(Fs.mkdtemp("cosmic-release-smoke-"))
  -- Seatbelt refuses a read of an ungranted start directory; the cache is granted.
  local result, trouble = Child.run({ path, "help" },
    { timeout_ns = Child.FOREVER, cwd = cache, policy = Prerelease.smoke_policy(path, cache) })
  local _, _ = Fs.remove_tree(cache)
  assert(result ~= nil, path .. ": " .. tostring(trouble))
  assert(result.ok, path .. ": help failed")
end

function Prerelease.stage_context(env: {string:string}): Prerelease.Stage
  return { products = required(env, "PRODUCTS"), release = required(env, "RELEASE"),
    name = required(env, "RELEASE_NAME"), commit = required(env, "SOURCE_COMMIT"),
    run_url = required(env, "SOURCE_RUN_URL"), smoke = Prerelease.smoke }
end

--- The product directories under `products`: each entry named
--- `portable-product-*` that is itself a directory, not a link to one,
--- as `find -mindepth 1 -maxdepth 1 -type d` finds them, sorted.
local function product_directories(products: string): {string}
  local found: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(products)))) do
    if name:match("^portable%-product%-") then
      local path = products .. "/" .. name
      local st, _ = Fs.stat(path)
      local link, _ = Fs.readlink(path)
      if st ~= nil and st.kind == "dir" and link == nil then
        found[#found + 1] = name
      end
    end
  end
  table.sort(found)
  return found
end

--- Checks every lane's product, then writes the release under
--- `s.release`: the cosmic executable, the host programs, the library,
--- SHA256SUMS, source.json and the notes. The lanes agree on their tool minus the
--- `built_from` row, normalised by a vacuum and three header counters
--- ([`ArtifactRow.with`]), which `executed-cosmic.sha256` names; each host
--- program is over that tool's database. What is released is each of them
--- with the `released_as` row that names it, and SHA256SUMS names those
--- bytes. The executable is run once (`s.smoke`) before anything is
--- published. Raises on the first product that fails a check.
function Prerelease.stage(s: Prerelease.Stage)
  assert(s.name:match("^%d%d%d%d%d%d%d%d%-(%x+)$") == s.commit,
    "RELEASE_NAME is not <YYYYMMDD>-" .. s.commit .. ": " .. s.name)
  local found = product_directories(s.products)
  assert(#found == #LANES, "expected " .. String.counted(#LANES, "product directory", "product directories") ..
      ", found " .. tostring(#found))
  for i, lane in ipairs(LANES) do
    assert(found[i] == "portable-product-" .. lane,
      "expected portable-product-" .. lane .. ", found " .. assert(found[i]))
  end
  -- Each lane ran the tool CI built in the checkout of its own runner, and the tool records that checkout
  -- (`built_from`), which differs from a lane to a lane. What the lanes agree on, and what is released with its name
  -- added, is that tool without the row: a release is built from no checkout, and a project in a checkout of the path
  -- CI built in would otherwise be taken for cosmic's own tree.
  local scratch = s.products .. "/stripping.db"
  local baseline = ArtifactRow.with(read(s.products .. "/portable-product-" .. baseline_lane .. "/cosmic"), scratch, nil)
  local digest: string? = nil
  for _, lane in ipairs(LANES) do
    local product = s.products .. "/portable-product-" .. lane
    for _, name in ipairs({ "cosmic", "executed-cosmic.sha256" }) do
      assert(is_file(product .. "/" .. name), product .. ": no file " .. name)
    end
    local lane_digest, why = Prerelease.manifest_digest(read(product .. "/executed-cosmic.sha256"))
    assert(lane_digest ~= nil, product .. "/executed-cosmic.sha256: " .. why)
    local bytes = if lane == baseline_lane then baseline else ArtifactRow.with(read(product .. "/cosmic"), scratch, nil) end
    assert(Hash.hex_sha256(bytes) == lane_digest, product .. ": cosmic is not the bytes it executed")
    assert(bytes == baseline, product .. ": cosmic differs from " .. baseline_lane .. "'s")
    if digest == nil then
      digest = lane_digest
    else
      assert(lane_digest == digest, product .. ": executed another digest")
    end
  end
  -- Each lane's host program: the bytes it ran, and the same bytes as every other lane of its system wrote.
  local agreed_database = ArtifactRow.apart(baseline).database
  local executed: mut {string:string} = {}
  local host_bytes: mut {string:string} = {}
  for _, lane in ipairs(LANES) do
    local product = s.products .. "/portable-product-" .. lane
    assert(is_file(product .. "/executed-host.sha256"), product .. ": no file executed-host.sha256")
    local line, why = Prerelease.host_line(read(product .. "/executed-host.sha256"))
    assert(line ~= nil, product .. "/executed-host.sha256: " .. why)
    local name, host_sha = line.name, line.digest
    assert(name == "cosmic-" .. assert(LANE_SYSTEMS[lane]), product .. ": wrote " .. name .. ", not its own system's")
    assert(is_file(product .. "/" .. name), product .. ": no file " .. name)
    local bytes = read(product .. "/" .. name)
    assert(Hash.hex_sha256(bytes) == host_sha, product .. ": " .. name .. " is not the bytes it executed")
    -- A host program is the tool the lanes agree on with its launcher out: a host trailer over the same database. Read as data.
    local apart = ArtifactRow.apart(bytes)
    assert(apart.magic == "CosmicH1" and apart.database == agreed_database,
      product .. ": " .. name .. " is not a host program of the tool the lanes ran")
    if executed[name] == nil then
      executed[name], host_bytes[name] = host_sha, bytes
    else
      assert(executed[name] == host_sha, product .. ": " .. name .. " differs from another lane's")
    end
  end
  -- The name is added after the lanes ran and agreed: no lane knows it, and a row of a lane's tool would be one more
  -- thing they differ in. A host program gets it as the tool does, so it prints it too.
  local released = ArtifactRow.with(baseline, scratch, nil, s.name)
  local sha = Hash.hex_sha256(released)
  local library_path = s.products .. "/native-library/" .. LIBRARY
  assert(is_file(library_path), "no file " .. library_path)
  local library = read(library_path)
  local others: mut {string:string} = { [LIBRARY] = Hash.hex_sha256(library) }
  for _, name in ipairs(HOSTS) do
    local bytes = ArtifactRow.with(assert(host_bytes[name], "no lane wrote " .. name), scratch, nil, s.name)
    others[name], host_bytes[name] = Hash.hex_sha256(bytes), bytes
  end
  assert(Fs.mkdirs(s.release))
  assert(Fs.write(s.release .. "/cosmic", released, 0x1ed))
  s.smoke(s.release .. "/cosmic")
  for _, name in ipairs(HOSTS) do
    assert(Fs.write(s.release .. "/" .. name, assert(host_bytes[name], "no lane wrote " .. name), 0x1ed))
  end
  assert(Fs.write(s.release .. "/" .. LIBRARY, library))
  assert(Fs.write(s.release .. "/SHA256SUMS", Prerelease.sums(sha, others)))
  assert(Fs.write(s.release .. "/source.json", Prerelease.source_json(s.commit, sha, s.run_url)))
  assert(Fs.write(s.release .. "/notes.md", Prerelease.notes(s.commit, sha, s.run_url)))
end

function Prerelease.publish_context(env: {string:string}): Prerelease.Publish
  local client, why = GithubApi.live(env)
  assert(client ~= nil, why)
  return { client = client, repository = required(env, "REPOSITORY"),
    release = required(env, "RELEASE"), commit = required(env, "SOURCE_COMMIT"),
    run_prefix = required(env, "SOURCE_RUN_PREFIX"), temp = required(env, "RUNNER_TEMP") }
end

--- A GET of `path`, a JSON object's text; raises where there is none.
local function api_object(p: Prerelease.Publish, path: string): string
  local object, why = GithubApi.object(p.client, "GET", path)
  assert(object ~= nil, why)
  return object
end

--- Whether the API holds `path`: true when it responds with a 2xx
--- status, false for an HTTP 404 and nothing else. Every other failure,
--- a transport error or another status, raises, so it can never lead to
--- creating anything.
local function api_probe(p: Prerelease.Publish, path: string): boolean
  local reply, why = GithubApi.request(p.client, "GET", path)
  assert(reply ~= nil, why)
  if reply.status >= 200 and reply.status <= 299 then return true end
  assert(reply.status == 404, "GET " .. path .. " failed (HTTP status " .. tostring(reply.status) .. ")")
  return false
end

--- The tag a commit is published under: the UTC day of its committer
--- date, so a rerun of the same commit gives the same tag, then the
--- commit. There is no semver and no alias that moves.
local function tag_of(p: Prerelease.Publish): string
  local date = p.date
  assert(date ~= nil, "the tag's date is not read yet")
  return date .. "-" .. p.commit
end

function Prerelease.commit_day(date: string): string
  local year, month, day = date:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T%d%d:%d%d:%d%dZ$")
  assert(year ~= nil and month ~= nil and day ~= nil, "the commit's committer date is not a UTC time: " .. date)
  return year .. month .. day
end

--- A commit as the API sends it: the committer date is all `publish` reads.
local record CommitPerson
  date?: any
end
local record CommitInner
  committer?: CommitPerson
end
local record CommitJson
  commit?: CommitInner
end
local COMMIT_JSON <const> = Shape.record_of("CommitJson")

--- The UTC day `commit` was committed, from the API.
local function committed_day(client: GithubApi.Client, repository: string, commit: string): string
  local path = "repos/" .. repository .. "/commits/" .. commit
  local object, trouble = GithubApi.object(client, "GET", path)
  assert(object ~= nil, trouble)
  local decoded, why = COMMIT_JSON:decode_into(object)
  assert(decoded ~= nil, "GET " .. path .. ": " .. tostring(why))
  local inner = decoded.commit
  local person = if inner ~= nil then inner.committer else nil end
  local date = if person ~= nil then person.date else nil end
  assert(date is string, "GET " .. path .. " names no committer date")
  return Prerelease.commit_day(date)
end

function Prerelease.release_name(client: GithubApi.Client, repository: string, commit: string): string
  return committed_day(client, repository, commit) .. "-" .. commit
end

--- The pages of 100 the releases list serves: GitHub stops at its 1000th.
--- Whether a request for a page past that gets 422 depends on the server
--- it reaches.
local list_pages <const> = 10

--- What a release fetched by tag is read for: its id, which must be an
--- integer.
local record ReleaseId
  id?: any
end
local RELEASE_ID <const> = Shape.record_of("ReleaseId")

--- The ids of the releases tagged with `p`'s tag, a draft's among them.
--- The list of releases serves only its first 1000, so it is not read
--- whole: a published release is asked for by its tag, which finds
--- none but a published one, and the list is read only while its
--- releases are drafts, which it lists before every other
--- ([`Prerelease.draft_ids`] raises where it does not), so the first page
--- that holds one that is no draft ends it. A draft made or deleted
--- between two pages' requests shifts them, so an id is taken once. A
--- transport error or a status but 2xx and 404 raises, so neither can
--- lead to making anything.
local function release_ids(p: Prerelease.Publish): {integer}
  local tag = tag_of(p)
  local ids: mut {integer} = {}
  local taken: mut {integer:boolean} = {}
  local by_tag = "repos/" .. p.repository .. "/releases/tags/" .. tag
  local found, why = GithubApi.request(p.client, "GET", by_tag)
  assert(found ~= nil, why)
  if found.status ~= 404 then
    assert(found.status >= 200 and found.status <= 299,
      "GET " .. by_tag .. " failed (HTTP status " .. tostring(found.status) .. ")")
    local published, decode_trouble = RELEASE_ID:decode_into(found.body)
    assert(published ~= nil, "GET " .. by_tag .. ": " .. tostring(decode_trouble))
    local id = published.id
    assert(id is integer, "release " .. tag .. " has no id")
    ids[#ids + 1] = id
    taken[id] = true
  end
  for page = 1, list_pages do
    local path = "repos/" .. p.repository .. "/releases?per_page=100&page=" .. tostring(page)
    local reply, trouble = GithubApi.request(p.client, "GET", path)
    assert(reply ~= nil, trouble)
    assert(reply.status >= 200 and reply.status <= 299,
      "GET " .. path .. " failed (HTTP status " .. tostring(reply.status) .. ")")
    local drafts = Prerelease.draft_ids(reply.body, tag)
    for _, id in ipairs(drafts.ids) do
      if taken[id] == nil then
        taken[id] = true
        ids[#ids + 1] = id
      end
    end
    if drafts.ends then return ids end
  end
  error("the releases list's first " .. tostring(list_pages * 100) .. " entries are all drafts")
end

--- The git object a ref or a tag names.
local record GitObject
  sha?: any
  type?: any
end
--- A ref or an annotated tag as the API sends it.
local record GitRef
  ref?: any
  object?: GitObject
end
local GIT_REF <const> = Shape.record_of("GitRef")

--- The git object `object` (a ref's or a tag's `object` field) names.
local function target(object: GitObject?, what: string): string, string
  assert(object ~= nil, what .. " names no object")
  local sha, kind = object.sha, object.type
  assert(sha is string and kind is string, what .. " names no object")
  return sha, kind
end

--- The ref or annotated tag at `path`, read from the API.
local function git_ref(client: GithubApi.Client, path: string): GitRef
  local ref, why = GIT_REF:decode_into((assert(GithubApi.object(client, "GET", path))))
  assert(ref ~= nil, "GET " .. path .. ": " .. tostring(why))
  return ref
end

--- How many times the tag's ref is read before its 404 fails the
--- publish or the promotion; the waits between grow by 2 s, 20 s in all.
local TAG_READS <const> = 5

--- The tag's ref, read from the API. GitHub may answer a read of a ref it
--- has just made with a 404 for a moment (run 48489454491), and a read
--- after one that found it may 404 again: each read of the tag is tried
--- again while it answers 404, up to TAG_READS times. Any status but 2xx and 404 raises,
--- as does a 404 on every read.
local function tag_ref(client: GithubApi.Client, repository: string, tag: string, wait?: function(ns: integer)): GitRef
  local path = "repos/" .. repository .. "/git/ref/tags/" .. tag
  for try = 1, TAG_READS do
    local reply, why = GithubApi.request(client, "GET", path)
    assert(reply ~= nil, why)
    if reply.status ~= 404 then
      assert(reply.status >= 200 and reply.status <= 299,
        "GET " .. path .. " failed (HTTP status " .. tostring(reply.status) .. ")")
      local ref, trouble = GIT_REF:decode_into(reply.body)
      assert(ref ~= nil, "GET " .. path .. ": " .. tostring(trouble))
      return ref
    end
    assert(try < TAG_READS, tag .. ": each read of " .. path .. " answered 404 (" ..
        tostring(TAG_READS) .. " reads)")
    if wait ~= nil then
      wait(Clock.seconds(try * 2))
    else
      assert(Clock.sleep(Clock.seconds(try * 2)))
    end
  end
  error("unreachable")
end

--- The commit `tag` names. It is resolved as a tag, through
--- git/ref/tags/, and not by commits/<name>, which would also take a
--- branch of that name; an annotated tag is peeled to the commit it tags.
function Prerelease.tagged(client: GithubApi.Client, repository: string, tag: string, wait?: function(ns: integer)): string
  local ref = tag_ref(client, repository, tag, wait)
  assert(ref.ref == "refs/tags/" .. tag, tag .. ": the API returned another ref")
  local sha, kind = target(ref.object, tag)
  -- A tag may tag a tag; a chain longer than this is no release tag.
  for _ = 1, 8 do
    if kind ~= "tag" then break end
    local annotated = git_ref(client, "repos/" .. repository .. "/git/tags/" .. sha)
    sha, kind = target(annotated.object, tag)
  end
  assert(kind == "commit", tag .. " names no commit")
  return sha
end

--- The tag names the commit being published.
local function verify_tag(p: Prerelease.Publish)
  local tag = tag_of(p)
  local sha = Prerelease.tagged(p.client, p.repository, tag, p.wait)
  assert(sha == p.commit, tag .. " names another commit")
end

--- The repository as the API sends it for a GET.
local record Repository
  default_branch?: any
end
local REPOSITORY <const> = Shape.record_of("Repository")

--- A file of a compare.
local record ChangedFile
  filename?: any
end
--- A compare of two commits as the API sends it.
local record Comparison
  files?: {ChangedFile}
end
local COMPARISON <const> = Shape.record_of("Comparison")

--- Whether the repository's default branch holds workflows other than
--- `p.commit`'s: the files the compare from the commit to the branch
--- changes include one under .github/workflows/.
local function workflows_moved(p: Prerelease.Publish): boolean
  local path = "repos/" .. p.repository
  local repo, why = REPOSITORY:decode_into(api_object(p, path))
  assert(repo ~= nil, "GET " .. path .. ": " .. tostring(why))
  local branch = repo.default_branch
  assert(branch is string, p.repository .. " names no default branch")
  -- The branch's full ref: a tag of the same name would answer its short one.
  local compare_path = "repos/" .. p.repository .. "/compare/" .. p.commit .. "...refs/heads/" .. branch
  local compare, trouble = COMPARISON:decode_into(api_object(p, compare_path))
  assert(compare ~= nil, "GET " .. compare_path .. ": " .. tostring(trouble))
  local files = compare.files
  assert(files ~= nil, "the compare to " .. branch .. " lists no files")
  for _, file in ipairs(files) do
    local name = file.filename
    if name is string and name:match("^%.github/workflows/") ~= nil then return true end
  end
  return false
end

--- Whether the tag exists, naming the commit: made when the API says it
--- is absent. False, with nothing made, when GitHub refuses the tag as
--- it refuses a GITHUB_TOKEN, which holds no `workflows` permission,
--- some refs across a workflow change: an HTTP 403 "Resource not
--- accessible by integration" where the default branch's workflows
--- differ from the commit's. GitHub documents no rule for it: a commit
--- has been tagged while main's actionlint.yml differed from its own, so
--- a differing workflow is only a necessary condition, and the skip asks
--- no more. Any other refusal raises, as does a compare that lists no
--- workflow (past its 300 files, too).
-- TODO: publish with a token that holds the `workflows` permission (a
-- GitHub App's installation token, kept as a secret) rather than
-- GITHUB_TOKEN, so such a commit is tagged too, and drop the skip.
local function ensure_tag(p: Prerelease.Publish): boolean
  local tag = tag_of(p)
  if not api_probe(p, "repos/" .. p.repository .. "/git/ref/tags/" .. tag) then
    local path = "repos/" .. p.repository .. "/git/refs"
    local made, why = GithubApi.request(p.client, "POST", path,
      { ref = "refs/tags/" .. tag, sha = p.commit })
    assert(made ~= nil, why)
    -- Another run made it meanwhile, or the probe above read a tag that
    -- is there as a 404 for a moment: verify_tag below holds it to the
    -- commit.
    local raced = made.status == 422 and
      made.body:find("Reference already exists", 1, true) ~= nil
    if (made.status < 200 or made.status > 299) and not raced then
      if made.status == 403 and
          made.body:find("Resource not accessible by integration", 1, true) ~= nil and
          workflows_moved(p) then
        return false
      end
      error("POST " .. path .. " ref=refs/tags/" .. tag .. " failed (HTTP status " ..
          tostring(made.status) .. ")", 0)
    end
    -- A read of the ref just made may 404 for a moment: verify_tag
    -- reads it until it is there.
  end
  verify_tag(p)
  return true
end

--- An asset of a release.
local record AssetRow
  name?: any
  id?: any
  state?: any
end
--- A release as the API sends it for GET releases/ID.
local record ReleaseView
  prerelease?: any
  draft?: any
  assets?: {AssetRow}
end
local RELEASE_VIEW <const> = Shape.record_of("ReleaseView")

--- The release `id`, as the API sends it for GET releases/ID: by id, not
--- by tag, as the by-tag endpoint finds no draft.
local function view(p: Prerelease.Publish, id: integer): ReleaseView
  local path = "repos/" .. p.repository .. "/releases/" .. tostring(id)
  local release, why = RELEASE_VIEW:decode_into(api_object(p, path))
  assert(release ~= nil, "GET " .. path .. ": " .. tostring(why))
  return release
end

--- The names of a release's assets, sorted, and each one's id.
local function assets_of(release: ReleaseView): {string}, {string:integer}
  local assets = release.assets
  assert(assets ~= nil, "the release's assets are not an array")
  local names: mut {string} = {}
  local ids: mut {string:integer} = {}
  for _, asset in ipairs(assets) do
    local name, id = asset.name, asset.id
    assert(name is string, "an asset has no name")
    assert(id is integer, "asset " .. name .. " has no id")
    names[#names + 1] = name
    ids[name] = id
  end
  table.sort(names)
  return names, ids
end

--- The draft `release`, rid first of each asset whose `state` is a
--- string other than "uploaded": what a run that died mid-upload leaves
--- ("starter" or "open"; not verified against a live release), listed as
--- an asset whose bytes cannot be downloaded or compared. Each one is
--- deleted, to be uploaded again; an asset with no `state` is kept. Another
--- run resuming the same draft at the same time may delete it first (a 404
--- here is taken as done), or have its own upload deleted: that run fails,
--- and its re-run resumes the draft.
local function resumed(p: Prerelease.Publish, release: integer): ReleaseView
  local state = view(p, release)
  assert(state.draft == true, "release " .. tostring(release) .. " is not a draft")
  local deleted = 0
  for _, asset in ipairs(state.assets or {}) do
    local id, at = asset.id, asset.state
    if at is string and at ~= "uploaded" and id is integer then
      local path = "repos/" .. p.repository .. "/releases/assets/" .. tostring(id)
      local reply, why = GithubApi.request(p.client, "DELETE", path)
      assert(reply ~= nil, "DELETE " .. path .. ": " .. why)
      assert(reply.status // 100 == 2 or reply.status == 404,
        "DELETE " .. path .. " failed (HTTP status " .. tostring(reply.status) .. ")")
      deleted = deleted + 1
    end
  end
  return if deleted == 0 then state else view(p, release) end
end

--- Downloads the asset `name`, whose id is `id`, into `destination`.
local function download(p: Prerelease.Publish, id: integer, name: string, destination: string)
  local ok, why = GithubApi.download(p.client, p.repository, id, name, destination .. "/" .. name)
  assert(ok, why)
end

--- A directory under the job's temporary directory, made now.
local function fresh(p: Prerelease.Publish, name: string): string
  local path = p.temp .. "/prerelease/" .. name
  assert(not assert(Fs.status(path)).exists, path .. " exists already")
  assert(Fs.mkdirs(path))
  return path
end

local function source_checked(p: Prerelease.Publish, digest: string, path: string)
  local valid, why = Prerelease.source_valid(read(path), p.commit, digest, p.run_prefix)
  assert(valid, path .. ": " .. why)
end

local function same_bytes(expected: string, got: string)
  assert(read(expected) == read(got), got .. " differs from " .. expected)
end

--- The release holds exactly the staged assets: their names, the staged
--- executables, library and SHA256SUMS byte for byte, and a valid source.json.
local function verify_assets(p: Prerelease.Publish, release: integer, digest: string, name: string)
  local names, ids = assets_of(view(p, release))
  local complete, why = Prerelease.complete_assets(names)
  assert(complete, tag_of(p) .. ": " .. why)
  local destination = fresh(p, name)
  for _, asset in ipairs(ASSETS) do
    download(p, assert(ids[asset]), asset, destination)
  end
  for _, binary in ipairs(BINARIES) do
    same_bytes(p.release .. "/" .. binary, destination .. "/" .. binary)
  end
  same_bytes(p.release .. "/" .. LIBRARY, destination .. "/" .. LIBRARY)
  same_bytes(p.release .. "/SHA256SUMS", destination .. "/SHA256SUMS")
  source_checked(p, digest, destination .. "/source.json")
end

local function flag(value: any, name: string): boolean
  assert(value is boolean, "the release's " .. name .. " is not a boolean")
  return value
end

--- What `behind` reads of a comparison of two commits.
local record CompareStatus
  status: string
end
local BEHIND_COMPARE <const> = Shape.record_of("CompareStatus")

--- What `behind` reads of a release in the releases list.
local record ReleaseItem
  tag_name: string
  draft: boolean
  published_at?: string
end
local RELEASES <const> = Shape.list(Shape.record_of("ReleaseItem").spec)

--- A dated release: its commit, its tag's day and when it was published.
local record Dated
  commit: string
  day: string
  at: string
end

--- The dated releases published on the first page of the releases list
--- (which lists the newest first), newest first by day and then by the
--- time each was published. Only a tag
--- `<YYYYMMDD>-<commit>` names a release `publish` made: an old
--- vendor-libs-* names none.
local function published_newest_first(c: GithubApi.Client, repo: string): {Dated}
  local releases = assert(Shape.decode_into(assert(GithubApi.get(c, repo .. "/releases?per_page=100")), RELEASES))
  local dated: mut {Dated} = {}
  for _, release in ipairs(releases) do
    local day, commit = release.tag_name:match("^(%d%d%d%d%d%d%d%d)%-(%x+)$")
    local at = release.published_at
    if day ~= nil and commit ~= nil and #commit == 40 and commit:find("[A-F]") == nil and
        not release.draft and at ~= nil then
      dated[#dated + 1] = { commit = commit, day = day, at = at }
    end
  end
  table.sort(dated, function(a: Dated, b: Dated): boolean
    if a.day ~= b.day then return a.day > b.day end
    return a.at > b.at
  end)
  return dated
end

--- Whether a dated release of `commit` is published, on the first page of
--- `repository`'s releases list. A draft is none: `publish` resumes it.
function Prerelease.is_published(client: GithubApi.Client, repository: string, commit: string): boolean
  for _, release in ipairs(published_newest_first(client, "repos/" .. repository)) do
    if release.commit == commit then return true end
  end
  return false
end

--- Whether `repo` holds the commit `sha`, as `commits/<sha>` answers: 404
--- or 422 ("No commit found for SHA") where it does not. Raises on any
--- other failure.
local function holds_commit(client: GithubApi.Client, repo: string, sha: string): boolean
  local path = repo .. "/commits/" .. sha
  local reply = assert(GithubApi.request(client, "GET", path))
  if reply.status == 404 or reply.status == 422 then return false end
  assert(reply.status >= 200 and reply.status <= 299, GithubApi.refused("GET", path, reply))
  return true
end

--- Holds `head`, a commit the repository is known to hold, to the
--- releases of the two newest tag days on the first page of
--- `repository`'s releases list: `behind` is the newest that `head` is
--- neither the commit of nor ahead of, nil where `head` is no older than
--- each, since a build of an older commit is not to be published past a
--- newer one. A tag's day is its commit's committer date, which need not
--- grow along history (a clock off near midnight, a commit made one day
--- and landed the next), so the newest by day is not surely the newest by
--- history: each of the two days' counts. A release whose commit the
--- repository no longer holds is passed over and named in `gone`, and a
--- day of such alone is not one of the two: the ruleset of main refuses a
--- force-push, so main drops no commit, and that one is no build of
--- main's history. Raises where GitHub does not answer.
function Prerelease.behind(client: GithubApi.Client, repository: string, head: string): Prerelease.Newest
  local repo = "repos/" .. repository
  local lost: mut {string:boolean} = {}
  local gone: mut {string} = {}
  local compared: mut {string:boolean} = {}
  local days: mut {string:boolean} = {}
  local count = 0
  for _, release in ipairs(published_newest_first(client, repo)) do
    if days[release.day] == nil and count == 2 then break end
    local commit = release.commit
    if commit ~= head and compared[commit] == nil and lost[commit] == nil then
      local path = repo .. "/compare/" .. commit .. "..." .. head .. "?per_page=1"
      local reply = assert(GithubApi.request(client, "GET", path))
      if reply.status == 404 and not holds_commit(client, repo, commit) then
        lost[commit] = true
        gone[#gone + 1] = commit
      else
        assert(reply.status >= 200 and reply.status <= 299, GithubApi.refused("GET", path, reply))
        compared[commit] = true
        local answer = assert(BEHIND_COMPARE:decode_into(reply.body))
        if answer.status ~= "ahead" then
          return { behind = { commit = commit, status = answer.status }, gone = gone }
        end
      end
    end
    if lost[commit] == nil and days[release.day] == nil then
      days[release.day] = true
      count = count + 1
    end
  end
  return { gone = gone }
end

--- The warning a job's log adds, on a line of its own, for the releases
--- [`Prerelease.behind`] passed over, "" for none.
function Prerelease.passed_over(gone: {string}): string
  if #gone == 0 then return "" end
  return "\n::warning::skipped (commits missing from the repository): the releases of " ..
    table.concat(gone, ", ")
end

--- Publishes the release staged under `p.release` as <YYYYMMDD>-<commit>, or
--- verifies the one already there. A draft left by an interrupted run is
--- resumed only by accepting the assets it holds that are identical to
--- the staged ones. Raises on any failure; the line to print on success,
--- or on a skip ([`ensure_tag`]), a warning annotation.
function Prerelease.publish(p: Prerelease.Publish): string
  if p.date == nil then p.date = committed_day(p.client, p.repository, p.commit) end
  local tag = tag_of(p)
  local digest = Hash.hex_sha256(read(p.release .. "/cosmic"))
  assert(Fs.mkdirs(p.temp))
  for _, binary in ipairs(BINARIES) do
    local named = ArtifactRow.meta(read(p.release .. "/" .. binary), p.temp .. "/release-name.db")["released_as"]
    assert(named == tag, "the staged " .. binary .. " names its release " .. tostring(named) .. ", not " .. tag)
  end
  local ids = release_ids(p)
  assert(#ids <= 1, String.counted(#ids, "release") .. (if #ids == 1 then " is" else " are" end) .. " tagged " .. tag)
  local release: integer
  if #ids == 1 then
    release = assert(ids[1])
    verify_tag(p)
    local state = view(p, release)
    local prerelease = flag(state.prerelease, "prerelease")
    if not flag(state.draft, "draft") then
      -- A published one may be no prerelease: promote.yml made it the
      -- latest release (internal/ci/release_promote.tl).
      verify_assets(p, release, digest, "published")
      local was = if prerelease then "prerelease" else "promoted release" end
      return was .. " already published and verified: " .. tag
    end
    assert(prerelease, tag .. " is a draft and not a prerelease")
  else
    if not ensure_tag(p) then
      return "::warning::prerelease skipped: " .. tag .. ": GitHub refused the tag because " ..
        "the default branch's workflows moved past it"
    end
    local made: Prerelease.NewRelease = { tag_name = tag, name = tag,
      body = read(p.release .. "/notes.md"), draft = true, prerelease = true }
    local created_text, trouble = GithubApi.object(p.client, "POST",
      "repos/" .. p.repository .. "/releases", made)
    assert(created_text ~= nil, trouble)
    local created, created_trouble = RELEASE_ID:decode_into(created_text)
    assert(created ~= nil, "the created release: " .. tostring(created_trouble))
    local created_id = created.id
    assert(created_id is integer, "the created release has no id")
    release = created_id
    verify_tag(p)
  end
  local state = resumed(p, release)
  -- Resume an interrupted draft by accepting only identical existing
  -- assets. source.json may name an earlier successful run for this SHA.
  local existing: mut {string:boolean} = {}
  local names, asset_ids = assets_of(state)
  for _, name in ipairs(names) do
    assert(Prerelease.known_asset(name), tag .. " holds an unexpected asset: " .. name)
    existing[name] = true
    local destination = fresh(p, "existing-" .. name)
    download(p, assert(asset_ids[name]), name, destination)
    if name == "source.json" then
      source_checked(p, digest, destination .. "/" .. name)
    else
      same_bytes(p.release .. "/" .. name, destination .. "/" .. name)
    end
  end
  for _, name in ipairs(ASSETS) do
    if existing[name] ~= true then
      local uploaded, trouble = GithubApi.upload(p.client, p.repository, release, name,
        read(p.release .. "/" .. name), asset_types[name])
      assert(uploaded, tag .. ": " .. trouble)
    end
  end
  verify_assets(p, release, digest, "completed")
  -- `next` held the commit to no older than the newest releases, but
  -- minutes ago: it may since have named a newer commit's run, which
  -- published first. Checked again just before the un-draft, so such a
  -- build stays a draft; two runs that both check before either
  -- un-drafts still both publish.
  local newest = Prerelease.behind(p.client, p.repository, p.commit)
  local behind = newest.behind
  if behind ~= nil then
    return "::warning::prerelease skipped: " .. tag .. " is left a draft: its commit is older than a newest " ..
      "release's, " .. behind.commit .. " (it is " .. behind.status .. " of it)"
  end
  local edited, trouble = GithubApi.object(p.client, "PATCH",
    "repos/" .. p.repository .. "/releases/" .. tostring(release), { draft = false, prerelease = true })
  assert(edited ~= nil, trouble)
  verify_tag(p)
  verify_assets(p, release, digest, "published")
  assert(not flag(view(p, release).draft, "draft"), tag .. " is still a draft")
  return "prerelease published and verified: " .. tag .. Prerelease.passed_over(newest.gone)
end

function Prerelease.stage_command(argv: {string}): integer
  return StepEnv.run_command("prerelease-stage", argv, function(): string
    Prerelease.stage(Prerelease.stage_context(Env.all()))
    return ""
  end)
end

--- `cosmic-ci prerelease-publish`. Where the release was published or
--- verified, not skipped, it writes `published=true` to $GITHUB_OUTPUT,
--- which the step after it (the SHA256SUMS attest signs) waits on.
function Prerelease.publish_command(argv: {string}, context?: Prerelease.Publish): integer
  return StepEnv.run_command("prerelease-publish", argv, function(): string
    local line = Prerelease.publish(context or Prerelease.publish_context(Env.all()))
    if line:find("^::warning::") == nil then
      assert(StepEnv.output(Env.all(), "published=true\n"))
    end
    return line
  end)
end

return Prerelease
