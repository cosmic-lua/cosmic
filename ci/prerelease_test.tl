local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local ArtifactRow = require("ci.artifact_row")
local DriverFixture = require("ci.driver_fixture")
local Fixture = require("ci.fixture")
local GithubApi = require("ci.github_api")
local GithubApiFake = require("ci.github_api_fake")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Maps = require("ci.maps")
local PolicyJson = require("cosmic.policy")
local Prerelease = require("ci.prerelease")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local TestSupport = require("ci.test_support")

-- These tests start this program (the pinned driver's own cosmic, or a copy of it
-- as the bootstrap), which a worker on a sealed database does not have whole;
-- that is a script /bin/sh runs, hence "system", and the driver is copied
-- from ci.
Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" },
  { path = "ci", letters = "r" } }, timeout = 120 }

local commit <const> = string.rep("c", 40)
local repository <const> = "owner/repo"
local run_prefix <const> = "https://github.com/owner/repo/actions/runs/"
local day <const> = "20261018"
local tag <const> = day .. "-" .. commit

local function read(path: string): string return (assert(Fs.read(path))) end
local function write(path: string, data: string) assert(Fs.write(path, data)) end
local function exists(path: string): boolean
  return assert(Fs.status(path)).exists
end
local function output(value: string?): string return value or "" end

--- Raises unless `action` raises a message holding `expected`.
local function refused(expected: string, action: function())
  local ok, why: boolean, any = pcall(action)
  assert(not ok, "accepted; expected a refusal naming " .. expected)
  assert(tostring(why):find(expected, 1, true), "refused otherwise: " .. tostring(why))
end

