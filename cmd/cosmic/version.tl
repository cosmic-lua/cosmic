--- The `--version` verb: the SHA-256 of the file this binary runs from, and the release or the commit it is of.

local logger = require("internal.build.logger")
local type Failure = require("cosmic.failure")
local type raw_store = require("internal.cosmic.store")
local log = logger.log

local record version
end

--- Returns the file the program was started from, using the descriptor retained at startup, or nil and a reason if
--- none is retained. When `sha256` is true, the result includes its SHA-256 (`sha256`), hashed from that descriptor
--- in pieces. Standalone (`COSMIC_STANDALONE=1`) has no internal.build.* module to ask, so the caller keeps the path.
local function retained_file(sha256: boolean): raw_store.ArtifactFile?, string
  if require("cosmic.env").get("COSMIC_STANDALONE") == "1" then
    return nil, "standalone"
  end
  return require("internal.build.artifact").trusted_file(false, sha256)
end

--- Number of file digests kept in the cache. A tree's tool, the pinned release that bootstraps it and a few CI
--- fixtures may each query in turn. With one slot, each would rehash its file.
local kept_digests <const> = 8

--- Returns the SHA-256 of the file at `path`, caching the last `kept_digests` digests in `Fs.cache_dir("version")`.
--- Each entry is keyed by device, inode, size, mtime and ctime so later runs avoid rehashing 36 MB. Overwriting,
--- renaming over or touching a file changes its ctime and triggers a rehash. The cache only saves time. If it cannot
--- be read or written, the file is hashed without error, and malformed cache lines are dropped.
local function file_digest(path: string): (string) | (nil, Failure)
  local Fs = require("cosmic.fs")
  local Hash = require("cosmic.hash")
  -- Use the descriptor retained at startup so a file later renamed over `path` or unlinked is not described or
  -- hashed. Falls back to `path` when no descriptor is retained, including in standalone mode
  -- (`COSMIC_STANDALONE=1`), which has no internal.build.* module.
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
  -- A file changed within the last two seconds may change again with the same size inside one coarse timestamp tick
  -- and keep this key. Hash such a file each time until it settles. The newest digest goes first, and the oldest
  -- beyond `kept_digests` is dropped.
  if entry ~= "" and settled then
    local _, _ = Fs.write(entry, key .. "\t" .. digest .. "\n" .. table.concat(others, "\n") ..
        (if #others > 0 then "\n" else "" end), 0x180)
  end
  return digest
end

--- Returns the release name (`YYYYMMDD-<commit>`) written to the database by [`internal/ci/prerelease.tl`], or the
--- checkout commit ([`fresh_tool.commit`]). Returns nil for any other build.
function version.build_name(): string?
  local Store = require("cosmic.store")
  local release = Store.meta("released_as")
  if release ~= nil then return release end
  if Store.meta("built_from") == nil then return nil end
  return require("internal.build.fresh_tool").commit()
end

--- Runs `cosmic --version`, printing `cosmic <hex> [<name>]`. The digest is the SHA-256 of the binary file, read in
--- pieces to match a release's SHA256SUMS and cached per file ([`file_digest`]). The build name is appended when
--- present ([`version.build_name`]). In a page, it prints `cosmic wasm [<name>]`.
function version.run(argv: {string}): integer
  local Proc = require("cosmic.proc")
  local extra = argv[2]
  if extra ~= nil then
    log:complain("--version takes nothing after it, not " .. (if extra == "" then "an empty word" else extra end))
    return 2
  end
  if require("internal.cosmic.wasm").here then
    -- A program in a page has no file of its own to hash: its database may come in parts, as it is read.
    local name = version.build_name()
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
  local name = version.build_name()
  log:say("cosmic " .. digest .. (if name ~= nil then " " .. name else "" end))
  return 0
end

return version
