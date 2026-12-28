--- Implements `cosmic pack --refresh` ([`cmd.cosmic.pack`]), producing a copy of a cosmic binary with newer data.
---
--- A binary carries data read from the tree: the CA roots it trusts ([`internal.build.roots`]) and the fallback time
--- zones for [`cosmic.time`]. That data goes stale on its own schedule, separate from the code.
---
--- This module replaces each dataset in an executable's database ([`artifact.split`]) from a newer release. It writes
--- the new database into a new file behind the exact same head (launcher, cores and manifest byte for byte). By
--- default it reads the cosmic binary itself, or any program written by `cosmic build`, since both carry the same
--- tables. The source binary is never modified.
---
--- Each entry of `datasets` defines a dataset: its component name in the bill of materials ([`internal.build.bom`]),
--- how to fetch the newest upstream release, and how to read a fetched or command-line file into database rows.
--- Reading uses the same functions a boot uses on the tree's own copy ([`roots.put`], [`work.write_zones`],
--- [`Vendor.kept`] under the PIN's rules), so a refreshed release produces the same table as a build from that
--- release. Every row is checked before anything is written. A certificate the TLS stack cannot read
--- ([`Http.check_certificate`], as [`core/trust.c`] reads each root) or a zone [`cosmic.time`] cannot read refuses
--- the release.
---
--- The component's row records the release: its version, where it came
--- from and its sha256. A release whose sha256 is the one already
--- recorded is the same bytes, so its version and origin stand as they
--- were, and the table comes out as it was.

local Archive = require("cosmic.archive")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local Vendor = require("internal.build.vendor")
local artifact = require("internal.build.artifact")
local type raw_store = require("internal.cosmic.store")
local bind = require("internal.build.bind")
local onecrl = require("internal.build.onecrl")
local roots = require("internal.build.roots")
local work = require("internal.build.work")

local plural = require("internal.build.plural")

local record refresh
  --- Whether `a` and `b` name the same file: never true when either is missing.
  same_file: function(a: string, b: string): boolean

  --- A release of a dataset, as a file on disk.
  record Source
    mut path: string
    --- Where it was fetched from; "" for a file given on the command line.
    url: string
    --- Its version as upstream names it; "" to take the one `read` finds.
    version: string
    --- The sha256 upstream names it by, as hex; "" when it names none.
    sha256: string
  end

  --- A release read and checked, ready to replace a dataset's rows.
  record Release
    --- The version the file itself names, or "" when it names none.
    version: string
    --- How many rows it makes.
    count: integer
    --- What the file holds that it leaves out, and why, one line each.
    left_out: {string}
    --- Hex sha256 of the rows for a release read from a directory, as computed by [`refresh.zones_sha256`]. nil for a
    --- single-file release, which uses the file's own sha256.
    sha256?: string
    --- Replaces the dataset's rows in the database `db` with these.
    write: function(db: Sqlite.Handle): boolean, string
  end

  --- One dataset a binary carries that a refresh can replace.
  record Dataset
    --- The component its release is recorded under, and the option
    --- (`--<name>`) that names a file to read it from.
    name: string
    --- Fetches the newest upstream release into `scratch`.
    fetch: function(scratch: string): refresh.Source?, string
    --- Reads and checks the release in the file (or directory, for tzdata) at `path`. `scratch` is a directory it may
    --- unpack into.
    read: function(path: string, scratch: string): refresh.Release?, string
    --- Returns why version `now` cannot replace `was` (because it is older), or "". The second result is a note when
    --- their order is not known, or "". nil for a dataset whose versions are not compared. A release replaces its
    --- dataset whole, so a stale or replayed copy, fetched or given, would undo what the newer one says.
    older?: function(now: string, was: string): (string, string)
    --- Returns the version to record for a release with no version, identified by `sha256`, when replacing `was`.
    --- When nil, records `sha256` alone.
    unnamed?: function(sha256: string, was: string): string
  end

  --- Which of an archive's files a vendored tree keeps, as its PIN
  --- says: `strip` holds a `%s` for the release's version.
  record Rules
    strip: string
    keep: {string}
    drop: {string}
  end

  --- Returns the hex sha256 of `zones` (mapping zone name to data). For each zone in name order, hashes its name, a
  --- NUL, its decimal length, a NUL and its data. A release read from a directory uses this hash.
  zones_sha256: function(zones: {string:string}): string

  --- What [`vendor/tzdata/PIN`] keeps of the sdist.
  mut tzdata_rules: Rules
  --- A release of NSS, the day it was released, and a day by which Firefox's release branch holds it.
  record Dated
    version: string
    released: string
    shipped: string
  end
  mut pinned_nss: Dated
  --- Every dataset a refresh can replace, in the order it replaces them.
  mut datasets: {Dataset}
end

--- Where NSS's release tags are listed, and where each release's certdata.txt (Mozilla's root store, with its trust
--- bits and distrust dates) is served by its tag.
local nss_tags <const> = "https://api.github.com/repos/mozilla/nss/git/matching-refs/tags/NSS_?per_page=100"

