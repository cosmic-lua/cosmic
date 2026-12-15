--- The `--version` verb: the SHA-256 of the file this binary runs from.

local logger = require("internal.build.logger")
local type Failure = require("cosmic.failure")
local type raw_store = require("internal.cosmic.store")
local log = logger.log

local record version
end

--- The file the program was started from, as the descriptor startup
--- retained shows it (`bytes` asks for its contents too), or nil and why
--- where none is retained. Standalone (`COSMIC_STANDALONE=1`) finds no
--- internal.build.* module: it has none to ask, and the caller keeps the path.
local function retained_file(bytes: boolean): raw_store.ArtifactFile?, string
  if require("cosmic.env").get("COSMIC_STANDALONE") == "1" then
    return nil, "standalone"
  end
  return require("internal.build.artifact").trusted_file(bytes)
end

--- The SHA-256 of the file at `path`, hashed once per file: the digest is
--- kept in `Fs.cache_dir("version")`, named by the file's device, inode,
--- size, mtime and ctime, so a later run of the same file reads it there
--- in place of hashing 27 MB again. A file written over, renamed onto or
--- touched moves its ctime and is hashed again. The cache only saves
--- time: a cache that cannot be read or written is passed over, with no
--- word, and the file is hashed.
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
      entry = dir .. "/digest"
      local kept, _ = Fs.read(entry)
      if kept ~= nil then
        local named, hex = kept:match("^(.-)\t(%x+)\n$")
        if named == key and hex ~= nil and #hex == 64 then return hex end
      end
    end
  end
  local digest: string
  if retained ~= nil then
    local whole, why = retained_file(true)
    if whole == nil then
      return nil, require("cosmic.failure").new(why, path)
    end
    digest = Hash.hex_sha256(whole.bytes)
  else
    local hashed, trouble = Hash.hex_file("sha256", path)
    if hashed == nil then return nil, trouble end
    digest = hashed
  end
  -- A file changed within the last two seconds may change again with
  -- the same size inside one coarse timestamp tick, and keep this key:
  -- such a file is hashed each time until it settles.
  if entry ~= "" and settled then
    local _, _ = Fs.write(entry, key .. "\t" .. digest .. "\n", 0x180)
  end
  return digest
end

--- `cosmic --version`: the SHA-256 of the file this binary runs from,
--- read in pieces, as a release's SHA256SUMS names it: `cosmic <hex>`.
--- The digest is hashed once per file and kept ([`file_digest`]).
function version.run(argv: {string}): integer
  local Proc = require("cosmic.proc")
  local extra = argv[2]
  if extra ~= nil then
    log:complain("--version takes nothing after it, not " .. extra)
    return 2
  end
  local path, path_trouble = Proc.executable()
  if path == nil then
    log:complain("--version: " .. tostring(path_trouble))
    return 1
  end
  local digest, digest_trouble = file_digest(path)
  if digest == nil then
    log:complain("--version: " .. tostring(digest_trouble))
    return 1
  end
  require("cmd.cosmic.stale").say_if_stale()
  log:say("cosmic " .. digest)
  return 0
end

return version
