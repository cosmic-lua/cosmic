--- `cosmic refresh`: a copy of a cosmic binary whose data is newer.
---
--- A binary carries data the build read from the tree -- the CA roots
--- it trusts ([`internal.build.roots`]), the time zones [`cosmic.time`] falls back
--- on -- and that data goes stale on its own schedule, not the code's.
--- This rewrites the database an executable carries ([`artifact.split`])
--- with each dataset replaced from a newer release, and puts it back
--- behind the same head -- launcher, cores and manifest byte for byte --
--- in a new file: the tool itself by default, or any program `cosmic
--- build` wrote (`--binary`), since both carry the same tables. The
--- binary it reads is never written.
---
--- Each dataset is one entry of `datasets`: the component its
--- release is recorded under in the bill of materials ([`internal.build.bom`]),
--- how to fetch the newest release upstream, and how to read one --
--- fetched, or a file given on the command line -- into the rows the
--- binary carries. It is read with the very functions a boot reads the
--- tree's own copy with ([`roots.put`], [`work.write_zones`],
--- [`Vendor.kept`] under the PIN's rules), so a release refreshed in makes
--- the table a build from that release would have. Every row is checked
--- before anything is written: a certificate the TLS stack cannot read
--- ([`Http.check_certificate`], as [`core/trust.c`] reads each root), or a
--- zone [`cosmic.time`] cannot read, refuses the release.
---
--- The component's row records the release: its version, where it came
--- from and its sha256. A release whose sha256 is the one already
--- recorded is the same bytes, so its version and origin stand as they
--- were, and the table comes out as it was.

local Archive = require("cosmic.archive")
local Verb = require("cmd.cosmic.help.refresh")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Defer = require("cosmic.defer")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Proc = require("cosmic.proc")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local Vendor = require("internal.build.vendor")
local artifact = require("internal.build.artifact")
local type raw_store = require("internal.cosmic.store")
local bind = require("internal.build.bind")
local clock = require("internal.build.clock")
local onecrl = require("internal.build.onecrl")
local roots = require("internal.build.roots")
local work = require("internal.build.work")

local logger = require("internal.build.logger")
local log = logger.log
local verb_spec = require("cmd.cosmic.verb_spec")
local plural = require("internal.build.plural")

local record refresh
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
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
    --- The sha256 a release read from a directory goes by, as hex: of
    --- its rows, as [`refresh.zones_sha256`] takes them. nil for a
    --- release in one file, which goes by that file's.
    sha256?: string
    --- Replaces the dataset's rows in the database `db` with these.
    write: function(db: Sqlite.Handle): boolean, string
  end

  --- One dataset a binary carries that a refresh can replace.
  record Dataset
    --- The component its release is recorded under, and the option
    --- (`--<name>`) that names a file to read it from.
    name: string
    --- The newest release upstream, fetched into the directory given.
    fetch: function(scratch: string): refresh.Source?, string
    --- The release in the file (or for tzdata, the directory) at
    --- `path`, read and checked; `scratch` is a directory it may unpack
    --- into.
    read: function(path: string, scratch: string): refresh.Release?, string
    --- Whether its versions are integers that only grow (OneCRL's
    --- timestamps): a release whose version is lower than the one the
    --- binary records is refused, fetched or given, since it replaces
    --- the dataset whole, and a stale or replayed copy would drop what
    --- the newer one holds.
    ordered?: boolean
  end

  --- Which of an archive's files a vendored tree keeps, as its PIN
  --- says: `strip` holds a `%s` for the release's version.
  record Rules
    strip: string
    keep: {string}
    drop: {string}
  end

  --- The sha256 of `zones`, a zone's data by its name, as hex: of each
  --- zone in name order, its name, a NUL, its length in decimal, a NUL
  --- and its data. A release read from a directory goes by it.
  zones_sha256: function(zones: {string:string}): string

  --- What [`vendor/tzdata/PIN`] keeps of the sdist.
  mut tzdata_rules: Rules
  --- Every dataset a refresh can replace, in the order it replaces them.
  mut datasets: {Dataset}