--- What GitHub's API wants of a request: it refuses one with no
--- User-Agent.
local github_headers <const>: {string:string} = {
  ["Accept"] = "application/vnd.github+json",
  ["User-Agent"] = "cosmic-refresh",
}
local nss_certdata <const> = "https://raw.githubusercontent.com/mozilla/nss/%s/lib/ckfw/builtins/certdata.txt"

--- Mozilla's OneCRL, as its remote settings changeset: the newest state,
--- and the same URL asking for one state by its timestamp.
local onecrl_feed <const> =
  "https://firefox.settings.services.mozilla.com/v1/buckets/security-state/collections/onecrl/changeset"

--- PyPI's description of the `tzdata` package, whose sdist carries the
--- IANA database compiled to TZif files.
local tzdata_index <const> = "https://pypi.org/pypi/tzdata/json"

local months <const>: {string:string} = {
  Jan = "01", Feb = "02", Mar = "03", Apr = "04", May = "05", Jun = "06",
  Jul = "07", Aug = "08", Sep = "09", Oct = "10", Nov = "11", Dec = "12",
}

--- Returns the `YYYY-MM-DD` date (as named on curl.se) of the Mozilla data in a curl-published bundle, or nil if
--- absent. Reads it from the `## Certificate data from Mozilla as of: Thu Aug 13 03:12:01 2026 GMT` line at its head.
function refresh.cacert_date(pem: string): string?
  local month, day, year = pem:match(
    "\n## Certificate data from Mozilla as of: %a+ (%a+) +(%d%d?) [%d:]+ (%d%d%d%d) GMT")
  if month == nil or months[month] == nil then
    return nil
  end
  local number = math.tointeger(tonumber(day)) or 0
  if number < 1 or number > 31 then
    return nil
  end
  return ("%s-%s-%02d"):format(year, months[month], number)
end

--- Returns the next page's URL from GitHub's `Link` header (`<url>; rel="next"`), or nil on the last page.
function refresh.next_page(link: string?): string?
  if link == nil then
    return nil
  end
  for url, rel in link:gmatch('<([^>]*)>%s*;%s*rel="([^"]*)"') do
    if rel == "next" then
      return url
    end
  end
  return nil
end

--- The NSS release named in [`vendor/cacert/PIN`], used to order NSS releases against curl-dated bundles. curl builds
--- a bundle from Firefox's release branch, which takes an NSS release weeks after it is out. A bundle dated before
--- `released` is older than the release. One dated after `shipped` (three months on) is newer, and one between is
--- either. [`cmd/cosmic/refresh_test.tl`] holds the version to the PIN. Both dates move with it.
refresh.pinned_nss = { version = "NSS_3_135_RTM", released = "2026-12-04", shipped = "2027-03-04" }

--- Returns the kind and order of a CA bundle version among those of its kind: an NSS release by its numbers, a bundle
--- curl publishes by its date. A bundle that names no version ([`refresh.cacert_unnamed`]) has the order of the one
--- it was taken over. Returns "" as the kind for any other version, which has no order.
local function cacert_order(recorded_version: string): string, integer
  local version = recorded_version:match("^sha256:%x+%+(.+)$") or recorded_version
  local major, minor, patch = version:match("^NSS_(%d+)_(%d+)_?(%d*)_RTM$")
  if major ~= nil then
    -- One number orders them: no part of a version reaches 1000.
    return "nss", (math.tointeger(tonumber(major)) or -1) * 1000000 +
      (math.tointeger(tonumber(minor)) or 0) * 1000 + (math.tointeger(tonumber(patch)) or 0)
  end
  local year, month, day = version:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if year ~= nil and month ~= nil and day ~= nil then
    return "date", math.tointeger(tonumber(year .. month .. day)) or 0
  end
  return "", 0
end

--- Returns the `NSS_<major>_<minor>[_<patch>]_RTM` tag with the greatest version in `refs` (GitHub's matching-refs
--- JSON), or nil when `refs` lists none.
function refresh.newest_nss(refs: string): string?
  local newest: string? = nil
  local best = -1
  for tag in refs:gmatch('"ref"%s*:%s*"refs/tags/(NSS_[%d_]+_RTM)"') do
    local kind, key = cacert_order(tag)
    if kind == "nss" and key > best then
      newest, best = tag, key
    end
  end
  return newest
end

--- What PyPI's JSON describes a package by, as far as a refresh reads it.
local record Index
  record Info
    version: string
  end
  record File
    packagetype: string
    url: string
    digests: {string:string}
  end
  info: Info
  urls: {File}
end

local INDEX <const> = Shape.record_of("Index")

