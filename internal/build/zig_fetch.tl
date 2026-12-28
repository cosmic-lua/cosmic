--- Downloads, verifies and unpacks the pinned zig release into its install directory. [`internal/build/zig.tl`] runs
--- this script when the install does not exist yet.
---
---     cosmic --standalone internal/build/zig_fetch.tl <cache> <install> <version> <host> <sha256>
---
--- Like internal/build/zig.tl, this script runs standalone on the bootstrap binary's own embedded standard library,
--- so it requires only `cosmic.*` modules. It is a separate file so that cosmic.http, cosmic.archive, and their
--- dependencies stay out of internal/build/zig.tl's import closure, which internal.build.c and every test reaching it
--- depend on. internal/build/zig.tl starts it only on a cache miss, as it starts [`internal/build/patch.tl`].
---
--- The tarball `zig-<host>-<version>.tar.xz` is downloaded from this project's copy of the release and then
--- `https://ziglang.org/download/<version>/`, retried in rounds ([`ZigFetch.sources`], [`ZigFetch.fetch`]), and
--- verified with [`Http.download`]'s `digests` option. It downloads into a uniquely named scratch wrapper under
--- `cache`, extracts with [`cosmic.archive`], and renames to `install`. A concurrent install that wins the rename is
--- tolerated because both have the same bytes. The scratch directory is removed on every exit path, and the next
--- install removes any scratch directory left by a dead process after locking its owner file.
---
--- If COSMIC_CACHE_SEED is an absolute path, it names a read-only cosmic cache directory whose matching install
--- (`zig/<name>`) is copied instead of downloading ([`ZigFetch.seeded`]). `cosmic agent` sets it to the user's cache,
--- because agent commands have their own home and cache ([`cosmic.agent.policy`]).
---
--- Exits 0 once `<install>/zig` is in place. Otherwise writes the error to stdout for internal/build/zig.tl to report
--- and exits 1, or 2 for invalid arguments. Logs each download start, download outcome, and unpacking step to stderr,
--- because a slow link can hold a first build for minutes.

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
  --- Operations used by [`ZigFetch.fetch`] to download, pause (in nanoseconds), read the clock (in nanoseconds), and
  --- log each attempt. Defaults to [`Http.download`], [`sys.nanosleep`], [`Clock.monotonic_ns`], and writing a line
  --- to stderr unless a test overrides them.
  record Fetcher
    --- Returns nil on success, or a failure on error. Uses a single return value so both the pinned release's
    --- [`Http.download`] (which fails with `false`) and this tree's (which fails with nil) fit this signature.
    download: function(url: string, path: string, opts: Http.DownloadOptions): Failure?
    sleep: function(ns: integer)
    now: function(): integer
    say?: function(line: string)
  end
end

--- Base URL for this project's copies of zig's release tarballs: the GitHub release `zig-<version>`, which
--- zig-copy.yml creates once bin/zig.pin on main names the version (internal/ci/zig_copy.tl). This mirror is tried
--- first because a host that reached GitHub for the bootstrap release can reach it too, whereas ziglang.org may serve
--- only a few hundred KB/s. A version with no copy yet costs one attempt per round, so until the copy exists, a pin
--- update is fetched from ziglang.org alone.
local COPIES <const> = "https://github.com/cosmic-lua/cosmic/releases/download/zig-"

--- Number of rounds to try the sources before giving up.
local ROUNDS <const> = 3
--- The pause before round `n` is `(n - 1)` times this.
local BACKOFF_NS <const> = 2 * SECOND

--- Timeouts and speed limits for download attempts. A mirror is every source except the last: here, this project's
--- copy. The last source, ziglang.org, is the fallback. The limits stop a slow mirror, not a slow link, which slows
--- every source alike:
---
--- - A mirror attempt gives up if there is no connection in 10 s, transfer stays under 64 KiB/s for 20 s straight, or
---   the whole tarball does not finish in 3 minutes (a ~55 MB tarball needs about 300 KiB/s on average), so a
---   trickling mirror costs at most 3 minutes. Mirror attempts and pauses between rounds share a 12-minute budget: no
---   mirror attempt starts once the budget is spent, and each attempt's limits are capped to the remaining budget, so
---   mirrors together cost at most about 12 minutes.
--- - The fallback, ziglang.org, keeps the 10 s connect limit and a stall guard (under 1 KiB/s for 60 s, which catches
---   a dead stream and nothing slower), with no total time ceiling. The budget does not cap it, so a slow link still
---   installs. It is tried once per round, and once more at the end if the budget runs out partway through the
---   mirrors, at most `ROUNDS` times in total.
local CONNECT_TIMEOUT_NS <const> = 10 * SECOND
local MIRROR_LOW_SPEED_BYTES <const> = 64 * 1024
local MIRROR_LOW_SPEED_NS <const> = 20 * SECOND
local MIRROR_TIMEOUT_NS <const> = 3 * 60 * SECOND
local FALLBACK_LOW_SPEED_BYTES <const> = 1024
local FALLBACK_LOW_SPEED_NS <const> = 60 * SECOND
local BUDGET_NS <const> = 12 * 60 * SECOND

