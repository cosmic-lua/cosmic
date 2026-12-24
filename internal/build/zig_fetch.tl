--- Downloads, verifies and unpacks the pinned zig release into its
--- install directory: what [`internal/build/zig.tl`] runs when the install is not
--- there yet.
---
---     cosmic --standalone internal/build/zig_fetch.tl <cache> <install> <version> <host> <sha256>
---
--- Like internal/build/zig.tl it runs standalone, on the bootstrap binary's own
--- embedded standard library, so it requires `cosmic.*` modules only.
--- It is a file apart so that what fetches and unpacks -- cosmic.http,
--- cosmic.archive and what they load -- is no part of internal/build/zig.tl's
--- import closure, which internal.build.c, and every test that reaches it, holds.
--- internal/build/zig.tl starts it as it starts [`internal/build/patch.tl`], only on a
--- cache miss.
---
--- The tarball `zig-<host>-<version>.tar.xz` is downloaded, checked by
--- [`Http.download`]'s `digests` option, from this project's copy of the
--- release, a few of zig's community mirrors and then
--- `https://ziglang.org/download/<version>/`, retried in rounds
--- ([`ZigFetch.sources`], [`ZigFetch.fetch`]). It goes into a uniquely
--- named scratch wrapper under `cache`, is extracted with
--- [`cosmic.archive`], and is renamed to `install`, tolerating a
--- concurrent winner, whose copy is the same bytes. The scratch directory
--- is removed on every path out, and one a dead process left behind is
--- removed by the next install after locking its owner file.
---
--- Where COSMIC_CACHE_SEED is an absolute path, it names another cosmic
--- cache directory, read alone, whose install of the same name (`zig/<name>`
--- there) is copied instead, with no download ([`ZigFetch.seeded`]): `cosmic
--- agent` names the person's own cache so, whose commands have a home, and so
--- a cache, of their own ([`cosmic.agent.policy`]).
---
--- It exits 0 once `<install>/zig` is in place. Otherwise it writes why
--- on stdout, for internal/build/zig.tl to report as its own trouble, and exits 1
--- (2 for words it cannot read). Each download it starts, and how it
--- ended, is a line on stderr, as is the unpacking: a slow link holds a
--- first build for minutes.

local Archive = require("cosmic.archive")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Log = require("cosmic.log")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local SECOND <const> = Clock.seconds(1)

local record ZigFetch
  --- What [`ZigFetch.fetch`] downloads with, pauses with (for
  --- nanoseconds), reads the time from (in nanoseconds) and tells of
  --- each attempt by: [`Http.download`], [`sys.nanosleep`],
  --- [`Clock.monotonic_ns`] and a line on stderr unless a test says
  --- otherwise.
  record Fetcher
    --- nil once the file came, else why not: one result, so the pinned
    --- release's [`Http.download`] (which fails with `false`) and this
    --- tree's (which fails with nil) both fit it.
    download: function(url: string, path: string, opts: Http.DownloadOptions): Failure?
    sleep: function(ns: integer)
    now: function(): integer
    say?: function(line: string)
  end
end

--- Where this project keeps its copies of zig's release tarballs: the
--- GitHub release `zig-<version>`, which zig-mirrors.yml's `copy` job
--- makes once bin/zig.pin on main names the version (ci/zig_copy.tl). It
--- is asked first: a host that reached GitHub for the bootstrap release
--- reaches it too, where a network may refuse the mirrors, and
--- ziglang.org may serve a few hundred KB/s. A version with no copy yet
--- costs an attempt a round.
local COPIES <const> = "https://github.com/cosmic-lua/cosmic/releases/download/zig-"