--- Returns the version, URL and sha256 of the newest `tzdata` sdist in PyPI's JSON description.
function refresh.tzdata_release(text: string): refresh.Source?, string
  local index, trouble = INDEX:decode_into(text)
  if index == nil then
    return nil, "PyPI's description of tzdata: " .. tostring(trouble)
  end
  if not index.info.version:match("^[%w%.]+$") then
    return nil, "PyPI's description of tzdata has an invalid version: " .. index.info.version
  end
  for _, file in ipairs(index.urls) do
    local sha256 = file.digests["sha256"]
    if file.packagetype == "sdist" and sha256 ~= nil and #sha256 == 64 and
        sha256:match("^%x+$") ~= nil then
      return { path = "", url = file.url, version = index.info.version, sha256 = sha256:lower() }, ""
    end
  end
  return nil, "PyPI's description of tzdata " .. index.info.version .. " names no sdist"
end

--- What [`vendor/tzdata/PIN`] keeps of the sdist, less its version:
--- `strip` holds a `%s` for it. [`cmd/cosmic/refresh_test.tl`] holds these to
--- the PIN, so a boot and a refresh keep the same files.
refresh.tzdata_rules = {
  strip = "tzdata-%s/src/tzdata/",
  keep = { "zoneinfo/**" },
  drop = { "**/__init__.py", "zoneinfo/tzdata.zi", "zoneinfo/leapseconds", "zoneinfo/*.tab" },
}

