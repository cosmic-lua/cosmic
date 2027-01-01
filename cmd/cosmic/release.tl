--- `cosmic release` finds cosmic's own releases, picks one, and downloads and verifies it. A release is a
--- `YYYYMMDD-<commit>` prerelease (the UTC day of the commit, then the commit) that internal/ci/prerelease.tl
--- publishes for a commit on main. Each release holds `cosmic`, `SHA256SUMS` (`<sha256>  cosmic`, then a line for
--- each host program), and `source.json` (the commit, the digest, and the run that made it). Newer releases also hold
--- host programs `cosmic-<system>`: the same tool without its launcher
--- (`cosmic pack --without launcher --arch <system>`), and the library `native-host.tar.gz`, also with a line in `SHA256SUMS`.
---
--- Releases are found through their tags and main's history. The API's list of releases cannot be used: it serves
--- only the first 1000 (page 11 returns 422 or not depending on the server it reaches) and orders them by the day of
--- each tagged commit, so a draft published days after its commit lands among older releases. Instead, git
--- matching-refs lists every tag in one request (all of them, a few hundred bytes each, skipping those of neither
--- form). Main's commits are read newest first, 100 per page, and each tagged commit has its release fetched by tag
--- until enough are found. internal/ci/prerelease.tl creates the tag before the draft, so a tag may have only a draft
--- or nothing behind it. The API returns 404 for either, and the commit is skipped. The newest release is that of the
--- latest commit on main that has one, found in three requests. The history read ends once every tagged commit has
--- been passed or at the end of history, and fails rather than return part of it past 100 pages. A draft, a release
--- not tagged `YYYYMMDD-<40 hex>`, and a release missing any of the three assets or listing one twice are skipped.
--- Other assets in a release are ignored, so cosmic keeps finding releases that hold more than it knows of.
---
--- With no criterion, the newest release is picked. `--commit <hex>` keeps the release whose commit starts with the
--- hex (7 to 40 digits). `--until <time>` keeps releases published at or before an RFC 3339 time, or by the end of a
--- UTC date. Main's commits are read from the last one made by then (a release is published after its commit), and
--- the first whose release was published by then is picked. Both flags may be given. A prefix that matches two
--- releases is refused, listing both.
---
--- `--commit` reads no history. matching-refs lists every tag, and tags whose commit starts with the prefix are kept
--- (a date comes before the commit in a tag, so the API cannot match it). Each kept tag has its release fetched by
--- tag, so a prefix matching more than 10 tags is refused as too short to identify one. Matches are sorted newest
--- first by publication time.
---
--- A release is verified before anything about it is printed or kept: its SHA256SUMS must give one digest for
--- `cosmic`, and its source.json must give the tag's commit and that digest. A binary written to a file is downloaded
--- beside its target and renamed into place only once its sha256 matches that digest, so a failed check leaves
--- nothing. With `--system <system>`, the binary is the host program `cosmic-<system>`, checked against its own line
--- of SHA256SUMS. source.json gives only the portable binary's digest and is still checked against `cosmic`'s line. A
--- release with no such line, such as those before host programs, is refused and never skipped for an older or newer
--- release. A device, a FIFO, or `/dev/stdout` at `-o` or at `pin`'s file is written in place instead
--- ([`Fs.output`]), once the whole binary is verified in memory (256 MiB at most), with no execute bit. A link to one
--- is refused. A launcher is a file, never a device. Trust rests on TLS to GitHub with a classical key exchange
--- (GitHub offers no post-quantum one yet). The assets are not signed, so the checks catch a release that disagrees
--- with itself or a broken transfer, not a forged release.
---
--- What it does with the release:
---
--- * no command: prints the release as the three lines of internal/ci/cosmic-driver.pin (commit, URL, sha256), or an
---   object with `--json`, without downloading the binary.
--- * `list`: prints up to `-n` matches (20 by default) in main's order, latest commit first (or newest published
---   first with `--commit`). Each line gives the publication time and commit, or `--json` prints an array. Each match
---   costs a request against an unauthenticated limit of 60 an hour. Nothing is downloaded or verified.
--- * `get -o <file>`: writes the binary there, mode 0755.
--- * `get --cache`: writes the binary where bin/cosmic-bootstrap caches the pinned binary,
---   `$XDG_CACHE_HOME/cosmic/bootstrap/cosmic-<sha256>`, and prints that path, using an absolute `XDG_CACHE_HOME` or
---   `HOME` ([`Fs.cache_dir`]). If a file is already there with the matching sha256, it is kept and made executable
---   (as a run cut off before chmod would leave it).
--- * `pin <file>`: writes the three pin lines there once the binary's bytes are verified. When neither `-o` nor
---   `--cache` keeps the binary, it is verified in memory, as for a device.
--- * `launcher <file>`: sets up a project to run on the release. It writes the pin as `pin <file>.pin` does, then
---   writes the launcher script at `<file>` (mode 0755). That script fetches, verifies, caches, and runs the pinned
---   release ([`internal.build.pinned_launcher`]), which a project keeps as its own bin/cosmic. `pin <file>.pin`
---   moves the pin from then on.
---
--- When `GH_TOKEN` is set, it is sent only with API requests, lifting the unauthenticated rate limit of 60 an hour. A
--- GitHub Actions step sets it from `github.token`. Every redirect must stay on https.
---
--- It prints no summary because its output is data for a pipe. Exit codes:
---
--- * 0: succeeded.
--- * 1: no release matched, or a release failed verification.
--- * 2: the command line was refused.
--- * 5: the releases could not be listed, a release could not be fetched, or a file or its output could not be
---   written.
---
--- The repository is fixed to cosmic-lua/cosmic: a fork's releases are not the ones the pin and bin/cosmic-bootstrap
--- name.