--- zig's community mirrors of `https://ziglang.org/download/`, copied
--- from https://ziglang.org/download/community-mirrors.txt on
--- 2026-12-16. zig-mirrors.yml fails each Monday where they differ
--- (ci/zig_mirrors.tl); refresh this list by copying that file's lines here. A
--- mirror may be down or lack a release, which costs an attempt each
--- when drawn, ziglang.org still ending every round. A mirror serves a
--- release's files flat, at `<mirror>/<name>`. No mirror is trusted:
--- each download is held to [`bin/zig.pin`]'s sha256, so a stale, broken
--- or hostile one costs an attempt and nothing more, and the minisign
--- signature zig publishes beside each file is not needed.
local MIRRORS <const>: {string} = {
  "https://pkg.hexops.org/zig",
  "https://zigmirror.hryx.net/zig",
  "https://zig.linus.dev/zig",
  "https://zig.squirl.dev",
  "https://zig.mirror.mschae23.de/zig",
  "https://ziglang.freetls.fastly.net",
  "https://zig.tilok.dev",
  "https://zig-mirror.tsimnet.eu/zig",
  "https://pkg.earth/zig",
  "https://fs.liujiacai.net/zigbuilds",
  "https://zigmirror.com",
  "https://zig.chainsafe.dev",
  "https://zig.savalione.com",
  "https://zig.bcr.ist",
  "https://zig.vortan.dev/zig",
  "https://pkg.alexrp.com/zig",
}

--- How many of `MIRRORS` one install tries before ziglang.org.
local MIRRORS_TRIED <const> = 4
--- How many times over the sources an install goes before it gives up.
local ROUNDS <const> = 3
--- The pause before round `n` is `(n - 1)` times this.
local BACKOFF_NS <const> = 2 * SECOND

--- What bounds the attempts, this project's copy counted as a mirror.
--- The limits are there to stop a slow or hostile mirror, not a slow
--- link, which slows every source alike:
---
--- - A mirror attempt gives up on no connection in 10 s, under 64 KiB/s
---   for 20 s straight, or no whole tarball in 3 minutes (a ~55 MB one
---   needs about 300 KiB/s on average), so a trickling mirror costs at
---   most 3 minutes. Mirror attempts and the pauses between rounds share
---   a 12-minute budget: none starts once it is spent, and each one's
---   limits are cut to what is left of it, so the mirrors together cost
---   at most about 12 minutes.
--- - The fallback, ziglang.org, keeps the 10 s connect limit and a
---   stall guard, under 1 KiB/s for 60 s, which catches a dead stream
---   and nothing slower, and no ceiling; the budget does not cut it, so
---   a slow link still installs. It is tried once a round, and once more, last, when the
---   budget runs out partway through the mirrors -- at most `ROUNDS`
---   times in all.
local CONNECT_TIMEOUT_NS <const> = 10 * SECOND
local MIRROR_LOW_SPEED_BYTES <const> = 64 * 1024
local MIRROR_LOW_SPEED_NS <const> = 20 * SECOND
local MIRROR_TIMEOUT_NS <const> = 3 * 60 * SECOND
local FALLBACK_LOW_SPEED_BYTES <const> = 1024
local FALLBACK_LOW_SPEED_NS <const> = 60 * SECOND
local BUDGET_NS <const> = 12 * 60 * SECOND