--- Returns the HTTP options for refresh fetches. Uses only the minimal roots ([`Http.minimal_roots`]) and
--- $SSL_CERT_FILE (for an intercepting proxy's CA, as every request except "none" does). It does not trust every root
--- the running binary carries, because the fetched data becomes what the binary trusts next and only the connection
--- checks it.
function refresh.fetching(): Http.GetOptions
  return { timeout_ns = Http.FOREVER, roots = "minimal" }
end

--- The body the server at `url` responds with, refusing anything but a 2xx.
local function fetch_text(url: string): string?, string
  local got, trouble = Http.get(url, refresh.fetching())
  if got == nil then
    return nil, url .. ": " .. tostring(trouble)
  end
  if got.status < 200 or got.status > 299 then
    return nil, url .. ": HTTP " .. tostring(got.status)
  end
  return got.body, ""
end

--- How [`refresh.Dataset`]'s `older` says that `what` of version `now` is older than the binary's, of version `was`.
local function stale(what: string, now: string, was: string): string
  return ("the %s's version %s is older than the binary's %s: a stale or replayed copy would drop what the binary holds")
    :format(what, now, was)
end

--- Returns whether the CA bundle of `kind` and `at` ([`cacert_order`]) is older than `was_kind` and `was_at`, or nil
--- when they cannot be compared. [`refresh.pinned_nss`] orders an NSS release against a dated bundle when the pin
--- lies between them. A release at or after the pin is newer than a bundle dated before the pin's release. A release
--- at or before the pin is older than a bundle dated after Firefox shipped the pin.
local function cacert_before(kind: string, at: integer, was_kind: string, was_at: integer): boolean?
  if kind == "" or was_kind == "" then return nil end
  if kind == was_kind then return at < was_at end
  local _, pin = cacert_order(refresh.pinned_nss.version)
  local _, released = cacert_order(refresh.pinned_nss.released)
  local _, shipped = cacert_order(refresh.pinned_nss.shipped)
  local nss, date = if kind == "nss" then at else was_at end, if kind == "nss" then was_at else at end
  if nss >= pin and date < released then return kind == "date" end
  if nss <= pin and date > shipped then return kind == "nss" end
  return nil
end

--- [`refresh.Dataset`]'s `older` for CA roots. Refuses an older bundle so it cannot trust a root Mozilla dropped. A
--- file may have no version (such as certdata.txt), or an NSS release and a dated bundle may have no order
--- ([`cacert_before`]). In those cases it accepts the bundle with a note that its age is unknown. It also accepts
--- with a note a bundle no older than the last known version when the binary's own file had no version, because the
--- binary's file may be newer than both.
function refresh.cacert_older(now: string, was: string): (string, string)
  local kind, at = cacert_order(now)
  local was_kind, was_at = cacert_order(was)
  local before = cacert_before(kind, at, was_kind, was_at)
  if before == false and was:find("^sha256:") ~= nil then
    return "", "it may be older than the binary's " .. was .. ": the binary records no version, only the last one known"
  end
  if before == nil then
    return "", "it may be older than the binary's " .. was .. ": the two versions cannot be compared"
  end
  return if before then stale("CA bundle", now, was) else "" end, ""
end

--- [`refresh.Dataset`]'s `unnamed` for CA roots. Records `sha256:<digest>+<version>` with the last known `<version>`,
--- so a later refresh still refuses bundles older than that version.
function refresh.cacert_unnamed(sha256: string, was: string): string
  local known = was:match("^sha256:%x+%+(.+)$") or was
  local kind, _ = cacert_order(known)
  return if kind == "" then sha256 else sha256 .. "+" .. known end
end

local cacert: refresh.Dataset = {
  name = "cacert",
  older = refresh.cacert_older,
  unnamed = refresh.cacert_unnamed,
  fetch = function(scratch: string): refresh.Source?, string
    -- Every page: GitHub lists at most 100 refs a page, in name order,
    -- and the newest release is not the last name.
    local pages: mut {string} = {}
    local page: string? = nss_tags
    while page ~= nil do
      if #pages == 50 then
        return nil, nss_tags .. ": lists more than 50 pages of tags"
      end
      local got, trouble = Http.get(page, { timeout_ns = Clock.seconds(60), headers = github_headers, roots = refresh.fetching().roots })
      if got == nil then
        return nil, page .. ": " .. tostring(trouble)
      end
      if got.status < 200 or got.status > 299 then
        return nil, page .. ": HTTP " .. tostring(got.status)
      end
      pages[#pages + 1] = got.body
      page = refresh.next_page(got.headers["link"])
    end
    local refs = table.concat(pages, "\n")
    local tag = refresh.newest_nss(refs)
    if tag == nil then
      return nil, nss_tags .. ": names no NSS release"
    end
    -- By the tag's name, which keeps naming these bytes after a newer
    -- release, so the recorded URL names what the binary holds.
    local url = nss_certdata:format(tag)
    local text, fetch_trouble = fetch_text(url)
    if text == nil then
      return nil, fetch_trouble
    end
    local path = scratch .. "/certdata.txt"
    local written, write_trouble = Fs.write(path, text)
    if not written then
      return nil, tostring(write_trouble)
    end
    return { path = path, url = url, version = tag, sha256 = Hash.hex_sha256(text) }, ""
  end,
  read = function(path: string, _scratch: string): refresh.Release?, string
    local text, trouble = Fs.read(path)
    if text == nil then
      return nil, tostring(trouble)
    end
    local found, parse_trouble = roots.parse(text)
    if found == nil then
      return nil, path .. ": " .. parse_trouble
    end
    if #found == 0 then
      return nil, path .. ": holds no certificate"
    end
    -- Skip and list any root the TLS stack cannot read, matching what [`core/trust.c`] drops on load. That way a
    -- bundle with one unreadable root still refreshes the rest. A bundle with no readable roots would leave a binary
    -- trusting nothing.
    local distinct: mut {string:boolean} = {}
    local readable: mut {roots.Root} = {}
    local left_out: mut {string} = {}
    local count = 0
    for i, one in ipairs(found) do
      local ok, why = Http.check_certificate(one.der)
      if not ok then
        left_out[#left_out + 1] = ("certificate %d (%s): %s"):format(i, one.label, tostring(why))
      else
        readable[#readable + 1] = one
        local digest = Hash.sha256(one.der)
        if distinct[digest] ~= true then
          distinct[digest] = true
          count = count + 1
        end
      end
    end
    if #readable == 0 then
      return nil, path .. ": no certificate the TLS stack can read: " ..
        assert(left_out[1], "an unreadable bundle must have left out at least one certificate")
    end
    return {
      -- A PEM bundle curl published names its date; certdata.txt names
      -- no version of its own, which its fetch knows by the tag.
      version = refresh.cacert_date(text) or "",
      count = count,
      left_out = left_out,
      write = function(db: Sqlite.Handle): boolean, string
        -- A binary built before the table held distrust dates: its core
        -- reads only `der`, and takes the column as it comes.
        local columns, column_trouble = db:rows(
          "SELECT 1 FROM pragma_table_info('ca_roots') WHERE name = 'distrust_after'")
        if columns == nil then
          return false, tostring(column_trouble)
        end
        if #columns == 0 then
          local added, add_trouble = db:exec(
            "ALTER TABLE ca_roots ADD COLUMN distrust_after TEXT NOT NULL DEFAULT ''")
          if not added then
            return false, tostring(add_trouble)
          end
        end
        local cleared, clear_trouble = db:exec("DELETE FROM ca_roots")
        if not cleared then
          return false, tostring(clear_trouble)
        end
        return roots.put(db, "", readable)
      end,
    }, ""
  end,
}

local revocations: refresh.Dataset = {
  name = "onecrl",
  older = function(version: string, carried: string): (string, string)
    -- Timestamps, which only grow.
    local now, was = math.tointeger(tonumber(version)), math.tointeger(tonumber(carried))
    if now == nil then
      return ("the changeset's version %s is not a number: it cannot be compared with the binary's %s"):format(
        version, carried), ""
    end
    return if was ~= nil and now < was then stale("changeset", version, carried) else "" end, ""
  end,
  fetch = function(scratch: string): refresh.Source?, string
    local text, trouble = fetch_text(onecrl_feed .. "?_expected=0")
    if text == nil then
      return nil, trouble
    end
    local timestamp = onecrl.timestamp(text)
    if timestamp == nil then
      return nil, onecrl_feed .. ": names no timestamp for its state"
    end
    -- Checked as Firefox checks it, so that a binary revokes only what Mozilla signed: the chain from Mozilla's
    -- CDN alone, under its content-signing root. A file named by --onecrl is the caller's, and read as it is.
    local chain_url, chain_why = onecrl.chain_url(text)
    if chain_url == nil then
      return nil, onecrl_feed .. ": " .. chain_why
    end
    local chain, chain_trouble = fetch_text(chain_url)
    if chain == nil then
      return nil, chain_trouble
    end
    local signed, signed_trouble = onecrl.check(text, chain)
    if not signed then
      return nil, onecrl_feed .. ": " .. tostring(signed_trouble)
    end
    local path = scratch .. "/onecrl.json"
    local written, write_trouble = Fs.write(path, text)
    if not written then
      return nil, tostring(write_trouble)
    end
    return { path = path, url = onecrl_feed .. "?_expected=" .. timestamp, version = timestamp,
      sha256 = Hash.hex_sha256(text) }, ""
  end,
  read = function(path: string, _scratch: string): refresh.Release?, string
    local text, trouble = Fs.read(path)
    if text == nil then
      return nil, tostring(trouble)
    end
    local found, parse_trouble = onecrl.parse(text)
    if found == nil then
      return nil, path .. ": " .. parse_trouble
    end
    return {
      version = onecrl.timestamp(text) or "",
      count = #found,
      left_out = {},
      write = function(db: Sqlite.Handle): boolean, string
        local cleared, clear_trouble = db:exec("DELETE FROM ca_revoked")
        if not cleared then
          return false, tostring(clear_trouble)
        end
        return onecrl.put(db, "", found)
      end,
    }, ""
  end,
}

--- The sha256 of `zones`: see [`refresh.zones_sha256`].
function refresh.zones_sha256(zones: {string:string}): string
  local names: mut {string} = {}
  for name in pairs(zones) do
    names[#names + 1] = name
  end
  table.sort(names)
  local parts: mut {string} = {}
  for _, name in ipairs(names) do
    local data = zones[name] or ""
    parts[#parts + 1] = name .. "\0" .. tostring(#data) .. "\0" .. data
  end
  return Hash.hex_sha256(table.concat(parts))
end

--- Non-zone files shipped beside zones in a system's tzdata. Skipped silently.
local zoneinfo_extras <const>: {string:boolean} = {
  ["tzdata.zi"] = true, ["leapseconds"] = true, ["leap-seconds.list"] = true, ["SECURITY"] = true,
  ["+VERSION"] = true,
}

--- The most bytes a file of a zoneinfo directory may hold to be read as a
--- zone: the largest TZif file of a release is a few KiB.
local ZONE_MOST_BYTES <const> = 1024 * 1024

--- Whether the link `link`, a path under a directory, leads to `target`
--- inside that directory: a relative target that climbs no higher than
--- the directory. An absolute target is outside.
local function link_inside(link: string, target: string): boolean
  if target:sub(1, 1) == "/" then
    return false
  end
  local parts: mut {string} = {}
  for part in link:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  parts[#parts] = nil
  for part in target:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then
        return false
      end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return true
end

--- Returns the zones in `db` that `zones` lacks as one line, or nil if none are missing. A release can hold fewer
--- aliases than the binary (Debian puts `US/*` and others in tzdata-legacy), and a program that names one would find
--- it gone.
local function zones_lacking(db: Sqlite.Handle, zones: {string:string}): string?, string
  local carried, trouble = work.zoneinfo_of(db)
  if carried == nil then
    return nil, trouble
  end
  local lacking: mut {string} = {}
  for name in pairs(carried) do
    if zones[name] == nil then
      lacking[#lacking + 1] = name
    end
  end
  if #lacking == 0 then
    return nil, ""
  end
  table.sort(lacking)
  local shown: mut {string} = {}
  for i = 1, math.min(#lacking, 10) do
    shown[i] = lacking[i]
  end
  local more = if #lacking > #shown then (" and %d more"):format(#lacking - #shown) else "" end
  return ("%s the binary carried, which this release lacks: %s%s"):format(
    plural.count(#lacking, "zone"), table.concat(shown, ", "), more), ""
end

--- Writes `zones` as the `zoneinfo` table of `db`, adding to `left_out`
--- the zones the binary carried that `zones` lacks.
local function write_zones(db: Sqlite.Handle, zones: {string:string}, left_out: mut {string}): boolean, string
  local lacking, trouble = zones_lacking(db, zones)
  if trouble ~= "" then
    return false, trouble
  end
  if lacking ~= nil then
    left_out[#left_out + 1] = lacking
  end
  return work.write_zones(db, zones)
end

--- Reads the zones from an unpacked tzdata directory `dir` (such as /usr/share/zoneinfo). Maps each TZif file by its
--- relative path, following symlinks with [`Fs.walk`] (`follow`), like [`work.read_zoneinfo`]. A `posix -> .` loop
--- stops there, and a link leading outside `dir` is skipped and listed. Its version comes from the `# version` line
--- of `tzdata.zi`, else `+VERSION` (macOS), or none. Skips `posix`, `right`, `localtime` (the host's own zone),
--- `posixrules`, `.tab` files and `zoneinfo_extras`. Any other non-TZif file is skipped and listed. A TZif file
--- [`cosmic.time`] cannot read refuses the release.
local function zoneinfo_release(dir: string): refresh.Release?, string
  local left_out: mut {string} = {}
  local names, trouble = Fs.walk(dir, {
    follow = true,
    skip = function(relative: string, _name: string, kind: Fs.Kind): boolean
      if relative == "posix" or relative == "right" or relative == "localtime" or relative == "posixrules" then
        return true
      end
      if kind == "link" then
        local target, _ = Fs.readlink(dir .. "/" .. relative)
        if target == nil or not link_inside(relative, target) then
          left_out[#left_out + 1] = relative .. ": links outside the directory"
          return true
        end
      end
      return false
    end,
  })
  if names == nil then
    return nil, dir .. ": " .. tostring(trouble)
  end
  local zones: mut {string:string} = {}
  local count = 0
  for _, name in ipairs(names) do
    local stat, _ = Fs.stat(dir .. "/" .. name)
    local extra = zoneinfo_extras[name] ~= nil or name:match("%.tab$") ~= nil
    if not extra and stat ~= nil and stat.size > ZONE_MOST_BYTES then
      local why = ("%s: %s, too many for a zone"):format(name, plural.count(stat.size, "byte"))
      left_out[#left_out + 1] = why
    elseif not extra then
      local data, read_trouble = Fs.read(dir .. "/" .. name)
      if data == nil then
        return nil, tostring(read_trouble)
      end
      if data:sub(1, 4) ~= "TZif" then
        left_out[#left_out + 1] = name .. ": not a TZif file"
      else
        local _, why = Time.zone_from_tzif(data, name)
        if why ~= nil then
          return nil, ("%s: zone %s: %s"):format(dir, name, why)
        end
        zones[name] = data
        count = count + 1
      end
    end
  end
  if count == 0 then
    return nil, dir .. ": no zones: not a zoneinfo directory"
  end
  local version = ""
  local zi, _ = Fs.read(dir .. "/tzdata.zi")
  local named, _ = Fs.read(dir .. "/+VERSION")
  if zi ~= nil then
    version = zi:match("^# version (%S+)") or ""
  elseif named ~= nil then
    version = named:match("^%s*(%S+)") or ""
  end
  return {
    version = version,
    count = count,
    left_out = left_out,
    sha256 = refresh.zones_sha256(zones),
    write = function(db: Sqlite.Handle): boolean, string
      return write_zones(db, zones, left_out)
    end,
  }, ""
end

local tzdata: refresh.Dataset = {
  name = "tzdata",
  fetch = function(scratch: string): refresh.Source?, string
    local index, trouble = fetch_text(tzdata_index)
    if index == nil then
      return nil, trouble
    end
    local source, release_trouble = refresh.tzdata_release(index)
    if source == nil then
      return nil, release_trouble
    end
    source.path = scratch .. "/tzdata-sdist"
    local ok, download_trouble = Http.download(source.url, source.path,
      { timeout_ns = Http.FOREVER, digests = { ["sha256"] = source.sha256 }, roots = refresh.fetching().roots })
    if not ok then
      return nil, source.url .. ": " .. tostring(download_trouble)
    end
    return source, ""
  end,
  -- A path that is a directory is a zoneinfo tree ([`zoneinfo_release`]);
  -- any other, the sdist PyPI publishes.
  read = function(path: string, scratch: string): refresh.Release?, string
    local status, status_trouble = Fs.status(path)
    if status == nil then
      return nil, path .. ": " .. tostring(status_trouble)
    end
    if status.is_dir then
      return zoneinfo_release(path)
    end
    local entries, trouble = Archive.list(path)
    if entries == nil then
      return nil, path .. ": " .. trouble.message
    end
    -- The sdist's one top directory names its version.
    local version: string? = nil
    for _, entry in ipairs(entries) do
      local path_in = entry.path
      while path_in:sub(1, 2) == "./" do
        path_in = path_in:sub(3):gsub("^/+", "")
      end
      version = path_in:match("^tzdata%-([%w%.]+)/src/tzdata/zoneinfo/")
      if version ~= nil then
        break
      end
    end
    if version == nil then
      return nil, path .. ": not a tzdata sdist: no tzdata-<version>/src/tzdata/zoneinfo/"
    end
    local rules = refresh.tzdata_rules
    local files, keep_trouble = Vendor.kept({ url = "", sha256 = "", sha3_256 = "", signature = "", signer = "",
      file = "", feed = "", chain = "", chains = "", chain_sha256 = "", strip = rules.strip:format(version), keep = rules.keep,
      drop = rules.drop }, entries)
    if files == nil then
      return nil, path .. ": " .. keep_trouble
    end
    local into = scratch .. "/tzdata"
    local extracted, extract_trouble = Archive.extract(path, into, {
      filter = function(entry: string): boolean
        return files[entry] ~= nil
      end,
    })
    if extracted == nil then
      return nil, path .. ": " .. tostring(extract_trouble)
    end
    local left_out: mut {string} = {}
    local zones: mut {string:string} = {}
    local count = 0
    for entry, under in pairs(files) do
      local data, read_trouble = Fs.read(into .. "/" .. entry)
      if data == nil then
        return nil, tostring(read_trouble)
      end
      local name = under:gsub("^zoneinfo/", "")
      local _, why = Time.zone_from_tzif(data, name)
      if why ~= nil then
        return nil, ("%s: zone %s: %s"):format(path, name, why)
      end
      -- `./a` and `a` in one archive land on one file: one zone.
      if zones[name] == nil then
        count = count + 1
      end
      zones[name] = data
    end
    return {
      version = version,
      count = count,
      left_out = left_out,
      write = function(db: Sqlite.Handle): boolean, string
        return write_zones(db, zones, left_out)
      end,
    }, ""
  end,
}

refresh.datasets = { cacert, revocations, tzdata }

--- The release a binary records of a dataset: its `version`, the `url` it
--- came from and its `sha256`.
local record Recorded
  version: string
  url: string
  sha256: string
end

--- What the binary records of the release it carries of `name`.
local function recorded(db: Sqlite.Handle, name: string): Recorded?, string
  local rows, trouble = db:rows(
    "SELECT version, url, sha256, patches FROM components WHERE name = ?1", { bind.text(name) })
  if rows == nil then
    return nil, tostring(trouble)
  end
  local first = rows[1]
  if first == nil then
    return nil, "the binary records no " .. name .. " component: it was built before cosmic carried one, " ..
      "and its core reads none"
  end
  -- A release as upstream publishes it would lose what cosmic changed.
  if first:text(4) ~= "" then
    return nil, "the binary's " .. name .. " carries cosmic's patches, which a refresh cannot apply"
  end
  return { version = first:text(1), url = first:text(2), sha256 = first:text(3) }, ""
end

--- Replaces `dataset`'s rows in `db` with the release at `source` and
--- records it. Returns one line saying what changed.
local function apply(db: Sqlite.Handle, dataset: refresh.Dataset, source: refresh.Source,
                     scratch: string): string?, string
  local unpack_into = scratch .. "/" .. dataset.name
  local made_dir, dir_trouble = Fs.mkdirs(unpack_into)
  if not made_dir then
    return nil, tostring(dir_trouble)
  end
  local release, read_trouble = dataset.read(source.path, unpack_into)
  if release == nil then
    return nil, read_trouble
  end
  local sha256 = release.sha256
  if sha256 == nil then
    local bytes, trouble = Fs.read(source.path)
    if bytes == nil then
      return nil, tostring(trouble)
    end
    sha256 = Hash.hex_sha256(bytes)
  end
  local was, was_trouble = recorded(db, dataset.name)
  if was == nil then
    return nil, was_trouble
  end
  local version, url, note = was.version, was.url, ""
  if sha256 ~= was.sha256 then
    version = if source.version ~= "" then source.version else release.version end
    local named = version ~= ""
    if not named then
      version = "sha256:" .. sha256:sub(1, 12)
    end
    url = if source.url ~= "" then source.url else "file:" .. Fs.basename(source.path) end
    local older = dataset.older
    if older ~= nil then
      local why, unordered = older(version, was.version)
      if why ~= "" then return nil, why end
      note = unordered
    end
    local unnamed = dataset.unnamed
    if not named and unnamed ~= nil then version = unnamed(version, was.version) end
  end
  local made, made_trouble = db:transact(function(): (true) | (nil, Failure)
    local written, write_trouble = release.write(db)
    if not written then
      return nil, Failure.new(write_trouble)
    end
    -- sha3_256 is left as it was: no dataset's upstream publishes one,
    -- and a binary older than that column has none to set.
    return db:run(
      "UPDATE components SET version = ?1, url = ?2, sha256 = ?3 WHERE name = ?4",
      { bind.text(version), bind.text(url), bind.text(sha256), bind.text(dataset.name) })
  end)
  if not made then
    return nil, tostring(made_trouble)
  end
  local change = if sha256 == was.sha256 then version .. " (as it was)" else was.version .. " -> " .. version end
  local line = ("%s %s, %s"):format(dataset.name, change, plural.count(release.count, "row"))
  if note ~= "" then line = line .. "\n  " .. note end
  for _, why in ipairs(release.left_out) do
    line = line .. "\n  left out " .. why
  end
  return line, ""
end

--- Whether `a` and `b` name the same file: never true when either is
--- missing.
function refresh.same_file(a: string, b: string): boolean
  local sa, _ = Fs.stat(a)
  local sb, _ = Fs.stat(b)
  return sa ~= nil and sb ~= nil and sa.dev == sb.dev and sa.ino == sb.ino
end

--- Writes the executable at `binary` to `out`, replacing each dataset in `chosen` from `sources[name]` (a file path)
--- or by fetching upstream when nil. Returns one line per dataset saying what changed. With `every`, a dataset with
--- no component in the binary (built before cosmic carried it, whose core reads none) is skipped with a note.
--- Otherwise a missing component refuses the refresh.
function refresh.binary(binary: string, out: string, chosen: {refresh.Dataset},
                        sources: {string:string}, every?: boolean,
                        held?: raw_store.ArtifactFile): {string}?, string
  local bytes: string? = nil
  local trouble: Failure? = nil
  if held ~= nil then bytes = held.bytes else bytes, trouble = Fs.read(binary) end
  if bytes == nil then
    return nil, tostring(trouble)
  end
  local split, split_trouble = artifact.intact(bytes)
  if split == nil then
    return nil, binary .. ": " .. split_trouble
  end
  local parts: artifact.Split = split
  local mode = 0x1ed
  if held ~= nil then
    mode = held.mode & 0x1ff
  else
    local st, _ = Fs.stat(binary)
    if st ~= nil then
      mode = st.mode & 0x1ff
    end
  end
  local made_scratch, scratch_trouble = Fs.mkdtemp("cosmic-refresh-")
  if made_scratch == nil then
    return nil, tostring(scratch_trouble)
  end
  local scratch: string = made_scratch
  local lines: mut {string} = {}
  local function write(): string
    local path = scratch .. "/carried.db"
    local written, write_trouble = Fs.write(path, parts.database)
    if not written then
      return tostring(write_trouble)
    end
    -- Not defensive: the copy keeps the binary's schema cookie, which is
    -- written back below, and only this file's own SQL runs on it.
    local opened, open_trouble = Sqlite.open(path, { writable = true, defensive = false })
    if opened == nil then
      return tostring(open_trouble)
    end
    local db: Sqlite.Handle = opened
    local function done(why: string): string
      local _, _ = db:close()
      return why
    end
    local skipped: mut {string:boolean} = {}
    if every == true then
      for _, dataset in ipairs(chosen) do
        local has, has_trouble = db:rows("SELECT 1 FROM components WHERE name = ?1",
          { bind.text(dataset.name) })
        if has == nil then
          return done(tostring(has_trouble))
        end
        if #has == 0 then
          skipped[dataset.name] = true
          lines[#lines + 1] = dataset.name .. ": none: the binary was built before cosmic carried one"
        end
      end
    end
    local applying: mut {refresh.Dataset} = {}
    for _, dataset in ipairs(chosen) do
      if skipped[dataset.name] == nil then
        applying[#applying + 1] = dataset
      end
    end
    for _, dataset in ipairs(applying) do
      local source: refresh.Source
      local given = sources[dataset.name]
      if given ~= nil then
        source = { path = given, url = "", version = "", sha256 = "" }
      else
        local fetched, fetch_trouble = dataset.fetch(scratch)
        if fetched == nil then
          -- The fetch trusts this binary's own roots, which may be the
          -- stale data being replaced.
          return done(("%s: %s; --%s <file> reads a release with no network"):format(
            dataset.name, fetch_trouble, dataset.name))
        end
        source = fetched
      end
      local line, apply_trouble = apply(db, dataset, source, scratch)
      if line == nil then
        return done(dataset.name .. ": " .. apply_trouble)
      end
      lines[#lines + 1] = line
    end
    -- Every database a build writes is vacuumed so the file is a function of its rows. A vacuum sets the schema
    -- cookie one higher than the source's, though no row here moved it. Subtract one first so the copy keeps the
    -- binary's cookie.
    local cookie, cookie_trouble = db:rows("PRAGMA schema_version")
    if cookie == nil then
      return done(tostring(cookie_trouble))
    end
    local cookie_row = cookie[1]
    local cookie_value = if cookie_row ~= nil then cookie_row:integer(1) else nil end
    if cookie_value == nil then
      return done("PRAGMA schema_version answered no integer")
    end
    local kept, keep_trouble = db:exec("PRAGMA schema_version = " .. tostring(cookie_value - 1))
    if not kept then
      return done(tostring(keep_trouble))
    end
    local copied, copy_trouble = db:snapshot(scratch .. "/refreshed.db")
    if not copied then
      return done(tostring(copy_trouble))
    end
    done("")
    local database, read_trouble = Fs.read(scratch .. "/refreshed.db")
    if database == nil then
      return tostring(read_trouble)
    end
    local program, join_trouble = artifact.rejoin(parts, database)
    if program == nil then
      return join_trouble
    end
    local published, publish_trouble = Fs.write(out, program, mode)
    if not published then
      return tostring(publish_trouble)
    end
    return ""
  end
  local failure = write()
  local _, _ = Fs.remove_tree(scratch)
  if failure ~= "" then
    return nil, failure
  end
  return lines, ""
end

return refresh