--- The smoke run's tool reads and runs itself and the programs its launcher
--- runs, and writes its cache, and nothing else: not the files whose lines
--- set a later step's environment, nor the driver that step runs; of the
--- job's variables it gets PATH and HOME alone.
local function test_the_smoke_policy_grants_the_tool_and_its_cache_alone()
  local launcher: {string: boolean} = { uname = true, id = true, mkdir = true, stat = true, mktemp = true, dd = true,
    head = true, sha256sum = true, chmod = true, ln = true, rm = true, rmdir = true }
  local policy = Prerelease.smoke_policy("/runner/release/cosmic", "/tmp/smoke-cache")
  local granted: mut {string: boolean} = {}
  local grants: mut {string} = {}
  for at, grant in ipairs(Sandbox.paths(policy)) do
    local path, letters = grant.path, tostring(grant.letters)
    if at > 2 then
      local program = path:match("^/usr/bin/(%w+)$") or path:match("^/bin/(%w+)$") or path:match("^/sbin/(%w+)$")
      local kernel = path == "/proc/sys/kernel/ostype" or path == "/proc/sys/kernel/arch"
      assert((program ~= nil and launcher[program] == true and letters == "rx") or
          (kernel and letters == "r"), path .. " " .. letters)
      if program ~= nil then granted[program] = true end
    end
    grants[#grants + 1] = path .. " " .. letters
  end
  assert(table.concat(grants, ",", 1, 2) == "/runner/release/cosmic rx,/tmp/smoke-cache rwxc",
    table.concat(grants, ","))
  for name in pairs(launcher) do
    assert(granted[name] == true, "the launcher's " .. name .. " is not granted")
  end
  local calls, env, profiles = Sandbox.calls(policy), Sandbox.env(policy), Sandbox.profiles(policy)
  assert(table.concat(calls, ",") == "fork,fattr", table.concat(calls, ","))
  assert(table.concat(env, ",") == "PATH,HOME", table.concat(env, ","))
  assert(table.concat(profiles, ",") == "system", table.concat(profiles, ","))
  assert(#Sandbox.connects(policy) == 0 and policy.isolate == nil, "the smoke reaches no host and is not isolated")
  local set_env = assert(assert(policy.setup).set_env)
  assert(set_env["COSMIC_PORTABLE_CACHE"] == "/tmp/smoke-cache" and next(set_env, "COSMIC_PORTABLE_CACHE") == nil)
  -- The running cosmic takes it.
  local digest = Hash.hex_sha256("/tmp/smoke-cache")
  local written = PolicyJson.encode((assert(Sandbox.union(policy))))
  assert(written:find('"set_env_digests":{"COSMIC_PORTABLE_CACHE":"' .. digest .. '"}', 1, true) ~= nil, written)
end

--- Skips where this run is root: the smoke's sandbox then runs the tool as
--- a user of its own (cosmic.child), who cannot search the directories root
--- made 0700 above its cache (the test's, or [`Prerelease.smoke`]'s mkdtemp).
--- CI's prerelease job runs as an unprivileged user.
local function unprivileged_or_skip()
  if sys.getuid() == 0 then
    Test.skip("as root the smoke runs as a user of its own, who cannot reach a cache root made 0700")
  end
end

--- Under the smoke policy a program cannot write a file outside its cache,
--- as GITHUB_ENV is, though its user can.

local function test_the_smoke_policy_keeps_a_program_from_writing_elsewhere(tmp: string)
  unprivileged_or_skip()
  local outside = tmp .. "/set_env"
  assert(Fs.write(outside, "kept\n"))
  local cache = tmp .. "/cache"
  assert(Fs.mkdirs(cache))
  local shell = assert(Proc.find("sh"))
  local result, why = Child.run({ shell, "-c", "echo BASH_ENV=/x >> \"$1\"", "sh", outside },
    { timeout_ns = Child.FOREVER, policy = Prerelease.smoke_policy(shell, cache), stderr = "capture" })
  assert(result ~= nil, why)
  -- Linux's shell says "Permission denied", and macOS's "Operation not permitted".
  local said = result.stderr or ""
  assert(not result.ok and (said:find("ermission denied", 1, true) ~= nil or said:find("not permitted", 1, true) ~= nil),
    "the write was allowed, or refused otherwise: " .. said)
  assert(assert(Fs.read(outside)) == "kept\n")
end

local function test_manifest_digest()
  local digest = string.rep("0123456789abcdef", 4)
  assert(Prerelease.manifest_digest(digest .. "  cosmic\n") == digest)
  assert(Prerelease.manifest_digest(digest .. "  cosmic") == digest)
  assert(Prerelease.manifest_digest(digest .. "  cosmic\n\n") == digest)
  for _, bad in ipairs({ digest:upper() .. "  cosmic\n", digest .. " cosmic\n",
      digest:sub(2) .. "  cosmic\n", digest .. "0  cosmic\n", digest .. "  cosmic \n",
      digest .. "  cosmic\r\n", digest .. "  cosmic\nmore\n", " " .. digest .. "  cosmic\n", "" }) do
    assert(Prerelease.manifest_digest(bad) == nil, bad)
  end
end

--- The release text.
local function test_release_text_is_the_shell_scripts()
  local digest = string.rep("ab", 32)
  local run_url = run_prefix .. "123"
  local hosts = { ["cosmic-linux-aarch64"] = string.rep("1", 64), ["cosmic-linux-x86_64"] = string.rep("2", 64),
    ["cosmic-macos-arm64"] = string.rep("3", 64) }
  assert(Prerelease.sums(digest, hosts) == digest .. "  cosmic\n" .. string.rep("1", 64) .. "  cosmic-linux-aarch64\n" ..
      string.rep("2", 64) .. "  cosmic-linux-x86_64\n" .. string.rep("3", 64) .. "  cosmic-macos-arm64\n")
  assert(Prerelease.source_json(commit, digest, run_url) ==
      '{\n  "commit": "' .. commit .. '",\n  "digest": "' .. digest ..
      '",\n  "run_url": "' .. run_url .. '"\n}\n')
  assert(Prerelease.notes(commit, digest, run_url) ==
      "Prerelease of commit `" .. commit .. "` from [CI run](" .. run_url .. ").\n\n" ..
      "The same Cosmic bytes were tested by all four native workers: Linux x86_64, " ..
      "Linux aarch64, macOS aarch64, and Alpine x86_64, but for the row that names the checkout each built them " ..
      "in. The release (SHA-256 `" .. digest .. "`) is those bytes minus that row and plus one that names the " ..
      "release, normalised by a vacuum and three header counters of the database. " ..
      "Each worker uploaded its executed-byte attestation of them, and the provenance join " ..
      "verified all four hashes before publication.\n" ..
      "\n" ..
      "`cosmic` starts on every system through its shell launcher. Each `cosmic-<system>` is the same tool with " ..
      "the launcher taken out (`cosmic pack --without launcher --arch <system>`): the kernel runs that system's core " ..
      "directly, and the other cores stay inside. The worker of that system wrote and ran it, without the row " ..
      "that names the release, and SHA256SUMS names each.\n")
end

--- Whether `said` holds the Shape failure at JSON Pointer `at` that wants `expected`
--- (`string, got integer`): `$.a[0].b: want string, got integer` for the pointer `/a/0/b`.
local shape_failure <const> = TestSupport.shape_failure

local function test_source_valid()
  local digest = string.rep("ab", 32)
  local function valid(text: string): boolean
    return (Prerelease.source_valid(text, commit, digest, run_prefix))
  end
  assert(valid(Prerelease.source_json(commit, digest, run_prefix .. "123")))
  assert(valid('{"run_url":"' .. run_prefix .. '9","digest":"' .. digest ..
      '","commit":"' .. commit .. '","extra":1}'))
  for _, bad in ipairs({
      Prerelease.source_json(string.rep("d", 40), digest, run_prefix .. "1"),
      Prerelease.source_json(commit, string.rep("cd", 32), run_prefix .. "1"),
      Prerelease.source_json(commit, digest, run_prefix),
      Prerelease.source_json(commit, digest, run_prefix .. "12a"),
      Prerelease.source_json(commit, digest, run_prefix .. "12\n"),
      Prerelease.source_json(commit, digest, run_prefix .. "-1"),
      Prerelease.source_json(commit, digest, "https://github.com/other/repo/actions/runs/1"),
      Prerelease.source_json(commit, digest, "x" .. run_prefix .. "1"),
      '{"commit":"' .. commit .. '","digest":"' .. digest .. '","run_url":1}',
      '{"commit":"' .. commit .. '","digest":"' .. digest .. '"}',
      '["' .. commit .. '"]', "", "not json" }) do
    assert(not valid(bad), bad)
  end
  -- A source.json of another shape is refused naming its first wrong
  -- value, where a missing or mistyped field was once reported as
  -- another commit, or as a run_url that is no string.
  local function unshaped(text: string, at: string, expected: string)
    local accepted, trouble = Prerelease.source_valid(text, commit, digest, run_prefix)
    assert(not accepted, text)
    assert(trouble:find("source.json is no source record: ", 1, true) ~= nil and
        shape_failure(trouble, at, expected), trouble)
  end
  unshaped('{"commit":"' .. commit .. '","digest":"' .. digest .. '","run_url":1}',
    "/run_url", "string, got integer")
  unshaped('{"commit":"' .. commit .. '"}', "/digest", "string, got nothing")
  unshaped('["' .. commit .. '"]', "", "record, got array")
end

local function test_asset_set()
  local hosts = { "cosmic-linux-aarch64", "cosmic-linux-x86_64", "cosmic-macos-arm64" }
  assert(table.concat(Prerelease.hosts(), " ") == table.concat(hosts, " "))
  local function with(...: string): {string}
    local names: mut {string} = { ... }
    for _, host in ipairs(hosts) do
      names[#names + 1] = host
    end
    return names
  end
  assert(Prerelease.complete_assets(with("SHA256SUMS", "cosmic", "source.json")))
  assert(Prerelease.complete_assets(with("source.json", "cosmic", "SHA256SUMS")))
  local incomplete: {{string}} = { {}, { "cosmic", "SHA256SUMS" }, { "cosmic", "SHA256SUMS", "source.json" },
    with("cosmic", "SHA256SUMS", "source.json", "notes.md"),
    with("cosmic", "cosmic", "source.json"), with("cosmic", "SHA256SUMS", "notes.md"),
    { "cosmic", "SHA256SUMS", "source.json", "cosmic-linux-x86_64", "cosmic-linux-x86_64", "cosmic-macos-arm64" } }
  for _, bad in ipairs(incomplete) do
    assert(not Prerelease.complete_assets(bad), table.concat(bad, ","))
  end
  for _, name in ipairs(with("cosmic", "SHA256SUMS", "source.json")) do
    assert(Prerelease.known_asset(name), name)
  end
  assert(not Prerelease.known_asset("notes.md") and not Prerelease.known_asset("cosmic.exe") and
      not Prerelease.known_asset("cosmic-linux-riscv64"))
end

local function test_host_line()
  local digest = string.rep("0123456789abcdef", 4)
  local got = assert(Prerelease.host_line(digest .. "  cosmic-macos-arm64\n"))
  assert(got.digest == digest and got.name == "cosmic-macos-arm64")
  for _, bad in ipairs({ digest .. "  cosmic\n", digest .. "  cosmic-linux-riscv64\n", digest:upper() ..
        "  cosmic-linux-x86_64\n", digest .. " cosmic-linux-x86_64\n", digest .. "  cosmic-linux-x86_64\nmore\n", "" }) do
    assert(Prerelease.host_line(bad) == nil, bad)
  end
end

local function json(value: any): string return (assert(Json.encode_any(value))) end

--- A page of the releases list, as JSON: the `items`, each already JSON.
local function array_of(items: {string}): string return "[" .. table.concat(items, ",") .. "]" end

--- A release of the list as JSON.
local function release(id: integer, name: string, draft: boolean, published_at?: string): string
  local at = if published_at ~= nil then ',"published_at":' .. json(published_at) else "" end
  return '{"id":' .. tostring(id) .. ',"tag_name":' .. json(name) .. ',"draft":' .. tostring(draft) .. at .. "}"
end

local function test_draft_ids_reads_a_page_and_says_where_the_drafts_end()
  local full: mut {string} = {}
  for i = 1, 98 do
    full[#full + 1] = release(10 + i, "next-x" .. tostring(i), true)
  end
  full[#full + 1] = release(2, tag, true)
  full[#full + 1] = release(3, tag, true)
  local found = Prerelease.draft_ids(array_of(full), tag)
  local ids, ends = found.ids, found.ends
  assert(#ids == 2 and ids[1] == 2 and ids[2] == 3 and not ends, "a full page of drafts goes on")
  local drafts_then: mut {string} = {}
  for i = 1, 99 do
    drafts_then[#drafts_then + 1] = release(10 + i, "next-x" .. tostring(i), true)
  end
  drafts_then[#drafts_then + 1] = release(5, tag, false)
  local mixed = Prerelease.draft_ids(array_of(drafts_then), tag)
  assert(#mixed.ids == 0 and mixed.ends, "a published release, never counted, ends the drafts on a full page")
  refused("draft next-z after a published release", function()
    Prerelease.draft_ids(array_of({ release(5, tag, false), release(6, "next-z", true) }), tag)
  end)
  local short = Prerelease.draft_ids(array_of({ release(6, "next-y", true) }), tag)
  assert(short.ends, "a page short of 100 ends the list")
  refused("no array", function() Prerelease.draft_ids('{"id":1}', tag) end)
  refused("is no object", function() Prerelease.draft_ids("[7]", tag) end)
  refused("has no draft flag", function()
    Prerelease.draft_ids(array_of({ '{"tag_name":' .. json(tag) .. "}" }), tag)
  end)
  refused("has no id", function()
    Prerelease.draft_ids(array_of({ '{"tag_name":' .. json(tag) .. ',"draft":true}' }), tag)
  end)
end

--- `bytes`, a tool, without the row that names the checkout it was built in: the bytes the lanes agree on.
local function without_row(dir: string, bytes: string): string
  assert(Fs.mkdirs(dir))
  return ArtifactRow.with(bytes, dir .. "/without.db", nil)
end

--- The system of each lane's host program.
local lane_systems <const>: {string:string} = { ["alpine-x86_64"] = "linux-x86_64", ["linux-aarch64"] = "linux-aarch64",
  ["linux-x86_64"] = "linux-x86_64", ["macos-aarch64"] = "macos-arm64" }

--- The bytes standing in for the host program of `system` packed from `released`: its head marked with the system,
--- and its database, digest and host trailer. Stage reads them as data alone.
local function host_bytes(system: string, released: string): string
  local mark = "host program of " .. system
  local body = mark .. released:sub(#mark + 1, -81)
  return body .. Hash.sha256(body) .. "CosmicH1" .. released:sub(-40)
end

--- The tool the lanes agree on, of the products under `p`: linux-x86_64's without its checkout row.
local function released_of(p: string): string
  return without_row(p .. "/released", read(p .. "/portable-product-linux-x86_64/cosmic"))
end

--- Writes `bytes` as the host program `lane` wrote and ran into `product`, with its manifest.
local function write_host(product: string, lane: string, bytes: string)
  local name = "cosmic-" .. assert(lane_systems[lane])
  write(product .. "/" .. name, bytes)
  write(product .. "/executed-host.sha256", Hash.hex_sha256(bytes) .. "  " .. name .. "\n")
end

--- Four lanes' products under `products`, each holding `bytes` as built in the checkout of its own runner, and
--- attesting the bytes without that row, and its system's host program.
local function products(dir: string, bytes: string): string
  local released = without_row(dir, bytes)
  for _, lane in ipairs(Prerelease.lanes()) do
    local product = dir .. "/portable-product-" .. lane
    assert(Fs.mkdirs(product))
    local built = ArtifactRow.with(bytes, product .. "/lane.db", "/runners/" .. lane .. "/work/cosmic")
    write(product .. "/cosmic", built)
    write(product .. "/executed-cosmic.sha256", Hash.hex_sha256(released) .. "  cosmic\n")
    write_host(product, lane, host_bytes(assert(lane_systems[lane]), released))
  end
  return dir
end

--- The tool CI built, as the lanes ran it: built in a runner's checkout.
local runner_checkout <const> = "/home/runner/work/cosmic/cosmic"

local function product_of(tmp: string): string
  assert(Fs.mkdirs(tmp))
  return Fixture.synthetic(tmp .. "/product.db", runner_checkout)
end

local function stage_context(tmp: string, name?: string): Prerelease.Stage
  return { products = products(tmp .. "/products", product_of(tmp)),
    release = tmp .. "/release", name = name or tag, commit = commit, run_url = run_prefix .. "7", smoke = function(_: string)
    end }
end

local function test_stage_writes_the_release(tmp: string)
  local s = stage_context(tmp)
  Prerelease.stage(s)
  local released = read(s.release .. "/cosmic")
  local digest = Hash.hex_sha256(released)
  local hosts: mut {string:string} = {}
  for _, system in ipairs({ "linux-aarch64", "linux-x86_64", "macos-arm64" }) do
    assert(read(s.release .. "/cosmic-" .. system) == host_bytes(system, released), system)
    hosts["cosmic-" .. system] = Hash.hex_sha256(host_bytes(system, released))
  end
  assert(read(s.release .. "/SHA256SUMS") == Prerelease.sums(digest, hosts))
  assert(read(s.release .. "/SHA256SUMS"):sub(1, 73) == digest .. "  cosmic\n")
  assert(read(s.release .. "/source.json") == Prerelease.source_json(commit, digest, s.run_url))
  assert(read(s.release .. "/notes.md") == Prerelease.notes(commit, digest, s.run_url))
  assert(#assert(Fs.list(s.release)) == 7)
end

--- A release is built from no checkout: a project in a checkout of the path CI built in, a runner's, must not be
--- taken for cosmic's own tree by it. What the lanes ran is the release but for that row and the one that names it.
local function test_stage_releases_a_tool_built_from_no_checkout(tmp: string)
  local s = stage_context(tmp)
  local ran: mut {string} = {}
  s.smoke = function(path: string)
    local bytes = read(path)
    ran[#ran + 1] = bytes
  end
  local linux = s.products .. "/portable-product-linux-x86_64/cosmic"
  local macos = s.products .. "/portable-product-macos-aarch64/cosmic"
  -- The lanes' tools differ in the checkout each was built in, as runners' do, and the stage still agrees on them.
  assert(Fixture.meta(linux, tmp .. "/lane.db")["built_from"] ~= Fixture.meta(macos, tmp .. "/lane.db")["built_from"])
  assert(read(linux) ~= read(macos))
  Prerelease.stage(s)
  local meta = Fixture.meta(s.release .. "/cosmic", tmp .. "/release.db")
  assert(meta["built_from"] == nil and meta["boot_hash"] == "kept", "the release records a checkout")
  assert(meta["released_as"] == tag, "the release does not name itself")
  for _, lane in ipairs({ linux, macos }) do
    assert(read(s.release .. "/cosmic") == ArtifactRow.with(read(lane), tmp .. "/again.db", nil, tag))
  end
  assert(#ran == 1 and ran[1] == read(s.release .. "/cosmic"), "the released tool was not run once, as released")
end

local function test_stage_refuses_a_name_of_another_commit(tmp: string)
  for i, name in ipairs({ commit, "20261018-" .. string.rep("d", 40), "2026-10-18-" .. commit, tag .. "x" }) do
    local s = stage_context(tmp .. "/case-" .. tostring(i), name)
    refused("RELEASE_NAME is not", function() Prerelease.stage(s) end)
    assert(not exists(s.release), name .. ": staged anyway")
  end
end

local function test_stage_refuses_what_the_lanes_disagree_on(tmp: string)
  local cases: {string: function(string)} = {
    ["found 3"] = function(p: string)
      assert(Fs.remove_tree(p .. "/portable-product-macos-aarch64"))
    end,
    ["found 5"] = function(p: string) assert(Fs.mkdirs(p .. "/portable-product-windows-x86_64")) end,
    ["expected portable-product-linux-x86_64"] = function(p: string)
      assert(Fs.rename(p .. "/portable-product-linux-x86_64", p .. "/elsewhere"))
      assert(Fs.symlink(p .. "/elsewhere", p .. "/portable-product-linux-x86_64"))
      assert(Fs.mkdirs(p .. "/portable-product-other"))
    end,
    ["no file executed-cosmic.sha256"] = function(p: string)
      local manifest = p .. "/portable-product-linux-aarch64/executed-cosmic.sha256"
      assert(Fs.remove(manifest))
      assert(Fs.mkdirs(manifest))
    end,
    ["not `<sha256>  cosmic`"] = function(p: string)
      local manifest = p .. "/portable-product-alpine-x86_64/executed-cosmic.sha256"
      write(manifest, read(manifest):upper())
    end,
    ["not the bytes it executed"] = function(p: string)
      write(p .. "/portable-product-macos-aarch64/cosmic", Fixture.synthetic(p .. "/other.db", "/x", "other"))
    end,
    ["differs from linux-x86_64's"] = function(p: string)
      local product = p .. "/portable-product-linux-aarch64"
      local other = Fixture.synthetic(p .. "/other.db", "/x", "other")
      write(product .. "/cosmic", other)
      write(product .. "/executed-cosmic.sha256", Hash.hex_sha256(without_row(p, other)) .. "  cosmic\n")
    end,
    ["no file executed-host.sha256"] = function(p: string)
      assert(Fs.remove(p .. "/portable-product-macos-aarch64/executed-host.sha256"))
    end,
    ["not `<sha256>  cosmic-<system>`"] = function(p: string)
      write(p .. "/portable-product-linux-aarch64/executed-host.sha256", string.rep("0", 64) .. "  cosmic\n")
    end,
    ["not its own system's"] = function(p: string)
      write_host(p .. "/portable-product-linux-aarch64", "linux-x86_64", host_bytes("linux-x86_64", released_of(p)))
    end,
    ["no file cosmic-macos-arm64"] = function(p: string)
      assert(Fs.remove(p .. "/portable-product-macos-aarch64/cosmic-macos-arm64"))
    end,
    ["cosmic-linux-aarch64 is not the bytes it executed"] = function(p: string)
      write(p .. "/portable-product-linux-aarch64/cosmic-linux-aarch64", "other")
    end,
    ["cosmic-linux-x86_64 differs from another lane's"] = function(p: string)
      write_host(p .. "/portable-product-alpine-x86_64", "alpine-x86_64", host_bytes("alpine", released_of(p)))
    end,
    ["cosmic-macos-arm64 is no host program of the tool the lanes ran"] = function(p: string)
      -- The portable tool itself, under a host program's name.
      write_host(p .. "/portable-product-macos-aarch64", "macos-aarch64", released_of(p))
    end,
  }
  local n = 0
  for expected, spoil in pairs(cases) do
    n = n + 1
    local dir = tmp .. "/case-" .. tostring(n)
    local s = stage_context(dir)
    spoil(s.products)
    refused(expected, function() Prerelease.stage(s) end)
    assert(not exists(s.release), expected .. ": staged anyway")
  end
end

--- A release of the fake repository.
local record Asset
  name: string
  id: integer
  data: string
  -- "uploaded" where nil; "starter" is what an upload cut off leaves.
  mut state?: string
end
local record Release
  id: integer
  mut tag: string
  mut draft: boolean
  mut prerelease: boolean
  assets: mut {Asset}
  title: string
  notes: string
  --- The commit publishing the release makes its tag at, where the tag
  --- is missing.
  mut target?: string
  --- When it was published, which the releases list says where set.
  published_at?: string
end

--- A repository standing in for GitHub's, whose tables a client's `send`
--- and `fetch` read, and a release staged for it. `fail` holds the
--- faults to inject: ref (the tag probe gets 500), ref-transport (it
--- gets no response), transport (no request gets one), create-ref (the
--- POST of a tag is refused 403 with this message, or GitHub's to a
--- GITHUB_TOKEN when empty) and edit-draft (the PATCH leaves the draft
--- flag).
local record Repo
  client: GithubApi.Client
  release: string
  mut temp: string
  tags: mut {string:string}
  annotated: mut {string:string}
  tag_objects: mut {string:string}
  branches: mut {string:string}
  releases: mut {Release}
  mut assets: integer
  mut compare: {string}
  --- How the commit compares with each other commit named here
  --- (`compare/<other>...<commit>`): "ahead", "behind" or "diverged".
  statuses: mut {string:string}
  --- The committer date the API sends for the commit.
  mut committed: string
  fail: mut {string:string}
  --- Each request as "METHOD path" ("UPLOAD name" for an upload).
  log: mut {string}
  --- The content type each uploaded asset came with.
  uploaded: mut {string:string}
end

local day_committed <const> = "2026-10-18T23:59:59Z"
local api <const> = "https://api.test/"
local uploads <const> = "https://uploads.test/"
local blob <const> = "https://blob.test/"

--- The object a ref or an annotated tag names.
local record GitObjectJson
  sha: string
  type: string
end

--- What a request of the publish may send as its JSON body: a field of any.
local record RequestBody
  ref?: any
  sha?: any
  tag_name?: any
  name?: any
  body?: any
  draft?: any
  prerelease?: any
end
local REQUEST_BODY <const> = Shape.record_of("RequestBody")

local function reply(status: integer, body: string, headers?: {string:string}): GithubApi.Reply
  return { status = status, headers = headers or {}, body = body }
end

--- GitHub's error body.
local function said(message: string): string return json({ message = message }) end

local function not_found(): GithubApi.Reply
  return reply(404, said("Not Found"))
end

local function release_json(rel: Release): string
  local assets: mut {string} = {}
  for _, asset in ipairs(rel.assets) do
    assets[#assets + 1] = '{"name":' .. json(asset.name) .. ',"id":' .. tostring(asset.id) ..
      ',"size":' .. tostring(#asset.data) .. ',"state":' .. json(asset.state or "uploaded") .. '}'
  end
  return '{"id":' .. tostring(rel.id) .. ',"tag_name":' .. json(rel.tag) .. ',"draft":' .. tostring(rel.draft) ..
    ',"prerelease":' .. tostring(rel.prerelease) .. ',"assets":' .. array_of(assets) ..
    ',"upload_url":' .. json(uploads .. "repos/" .. repository .. "/releases/" .. tostring(rel.id) ..
        "/assets{?name,label}") .. "}"
end

local function release_by(r: Repo, id: string): Release?
  for _, rel in ipairs(r.releases) do
    if tostring(rel.id) == id then return rel end
  end
  return nil
end

local function asset_by(r: Repo, id: string): Asset?
  for _, rel in ipairs(r.releases) do
    for _, asset in ipairs(rel.assets) do
      if tostring(asset.id) == id then return asset end
    end
  end
  return nil
end

local function serve_upload(r: Repo, request: GithubApi.Request): GithubApi.Reply
  assert(request.method == "POST" and request.upload == true, "an upload is not flagged")
  local id, name = request.url:match("^" .. uploads:gsub("%p", "%%%0") ..
      "repos/owner/repo/releases/(%d+)/assets%?name=([^&]+)$")
  local rel = id and release_by(r, id)
  if rel == nil or name == nil then return not_found() end
  r.log[#r.log + 1] = "UPLOAD " .. name
  for _, asset in ipairs(rel.assets) do
    if asset.name == name then
      return reply(422, '{"message":"Validation Failed","errors":[{"code":"already_exists","field":"name"}]}')
    end
  end
  r.assets = r.assets + 1
  local expected: {string:string} = { ["source.json"] = "application/json",
    SHA256SUMS = "text/plain", cosmic = "application/octet-stream",
    ["cosmic-linux-aarch64"] = "application/octet-stream", ["cosmic-linux-x86_64"] = "application/octet-stream",
    ["cosmic-macos-arm64"] = "application/octet-stream" }
  local content_type = request.headers["Content-Type"]
  local wanted_type = expected[name]
  if name == "vendor-libs.pin" then
    wanted_type = "text/plain"
  elseif name:match("^vendor%-libs%-[%w_%-]+%.tar%.zst$") then
    wanted_type = "application/octet-stream"
  end
  assert(content_type == wanted_type, name .. " is uploaded as " .. tostring(content_type))
  if content_type ~= nil then r.uploaded[name] = content_type end
  table.insert(rel.assets, { name = name, id = r.assets, data = assert(request.body) })
  return reply(201, '{"id":' .. tostring(r.assets) .. ',"name":' .. json(name) .. ',"state":"uploaded"}')
end

local function serve_page(r: Repo, rest: string): GithubApi.Reply
  -- Pages of 100, drafts first, as GitHub lists them.
  local page = assert(math.tointeger(tonumber(rest:match("&page=(%d+)$") or "1")))
  local ordered: mut {Release} = {}
  for _, rel in ipairs(r.releases) do
    if rel.draft then ordered[#ordered + 1] = rel end
  end
  for _, rel in ipairs(r.releases) do
    if not rel.draft then ordered[#ordered + 1] = rel end
  end
  local list: mut {string} = {}
  local last = page * 100
  if last > #ordered then last = #ordered end
  for i = (page - 1) * 100 + 1, last do
    local rel = assert(ordered[math.tointeger(i) or 0])
    list[#list + 1] = release(rel.id, rel.tag, rel.draft, rel.published_at)
  end
  return reply(200, array_of(list))
end

local function serve(r: Repo, request: GithubApi.Request): GithubApi.Reply?, string
  if r.fail["transport"] then return nil, "connection refused" end
  assert(request.headers["Authorization"] == nil, "the fake adds the token itself")
  if request.url:sub(1, #uploads) == uploads then return serve_upload(r, request), "" end
  assert(request.url:sub(1, #api) == api, "a request to " .. request.url)
  local path = request.url:sub(#api + 1)
  local method = request.method
  r.log[#r.log + 1] = method .. " " .. path
  local body: RequestBody = {}
  local request_body = request.body
  if request_body then
    assert(request.headers["Content-Type"] == "application/json", "a JSON body is not typed")
    body = assert(REQUEST_BODY:decode_into(request_body))
  end
  if path == "repos/" .. repository then
    return reply(200, json({ full_name = repository, default_branch = "main" })), ""
  end
  local prefix = "repos/" .. repository .. "/"
  assert(path:sub(1, #prefix) == prefix, "an unexpected path " .. path)
  local rest = path:sub(#prefix + 1)
  if (rest:match("^releases%?per_page=100") and method == "GET") == true then
    return serve_page(r, rest), ""
  end
  if (rest == "commits/" .. commit and method == "GET") == true then
    if r.fail["commit"] then return reply(500, said("Server Error")), "" end
    return reply(200, '{"sha":' .. json(commit) .. ',"commit":{"committer":{"date":' .. json(r.committed) ..
        "}}}"), ""
  end
  if (rest:match("^commits/%x+$") and method == "GET") == true then
    return reply(422, said("No commit found for SHA: " .. rest:sub(#"commits/" + 1))), ""
  end
  local by_tag = rest:match("^releases/tags/(.+)$")
  if by_tag ~= nil and method == "GET" then
    if r.fail["by-tag"] then return reply(500, said("Server Error")), "" end
    -- The get-by-tag endpoint finds a published release alone.
    for _, rel in ipairs(r.releases) do
      if rel.tag == by_tag and not rel.draft then return reply(200, release_json(rel)), "" end
    end
    return not_found(), ""
  end
  local probed = rest:match("^git/ref/tags/(.+)$")
  if (probed and method == "GET") == true then
    if r.fail["ref-transport"] then return nil, "connection reset" end
    if r.fail["ref"] then return reply(500, said("Server Error")), "" end
    local sha = r.tags[assert(probed)]
    local lagging = math.tointeger(tonumber(r.fail["lagging"] or "0")) or 0
    if lagging > 0 then
      r.fail["lagging"] = tostring(lagging - 1)
      return not_found(), ""
    end
    if sha == nil then return not_found(), "" end
    -- A ref that has come through may 404 again on the next read: a
    -- "flap" makes the read after this one do so.
    if r.fail["flap"] then
      r.fail["flap"] = nil
      r.fail["lagging"] = "1"
    end
    local object: GitObjectJson = { sha = sha, type = "commit" }
    local annotated = r.annotated[assert(probed)]
    if annotated ~= nil then
      object = { sha = annotated, type = "tag" }
    end
    return reply(200, '{"ref":' .. json("refs/tags/" .. assert(probed)) .. ',"object":' .. json(object) .. "}"), ""
  end
  local tag_object = rest:match("^git/tags/(.+)$")
  if (tag_object and method == "GET") == true then
    local tagged = r.tag_objects[assert(tag_object)]
    if tagged == nil then return not_found(), "" end
    local object: GitObjectJson = { sha = tagged, type = "commit" }
    return reply(200, '{"sha":' .. json(tag_object) .. ',"object":' .. json(object) .. "}"), ""
  end
  local other = rest:match("^compare/(%x+)%.%.%." .. commit .. "%?per_page=1$")
  if other ~= nil and method == "GET" then
    local status = r.statuses[other]
    if status == nil then return not_found(), "" end
    return reply(200, json({ status = status })), ""
  end
  if (rest:match("^compare/%x+%.%.%.refs/heads/main$") and method == "GET") == true then
    local files: mut {string} = {}
    for _, name in ipairs(r.compare) do
      files[#files + 1] = json({ filename = name })
    end
    return reply(200, '{"status":"ahead","files":' .. array_of(files) .. "}"), ""
  end
  if rest == "git/refs" and method == "POST" then
    local ref, sha = body.ref, body.sha
    assert(ref is string and sha is string, "no ref or sha")
    local made = assert(ref:match("^refs/tags/(.+)$"))
    local message = r.fail["create-ref"]
    if message then
      local why = message
      if why == "" then why = "Resource not accessible by integration" end
      return reply(403, said(why)), ""
    end
    if r.tags[made] then return reply(422, said("Reference already exists")), "" end
    r.tags[made] = sha
    -- A read of the new ref may 404 for a moment: "lag" reads of it do.
    r.fail["lagging"] = r.fail["lag"] or "0"
    return reply(201, '{"ref":' .. json(ref) .. ',"object":' .. json({ sha = sha }) .. "}"), ""
  end
  if rest == "releases" and method == "POST" then
    local name = body.tag_name
    assert(name is string and body.name == name, "a release is named for its tag")
    assert(body.draft == true and body.prerelease == true, "a release is a draft prerelease")
    -- A tag the draft names is made already, as the flow verifies it.
    if r.tags[name] == nil then return reply(422, said("Validation Failed")), "" end
    local rel: Release = { id = #r.releases + 1, tag = name, draft = true, prerelease = true,
      assets = {}, title = name, notes = tostring(body.body) }
    r.releases[#r.releases + 1] = rel
    return reply(201, release_json(rel)), ""
  end
  local id = rest:match("^releases/(%d+)$")
  local rel = id and release_by(r, id)
  if (id and method == "GET") == true then
    if rel == nil then return not_found(), "" end
    return reply(200, release_json(rel)), ""
  end
  if (id and method == "PATCH") == true then
    if rel == nil then return not_found(), "" end
    assert(body.draft == false and body.prerelease == true and body.ref == nil and body.sha == nil and
        body.tag_name == nil and body.name == nil and body.body == nil,
      "the edit is not exactly draft=false, prerelease=true")
    if not r.fail["edit-draft"] then
      rel.draft = false
      local target = rel.target
      -- Publishing a draft whose tag is missing makes the tag, at the
      -- draft's target.
      if r.tags[rel.tag] == nil and target ~= nil then r.tags[rel.tag] = target end
    end
    rel.prerelease = true
    return reply(200, release_json(rel)), ""
  end
  local asset_id = rest:match("^releases/assets/(%d+)$")
  if (asset_id and method == "GET") == true then
    assert(request.headers["Accept"] == "application/octet-stream", "an asset is asked for as bytes")
    if asset_by(r, assert(asset_id)) == nil then return not_found(), "" end
    return reply(302, "", { location = blob .. assert(asset_id) }), ""
  end
  if (asset_id and method == "DELETE") == true then
    for _, held in ipairs(r.releases) do
      for i, asset in ipairs(held.assets) do
        if tostring(asset.id) == asset_id then
          table.remove(held.assets, i)
          return reply(204, ""), ""
        end
      end
    end
    return not_found(), ""
  end
  error("an unexpected request " .. method .. " " .. path)
end

--- A staged release and a fake repository for it. The client is the live
--- one with its transport replaced, so its upload origin is the real
--- derivation's.
local function repo(tmp: string, name?: string): Repo
  local s = stage_context(tmp, name)
  s.products = products(tmp .. "/staged-products", product_of(tmp))
  Prerelease.stage(s)
  local client = assert(GithubApi.live({ GH_TOKEN = "fake-token", GITHUB_API_URL = "https://api.test" }))
  local r: Repo = { client = client, release = s.release, temp = tmp .. "/runner",
    tags = {}, annotated = {}, tag_objects = {}, branches = {}, releases = {}, assets = 100,
    compare = {}, statuses = {}, committed = day_committed, fail = {}, log = {}, uploaded = {} }
  client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
    return serve(r, request)
  end
  client.fetch = function(url: string, to: string): boolean, string
    assert(url:sub(1, #blob) == blob, "a download from " .. url)
    local asset = asset_by(r, url:sub(#blob + 1))
    if asset == nil then return false, "HTTP 404" end
    local wrote, written_why = Fs.write(to, asset.data)
    if not wrote then return false, tostring(written_why) end
    return true, ""
  end
  assert(Fs.mkdirs(r.temp))
  return r
end

--- Each wait a publish made, in nanoseconds.
local waits: mut {integer} = {}

local function publisher(r: Repo): Prerelease.Publish
  return { client = r.client, repository = repository, release = r.release, commit = commit,
    run_prefix = run_prefix, temp = r.temp, wait = function(ns: integer) waits[#waits + 1] = ns end }
end

local function publish(r: Repo): string
  return Prerelease.publish(publisher(r))
end

--- A release of the tag in the fake repository, with these assets.
local function seed(r: Repo, draft: boolean, assets: {string:string}): Release
  r.tags[tag] = commit
  local rel: Release = { id = #r.releases + 1, tag = tag, draft = draft, prerelease = true,
    assets = {}, title = tag, notes = "" }
  for _, name in ipairs(Prerelease.assets()) do
    if assets[name] then
      r.assets = r.assets + 1
      table.insert(rel.assets, { name = name, id = r.assets, data = assert(assets[name]) })
    end
  end
  for name, data in pairs(assets) do
    if not Prerelease.known_asset(name) then
      r.assets = r.assets + 1
      rel.assets[#rel.assets + 1] = { name = name, id = r.assets, data = data }
    end
  end
  r.releases[#r.releases + 1] = rel
  return rel
end

local function staged(r: Repo): {string:string}
  local assets: mut {string:string} = {}
  for _, name in ipairs(Prerelease.assets()) do
    assets[name] = read(r.release .. "/" .. name)
  end
  return assets
end

--- How many requests of the log begin with `prefix`.
local function count(r: Repo, prefix: string): integer
  local n = 0
  for _, line in ipairs(r.log) do
    if line:sub(1, #prefix) == prefix then n = n + 1 end
  end
  return n
end

local function logged(r: Repo): string return table.concat(r.log, "\n") end

--- The tag is the UTC day of the commit's committer date, then the
--- commit, so a rerun gives the same tag.
local function test_commit_day_is_the_utc_date_of_the_committer_date()
  assert(Prerelease.commit_day("2026-10-18T23:59:59Z") == "20261018")
  assert(Prerelease.commit_day("2026-01-02T00:00:00Z") == "20260102")
  for _, bad in ipairs({ "", "2026-10-18", "2026-10-18T23:59:59+02:00", "2026-10-18T23:59:59.5Z",
      "26-10-18T23:59:59Z", "2026-10-18T23:59:59Z\n" }) do
    refused("no UTC time", function() Prerelease.commit_day(bad) end)
  end
end

local function test_publish_tags_the_commit_by_its_committer_date(tmp: string)
  local made = "20261019-" .. commit
  local r = repo(tmp, made)
  r.committed = "2026-10-19T00:00:00Z"
  assert(publish(r) == "prerelease published and verified: " .. made)
  assert(r.tags[made] == commit and r.tags[tag] == nil)
  for _, rel in ipairs(r.releases) do
    assert(rel.tag == made and not rel.tag:find("^next%-"))
  end
  -- The day is the commit's, not the run's: the same commit gives the same tag.
  r.temp = tmp .. "/rerun"
  assert(Fs.mkdirs(r.temp))
  assert(publish(r) == "prerelease already published and verified: " .. made)
  assert(#r.releases == 1)
end

local function test_publish_refuses_a_commit_the_api_gives_no_date(tmp: string)
  local r = repo(tmp)
  r.fail["commit"] = "1"
  refused("commits/" .. commit, function() publish(r) end)
  assert(#r.releases == 0 and next(r.tags) == nil)
  r.fail["commit"] = nil
  r.committed = "yesterday"
  refused("no UTC time", function() publish(r) end)
  assert(#r.releases == 0 and next(r.tags) == nil)
end

local function test_publish_creates_tag_and_release(tmp: string)
  local r = repo(tmp)
  -- Other commits' releases, two pages of them: the published ones end
  -- the drafts on the first, so the second is never asked for.
  for id = 1, 150 do
    table.insert(r.releases, { id = id, tag = string.format("next-%040x", id), draft = false,
      prerelease = true, assets = {}, title = "", notes = "" })
  end
  assert(publish(r) == "prerelease published and verified: " .. tag)
  assert(r.tags[tag] == commit)
  assert(#r.releases == 151)
  local rel = r.releases[151]
  assert(not assert(rel).draft and assert(rel).prerelease and #assert(rel).assets == #Prerelease.assets())
  local data = staged(r)
  for _, asset in ipairs(assert(rel).assets) do
    assert(asset.data == data[asset.name], asset.name)
  end
  assert(rel.notes == read(r.release .. "/notes.md"))
  assert(rel.title == tag)
  local log = logged(r)
  assert(count(r, "POST repos/owner/repo/releases") == 1 and count(r, "UPLOAD ") == 6, log)
  assert(count(r, "POST repos/owner/repo/git/refs") == 1, log)
  assert(r.uploaded["source.json"] == "application/json" and
      r.uploaded["SHA256SUMS"] == "text/plain" and
      r.uploaded["cosmic"] == "application/octet-stream")
  assert(count(r, "GET repos/owner/repo/releases?per_page=100&page=2") == 0, log)
  assert(count(r, "GET repos/owner/repo/releases/tags/" .. tag) == 1, log)
end

--- A draft past the first page of drafts is found: a page of nothing but
--- drafts leads to the next, and the publish resumes it rather than make
--- another.
local function test_publish_finds_a_draft_past_a_page_of_drafts(tmp: string)
  local r = repo(tmp)
  for id = 1, 100 do
    table.insert(r.releases, { id = id, tag = string.format("next-%040x", id), draft = true,
      prerelease = true, assets = {}, title = "", notes = "", target = nil })
  end
  seed(r, true, {})
  assert(publish(r) == "prerelease published and verified: " .. tag)
  assert(#r.releases == 101, "no second release was made")
  assert(not assert(r.releases[101]).draft)
  assert(count(r, "GET repos/owner/repo/releases?per_page=100&page=2") == 1, logged(r))
end

--- The staged tool says which release it is, so one staged under another name is not published.
local function test_publish_refuses_a_tool_that_names_another_release(tmp: string)
  local r = repo(tmp)
  r.committed = "2026-10-19T00:00:00Z"
  refused("names its release " .. tag .. ", not 20261019-", function() publish(r) end)
  assert(#r.releases == 0 and count(r, "POST") == 0, logged(r))
end

--- Each host program carries the name too, so one staged under another name, or without one, is not published.
local function test_publish_refuses_a_host_program_that_does_not_name_the_release(tmp: string)
  local r = repo(tmp)
  local host = r.release .. "/cosmic-macos-arm64"
  assert(ArtifactRow.meta(read(host), tmp .. "/host.db")["released_as"] == tag, "stage left a host program unnamed")
  write(host, ArtifactRow.with(host_bytes("macos-arm64", read(r.release .. "/cosmic")), tmp .. "/host.db", nil, "other"))
  refused("the staged cosmic-macos-arm64 names its release other, not " .. tag, function()
    publish(r)
  end)
  write(host, host_bytes("macos-arm64", product_of(tmp .. "/unnamed")))
  refused("the staged cosmic-macos-arm64 names its release nil, not " .. tag, function()
    publish(r)
  end)
  assert(#r.releases == 0 and count(r, "POST") == 0, logged(r))
end

--- Ten pages of nothing but drafts are all the list serves: the publish
--- refuses rather than ask for an eleventh.
local function test_publish_refuses_a_list_of_only_drafts(tmp: string)
  local r = repo(tmp)
  for id = 1, 1000 do
    table.insert(r.releases, { id = id, tag = string.format("next-%040x", id), draft = true,
      prerelease = true, assets = {}, title = "", notes = "", target = nil })
  end
  refused("first 1000 are all drafts", function() publish(r) end)
  assert(count(r, "GET repos/owner/repo/releases?per_page=100&page=11") == 0, logged(r))
end

local function test_publish_resumes_a_draft_uploading_only_what_is_missing(tmp: string)
  local r = repo(tmp)
  local released = read(r.release .. "/cosmic")
  local digest = Hash.hex_sha256(released)
  -- The draft's source.json names the earlier run that uploaded it.
  local earlier = Prerelease.source_json(commit, digest, run_prefix .. "3")
  local rel = seed(r, true, { cosmic = released, ["source.json"] = earlier })
  assert(publish(r) == "prerelease published and verified: " .. tag)
  assert(count(r, "UPLOAD ") == 4 and count(r, "UPLOAD cosmic-") == 3, logged(r))
  assert(logged(r):find("UPLOAD SHA256SUMS", 1, true))
  assert(count(r, "POST") == 0)
  assert(not rel.draft)
  local data: mut {string:string} = {}
  for _, asset in ipairs(rel.assets) do
    data[asset.name] = asset.data
  end
  assert(data["source.json"] == earlier)
  assert(data["cosmic"] == released)
  assert(data["SHA256SUMS"] == read(r.release .. "/SHA256SUMS"))
end

--- A run that died mid-upload left an asset that is not "uploaded": it is
--- deleted and uploaded again, not downloaded and compared.
local function test_publish_deletes_and_uploads_again_a_half_uploaded_asset(tmp: string)
  local r = repo(tmp)
  local rel = seed(r, true, { cosmic = read(r.release .. "/cosmic"), SHA256SUMS = "cut off" })
  local half = assert(rel.assets[2])
  assert(half.name == "SHA256SUMS")
  half.state = "starter"
  r.assets = r.assets + 1
  table.insert(rel.assets, { name = "source.json", id = r.assets, data = "", state = "open" })
  assert(publish(r) == "prerelease published and verified: " .. tag, logged(r))
  assert(count(r, "DELETE repos/owner/repo/releases/assets/") == 2, logged(r))
  assert(count(r, "DELETE repos/owner/repo/releases/assets/" .. tostring(half.id)) == 1, logged(r))
  assert(count(r, "UPLOAD SHA256SUMS") == 1 and count(r, "UPLOAD source.json") == 1 and
      count(r, "UPLOAD ") == 5 and count(r, "UPLOAD cosmic-") == 3, logged(r))
  assert(not rel.draft and #rel.assets == #Prerelease.assets(), logged(r))
end

local function test_publish_refuses_a_draft_holding_other_bytes(tmp: string)
  local r = repo(tmp)
  local rel = seed(r, true, { cosmic = "other bytes" })
  refused("differs from", function() publish(r) end)
  assert(count(r, "UPLOAD ") == 0 and count(r, "PATCH ") == 0, logged(r))
  assert(rel.draft)
end

local function test_publish_refuses_a_draft_holding_an_unknown_asset(tmp: string)
  local r = repo(tmp)
  seed(r, true, { cosmic = read(r.release .. "/cosmic"), ["notes.md"] = "notes" })
  refused("unexpected asset: notes.md", function() publish(r) end)
  assert(count(r, "UPLOAD ") == 0)
end

local function test_publish_verifies_an_identical_published_release(tmp: string)
  local r = repo(tmp)
  seed(r, false, staged(r))
  assert(publish(r) == "prerelease already published and verified: " .. tag)
  assert(count(r, "POST") == 0 and count(r, "UPLOAD ") == 0 and count(r, "PATCH ") == 0, logged(r))
  assert(count(r, "GET repos/owner/repo/releases/assets/") == #Prerelease.assets(), logged(r))
end

local function test_publish_refuses_a_published_release_that_differs(tmp: string)
  local r = repo(tmp)
  local assets = Maps.with(staged(r), { ["SHA256SUMS"] = string.rep("0", 64) .. "  cosmic\n" })
  seed(r, false, assets)
  refused("differs from", function() publish(r) end)
  local r2 = repo(tmp .. "/second")
  local short = Maps.without(staged(r2), { "source.json" })
  seed(r2, false, short)
  refused("holds 5 assets", function() publish(r2) end)
end

local function test_publish_refuses_a_tag_naming_another_commit(tmp: string)
  local r = repo(tmp)
  seed(r, false, staged(r))
  r.tags[tag] = string.rep("d", 40)
  refused("names another commit", function() publish(r) end)
end

local function test_publish_refuses_api_failures_other_than_404(tmp: string)
  -- ref-transport fails only the tag probe, with no response at all: the
  -- lookups by tag and of the list before it succeed, so the probe itself
  -- refuses. by-tag fails the lookup by tag with a 500, which must not
  -- read as no published release.
  local expected: {string:string} = { ref = "HTTP status 500",
    ["ref-transport"] = "connection reset", transport = "connection refused",
    ["by-tag"] = "releases/tags/" .. tag .. " failed (HTTP status 500)" }
  for _, failure in ipairs({ "ref", "ref-transport", "transport", "by-tag" }) do
    local r = repo(tmp .. "/" .. failure)
    r.fail[failure] = ""
    refused(assert(expected[failure]), function() publish(r) end)
    assert(next(r.tags) == nil and #r.releases == 0, failure)
    assert(count(r, "POST") == 0, logged(r))
  end
end

--- Where GitHub refuses a GITHUB_TOKEN the tag because the default
--- branch's workflows have moved past the commit, the publish skips with
--- a warning, making nothing, rather than failing main's run.
local function test_publish_skips_a_commit_the_default_branchs_workflows_moved_past(tmp: string)
  local r = repo(tmp)
  r.fail["create-ref"] = ""
  r.compare = { "internal/build/x.tl", ".github/workflows/ci.yml" }
  local line = publish(r)
  assert(line == "::warning::prerelease skipped: " .. tag .. ": GitHub refused the tag, " ..
      "the default branch's workflows having moved past it", line)
  assert(next(r.tags) == nil and #r.releases == 0)
  assert(count(r, "GET repos/owner/repo/compare/" .. commit .. "...refs/heads/main") == 1, logged(r))
  assert(count(r, "POST repos/owner/repo/releases") == 0, logged(r))
end

--- Another run, of a newer commit, may publish after `next` named this
--- run and before its publish: the publish checks again, last, and leaves its draft
--- unpublished where a release of the two newest days is newer; a newer
--- commit of its own still publishes.
local function test_publish_leaves_a_draft_a_newer_release_overtook(tmp: string)
  local newer = string.rep("d", 40)
  for _, status in ipairs({ "behind", "diverged", "ahead" }) do
    local r = repo(tmp .. "/" .. status)
    table.insert(r.releases, { id = 1, tag = "20991231-" .. newer, draft = false, prerelease = true,
      assets = {}, title = "", notes = "", published_at = "2099-12-31T00:00:00Z" })
    r.statuses[newer] = status
    local line = publish(r)
    assert(count(r, "GET repos/owner/repo/compare/" .. newer .. "..." .. commit .. "?per_page=1") == 1, logged(r))
    local made = assert(r.releases[2])
    if status == "ahead" then
      assert(line == "prerelease published and verified: " .. tag, line)
      assert(not made.draft, "the release is still a draft")
    else
      assert(line == "::warning::prerelease skipped: " .. tag .. " is left a draft: its commit is older than " ..
          "a newest release's, " .. newer .. " (it is " .. status .. " of it)", line)
      assert(made.draft and #made.assets == #Prerelease.assets(), "the release was published or left empty")
      assert(count(r, "PATCH ") == 0, logged(r))
    end
  end
end

--- A newest release whose commit the repository no longer holds does not
--- keep the publish from its un-draft, and is named.
local function test_publish_passes_over_a_release_whose_commit_is_gone(tmp: string)
  local lost = string.rep("d", 40)
  local r = repo(tmp)
  table.insert(r.releases, { id = 1, tag = "20991231-" .. lost, draft = false, prerelease = true,
    assets = {}, title = "", notes = "", published_at = "2099-12-31T00:00:00Z" })
  local line = publish(r)
  assert(line == "prerelease published and verified: " .. tag .. Prerelease.passed_over({ lost }), line)
  assert(line:find(lost, 1, true) ~= nil, line)
  assert(not assert(r.releases[2]).draft, "the release is still a draft")
end

--- The publish says `published` in its step's outputs only where it
--- published or verified the release: a skip hands attest nothing to sign.
local function test_publish_says_published_only_where_it_was(tmp: string)
  local newer = string.rep("d", 40)
  for _, status in ipairs({ "ahead", "behind" }) do
    local r = repo(tmp .. "/" .. status)
    table.insert(r.releases, { id = 1, tag = "20991231-" .. newer, draft = false, prerelease = true,
      assets = {}, title = "", notes = "", published_at = "2099-12-31T00:00:00Z" })
    r.statuses[newer] = status
    local out = tmp .. "/" .. status .. "/output"
    write(out, "")
    local code = -1
    assert(Env.with("GITHUB_OUTPUT", out, function()
      code = Prerelease.publish_command({}, publisher(r))
    end))
    assert(code == 0, status)
    local outputs = read(out)
    assert(outputs == (if status == "ahead" then "published=true\n" else "" end), status .. ": " .. outputs)
  end
end

--- A refusal the default branch's workflows do not explain -- the
--- token's permissions, a ruleset -- still fails the publish.
local function test_publish_refuses_a_forbidden_tag_the_workflows_do_not_explain(tmp: string)
  local r = repo(tmp)
  r.fail["create-ref"] = ""
  r.compare = { "internal/build/x.tl", ".github/scripts/y.sh" }
  refused("POST repos/owner/repo/git/refs ref=refs/tags/" .. tag .. " failed (HTTP status 403)",
    function() publish(r) end)
  assert(#r.releases == 0)
end

--- A 403 of another kind -- a secondary rate limit -- fails the publish
--- whatever the workflows, without asking the compare.
local function test_publish_refuses_another_forbidden_answer(tmp: string)
  local r = repo(tmp)
  r.fail["create-ref"] = "You have exceeded a secondary rate limit"
  r.compare = { ".github/workflows/ci.yml" }
  refused("failed (HTTP status 403)", function() publish(r) end)
  assert(count(r, "GET repos/owner/repo/compare/") == 0, logged(r))
end

--- A draft that is no prerelease is no draft `publish` made.
local function test_publish_refuses_a_draft_that_is_no_prerelease(tmp: string)
  local r = repo(tmp)
  seed(r, true, staged(r)).prerelease = false
  refused("is a draft and no prerelease", function() publish(r) end)
  assert(count(r, "UPLOAD ") == 0 and count(r, "PATCH ") == 0, logged(r))
end

--- A published release promote.yml made the latest is no prerelease, and
--- a re-run of its commit verifies it as it would a prerelease.
local function test_publish_verifies_a_promoted_release(tmp: string)
  local r = repo(tmp)
  seed(r, false, staged(r)).prerelease = false
  assert(publish(r) == "promoted release already published and verified: " .. tag)
  assert(count(r, "UPLOAD ") == 0 and count(r, "PATCH ") == 0, logged(r))
end

local function test_publish_refuses_a_draft_whose_source_names_another_digest(tmp: string)
  local r = repo(tmp)
  seed(r, true, { ["source.json"] =
      Prerelease.source_json(commit, string.rep("cd", 32), run_prefix .. "3") })
  refused("source.json names another digest", function() publish(r) end)
  assert(count(r, "UPLOAD ") == 0 and count(r, "PATCH ") == 0, logged(r))
end

local function test_publish_refuses_a_release_still_a_draft_after_edit(tmp: string)
  local r = repo(tmp)
  r.fail["edit-draft"] = ""
  refused("is still a draft", function() publish(r) end)
  assert(count(r, "PATCH ") == 1)
end

--- A branch named for the tag is no tag: a draft whose tag is missing is
--- refused before publishing it would make the tag at its own target.
local function test_publish_refuses_a_branch_named_for_the_tag(tmp: string)
  local r = repo(tmp)
  local rel = seed(r, true, staged(r))
  r.tags[tag] = nil
  r.branches[tag] = commit
  rel.target = commit
  refused("git/ref/tags/" .. tag .. " answered 404 (5 reads)", function() publish(r) end)
  assert(count(r, "PATCH ") == 0)
  assert(r.tags[tag] == nil)
  assert(rel.draft)
end

--- An annotated tag is peeled to the commit it tags.
local function test_publish_peels_an_annotated_tag(tmp: string)
  local r = repo(tmp)
  seed(r, false, staged(r))
  local object = string.rep("e", 40)
  r.annotated[tag] = object
  r.tag_objects[object] = commit
  assert(publish(r) == "prerelease already published and verified: " .. tag)
  assert(count(r, "GET repos/owner/repo/git/tags/" .. object) == 1)
  r.tag_objects[object] = string.rep("d", 40)
  refused("names another commit", function() publish(r) end)
end

local function test_publish_refuses_two_releases_for_the_tag(tmp: string)
  local r = repo(tmp)
  seed(r, false, staged(r))
  seed(r, true, {})
  refused("2 releases are tagged " .. tag, function() publish(r) end)
  -- The commit's date, the published one by its tag, the draft from the
  -- list's first page, and nothing else was asked.
  assert(#r.log == 3, logged(r))
end

--- A name the draft holds already is no upload: GitHub's 422 fails the
--- publish, naming it.
local function test_publish_fails_an_upload_the_release_refuses(tmp: string)
  local r = repo(tmp)
  local rel = seed(r, true, {})
  local send = r.client.send
  r.client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
    -- Another run uploads SHA256SUMS just before this one does, after the executables.
    if request.upload == true and request.url:find("name=SHA256SUMS", 1, true) ~= nil and
        #rel.assets == #Prerelease.hosts() + 1 then
      rel.assets[#rel.assets + 1] = { name = "SHA256SUMS", id = 999, data = "x" }
    end
    return send(request)
  end
  refused("HTTP 422: Validation Failed (the release holds an asset of that name)", function()
    publish(r)
  end)
  assert(rel.draft)
end

--- The command prerelease.yml runs exits 0 on a publish and again on
--- the verification of it, and a third run says the release is already
--- published.
local function test_the_publish_command_succeeds_through_a_fake_api(tmp: string)
  local r = repo(tmp)
  -- Each run has a temporary directory of its own, as a job does.
  local function run(n: integer, argv: {string}): integer
    local p = publisher(r)
    p.temp = tmp .. "/run-" .. tostring(n)
    assert(Fs.mkdirs(p.temp))
    return Prerelease.publish_command(argv, p)
  end
  assert(run(1, {}) == 0)
  assert(#r.releases == 1 and not assert(r.releases[1]).draft)
  assert(run(2, {}) == 0)
  assert(count(r, "POST repos/owner/repo/releases") == 1 and count(r, "UPLOAD ") == 6, logged(r))
  r.temp = tmp .. "/run-3"
  assert(publish(r) == "prerelease already published and verified: " .. tag)
  assert(run(4, { "word" }) == 1)
end

local function test_publish_needs_a_token(tmp: string)
  local env: {string:string} = { REPOSITORY = repository, RELEASE = tmp, SOURCE_COMMIT = commit,
    SOURCE_RUN_PREFIX = run_prefix, RUNNER_TEMP = tmp }
  refused("GH_TOKEN", function() Prerelease.publish_context(env) end)
  local with_token = Maps.with(env, { GITHUB_TOKEN = "fake-token" })
  local p = Prerelease.publish_context(with_token)
  assert(p.repository == repository and p.commit == commit and p.temp == tmp)
  assert(p.client.base == "https://api.github.com")
  refused("REPOSITORY", function()
    Prerelease.publish_context(Maps.without(with_token, { "REPOSITORY" }))
  end)
end

--- The two commands as prerelease.yml runs them, through the driver (the
--- program [`DriverFixture.placed`] builds of it), from
--- a copy of the namespace in a project of its own (see
--- orchestration_test.tl): stage, then publish, which fails without a
--- token before it asks the API anything.
local function test_driver_stages_and_refuses_to_publish_without_a_token(tmp: string)
  unprivileged_or_skip()
  -- The tool this test runs on, as the lanes' product: the driver runs what it releases. It is tens of MB, which
  -- each stage rewrites a dozen times, so only the driver stages it.
  local tool = read((assert(Proc.executable())))
  local project = tmp .. "/driver-project"
  local program = DriverFixture.placed(project)
  local env = Maps.with(Maps.without(Env.all(), { "GH_TOKEN", "GITHUB_TOKEN" }), {
    PRODUCTS = products(tmp .. "/staged-products", tool),
    RELEASE = tmp .. "/driver-release",
    RELEASE_NAME = tag,
    SOURCE_COMMIT = commit,
    SOURCE_RUN_URL = run_prefix .. "7",
    SOURCE_RUN_PREFIX = run_prefix,
    REPOSITORY = repository,
    RUNNER_TEMP = tmp .. "/driver-runner",
  })
  local function driver(command: string): Child.Result
    return (assert(Child.run({ program, command }, { timeout_ns = Child.FOREVER, cwd = project,
      env = env, stdout = "capture", stderr = "capture" })))
  end
  local staged_run = driver("prerelease-stage")
  assert(staged_run.ok, staged_run.stderr)
  local release_dir = assert(env["RELEASE"])
  local released = ArtifactRow.with(tool, tmp .. "/released.db", nil, tag)
  assert(read(release_dir .. "/cosmic") == released, "the driver released another tool")
  assert(read(release_dir .. "/source.json") ==
      Prerelease.source_json(commit, Hash.hex_sha256(released), run_prefix .. "7"))
  local refusal = driver("prerelease-publish")
  assert(not refusal.ok and refusal.code == 1, refusal.stdout)
  assert(output(refusal.stderr):find("prerelease-publish: ", 1, true) and
      output(refusal.stderr):find("GH_TOKEN", 1, true), refusal.stderr)
  assert(not exists(assert(env["RUNNER_TEMP"]) .. "/prerelease"))
  local usage = assert(Child.run({ program, "prerelease-stage", "word" },
    { timeout_ns = Child.FOREVER, cwd = project, env = env, stdout = "capture", stderr = "capture" }))
  assert(usage.code == 1 and output(usage.stderr):find("usage: driver.tl prerelease-stage", 1, true) ~= nil,
    usage.stderr)
end

--- What a test says of the releases list: a published release of `commit`
--- on `day`.
local function dated(commit_of: string, on: string): string
  return '{"tag_name":"' .. on .. "-" .. commit_of .. '","draft":false,"published_at":"2026-12-19T09:00:00Z"}'
end

--- `head` is held to each release of the two newest tag days, since a day
--- need not grow along history, and to none of a third; a day whose
--- releases' commits are all gone is not one of the two.
local function test_behind_holds_a_commit_to_the_two_newest_days()
  local head, first, second, third = string.rep("a", 40), string.rep("1", 40), string.rep("2", 40), string.rep("3", 40)
  local function asked(releases: {string}, compared: {string:string}): Prerelease.Newest, string
    local answers: mut {string:string} = { ["/releases?per_page=100"] = "[" .. table.concat(releases, ",") .. "]" }
    for from, status in pairs(compared) do
      answers["/compare/" .. from .. "..." .. head .. "?per_page=1"] = '{"status":"' .. status .. '"}'
    end
    local made = GithubApiFake.of(answers, "repos/" .. repository)
    return Prerelease.behind(made.client, repository, head), table.concat(made.calls, "|")
  end
  local days = { dated(third, "20261217"), dated(first, "20261219"), dated(second, "20261218") }
  for _, status in ipairs({ "behind", "diverged", "identical" }) do
    local newest = asked(days, { [first] = "ahead", [second] = status, [third] = "ahead" })
    local behind = newest.behind
    assert(behind ~= nil and behind.commit == second and behind.status == status, status .. " passed")
  end
  local newest, calls = asked(days, { [first] = "ahead", [second] = "ahead", [third] = "behind" })
  assert(newest.behind == nil and calls:find(third, 1, true) == nil, calls)
  -- `first`'s commit is gone: the days below it are the two newest.
  newest = asked(days, { [second] = "ahead", [third] = "behind" })
  local behind = newest.behind
  assert(behind ~= nil and behind.commit == third, "a day of lost releases counted")
  assert(table.concat(newest.gone, " ") == first, table.concat(newest.gone, " "))
  -- `head`'s own release makes its day one of the two, and each release of a day counts.
  newest = asked({ dated(head, "20261219"), dated(second, "20261218"), dated(third, "20261217") },
    { [second] = "ahead", [third] = "behind" })
  assert(newest.behind == nil, "a third day counted")
  newest = asked({ dated(first, "20261219"), dated(second, "20261219") }, { [first] = "ahead", [second] = "behind" })
  behind = newest.behind
  assert(behind ~= nil and behind.commit == second, "a day's second release did not count")
  -- A draft, a vendor bundle's release and `head`'s own are not asked of.
  newest, calls = asked({ '{"tag_name":"20991231-' .. first .. '","draft":true,"published_at":null}',
    '{"tag_name":"vendor-libs-01","draft":false,"published_at":"2026-12-20T00:00:00Z"}', dated(head, "20261219") }, {})
  assert(newest.behind == nil and #newest.gone == 0 and calls == "GET /releases?per_page=100", calls)
end

--- Only a commit that GitHub says it does not hold is passed over: a
--- compare it refuses for one it holds, and any other failure, raises.
local function test_behind_passes_over_no_failure()
  local head, lost = string.rep("a", 40), string.rep("e", 40)
  local function answering(compare: integer, look: integer): Prerelease.Newest
    local made = GithubApiFake.new(function(_method: string, path: string): GithubApi.Reply?
      if path:find("^/releases") ~= nil then
        return GithubApiFake.reply("[" .. dated(lost, "20261219") .. "]")
      end
      return GithubApiFake.reply("{}", if path:find("^/compare/") ~= nil then compare else look end)
    end, "repos/" .. repository)
    return Prerelease.behind(made.client, repository, head)
  end
  for _, look in ipairs({ 404, 422 }) do
    assert(answering(404, look).gone[1] == lost, tostring(look) .. " is not gone")
  end
  refused("404", function() answering(404, 200) end)
  refused("502", function() answering(502, 404) end)
  refused("502", function() answering(404, 502) end)
end

local vendor_key <const> = string.rep("a", 64)
local vendor_tag <const> = "vendor-libs-" .. vendor_key

--- A directory as ci.yml's "pack the vendor library bundles" leaves it:
--- two bundles, the pin naming them and the commit they were packed at.
local function vendor_dir(dir: string, key?: string): string
  local k = key or vendor_key
  assert(Fs.mkdirs(dir))
  local lines: mut {string} = { "key " .. k }
  for _, target in ipairs({ "aarch64-macos", "x86_64-linux" }) do
    local name = "vendor-libs-" .. target .. ".tar.zst"
    local data = "bundle of " .. target
    write(dir .. "/" .. name, data)
    lines[#lines + 1] = target .. " https://github.com/" .. repository .. "/releases/download/vendor-libs-" ..
      k .. "/" .. name .. " " .. Hash.hex_sha256(data)
  end
  write(dir .. "/vendor-libs.pin", table.concat(lines, "\n") .. "\n")
  write(dir .. "/vendor-libs.source", "commit " .. commit .. "\n")
  return dir
end

local function test_vendor_assets_hold_the_bundles_to_their_pin(tmp: string)
  local dir = vendor_dir(tmp .. "/good")
  local assets = Prerelease.vendor_assets(dir, repository, commit)
  assert(assets.key == vendor_key)
  assert(table.concat(assets.names, " ") ==
      "vendor-libs-aarch64-macos.tar.zst vendor-libs-x86_64-linux.tar.zst vendor-libs.pin", table.concat(assets.names, " "))
  local changed = vendor_dir(tmp .. "/changed")
  write(changed .. "/vendor-libs-x86_64-linux.tar.zst", "other bytes")
  refused("is not the bytes", function() Prerelease.vendor_assets(changed, repository, commit) end)
  local extra = vendor_dir(tmp .. "/extra")
  write(extra .. "/notes.md", "notes")
  refused("holds 5 files", function() Prerelease.vendor_assets(extra, repository, commit) end)
  refused("names https://github.com/owner/repo/", function()
    Prerelease.vendor_assets(vendor_dir(tmp .. "/other-repo"), "other/repo", commit)
  end)
  local headless = vendor_dir(tmp .. "/headless")
  write(headless .. "/vendor-libs.pin", "x86_64-linux u " .. string.rep("0", 64) .. "\n")
  refused("does not start with", function()
    Prerelease.vendor_assets(headless, repository, commit)
  end)
  -- Bundles another commit packed (a stale artifact of another run) are
  -- refused: their key need not be this commit's.
  local stale = vendor_dir(tmp .. "/stale")
  write(stale .. "/vendor-libs.source", "commit " .. string.rep("d", 40) .. "\n")
  refused("vendor-libs.source names " .. string.rep("d", 40) .. ", not " .. commit, function()
    Prerelease.vendor_assets(stale, repository, commit)
  end)
  local unsourced = vendor_dir(tmp .. "/unsourced")
  assert(Fs.remove(unsourced .. "/vendor-libs.source"))
  refused("vendor-libs.source", function()
    Prerelease.vendor_assets(unsourced, repository, commit)
  end)
end

local function test_publish_vendor_libs_makes_the_release_of_the_key(tmp: string)
  local r = repo(tmp)
  local dir = vendor_dir(tmp .. "/vendor")
  local p = publisher(r)
  assert(Prerelease.publish_vendor_libs(p, dir) == "vendor libraries published and verified: " .. vendor_tag)
  assert(r.tags[vendor_tag] == commit)
  local rel = assert(r.releases[1])
  assert(rel.tag == vendor_tag and not rel.draft and rel.prerelease and #rel.assets == 3, logged(r))
  for _, asset in ipairs(rel.assets) do
    assert(asset.data == read(dir .. "/" .. asset.name), asset.name)
  end
  assert(r.uploaded["vendor-libs.pin"] == "text/plain")
  -- A second full run of the same key, on a runner of its own, finds it
  -- and changes nothing.
  r.temp = tmp .. "/runner-second"
  assert(Fs.mkdirs(r.temp))
  local before = #r.log
  assert(Prerelease.publish_vendor_libs(publisher(r), dir) ==
      "vendor libraries already published and verified: " .. vendor_tag)
  assert(#r.releases == 1)
  for i = before + 1, #r.log do
    local line = assert(r.log[i])
    assert(not line:match("^POST") and not line:match("^UPLOAD") and not line:match("^PATCH"), line)
  end
end

--- Bundles of a published key are held to it by the libraries in them:
--- archives written otherwise pass, and a library of other bytes, or one
--- more or fewer, is refused.
local function test_publish_vendor_libs_refuses_other_libraries_of_a_published_key(tmp: string)
  local r = repo(tmp)
  --- A [`vendor_dir`] whose x86_64 bundle is an archive of `files`, in order.
  local function packed(name: string, files: {{string}}): string
    local dir = vendor_dir(tmp .. "/" .. name)
    local bundle = dir .. "/vendor-libs-x86_64-linux.tar.zst"
    assert(Fs.remove(bundle))
    local writer = assert(Archive.create(bundle, { deterministic = true }))
    for _, file in ipairs(files) do
      assert(writer:add_file(file[1]!, file[2]!))
    end
    assert(writer:close())
    write(dir .. "/vendor-libs.pin", (read(dir .. "/vendor-libs.pin"):gsub(Hash.hex_sha256("bundle of x86_64-linux"),
      Hash.hex_sha256(read(bundle)))))
    -- The other target's bundle is an archive too.
    local mac = dir .. "/vendor-libs-aarch64-macos.tar.zst"
    assert(Fs.remove(mac))
    local other = assert(Archive.create(mac, { deterministic = true }))
    assert(other:add_file("libcosmic-lua.a", "mac lua"))
    assert(other:close())
    write(dir .. "/vendor-libs.pin", (read(dir .. "/vendor-libs.pin"):gsub(Hash.hex_sha256("bundle of aarch64-macos"),
      Hash.hex_sha256(read(mac)))))
    return dir
  end
  local runs = 0
  local function publishes(dir: string): string
    runs = runs + 1
    r.temp = tmp .. "/runner-" .. tostring(runs)
    assert(Fs.mkdirs(r.temp))
    return Prerelease.publish_vendor_libs(publisher(r), dir)
  end
  local lua, sqlite = { "libcosmic-lua.a", "lua" }, { "libcosmic-sqlite.a", "sqlite" }
  publishes(packed("first", { lua, sqlite }))
  local before = read(r.temp .. "/../first/vendor-libs.pin")
  local reordered = packed("reordered", { sqlite, lua })
  assert(read(reordered .. "/vendor-libs.pin") ~= before, "the archives are the same bytes")
  assert(publishes(reordered) == "vendor libraries already published and verified: " .. vendor_tag)
  for name, files in pairs({ changed = { lua, { "libcosmic-sqlite.a", "rebuilt" } }, fewer = { lua },
      more = { { "libcosmic-aaa.a", "new" }, lua, sqlite } }) do
    refused(if name == "more" then "libcosmic-aaa.a" else "libcosmic-sqlite.a" end ..
        " in vendor-libs-x86_64-linux.tar.zst is not what this run compiled",
      function() publishes(packed(name, files)) end)
  end
  assert(#r.releases == 1 and #assert(r.releases[1]).assets == 3, logged(r))
end

local function test_publish_vendor_libs_resumes_a_draft(tmp: string)
  local r = repo(tmp)
  local dir = vendor_dir(tmp .. "/vendor")
  -- The draft and its tag are an earlier commit's, of the same key.
  r.tags[vendor_tag] = string.rep("e", 40)
  r.assets = r.assets + 1
  local rel: Release = { id = 1, tag = vendor_tag, draft = true, prerelease = true, title = vendor_tag, notes = "",
    assets = { { name = "vendor-libs.pin", id = r.assets, data = read(dir .. "/vendor-libs.pin") } } }
  r.releases[1] = rel
  assert(Prerelease.publish_vendor_libs(publisher(r), dir) == "vendor libraries published and verified: " .. vendor_tag)
  assert(count(r, "UPLOAD ") == 2 and count(r, "POST") == 0, logged(r))
  assert(not rel.draft and #rel.assets == 3)
  -- A draft holding other bytes is refused, not overwritten.
  local r2 = repo(tmp .. "/second")
  r2.tags[vendor_tag] = commit
  r2.releases[1] = { id = 1, tag = vendor_tag, draft = true, prerelease = true, title = vendor_tag, notes = "",
    assets = { { name = "vendor-libs-x86_64-linux.tar.zst", id = 500, data = "other" } } }
  refused("differs from", function() Prerelease.publish_vendor_libs(publisher(r2), dir) end)
  assert(count(r2, "UPLOAD ") == 0 and count(r2, "PATCH ") == 0, logged(r2))
end

local function test_publish_vendor_libs_deletes_a_half_uploaded_asset(tmp: string)
  local r = repo(tmp)
  local dir = vendor_dir(tmp .. "/vendor")
  r.tags[vendor_tag] = commit
  r.releases[1] = { id = 1, tag = vendor_tag, draft = true, prerelease = true, title = vendor_tag, notes = "",
    assets = { { name = "vendor-libs-x86_64-linux.tar.zst", id = 500, data = "cut off", state = "starter" } } }
  assert(Prerelease.publish_vendor_libs(publisher(r), dir) == "vendor libraries published and verified: " .. vendor_tag,
    logged(r))
  assert(count(r, "DELETE repos/owner/repo/releases/assets/500") == 1, logged(r))
  assert(count(r, "UPLOAD ") == 3, logged(r))
  assert(#assert(r.releases[1]).assets == 3)
end

--- Two runs of a key each made a draft and one was published: the
--- published release is verified, and the other draft is left alone.
local function test_publish_vendor_libs_takes_the_published_of_two_releases(tmp: string)
  local r = repo(tmp)
  local dir = vendor_dir(tmp .. "/vendor")
  r.tags[vendor_tag] = string.rep("e", 40)
  r.releases[1] = { id = 1, tag = vendor_tag, draft = true, prerelease = true, title = vendor_tag, notes = "",
    assets = {} }
  local published: Release = { id = 2, tag = vendor_tag, draft = false, prerelease = true, title = vendor_tag,
    notes = "", assets = {} }
  for i, name in ipairs({ "vendor-libs-aarch64-macos.tar.zst", "vendor-libs-x86_64-linux.tar.zst",
      "vendor-libs.pin" }) do
    local data = read(dir .. "/" .. name)
    published.assets[#published.assets + 1] = { name = name, id = 600 + i, data = data }
  end
  r.releases[#r.releases + 1] = published
  assert(Prerelease.publish_vendor_libs(publisher(r), dir) ==
      "vendor libraries already published and verified: " .. vendor_tag, logged(r))
  assert(count(r, "UPLOAD ") == 0 and count(r, "POST") == 0 and count(r, "PATCH ") == 0, logged(r))
  assert(assert(r.releases[1]).draft)
end

--- A tag GitHub has just made may read as missing for a moment: the
--- publish reads it again, waiting longer each time, and goes on; one
--- that stays missing fails it, and nothing is released.
local function test_publish_reads_a_tag_just_made_until_it_is_there(tmp: string)
  local r = repo(tmp)
  r.fail["lag"] = "2"
  while #waits > 0 do
    table.remove(waits)
  end
  assert(publish(r) == "prerelease published and verified: " .. tag)
  assert(#waits == 2 and waits[1] == 2000000000 and waits[2] == 4000000000, tostring(#waits))
  -- The same for the vendor libraries' tag.
  local v = repo(tmp .. "/vendor-repo")
  v.fail["lag"] = "1"
  assert(Prerelease.publish_vendor_libs(publisher(v), vendor_dir(tmp .. "/vendor")) ==
      "vendor libraries published and verified: " .. vendor_tag)
  local stuck = repo(tmp .. "/stuck")
  stuck.fail["lag"] = "5"
  while #waits > 0 do
    table.remove(waits)
  end
  refused("answered 404 (5 reads)", function() publish(stuck) end)
  assert(#stuck.releases == 0, logged(stuck))
  -- Four waits, of 2, 4, 6 and 8 s: none after the last read.
  assert(#waits == 4 and waits[4] == 8000000000, tostring(#waits))
  -- A read that comes through is what is verified: a later read that
  -- 404s again fails nothing.
  local flapping = repo(tmp .. "/flapping")
  flapping.fail["lag"] = "1"
  flapping.fail["flap"] = "1"
  assert(publish(flapping) == "prerelease published and verified: " .. tag, logged(flapping))
end