end

--- Where NSS's release tags are listed, and where each release's
--- certdata.txt -- Mozilla's root store, with its trust bits and
--- distrust dates -- is served by its tag.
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

--- The date of the Mozilla data a bundle curl published holds, as
--- `YYYY-MM-DD` -- what names it on curl.se -- read from the line
--- `## Certificate data from Mozilla as of: Thu Aug 13 03:12:01 2026 GMT`
--- at its head; nil when it has no such line.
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

--- The URL of the page after this one, by the `Link` header GitHub
--- responds to a paginated listing with (`<url>; rel="next"`), or nil
--- on the last page.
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

--- The newest NSS release among the tags `refs` lists (GitHub's
--- matching-refs JSON): the `NSS_<major>_<minor>[_<patch>]_RTM` tag of the
--- greatest version, or nil when it lists none.
function refresh.newest_nss(refs: string): string?
  local newest: string? = nil
  local best = -1
  for tag in refs:gmatch('"ref"%s*:%s*"refs/tags/(NSS_[%d_]+_RTM)"') do
    local major, minor, patch = tag:match("^NSS_(%d+)_(%d+)_?(%d*)_RTM$")
    -- One number orders them: no part of a version reaches 1000.
    local key = (math.tointeger(tonumber(major)) or -1) * 1000000 +
      (math.tointeger(tonumber(minor)) or 0) * 1000 + (math.tointeger(tonumber(patch)) or 0)
    if major ~= nil and key > best then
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

--- The newest sdist of `tzdata` PyPI's JSON description names: its
--- version, URL and sha256.
function refresh.tzdata_release(text: string): refresh.Source?, string
  local index, trouble = INDEX:decode_into(text)
  if index == nil then
    return nil, "PyPI's description of tzdata: " .. trouble
  end
  if not index.info.version:match("^[%w%.]+$") then
    return nil, "PyPI's description of tzdata names an odd version: " .. index.info.version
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

