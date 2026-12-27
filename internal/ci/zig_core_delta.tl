--- What a leg's zig build wrote over the entry it restored, for a core that entry was not built from (ci.yml's "save zig
--- build outputs of this core", .github/actions/leg-setup's "restore zig build outputs of this core").
---
--- main saves a leg's whole zig build outputs (some 275 MB) once per vendor part, as `<vendor>full-<core>-<run>`: one a
--- core change would take too much of the cache. A run whose core differs restores that entry and compiles and links its
--- core again (146 s where a match takes 25 s). This keeps only what such a run wrote, the core's compiles and links and
--- the manifests vouching for them, which a later run lays over the very entry it was made on, its key naming that
--- entry's.
---
---     cosmic-ci zig-core-delta apply   <build> <delta>
---     cosmic-ci zig-core-delta collect <build> <delta>
---
--- The driver's boot writes <build>.restored once it has taken the restored files' new inodes into zig's manifests
--- (internal/ci/orchestration.tl's `boot`, internal/ci/zig_restat.tl): a file of <build> whose status changed later (its ctime, which no
--- copy or extraction can set back) is one the build wrote. `apply` moves <delta>'s files over <build>, each with its
--- mtime, which zig's manifests record (internal/ci/zig_restat.tl). `collect` copies into <delta>, which it empties first, every
--- file of <build> changed since the mark, and says what it took.
local Descriptor = require("internal.ci.descriptor")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record ZigCoreDelta
  --- What `collect` copied.
  record Collected
    files: integer
    bytes: integer
  end
end

--- Every file and link under `root`, relative to it.
local function files(root: string): {string}
  local links: mut {string} = {}
  local found = assert(Fs.walk(root, { skip = function(path: string, _name: string, kind: Fs.Kind): boolean
    if kind == "link" then links[#links + 1] = path end
    return false
  end }))
  table.move(found, 1, #found, #links + 1, links)
  return links
end

--- Makes way for `path` of `root`: its directory is there, and it is not.
local function clear(root: string, path: string)
  local target = root .. "/" .. path
  assert(Fs.mkdirs(Fs.dirname(target)))
  assert(Fs.remove_tree(target))
end

--- Moves `delta`'s files over `build`: how many.
function ZigCoreDelta.apply(build: string, delta: string): integer
  assert(Fs.mkdirs(build))
  local found = files(delta)
  for _, path in ipairs(found) do
    clear(build, path)
    assert(Fs.rename(delta .. "/" .. path, build .. "/" .. path))
  end
  return #found
end

--- Copies into `delta` what changed in `build` since `<build>.restored`.
function ZigCoreDelta.collect(build: string, delta: string): ZigCoreDelta.Collected
  local mark, _ = sys.lstat(build .. ".restored")
  assert(mark ~= nil, "zig-core-delta: no " .. build .. ".restored: nothing marks what the run wrote")
  assert(Fs.remove_tree(delta))
  assert(Fs.mkdirs(delta))
  local count, bytes = 0, 0
  for _, path in ipairs(files(build)) do
    local st = assert(sys.lstat(build .. "/" .. path))
    if st.ctime > mark.mtime or (st.ctime == mark.mtime and st.ctime_ns > mark.mtime_ns) then
      clear(delta, path)
      assert(Fs.copy_tree(build .. "/" .. path, delta .. "/" .. path))
      count, bytes = count + 1, bytes + st.size
    end
  end
  return { files = count, bytes = bytes }
end

function ZigCoreDelta.command(argv: {string}): integer
  local command, build, delta = argv[1], argv[2], argv[3]
  if build == nil or delta == nil or argv[4] ~= nil or (command ~= "apply" and command ~= "collect") then
    local _, _ = Descriptor.put(Descriptor.stderr, "usage: zig-core-delta apply|collect BUILD DELTA\n")
    return 2
  end
  if command == "apply" then
    print("zig-core-delta: laid " .. tostring(ZigCoreDelta.apply(build, delta)) .. " files over " .. build)
  else
    local got = ZigCoreDelta.collect(build, delta)
    print("zig-core-delta: " .. tostring(got.files) .. " files written since the restore, " .. tostring(got.bytes // 1024) .. " KB")
  end
  return 0
end

return ZigCoreDelta
