local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local ImagesPrune = require("ci.images_prune")

local base <const> = "https://api.test/orgs/owner/packages/container/"

--- What a fake client was asked.
local record Fake
  calls: mut {string}
end

--- A client that answers a GET of a package's versions with `lists[package]`,
--- 204 to a DELETE, and records each request as "METHOD package/rest".
local function fake(lists: {string:string}): GithubApi.Client, Fake
  local seen: Fake = { calls = {} }
  return {
    base = "https://api.test",
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local rest = request.url:sub(#base + 1)
      seen.calls[#seen.calls + 1] = request.method .. " " .. rest
      if request.method == "DELETE" then return { status = 204, headers = {}, body = "" }, "" end
      local name = rest:match("^([^/]+)/versions")
      return { status = 200, headers = {}, body = lists[name or ""] or "[]" }, ""
    end,
    fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
  }, seen
end

--- A digest of 64 hex digits from `n`.
local function digest(n: integer): string
  return "sha256:" .. string.format("%064x", n)
end

--- A version of the listing, as JSON: its id, digest, day of December
--- 2026 it was created on, and tags.
local function version(id: integer, day: integer, ...: string): string
  local tags: mut {string} = {}
  for _, tag in ipairs({ ... }) do
    tags[#tags + 1] = '"' .. tag .. '"'
  end
  return '{"id":' .. tostring(id) .. ',"name":"' .. digest(id) .. '","created_at":"2026-12-' ..
    string.format("%02d", day) .. 'T00:00:00Z","metadata":{"package_type":"container","container":{"tags":[' ..
    table.concat(tags, ",") .. "]}}}"
end

--- The listing of `builds` builds, build i made on day i: an index tagged
--- `c<i>` (id 100+i), its amd64 image (id 200+i), and an untagged
--- manifest (id 300+i).
local function listing(builds: integer): string
  local items: mut {string} = {}
  for i = builds, 1, -1 do
    items[#items + 1] = version(100 + i, i, "c" .. tostring(i))
    items[#items + 1] = version(200 + i, i, "c" .. tostring(i) .. "-amd64")
    items[#items + 1] = version(300 + i, i)
  end
  return "[" .. table.concat(items, ",") .. "]"
end

local function context(client: GithubApi.Client, pins: {string}, dry?: boolean): ImagesPrune.Context
  return { client = client, repository = "owner/cosmic", images = { "ubuntu" }, pins = pins, dry_run = dry == true }
end

local function deleted(seen: Fake): {string}
  local ids: mut {string} = {}
  for _, call in ipairs(seen.calls) do
    local id = call:match("^DELETE cosmic%-ci%-ubuntu/versions/(%d+)$")
    if id ~= nil then ids[#ids + 1] = id end
  end
  table.sort(ids)
  return ids
end

local function test_a_tag_names_its_build()
  assert(ImagesPrune.build_of("abc") == "abc")
  assert(ImagesPrune.build_of("abc-amd64") == "abc")
  assert(ImagesPrune.build_of("abc-arm64") == "abc")
  assert(ImagesPrune.build_of("abc-fresh-12-arm64") == "abc-fresh-12")
  assert(ImagesPrune.build_of("abc-fresh-12") == "abc-fresh-12")
end

--- Of 23 builds, the 3 oldest go, index and image both; untagged versions stay.
local function test_builds_past_the_newest_twenty_are_deleted()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(23) })
  local said = ImagesPrune.prune(context(client, {}))
  local ids = table.concat(deleted(seen), " ")
  assert(ids == "101 102 103 201 202 203", ids)
  assert(said:find("ubuntu: 69 versions in 23 builds; keeping the newest 20, 0 older pinned, and 23 untagged " ..
      "versions; 6 to delete", 1, true), said)
  assert(seen.calls[1] == "GET cosmic-ci-ubuntu/versions?per_page=100", seen.calls[1])
end

--- A pinned index keeps its build, its architecture's image too, however old.
local function test_a_pinned_build_is_kept()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(23) })
  local said = ImagesPrune.prune(context(client, { "ghcr.io/owner/cosmic-ci-ubuntu@" .. digest(102) }))
  local ids = table.concat(deleted(seen), " ")
  assert(ids == "101 103 201 203", ids)
  assert(said:find("1 older pinned", 1, true), said)
end

--- A pin of another image keeps nothing of this one.
local function test_a_pin_of_another_image_is_not_this_ones()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(21), ["cosmic-ci-alpine"] = "[" .. version(101, 1, "a1") .. "]" })
  local _ = ImagesPrune.prune({ client = client, repository = "owner/cosmic", images = { "ubuntu", "alpine" },
    pins = { "ghcr.io/owner/cosmic-ci-alpine@" .. digest(101) }, dry_run = false })
  assert(table.concat(deleted(seen), " ") == "101 201", table.concat(seen.calls, "|"))
end

--- A pin the listing lacks fails the run before any delete.
local function test_a_missing_pin_deletes_nothing()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(23) })
  local ok, err = pcall(ImagesPrune.prune, context(client, { "ghcr.io/owner/cosmic-ci-ubuntu@" .. digest(999) }))
  assert(not ok)
  assert(tostring(err):find("the listing holds no version of the pinned " .. digest(999), 1, true), tostring(err))
  assert(#deleted(seen) == 0, table.concat(seen.calls, "|"))
end

local function test_a_dry_run_deletes_nothing()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(21) })
  local said = ImagesPrune.prune(context(client, {}, true))
  assert(#deleted(seen) == 0, table.concat(seen.calls, "|"))
  assert(said:find("would delete cosmic-ci-ubuntu " .. digest(101) .. " (c1)", 1, true), said)
end

--- A build is as new as its newest version: of 21 builds, the oldest,
--- with an architecture's image pushed today, stays, and the next oldest goes.
local function test_a_build_is_as_new_as_its_newest_version()
  local text = listing(21)
  text = text:sub(1, -2) .. "," .. version(400, 28, "c1-arm64") .. "]"
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = text })
  local _ = ImagesPrune.prune(context(client, {}))
  local ids = table.concat(deleted(seen), " ")
  assert(ids == "102 202", ids)
