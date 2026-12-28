--- Where cosmic keeps what it can make or fetch again, and how `cosmic cache clean` ([`cmd.cosmic.cache`]) removes
--- it.
---
--- There are two kinds of place. A build directory ([`internal.build.paths`]) belongs to one project. A shared cache
--- is a directory under `$XDG_CACHE_HOME/cosmic` (`~/.cache/cosmic`) that every project uses, with a name in
--- `shared`.
---
--- A place is removed only when all of these hold:
---
--- - It has a name that cosmic assigns (one in `shared`, or a build directory's SHA-256 in the base the resolver
---   names) and holds only what cosmic keeps there. The name alone proves nothing: a program can keep its own files
---   under it ([`Fs.cache_dir`] is public), and `$XDG_CACHE_HOME/cosmic` can be a checkout with a `vendor/`.
--- - It is a directory owned by this user, not a link. Its parent directory is also a directory owned by this user,
---   not a link, and not writable by anyone else, and the directory above that lets no one else replace the parent.
--- - It holds no claimed path: a path named by a variable (`COSMIC_ZIG_CACHE`), the project, the working directory,
---   or a mounted file system.
--- - No other run holds the rebuild lock ([`internal.build.rebuild_lock`]) of a build directory
---   ([`cache_places.busy`]): a run that builds, tests or boots uses the shared caches too.
--- - If it is a build directory, no run recorded a use of it since it was listed: such a run is about to work in it,
---   and may take no lock.
---
--- Every place is renamed aside before the first is removed, so a run that starts meanwhile finds all of a place or
--- none of it, and makes its own. An interrupted removal leaves the renamed directory, which is listed and removed by
--- the next removal.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local caches = require("internal.build.caches")
local narrow = require("internal.build.narrow")
local build_paths = require("internal.build.paths")
local rebuild_lock = require("internal.build.rebuild_lock")
local retire = require("internal.build.retire")
local host_holders = require("internal.build.host_holders")
local holders = require("internal.cosmic.holders")

local record cache_places
  --- What `clean` does with a place.
  enum Rule
    --- Removed unless the command line names other places.
    "removed"
    --- Removed only when the command line names it.
    "named"
    --- It stays.
    "kept"
  end

  --- One cache place that exists.
  record Place
    --- The word that names it to `clean`.
    name: string
    path: string
    rule: Rule
    --- Why the place is kept or removed only when named, or "" if it is removed by default.
    why: string
    --- Files under `path` to list individually: a build directory's databases.
    files: {string}
    --- Maps each build directory path in the place to its record of use when listed ([`use_of`]).
    uses: {string:string}
  end

  --- What `list` found.
  record Found
    places: {Place}
    --- Why the project's build directory cannot be determined (`COSMIC_BUILD_HOME` is not absolute, or others can
    --- write it), or "".
    trouble: string
  end

  --- The result of removing places.
  record Removal
    --- The directories removed.
    removed: mut {string}
    --- Places that could not be removed, one line each.
    troubles: mut {string}
  end
end

local type Found = cache_places.Found
local type Place = cache_places.Place
local type Removal = cache_places.Removal

--- A shared cache: its directory name, the environment variable that moves it, and filename and directory-name
--- patterns for what cosmic keeps in it. An entry that matches none of these patterns and none in `passing` indicates
--- the directory belongs to another program, or is shared with one.
local record Shared
  name: string
  variable?: string
  files: {string}
  dirs: {string}
end

--- Patterns for temporary entries a run keeps in any cache while writing, entries set aside for removal
--- ([`internal.build.retire`]), and records of when a cache was last swept.
local passing <const>: {string} = {
  "^%.scratch", "%.writing%.%d", "^%.repair%-owner", "^%.stub%.", "^%.core%.", "^%.entry%-", "^%.cosmic%-",
  "^%.verified", "^%.retired$", "^%.swept$", "%.pruning%-%d+$",
}

