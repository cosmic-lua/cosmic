--- Host caches that a test may declare it writes ([`cosmic.test`]'s [`Needs.caches`]), by name, and their paths on
--- this host.
---
--- Each cache here is content-addressed: what a tool finds in it is what it would have built again, so it only saves
--- time and never changes a result. Because of that, no cache enters a verdict's key, and a test declares a cache by
--- name alone.
---
--- - `zig`: the pinned zig that [`bin/zig`] runs and the caches it builds in. This includes its installs
---   (`Fs.cache_dir("zig", { make = false })`, internal/build/zig.tl's `locate`), its global cache and the project
---   cache ([`internal.build.zig_caches`], where [`Zig.global_cache`] and [`Zig.project_cache`] put them), and
---   overrides (COSMIC_ZIG_GLOBAL_CACHE, COSMIC_ZIG_CACHE, and ZIG_GLOBAL_CACHE_DIR and ZIG_LOCAL_CACHE_DIR for
---   commands other than `build`).
--- - `bootstrap`: the bootstrap cosmic that [`bin/cosmic-bootstrap`] fetches, cached by digest, and the cores
---   extracted by a portable cosmic's launcher (internal/build/launcher.tl), including COSMIC_PORTABLE_CACHE. This
---   excludes the compiled outputs kept by standalone runs ([`internal.build.standalone`]), which a run executes
---   without checking their bytes.
---
--- Because cached files are executed later, only tests from the tree this program was built from receive these caches
--- ([`internal.build.test_sandbox`]'s `foreign_caches`).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local zig_caches = require("internal.build.zig_caches")

--- Valid cache names are defined in [`internal.build.cache_names`], which the analyzer checks declarations against,
--- along with the environment variables that locate each cache ([`cache_names.variables`]).
local record caches
  cores: function(environment: {string:string}): string?
  default_cores: function(environment: {string:string}, system: string): string?
end

--- Returns the absolute directories for cache `name` for a tree at `root`, using `environment` to locate them. Each
--- directory is returned whether or not it exists; nothing is created or inspected. Returns an empty list if `name`
--- is not a cache, or if neither XDG_CACHE_HOME nor HOME names a cache directory (internal/build/zig.tl then keeps
--- zig's caches in the tree's build directory, which only COSMIC_BUILD_HOME can name).
-- TODO: take the bootstrap cosmic's directory from the code that decides
-- it, once that is Teal: today bin/cosmic-bootstrap spells
-- [`Fs.cache_dir`]'s rule again, which this follows.
local function paths(name: string, root: string, environment: {string:string}): {string}
  local out: mut {string} = {}
  local function add(path: string?)
    if path == nil or path:sub(1, 1) ~= "/" or Fs.within(path, root) then return end
    for _, have in ipairs(out) do
      if have == path then return end
    end
    out[#out + 1] = path
  end
  if name == "zig" then
    local installs, _ = Fs.cache_dir("zig", { environment = environment, make = false })
    add(installs)
    for _, path in ipairs(zig_caches.paths(root, environment)) do
      add(path)
    end
    -- Where a zig command other than `build` keeps its caches when the caller sets them
    -- ([`Zig.passthrough_environment`]).
    add(environment["ZIG_GLOBAL_CACHE_DIR"])
    add(environment["ZIG_LOCAL_CACHE_DIR"])
  elseif name == "bootstrap" then
    local bootstrap, _ = Fs.cache_dir("bootstrap", { environment = environment, make = false })
    add(bootstrap)
    add(caches.cores(environment))
  end
  return out
end

--- Returns the directory where a portable cosmic's launcher extracts its cores, using `environment`:
--- COSMIC_PORTABLE_CACHE, or [`caches.default_cores`] on this host. Returns nil if no variable names a directory.
--- When this program is a portable artifact, its own core lives there, so a sandboxed worker that declares the
--- `bootstrap` cache gets its own cores directory to write to instead ([`internal.build.test_sandbox`]).
function caches.cores(environment: {string:string}): string?
  local portable = environment["COSMIC_PORTABLE_CACHE"]
  if portable ~= nil then return portable end
  local host, _ = sys.uname()
  return caches.default_cores(environment, if host ~= nil then host.sysname else "" end)
end

--- Returns the default directory where the launcher ([`internal.build.launcher`]) keeps its cores on `system` (a
--- system name as reported by `uname`) when COSMIC_PORTABLE_CACHE is not set. This is the `cores` cache
--- ([`Fs.cache_dir`]), except on macOS without an absolute XDG_CACHE_HOME, where it is
--- `$HOME/Library/Caches/cosmic/cores`. Returns nil if neither variable is an absolute path. The launcher is shell
--- code and implements this rule itself; internal/build/launcher_test.tl verifies that both match on both systems.
function caches.default_cores(environment: {string:string}, system: string): string?
  local xdg, home = environment["XDG_CACHE_HOME"] or "", environment["HOME"] or ""
  if system == "Darwin" and xdg:sub(1, 1) ~= "/" and home:sub(1, 1) == "/" then
    return home .. "/Library/Caches/cosmic/cores"
  end
  local cores, _ = Fs.cache_dir("cores", { environment = environment, make = false })
  return cores
end

--- Returns all directories for the caches in `names`, as found by `paths`.
function caches.all(names: {string}, root: string, environment: {string:string}): {string}
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    for _, path in ipairs(paths(name, root, environment)) do
      out[#out + 1] = path
    end
  end
  return out
end

--- Creates each missing directory in `directories`, along with its parents. Returns true and "" on success, or false
--- and an error message for the first directory that could not be created.
function caches.make(directories: {string}): boolean, string
  for _, path in ipairs(directories) do
    local made, trouble = Fs.mkdirs(path)
    if not made then return false, tostring(trouble) end
  end
  return true, ""
end

return caches
