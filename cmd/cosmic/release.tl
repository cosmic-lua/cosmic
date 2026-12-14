--- `cosmic release`: finds cosmic's own releases, picks one, and
--- downloads and verifies it. A release is the `YYYYMMDD-<commit>`
--- prerelease (the UTC day of the commit, then the commit) that
--- ci/prerelease.tl publishes for a commit on main; the
--- earlier ones are tagged `next-<commit>`, and both are found,
--- the tag of each kept as it is,
--- holding three assets: `cosmic`, `SHA256SUMS` (`<sha256>  cosmic`) and
--- `source.json` (the commit, the digest and the run that made it).
---
--- The releases are found through their tags and main's history. The
--- API's list of releases is no use: it serves only the first 1000, page
--- 11 responding 422 or not by the server it reaches, and orders them by
--- the day of each tagged commit, so a draft published days after its
--- commit lands among the old. Instead the API's git matching-refs names
--- every tag in one request (all of them, a few hundred bytes each,
--- those of neither form passed over); main's commits are read newest first, a page of 100 at a time;
--- and each commit that has a tag is asked for its release by the tag,
--- until enough are found. ci/prerelease.tl makes the tag
--- before the draft, so a tag may have only a draft, or nothing, behind
--- it: the API responds 404 for either, and the commit is passed over. So
--- the newest release is that of the latest commit on main that has one,
--- three requests. The history read ends once every tagged commit has
--- been passed, or at its end, and fails rather than give part of it past
--- 100 pages. A draft, a release tagged neither `YYYYMMDD-<40 hex>` nor
--- `next-<40 hex>` and one
--- missing any of the three assets, or with others, are passed over.
---
--- With no criterion the newest is picked. `--commit <hex>` keeps the
--- release whose commit starts with the hex (7 to 40 digits), and
--- `--until <time>` those published at or before an RFC 3339 time, or by
--- the end of a date in UTC: main's commits are read from the last one
--- made by then (a release is published after its commit), and the
--- first whose release was published by then is the pick. Both may be
--- given. A prefix that matches two releases is refused, naming both.
---
--- A `--commit` reads no history: matching-refs names every tag, those
--- whose commit starts with the prefix are kept (a date comes before the
--- commit in a tag, so the API cannot match it), and each is asked for
--- its release by its tag, so a prefix naming more than 10 tags is
--- refused as too short to tell one. Its matches are sorted newest first
--- by when they were published.
---
--- A release is verified before anything about it is printed or kept:
--- its SHA256SUMS names one digest for `cosmic`, and its source.json
--- names the tag's commit and that digest. A binary written anywhere is
--- downloaded beside its target and renamed into place only once its
--- sha256 is that digest, so a failed check leaves nothing. A device, a
--- FIFO or `/dev/stdout` at `-o`, or at `pin`'s file, is written in place
--- instead ([`Fs.output`]), once the whole binary is in memory (256 MiB
--- at most) and verified, with no execute bit; a link to one is
--- refused. A launcher is a file, never a device. The trust
--- rests on TLS to GitHub, with a classical key exchange (GitHub offers
--- no post-quantum one yet): the assets are not signed, so the checks
--- catch a release that disagrees with itself or a broken transfer, not
--- a forged release.
---
--- What it does with the release:
---
--- * no command: prints the release as the three lines of
---   ci/cosmic-driver.pin (commit, URL, sha256), or with `--json` an
---   object, without downloading the binary.
--- * `list`: prints the matches, up to `-n` (20 by default), in main's
---   order, latest commit first (by `--commit`, newest published first):
---   the publication time and commit, a line each, or with `--json` an
---   array. Each costs a request, against an unauthenticated limit of 60
---   an hour. Nothing is downloaded or verified.
--- * `get -o <file>`: writes the binary there, mode 0755.
--- * `get --cache`: writes it where bin/cosmic-bootstrap caches the pin's,
---   `$XDG_CACHE_HOME/cosmic/bootstrap/cosmic-<sha256>`, and prints that
---   path, as an absolute `XDG_CACHE_HOME` or `HOME` names it ([`Fs.cache_dir`]).
---   A file already there whose sha256 is the digest is kept, and
---   made executable, as a run cut off before its chmod would leave it.
--- * `pin <file>`: writes the three pin lines there, once the binary's
---   bytes are verified: streamed and hashed when neither `-o` nor
---   `--cache` keeps them.
--- * `launcher <file>`: sets a project up to run on the release. It
---   writes the pin as `pin <file>.pin` does, then at `<file>`, mode
---   0755, the shell script that fetches, verifies, caches and runs the
---   release that pin names ([`build.pinned_launcher`]), which a project
---   keeps as its own bin/cosmic. `pin <file>.pin` moves the pin
---   from then on.
---
--- `GH_TOKEN`, when set, goes with the API's requests, and with nothing
--- else, lifting the unauthenticated rate limit of 60 an hour; a GitHub
--- Actions step sets it from `github.token`. Every redirect must stay on
--- https.
---
--- It prints no summary: its output is data for a pipe. Exits 0 when it
--- did what was asked; 1 when the releases could not be listed, none
--- matches, or one fails verification; 2 for a command line it refused;
--- 5 when a file of the release could not be fetched, or a file or its
--- output could not be written.
---
--- The repository is cosmic-lua/cosmic, fixed: a fork's releases are
--- not the ones the pin and bin/cosmic-bootstrap name.

