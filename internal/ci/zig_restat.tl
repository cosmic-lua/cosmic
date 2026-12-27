--- zig's caches as a restore leaves them, made to read as zig left them
--- (`cosmic-ci zig-restat`, run by the driver's boot before it builds).
---
--- A manifest records each file it read with the size, inode and mtime
--- zig saw and the file's digest. zig 0.17 takes a file whose stat
--- matches as unchanged and re-hashes one whose stat moved; for a
--- direct input -- every C source a compile names -- it then compares
--- the fresh hash with a digest it never computed
--- (std/Build/Cache.zig's `checkInputPath`), so the compile misses
--- though the file is what it was. A cache restored from a tarball, as
--- ci.yml restores zig's, gives every file a new inode, and the build
--- recompiles every C file it compiles (a boot of 100 s where one on a
--- cache whose inodes held takes 8 s).
---
--- `restat` takes, into each manifest, the stat of each file it lists
--- that is still what the manifest says: one whose size and mtime are
--- as recorded (a restore keeps both) and whose bytes still hash to the
--- recorded digest has its new inode taken; one whose mtime moved (a
--- fresh checkout's) and whose digest still matches has its size, inode
--- and mtime taken, as a zig that compared the right digest would; any
--- other is left, for zig to miss on as it should. Equal size and mtime
--- alone do not prove that a file restored or replaced kept its bytes.

-- TODO: remove this module, and its call in internal/ci/orchestration.tl's
-- boot, once the pinned zig's compiler compares a re-hashed direct input
-- against the digest its manifest holds (zig 0.17.1 and master compare
-- one never computed). patch/zig-lib/01 to 04 fix the copy `zig build`'s
-- maker compiles from zig's library; the compiler's own copy, which keys
-- every compile, waits on a zig release carrying that fix (branch
-- cache-same-contents-hit of cosmic-lua/zig, not yet sent upstream).

local Child = require("cosmic.child")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")
local Maps = require("internal.ci.maps")
local sys = require("cosmic.sys")

local record ZigRestat
  --- What `restat` did: how many files the manifests list, how many it
  --- verified by digest and took a new inode for, how many it verified
  --- by digest and took a changed mtime for,
  --- how many it left, and how many manifests it rewrote.
  record Result
    mut records: integer
    mut adopted: integer
    mut rehashed: integer
    mut left: integer
    mut manifests: integer
  end

  --- The stat of a file the restat has looked at, none where the file has none or is no regular file.
  record Seen
    stat?: sys.Stat
  end

  --- What a command of the driver came to: its exit status and what it said on standard output and on standard error.
  record Command
    code: integer
    out: string
    err: string
  end

  --- One file a manifest lists (std/Build/Cache.zig's `Manifest.File`):
  --- where its record starts in the manifest's bytes (1-based), the
  --- stat zig took of it (`mtime` in nanoseconds), its 16-byte digest,
  --- its flags and the prefix they hold, and its path under that prefix.
  record Record
    at: integer
    size: integer
    inode: integer
    mtime: integer
    digest: string
    flags: integer
    prefix: integer
    path: string
  end

  --- zig's `hasher_init` key (std/Build/Cache.zig), which a zig that
  --- changes its manifests' format changes too: what keys a file's digest
  --- (SipHash128-1-3 of its bytes) and an output's name.
  key: function(): string
end

local KEY <const> = string.char(0x02, 0xe9, 0xfa, 0xfe, 0xe0, 0x95, 0x81, 0x55,
  0xf5, 0x5a, 0x15, 0xcb, 0x4a, 0xf4, 0x00, 0x09)

function ZigRestat.key(): string
  return KEY
end

--- SipHash128-1-3 of `message` under the 16-byte `k`: zig's
--- `crypto.auth.siphash.SipHash128(1, 3)`, 16 raw bytes.
function ZigRestat.siphash128(k: string, message: string): string
  return Hash.siphash(k, message, { compression = 1, finalization = 3, size = 16 })
end

--- The files a manifest's bytes `text` list, in order: nil and why
--- where they do not read as zig's (std/Build/Cache.zig's
--- `Manifest.File`, one after another, then a zero byte: a file's size,
--- inode and mtime, 8 bytes each, its 16-byte digest, a flags byte
--- holding its prefix in the high six bits, and its path, ended by a
--- zero byte).
function ZigRestat.records(text: string): {ZigRestat.Record}?, string
  local records: mut {ZigRestat.Record} = {}
  local at = 1
  while at < #text do
    if at + 41 > #text then return nil, "a file cut short at byte " .. tostring(at) end
    local ends = text:find("\0", at + 41, true)
    if ends == nil then return nil, "a path with no end at byte " .. tostring(at) end
    local size, inode, mtime = string.unpack("<i8i8i8", text, at)
    local flags = text:byte(at + 40)
    if flags == nil then return nil, "a file cut short at byte " .. tostring(at) end
    records[#records + 1] = { at = at, size = size, inode = inode, mtime = mtime,
      digest = text:sub(at + 24, at + 39), flags = flags, prefix = flags >> 2,
      path = text:sub(at + 41, ends - 1) }
    at = ends + 1
  end
  if at ~= #text or text:byte(at) ~= 0 then return nil, "no closing zero byte" end
  return records, ""
end

-- A record's flags: bit 0 a directory, bit 1 a stat-only file, whose
-- digest zig makes from the stat; zig handles both itself.
local directory_flag <const> = 1
local metadata_flag <const> = 2

--- The path a record names: its own when absolute, else under the root
--- of its prefix -- the manifest's own cache for 2, `roots[prefix]`
--- otherwise -- or nil where no root is known.
local function located(record: ZigRestat.Record, own: string,
                       roots: {integer:string}): string?
  if record.path:sub(1, 1) == "/" then return record.path end
  local root = roots[record.prefix]
  if record.prefix == 2 then root = own end
  if root == nil then return nil end
  if record.path == "" then return root end
  return root .. "/" .. record.path
end

--- Takes into every manifest of `caches`, zig's cache directories, the
--- stat of each file still what the manifest says (the module's doc). `roots` names each prefix's
--- directory but a cache's own (std/Build/Cache.zig's `prefixes`: 0 the
--- directory zig ran in, 1 zig's lib directory, 3 the global cache, 4
--- the build root); a file under a prefix it does not name is left.
--- nil and why where a cache cannot be read or a manifest does not read
--- as zig's, having rewritten none.
function ZigRestat.restat(caches: {string}, roots: {integer:string}): ZigRestat.Result?, string
  local result: ZigRestat.Result = { records = 0, adopted = 0, rehashed = 0, left = 0,
    manifests = 0 }
  -- Each path's stat, or false where there is none; each re-hashed
  -- path's digest.
  local stats: mut {string:ZigRestat.Seen} = {}
  local digests: mut {string:string} = {}
  local writes: mut {{string}} = {}
  for _, cache in ipairs(caches) do
    local names, names_trouble = Fs.list(cache .. "/h")
    if names == nil then return nil, tostring(names_trouble) end
    for _, name in ipairs(names) do
      if #name == 32 and name:match("^%x+$") ~= nil then
        local path = cache .. "/h/" .. name
        local text, text_trouble = Fs.read(path)
        if text == nil then return nil, path .. ": " .. tostring(text_trouble) end
        -- An empty manifest, a step's that never finished, lists nothing.
        if text ~= "" then
          local records, trouble = ZigRestat.records(text)
          if records == nil then return nil, path .. ": " .. trouble end
          local pieces: mut {string} = {}
          local from = 1
          for _, record in ipairs(records) do
            result.records = result.records + 1
            local file = located(record, cache, roots)
            local stat: sys.Stat? = nil
            if file ~= nil and (record.flags & (directory_flag | metadata_flag)) == 0 then
              local seen = stats[file]
              if seen == nil then
                local found, _ = sys.stat(file)
                if found ~= nil and found.kind == "file" then
                  seen = { stat = found }
                else
                  seen = {}
                end
                stats[file] = seen
              end
              stat = seen.stat
            end
            local taken, unchanged = false, false
            if file ~= nil and stat ~= nil and stat.size == record.size then
              local mtime = stat.mtime * 1000000000 + stat.mtime_ns
              if mtime == record.mtime and stat.ino == record.inode then
                unchanged = true
              else
                local digest = digests[file]
                if digest == nil then
                  local bytes, _ = Fs.read(file)
                  digest = (bytes and ZigRestat.siphash128(ZigRestat.key(), bytes)) or ""
                  digests[file] = digest
                end
                if digest == record.digest then
                  if mtime == record.mtime then
                    result.adopted = result.adopted + 1
                  else
                    result.rehashed = result.rehashed + 1
                  end
                  taken = true
                end
              end
              if taken then
                pieces[#pieces + 1] = text:sub(from, record.at - 1)
                pieces[#pieces + 1] = string.pack("<i8i8i8", stat.size, stat.ino, mtime)
                from = record.at + 24
              end
            end
            if not taken and not unchanged then result.left = result.left + 1 end
          end
          if from > 1 then
            pieces[#pieces + 1] = text:sub(from)
            writes[#writes + 1] = { path, table.concat(pieces) }
          end
        end
      end
    end
  end
  for _, write in ipairs(writes) do
    local ok, trouble = Fs.write(assert(write[1]), assert(write[2]))
    if not ok then return nil, assert(write[1]) .. ": " .. tostring(trouble) end
    result.manifests = result.manifests + 1
  end
  return result, ""
end

--- The lib directory `bin/zig env` names, from its output `text`.
function ZigRestat.lib_dir(text: string): string?
  return text:match('%.lib_dir = "([^"]*)"')
end

--- Restats the project cache `project` and, when named, the global
--- cache `shared` ([`ZigRestat.restat`]), with `root` as the directory
--- zig runs in and its build root and `lib` as zig's lib directory: its
--- exit status, and what it says on standard output and on standard
--- error. Nothing to do where `project` holds no manifests. It never
--- fails (0): a cache it cannot read is left as it was and said so,
--- since a cache left so costs only time.
function ZigRestat.command(project: string, shared: string?, root: string,
                           lib?: string): ZigRestat.Command
  if not assert(Fs.status(project .. "/h")).is_dir then
    return { code = 0, out = "zig-restat: no zig cache at '" .. project .. "'; nothing to restat\n", err = "" }
  end
  local caches: mut {string} = { project }
  local roots: mut {integer:string} = { [0] = root, [4] = root }
  if lib ~= nil then roots[1] = lib end
  if shared ~= nil and assert(Fs.status(shared .. "/h")).is_dir then
    caches[#caches + 1] = shared
    roots[3] = shared
  end
  local result, trouble = ZigRestat.restat(caches, roots)
  if result == nil then
    return { code = 0, out = "", err = "zig-restat: left as restored: " .. trouble .. "\n" }
  end
  return { code = 0, out = "zig-restat: " .. String.counted(result.records, "file") .. " listed: " ..
      tostring(result.adopted) .. " given their new inode, " .. tostring(result.rehashed) ..
      " re-hashed and taken, " .. tostring(result.left) .. " left; " ..
      String.counted(result.manifests, "manifest") .. " rewritten\n", err = "" }
end

--- [`ZigRestat.command`] for the tree at `root`, asking its `bin/zig
--- env` for zig's lib directory -- in the tree, with `project` the
--- cache bin/zig names, so that asking makes no cache of its own --
--- only where `project` holds manifests to restat, and leaving the files
--- under the lib directory where zig cannot say.
function ZigRestat.run(root: string, project: string, shared: string?): ZigRestat.Command
  if not assert(Fs.status(project .. "/h")).is_dir then
    return ZigRestat.command(project, shared, root)
  end
  local env = Maps.with(Env.all(), { COSMIC_ZIG_CACHE = project })
  if shared ~= nil then env = Maps.with(env, { COSMIC_ZIG_GLOBAL_CACHE = shared }) end
  local lib: string? = nil
  local ran, _ = Child.run({ root .. "/bin/zig", "env" }, { timeout_ns = Child.FOREVER, cwd = root, env = env,
    stdout = "capture", stderr = "capture" })
  if ran ~= nil and ran.ok then lib = ZigRestat.lib_dir(ran.stdout or "") end
  return ZigRestat.command(project, shared, root, lib)
end

--- `cosmic-ci zig-restat`: [`ZigRestat.run`] for the checkout
--- GITHUB_WORKSPACE names (else the working directory), over the caches CI restores, the `zig-cache` under
--- COSMIC_ZIG_CACHE_SEED and the global cache COSMIC_ZIG_GLOBAL_CACHE
--- names.
function ZigRestat.restat_command(_argv: {string}): integer
  local seed = Env.read("COSMIC_ZIG_CACHE_SEED") or ""
  local shared = Env.read("COSMIC_ZIG_GLOBAL_CACHE")
  local kept: string? = nil
  if shared ~= nil and shared ~= "" then kept = shared end
  local workspace = Env.all()["GITHUB_WORKSPACE"]
  local root = if workspace ~= nil and workspace ~= "" then workspace else "." end
  local command = ZigRestat.run(assert(Fs.absolute(root)), seed .. "/zig-cache", kept)
  if command.out ~= "" then local _, _ = Descriptor.put(Descriptor.stdout, command.out) end
  if command.err ~= "" then local _, _ = Descriptor.put(Descriptor.stderr, command.err) end
  return command.code
end

return ZigRestat