--- Returns the URLs for `name`, the release tarball for zig `version`, in the order to try them: this project's copy,
--- then ziglang.org.
function ZigFetch.sources(version: string, name: string): {string}
  return { COPIES .. version .. "/" .. name, "https://ziglang.org/download/" .. version .. "/" .. name }
end

--- The number of downloads [`ZigFetch.fetch`] has tried.
local record Tally
  mut attempts: integer
end

local function real_sleep(ns: integer)
  local _, _ = sys.nanosleep(ns)
end

local function say_on_stderr(line: string)
  Log.new("bin/zig"):complain(line)
end

--- Returns download options with native nanosecond limits (no rounding changes the budget) and `sha256` if given.
function ZigFetch.limits(connect_ns: integer, low_speed_bytes: integer, low_speed_ns: integer,
                         timeout_ns: integer, sha256?: string): Http.DownloadOptions
  -- The download is verified against its sha256 whoever serves it, so it trusts Mozilla's full root set instead of
  -- the minimal default set. It also allows classical key exchange: ziglang.org may not offer hybrid ML-KEM.
  return { connect_timeout_ns = connect_ns, low_speed_bytes = low_speed_bytes,
    low_speed_ns = low_speed_ns, timeout_ns = timeout_ns, roots = "mozilla", classical = true,
    digests = if sha256 ~= nil then { ["sha256"] = sha256 } else nil end }
end

--- Wraps [`Http.download`] to match [`ZigFetch.Fetcher`], looking it up on each call (a test may replace it).
local function http_download(url: string, path: string, opts: Http.DownloadOptions): Failure?
  local done, why = Http.download(url, path, opts)
  if done == true then return nil end
  return why
end

--- Downloads the file matching `sha256` to `path` from the first URL in `urls` that serves it. It tries `urls` up to
--- `ROUNDS` times with a growing pause between rounds. Every URL except the last is held to the mirror limits and the
--- budget. The last URL is the fallback (ziglang.org), held only to a stall guard (see the limits above
--- `CONNECT_TIMEOUT_NS`). Once the budget is spent, the mirrors are skipped and the fallback is tried one last time.
---
--- Each attempt starts with no file at `path` ([`Http.download`] writes a fresh temporary file and renames it into
--- place only once the digest matches). A mirror that served the wrong bytes is not tried again. A mirror that failed
--- any other way is retried in the next round. The fallback is never barred: a transfer cut short without an error
--- also reads as a mismatch, and barring the final source in every list would make that fatal. When every attempt
--- fails, the returned message lists each source, its last error and how long that attempt ran.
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

  --- Downloads `url` and returns nil on success, or the failure.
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

--- Downloads, verifies against `sha256` and extracts the zig `version` release for `host` into `work`. Returns the
--- extracted directory.
local function unpack(work: string, version: string, host: string,
                      sha256: string): string?, string
  local made, mtrouble = Fs.mkdirs(work)
  if not made then
    return nil, tostring(mtrouble)
  end
  local name = "zig-" .. host .. "-" .. version .. ".tar.xz"
  local archive = work .. "/" .. name
  local ok, dtrouble = ZigFetch.fetch(ZigFetch.sources(version, name), archive, sha256)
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

--- Copies the install named `name` from the cosmic cache directory `seed` into `work` and returns the copy's path.
--- Returns nil if `seed` has no such install, or if the install cannot be copied whole (reporting the failure on
--- standard error). The install is trusted along with `seed`'s cache and is not checked against the pin again.
--- Patched libraries beside it (`lib-<key>`) are skipped because zig.tl writes the library the tree asks for. Names
--- starting with a dot (scratch files and stamps from runs that may be active there) are also skipped.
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

--- Fetches the zig `version` release for `host` into `install` (a directory under `cache`) and returns `install/zig`.
--- If `seed` holds the install, it is copied instead ([`ZigFetch.seeded`]). `sha256` is the digest of the host's
--- tarball from [`bin/zig.pin`], or nil if the pin does not list one (which fails without downloading).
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
    extracted, trouble = nil, "bin/zig.pin has no sha256 for " .. host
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

--- Runs the entry point over `argv` as the entry-point contract passes it: the arguments internal/build/zig.tl starts
--- it with (see above).
function ZigFetch.main(argv: {string}): integer
  local cache, install, version, host = argv[1], argv[2], argv[3], argv[4]
  if cache == nil or install == nil or version == nil or host == nil then
    -- TODO: write to Fs.stdout once internal/ci/cosmic-driver.pin names a release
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