local bare = require("internal.build.bare")
local Verb = require("cmd.cosmic.help.release")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local type Failure = require("cosmic.failure")
local Github = require("cosmic.github")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local pinned_launcher = require("internal.build.pinned_launcher")
local plural = require("lang.plural")
local Shape = require("cosmic.shape")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Time = require("cosmic.time")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic release` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- For a test, in place of the network: the [`Http.Options.script`] for each request in turn. Any request past
    --- the last gets an empty result.
    script?: {{string}}
    --- Whether every request takes a classical key exchange too
    --- ([`Http.Options.classical`]), true or false. When it is not given,
    --- GitHub's own hosts take one and a test's stand-ins do not.
    classical?: boolean
    --- Stand-ins for GitHub's hosts in a test whose script cannot speak TLS: the API root
    --- ([`cosmic.github.Options.api`]) and the prefix of a release's asset URLs. Printed and pinned URLs still use
    --- GitHub's.
    api?: string
    downloads?: string
    --- Called with each API request's URL before it is sent, for a test
    --- to see what was asked.
    requested?: function(url: string)
    --- The variables read (`GH_TOKEN`, `XDG_CACHE_HOME`, `HOME`), by
    --- name; the process's own when nil.
    env?: {string:string}
  end
  --- One release as it is picked and printed.
  record Release
    tag: string
    commit: string
    --- When it was published, as RFC 3339 in UTC.
    published_at: string
    --- The binary's download URL, as internal/ci/cosmic-driver.pin names it.
    url: string
  end
  --- Returns the digest SHA256SUMS gives for `asset` (`cosmic` when nil), or nil and a reason.
  sums_digest: function(text: string, asset?: string): string?, string
  --- Returns the three lines of internal/ci/cosmic-driver.pin for a release's `asset` (`cosmic` when nil).
  pin_text: function(tag: string, commit: string, digest: string, asset?: string): string
  --- Returns whether requests also take a classical key exchange: `asked` when given, else true for GitHub's own API
  --- and asset hosts (no stand-in for either) and false for a test's.
  classical_for: function(api_stand_in?: string, downloads_stand_in?: string, asked?: boolean): boolean
end

--- `release`'s commands, by name: `show`, typed by no word, `list`, `get`, `pin` and `launcher`.
local commands <const> = assert(Verb.subcommands, "release names its commands")

local repository <const> = "cosmic-lua/cosmic"
local downloads <const> = "https://github.com/" .. repository .. "/releases/download/"
local per_page <const> = 100
--- The most tags a `--commit` prefix may match, at one request each. More means the prefix is too short to identify
--- one release, and would cost about as much as reading every page.
local max_tags <const> = 10
--- The most pages of main's history one scan reads, against a runaway:
--- 10000 commits, past the first release.
local max_pages <const> = 100
--- Maximum size of SHA256SUMS or source.json, in bytes. Each is a line or two.
local max_small <const> = 65536
--- Maximum bytes held in memory while checking a binary's digest when no file keeps it: many times a release's size.
local max_binary <const> = 256 * 1024 * 1024

--- Why a download stops, and the exit code the run stops with.
local record Miss
  code: integer
  why: string
end

--- One commit as the API lists main's history; only its hash is read.
local record Commit
  sha: string
end
local COMMIT <const>: Shape.Typed<Commit> = Shape.record_of("Commit")
local HISTORY <const> = Shape.list(COMMIT.spec)

--- One ref as git matching-refs lists it: `refs/tags/<tag>`.
local record Ref
  ref: string
end
local REF <const>: Shape.Typed<Ref> = Shape.record_of("Ref")
local REFS <const> = Shape.list(REF.spec)

--- What source.json says.
local record Source
  commit: string
  digest: string
end
local SOURCE <const>: Shape.Typed<Source> = Shape.record_of("Source")

--- The assets this verb reads. Other assets (host programs and anything a later release adds) are skipped, so cosmic
--- keeps finding releases made after it.
local required_assets <const> = { "cosmic", "SHA256SUMS", "source.json" }

--- The asset that runs on every system, through its launcher.
local portable <const> = "cosmic"

--- Returns the URL of a release's `asset`. For `cosmic`, this is the URL that bin/cosmic-bootstrap requires a pin to
--- name.
local function binary_url(tag: string, asset: string): string
  return downloads .. tag .. "/" .. asset
end

--- Returns the commit that `tag` names, or nil if `tag` is not a release tag (`YYYYMMDD-<40 hex>`).
local function tag_commit(tag: string): string?
  local commit = tag:match("^%d%d%d%d%d%d%d%d%-(%x+)$")
  if commit == nil or #commit ~= 40 or commit:find("[A-F]") ~= nil then return nil end
  return commit
end

function verb.sums_digest(text: string, asset?: string): string?, string
  local wanted = asset or portable
  local found: string? = nil
  local systems: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    -- `*` marks a digest of a file read in binary mode, as sha256sum -b writes it.
    local digest, name = line:match("^(%x+) [ *](.+)$")
    if digest ~= nil and name == wanted then
      if found ~= nil then return nil, "SHA256SUMS names " .. wanted .. " twice" end
      if #digest ~= 64 then
        return nil, "SHA256SUMS's digest for " .. wanted .. " is not a sha256"
      end
      found = digest:lower()
    end
    local system = if name ~= nil then name:match("^cosmic%-([a-z0-9_-]+)$") else nil end
    if system ~= nil then systems[#systems + 1] = system end
  end
  if found ~= nil then return found, "" end
  local why = "SHA256SUMS names no digest for " .. wanted
  if wanted == portable then return nil, why end
  if #systems == 0 then return nil, why .. ": the release holds no host programs" end
  return nil, why .. ": the release's host programs are for " .. table.concat(systems, ", ")
end

-- GitHub offers no hybrid ML-KEM key exchange (api.github.com, 2026-12-08), so strict post-quantum TLS fails there.
-- This uses a classical key exchange for GitHub's hosts alone, as internal/ci/ and internal/build/ do. As a result,
-- trust in a release and GH_TOKEN rest on a classical key exchange, so a future quantum computer could read a
-- recorded session. TODO: use strict post-quantum TLS with GitHub once api.github.com and its asset hosts offer a
-- hybrid ML-KEM key exchange.
function verb.classical_for(api_stand_in?: string, downloads_stand_in?: string, asked?: boolean): boolean
  if asked ~= nil then return asked end
  return api_stand_in == nil and downloads_stand_in == nil
end

function verb.pin_text(tag: string, commit: string, digest: string, asset?: string): string
  return commit .. "\n" .. binary_url(tag, asset or portable) .. "\n" .. digest .. "\n"
end

--- Returns the release that `r` names, or nil if `r` is not a published release with each required asset once, as
--- internal/ci/prerelease.tl publishes. Other assets are ignored. The release may be a prerelease or not: promote.yml
--- makes the newest release the latest each week (internal/ci/release_promote.tl).
local function usable(r: Github.Release): verb.Release?
  local published = r.published_at
  if r.draft or published == nil then
    return nil
  end
  local commit = tag_commit(r.tag)
  if commit == nil then return nil end
  local counts: mut {string:integer} = {}
  for _, asset in ipairs(r.assets) do
    counts[asset.name] = (counts[asset.name] or 0) + 1
  end
  for _, name in ipairs(required_assets) do
    if counts[name] ~= 1 then return nil end
  end
  return { tag = r.tag, commit = commit, published_at = published, url = binary_url(r.tag, portable) }
end

--- How many requests a run has made, which picks each one's script.
local record Requests
  mut made: integer
end

local standard: verb.Io = { out = bare.out, err = bare.err }

--- Runs the command that Flags.dispatch parsed (`read`), sending output, errors and requests through `to`. Returns
--- the exit code.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("release", to.err)
  -- The command Flags.dispatch chose: `show` when no command is given, because `show` is not typed on the command
  -- line.
  local command_name = assert(read.path[1], "Flags.dispatch names the command it chose")
  local named = command_name ~= "show"
  local refuser = Flags.refuser(Verb, "cosmic release", complain)
  local function refuse(why: string): integer
    if not named then return refuser(why) end
    return refuser(command_name .. ": " .. why, command_name)
  end
  local function fail(why: string): integer
    complain(why)
    return bare.failed
  end
  local function undone(why: string): integer
    complain(why)
    return bare.undone
  end
  local function getenv(name: string): string
    local env = to.env
    if env ~= nil then return env[name] or "" end
    return Env.get(name) or ""
  end

  local parsed = read.line
  -- `pin` and `launcher` take the file to write; the others take no word.
  local takes_file = command_name == "pin" or command_name == "launcher"
  local word_count = if takes_file then 1 else 0 end
  local stray = parsed.words[1]
  if not named and stray ~= nil and stray ~= "show" and commands[stray] ~= nil then
    return refuse("put the command first: cosmic release " .. stray .. " [options]")
  end
  -- This runs `show`, which takes no words, so any word here is an unknown command name.
  if not named and stray ~= nil then
    if stray == "" then return refuse("no such command: an empty word names none") end
    local typed: mut {string} = {}
    for name in pairs(commands) do
      if name ~= "show" then typed[#typed + 1] = name end
    end
    table.sort(typed)
    return refuse("no such command: " .. stray .. Flags.meant(stray, typed))
  end
  if #parsed.words ~= word_count then
    return refuse((if takes_file then "takes one file" else "takes no words" end) .. ", but was given " ..
        plural.count(#parsed.words, "word"))
  end
  local prefix = parsed.values["--commit"]
  if prefix ~= nil then
    if #prefix < 7 or #prefix > 40 or prefix:find("[^%x]") ~= nil then
      return refuse("--commit takes 7 to 40 hex digits, not " .. bare.shown(prefix))
    end
    prefix = prefix:lower()
  end
  -- The asset taken: the portable binary, or a system's host program.
  local asset: string = portable
  local system = parsed.values["--system"]
  if system ~= nil then
    if system:find("^[a-z0-9][a-z0-9_-]*$") == nil then
      return refuse("--system takes a system as `cosmic pack --arch` names it, such as linux-x86_64, not " ..
          (if system == "" then "an empty one" else system end))
    end
    asset = portable .. "-" .. system
  end
  -- The last moment a release may have been published at.
  local until_ns: integer? = nil
  local until_text = parsed.values["--until"]
  if until_text ~= nil then
    local ns, _ = Time.parse_rfc3339(until_text)
    if ns == nil then
      local day, _ = Time.parse_date(until_text)
      if day ~= nil then ns = day + Clock.seconds(86400) - 1 end
    end
    if ns == nil then
      return refuse("--until takes an RFC 3339 time or a date, not " .. bare.shown(until_text))
    end
    until_ns = ns
  end
  local listing = command_name == "list"
  local as_json = parsed.set["--json"] == true
  local target = parsed.values["-o"]
  local to_cache = parsed.set["--cache"] == true
  local pin = if command_name == "pin" then parsed.words[1] else nil end
  local launcher = if command_name == "launcher" then parsed.words[1] else nil end
  if target == "" then return refuse(bare.empty_file .. " after -o") end
  if pin == "" or launcher == "" then return refuse(bare.empty_file) end
  if launcher == "-" then
    return refuse("launcher writes its pin beside it, as <file>.pin, so it takes a file, not - (standard output)")
  end
  if target == "-" then
    return refuse("-o takes a file the verified binary is written to, not - (standard output)")
  end
  if pin == "-" and to_cache then
    return refuse("pin - prints the pin, and --cache prints the binary's path: give pin a file, or leave out --cache")
  end
  if target == nil and not to_cache and command_name == "get" then
    return refuse("give -o <file> or --cache: where the verified binary goes")
  end
  local launcher_text: string? = nil
  if launcher ~= nil then
    -- Check before any network request or write: a name that is a directory or cannot be a file would leave a pin
    -- with no launcher beside it.
    local directory_status, _ = Fs.status(launcher)
    local directory = directory_status ~= nil and directory_status.is_dir
    if launcher:sub(-1) == "/" or directory == true then
      return refuse(launcher .. " is a directory: give the file to write the launcher to")
    end
    -- A device or `/dev/stdout` has no directory beside it for the pin.
    local in_place, _ = Fs.in_place(launcher)
    if in_place == true then
      return refuse(launcher .. " is a device: a launcher is a file, with its pin beside it")
    end
    local text, name_trouble = pinned_launcher.script(Fs.basename(launcher))
    if text == nil then return refuse(launcher .. ": " .. name_trouble) end
    launcher_text = text
    pin = launcher .. ".pin"
  end
  if target ~= nil and to_cache then
    return refuse("give -o or --cache, not both")
  end

  local repo = assert(Github.repository("https://github.com/" .. repository))
  local classical = verb.classical_for(to.api, to.downloads, to.classical)
  local assets_url = to.downloads or downloads
  local token = getenv("GH_TOKEN")
  local https_only: {string} = { "https" }
  local requests: Requests = { made = 0 }
  --- Returns the canned reply for the next request when a test provides scripts.
  local function scripted(): {string}?
    requests.made = requests.made + 1
    local scripts = to.script
    if scripts == nil then return nil end
    return scripts[requests.made] or { "" }
  end
  --- Sends an API request. [`cosmic.github`] follows no redirects because its token is for the API's own origin, so a
  --- moved response (such as a renamed repository) fails instead. Because the API response names the digests that
  --- downloads are checked against, this trusts only the minimal roots (and those in $SSL_CERT_FILE), not every root
  --- the binary carries.
  local function sending(method: string, url: string, how: Http.RequestOptions): (Http.Reply) | (nil, Failure)
    local requested = to.requested
    if requested ~= nil then requested(url) end
    return Http.request(method, url, { ...how, timeout_ns = Http.FOREVER, script = scripted(),
      redirect_protocols = https_only, roots = "minimal" })
  end
  local github: Github.Options = { timeout_ns = Http.FOREVER, api = to.api, classical = classical,
    request = sending }
  --- Returns the options for opening an asset. Because SHA256SUMS names the digest that each download is checked
  --- against, this trusts only the minimal roots (and those in $SSL_CERT_FILE), not every root the binary carries, as
  --- `cosmic pack --refresh` does.
  local function opening(): Http.OpenOptions
    return { timeout_ns = Http.FOREVER, script = scripted(), follow = true,
      redirect_protocols = https_only, roots = "minimal", classical = classical }
  end
  --- Returns the options for downloading an asset, checked against `sha256`.
  local function downloading(sha256: string): Http.DownloadOptions
    return { timeout_ns = Http.FOREVER, script = scripted(), follow = true, digests = { ["sha256"] = sha256 },
      redirect_protocols = https_only, roots = "minimal",
      classical = classical }
  end

  --- Formats an API failure message. GitHub's 403 and 429 responses are most likely its rate limit, which a token
  --- lifts.
  local function why_failed(failure: Failure): string
    local status = failure.code
    if status ~= 403 and status ~= 429 then return tostring(failure) end
    local hint = ""
    if token == "" then hint = " (set GH_TOKEN to lift the unauthenticated limit)" end
    return tostring(failure) .. ", likely the API's rate limit" .. hint
  end

  --- Returns the release for `tag`, false if there is none or only a draft, or nil and an error message.
  local function release_of(tag: string): (Github.Release | false) | (nil, string)
    local got, failed = Github.release_by_tag(token, repo, tag, github)
    if got == nil then return nil, why_failed(assert(failed)) end
    return got
  end

  local function wanted(r: verb.Release): boolean
    if prefix ~= nil and r.commit:sub(1, #prefix) ~= prefix then return false end
    if until_ns ~= nil then
      local at, _ = Time.parse_rfc3339(r.published_at)
      if at == nil or at > until_ns then return false end
    end
    return true
  end

  -- Returns matching releases, newest first: up to `need` from main's history, or every release that `--commit`
  -- names.
  local function matches(need: integer): {verb.Release}?, string
    local found: mut {verb.Release} = {}
    local seen: mut {string:boolean} = {}
    local function take(r: Github.Release)
      local release = usable(r)
      if release ~= nil and seen[release.tag] == nil and wanted(release) then
        seen[release.tag] = true
        found[#found + 1] = release
      end
    end
    local function sorted(): {verb.Release}
      -- The API writes every timestamp in UTC RFC 3339, which sorts as text.
      table.sort(found, function(a: verb.Release, b: verb.Release): boolean
        if a.published_at ~= b.published_at then return a.published_at > b.published_at end
        return a.tag > b.tag
      end)
      return found
    end
    --- Returns every repository tag that names a release commit, grouped by commit in the order the API lists them,
    --- or nil and an error message on failure.
    local function tagged_commits(): {string:{string}}?, {string}, string
      local refs_path = "git/matching-refs/tags"
      local refs_value, refs_why = Github.get(token, repo, refs_path, github)
      if refs_value == nil then return nil, {}, why_failed(assert(refs_why)) end
      local refs, refs_trouble = Shape.into(refs_value, REFS)
      if refs == nil then
        return nil, {}, refs_path .. ": no list of refs: " .. tostring(refs_trouble)
      end
      local by_commit: mut {string:mut {string}} = {}
      local order: mut {string} = {}
      for _, ref in ipairs(refs) do
        local tag = ref.ref:match("^refs/tags/(.+)$")
        local commit = if tag ~= nil then tag_commit(tag) else nil end
        if tag ~= nil and commit ~= nil then
          local have = by_commit[commit]
          if have == nil then
            by_commit[commit] = { tag }
            order[#order + 1] = commit
          else
            have[#have + 1] = tag
          end
        end
      end
      return by_commit, order, ""
    end
    if prefix ~= nil then
      local tags: mut {string} = {}
      local by_commit, order, tags_why = tagged_commits()
      if by_commit == nil then return nil, tags_why end
      for _, commit in ipairs(order) do
        if commit:sub(1, #prefix) == prefix then
          for _, tag in ipairs(by_commit[commit] or {}) do
            tags[#tags + 1] = tag
          end
        end
      end
      if #tags > max_tags then
        return nil, plural.count(#tags, "tag") .. " match commits starting with " .. prefix .. "; give a longer prefix"
      end
      for _, tag in ipairs(tags) do
        local r, why = release_of(tag)
        if r == nil then return nil, why end
        if r ~= false then take(r) end
      end
      return sorted(), ""
    end
    -- Each commit that has a release tag, and how many of them the
    -- history read has yet to pass.
    local tagged, order, tags_why = tagged_commits()
    if tagged == nil then return nil, tags_why end
    local unpassed = #order
    if unpassed == 0 then return found, "" end
    local asked: mut {string:boolean} = {}
    local query = "?sha=main&per_page=" .. tostring(per_page)
    if until_ns ~= nil then
      query = query .. "&until=" .. Time.format_rfc3339(until_ns, nil, { digits = 0 })
    end
    for page = 1, max_pages do
      local path = "commits" .. query .. "&page=" .. tostring(page)
      local value, why = Github.get(token, repo, path, github)
      if value == nil then return nil, why_failed(assert(why)) end
      local commits, shape_trouble = Shape.into(value, HISTORY)
      if commits == nil then
        return nil, path .. ": no list of commits: " .. tostring(shape_trouble)
      end
      for _, commit in ipairs(commits) do
        -- A commit can repeat if history grows between page requests.
        local commit_tags = tagged[commit.sha]
        if commit_tags ~= nil and asked[commit.sha] == nil then
          asked[commit.sha] = true
          unpassed = unpassed - 1
          for _, tag in ipairs(commit_tags) do
            local r, release_why = release_of(tag)
            if r == nil then return nil, release_why end
            if r ~= false then
              take(r)
              if #found >= need then return found, "" end
            end
          end
          if unpassed == 0 then return found, "" end
        end
      end
      if #commits < per_page then return found, "" end
    end
    return nil, repository .. ": main's history runs past " .. plural.count(max_pages, "page") ..
      " with tags not yet passed"
  end

  local function written(ok: boolean, why: string): integer
    return bare.written(complain, ok, why)
  end

  if listing then
    local count = assert(parsed.integers["-n"], "list's -n has a default")
    local found, why = matches(count)
    if found == nil then return undone(why) end
    local shown: mut {verb.Release} = {}
    for _, r in ipairs(found) do
      if #shown == count then break end
      shown[#shown + 1] = r
    end
    if as_json then
      local rows: mut {string} = {}
      for _, r in ipairs(shown) do
        rows[#rows + 1] = assert(Json.encode_any(r)) .. "\n"
      end
      return written(to.out(table.concat(rows)))
    end
    local lines: mut {string} = {}
    for _, r in ipairs(shown) do
      lines[#lines + 1] = r.published_at .. "  " .. r.commit .. "\n"
    end
    return written(to.out(table.concat(lines)))
  end

  local found, why = matches(1)
  if found == nil then return undone(why) end
  local release = found[1]
  if release == nil then
    local where = ""
    if prefix ~= nil then
      where = ", among the tags of commits starting with " .. prefix
    end
    if until_text ~= nil then where = where .. ", published by --until " .. until_text end
    return fail("no release matches" .. where)
  end
  local second = found[2]
  if prefix ~= nil and second ~= nil then
    return undone("the commits of two releases start with " .. tostring(prefix) .. ", " .. release.commit ..
        " and " .. second.commit .. "; give a longer prefix")
  end

  --- Returns the full contents of the release file `name`, or nil and a [`Miss`]. Uses [`bare.undone`] if the file
  --- cannot be fetched or is larger than a release file can be.
  local function small(name: string): string?, Miss
    local url = assets_url .. release.tag .. "/" .. name
    local response, open_trouble = Http.open(url, opening())
    if response == nil then
      return nil, { code = bare.undone, why = url .. ": " .. tostring(open_trouble) }
    end
    if response.status < 200 or response.status >= 300 then
      local _, _ = response:close()
      return nil, { code = bare.undone, why = url .. ": HTTP " .. tostring(response.status) }
    end
    local body, over = Stream.read_at_most(response, max_small)
    local _, _ = response:close()
    if body == nil then return nil, { code = bare.undone, why = url .. ": " .. tostring(over) } end
    if over then
      return nil, { code = bare.undone, why = url .. ": more than " .. plural.count(max_small, "byte") }
    end
    return body, { code = bare.ok, why = "" }
  end
  local sums, sums_miss = small("SHA256SUMS")
  if sums == nil then
    complain(sums_miss.why)
    return sums_miss.code
  end
  local summed, digest_trouble = verb.sums_digest(sums)
  if summed == nil then return fail(release.tag .. ": " .. digest_trouble) end
  local source_text, source_miss = small("source.json")
  if source_text == nil then
    complain(source_miss.why)
    return source_miss.code
  end
  local source, decode_trouble = Shape.decode_into(source_text, SOURCE.spec)
  if source == nil then
    return fail(release.tag .. ": source.json is not a source record: " .. tostring(decode_trouble))
  end
  if source.commit ~= release.commit then
    return fail(release.tag .. ": source.json names commit " .. source.commit)
  end
  if source.digest ~= summed then
    return fail(release.tag .. ": source.json names digest " .. source.digest .. ", SHA256SUMS " .. summed)
  end
  local asset_digest, asset_trouble = verb.sums_digest(sums, asset)
  if asset_digest == nil then return fail(release.tag .. ": " .. asset_trouble) end
  local digest: string = asset_digest
  local pin_lines = verb.pin_text(release.tag, release.commit, digest, asset)

  if target == nil and not to_cache and pin == nil then
    if as_json then
      return bare.print_json(to.out, complain, { tag = release.tag, commit = release.commit,
        published_at = release.published_at, url = binary_url(release.tag, asset), sha256 = digest }, "expanded")
    end
    return written(to.out(pin_lines))
  end

  local binary = assets_url .. release.tag .. "/" .. asset
  local function download_into(path: string): Miss?
    local done, failed = Http.download(binary, path, downloading(digest))
    if done then
      local changed, mode_why = Fs.chmod(path, 0x1ed)
      if not changed then return { code = bare.undone, why = tostring(mode_why) } end
      return nil
    end
    local status = failed.code
    if failed.kind == "library" and status ~= nil then
      return { code = bare.undone, why = binary .. ": HTTP " .. tostring(status) }
    end
    if failed.kind == "mismatch" then
      return { code = bare.failed, why = binary .. ": " .. failed.message }
    end
    return { code = bare.undone, why = binary .. ": " .. tostring(failed) }
  end
  --- Downloads the binary to `path` and renames it into place once verified. A signal guard is held for the download
  --- and closed on any exit. On SIGHUP, SIGINT or SIGTERM, the guard stops the download without leaving a temporary
  --- file. Closing the guard re-delivers the signal so the process still exits from it. If a guard cannot be created,
  --- the download is uninterruptible. Returns nil when the binary is in place, or a [`Miss`]: [`bare.failed`] for a
  --- digest mismatch, or [`bare.undone`] for any other failure.
  local function download(path: string): Miss?
    local held, _ = Signal.guard()
    if held == nil then return download_into(path) end
    local _guard <close> = held
    return download_into(path)
  end

  local kept: string? = nil
  local in_place = false
  if target ~= nil then
    local looked, look_trouble = Fs.in_place(target)
    if looked == nil then return undone(tostring(look_trouble)) end
    in_place = looked
  end
  if target ~= nil and not in_place then
    local miss = download(target)
    if miss ~= nil then
      complain(miss.why)
      return miss.code
    end
  elseif to_cache then
    local dir, dir_trouble = Fs.cache_dir("bootstrap", { environment = to.env })
    if dir == nil then return undone(tostring(dir_trouble)) end
    local path = dir .. "/cosmic-" .. digest
    local have, _ = Fs.read(path)
    if have == nil or Hash.hex_sha256(have) ~= digest then
      local miss = download(path)
      if miss ~= nil then
        complain(miss.why)
        return miss.code
      end
    else
      local ok, chmod_trouble = Fs.chmod(path, 0x1ed)
      if not ok then return undone(tostring(chmod_trouble)) end
    end
    kept = path
  else
    -- Used when only the pin is kept (after verifying the binary against the release), or when writing in place to a
    -- device, a FIFO, or one of the process's own descriptors (`-o /dev/stdout`, see [`Fs.output`]). A rename would
    -- replace that target with a regular file. Nothing is written until the whole binary is in memory and matches its
    -- digest.
    local response, open_trouble = Http.open(binary, opening())
    if response == nil then return undone(binary .. ": " .. tostring(open_trouble)) end
    if response.status < 200 or response.status >= 300 then
      local _, _ = response:close()
      return undone(binary .. ": HTTP " .. tostring(response.status))
    end
    local body, over = Stream.read_at_most(response, max_binary)
    local _, _ = response:close()
    if body == nil then return undone(binary .. ": " .. tostring(over)) end
    if over then
      return undone(binary .. ": more than " .. plural.count(max_binary, "byte"))
    end
    local got = Hash.hex_sha256(body)
    if got ~= digest then
      return fail(binary .. ": sha256 mismatch: want " .. digest .. ", got " .. got)
    end
    if target ~= nil then
      -- Use mode 0755 if the target became a regular file since the earlier check.
      local ok, write_trouble = Fs.write_output(target, body, 0x1ed)
      if not ok then return undone(tostring(write_trouble)) end
    end
  end

  if pin == "-" then
    local status = written(to.out(pin_lines))
    if status ~= bare.ok then return status end
  elseif pin ~= nil then
    local ok, write_trouble = Fs.write_output(pin, pin_lines)
    if not ok then return undone(tostring(write_trouble)) end
  end
  if launcher ~= nil and launcher_text ~= nil then
    local ok, write_trouble = Fs.write(launcher, launcher_text, 0x1ed)
    if not ok then return undone(tostring(write_trouble)) end
  end
  if kept ~= nil then return written(to.out(kept .. "\n")) end
  return bare.ok
end

--- Runs `cosmic release [list | get | pin | launcher] [options]` and returns the exit code, as [`run_read`]
--- describes. `argv` is the command line with `release` at slot 1. `io` receives output, errors and requests;
--- defaults to the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("release", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `release` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads GitHub releases and never the tree, so it is
--- never stale-checked (`bare` in cmd/cosmic/verb_spec.tl).
verb.spec = {
  name = "release",
  guide = "none: finds and fetches cosmic's own releases, described by `cosmic help release`",
  tests = { "cmd.cosmic.release_test", "internal.build.pinned_launcher_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`release` prints the release, the list or the cached path and nothing after, and exits 0 when it " ..
    "did what was asked, 1 when no release matches or one fails verification, 2 " ..
    "for a command line it refused, 5 when the releases could not be listed, one could not be fetched, or a file or its output " ..
    "could not be written.",
  passthrough = "every case reaches GitHub's API, so cmd/cosmic/release_test.tl holds it over a scripted transport",
}

return verb
