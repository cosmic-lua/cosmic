--- The `--version` verb: the SHA-256 of the file this binary runs from, and the release or the commit it is of.

local logger = require("internal.build.logger")
local type Failure = require("cosmic.failure")
local type raw_store = require("internal.cosmic.store")
local log = logger.log

local record version
end

--- The file the program was started from, as the descriptor startup
--- retained shows it, with its SHA-256 (`sha256`) where `sha256` is true,
--- hashed from that descriptor in pieces, or nil and why where none is
--- retained. Standalone (`COSMIC_STANDALONE=1`) finds no
--- internal.build.* module: it has none to ask, and the caller keeps the path.
local function retained_file(sha256: boolean): raw_store.ArtifactFile?, string
  if require("cosmic.env").get("COSMIC_STANDALONE") == "1" then
    return nil, "standalone"
  end
  return require("internal.build.artifact").trusted_file(false, sha256)
end

--- How many files' digests the cache keeps: a tree's tool, the pinned
--- release that bootstraps it and a few CI fixtures may each ask in turn,
--- and each would hash its file again were there one slot.
local kept_digests <const> = 8

--- The SHA-256 of the file at `path`, hashed once per file: the digests of
--- the last `kept_digests` files hashed are kept in
--- `Fs.cache_dir("version")`, each named by the file's device, inode,
--- size, mtime and ctime, so a later run of one of them reads it there
--- in place of hashing 36 MB again. A file written over, renamed onto or
--- touched moves its ctime and is hashed again. The cache only saves
--- time: a cache that cannot be read or written is passed over, with no
--- word, and the file is hashed; a line that is no key and digest is dropped.
local function file_digest(path: string): (string) | (nil, Failure)
  local Fs = require("cosmic.fs")
  local Hash = require("cosmic.hash")
  -- The file the program was started from, from the descriptor startup
  -- retained: a file renamed over `path` since, or unlinked, is not what
  -- is described or hashed. Where none is retained, `path` is.
  -- Standalone (`COSMIC_STANDALONE=1`) finds no internal.build.* module: it has
  -- none to ask, and keeps the path.
  local retained, _ = retained_file(false)
  local key, entry = "", ""
  local settled = false
  local others: mut {string} = {}
  local seen: mut {string: boolean} = {}
  if retained ~= nil then
    key = ("%d %d %d %d.%09d %d.%09d"):format(retained.dev, retained.ino, retained.size,
      retained.mtime, retained.mtime_ns, retained.ctime, retained.ctime_ns)
    settled = require("cosmic.clock").now_ns() // 1000000000 - math.max(retained.mtime, retained.ctime) >= 2
  else
    local st, _ = Fs.stat(path)
    if st ~= nil then
      key = ("%d %d %d %d.%09d %d.%09d"):format(st.dev, st.ino, st.size,
        st.mtime, st.mtime_ns, st.ctime, st.ctime_ns)
      settled = require("cosmic.clock").now_ns() // 1000000000 - math.max(st.mtime, st.ctime) >= 2
    end
  end
  if key ~= "" then
    local dir, _ = Fs.cache_dir("version")
    if dir ~= nil then
      entry = dir .. "/digests"
      local kept, _ = Fs.read(entry)
      if kept ~= nil then
        -- Each line ends in a newline: one cut short is no entry.
        for line in kept:gmatch("([^\n]*)\n") do
          local named, hex = line:match("^(.-)\t([0-9a-f]+)$")
          if named ~= nil and hex ~= nil and #hex == 64 then
            if named == key then return hex end
            if #others < kept_digests - 1 and seen[named] == nil then others[#others + 1] = line end
            seen[named] = true
          end
        end
      end
    end
  end
  local digest: string
  if retained ~= nil then
    local hashed, why = retained_file(true)
    if hashed == nil then
      return nil, require("cosmic.failure").new(why, path)
    end
    digest = hashed.sha256!
    -- A file changed between the two looks is hashed as it is now, and its digest is not kept under the old key.
    if hashed.size ~= retained.size or hashed.mtime ~= retained.mtime or hashed.mtime_ns ~= retained.mtime_ns or
        hashed.ctime ~= retained.ctime or hashed.ctime_ns ~= retained.ctime_ns then
      settled = false
    end
  else
    local hashed, trouble = Hash.hex_file("sha256", path)
    if hashed == nil then return nil, trouble end
    digest = hashed
  end
  -- A file changed within the last two seconds may change again with
  -- the same size inside one coarse timestamp tick, and keep this key:
  -- such a file is hashed each time until it settles. The newest digest
  -- goes first, and the oldest beyond `kept_digests` is dropped.
  if entry ~= "" and settled then
    local _, _ = Fs.write(entry, key .. "\t" .. digest .. "\n" .. table.concat(others, "\n") ..
        (if #others > 0 then "\n" else "" end), 0x180)
  end
  return digest
end

--- The release this binary was published as, `YYYYMMDD-<commit>`, which [`ci/prerelease.tl`] wrote in its database, or
--- the commit of the checkout whose tool it is ([`fresh_tool.commit`]); nil for any other build.
local function build_name(): string?
  local Store = require("cosmic.store")
  local release = Store.meta("released_as")
  if release ~= nil then return release end
  if Store.meta("built_from") == nil then return nil end
  return require("internal.build.fresh_tool").commit()
end

--- `cosmic --version`: the SHA-256 of the file this binary runs from,
--- read in pieces, as a release's SHA256SUMS names it, then the build's
--- name where it has one ([`build_name`]): `cosmic <hex> [<name>]`.
--- The digest is hashed once per file and kept ([`file_digest`]). In a page it is `cosmic wasm [<name>]`.
function version.run(argv: {string}): integer
  local Proc = require("cosmic.proc")
  local extra = argv[2]
  if extra ~= nil then
    log:complain("--version takes nothing after it, not " .. (if extra == "" then "an empty word" else extra end))
    return 2
  end
  local names, _ = require("cosmic.sys").uname()
  if names ~= nil and names.sysname == "wasi" then
    -- A program in a page has no file of its own to hash: its database may come in parts, as it is read.
    local name = build_name()
    log:say("cosmic wasm" .. (if name ~= nil then " " .. name else "" end))
    return 0
  end
  local path, path_trouble = Proc.executable()
  if path == nil then
    log:complain("--version: " .. tostring(path_trouble))
    return 5
  end
  local digest, digest_trouble = file_digest(path)
  if digest == nil then
    log:complain("--version: " .. tostring(digest_trouble))
    return 5
  end
  require("cmd.cosmic.stale").say_if_stale()
  local name = build_name()
  log:say("cosmic " .. digest .. (if name ~= nil then " " .. name else "" end))
  return 0
end

return version