--- What zig keeps in a cache directory, and what [`internal.build.zig`] adds.
local zig_dirs <const>: {string} = { "^[bchopz]$", "^tmp$", "^args$", "^cosmic%-vendor$" }

--- Every shared cache, by the module that writes it: [`internal.build.launcher`] (`cores`),
--- [`internal.build.shared_compiles`] and [`internal.build.check_memo`] (`build`),
--- [`internal.build.shared_verdicts`], [`internal.build.standalone`], [`cmd.cosmic.version`], internal/build/zig.tl,
--- [`internal.build.vendor`], [`bin/cosmic-bootstrap`] and [`bin/cosmic`] (`outputs`). Add any new shared cache here
--- or to `kept`; [`internal.build.tree_checks.readers`]' `cache_names` enforces this. A database has SQLite's files
--- and copies that were set aside beside it.
local shared: {Shared} = {
  { name = "cores", variable = "COSMIC_PORTABLE_CACHE", files = { "^core%-[%x%-]+$" }, dirs = {} },
  { name = "build", variable = "COSMIC_BUILD_CACHE", dirs = {},
    files = { "^cache%.db$", "^cache%.db[.-]", "^checks%.db$", "^checks%.db[.-]" } },
  { name = "verdicts", variable = "COSMIC_VERDICT_CACHE", dirs = {},
    files = { "^verdicts%.db$", "^verdicts%.db[.-]", "^verdicts%-checked%.db$", "^verdicts%-checked%.db[.-]" } },
  { name = "standalone", files = { "^" .. ("%x"):rep(64) .. "%.lua$" }, dirs = {} },
  { name = "version", files = { "^digests$" }, dirs = {} },
  { name = "zig", files = { "^%d+%.%d+%.%d+%-.*%-%x+%.used$" }, dirs = { "^%d+%.%d+%.%d+%-.*%-%x+$" } },
  { name = "zig-global", variable = "COSMIC_ZIG_GLOBAL_CACHE", files = {}, dirs = zig_dirs },
  { name = "zig-project", variable = "COSMIC_ZIG_CACHE", files = {}, dirs = zig_dirs },
  -- Downloads, by the names vendor/*/PIN give them (internal/build/cache_places_test.tl checks this list against
  -- them).
  { name = "vendor", dirs = { "^git%-%x+$" }, files = { "%.tar%.%w+$", "%.tgz$", "%.zip$", "^LICENSE$", "^LICENSE%-MIT$",
    "^certdata%.txt$", "^onecrl%.json$", "^onecrl%.chain$", "^CaseFolding%.txt$", "^DerivedGeneralCategory%.txt$",
    "^Scripts%.txt$", "^urltestdata%.json$" } },
  -- The program behind the JavaScript modules, a tree for each checkout (js/generate.tl).
  { name = "js", files = {}, dirs = { "^%x+$" } },
  { name = "bootstrap", files = { "^cosmic%-%x+$", "^entry%-%x+$" }, dirs = { "^outputs$" } },
}

--- The caches that `clean` leaves in place, with the reason for each: no run can recreate what they hold.
local kept: {{ name: string, why: string }} = {
  { name = "agent", why = "it holds the agent's home; `cosmic agent policy clear-home` empties it" },
  { name = "starts", why = "it holds the files of the sandboxes that run now" },
  { name = "evals", why = "it holds the results of evals, which nothing makes again" },
}

--- The suffix appended to a directory set aside for removal, before the process ID.
local ASIDE <const> = retire.ASIDE

--- Returns true if `name` is `base` set aside by a removal, either this process's or an interrupted one.
local function is_aside(name: string, base: string): boolean
  return name:sub(1, #base + #ASIDE) == base .. ASIDE and name:find("^%d+$", #base + #ASIDE + 1) ~= nil
end

--- Returns true if anything exists at `path`, without following a symlink at `path`.
local function there(path: string): boolean
  local st, _ = sys.lstat(path)
  return st ~= nil
end

--- Returns true if `path` names a build directory: a lower-case hex SHA-256 name holding a build's lock, record of
--- use, or databases. `COSMIC_BUILD_HOME` may name a directory that holds other things too. When `aside` is true,
--- only the name is checked because an interrupted removal may have removed those files first.
local function is_tree(path: string, aside: boolean): boolean
  local name = Fs.basename(path)
  if #name ~= 64 or name:find("^[0-9a-f]+$") == nil then return false end
  if aside then return true end
  local layout = build_paths.under(path)
  return there(layout.lock) or there(layout.used) or there(layout.working) or there(layout.projection)
end

--- Returns the absolute `path` with every symlink resolved. Any trailing part that does not exist is kept as written.
local function resolved(path: string): string
  local at, rest = narrow.lexical(path), ""
  while at ~= "/" do
    local real, _ = sys.realpath(at)
    if real ~= nil then return real .. rest end
    at, rest = Fs.dirname(at), "/" .. Fs.basename(at) .. rest
  end
  return narrow.lexical(path)
end

--- Returns the existing base directories that hold build directories: the one [`internal.build.paths`] finds and the
--- default used when `COSMIC_BUILD_HOME` is unset, each listed at most once.
local function bases(environment: {string:string}): {string}
  local out: mut {string} = {}
  local given = environment["COSMIC_BUILD_HOME"] or ""
  if given:sub(1, 1) == "/" and there(given) then out[1] = resolved(given) end
  local named, _ = Fs.cache_dir("trees", { environment = environment, make = false })
  if named ~= nil and there(named) and resolved(named) ~= out[1] then
    local path = resolved(named)
    out[#out + 1] = path
  end
  return out
end

--- Returns the paths of the build directories in `base`, excluding `own` and including directories left aside by an
--- interrupted removal.
local function trees(base: string, own?: string): {string}
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  if own ~= nil then seen[own] = true end
  local entries, _ = Fs.list(base)
  for _, entry in ipairs(entries or {}) do
    local name = entry:match("^(.-)%.pruning%-%d+$") or entry
    local path = base .. "/" .. name
    if seen[path] == nil and is_tree(path, entry ~= name) then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  return out
end

--- Returns a token that distinguishes one record of use of the build directory at `path` from the next
--- ([`internal.build.paths`]' `prepare` writes a new file for each), or "" if none exists.
local function use_of(path: string): string
  local st, _ = sys.lstat(build_paths.under(path).used)
  if st == nil then return "" end
  return ("%d %d %d"):format(st.ino, st.mtime, st.mtime_ns)
end

--- Returns true if an interrupted removal of `path` left part of it set aside.
local function has_aside(path: string): boolean
  local name = Fs.basename(path)
  local entries, _ = Fs.list(Fs.dirname(path))
  for _, entry in ipairs(entries or {}) do
    if is_aside(entry, name) then return true end
  end
  return false
end

--- Returns why the directory at `path` is not recognized as cache `one`, or "". A directory is unrecognized if it
--- cannot be read or holds an entry that cosmic does not keep there.
local function unrecognized(path: string, one: Shared): string
  local entries, trouble = Fs.list(path)
  if entries == nil then return "it cannot be read (" .. tostring(trouble) .. ")" end
  for _, entry in ipairs(entries) do
    local st, _ = sys.lstat(path .. "/" .. entry)
    local kinds: {string} = {}
    if st ~= nil and st.kind == "file" then kinds = one.files end
    if st ~= nil and st.kind == "dir" then kinds = one.dirs end
    local known = st == nil
    for _, patterns in ipairs({ kinds, passing }) do
      for _, pattern in ipairs(patterns) do
        known = known or entry:find(pattern) ~= nil
      end
    end
    if not known then return "it holds " .. entry .. ", which cosmic does not keep there" end
  end
  return ""
end

--- Returns this process's mount points from Linux's /proc, or an empty list on other systems.
local function mounts(): {string}
  local out: mut {string} = {}
  local text, _ = Fs.read("/proc/self/mountinfo")
  for line in (text or ""):gmatch("[^\n]+") do
    local at = line:match("^%d+ %d+ %S+ %S+ (%S+)")
    if at ~= nil then
      out[#out + 1] = at:gsub("\\(%d%d%d)", function(octal: string): string
        return string.char(math.tointeger(tonumber(octal, 8)) or 0)
      end)
    end
  end
  return out
end

--- Returns why the place at `path` must not be removed, or "" if it is unclaimed. A place is claimed if it is, or
--- holds, a path that is someone's own. `own` is the variable that may name `path` itself, or "" if none.
local function claimed(path: string, root: string, environment: {string:string}, own: string): string
  local real = resolved(path)
  local function holds(at: string): boolean
    return at:sub(1, #real + 1) == real .. "/"
  end
  local names: mut {string} = {}
  for name in pairs(environment) do
    if name:find("^COSMIC_") ~= nil or name:find("^ZIG_") ~= nil then names[#names + 1] = name end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local given = environment[name] or ""
    if given:sub(1, 1) == "/" then
      local at = resolved(given)
      if holds(at) or (at == real and name ~= own) then
        return "$" .. name .. " names a path in it, which is one you chose"
      end
    end
  end
  local here, _ = sys.getcwd()
  for _, at in ipairs({ resolved(root), if here ~= nil then resolved(here) else "/" end }) do
    if at == real or holds(at) then return "it holds the directory this runs in" end
  end
  for _, at in ipairs(mounts()) do
    if at == real or holds(at) then return "a file system is mounted at " .. at end
  end
  return ""
end

--- Returns the default path of shared cache `one` when no environment variable moves it.
local function shared_path(one: Shared, environment: {string:string}): string?
  if one.name == "cores" then
    local host, _ = sys.uname()
    return caches.default_cores(environment, if host ~= nil then host.sysname else "" end)
  end
  local named, _ = Fs.cache_dir(one.name, { environment = environment, make = false })
  return named
end

--- Returns the launcher's fallback cache of cores (in `$TMPDIR` or /tmp) used when neither `$XDG_CACHE_HOME` nor
--- `$HOME` is an absolute path, as [`internal.build.launcher`] names it. Returns nil if that path is not a directory
--- owned by this user (which the launcher would refuse) or if `$COSMIC_PORTABLE_CACHE` names it (which is listed
--- under that name).
local function temp_cores(environment: {string:string}): string?
  local given = environment["TMPDIR"] or ""
  local parent = if given:sub(1, 1) == "/" then given:gsub("/+$", "") else "/tmp" end
  local path = parent .. "/cosmic-cores-" .. tostring(sys.getuid())
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "dir" or st.uid ~= sys.getuid() then return nil end
  local moved = environment["COSMIC_PORTABLE_CACHE"] or ""
  if moved:sub(1, 1) == "/" and resolved(moved) == resolved(path) then return nil end
  return path
end

--- Returns the existing cache places for the project at `root`: its build directory, the shared caches, and what
--- `clean` leaves unless told. `environment` defaults to this process's environment.
function cache_places.list(root: string, environment?: {string:string}): Found
  local variables = environment or Env.all()
  local out: mut {Place} = {}
  local own, trouble = build_paths.optional(root, variables)
  if own ~= nil and (there(own) or has_aside(own)) then
    local layout = build_paths.under(own)
    local files: mut {string} = {}
    for _, path in ipairs({ layout.working, layout.projection, layout.part, layout.carried, layout.docs_check, layout.translate_check,
        layout.uses }) do
      if there(path) then files[#files + 1] = path end
    end
    local why = claimed(own, root, variables, "")
    out[#out + 1] = { name = "tree", path = own, rule = if why == "" then "removed" else "kept" end, why = why,
      files = files, uses = { [own] = use_of(own) } }
  end
  for _, one in ipairs(shared) do
    local path = shared_path(one, variables)
    if path ~= nil and (there(path) or has_aside(path)) then
      local why = claimed(path, root, variables, one.variable or "")
      if why == "" and there(path) then why = unrecognized(path, one) end
      out[#out + 1] = { name = one.name, path = path, rule = if why == "" then "removed" else "kept" end, why = why,
        files = {}, uses = {} }
    end
    local variable = one.variable
    local moved = if variable ~= nil then variables[variable] or "" else "" end
    if variable ~= nil and moved:sub(1, 1) == "/" and there(moved) and
        (path == nil or resolved(moved) ~= resolved(path)) then
      out[#out + 1] = { name = "$" .. variable, path = moved, rule = "kept",
        why = "it is a path you chose, so remove it yourself", files = {}, uses = {} }
    end
  end
  local base = bases(variables)[1]
  local others: {string} = if trouble == "" and base ~= nil then trees(base, own) else {} end
  if base ~= nil and #others > 0 then
    local uses: mut {string:string} = {}
    for _, path in ipairs(others) do
      uses[path] = use_of(path)
    end
    out[#out + 1] = { name = "trees", path = base, rule = "named",
      why = "the build directories of other projects; `cosmic cache clean trees` removes them", files = {}, uses = uses }
  end
  local cores = temp_cores(variables)
  if cores ~= nil then
    out[#out + 1] = { name = "temp-cores", path = cores, rule = "kept", files = {}, uses = {},
      why = "it is in a directory for temporary files, so remove it yourself" }
  end
  for _, one in ipairs(kept) do
    local path, _ = Fs.cache_dir(one.name, { environment = variables, make = false })
    if path ~= nil and there(path) then
      out[#out + 1] = { name = one.name, path = path, rule = "kept", why = one.why, files = {},
        uses = {} }
    end
  end
  return { places = out, trouble = trouble }
end

--- Returns the total size in bytes of `path`, whether a single file or a directory tree, without following symlinks.
local function bytes_at(path: string): integer
  local st, _ = sys.lstat(path)
  if st == nil then return 0 end
  if st.kind ~= "dir" then return st.size end
  local total = 0
  local names, _ = Fs.walk(path)
  for _, name in ipairs(names or {}) do
    local file, _ = sys.lstat(path .. "/" .. name)
    if file ~= nil then total = total + file.size end
  end
  return total
end

--- Returns the total size in bytes of `place`, including anything left aside by an interrupted removal. For `trees`,
--- counts only other projects' build directories, excluding `own`.
function cache_places.size(place: Place, root: string, environment?: {string:string}): integer
  local paths: {string} = { place.path }
  if place.name == "trees" then
    local own, _ = build_paths.optional(root, environment or Env.all())
    paths = trees(place.path, own)
  end
  local total = 0
  for _, path in ipairs(paths) do
    total = total + bytes_at(path)
    if place.rule ~= "kept" then
      local parent, name = Fs.dirname(path), Fs.basename(path)
      local entries, _ = Fs.list(parent)
      for _, entry in ipairs(entries or {}) do
        if is_aside(entry, name) then total = total + bytes_at(parent .. "/" .. entry) end
      end
    end
  end
  return total
end

--- Returns one line for each build directory that prevents removal now, either because another run holds its rebuild
--- lock or because the lock state cannot be determined. Checks build directories under `COSMIC_BUILD_HOME` and under
--- the user's cache. A build directory with no lock file has had no run.
function cache_places.busy(environment?: {string:string}): {string}
  local out: mut {string} = {}
  for _, base in ipairs(bases(environment or Env.all())) do
    for _, path in ipairs(trees(base)) do
      if there(build_paths.under(path).lock) then
        local held, why = rebuild_lock.held_elsewhere(path)
        if held == nil then
          out[#out + 1] = path .. ": cannot tell whether another cosmic run uses it: " .. why
        elseif held then
          out[#out + 1] = path .. ": another cosmic run uses it"
        end
      end
    end
  end
  return out
end

--- Returns why nothing in `parent` may be removed, or "" if it is safe. It is unsafe if `parent` is a link or not a
--- directory, another user owns it, another user can write to it, or another user can put another directory in its
--- place.
local function unsafe_parent(parent: string): string
  local st, trouble = sys.lstat(parent)
  if st == nil then return parent .. ": " .. trouble end
  if st.kind ~= "dir" then
    return parent .. ": it is a link or not a directory, so what is in it stays"
  end
  local me = sys.getuid()
  if st.uid ~= me then return parent .. ": another user owns it, so what is in it stays" end
  if (st.mode & 0x12) ~= 0 then
    return parent .. ": other users can write it, so what is in it stays"
  end
  local above, above_trouble = sys.stat(Fs.dirname(parent))
  if above == nil then return Fs.dirname(parent) .. ": " .. above_trouble end
  -- In a sticky directory (0x200), no one else can rename or remove this user's entries.
  if (above.uid ~= me and above.uid ~= 0) or ((above.mode & 0x12) ~= 0 and (above.mode & 0x200) == 0) then
    return Fs.dirname(parent) .. ": other users can write it, so what is in " .. parent .. " stays (`chmod go-w` it)"
  end
  return ""
end

--- Returns why the entry at `path` may not be removed, or "" if it is safe. It is unsafe if `path` is a link or not a
--- directory, or another user owns it.
local function unsafe(path: string): string
  local st, trouble = sys.lstat(path)
  if st == nil then return path .. ": " .. trouble end
  if st.kind ~= "dir" then return path .. ": it is not a directory, so it stays" end
  if st.uid ~= sys.getuid() then return path .. ": another user owns it, so it stays" end
  return ""
end

--- Removes entries set aside for `path` by this removal or by an interrupted one. Returns true if any existed and all
--- were removed. Records what stayed in `into`.
local function sweep(path: string, into: Removal): boolean
  local parent, name = Fs.dirname(path), Fs.basename(path)
  local swept, whole = false, true
  local entries, _ = Fs.list(parent)
  for _, entry in ipairs(entries or {}) do
    local aside = parent .. "/" .. entry
    if is_aside(entry, name) and there(aside) then
      local why = unsafe(aside)
      if why == "" then
        local gone, gone_why = Fs.remove_tree(aside)
        why = if gone then "" else "part of " .. path .. " stays at " .. aside .. ": " .. tostring(gone_why) end
      end
      if why ~= "" then into.troubles[#into.troubles + 1] = why end
      swept, whole = true, whole and why == ""
    end
  end
  return swept and whole
end

--- Renames the directory at `path` aside. Returns true if what is set aside can be swept; otherwise returns false and
--- records the reason in `into`. A directory that is already gone (because another `clean` may have taken it) is not
--- an error.
local function set_aside(path: string, into: Removal): boolean
  local why = unsafe_parent(Fs.dirname(path))
  if why == "" and there(path) then why = unsafe(path) end
  if why == "" and there(path) then
    -- Find a free name: a process with the same ID in another container may have left an entry.
    local id = sys.getpid()
    while there(path .. ASIDE .. tostring(id)) do
      id = id + 1
    end
    local moved, move_why = Fs.rename(path, path .. ASIDE .. tostring(id))
    if not moved and there(path) then why = tostring(move_why) end
  end
  if why ~= "" then into.troubles[#into.troubles + 1] = why end
  return why == ""
end

--- Renames the build directory at `path` aside under its rebuild lock, as [`set_aside`] does. A directory that a live
--- process is running from or has open stays. Because the caller asked for the removal, the directory is removed if
--- live processes cannot be determined. A directory also stays if its use record differs from `use` (its value when
--- listed). That record is read under the same lock that a run uses to record its use ([`internal.build.paths`]'
--- `gate`), so a run that records use later finds the directory gone and creates a new one. A run that recorded use
--- before the listing and waits for the rebuild lock creates a new directory once the wait ends
--- ([`rebuild_lock.take`]). A run that recorded use before the listing and takes no lock has had the directory open
--- since before recording use ([`internal.build.paths`]' `enter`) and keeps it open until it enters another directory
--- or ends ([`internal.build.work`]' `open`). It therefore appears among the live processes, which are checked after
--- the listing.
local function set_tree_aside(path: string, use: string, asker: host_holders.Asker, into: Removal): boolean
  local parent = Fs.dirname(path)
  local why = unsafe_parent(parent)
  local present = there(path)
  if why == "" and present then why = unsafe(path) end
  if why ~= "" then
    into.troubles[#into.troubles + 1] = why
    return false
  end
  -- If `path` is absent, there is no lock to take; only entries left by an earlier removal remain.
  if not present then return true end
  local held = host_holders.held(asker)
  local pid = if held ~= nil then holders.holder_of(path, held) else nil end
  if pid ~= nil then
    into.troubles[#into.troubles + 1] = path .. ": the running process " .. tostring(pid) .. " uses it, so it stays"
    return false
  end
  local lock, lock_why = rebuild_lock.claim(path)
  if lock == nil then
    if there(path) then
      into.troubles[#into.troubles + 1] =
        if lock_why == "" then path .. ": another cosmic run uses it, so it stays" else lock_why end
    end
    return not there(path)
  end
  local _held <close> = lock
  local gate = build_paths.gate(parent, "exclusive")
  if gate == nil then
    into.troubles[#into.troubles + 1] = path .. ": the lock on " .. parent ..
      " that runs record their use under cannot be had, so it stays"
    return false
  end
  local moved = false
  if use_of(path) ~= use then
    into.troubles[#into.troubles + 1] = path .. ": another cosmic run began to use it, so it stays"
  else
    moved = set_aside(path, into)
  end
  local _, _ = sys.close(gate)
  return moved
end

--- Removes each entry in `places` (from [`cache_places.list`] for `root`) in turn. A place whose rule keeps it is
--- recorded as a trouble.
function cache_places.clean(places: {Place}, root: string, environment?: {string:string}): Removal
  local variables = environment or Env.all()
  local into: Removal = { removed = {}, troubles = {} }
  local aside: mut {string} = {}
  local asker = host_holders.asker()
  for _, place in ipairs(places) do
    if place.rule == "kept" then
      into.troubles[#into.troubles + 1] = place.path .. ": " .. place.why
    elseif place.name == "trees" then
      local own, _ = build_paths.optional(root, variables)
      for _, path in ipairs(trees(place.path, own)) do
        local why = claimed(path, root, variables, "")
        if why ~= "" then
          into.troubles[#into.troubles + 1] = path .. ": " .. why
        elseif set_tree_aside(path, place.uses[path] or "", asker, into) then
          aside[#aside + 1] = path
        end
      end
    elseif if place.name == "tree" then set_tree_aside(place.path, place.uses[place.path] or "", asker, into) else
        set_aside(place.path, into) end then
      aside[#aside + 1] = place.path
    end
  end
  for _, path in ipairs(aside) do
    if sweep(path, into) then into.removed[#into.removed + 1] = path end
  end
  return into
end

--- Returns the place names that `clean` accepts, whether or not each place exists.
function cache_places.names(): {string}
  local out: mut {string} = { "tree", "trees" }
  for _, one in ipairs(shared) do
    out[#out + 1] = one.name
  end
  return out
end

--- Returns every cache name that a cosmic module may pass to [`Fs.cache_dir`].
function cache_places.known(): {string}
  local out: mut {string} = { "trees" }
  for _, one in ipairs(shared) do
    out[#out + 1] = one.name
  end
  for _, one in ipairs(kept) do
    out[#out + 1] = one.name
  end
  return out
end

return cache_places