end

--- A fresh build's tags make one build: as the oldest of 21, its index and image go together.
local function test_a_fresh_build_is_one_build()
  local text = listing(20)
  text = text:sub(1, -2) .. "," .. version(501, 1, "c0-fresh-7") .. "," .. version(502, 1, "c0-fresh-7-arm64") .. "]"
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = text })
  local _ = ImagesPrune.prune(context(client, {}))
  local ids = table.concat(deleted(seen), " ")
  assert(ids == "501 502", ids)
end

--- A pinned version with no tag fails the run before any delete.
local function test_an_untagged_pin_deletes_nothing()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(23) })
  local ok, err = pcall(ImagesPrune.prune, context(client, { "ghcr.io/owner/cosmic-ci-ubuntu@" .. digest(301) }))
  assert(not ok)
  assert(tostring(err):find("the pinned " .. digest(301) .. " has no tag", 1, true), tostring(err))
  assert(#deleted(seen) == 0, table.concat(seen.calls, "|"))
end

--- A pin of an image the run does not list fails it before any delete.
local function test_a_pin_of_an_unlisted_image_deletes_nothing()
  local client, seen = fake({ ["cosmic-ci-ubuntu"] = listing(23) })
  local ok, err = pcall(ImagesPrune.prune, context(client, { "ghcr.io/owner/cosmic-ci-debian@" .. digest(1) }))
  assert(not ok)
  assert(tostring(err):find("names an image IMAGES leaves out", 1, true), tostring(err))
  assert(#seen.calls == 0, table.concat(seen.calls, "|"))
end

--- The pins are every ghcr.io digest reference in the files under a directory, once each, lowercase.
local function test_pins_are_read_from_the_files(tmp: string)
  assert(Fs.mkdirs(tmp .. "/workflows"))
  local pin = "ghcr.io/Owner/cosmic-ci-ubuntu@" .. digest(1)
  assert(Fs.write(tmp .. "/workflows/a.yml", 'image: "' .. pin .. '",\nagain: "' .. pin .. '"\n'))
  assert(Fs.write(tmp .. "/b.yml", "ghcr.io/owner/cosmic-ci-alpine:abc@" .. digest(2) .. " ghcr.io/owner/x:tag\n"))
  local pins = table.concat(ImagesPrune.pins_in(tmp), " ")
  assert(pins == "ghcr.io/owner/cosmic-ci-alpine@" .. digest(2) .. " ghcr.io/owner/cosmic-ci-ubuntu@" .. digest(1),
    pins)
end