local bare = require("build.bare")
local Verb = require("cmd.cosmic.help.release")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local pinned_launcher = require("build.pinned_launcher")
local plural = require("build.plural")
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
    --- For a test, in place of the network: the [`Http.Options.script`]
    --- of each request in turn, a request past the last given an
    --- empty result.
    script?: {{string}}
    --- Whether every request takes a classical key exchange too
    --- ([`Http.Options.classical`]), true or false. When it is not given,
    --- GitHub's own hosts take one and a test's stand-ins do not.
    classical?: boolean
    --- In place of GitHub's, for a test whose script cannot speak TLS:
    --- the API's URL of the repository and the prefix of a release's asset URLs,
    --- which the printed and pinned URLs still name GitHub's.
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
    --- The binary's download URL, as ci/cosmic-driver.pin names it.
    url: string
  end
  --- The digest SHA256SUMS names for `cosmic`, or nil and why.
  sums_digest: function(text: string): string?, string
  --- The three lines of ci/cosmic-driver.pin for a release.
  pin_text: function(tag: string, commit: string, digest: string): string
  --- Whether the requests take a classical key exchange too: what
  --- `asked` says when it is given, else true for GitHub's own API and
  --- asset hosts (no stand-in for either) and false for a test's.
  classical_for: function(api_stand_in?: string, downloads_stand_in?: string, asked?: boolean): boolean
end

--- `release`'s commands, by name: `show`, typed by no word, `list`, `get`, `pin` and `launcher`.
local commands <const> = assert(Verb.subcommands, "release names its commands")

local repository <const> = "cosmic-lua/cosmic"
local api <const> = "https://api.github.com/repos/" .. repository
local downloads <const> = "https://github.com/" .. repository .. "/releases/download/"
local per_page <const> = 100
--- The most tags a `--commit` prefix may name, each a request: more is a
--- prefix too short to tell one release, and would cost about what
--- reading every page does.
local max_tags <const> = 10
--- The most pages of main's history one scan reads, against a runaway:
--- 10000 commits, past the first release.
local max_pages <const> = 100
--- What SHA256SUMS or source.json may weigh; each is a line or two.
local max_small <const> = 65536
--- The most a binary written in place is held to in memory, while its
--- digest is checked: many times a release's size.
local max_binary <const> = 256 * 1024 * 1024

--- Why a download stops, and the exit code the run stops with.
local record Miss
  code: integer
  why: string
end

--- One asset of a release, as the API lists it.
local record Asset
  name: string
end
--- One release, as the API lists it. Only what is read is kept.
local record ApiRelease
  tag_name: string
  draft: boolean
  prerelease: boolean
  published_at: string?
  assets: {Asset}
end
local RELEASE <const>: Shape.Typed<ApiRelease> = Shape.record_of("ApiRelease")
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

local required_assets <const> = { "cosmic", "SHA256SUMS", "source.json" }

