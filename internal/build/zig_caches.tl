--- Locates zig's global and project caches using the same layout as internal/build/zig.tl. [`internal.build.caches`]
--- uses this module to bind those caches into a sandboxed worker that declares the `zig` cache. Because this module
--- is part of the test harness ([`internal.build.test_key`]'s `harness_own`), it requires only cosmic.fs and
--- internal.build.paths. internal/build/zig.tl runs standalone on the bootstrap's own standard library and cannot
--- require this module; it duplicates the rule in [`Zig.global_cache`] and [`Zig.project_cache`], which
--- internal/build/zig_caches_test.tl checks against this module.

local Fs = require("cosmic.fs")
local build_paths = require("internal.build.paths")

local record zig_caches
end

--- Returns the path for one of zig's caches without creating any directory: `variable` from `environment` if set,
--- else `tool` in the user's cosmic cache directory via [`Fs.cache_dir`] with `make = false`, else the result of
--- `fallback` (or nil if `fallback` returns nil).
local function located(variable: string, tool: string, fallback: function(): string?,
                       environment: {string:string}): string?
  local given = environment[variable]
  if given ~= nil and given ~= "" then return given end
  local named, _ = Fs.cache_dir(tool, { environment = environment, make = false })
  if named ~= nil then return named end
  return fallback()
end

--- Returns the paths for zig's global cache and project cache for a tree at `root` using `environment`, with nothing
--- created or
--- checked: COSMIC_ZIG_GLOBAL_CACHE and COSMIC_ZIG_CACHE when set, else
--- `zig-global` and `zig-project` in the user's cosmic cache directory, else `zig-global` and `zig-cache` in `root`'s
--- build directory ([`internal.build.paths`]). A cache is omitted if none of these gives a path, because zig then
--- builds nothing for the tree.
function zig_caches.paths(root: string, environment: {string:string}): {string}
  local function in_build(name: string): function(): string?
    return function(): string?
      local directory, _ = build_paths.directory(root, environment)
      if directory == nil then return nil end
      return directory .. "/" .. name
    end
  end
  local out: mut {string} = {}
  for _, path in ipairs({
      located("COSMIC_ZIG_GLOBAL_CACHE", "zig-global", in_build("zig-global"), environment) or "",
      located("COSMIC_ZIG_CACHE", "zig-project", in_build("zig-cache"), environment) or "",
  }) do
    if path ~= "" then out[#out + 1] = path end
  end
  return out
end

return zig_caches
