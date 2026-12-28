--- Manages the compiles and parses a leg keeps from one run to the next in the file named by COSMIC_BUILD_CACHE
--- (internal/build/shared_compiles.tl in the candidate). ci.yml restores this file before the leg's builds and saves
--- it after them.
---
--- The file bounds itself only at 256 MB and thirty days, and a change to the build's own modules moves every row's
--- key. If each run saved the whole file back, most commits to main would grow it by a tree's worth of compiles
--- (about 3 MB) up to that bound. Each save would take that much again from the 10 GB repository cache. So a leg
--- keeps only what its own run used or compiled (`trim`), which is what the next run of the tree it built needs.
---
--- Like the builds, which never fail over this cache, a trim that cannot read the cache never fails the leg (shared
--- with the verdicts' trim in internal/ci/cache_trim.tl).

local CacheTrim = require("internal.ci.cache_trim")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")

local record Compiles
end

--- Trims through the running driver, preserving its format ownership.
--- Invalid arguments fail; maintenance remains best effort.
function Compiles.command(argv: {string}, env: {string:string}): CacheTrim.Command
  local since = CacheTrim.since(argv)
  if since == nil then
    return { code = 2, out = "", err = "compiles-trim: SINCE must be bounded Unix seconds\n" }
  end
  local path = env["COSMIC_BUILD_CACHE"] or ""
  local paths: mut {string} = {}
  if path:sub(1, 1) == "/" then
    if path:find("\0", 1, true) then
      return { code = 2, out = "", err = "compiles-trim: cache path contains NUL\n" }
    end
    paths[#paths + 1] = path
  end
  local said = CacheTrim.run({ family = "compiles", paths = paths, since_ns = since, whole = false }, env)
  local out = said.out
  if #paths == 0 then
    out = "compiles-trim: COSMIC_BUILD_CACHE names no file; nothing to trim\n" .. out
  end
  return { code = 0, out = out, err = said.err }
end

--- Runs `cosmic-ci compiles-trim SINCE` in the driver's environment.
function Compiles.trim_command(argv: {string}): integer
  local command = Compiles.command(argv, Env.all())
  if command.out ~= "" then local _, _ = Descriptor.put(Descriptor.stdout, command.out) end
  if command.err ~= "" then local _, _ = Descriptor.put(Descriptor.stderr, command.err) end
  return command.code
end

return Compiles