--- The release's binary URL, as bin/cosmic-bootstrap requires the pin to
--- name it.
local function binary_url(tag: string): string
  return downloads .. tag .. "/cosmic"
end

--- The commit a release tag names, or nil for a tag that is not one:
--- `YYYYMMDD-<40 hex>`, or `next-<40 hex>` as the earlier releases are.
local function tag_commit(tag: string): string?
  local commit = tag:match("^next%-(%x+)$")
  if commit == nil then commit = tag:match("^%d%d%d%d%d%d%d%d%-(%x+)$") end
  if commit == nil or #commit ~= 40 or commit:find("[A-F]") ~= nil then return nil end
  return commit
end

function verb.sums_digest(text: string): string?, string
  local found: string? = nil
  for line in text:gmatch("[^\n]+") do
    -- `*` marks a digest of a file read in binary mode, as sha256sum -b writes it.
    local digest, name = line:match("^(%x+) [ *](.+)$")
    if digest ~= nil and name == "cosmic" then
      if found ~= nil then return nil, "SHA256SUMS names cosmic twice" end
      if #digest ~= 64 then return nil, "SHA256SUMS's digest for cosmic is not a sha256" end
      found = digest:lower()
    end
  end
  if found == nil then return nil, "SHA256SUMS names no digest for cosmic" end
  return found, ""
end

-- GitHub offered no hybrid ML-KEM key exchange (api.github.com,
-- 2026-12-08), so strict post-quantum TLS fails there. A classical one is
-- taken for GitHub's hosts alone, as ci/ and build/ do. The cost: the
-- trust in a release, and GH_TOKEN, rest on a classical key exchange, so
-- a recorded session could be read by a future quantum computer.
-- TODO: take strict post-quantum TLS with GitHub once api.github.com and
-- its asset hosts offer a hybrid ML-KEM key exchange.
function verb.classical_for(api_stand_in?: string, downloads_stand_in?: string, asked?: boolean): boolean
  if asked ~= nil then return asked end
  return api_stand_in == nil and downloads_stand_in == nil
end

function verb.pin_text(tag: string, commit: string, digest: string): string
  return commit .. "\n" .. binary_url(tag) .. "\n" .. digest .. "\n"
end

--- The release `r` names, or nil when it is not a published release
--- holding the three assets and no others, as ci/prerelease.tl
--- publishes one. It may be a prerelease or no longer one: promote.yml
--- makes the newest the latest release each week (ci/release_promote.tl).
local function usable(r: ApiRelease): verb.Release?
  local published = r.published_at
  if r.draft or published == nil or #r.assets ~= #required_assets then
    return nil
  end
  local commit = tag_commit(r.tag_name)
  if commit == nil then return nil end
  local names: mut {string:boolean} = {}
  for _, asset in ipairs(r.assets) do
    names[asset.name] = true
  end
  for _, name in ipairs(required_assets) do
    if names[name] ~= true then return nil end
  end
  return { tag = r.tag_name, commit = commit, published_at = published, url = binary_url(r.tag_name) }
end

--- How many requests a run has made, which picks each one's script.
local record Requests
  mut made: integer
end

local standard: verb.Io = { out = bare.out, err = bare.err }