--- How every fetch of a refresh trusts its server: by the minimal roots
--- ([`Http.minimal_roots`]), and $SSL_CERT_FILE's as every request but
--- one choosing "none" does (an intercepting proxy's CA), not every root
--- the running binary carries, since what it fetches is what a binary
--- trusts next, and nothing checks it but the connection it came over.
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

local cacert: refresh.Dataset = {
  name = "cacert",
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
    -- A root the TLS stack cannot read is one [`core/trust.c`] drops as it
    -- loads them: left out here too, and named, so a bundle with one
    -- root this build cannot read still refreshes the rest. A bundle
    -- with none it can read would leave a binary trusting nothing.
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
        assert(left_out[1], "a bundle holding a certificate that none is readable of left one out")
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
  ordered = true,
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

--- The files of a zoneinfo directory that are no zone, which a system's
--- tzdata ships beside its zones: left out with no word.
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

--- The zones `db` carries that `zones` lacks, as one line, or nil when
--- it lacks none: a release can hold fewer aliases than the binary's
--- (Debian puts `US/*` and others in tzdata-legacy), and a program
--- that names one would find it gone.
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

--- The zones of the directory at `dir`, an unpacked tzdata as a system
--- keeps one (/usr/share/zoneinfo): each TZif file under it by its path
--- there, an alias a link holds as the zone it leads to ([`Fs.walk`]
--- with `follow`, as [`work.read_zoneinfo`] walks; a `posix -> .` loop
--- ends there; a link that leads out of `dir` is left out and named).
--- Its version is the `# version` line of its `tzdata.zi`, else its
--- `+VERSION` file's (macOS), or none. The `posix` and `right` trees, `localtime` (the host's own
--- zone) and `posixrules` are no zones of the database, and neither is
--- a `.tab` file or a file named in `zoneinfo_extras`; another file
--- that is no TZif one is left out and named. A TZif file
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
          left_out[#left_out + 1] = relative .. ": a link out of the directory"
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
        left_out[#left_out + 1] = name .. ": no TZif file"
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
    return nil, dir .. ": no zone: not a zoneinfo directory"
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
      return nil, path .. ": " .. tostring(trouble)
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
    local files, keep_trouble = Vendor.kept({ url = "", sha256 = "", sha3_256 = "", file = "", feed = "",
      chain = "", chains = "", chain_sha256 = "", strip = rules.strip:format(version), keep = rules.keep,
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
  local version, url = was.version, was.url
  if sha256 ~= was.sha256 then
    version = if source.version ~= "" then source.version else release.version end
    if version == "" then
      version = "sha256:" .. sha256:sub(1, 12)
    end
    url = if source.url ~= "" then source.url else "file:" .. Fs.basename(source.path) end
    local now, then_ = math.tointeger(tonumber(version)), math.tointeger(tonumber(was.version))
    if dataset.ordered == true and now == nil then
      return nil, ("the changeset's version %s is no number: its order against the binary's %s is unknown"):format(
        version, was.version)
    end
    if dataset.ordered == true and then_ ~= nil and now ~= nil and now < then_ then
      return nil, ("the changeset's version %s is older than the binary's %s: a stale or replayed copy would " ..
        "drop what the binary's holds"):format(version, was.version)
    end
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

--- The executable at `binary` with each dataset of `chosen` replaced from its
--- source (`sources[name]`, a file, or fetched upstream when that is
--- nil), written to `out`. Returns a line per dataset saying what
--- changed. With `every`, a dataset the binary records no component for
--- -- one built before cosmic carried it, whose core reads none -- is
--- passed over, saying so; else that refuses the refresh.
function refresh.binary(binary: string, out: string, chosen: {refresh.Dataset},
                        sources: {string:string}, every?: boolean,
                        held?: raw_store.ArtifactFile): {string}?, string
  local bytes: string? = nil
  local trouble: Failure? = nil
  if held ~= nil then bytes = held.bytes else bytes, trouble = Fs.read(binary) end
  if bytes == nil then
    return nil, tostring(trouble)
  end
  local split, split_trouble = artifact.split(bytes)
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
      return path .. ": " .. tostring(open_trouble)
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
    -- Vacuumed, as every database a build writes is, so the file is a
    -- function of its rows. A vacuum writes the schema cookie one past
    -- the source's, which no row here moved: set back by one first, so
    -- the copy carries the cookie the binary did.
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
    local vacuumed, vacuum_trouble = db:run("VACUUM INTO ?1",
      { bind.text(scratch .. "/refreshed.db") })
    if not vacuumed then
      return done(tostring(vacuum_trouble))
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

--- `cosmic refresh`'s command line: see [`cmd.cosmic.help.refresh`].
local function run(argv: {string}): integer
  local started = Clock.monotonic_ns()
  -- A failure's complaint says why; only a run that passed is summarized.
  local function passed(detail: string): integer
    local _, _ = logger.summary("refresh", detail .. ", " .. clock.took(started))
    return 0
  end
  local refuse = Flags.refuser(Verb, "cosmic refresh", function(line: string)
    log:complain("refresh: " .. line)
  end)
  local parsed, parse_trouble = Flags.parse(argv, 2, assert(Verb.spec))
  if parsed == nil then
    return refuse(parse_trouble)
  end
  local out = parsed.values["-o"]
  if out == nil then
    return refuse("-o names the file to write")
  end
  if out == "-" then
    return refuse("-o names a file, not - (standard output), which takes the report of what changed")
  end
  local by_name: mut {string:refresh.Dataset} = {}
  for _, dataset in ipairs(refresh.datasets) do
    by_name[dataset.name] = dataset
  end
  local wanted: mut {string:boolean} = {}
  local sources: mut {string:string} = {}
  for _, word in ipairs(parsed.words) do
    if by_name[word] == nil then
      return refuse("no such dataset: " .. word)
    end
    wanted[word] = true
  end
  local one_read = Flags.one_stdin(parsed.values, { "--binary", "--cacert", "--onecrl", "--tzdata" })
  if one_read ~= "" then
    return refuse(one_read)
  end
  -- A file given as "-" is standard input, which is kept in a file of its own first: a dataset is read by path,
  -- an archive's members among them, and so is the binary.
  local spooled: Flags.Spool? = nil
  local _ <close> = Defer.new(function()
    local spool = spooled
    if spool ~= nil then spool:close() end
  end)
  -- A binary from standard input is written as one is run, mode 0755, which its copy keeps.
  local function from_stdin(name: string): string?, string
    local bytes, why = Flags.read("-")
    if bytes == nil then return nil, name .. ": " .. why end
    -- Named for the option, as the bill of materials records a file it read by its name ("file:cacert").
    local spool, spool_why = Flags.spool(bytes, name:sub(3), if name == "--binary" then 0x1ed else nil end)
    if spool == nil then return nil, name .. ": " .. spool_why end
    spooled = spool
    return spool.path, ""
  end
  for _, dataset in ipairs(refresh.datasets) do
    local given = parsed.values["--" .. dataset.name]
    if given == "-" then
      local spool_path, spool_why = from_stdin("--" .. dataset.name)
      if spool_path == nil then
        log:complain("refresh: " .. spool_why)
        return 1
      end
      given = spool_path
    end
    if given ~= nil then
      local path, trouble = Fs.absolute(given)
      if path == nil then
        log:complain("refresh: " .. tostring(trouble))
        return 1
      end
      sources[dataset.name] = path
      wanted[dataset.name] = true
    end
  end
  -- Neither a name nor a file: every dataset, from upstream.
  local chosen: mut {refresh.Dataset} = {}
  for _, dataset in ipairs(refresh.datasets) do
    if next(wanted) == nil or wanted[dataset.name] == true then
      chosen[#chosen + 1] = dataset
    end
  end
  local binary = parsed.values["--binary"]
  if binary == "-" then
    local spool_path, spool_why = from_stdin("--binary")
    if spool_path == nil then
      log:complain("refresh: " .. spool_why)
      return 1
    end
    binary = spool_path
  end
  -- The running binary is the file startup retained a descriptor on,
  -- where one is: a binary renamed over this one after launch -- a package
  -- upgrade -- is not refreshed in its place. Where none is retained, it
  -- is the file its path names.
  local held: raw_store.ArtifactFile? = nil
  if binary == nil then
    local running, trouble = Proc.executable()
    if running == nil then
      log:complain("refresh: " .. tostring(trouble))
      return 1
    end
    binary = running
    local file, _ = artifact.trusted_file(true)
    held = file
  end
  if refresh.same_file(binary, out) then
    log:complain("refresh: " .. out .. " is the binary it refreshes, which is never written")
    return 1
  end
  local lines, trouble = refresh.binary(binary, out, chosen, sources, next(wanted) == nil, held)
  if lines == nil then
    log:complain("refresh: " .. trouble)
    return 1
  end
  for _, line in ipairs(lines) do
    log:say(line)
  end
  return passed("wrote " .. out)
end

--- The `refresh` verb as [`cmd/cosmic/verb_list.tl`] lists it. What it copies is
--- a binary, not the tree, but its own code is the tree's: a stale tool
--- rebuilds first, as `bom` does.
refresh.spec = {
  name = "refresh",
  guide = "none: refreshes the vendored CA bundle for the tree's maintainers, described by `cosmic help refresh`",
  tests = { "cmd.cosmic.refresh_test", "cmd.cosmic.refresh_tool_test", "cmd.cosmic.refresh_store_test" },
  run = function(argv: {string}): integer return run(argv) end,
  bare = false,
  takes = "the datasets to fetch",
  fresh = true,
}

return refresh
