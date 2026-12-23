--- Rewrites `vendor/<name>/` trees from the upstream archives their
--- PINs name, keeping only the files the build reads.
---
---     cosmic --standalone internal/build/vendor.tl [name...]
---     cosmic --standalone internal/build/vendor.tl vendor/<name> <archive>
---
--- Like [`internal/build/zig.tl`], this runs standalone -- against the running
--- binary's own standard library, never the tree it sits in -- so it
--- requires `cosmic.*` modules only and holds everything it needs.
---
--- With no archive argument it fetches for itself. Every `name` (every
--- `vendor/*/PIN` by default) is downloaded from its PIN's `url` into
--- `$XDG_CACHE_HOME/cosmic/vendor` (default `$HOME/.cache/cosmic/vendor`;
--- see [`Fs.cache_dir`]), checked against every digest the PIN names --
--- `sha256`, `sha3-256` or both, at least one -- and then rewritten
--- exactly as the two-argument form does. A PIN names the digest its
--- upstream publishes: sqlite.org publishes SHA3-256 alone. A cached
--- file is reused only when every digest still matches the PIN's. This
--- is what [`bin/vendor`] runs; the repository is found from this
--- script's own path, so it works from any working directory.
---
--- The two-argument form rewrites one tree directly from an archive
--- already on disk, without fetching or verifying it. The archive is
--- read with [`cosmic.archive`], whatever its format, and unpacked with
--- [`Archive.extract`] (which refuses absolute and `..` entry paths and
--- keeps permission bits) into a scratch directory beside the tree, so a
--- refused or broken archive never leaves the tree half rewritten. Paths
--- lose a leading `./` and then PIN's `strip` prefix. A file is kept
--- when a `keep` glob matches it and no `drop` glob does: `*` matches
--- within one path segment, `**` across them. Every `keep` must match
--- something, so an upstream rename fails here rather than in the build.
---
--- A PIN whose `url` is a GitHub archive (`.../archive/refs/tags/<tag>.tar.gz`
--- or `.../archive/<commit>.tar.gz`) is made with git rather than
--- downloaded ([`Vendor.github_archive`]): the one ref fetched at depth 1,
--- `git archive` under the PIN's `strip`, through `gzip -n`, which are the
--- bytes GitHub serves, and reach GitHub where a proxy refuses its archive
--- URLs but allows clones. The PIN's digests check them as a download's.
---
--- To move a PIN to another release, set its `version`, `url` and `strip`,
--- set its digest to zeros, and run `bin/vendor <name>`: it refuses the tree
--- and names the digest of the bytes it got. (The old digest would match the
--- old release's cached download where both files have one name.) Hold the
--- new one against what upstream publishes, or a download from another host,
--- before it goes in the PIN, then run it again. Move a `signature` line's
--- URL too: the run then holds the new release to upstream's key.
---
--- A PIN with a `signature <url>` line names the detached OpenPGP signature
--- upstream publishes of the download, and its `signer <fingerprint>` line
--- the primary key that must have made it (its 40 hex digits), vendored as
--- `vendor/keys/<fingerprint>.gpg` (`gpg --export --export-options
--- export-minimal <fingerprint>`). A download that key did not sign is
--- refused though its digests match ([`Vendor.signed_by`]): a digest taken
--- from a bad download matches it. `gpgv` checks the signature, so GnuPG
--- must be installed to refetch such a tree, and the signature is fetched
--- each time, though the download be cached. Take a new signer's
--- fingerprint from two places that do not share a host.
---
--- A PIN with a `file <name>` line vendors a single file that is not an
--- archive at all (a `.pem`, say): its bytes become `<name>`, and every
--- `keep` must match that name. Without a `file` line, an archive
--- [`cosmic.archive`] cannot read is an error, never a single file.
---
--- Everything else in the tree but PIN is removed.
---
--- A PIN with a `feed <url>` line vendors a snapshot of a feed whose
--- newest state is all its URL serves (Mozilla's OneCRL, say), so its
--- `url` cannot be fetched again to the same bytes. Unnamed, such a tree
--- is kept as it is once its file matches the PIN's digests. Named
--- (`bin/vendor onecrl`), the feed's newest state is fetched, written as
--- the file, and the PIN's `version`, `url` and `sha256` rewritten to
--- name it ([`Vendor.feed_pin`]): the state's timestamp, and the feed's
--- URL asking for that timestamp.
---
--- A feed PIN with a `chain <file>` line also vendors the certificate
--- chain its state's content signature names (`metadata.signature.x5u`),
--- as that file, fetched with the state. The URL must lie under the
--- PIN's `chains <prefix>` line, and the PIN names its sha256 on a
--- `chain-sha256 <hex>` line: a tree whose chain differs is refused, as
--- one whose file differs is. No signature is checked here (this runs
--- standalone, on a release that may have no cosmic.x509): the tree's
--- test checks the snapshot under the vendored chain (internal/build/onecrl_test.tl).
local Archive = require("cosmic.archive")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Log = require("cosmic.log")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local String = require("cosmic.string")

local record Vendor
  record Pin
    url: string
    sha256: string
    sha3_256: string
    --- The URL of the download's detached OpenPGP signature, and the
    --- fingerprint of the primary key it must be by; both empty for none.
    signature: string
    signer: string
    strip: string
    --- The name a single-file PIN vendors its download as; empty for
    --- an archive.
    file: string
    --- A feed's URL, whose newest state the PIN's file is a snapshot of;
    --- empty for an ordinary download.
    feed: string
    --- The name a feed's signer chain is vendored as; empty for none.
    chain: string
    --- The URL prefix that chain must be fetched under.
    chains: string
    --- The sha256 the vendored chain must have; empty when the PIN names
    --- none (a PIN with a chain line must name one).
    chain_sha256: string
    keep: {string}
    drop: {string}
  end

  --- A feed PIN rewritten to name a snapshot ([`Vendor.feed_pin`]).
  record Rewrite
    --- The PIN's new text; "" when it could not be rewritten.
    text: string
    --- Why not; "" when it was.
    why: string
  end

  --- A digest a download is checked against.
  record Digest
    algorithm: Hash.Algorithm
    hex: string
  end

  --- What a GitHub archive URL names ([`Vendor.github_archive`]).
  record GitArchive
    --- The repository, as git clones it: `https://github.com/<owner>/<repo>`.
    remote: string
    --- What to fetch: `refs/tags/<tag>`, or a commit's 40 hex digits.
    ref: string
  end
end

local log = Log.new("vendor")

--- `vendor/<name>/PIN`'s text, as `key value` lines. A value is the
--- line's second word, so trailing blanks or a `\r` never become part
--- of it; `keep` and `drop` accumulate, and for every other key the
--- first line naming it wins.
function Vendor.read_pin(text: string): Vendor.Pin
  local url, sha256, sha3_256, strip, file, feed, chain, chains, chain_sha256 = "", "", "", "", "", "", "", "", ""
  local signature, signer = "", ""
  local keep: mut {string} = {}
  local drop: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for line in text:gmatch("[^\n]+") do
    local key, value = line:match("^([%w_%-]+)%s+(%S+)")
    if key == nil or value == nil then
      -- Not a `key value` line: it names nothing.
    elseif key == "keep" then
      keep[#keep + 1] = value
    elseif key == "drop" then
      drop[#drop + 1] = value
    elseif seen[key] ~= true then
      seen[key] = true
      if key == "url" then
        url = value
      elseif key == "sha256" then
        sha256 = value
      elseif key == "sha3-256" then
        sha3_256 = value
      elseif key == "signature" then
        signature = value
      elseif key == "signer" then
        signer = value
      elseif key == "strip" then
        strip = value
      elseif key == "file" then
        file = value
      elseif key == "feed" then
        feed = value
      elseif key == "chain" then
        chain = value
      elseif key == "chains" then
        chains = value
      elseif key == "chain-sha256" then
        chain_sha256 = value
      end
    end
  end
  return { url = url, sha256 = sha256, sha3_256 = sha3_256, signature = signature, signer = signer,
    strip = strip, file = file, feed = feed, chain = chain, chains = chains, chain_sha256 = chain_sha256,
    keep = keep, drop = drop }
end

--- `vendor/<name> <archive>`: argv[1] names a tree directly (it holds
--- a "/"), so it and argv[2] are read as the two-argument form.
function Vendor.is_direct_rewrite(argv: {string}): boolean
  local first = argv[1]
  return first ~= nil and argv[2] ~= nil and first:find("/", 1, true) ~= nil
end

--- The repository root, from this script's own path, Lua's `arg[0]`. Like
--- internal/build/zig.tl's, which names itself in its messages: each runs standalone
--- on cosmic.* modules alone, so neither can load the other's.
function Vendor.repo_root(script_path: string): string?, string
  local abs, trouble = Fs.absolute(script_path)
  if abs == nil then
    return nil, tostring(trouble)
  end
  local root = abs:match("^(.*)/internal/build/[^/]+%.tl$")
  if root == nil then
    return nil, script_path .. ": expected to run as .../internal/build/vendor.tl"
  end
  return root, ""
end

--- Every name `vendor/*/PIN` names under `root`, sorted.
function Vendor.all_names(root: string): {string}?, string
  local entries, trouble = Fs.list(root .. "/vendor")
  if entries == nil then
    return nil, tostring(trouble)
  end
  local names: mut {string} = {}
  for _, name in ipairs(entries) do
    local pinned_status, pin_trouble = Fs.status(root .. "/vendor/" .. name .. "/PIN")
    if pinned_status == nil then
      return nil, tostring(pin_trouble)
    end
    local pinned = pinned_status.exists
    if pinned then
      names[#names + 1] = name
    end
  end
  return names, ""
end

--- The digests `pin` names, as algorithm and hex, in a fixed order.
function Vendor.digests(pin: Vendor.Pin): {Vendor.Digest}
  local digests: mut {Vendor.Digest} = {}
  if pin.sha256 ~= "" then
    digests[#digests + 1] = { algorithm = "sha256", hex = pin.sha256 }
  end
  if pin.sha3_256 ~= "" then
    digests[#digests + 1] = { algorithm = "sha3-256", hex = pin.sha3_256 }
  end
  return digests
end

--- True when `path` exists and has every one of `digests`, at least one.
function Vendor.matches(path: string, digests: {Vendor.Digest}): boolean
  local data, _ = Fs.read(path)
  if data == nil or #digests == 0 then
    return false
  end
  for _, digest in ipairs(digests) do
    if Codec.hex(Hash.digest(digest.algorithm, data)) ~= digest.hex:lower() then
      return false
    end
  end
  return true
end

--- `path`, downloading `url` into it first unless it is already there
--- with every one of `digests`: a stale or corrupt cached file is
--- refetched, never reused, and [`Http.download`] checks each digest as
--- it writes, so a download that lacks one never lands.
function Vendor.fetch(url: string, path: string, digests: {Vendor.Digest}): string?, string
  if #digests == 0 then
    return nil, url .. ": no digest to check it against"
  end
  if Vendor.matches(path, digests) then
    return path, ""
  end
  local _, _ = Fs.remove(path)
  -- Upstream's host may have its certificate from any CA Mozilla trusts,
  -- and the download is held to the PIN's digests whoever serves it, so it
  -- trusts every root rather than the minimal set a request trusts by
  -- default.
  local want: mut {Hash.Algorithm:string} = {}
  for _, digest in ipairs(digests) do
    want[digest.algorithm] = digest.hex
  end
  -- `classical`: the upstream is held to its digests, and may offer no
  -- hybrid ML-KEM key exchange.
  local ok, trouble = Http.download(url, path, { timeout_ns = Http.FOREVER, roots = "mozilla", digests = want,
    classical = true })
  if not ok then
    return nil, tostring(trouble)
  end
  return path, ""
end

--- The repository and ref a GitHub archive URL names
--- (`https://github.com/<owner>/<repo>/archive/refs/tags/<tag>.tar.gz`, or
--- `.../archive/<commit>.tar.gz` with the commit's 40 hex digits), or nil
--- for any other URL. Its owner, repository and tag hold no `/`, `..` or
--- character a ref may not.
function Vendor.github_archive(url: string): Vendor.GitArchive?
  local owner, repo, rest = url:match("^https://github%.com/([%w%-_%.]+)/([%w%-_%.]+)/archive/(.+)%.tar%.gz$")
  if owner == nil or repo == nil or rest == nil or owner:find("..", 1, true) ~= nil or
      repo:find("..", 1, true) ~= nil then
    return nil
  end
  local remote = "https://github.com/" .. owner .. "/" .. repo
  local tag = rest:match("^refs/tags/([%w%-_%.]+)$")
  if tag ~= nil and tag:find("..", 1, true) == nil and tag:sub(1, 1) ~= "-" and tag:sub(1, 1) ~= "." then
    return { remote = remote, ref = "refs/tags/" .. tag }
  end
  if rest:match("^%x+$") ~= nil and #rest == 40 then
    return { remote = remote, ref = rest:lower() }
  end
  return nil
end

--- The commands that make GitHub's archive of `source`, each an argv, run
--- in order: an empty repository at `scratch`, a fetch of the one ref at
--- depth 1 (a commit too: GitHub serves one by its name), then `git archive
--- --format=tar` as `<scratch>.tar`, through `gzip -n` to
--- `<scratch>.tar.gz`: the bytes GitHub serves, which GNU gzip alone writes
--- (`git archive --format=tar.gz` compresses with git's own, to other bytes
--- GitHub serves nowhere). `tar.umask` is fixed so that no git configuration
--- changes the modes. Git reaches GitHub where its archive URLs are refused
--- (a proxy that allows clones alone); the PIN's digests then check the
--- archive as they would a download.
function Vendor.git_archive_commands(git: string, gzip: string, source: Vendor.GitArchive, prefix: string,
                                     scratch: string): {{string}}
  return {
    { git, "init", "-q", scratch },
    { git, "-C", scratch, "fetch", "-q", "--depth", "1", "--no-tags", source.remote, source.ref },
    { git, "-C", scratch, "-c", "tar.umask=0002", "archive", "--format=tar", "--prefix=" .. prefix,
      "-o", scratch .. ".tar", "FETCH_HEAD" },
    { gzip, "-n", "-f", scratch .. ".tar" },
  }
end

--- The variables that point git at a repository other than the one named
--- with `-C`: one set by a hook would have the fetch and archive work there.
local GIT_PLACES <const>: {string} = { "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE" }

--- Makes GitHub's archive of `source` as [`Vendor.git_archive_commands`]
--- says, in a scratch directory under `cache`, and moves it to `path` once
--- its bytes hold every one of `digests`. `path` and "", or nil and why:
--- a command that did not start or that failed, with what it wrote to
--- standard error, or bytes that do not match, with their sha256. No
--- scratch file is left behind, and bytes that do not match never reach
--- `path`.
local function git_archive(source: Vendor.GitArchive, prefix: string, cache: string, path: string,
                           digests: {Vendor.Digest}): string?, string
  local git, git_trouble = Proc.find("git")
  if git == nil then return nil, "git: " .. tostring(git_trouble) end
  local gzip, gzip_trouble = Proc.find("gzip")
  if gzip == nil then return nil, "gzip: " .. tostring(gzip_trouble) end
  local scratch = cache .. "/git-" .. Hash.hex_sha256(source.remote .. " " .. source.ref):sub(1, 16)
  local made = scratch .. ".tar.gz"
  local function clean()
    local _, _ = Fs.remove_tree(scratch)
    local _, _ = Fs.remove(scratch .. ".tar")
    local _, _ = Fs.remove(made)
  end
  clean()
  local env: mut {string:string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  for _, name in ipairs(GIT_PLACES) do
    env[name] = nil
  end
  env["GIT_TERMINAL_PROMPT"] = "0"
  for _, argv in ipairs(Vendor.git_archive_commands(git, gzip, source, prefix, scratch)) do
    local result, trouble = Child.run(argv, { env = env, stdout = "capture", stderr = "capture",
      timeout_ns = Child.FOREVER })
    if result == nil or result.code ~= 0 then
      clean()
      if result == nil then return nil, table.concat(argv, " ") .. ": " .. tostring(trouble) end
      return nil, ("%s %s: %s failed: %s"):format(source.remote, source.ref, table.concat(argv, " "),
        String.trim(result.stderr or ""))
    end
  end
  if Vendor.matches(made, digests) then
    local moved, move_trouble = Fs.rename(made, path)
    clean()
    if not moved then return nil, tostring(move_trouble) end
    return path, ""
  end
  local bytes, unread = Fs.read(made)
  clean()
  return nil, ("git archive of %s %s does not match the PIN: got %s. If the PIN's version did not change, the ref " ..
    "moved, or the gzip on PATH is not GNU's: do not take this digest"):format(source.remote, source.ref,
      if bytes ~= nil then "sha256 " .. Hash.hex_sha256(bytes) else "unread: " .. tostring(unread) end)
end

--- Whether `status`, what `gpgv --status-fd` wrote for a signature that it
--- found good, says that the key whose primary fingerprint is `signer` made
--- it: "", or why not. Any signature by a key past its expiry counts, since
--- the vendored copy is not renewed, and a release it signed in its time is
--- refetched later; one by a revoked key, or past an expiry of its own,
--- does not.
function Vendor.signed_by(status: string, signer: string): string
  local good, by = false, ""
  for line in status:gmatch("[^\r\n]+") do
    local word, rest = line:match("^%[GNUPG:%] (%u+) ?(.*)$")
    if word == "GOODSIG" or word == "EXPKEYSIG" then
      good = true
    elseif word == "VALIDSIG" and rest ~= nil then
      -- The primary key's fingerprint is the last word; the first is that
      -- of the subkey that signed.
      by = rest:match("(%x+)%s*$") or ""
    end
  end
  if not good or by == "" then return "holds no good signature" end
  if by:upper() ~= signer:upper() then return "is signed by " .. by .. ", not " .. signer end
  return ""
end

--- Holds the file at `path` to the detached signature at `signature`, by
--- the key vendored under `keys` as `<signer>.gpg`: "", or why it is refused.
function Vendor.check_signature(path: string, signature: string, keys: string, signer: string): string
  if signer:match("^%x+$") == nil or #signer ~= 40 then
    return "signer " .. signer .. " is not a fingerprint of 40 hex digits"
  end
  local keyring = keys .. "/" .. signer .. ".gpg"
  local held = Fs.status(keyring)
  if held == nil or not held.exists then return keyring .. ": the signer's key is not vendored" end
  local gpgv, missing = Proc.find("gpgv")
  if gpgv == nil then
    return "gpgv, which checks its signature, is needed (install GnuPG): " .. tostring(missing)
  end
  local result, trouble = Child.run({ gpgv, "--status-fd", "1", "--weak-digest", "SHA1", "--keyring", keyring,
    signature, path }, { stdout = "capture", stderr = "capture", timeout_ns = Child.FOREVER })
  if result == nil then return "gpgv: " .. tostring(trouble) end
  if result.code ~= 0 then
    return path .. " does not hold to its signature: " .. String.trim(result.stderr or "")
  end
  local why = Vendor.signed_by(result.stdout or "", signer)
  return if why == "" then "" else path .. " " .. why end
end

--- A glob as an anchored Lua pattern.
local function pattern_of(glob: string): string
  local escaped = glob:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0")
  local wild = escaped:gsub("%*%*", "\0"):gsub("%*", "[^/]*"):gsub("\0", ".*")
  return "^" .. wild .. "$"
end

local function matches(globs: {string}, path: string, used?: mut {string:boolean}): boolean
  local any = false
  for _, glob in ipairs(globs) do
    if path:match(pattern_of(glob)) then
      any = true
      if used ~= nil then
        used[glob] = true
      end
    end
  end
  return any
end

--- `path` without any leading `./` segments.
local function plain(path: string): string
  local out = path
  while out:sub(1, 2) == "./" do
    out = out:sub(3):gsub("^/+", "")
  end
  return out
end

--- The archive's files PIN keeps: by archive path, the path each lands
--- at under the tree. `cosmic pack --refresh` picks a fetched release's files
--- out of its archive with this too, by the rules its PIN names.
function Vendor.kept(pin: Vendor.Pin, entries: {Archive.Entry}): {string:string}?, string
  local out: mut {string:string} = {}
  local used: mut {string:boolean} = {}
  local strip = plain(pin.strip)
  for _, entry in ipairs(entries) do
    local path = plain(entry.path)
    if entry.kind == "file" and String.starts_with(path, strip) then
      local under = path:sub(#strip + 1)
      if under ~= "" and matches(pin.keep, under, used) and not matches(pin.drop, under) then
        out[entry.path] = under
      end
    end
  end
  for _, glob in ipairs(pin.keep) do
    if used[glob] ~= true then
      return nil, "keep " .. glob .. " matches nothing in the archive"
    end
  end
  return out, ""
end

--- Removes every entry under `tree` -- links included -- but PIN and
--- the `files` names, then every directory that leaves empty.
local function prune(tree: string, files: {string:boolean}, under?: string): boolean, string
  local directory = tree
  if under ~= nil then
    directory = tree .. "/" .. under
  end
  local entries, trouble = sys.readdir(directory)
  if entries == nil then
    return false, directory .. ": " .. trouble
  end
  for name, kind in pairs(entries) do
    local path = name
    if under ~= nil then
      path = under .. "/" .. name
    end
    -- A link to a directory is removed, not followed: readdir gives
    -- a link as "link", whatever it leads to.
    if kind == "dir" then
      local pruned, why = prune(tree, files, path)
      if not pruned then
        return false, why
      end
      local left, _ = Fs.list(tree .. "/" .. path)
      if left ~= nil and #left == 0 then
        local _, _ = sys.rmdir(tree .. "/" .. path)
      end
    elseif path ~= "PIN" and files[path] ~= true then
      local gone, why = Fs.remove(tree .. "/" .. path)
      if not gone then
        return false, tostring(why)
      end
    end
  end
  return true, ""
end

--- Empties `tree` of all but PIN, then moves each `scratch/<archive
--- path>` to `tree/<under>`. Returns how many files it moved.
local function install(tree: string, scratch: string, files: {string:string}): integer?, string
  local names: mut {string:boolean} = {}
  for _, under in pairs(files) do
    names[under] = true
  end
  local pruned, prune_trouble = prune(tree, names)
  if not pruned then
    return nil, prune_trouble
  end
  local count = 0
  for path, under in pairs(files) do
    local dir = under:match("^(.*)/[^/]+$")
    if dir ~= nil then
      local made, trouble = Fs.mkdirs(tree .. "/" .. dir)
      if not made then
        return nil, tostring(trouble)
      end
    end
    local moved, trouble = Fs.rename(scratch .. "/" .. path, tree .. "/" .. under)
    if not moved then
      return nil, tostring(trouble)
    end
    count = count + 1
  end
  return count, ""
end

--- A scratch directory beside `tree`, on the same filesystem, so what
--- is unpacked into it can be renamed into place.
local function scratch_beside(tree: string): string?, string
  local found_parent, found_name = tree:match("^(.*)/([^/]+)$")
  local parent = found_parent or "."
  local name = found_name or tree
  local template = parent .. "/." .. name .. ".vendor.XXXXXX"
  local made, trouble = sys.mkdtemp(template)
  if made == nil then
    return nil, template .. ": " .. trouble
  end
  return made, ""
end

--- Rewrites `tree` to exactly what `pin` keeps of the archive at
--- `archive_path`.
local function from_archive(tree: string, pin: Vendor.Pin, archive_path: string): integer?, string
  if #pin.keep == 0 then
    return nil, tree .. "/PIN: a PIN needs at least one keep"
  end
  local entries, list_trouble = Archive.list(archive_path)
  if entries == nil then
    return nil, archive_path .. ": " .. list_trouble.message
  end
  local files, keep_trouble = Vendor.kept(pin, entries)
  if files == nil then
    return nil, tree .. ": " .. keep_trouble
  end
  local scratch, scratch_trouble = scratch_beside(tree)
  if scratch == nil then
    return nil, scratch_trouble
  end
  local written, extract_trouble = Archive.extract(archive_path, scratch, {
    filter = function(path: string): boolean
      return files[path] ~= nil
    end,
  })
  local count: integer?
  local trouble = ""
  if written == nil then
    trouble = archive_path .. ": " .. tostring(extract_trouble)
  else
    count, trouble = install(tree, scratch, files)
  end
  -- What is left in the scratch directory is only litter; the
  -- extraction's or the install's own result is the one reported.
  local _, _ = Fs.remove_tree(scratch)
  if count == nil then
    return nil, trouble
  end
  return count, ""
end

--- Rewrites `tree` to hold just `download`'s own bytes, as `pin.file`.
local function as_single_file(tree: string, pin: Vendor.Pin, download: string): integer?, string
  if #pin.keep == 0 then
    return nil, tree .. "/PIN: a PIN needs at least one keep"
  end
  for _, glob in ipairs(pin.keep) do
    if not pin.file:match(pattern_of(glob)) then
      return nil, tree .. "/PIN: keep " .. glob .. " does not match file " .. pin.file
    end
  end
  local data, read_trouble = Fs.read(download)
  if data == nil then
    return nil, tostring(read_trouble)
  end
  local kept: {string:boolean} = { [pin.file] = true }
  if pin.chain ~= "" then
    kept = { [pin.file] = true, [pin.chain] = true }
  end
  local pruned, prune_trouble = prune(tree, kept)
  if not pruned then
    return nil, prune_trouble
  end
  local written, write_trouble = Fs.write(tree .. "/" .. pin.file, data)
  if not written then
    return nil, tostring(write_trouble)
  end
  return 1, ""
end

--- Rewrites `tree` from the download at `path`, as its PIN says.
local function rewrite(tree: string, path: string): integer?, string
  local text, pin_trouble = Fs.read(tree .. "/PIN")
  if text == nil then
    return nil, tostring(pin_trouble)
  end
  local pin = Vendor.read_pin(text)
  if pin.file ~= "" then
    if pin.file:find("/", 1, true) ~= nil or pin.file == "PIN" or pin.file:sub(1, 1) == "." then
      return nil, tree .. "/PIN: file " .. pin.file .. " is not a plain name"
    end
    return as_single_file(tree, pin, path)
  end
  return from_archive(tree, pin, path)
end

--- The timestamp of the feed state `body` holds, as digits, and "": its
--- top-level `timestamp`, in any member order. Nil and why when `body` is
--- no JSON object (a duplicate member is refused) or holds no integer
--- timestamp. internal/build/onecrl.tl's [`onecrl.timestamp`] reads it the same way.
function Vendor.feed_timestamp(body: string): string?, string
  local state, trouble = Json.decode_object(body)
  if state == nil then
    return nil, "is no JSON object: " .. tostring(trouble)
  end
  local timestamp = state["timestamp"]
  if timestamp is integer and timestamp >= 0 then
    return tostring(timestamp), ""
  end
  return nil, "names no timestamp for its state"
end

--- The URL of the signer chain the feed state `body` names
--- (`metadata.signature.x5u`) and "", or nil and why: `body` names none,
--- or one not under `chains` (an https prefix), or one holding a
--- character past letters, digits and `-_./`, or a `.` or `..` segment,
--- as internal/build/onecrl.tl's [`onecrl.chain_url`] refuses them.
function Vendor.feed_chain_url(body: string, chains: string): string?, string
  if chains:sub(1, 8) ~= "https://" or chains:sub(-1) ~= "/" then
    return nil, "names no https chains prefix ending in /"
  end
  local state, trouble = Json.decode_object(body)
  if state == nil then
    return nil, "is no JSON object: " .. tostring(trouble)
  end
  local metadata = Json.object_of(state["metadata"])
  local signature = if metadata ~= nil then Json.object_of(metadata["signature"]) else nil end
  local x5u = if signature ~= nil then Json.string_of(signature["x5u"]) else nil end
  if x5u == nil then
    return nil, "names no metadata.signature.x5u"
  end
  local rest = x5u:sub(#chains + 1)
  if x5u:sub(1, #chains) ~= chains or rest:match("^[%w%-_./]+$") == nil or
      ("/" .. rest .. "/"):find("/%.%.?/") ~= nil or rest:find("//", 1, true) ~= nil then
    return nil, "names an x5u not under " .. chains .. ": " .. x5u
  end
  return x5u, ""
end

--- `text`, a feed PIN, with a `chain-sha256 <hex>` line naming the
--- fetched `chain`'s digest and a `fetched <seconds>` line saying when it
--- was fetched (Unix time): the tree's test checks the snapshot's signer
--- at that time, since a feed's state may be signed again, by a newer
--- signer, long after its timestamp. Old lines of either go.
function Vendor.fetched_pin(text: string, chain: string, seconds: integer): string
  local lines: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    if line:match("^fetched%s") == nil and line:match("^chain%-sha256%s") == nil then
      lines[#lines + 1] = line
    end
  end
  lines[#lines + 1] = "chain-sha256 " .. Hash.hex_sha256(chain)
  lines[#lines + 1] = "fetched " .. tostring(seconds)
  return table.concat(lines, "\n") .. "\n"
end

--- `text`, a feed PIN, naming the snapshot `body` of the feed's state at
--- `timestamp`: its `version` that timestamp, its `url` the feed's with
--- `_expected` asking for it, its `sha256` the body's. No text, and why,
--- when the PIN names no feed, or no `version`, `url` or `sha256` to
--- rewrite.
function Vendor.feed_pin(text: string, timestamp: string, body: string): Vendor.Rewrite
  local feed = text:match("\nfeed%s+(%S+)") or text:match("^feed%s+(%S+)")
  if feed == nil then
    return { text = "", why = "names no feed" }
  end
  local url, replaced = feed:gsub("([?&]_expected=)[^&]*", "%1" .. timestamp)
  if replaced == 0 then
    local separator = "?"
    if feed:find("?", 1, true) ~= nil then separator = "&" end
    url = feed .. separator .. "_expected=" .. timestamp
  end
  local values: {string:string} = { version = timestamp, url = url, sha256 = Hash.hex_sha256(body) }
  local seen: mut {string:boolean} = {}
  local lines: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local key = line:match("^(%S+)") or ""
    local value = values[key] or ""
    if value ~= "" and seen[key] == nil then
      seen[key] = true
      lines[#lines + 1] = key .. " " .. value
    else
      lines[#lines + 1] = line
    end
  end
  for _, key in ipairs({ "version", "url", "sha256" }) do
    if seen[key] == nil then
      return { text = "", why = "names no " .. key }
    end
  end
  return { text = table.concat(lines, "\n") .. "\n", why = "" }
end

--- A feed tree (`pin.feed`): with `newest`, its file and PIN rewritten
--- from the feed's newest state; without, kept as it is when its file
--- matches the PIN's digests, and refused when it does not. The count of
--- files written and "", or 0 and why. `cache_dir` returns the cache
--- directory and "", or "" and why.
local function feed_tree(tree: string, text: string, pin: Vendor.Pin,
                         cache_dir: function(): (string, string), newest: boolean): integer, string
  if pin.file == "" then
    return 0, tree .. "/PIN: a feed's snapshot needs a file line"
  end
  if pin.chain ~= "" and (pin.chain:find("/", 1, true) ~= nil or pin.chain == "PIN" or
      pin.chain:sub(1, 1) == "." or pin.chain == pin.file) then
    return 0, tree .. "/PIN: chain " .. pin.chain .. " is not a plain name apart from the file's"
  end
  if (pin.chain == "") ~= (pin.chains == "") then
    return 0, tree .. "/PIN: a chain line and a chains line go together"
  end
  local digests = Vendor.digests(pin)
  if not newest then
    if pin.file ~= "" and Vendor.matches(tree .. "/" .. pin.file, digests) then
      if pin.chain ~= "" then
        local chain_text = Fs.read(tree .. "/" .. pin.chain)
        if chain_text == nil then
          return 0, tree .. "/" .. pin.chain .. " is missing; name the tree to take the feed's newest"
        end
        if pin.chain_sha256 == "" then
          return 0, tree .. "/PIN names no chain-sha256 for " .. pin.chain .. "; name the tree to take the feed's newest"
        end
        if Hash.hex_sha256(chain_text) ~= pin.chain_sha256:lower() then
          return 0, tree .. "/" .. pin.chain .. " does not match its PIN's chain-sha256; name the tree to take the " ..
            "feed's newest"
        end
      end
      return 1, ""
    end
    return 0, tree .. "/" .. pin.file .. " does not match its PIN; name the tree to take the feed's newest"
  end
  local cache, cache_trouble = cache_dir()
  if cache == "" then
    return 0, cache_trouble
  end
  local path = cache .. "/" .. pin.file
  local _, _ = Fs.remove(path)
  -- `classical`: a feed's host may offer no hybrid ML-KEM key exchange.
  local ok, trouble = Http.download(pin.feed, path, { timeout_ns = Http.FOREVER, classical = true })
  if not ok then
    return 0, pin.feed .. ": " .. tostring(trouble)
  end
  local body, read_trouble = Fs.read(path)
  if body == nil then
    return 0, tostring(read_trouble)
  end
  local timestamp, timestamp_trouble = Vendor.feed_timestamp(body)
  if timestamp == nil then
    return 0, pin.feed .. ": " .. timestamp_trouble
  end
  local now, was = math.tointeger(tonumber(timestamp)), math.tointeger(tonumber(text:match("^version%s+(%d+)") or
      text:match("\nversion%s+(%d+)") or ""))
  if now == nil or (was ~= nil and now < was) then
    return 0, ("%s: the feed's state %s is older than the PIN's version %s: a stale copy would drop what the " ..
      "snapshot holds"):format(pin.feed, timestamp, tostring(was))
  end
  local rewritten = Vendor.feed_pin(text, timestamp, body)
  if rewritten.text == "" then
    return 0, tree .. "/PIN " .. rewritten.why
  end
  local chain = ""
  if pin.chain ~= "" then
    local chain_url, chain_trouble = Vendor.feed_chain_url(body, pin.chains)
    if chain_url == nil then
      return 0, pin.feed .. " (chains " .. pin.chains .. "): " .. chain_trouble
    end
    local chain_path = cache .. "/" .. pin.chain
    local _, _ = Fs.remove(chain_path)
    local fetched, fetch_trouble = Http.download(chain_url, chain_path, { timeout_ns = Http.FOREVER,
      classical = true })
    if not fetched then
      return 0, chain_url .. ": " .. tostring(fetch_trouble)
    end
    local pem, pem_trouble = Fs.read(chain_path)
    if pem == nil or pem:find("-----BEGIN CERTIFICATE-----", 1, true) == nil then
      return 0, chain_url .. ": serves no PEM certificates: " .. tostring(pem_trouble)
    end
    chain = pem
    local wrote, chain_write_trouble = Fs.write(tree .. "/" .. pin.chain, chain)
    if not wrote then
      return 0, tostring(chain_write_trouble)
    end
  end
  local count, rewrite_trouble = as_single_file(tree, pin, path)
  if count == nil then
    return 0, rewrite_trouble
  end
  local pin_text = rewritten.text
  if pin.chain ~= "" then
    count = count + 1
    pin_text = Vendor.fetched_pin(pin_text, chain, Clock.now_ns() // 1000000000)
  end
  local written, write_trouble = Fs.write(tree .. "/PIN", pin_text)
  if not written then
    return 0, tostring(write_trouble)
  end
  return count, ""
end

--- Fetches `name`'s PIN's download into `cache` (reusing it when its
--- digests still match) and rewrites `vendor/<name>` from it; a feed's
--- tree as [`feed_tree`] does, from the feed's newest state when `named`.
local function fetch_and_rewrite(root: string, cache_dir: function(): (string, string), name: string,
                                 named: boolean): integer?, string
  local tree = root .. "/vendor/" .. name
  local text, pin_trouble = Fs.read(tree .. "/PIN")
  if text == nil then
    return nil, tostring(pin_trouble)
  end
  local pin = Vendor.read_pin(text)
  if pin.feed ~= "" then
    local count, trouble = feed_tree(tree, text, pin, cache_dir, named)
    if trouble ~= "" then
      return nil, trouble
    end
    return count, ""
  end
  if pin.url == "" then
    return nil, tree .. "/PIN names no url"
  end
  local digests = Vendor.digests(pin)
  if #digests == 0 then
    return nil, tree .. "/PIN names no sha256 or sha3-256"
  end
  if (pin.signature == "") ~= (pin.signer == "") then
    return nil, tree .. "/PIN: a signature line and a signer line go together"
  end
  local cache, cache_trouble = cache_dir()
  if cache == "" then
    return nil, cache_trouble
  end
  local base = pin.url:match("([^/]+)$") or name
  local path = cache .. "/" .. base
  local github = Vendor.github_archive(pin.url)
  local fetched, ftrouble: string?, string
  if github ~= nil and not Vendor.matches(path, digests) then
    if pin.strip == "" then
      return nil, tree .. "/PIN: a GitHub archive needs its strip, the archive's prefix"
    end
    local _, _ = Fs.remove(path)
    fetched, ftrouble = git_archive(github, pin.strip, cache, path, digests)
  else
    fetched, ftrouble = Vendor.fetch(pin.url, path, digests)
  end
  if fetched == nil then
    return nil, ftrouble
  end
  if pin.signature ~= "" then
    -- The key is what the signature is held to, so no digest pins its bytes.
    local signed = path .. ".signature"
    local _, _ = Fs.remove(signed)
    local ok, trouble = Http.download(pin.signature, signed, { timeout_ns = Http.FOREVER, roots = "mozilla",
      classical = true })
    if not ok then return nil, tostring(trouble) end
    local refused = Vendor.check_signature(path, signed, root .. "/vendor/keys", pin.signer)
    local _, _ = Fs.remove(signed)
    if refused ~= "" then return nil, tree .. ": " .. refused end
  end
  return rewrite(tree, fetched)
end

--- What `bin/vendor --help` says.
local usage = "bin/vendor [name... | vendor/<name> <archive>]"
local about = "Rewrites each vendor/<name> tree -- every one by default -- from the\n" ..
  "archive its PIN names, keeping only what the build reads. Given a tree\n" ..
  "and an archive already on disk, rewrites that tree from it. A feed's\n" ..
  "snapshot (a PIN with a feed line) is kept unless the tree is named, which\n" ..
  "takes the feed's newest state."
local spec: {string:boolean | Flags.Option} = {
  ["--help"] = { about = "show this help" },
  ["-h"] = { about = "show this help" },
}

--- Runs [`bin/vendor`]'s command line: the words are names, or a tree and
--- an archive. It takes no options but `--help`, so a word that begins
--- with "-" is refused (exit 2) rather than read as a name; one that must
--- begin with "-", such as an archive's path, goes after "--".
--- @param argv the words after the script's path
--- @param program this script's own path, to find the repository from
function Vendor.run(argv: {string}, program: string): integer
  local parsed, parse_trouble = Flags.parse(argv, 1, spec)
  if parsed == nil then
    log:complain(tostring(parse_trouble) .. "; usage: " .. usage)
    return 2
  end
  if parsed.set["--help"] == true or parsed.set["-h"] == true then
    log:say(Flags.help({ spec = spec, about = about, usage = "[name... | vendor/<name> <archive>]" }, "bin/vendor"))
    return 0
  end
  local words = parsed.words
  local first, second = words[1], words[2]
  if first ~= nil and second ~= nil and Vendor.is_direct_rewrite(words) then
    local tree = first:gsub("/+$", "")
    local count, trouble = rewrite(tree, second)
    if count == nil then
      log:complain(trouble)
      return 1
    end
    log:say("vendor: " .. tree .. " (files: " .. tostring(count) .. ")")
    return 0
  end

  local root, root_trouble = Vendor.repo_root(program)
  if root == nil then
    log:complain(root_trouble)
    return 2
  end

  local names: {string} = words
  if #names == 0 then
    local found, trouble = Vendor.all_names(root)
    if found == nil then
      log:complain(trouble)
      return 1
    end
    names = found
  end

  -- Asked for once a tree needs it: keeping a feed's snapshot needs none.
  local repo: string = root
  local held: mut {string:string} = {}
  local function cache_dir(): string, string
    local cache = held["cache"]
    if cache == nil then
      local made, trouble = Fs.cache_dir("vendor")
      if made == nil then
        return "", tostring(trouble)
      end
      held["cache"] = made
      cache = made
    end
    return cache, ""
  end

  local failed = false
  for _, name in ipairs(names) do
    local count, trouble = fetch_and_rewrite(repo, cache_dir, name, #words > 0)
    if count == nil then
      log:complain(name .. ": " .. trouble)
      failed = true
    else
      log:say("vendor: vendor/" .. name .. " (files: " .. tostring(count) .. ")")
    end
  end
  if failed then return 1 end
  return 0
end

--- The entry point: [`Vendor.run`] with this script's path, Lua's `arg[0]`.
function Vendor.main(argv: {string}): integer
  return Vendor.run(argv, (assert(arg[0], "vendor: no script path")))
end

return Vendor