--- The URLs to fetch `name`, zig `version`'s release tarball, from, in
--- the order to try them: this project's copy, `MIRRORS_TRIED` of
--- `mirrors` in a random order (`random(n)` picks from 1 to n,
--- `math.random` by default), then ziglang.org.
---
--- zig asks automated downloaders, CI above all, to use the community
--- mirrors and keep ziglang.org, which is served on a budget, for last.
--- Shuffling spreads that load and keeps one dead mirror from being
--- every run's first attempt. ziglang.org comes last rather than never,
--- so a list gone stale still installs. Each mirror URL carries
--- `?source=cosmic`, which zig asks for so mirror operators can tell who
--- fetches.
function ZigFetch.sources(version: string, name: string, mirrors: {string},
                          random?: function(integer): integer): {string}
  local pick: function(integer): integer = function(n: integer): integer return math.random(n) end
  if random ~= nil then pick = random end
  local order: mut {string} = {}
  for _, mirror in ipairs(mirrors) do
    order[#order + 1] = mirror
  end
  for i = #order, 2, -1 do
    local j = pick(i)
    local at_i, at_j = order[i], order[j]
    if at_i ~= nil and at_j ~= nil and i ~= j then
      -- A swap by removal and insertion: an index write to the array would be a hole.
      table.remove(order, i)
      table.remove(order, j)
      table.insert(order, j, at_i)
      table.insert(order, i, at_j)
    end
  end
  local out: mut {string} = { COPIES .. version .. "/" .. name }
  for i, mirror in ipairs(order) do
    if i > MIRRORS_TRIED then break end
    out[#out + 1] = mirror .. "/" .. name .. "?source=cosmic"
  end
  out[#out + 1] = "https://ziglang.org/download/" .. version .. "/" .. name
  return out
end

--- How many downloads [`ZigFetch.fetch`] has tried.
local record Tally
  mut attempts: integer
end

local function real_sleep(ns: integer)
  local _, _ = sys.nanosleep(ns)
end

local function say_on_stderr(line: string)
  Log.new("bin/zig"):complain(line)
end

--- The options of one download, held to native nanosecond limits (no
--- rounding changes the budget) and, when given, to `sha256`.
function ZigFetch.limits(connect_ns: integer, low_speed_bytes: integer, low_speed_ns: integer,
                         timeout_ns: integer, sha256?: string): Http.DownloadOptions
  -- A community mirror's certificate may come from any CA Mozilla trusts,
  -- and the download is held to its sha256 whoever serves it, so it
  -- trusts every root rather than the minimal set a request trusts by
  -- default. For the same reason it takes a classical key exchange too: a
  -- mirror may offer no hybrid ML-KEM one.
  return { connect_timeout_ns = connect_ns, low_speed_bytes = low_speed_bytes,
    low_speed_ns = low_speed_ns, timeout_ns = timeout_ns, roots = "mozilla", classical = true,
    digests = if sha256 ~= nil then { ["sha256"] = sha256 } else nil end }
end

--- [`Http.download`] as a [`ZigFetch.Fetcher`] downloads, read at each call (a test may replace it).
local function http_download(url: string, path: string, opts: Http.DownloadOptions): Failure?
  local done, why = Http.download(url, path, opts)
  if done == true then return nil end
  return why
end

--- Downloads the file whose sha256 is `sha256` to `path` from the first
--- of `urls` that serves it, going over them up to `ROUNDS` times with a
--- growing pause between rounds. Every url but the last, this project's
--- copy among them, is held to the mirror limits and the budget; the
--- last is the fallback (ziglang.org), held only to a stall guard (see the limits above
--- `CONNECT_TIMEOUT_NS`). Once the budget is spent the mirrors are
--- skipped and the fallback is tried one last time.
---
--- Each attempt starts from no file at `path` ([`Http.download`] writes a
--- fresh temporary file and renames it into place only once the digest
--- matches). A mirror that served the wrong bytes is not asked again;
--- one that failed any other way is, in the next round. The fallback is
--- never barred: a transfer cut short without an error reads as a
--- mismatch too, and giving up the one source every list ends with on
--- that would make it fatal. When every attempt fails, the message names
--- each source, its last trouble and how long that attempt ran.
function ZigFetch.fetch(urls: {string}, path: string, sha256: string,
                        via?: ZigFetch.Fetcher): boolean, string
  local fetcher: ZigFetch.Fetcher = { download = http_download, sleep = real_sleep, now = Clock.monotonic_ns }
  if via ~= nil then fetcher = via end
  local download, sleep, now, say = fetcher.download, fetcher.sleep, fetcher.now, fetcher.say or say_on_stderr
  local deadline = now() + BUDGET_NS
  local last: mut {string:string} = {}
  local wrong: mut {string:boolean} = {}
  local tally: Tally = { attempts = 0 }
  local out_of_time = false

  --- nil once `url` is downloaded, else why not.
  local function attempt(url: string, opts: Http.DownloadOptions): Failure?
    tally.attempts = tally.attempts + 1
    local _, _ = Fs.remove(path)
    say("downloading " .. url)
    local started = now()
    local why = download(url, path, opts)
    local took = tostring((now() - started) // SECOND) .. " s"
    if why == nil then
      say("downloaded in " .. took)
      return nil
    end
    local trouble = tostring(why) .. " (after " .. took .. ")"
    say("that failed: " .. trouble)
    last[url] = trouble
    return why
  end

  local fallback = urls[#urls]
  for round = 1, ROUNDS do
    if round > 1 then
      sleep((round - 1) * BACKOFF_NS)
    end
    for i = 1, #urls - 1 do
      local url = urls[i]
      if url ~= nil and wrong[url] ~= true and not out_of_time then
        local left = deadline - now()
        if left <= 0 then
          out_of_time = true
        else
          local why = attempt(url, ZigFetch.limits(math.min(CONNECT_TIMEOUT_NS, left),
            MIRROR_LOW_SPEED_BYTES, MIRROR_LOW_SPEED_NS, math.min(MIRROR_TIMEOUT_NS, left), sha256))
          if why == nil then
            return true, ""
          end
          -- Wrong bytes bar a mirror from the rounds after.
          if why.kind == "mismatch" then
            wrong[url] = true
          end
        end
      end
    end
    if fallback ~= nil then
      local why = attempt(fallback, ZigFetch.limits(CONNECT_TIMEOUT_NS, FALLBACK_LOW_SPEED_BYTES,
        FALLBACK_LOW_SPEED_NS, Http.FOREVER, sha256))
      if why == nil then
        return true, ""
      end
    end
    if out_of_time then
      break
    end
  end
  local lines: mut {string} = {}
  for _, url in ipairs(urls) do
    lines[#lines + 1] = "\n  " .. url .. ": " .. (last[url] or "not tried")
  end
  local why = "every source failed"
  if out_of_time then
    why = "mirrors out of time; every source failed"
  end
  return false, why .. " (attempts: " .. tostring(tally.attempts) .. "):" .. table.concat(lines)
end

--- Downloads, verifies and extracts zig `version`'s release for `host`,
--- whose tarball's sha256 is `sha256`, into `work`, returning the
--- extracted directory.
local function unpack(work: string, version: string, host: string,
                      sha256: string): string?, string
  local made, mtrouble = Fs.mkdirs(work)
  if not made then
    return nil, tostring(mtrouble)
  end
  local name = "zig-" .. host .. "-" .. version .. ".tar.xz"
  local archive = work .. "/" .. name
  local ok, dtrouble = ZigFetch.fetch(ZigFetch.sources(version, name, MIRRORS), archive, sha256)
  if not ok then
    return nil, "download of " .. name .. " failed: " .. dtrouble
  end
  say_on_stderr("unpacking " .. name)
  local written, xtrouble = Archive.extract(archive, work)
  if written == nil then
    return nil, archive .. ": " .. tostring(xtrouble)
  end
  local extracted = work .. "/zig-" .. host .. "-" .. version
  local has_zig_status, look_trouble = Fs.status(extracted .. "/zig")
  if has_zig_status == nil then
    return nil, tostring(look_trouble)
  end
  local has_zig = has_zig_status.exists
  if not has_zig then
    return nil, name .. " holds no zig binary"
  end
  return extracted, ""
end

--- Copies the install named `name` of the cosmic cache directory `seed` into
--- `work`, returning the copy; nil where it has none, or one that cannot be
--- copied whole, which it says on standard error. The install is trusted as
--- the cache of whoever names the seed is: it is not checked against the pin
--- again. The patched libraries beside it (`lib-<key>`) are left, since zig.tl
--- writes the one the tree asks for, and so are the names that start with a
--- dot, the scratch and stamps of runs that may be going there.
function ZigFetch.seeded(work: string, seed: string, name: string): string?
  local from = seed .. "/zig/" .. name
  local zig, _ = Fs.status(from .. "/zig")
  if zig == nil or not zig.exists then return nil end
  local names, _ = Fs.list(from)
  local to = work .. "/seeded"
  local made, _ = Fs.mkdirs(to)
  if names == nil or not made then return nil end
  for _, entry in ipairs(names) do
    if entry:find("^lib%-") == nil and entry:sub(1, 1) ~= "." then
      local copied, why = Fs.copy_tree(from .. "/" .. entry, to .. "/" .. entry)
      if not copied then
        Log.new("internal/build/zig_fetch.tl"):complain("could not copy " .. from .. ", so downloading: " ..
            tostring(why))
        return nil
      end
    end
  end
  return to
end

--- Fetches zig `version`'s release for `host` into `install`, a
--- directory under `cache`, returning `install/zig`; where `seed` holds
--- the install, it is copied instead ([`ZigFetch.seeded`]). `sha256` is the
--- host's tarball's, from [`bin/zig.pin`]; nil when the pin names none,
--- which fails with no download.
function ZigFetch.install(cache: string, install: string, version: string, host: string,
                          sha256: string?, seed?: string): string?, string
  local zig = install .. "/zig"
  local made, mtrouble = Fs.mkdirs(cache)
  if not made then
    return nil, tostring(mtrouble)
  end
  local owned, own_trouble = Fs.scratch(cache)
  if owned == nil then return nil, tostring(own_trouble) end
  local holding <close> = owned
  local work = holding.path .. "/payload"
  local extracted, trouble: string?, string
  if sha256 == nil or sha256 == "" then
    extracted, trouble = nil, "bin/zig.pin names no sha256 for " .. host
  else
    extracted, trouble = nil, ""
    if seed ~= nil then extracted = ZigFetch.seeded(work, seed, Fs.basename(install)) end
    if extracted == nil then extracted, trouble = unpack(work, version, host, sha256) end
  end
  if extracted ~= nil then
    -- A concurrent install may have won; its copy is the same bytes,
    -- so a failed rename is fine as long as a zig ends up in place.
    local _, _ = Fs.rename(extracted, install)
  end
  if extracted == nil then
    if trouble == "" then return nil, "no zig was extracted for " .. host end
    return nil, trouble
  end
  local installed_status, look_trouble = Fs.status(zig)
  if installed_status == nil then
    return nil, tostring(look_trouble)
  end
  local installed = installed_status.exists
  if not installed then
    return nil, "could not install zig into " .. install
  end
  return zig, ""
end

--- The whole entry point, over `argv` as the entry-point contract
--- hands it: the words internal/build/zig.tl starts it with (see above).
function ZigFetch.main(argv: {string}): integer
  local cache, install, version, host = argv[1], argv[2], argv[3], argv[4]
  if cache == nil or install == nil or version == nil or host == nil then
    -- TODO: write to Fs.stdout once ci/cosmic-driver.pin names a release
    -- whose Fs.File has write: this file runs on the pinned release.
    local _, _ = Stream.to_fd(1):write(
      "usage: internal/build/zig_fetch.tl <cache> <install> <version> <host> <sha256>")
    return 2
  end
  local seed = Env.get("COSMIC_CACHE_SEED") or ""
  local zig, trouble = ZigFetch.install(cache, install, version, host, argv[5],
    if seed:sub(1, 1) == "/" then seed else nil end)
  if zig == nil then
    local _, _ = Stream.to_fd(1):write(trouble)
    return 1
  end
  return 0
end

return ZigFetch
