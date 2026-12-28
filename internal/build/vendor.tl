--- Rewrites `vendor/<name>/` trees from the upstream archives their
--- PINs name, keeping only the files the build reads.
---
---     cosmic --standalone internal/build/vendor.tl [name...]
---     cosmic --standalone internal/build/vendor.tl vendor/<name> <archive>
---
--- Like [`internal/build/zig.tl`], this script runs standalone against the running binary's own standard library,
--- never the tree it sits in. It requires only `cosmic.*` modules and holds everything it needs.
---
--- With no archive argument, the script fetches archives itself. Each `name` (every `vendor/*/PIN` by default) is
--- downloaded from its PIN's `url` into `$XDG_CACHE_HOME/cosmic/vendor` (default `$HOME/.cache/cosmic/vendor`; see
--- [`Fs.cache_dir`]). The download is checked against every digest the PIN names (`sha256`, `sha3-256`, or both, at
--- least one), and `vendor/<name>` is then rewritten from it just as the two-argument form does. A PIN names the
--- digest its upstream publishes: sqlite.org publishes SHA3-256 alone. A cached file is reused only when every digest
--- still matches the PIN. This is what [`bin/vendor`] runs. The repository is found from this script's own path, so
--- it works from any working directory.
---
--- The two-argument form rewrites one tree directly from an archive already on disk, without fetching or verifying
--- it. [`cosmic.archive`] reads the archive regardless of format, and [`Archive.extract`] unpacks it into a scratch
--- directory beside the tree. [`Archive.extract`] refuses absolute and `..` entry paths and keeps permission bits,
--- and using a scratch directory ensures a refused or broken archive never leaves the tree half rewritten. Entry
--- paths lose any leading `./` and then the PIN's `strip` prefix. A file is kept when a `keep` glob matches it and no
--- `drop` glob matches it: `*` matches within one path segment, and `**` matches across segments. Every `keep` must
--- match at least one file, so an upstream rename fails here rather than in the build.
---
--- A PIN whose `url` is a GitHub archive (`.../archive/refs/tags/<tag>.tar.gz` or `.../archive/<commit>.tar.gz`) is
--- built with git instead of downloaded ([`Vendor.github_archive`]). The script fetches that ref at depth 1, runs
--- `git archive` with the PIN's `strip` prefix, and pipes it through `gzip -n`. This produces the exact bytes GitHub
--- serves and works when a proxy refuses archive URLs but allows clones. The PIN's digests check the result just like
--- a download.
---
--- To move a PIN to another release, update its `version`, `url`, and `strip`, set its digest to zeros, and run
--- `bin/vendor <name>`. The run refuses the tree and prints the digest of the fetched bytes. (The old digest would
--- match the old release's cached download if both files share a name.) Compare the new digest against what upstream
--- publishes, or a download from another host, before putting it in the PIN, then run `bin/vendor <name>` again.
--- Update any `signature` line's URL too so the run verifies the new release against upstream's key.
---
--- A PIN with a `signature <url>` line names the detached OpenPGP signature upstream publishes for the download. Its
--- `signer <fingerprint>` line names the 40-hex-digit primary key that must have signed it, vendored as
--- `vendor/keys/<fingerprint>.gpg` (`gpg --export --export-options export-minimal <fingerprint>`). A download not
--- signed by that key is refused even if its digests match ([`Vendor.signed_by`]), because a digest taken from a bad
--- download still matches that download. `gpgv` checks the signature, so GnuPG must be installed to refetch such a
--- tree. The signature is fetched each time, even when the download is cached. Get a new signer's fingerprint from
--- two places that do not share a host.
---
--- A PIN with a `file <name>` line vendors a single file that is not an archive (such as a `.pem`). Its bytes become
--- `<name>`, and every `keep` must match that name. Without a `file` line, an archive that [`cosmic.archive`] cannot
--- read is an error, never a single file.
---
--- Everything in the tree except PIN is removed.
---
--- A PIN with a `feed <url>` line vendors a snapshot of a feed whose URL serves only its newest state (such as
--- Mozilla's OneCRL), so fetching its `url` again does not return the same bytes. When not named on the command line,
--- such a tree is kept as is once its file matches the PIN's digests. When named (`bin/vendor onecrl`), the script
--- fetches the feed's newest state, writes it as the file, and rewrites the PIN's `version`, `url`, and `sha256` to
--- record the state's timestamp and the feed URL for that timestamp ([`Vendor.feed_pin`]).
---
--- A feed PIN with a `chain <file>` line also fetches and vendors the certificate chain named by the state's content
--- signature (`metadata.signature.x5u`) as `<file>`. The chain URL must lie under the PIN's `chains <prefix>` line,
--- and the PIN records its sha256 on a `chain-sha256 <hex>` line. A tree whose chain differs is refused, just like
--- one whose file differs. No signature is checked here, because this script runs standalone on a release that may
--- lack cosmic.x509. The tree's test checks the snapshot under the vendored chain (internal/build/onecrl_test.tl).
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
    --- The URL of the download's detached OpenPGP signature and the fingerprint of the primary key that must have
    --- signed it. Both are empty if the PIN has no signature.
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
    --- The URL prefix that the chain must be fetched under.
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
    --- The reason rewriting failed, or "" when it succeeded.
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

--- Parses `vendor/<name>/PIN` text as `key value` lines. Each value is the line's second word, so trailing blanks and
--- `\r` are not included. `keep` and `drop` accumulate; for every other key, the first line wins.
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

--- Returns true if `argv` uses the two-argument form (`vendor/<name> <archive>`): argv[1] holds a "/" and argv[2] is
--- present.
function Vendor.is_direct_rewrite(argv: {string}): boolean
  local first = argv[1]
  return first ~= nil and argv[2] ~= nil and first:find("/", 1, true) ~= nil
end

--- Returns the repository root derived from `script_path` (Lua's `arg[0]`), or nil and an error message. Duplicated
--- from internal/build/zig.tl (which names itself in its messages), because each script runs standalone on cosmic.*
--- modules alone and neither can load the other.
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

--- Returns the sorted names of every `vendor/*/PIN` under `root`, or nil and an error message.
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

--- Returns the digests that `pin` names, as algorithm and hex, in a fixed order.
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

--- Returns true if `path` exists, `digests` is non-empty, and `path` matches every digest in `digests`.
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

--- Returns `path` after downloading `url` into it, unless `path` already exists and matches every digest in
--- `digests`. A stale or corrupt cached file is refetched, never reused, and [`Http.download`] checks each digest as
--- it writes so a download that fails a digest check never lands. Returns nil and an error message if `digests` is
--- empty or the download fails.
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

--- Returns the repository and ref named by a GitHub archive URL
--- (`https://github.com/<owner>/<repo>/archive/refs/tags/<tag>.tar.gz` or `.../archive/<commit>.tar.gz` with the
--- commit's 40 hex digits), or nil for any other URL. The owner, repository, and tag contain no `/`, `..`, or
--- characters disallowed in a ref.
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

--- Returns the argv commands, in order, that build GitHub's archive of `source`. They initialize an empty repository
--- at `scratch`, fetch the single ref at depth 1 (including a commit, which GitHub serves by name), write
--- `<scratch>.tar` with `git archive --format=tar`, and compress it with `gzip -n` to `<scratch>.tar.gz`. Only GNU
--- gzip produces the exact bytes GitHub serves; `git archive --format=tar.gz` uses git's own compressor and produces
--- different bytes. `tar.umask` is fixed so git configuration does not change file modes. Git reaches GitHub when a
--- proxy refuses archive URLs but allows clones, and the PIN's digests check the archive just like a download.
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

--- Environment variables that point git at a repository other than the one named with `-C`. If a hook sets any of
--- them, the fetch and archive would run in that repository instead.
local GIT_PLACES <const>: {string} = { "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE" }

--- Makes GitHub's archive of `source` as [`Vendor.git_archive_commands`] describes, in a scratch directory under
--- `cache`, and moves it to `path` once its bytes match every digest in `digests`. Returns `path` and "", or nil and
--- an error message if a command does not start or fails (with its standard error), or if the bytes do not match
--- (with their sha256). Leaves no scratch file behind, and bytes that do not match never reach `path`.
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

--- Checks whether `status` (output from `gpgv --status-fd` for a good signature) shows a signature made by the key
--- whose primary fingerprint is `signer`. Returns "" if it does, or an error message if not. A signature by an
--- expired key counts, because the vendored copy is not renewed and a release it signed in its time is refetched
--- later. A signature by a revoked key, or past its own expiry, does not count.
function Vendor.signed_by(status: string, signer: string): string
  local good, by = false, ""
  for line in status:gmatch("[^\r\n]+") do
    local word, rest = line:match("^%[GNUPG:%] (%u+) ?(.*)$")
    if word == "GOODSIG" or word == "EXPKEYSIG" then
      good = true
    elseif word == "VALIDSIG" and rest ~= nil then
      -- The primary key's fingerprint is the last word. The first word is the signing subkey's fingerprint.
      by = rest:match("(%x+)%s*$") or ""
    end
  end
  if not good or by == "" then return "holds no good signature" end
  if by:upper() ~= signer:upper() then return "is signed by " .. by .. ", not " .. signer end
  return ""
end

--- Verifies the file at `path` against the detached signature at `signature`, using the key vendored under `keys` as
--- `<signer>.gpg`. Returns "" on success, or an error message if the signature is refused.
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

--- Returns `glob` as an anchored Lua pattern.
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

--- Returns `path` without any leading `./` segments.
local function plain(path: string): string
  local out = path
  while out:sub(1, 2) == "./" do
    out = out:sub(3):gsub("^/+", "")
  end
  return out
end

--- Returns the archive files that `pin` keeps, mapping each archive path to its destination path under the tree.
--- `cosmic pack --refresh` also uses this to select a fetched release's files from its archive using the rules in its
--- PIN.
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

--- Removes every entry under `tree` (including links) except PIN and the names in `files`, then removes every
--- directory left empty.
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

--- Removes everything in `tree` except PIN, then moves each `scratch/<archive path>` to `tree/<under>`. Returns the
--- number of files moved.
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

--- Creates and returns a scratch directory beside `tree` on the same filesystem, so unpacked files can be renamed
--- into place. Returns nil and an error message if creation fails.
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
  -- Errors removing the scratch directory are ignored. The extraction or install result is returned instead.
  local _, _ = Fs.remove_tree(scratch)
  if count == nil then
    return nil, trouble
  end
  return count, ""
end

--- Rewrites `tree` to hold only the bytes of `download`, named `pin.file`.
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

--- Returns the top-level `timestamp` of the feed state in `body` as digits and "", regardless of member order.
--- Returns nil and an error message if `body` is not a JSON object (duplicate members are refused) or has no integer
--- timestamp. [`onecrl.timestamp`] in internal/build/onecrl.tl reads it the same way.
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

--- Returns the signer chain URL (`metadata.signature.x5u`) from the feed state in `body` and "". Returns nil and an
--- error message if `body` names no URL, if the URL is not under `chains` (an https prefix), if it contains any
--- character other than letters, digits, and `-_./`, or if it has a `.` or `..` segment, matching
--- [`onecrl.chain_url`] in internal/build/onecrl.tl.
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

--- Returns the feed PIN `text` with a `chain-sha256 <hex>` line for the digest of `chain` and a `fetched <seconds>`
--- line for the fetch time in Unix seconds, replacing any existing `chain-sha256` or `fetched` lines. The tree's test
--- checks the snapshot's signer at that fetch time, because a feed's state may be re-signed by a newer signer long
--- after its timestamp.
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

--- Rewrites the feed PIN `text` for the snapshot `body` at `timestamp`: sets `version` to `timestamp`, sets `url` to
--- the feed URL with `_expected` set to `timestamp`, and sets `sha256` to the digest of `body`. Returns an empty
--- `text` and a `why` message if the PIN has no feed line, or lacks a `version`, `url`, or `sha256` line to rewrite.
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

--- Updates a feed tree (`pin.feed`). When `newest` is true, rewrites its file and PIN from the feed's newest state.
--- When `newest` is false, keeps the tree as is if its file matches the PIN's digests, and refuses it otherwise.
--- Returns the number of files written and "", or 0 and an error message. `cache_dir` returns the cache directory and
--- "", or "" and an error message.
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

--- Fetches the download named by `name`'s PIN into `cache` (reusing it if its digests still match) and rewrites
--- `vendor/<name>` from it. For a feed tree, delegates to [`feed_tree`], fetching the feed's newest state when
--- `named` is true.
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
    -- The signature is verified against the key, so no digest pins its bytes.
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
local about = "Rewrites each vendor/<name> tree (every one by default) from the\n" ..
  "archive its PIN names, keeping only what the build reads. Given a tree\n" ..
  "and an archive already on disk, rewrites that tree from it. A feed's\n" ..
  "snapshot (a PIN with a feed line) is kept unless the tree is named, which\n" ..
  "takes the feed's newest state."
local spec: {string:boolean | Flags.Option} = {
  ["--help"] = { about = "show this help" },
  ["-h"] = { about = "show this help" },
}

--- Runs [`bin/vendor`]'s command line, where arguments are names or a tree and an archive. It accepts no options
--- except `--help`, so an argument starting with "-" is refused (exit 2) instead of treated as a name. Put any
--- argument that must start with "-", such as an archive path, after "--". `argv` holds the arguments after the
--- script's path, and `program` is this script's own path, used to find the repository.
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

  -- Looked up only when a tree needs a cache directory, because keeping a feed's snapshot does not need a cache.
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

--- Runs [`Vendor.run`] with `argv` and this script's path (`arg[0]`).
function Vendor.main(argv: {string}): integer
  return Vendor.run(argv, (assert(arg[0], "vendor: no script path")))
end

return Vendor