--- `cosmic release [list | get | pin | launcher] [options]`: returns the exit code.
--- @param argv the command line, `release` at slot 1
--- @param io where output, complaints and requests go; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  local complain = bare.complainer("release", to.err)
  -- The command the line names: no word, or an option first, is `show`.
  local first = argv[2]
  local named = first ~= nil and first:sub(1, 1) ~= "-"
  local command_name = if named and first ~= nil then first else "show" end
  local refuser = Flags.refuser(Verb, "cosmic release", complain)
  -- `show` is typed by no word: a line naming it is refused as any other unknown word is.
  local described = if named and command_name == "show" then nil else commands[command_name] end
  if described == nil then return refuser("no such subcommand: " .. command_name) end
  local command: Flags.Command = described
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

  local spec = assert(command.spec, "each command has options")
  local flags, trouble = Flags.parse(argv, if named then 3 else 2 end, spec)
  if flags == nil then return refuse(trouble) end
  local parsed: Flags.Parsed = flags
  -- `pin` and `launcher` take the file to write; the others take no word.
  local takes_file = command_name == "pin" or command_name == "launcher"
  local word_count = if takes_file then 1 else 0 end
  local stray = parsed.words[1]
  if not named and stray ~= nil and commands[stray] ~= nil then
    return refuse("put the command first: cosmic release " .. stray .. " [options]")
  end
  if #parsed.words ~= word_count then
    return refuse((if takes_file then "takes one file" else "takes no words" end) .. ", but was given " ..
        plural.count(#parsed.words, "word"))
  end
  local prefix = parsed.values["--commit"]
  if prefix ~= nil then
    if #prefix < 7 or #prefix > 40 or prefix:find("[^%x]") ~= nil then
      return refuse("--commit wants 7 to 40 hex digits, not " .. prefix)
    end
    prefix = prefix:lower()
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
      return refuse("--until wants an RFC 3339 time or a date, not " .. until_text)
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
    -- Before anything is asked of the network or written: a name that could not be a file's, or is a
    -- directory's, would leave a pin with no launcher beside it.
    local directory_status, _ = Fs.status(launcher)
    local directory = directory_status ~= nil and directory_status.is_dir
    if launcher:sub(-1) == "/" or directory == true then
      return refuse(launcher .. " is a directory: it takes the file to write the launcher to")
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

  local repo_url = to.api or api
  local classical = verb.classical_for(to.api, to.downloads, to.classical)
  local releases_url = repo_url .. "/releases"
  local assets_url = to.downloads or downloads
  local token = getenv("GH_TOKEN")
  local https_only: {string} = { "https" }
  local requests: Requests = { made = 0 }
  local function never(): boolean return false end
  --- The canned reply of the next request, when a test gives them.
  local function scripted(): {string}?
    requests.made = requests.made + 1
    local scripts = to.script
    if scripts == nil then return nil end
    return scripts[requests.made] or { "" }
  end
  --- The options of one call to the API. It takes no redirect: its token
  --- is for the API's own origin, and a response that moved (a renamed
  --- repository) fails rather than be followed.
  local function asking(headers: {string:string}): Http.GetOptions
    return { timeout_ns = Http.FOREVER, script = scripted(), headers = headers, follow = false,
      redirect_protocols = https_only, cancelled = never, roots = "minimal", classical = classical }
  end
  --- The options of opening an asset. SHA256SUMS names the digest each
  --- download is checked against, so it trusts the minimal roots
  --- (and $SSL_CERT_FILE's), not every root the binary carries, as
  --- `cosmic refresh` does.
  local function opening(): Http.OpenOptions
    return { timeout_ns = Http.FOREVER, script = scripted(), follow = true,
      redirect_protocols = https_only, cancelled = never, roots = "minimal", classical = classical }
  end
  --- The options of downloading an asset, checked against `sha256`.
  local function downloading(sha256: string, cancelled: function(): boolean): Http.DownloadOptions
    return { timeout_ns = Http.FOREVER, script = scripted(), follow = true, digests = { ["sha256"] = sha256 },
      redirect_protocols = https_only, cancelled = cancelled, roots = "minimal",
      classical = classical }
  end

  --- One request to the API: the body, or nil and why. A 404 is nil and "".
  local function call(url: string): string?, string
    local headers: mut {string:string} = {
      ["Accept"] = "application/vnd.github+json",
      ["X-GitHub-Api-Version"] = "2022-11-28",
      ["User-Agent"] = "cosmic-release",
    }
    if token ~= "" then headers["Authorization"] = "Bearer " .. token end
    local requested = to.requested
    if requested ~= nil then requested(url) end
    local got, why = Http.get(url, asking(headers))
    if got == nil then return nil, url .. ": " .. tostring(why) end
    local status = tostring(got.status)
    if got.status == 404 then return nil, "" end
    if got.status == 403 or got.status == 429 then
      local hint = ""
      if token == "" then hint = " (set GH_TOKEN to lift the unauthenticated limit)" end
      return nil, url .. ": HTTP " .. status .. ", likely the API's rate limit" .. hint
    end
    if got.status < 200 or got.status >= 300 then
      return nil, url .. ": HTTP " .. status
    end
    return got.body, ""
  end

  local function wanted(r: verb.Release): boolean
    if prefix ~= nil and r.commit:sub(1, #prefix) ~= prefix then return false end
    if until_ns ~= nil then
      local at, _ = Time.parse_rfc3339(r.published_at)
      if at == nil or at > until_ns then return false end
    end
    return true
  end

  -- The matches, newest first: up to `need` of them from main's history,
  -- or every one a `--commit` names.
  local function matches(need: integer): {verb.Release}?, string
    local found: mut {verb.Release} = {}
    local seen: mut {string:boolean} = {}
    local function take(r: ApiRelease)
      local release = usable(r)
      if release ~= nil and seen[release.tag] == nil and wanted(release) then
        seen[release.tag] = true
        found[#found + 1] = release
      end
    end
    local function sorted(): {verb.Release}
      -- RFC 3339 in UTC, as the API writes every time, sorts as text.
      table.sort(found, function(a: verb.Release, b: verb.Release): boolean
        if a.published_at ~= b.published_at then return a.published_at > b.published_at end
        return a.tag > b.tag
      end)
      return found
    end
    --- Every tag of the repository that names a release's commit, by
    --- commit, in the order the API lists them; nil and why on failure.
    local function tagged_commits(): {string:{string}}?, {string}, string
      local refs_url = repo_url .. "/git/matching-refs/tags"
      local refs_text, refs_why = call(refs_url)
      if refs_text == nil then
        if refs_why == "" then refs_why = refs_url .. ": HTTP 404" end
        return nil, {}, refs_why
      end
      local refs, refs_trouble = Shape.decode_into(refs_text, REFS)
      if refs == nil then return nil, {}, refs_url .. ": no list of refs: " .. refs_trouble end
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
        return nil, plural.count(#tags, "tag") .. " are of commits starting with " .. prefix .. "; give more of it"
      end
      for _, tag in ipairs(tags) do
        local url = releases_url .. "/tags/" .. tag
        local text, why = call(url)
        -- A tag with no release, or only a draft's, gets a 404.
        if text == nil and why ~= "" then return nil, why end
        if text ~= nil then
          local r, shape_trouble =
            Shape.decode_into(text, RELEASE.spec, { null_value = Json.null })
          if r == nil then return nil, url .. ": no release: " .. shape_trouble end
          take(r)
        end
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
      local url = repo_url .. "/commits" .. query .. "&page=" .. tostring(page)
      local text, why = call(url)
      if text == nil then
        if why == "" then why = url .. ": HTTP 404" end
        return nil, why
      end
      local commits, shape_trouble = Shape.decode_into(text, HISTORY)
      if commits == nil then return nil, url .. ": no list of commits: " .. shape_trouble end
      for _, commit in ipairs(commits) do
        -- History that grew between two pages' requests repeats a commit.
        local commit_tags = tagged[commit.sha]
        if commit_tags ~= nil and asked[commit.sha] == nil then
          asked[commit.sha] = true
          unpassed = unpassed - 1
          for _, tag in ipairs(commit_tags) do
            local release_url = releases_url .. "/tags/" .. tag
            local release_text, release_why = call(release_url)
            if release_text == nil and release_why ~= "" then return nil, release_why end
            if release_text ~= nil then
              local r, release_trouble =
                Shape.decode_into(release_text, RELEASE.spec, { null_value = Json.null })
              if r == nil then return nil, release_url .. ": no release: " .. release_trouble end
              take(r)
              if #found >= need then return found, "" end
            end
          end
          if unpassed == 0 then return found, "" end
        end
      end
      if #commits < per_page then return found, "" end
    end
    return nil, repo_url .. ": main's history runs past " .. plural.count(max_pages, "page") ..
      " with tags not yet passed"
  end

  local function written(ok: boolean, why: string): integer
    return bare.written(complain, ok, why)
  end

  if listing then
    local count = assert(parsed.integers["-n"], "list's -n has a default")
    local found, why = matches(count)
    if found == nil then return fail(why) end
    local shown: mut {verb.Release} = {}
    for _, r in ipairs(found) do
      if #shown == count then break end
      shown[#shown + 1] = r
    end
    if as_json then
      if #shown == 0 then return written(to.out("[]\n")) end
      local encoded = assert(Json.encode_any(shown, { layout = "expanded" }))
      return written(to.out(encoded .. "\n"))
    end
    local lines: mut {string} = {}
    for _, r in ipairs(shown) do
      lines[#lines + 1] = r.published_at .. "  " .. r.commit .. "\n"
    end
    return written(to.out(table.concat(lines)))
  end

  local found, why = matches(1)
  if found == nil then return fail(why) end
  local release = found[1]
  if release == nil then
    local where = ""
    if prefix ~= nil then
      where = ", among the tags of commits starting " .. prefix
    end
    if until_text ~= nil then where = where .. ", published by --until " .. until_text end
    return fail("no release matches" .. where)
  end
  local second = found[2]
  if prefix ~= nil and second ~= nil then
    return fail("the commits of two releases start with " .. tostring(prefix) .. ", " .. release.commit ..
        " and " .. second.commit .. "; give more of it")
  end

  --- The release's file `name`, whole, or nil and a [`Miss`]: [`bare.undone`] when it could not be
  --- fetched, [`bare.failed`] when it is larger than a release's own file can be.
  local function small(name: string): string?, Miss
    local url = assets_url .. release.tag .. "/" .. name
    local response, open_trouble = Http.open(url, opening())
    if response == nil then
      return nil, { code = bare.undone, why = url .. ": " .. tostring(open_trouble) }
    end
    local body, read_trouble: string?, string = nil, ""
    if response.status >= 200 and response.status < 300 then
      -- One byte past the cap tells a body at it from one over it.
      local body_got, read_trouble_failure = Stream.read_all(Stream.limit(response, max_small + 1))
      body, read_trouble = body_got, if body_got == nil then tostring(read_trouble_failure) else "" end
    end
    local _, _ = response:close()
    if response.status < 200 or response.status >= 300 then
      return nil, { code = bare.undone, why = url .. ": HTTP " .. tostring(response.status) }
    end
    if body == nil then return nil, { code = bare.undone, why = url .. ": " .. read_trouble } end
    if #body > max_small then
      return nil, { code = bare.failed, why = url .. ": more than " .. plural.count(max_small, "byte") }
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
  local digest: string = summed
  local source_text, source_miss = small("source.json")
  if source_text == nil then
    complain(source_miss.why)
    return source_miss.code
  end
  local source, decode_trouble = Shape.decode_into(source_text, SOURCE.spec)
  if source == nil then
    return fail(release.tag .. ": source.json is no source record: " .. decode_trouble)
  end
  if source.commit ~= release.commit then
    return fail(release.tag .. ": source.json names commit " .. source.commit)
  end
  if source.digest ~= digest then
    return fail(release.tag .. ": source.json names digest " .. source.digest .. ", SHA256SUMS " .. digest)
  end

  if target == nil and not to_cache and pin == nil then
    if as_json then
      local encoded = assert(Json.encode({ tag = release.tag, commit = release.commit,
        published_at = release.published_at, url = release.url, sha256 = digest }, { layout = "expanded" }))
      return written(to.out(encoded .. "\n"))
    end
    return written(to.out(verb.pin_text(release.tag, release.commit, digest)))
  end

  local binary = assets_url .. release.tag .. "/cosmic"
  local function download_until(path: string, cancelled: function(): boolean): Miss?
    local done, failed = Http.download(binary, path, downloading(digest, cancelled))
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
  --- Downloads the binary to `path`, renamed into place once verified.
  --- Held for the download and closed however it leaves, a guard ends it
  --- on SIGHUP, SIGINT or SIGTERM with no temporary file left, and closing it
  --- delivers the signal again, so the process still dies of it. A guard
  --- that cannot be had leaves the download uninterruptible. Nil when it
  --- is in place, else a [`Miss`]: [`bare.failed`] for a binary that does
  --- not match its digest, [`bare.undone`] for any other failure.
  local function download(path: string): Miss?
    local held, _ = Signal.guard()
    if held == nil then return download_until(path, never) end
    local guard <close> = held
    return download_until(path, function(): boolean return guard:cancelled() ~= 0 end)
  end

  local kept: string? = nil
  local in_place = false
  if target ~= nil then
    local looked, look_trouble = Fs.in_place(target)
    if looked == nil then return undone(tostring(look_trouble)) end
    in_place = looked
  end
  if target ~= nil and in_place then
    -- A device, a FIFO or one of the process's own descriptors (`-o
    -- /dev/stdout`) takes the binary in place ([`Fs.output`]): a rename
    -- would put a regular file where it was. Nothing reaches it until
    -- the whole binary is in memory and matches its digest.
    local response, open_trouble = Http.open(binary, opening())
    if response == nil then return undone(binary .. ": " .. tostring(open_trouble)) end
    if response.status < 200 or response.status >= 300 then
      local _, _ = response:close()
      return undone(binary .. ": HTTP " .. tostring(response.status))
    end
    local body, read_trouble = Stream.read_all(Stream.limit(response, max_binary + 1))
    local _, _ = response:close()
    if body == nil then return undone(binary .. ": " .. tostring(read_trouble)) end
    if #body > max_binary then
      return fail(binary .. ": more than " .. plural.count(max_binary, "byte"))
    end
    local got = Hash.hex_sha256(body)
    if got ~= digest then
      return fail(binary .. ": sha256 mismatch: want " .. digest .. ", got " .. got)
    end
    -- 0755 where the target turned into a file since the look.
    local ok, write_trouble = Fs.write_output(target, body, 0x1ed)
    if not ok then return undone(tostring(write_trouble)) end
  elseif target ~= nil then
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
    -- Only the pin is kept, so the bytes are hashed as they arrive.
    local response, open_trouble = Http.open(binary, opening())
    if response == nil then return undone(binary .. ": " .. tostring(open_trouble)) end
    local hashing = assert(Stream.hashing("sha256"))
    local copied, copy_trouble: integer?, string = nil, ""
    if response.status >= 200 and response.status < 300 then
      local copied_got, copy_trouble_failure = Stream.copy(response, hashing)
      copied, copy_trouble = copied_got, if copied_got == nil then tostring(copy_trouble_failure) else "" end
    end
    local _, _ = response:close()
    if response.status < 200 or response.status >= 300 then
      return undone(binary .. ": HTTP " .. tostring(response.status))
    end
    if copied == nil then return undone(binary .. ": " .. copy_trouble) end
    local got = Codec.hex((assert(hashing:digest())))
    if got ~= digest then
      return fail(binary .. ": sha256 mismatch: want " .. digest .. ", got " .. got)
    end
  end

  if pin == "-" then
    local status = written(to.out(verb.pin_text(release.tag, release.commit, digest)))
    if status ~= bare.ok then return status end
  elseif pin ~= nil then
    local ok, write_trouble = Fs.write_output(pin, verb.pin_text(release.tag, release.commit, digest))
    if not ok then return undone(tostring(write_trouble)) end
  end
  if launcher ~= nil and launcher_text ~= nil then
    local ok, write_trouble = Fs.write(launcher, launcher_text, 0x1ed)
    if not ok then return undone(tostring(write_trouble)) end
  end
  if kept ~= nil then return written(to.out(kept .. "\n")) end
  return bare.ok
end

--- The `release` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads GitHub's
--- releases, never the tree: never stale-checked (`bare` in
--- cmd/cosmic/verb_spec.tl).
verb.spec = {
  name = "release",
  guide = "none: finds and fetches cosmic's own releases, described by `cosmic help release`",
  tests = { "cmd.cosmic.release_test", "build.pinned_launcher_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  bare = true,
  takes = "the criteria a release must meet",
  exits = "`release` prints the release, the list or the cached path and nothing after, and exits 0 when it " ..
    "did what was asked, 1 when the releases could not be listed, none matches or one fails verification, 2 " ..
    "for a command line it refused, 5 when a file of the release could not be fetched or a file or its output " ..
    "could not be written.",
  passthrough = "every case reaches GitHub's API, so cmd/cosmic/release_test.tl holds it over a scripted transport",
}

return verb
