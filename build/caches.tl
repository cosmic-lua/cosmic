--- The host caches a test may declare it writes ([`cosmic.test`]'s
--- [`Needs.caches`]), by name, and where each is on this host.
---
--- A cache here is content-addressed: what a tool finds in it is what it
--- would have made again, so it only saves time and never changes a
--- result. That is why none enters a verdict's key, and why a test
--- declares one by its name alone.
---
--- - `zig`: the pinned zig [`bin/zig`] runs and the caches it builds in --
---   its installs (`Fs.cache_dir("zig", { make = false })`, build/zig.tl's `locate`), its
---   global cache and the project cache ([`build.zig_caches`], where
---   [`Zig.global_cache`] and [`Zig.project_cache`] put them), overrides
---   (COSMIC_ZIG_GLOBAL_CACHE, COSMIC_ZIG_CACHE, and ZIG_GLOBAL_CACHE_DIR
---   and ZIG_LOCAL_CACHE_DIR for a command other than `build`) included.
--- - `bootstrap`: the bootstrap cosmic [`bin/cosmic-bootstrap`] fetches,
---   cached by digest, the cores a portable cosmic's launcher
---   extracts (build/launcher.tl), COSMIC_PORTABLE_CACHE included, and
---   the compiles its standalone runs keep ([`build.standalone`]), each
---   named by the binary and the file's bytes.

local Fs = require("cosmic.fs")
local zig_caches = require("build.zig_caches")

--- The names a declaration may give are [`build.cache_names`]', which the
--- analyzer checks a declaration against, and so are the variables that
--- locate each ([`cache_names.variables`]).
local record caches
  --- A cache's directory on the host and where a sandboxed worker has it.
  record Placed
    host: string
    inside: string
  end
  cores: function(environment: {string:string}): string?
end

--- Where the cache `name` is for a tree at `root`, with `environment`
--- the variables that locate it: each place it has, in a fixed order,
--- with the directory, absolute, where `environment` names one, else
--- nil; nothing is made or looked at. None for a name that is no cache.
--- A directory is nil where neither XDG_CACHE_HOME nor HOME names a
--- cache directory and nothing else does either (build/zig.tl then
--- keeps zig's caches in the tree's build directory, which
--- COSMIC_BUILD_HOME alone can name then). The places of two
--- environments line up one for one: [`caches.placed`] pairs them so.
-- TODO: take the bootstrap cosmic's and the launcher's cores directory
-- from the code that decides them, once either is Teal: today
-- bin/cosmic-bootstrap and build/launcher.tl's shell each spell
-- [`Fs.cache_dir`]'s rule again, which this follows.
local function places(name: string, root: string, environment: {string:string}): {string|boolean}
  local out: mut {string|boolean} = {}
  local function add(path: string?)
    local place: string | boolean = if path ~= nil and path:sub(1, 1) == "/" then path else false end
    out[#out + 1] = place
  end
  if name == "zig" then
    local installs, _ = Fs.cache_dir("zig", { environment = environment, make = false })
    add(installs)
    local zig = zig_caches.located(root, environment)
    add(zig.shared)
    add(zig.project)
    -- Not where a zig command other than `build` keeps them when the
    -- caller names its own (ZIG_GLOBAL_CACHE_DIR, ZIG_LOCAL_CACHE_DIR):
    -- a sandboxed worker is given neither variable, so that command
    -- takes the global caches above ([`Zig.passthrough_environment`]).
  elseif name == "bootstrap" then
    local bootstrap, _ = Fs.cache_dir("bootstrap", { environment = environment, make = false })
    add(bootstrap)
    add(caches.cores(environment))
    local compiles, _ = Fs.cache_dir("standalone", { environment = environment, make = false })
    add(compiles)
  end
  return out
end

--- Where the cache `name` is for a tree at `root`, as [`places`] finds
--- it: each directory there is outside the tree, once.
local function paths(name: string, root: string, environment: {string:string}): {string}
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for _, path in ipairs(places(name, root, environment)) do
    if path is string and not Fs.within(path, root) and seen[path] ~= true then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  return out
end

--- Where a portable cosmic's launcher extracts its cores, with
--- `environment` the variables that locate it: COSMIC_PORTABLE_CACHE,
--- or the `cores` cache ([`Fs.cache_dir`]). Nil where neither names a
--- directory. This program's own core is there, where it is a portable
--- artifact, so a sandboxed worker that declares the `bootstrap` cache
--- is given cores of its own to write instead ([`build.test_sandbox`]).
function caches.cores(environment: {string:string}): string?
  local portable = environment["COSMIC_PORTABLE_CACHE"]
  if portable ~= nil then return portable end
  local cores, _ = Fs.cache_dir("cores", { environment = environment, make = false })
  return cores
end

--- Every directory the caches `names` are, as `paths` finds each.
function caches.all(names: {string}, root: string, environment: {string:string}): {string}
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    for _, path in ipairs(paths(name, root, environment)) do
      out[#out + 1] = path
    end
  end
  return out
end

--- Each directory the caches `names` are on the host for a tree at
--- `root`, as `environment` locates them ([`caches.all`]), with where it
--- is for a process whose HOME is `home` and that has no other variable
--- that locates one, for a tree at `inside`: the place [`places`] gives
--- at the same position. A host directory with no such place is left
--- out, as is one inside the tree. A host directory two places name
--- (COSMIC_ZIG_CACHE the same as COSMIC_ZIG_GLOBAL_CACHE) is bound at
--- the first alone, so the worker finds the second empty: a cache only
--- saves time, so that costs time and changes no result.
function caches.placed(names: {string}, root: string, environment: {string:string},
                       home: string, inside: string): {caches.Placed}
  local out: mut {caches.Placed} = {}
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    local there = places(name, root, environment)
    local fixed = places(name, inside, { HOME = home })
    for i, path in ipairs(there) do
      local at = fixed[i]
      if path is string and at is string and not Fs.within(path, root) and seen[path] ~= true then
        seen[path] = true
        out[#out + 1] = { host = path, inside = at }
      end
    end
  end
  return out
end

--- Makes each of `directories` that is not there, with its parents. False and
--- why for the first that could not be made.
function caches.make(directories: {string}): boolean, string
  for _, path in ipairs(directories) do
    local made, trouble = Fs.mkdirs(path)
    if not made then return false, tostring(trouble) end
  end
  return true, ""
end

return caches
