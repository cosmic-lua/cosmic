--- What zig-copy.yml's `copy` job does (`cosmic-ci zig-copy`): it
--- publishes the tarballs of the zig release bin/zig.pin names as this
--- repository's release `zig-<version>`, which internal/build/zig_fetch.tl
--- asks before ziglang.org. One that is there already is only held to
--- the pin: this repository's published releases are immutable.
---
--- Each tarball is taken from ziglang.org and held to the pin's sha256
--- before anything is made, and the release is a draft until it holds
--- them all, so no reader sees one half made. It is a prerelease, so it is
--- never the latest release, and its tag is no `<YYYYMMDD>-<commit>`, so
--- the readers of cosmic's own releases pass over it. A run whose upload
--- fails deletes its draft; one that is ended, or whose publication or
--- deletion fails, may leave it, and the next makes another.
---
--- It reads ZIG_PIN (the path of bin/zig.pin in the checkout: cosmic-ci
--- runs from a staged copy of internal/ci/), REPOSITORY and RUNNER_TEMP from its
--- environment, with the client GH_TOKEN makes.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local StepEnv = require("internal.ci.step_env")
local String = require("cosmic.string")

local record ZigCopy
  --- A host's tarball: its name, and the sha256 the pin gives it.
  record Tarball
    name: string
    sha256: string
  end
  --- bin/zig.pin, read.
  record Pin
    version: string
    tarballs: {ZigCopy.Tarball}
  end
  record Context
    client: GithubApi.Client
    repository: string
    --- bin/zig.pin's text.
    pin: string
    --- The directory the tarballs are downloaded into.
    temp: string
    --- Downloads `url`, held to `sha256`, to `path`: "" once it is there, else why not.
    download: function(url: string, path: string, sha256: string): string
  end
end

--- The body of a request that makes a release.
local record NewRelease
  tag_name: string
  name: string
  body: string
  draft: boolean
  prerelease: boolean
end

--- What is read of the release made, or there.
local record AssetItem
  name: string
  digest?: string
end
local record Release
  id: integer
  assets: {AssetItem}
end
local RELEASE <const> = Shape.record_of("Release")

--- bin/zig.pin's `text`: a `version <version>` line, then a
--- `<host> <sha256>` line for each host. Raises on any other shape.
function ZigCopy.read_pin(text: string): ZigCopy.Pin
  local version: string? = nil
  local tarballs: mut {ZigCopy.Tarball} = {}
  for line in text:gmatch("[^\n]+") do
    if version == nil then
      version = line:match("^version (%d+%.%d+%.%d+)$")
      assert(version ~= nil, "bin/zig.pin does not start with `version <version>`: " .. line)
    else
      local host, sha256 = line:match("^([%w_%-]+) (%x+)$")
      assert(host ~= nil and sha256 ~= nil and #sha256 == 64, "bin/zig.pin: a line is not `<host> <sha256>`: " .. line)
      tarballs[#tarballs + 1] = { name = "zig-" .. host .. "-" .. version .. ".tar.xz", sha256 = sha256 }
    end
  end
  assert(version ~= nil and #tarballs > 0, "bin/zig.pin names no tarball")
  return { version = version, tarballs = tarballs }
end

--- Raises unless `release`, GitHub's text of the release `tag`, holds each
--- tarball of `pin`, with the pin's sha256.
local function hold_to_pin(release: string, tag: string, pin: ZigCopy.Pin)
  local digests: mut {string:string} = {}
  for _, asset in ipairs(assert(RELEASE:decode_into(release)).assets) do
    digests[asset.name] = asset.digest or "no digest"
  end
  for _, tarball in ipairs(pin.tarballs) do
    local got = digests[tarball.name] or "nothing"
    assert(got == "sha256:" .. tarball.sha256,
      "release " .. tag .. " holds " .. got .. " as " .. tarball.name .. "; bin/zig.pin names " .. tarball.sha256)
  end
end

--- Publishes the copy, or holds the one there to the pin.
function ZigCopy.publish(c: ZigCopy.Context): string
  local pin = ZigCopy.read_pin(c.pin)
  local tag = "zig-" .. pin.version
  local releases = "repos/" .. c.repository .. "/releases"
  -- By its tag GitHub gives a published release alone, never a draft.
  local there = assert(GithubApi.request(c.client, "GET", releases .. "/tags/" .. tag))
  if there.status == 200 then
    hold_to_pin(there.body, tag, pin)
    return tag .. " is published already"
  end
  assert(there.status == 404, GithubApi.refused("GET", releases .. "/tags/" .. tag, there))
  for _, tarball in ipairs(pin.tarballs) do
    local url = "https://ziglang.org/download/" .. pin.version .. "/" .. tarball.name
    local trouble = c.download(url, c.temp .. "/" .. tarball.name, tarball.sha256)
    assert(trouble == "", url .. ": " .. trouble)
  end
  local new: NewRelease = { tag_name = tag, name = tag, draft = true, prerelease = true,
    body = "zig " .. pin.version .. "'s release tarballs, unchanged, from https://ziglang.org/download/: " ..
      "bin/zig takes them from here, held to the sha256 bin/zig.pin names.\n" }
  local made = assert(RELEASE:decode_into((assert(GithubApi.object(c.client, "POST", releases, new)))))
  local release = releases .. "/" .. tostring(made.id)
  local ok, why = pcall(function()
    for _, tarball in ipairs(pin.tarballs) do
      assert(GithubApi.upload(c.client, c.repository, made.id, tarball.name,
        assert(Fs.read(c.temp .. "/" .. tarball.name)), "application/x-xz"))
    end
    hold_to_pin(assert(GithubApi.get(c.client, release)), tag, pin)
  end)
  if not ok then
    local gone, trouble = GithubApi.request(c.client, "DELETE", release)
    if gone == nil then error(tostring(why) .. "; the draft may be left: " .. trouble, 0) end
    if gone.status ~= 204 then
      error(tostring(why) .. "; the draft is left: " .. GithubApi.refused("DELETE", release, gone), 0)
    end
    error(why, 0)
  end
  -- Not deleted where this fails: GitHub may have published it all the
  -- same, and the tag of an immutable release cannot be used again.
  assert(GithubApi.object(c.client, "PATCH", release, { draft = false }))
  return tag .. " is published, with " .. String.counted(#pin.tarballs, "tarball")
end

--- The context the job's environment `env` gives.
function ZigCopy.context(env: {string:string}): ZigCopy.Context
  return {
    client = assert(GithubApi.live(env)),
    repository = StepEnv.required(env, "REPOSITORY"),
    pin = assert(Fs.read(StepEnv.required(env, "ZIG_PIN"))),
    temp = StepEnv.required(env, "RUNNER_TEMP"),
    download = function(url: string, path: string, sha256: string): string
      -- As internal/build/zig_fetch.tl fetches from ziglang.org: its
      -- server may offer no hybrid ML-KEM key exchange, and the pin's
      -- sha256 is what is trusted. A tarball took about 10 minutes
      -- there (2026-12-23); three at this limit fit the job's 90.
      local done, why = Http.download(url, path, { timeout_ns = Clock.minutes(25), classical = true,
        roots = "mozilla", digests = { ["sha256"] = sha256 } })
      if done == true then return "" end
      return tostring(why)
    end,
  }
end

--- `cosmic-ci zig-copy`.
function ZigCopy.command(argv: {string}, context?: ZigCopy.Context): integer
  return StepEnv.run_command("zig-copy", argv, function(): string
    return ZigCopy.publish(context or ZigCopy.context(Env.all()))
  end)
end

return ZigCopy
