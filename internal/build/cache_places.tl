--- Where cosmic keeps what it can make or fetch again, and how `cosmic cache clean` ([`cmd.cosmic.cache`]) removes it.
---
--- There are two kinds of place. A build directory ([`internal.build.paths`]) is one project's. A shared cache is a
--- directory of `$XDG_CACHE_HOME/cosmic` (`~/.cache/cosmic`) that every project uses, one of the names in `shared`.
---
--- A place is removed only when each of these holds:
---
--- - It has a name that cosmic gives, one in `shared` or a build directory's SHA-256 in the base the resolver
---   names, and it holds what cosmic keeps there and nothing else. The name alone proves nothing: a
---   program can keep its own files under it ([`Fs.cache_dir`] is public), and `$XDG_CACHE_HOME/cosmic` can be a
---   checkout with a `vendor/`.
--- - It is a directory of this user's, not a link. So is the directory it is in, which no one else can write, and
---   the one above lets no one else put another in its place.
--- - It holds no path that is someone's own: one that a variable names (`COSMIC_ZIG_CACHE`), the project, the
---   working directory, or a mounted file system.
--- - No other run holds the rebuild lock ([`internal.build.rebuild_lock`]) of a build directory
---   ([`cache_places.busy`]): a run that builds, tests or boots uses the shared caches too.
--- - Where it is a build directory, no run recorded a use of it since it was listed: such a run is about to work in it,
---   and may take no lock.
---
--- Every place is renamed aside before the first is removed, so a run that starts meanwhile finds all of a place or
--- none, and makes its own. A removal that was cut short leaves the renamed directory, which is listed and which the next one takes.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local narrow = require("internal.build.narrow")
local build_paths = require("internal.build.paths")
local rebuild_lock = require("internal.build.rebuild_lock")
local retire = require("internal.build.retire")
local host_holders = require("internal.build.host_holders")
local holders = require("internal.cosmic.holders")

local record cache_places
  --- What `clean` does with a place.
  enum Rule
    --- It goes unless the line names others.
    "removed"
    --- It goes only when the line names it.
    "named"
    --- It stays.
    "kept"
  end

  --- One place that is there.
  record Place
    --- The word that names it to `clean`.
    name: string
    path: string
    rule: Rule
    --- Why it stays, or goes only when named; "" for one that goes.
    why: string
    --- The files to say by themselves, each under `path`: a build directory's databases.
    files: {string}
    --- The record of use of each build directory of the place when it was listed ([`use_of`]), by its path.
    uses: {string:string}
  end

  --- What `list` found.
  record Found
    places: {Place}
    --- Why the project's build directory cannot be told (`COSMIC_BUILD_HOME` is not absolute, or others can write
    --- it), or "".
    trouble: string
  end

  --- What came of removing places.
  record Removal
    --- The directories removed.
    removed: mut {string}
    --- What stayed that was to go, a line each.
    troubles: mut {string}
  end
end

local type Found = cache_places.Found
local type Place = cache_places.Place
local type Removal = cache_places.Removal

--- A shared cache: its directory's name, the variable that moves it, and what cosmic keeps in it, as patterns of the
--- names of files and of directories. An entry that matches none, nor one of `passing`, tells that the directory is
--- another program's, or is one too.
local record Shared
  name: string
  variable?: string
  files: {string}
  dirs: {string}
end

--- The names of what a run keeps in any cache while it writes, of what a pass over it set aside to remove
--- ([`internal.build.retire`]), and the records of when a cache was last swept.
local passing <const>: {string} = {
  "^%.scratch", "%.writing%.%d", "^%.repair%-owner", "^%.stub%.", "^%.core%.", "^%.entry%-", "^%.cosmic%-",
  "^%.verified", "^%.retired$", "^%.swept$", "%.pruning%-%d+$",
}

--- What zig keeps in a cache directory, and what [`internal.build.zig`] adds.
local zig_dirs <const>: {string} = { "^[bchopz]$", "^tmp$", "^args$", "^cosmic%-vendor$" }

--- Every shared cache, by the module that writes it: [`internal.build.launcher`] (`cores`),
--- [`internal.build.shared_compiles`] and [`internal.build.check_memo`] (`build`),
--- [`internal.build.shared_verdicts`], [`internal.build.standalone`], [`cmd.cosmic.version`], internal/build/zig.tl,
--- [`internal.build.vendor`], [`internal.build.vendor_libs`], [`bin/cosmic-bootstrap`] and [`bin/cosmic`] (`outputs`).
--- A new one is added here, or to `kept`, which [`internal.build.tree_checks.readers`]' `cache_names` holds the tree to.
--- A database has SQLite's files and copies that were set aside beside it.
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
  -- Downloads, by the names vendor/*/PIN give them (internal/build/cache_places_test.tl holds this to them).
  { name = "vendor", dirs = { "^git%-%x+$" }, files = { "%.tar%.%w+$", "%.tgz$", "%.zip$", "^LICENSE$", "^LICENSE%-MIT$",
    "^certdata%.txt$", "^onecrl%.json$", "^onecrl%.chain$", "^CaseFolding%.txt$", "^DerivedGeneralCategory%.txt$",
    "^Scripts%.txt$", "^urltestdata%.json$" } },
  { name = "vendor-libs", files = { "^" .. ("%x"):rep(64) .. "%.tar%.zst$" }, dirs = { "^" .. ("%x"):rep(64) .. "$" } },
  { name = "bootstrap", files = { "^cosmic%-%x+$", "^entry%-%x+$" }, dirs = { "^outputs$" } },
}

--- The caches that `clean` leaves, each with why: no run makes again what they hold.
local kept: {{ name: string, why: string }} = {
  { name = "agent", why = "it holds the agent's home; `cosmic agent policy clear-home` empties it" },
  { name = "evals", why = "it holds the results of evals, which nothing makes again" },
}

--- What a directory set aside to be removed has after its name, before the process's id.
local ASIDE <const> = retire.ASIDE

--- Whether `name` is `base` set aside by a removal, this process's or one cut short.
local function is_aside(name: string, base: string): boolean
  return name:sub(1, #base + #ASIDE) == base .. ASIDE and name:find("^%d+$", #base + #ASIDE + 1) ~= nil
end

--- Whether there is anything at `path`, a link itself and not what it leads to.
local function there(path: string): boolean
  local st, _ = sys.lstat(path)
  return st ~= nil
end

--- Whether `path` names a build directory: a SHA-256 in lower-case hex, that holds a build's lock, record of use or
--- databases. `COSMIC_BUILD_HOME` may name a directory that holds other things too. One set `aside` was that, and its
--- removal may have taken those files first.
local function is_tree(path: string, aside: boolean): boolean
  local name = Fs.basename(path)
  if #name ~= 64 or name:find("^[0-9a-f]+$") == nil then return false end
  if aside then return true end
  local layout = build_paths.under(path)
  return there(layout.lock) or there(layout.used) or there(layout.working) or there(layout.projection)
end

--- What the absolute `path` is once every link in it is followed. The part that is not there is as it is written.
local function resolved(path: string): string
  local at, rest = narrow.lexical(path), ""
  while at ~= "/" do
    local real, _ = sys.realpath(at)
    if real ~= nil then return real .. rest end
    at, rest = Fs.dirname(at), "/" .. Fs.basename(at) .. rest
  end
  return narrow.lexical(path)
end

--- The base that build directories are in, as [`internal.build.paths`] finds it, and the one of a run with no
--- `COSMIC_BUILD_HOME`; each once, and only one that is there.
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

--- The build directories in `base`, each by its path, less `own`, and those a removal cut short left aside.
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

--- What tells one record of use of the build directory at `path` ([`internal.build.paths`]' `prepare` writes a new file
--- for each) from the next; "" where there is none.
local function use_of(path: string): string
  local st, _ = sys.lstat(build_paths.under(path).used)
  if st == nil then return "" end
  return ("%d %d %d"):format(st.ino, st.mtime, st.mtime_ns)
end

--- Whether a removal of `path` that was cut short left part of it aside.
local function has_aside(path: string): boolean
  local name = Fs.basename(path)
  local entries, _ = Fs.list(Fs.dirname(path))
  for _, entry in ipairs(entries or {}) do
    if is_aside(entry, name) then return true end
  end
  return false
end

--- Why the directory at `path` is not known to be the cache `one`, or "": it holds an entry that cosmic does not keep
--- there, or cannot be read.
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

--- The mount points of this process, from Linux's /proc; none elsewhere.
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

--- Why the place at `path` is not to be removed, or "": it is, or holds, a path that is someone's own. `own` is the
--- variable that may name `path` itself, "" for none.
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

--- Where the shared cache `one` is with no variable to move it. macOS keeps the cores of a user with no
--- `$XDG_CACHE_HOME` in `~/Library/Caches`, as [`internal.build.launcher`] does.
local function shared_path(one: Shared, environment: {string:string}): string?
  local home, xdg = environment["HOME"] or "", environment["XDG_CACHE_HOME"] or ""
  if one.name == "cores" and xdg:sub(1, 1) ~= "/" and home:sub(1, 1) == "/" then
    local host, _ = sys.uname()
    if host ~= nil and host.sysname == "Darwin" then
      return home .. "/Library/Caches/cosmic/cores"
    end
  end
  local named, _ = Fs.cache_dir(one.name, { environment = environment, make = false })
  return named
end

--- The launcher's cache of cores for a start where neither `$XDG_CACHE_HOME` nor `$HOME` is an absolute path, as
--- [`internal.build.launcher`] names it: in `$TMPDIR`, or in /tmp. Nil where that is no directory of this user's,
--- which the launcher would refuse, or where `$COSMIC_PORTABLE_CACHE` names it, which is listed as that.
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

--- The places that are there, for the project at `root`: its build directory, the shared caches, then what `clean`
--- leaves unless told. `environment` is this process's own where nil.
function cache_places.list(root: string, environment?: {string:string}): Found
  local variables = environment or Env.all()
  local out: mut {Place} = {}
  local own, trouble = build_paths.optional(root, variables)
  if own ~= nil and (there(own) or has_aside(own)) then
    local layout = build_paths.under(own)
    local files: mut {string} = {}
    for _, path in ipairs({ layout.working, layout.projection, layout.carried, layout.docs_check, layout.translate_check,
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

--- The bytes of the files at `path`, a directory's whole tree or one file; a link is not followed.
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

--- The bytes `place` holds, with what a removal cut short left of it. `trees` counts the other projects' build
--- directories alone, not the `own` one.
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

--- Why nothing is to be removed now, a line for each build directory: another run holds its rebuild lock, or that
--- cannot be told. They are those of the base `COSMIC_BUILD_HOME` names and those of the user's cache. One with no
--- lock file has had no run.
function cache_places.busy(environment?: {string:string}): {string}
  local out: mut {string} = {}
  for _, base in ipairs(bases(environment or Env.all())) do
    for _, path in ipairs(trees(base)) do
      if there(build_paths.under(path).lock) then
        local held, why = rebuild_lock.held_elsewhere(path)
        if held == nil then
          out[#out + 1] = path .. ": whether another cosmic run uses it cannot be told: " .. why
        elseif held then
          out[#out + 1] = path .. ": another cosmic run uses it"
        end
      end
    end
  end
  return out
end

--- Why nothing in the directory `parent` is to be removed, or "": it is a link or no directory, it is another user's,
--- another user can write it, or one can put another directory in its place.
local function unsafe_parent(parent: string): string
  local st, trouble = sys.lstat(parent)
  if st == nil then return parent .. ": " .. trouble end
  if st.kind ~= "dir" then
    return parent .. ": it is a link or no directory, so what is in it stays"
  end
  local me = sys.getuid()
  if st.uid ~= me then return parent .. ": another user owns it, so what is in it stays" end
  if (st.mode & 0x12) ~= 0 then
    return parent .. ": other users can write it, so what is in it stays"
  end
  local above, above_trouble = sys.stat(Fs.dirname(parent))
  if above == nil then return Fs.dirname(parent) .. ": " .. above_trouble end
  -- In a sticky directory (0x200) no one else can rename or remove this user's.
  if (above.uid ~= me and above.uid ~= 0) or ((above.mode & 0x12) ~= 0 and (above.mode & 0x200) == 0) then
    return Fs.dirname(parent) .. ": other users can write it, so what is in " .. parent .. " stays (`chmod go-w` it)"
  end
  return ""
end

--- Why the entry at `path` is not one to remove, or "": it is a link or no directory, or another user's.
local function unsafe(path: string): string
  local st, trouble = sys.lstat(path)
  if st == nil then return path .. ": " .. trouble end
  if st.kind ~= "dir" then return path .. ": it is not a directory, so it stays" end
  if st.uid ~= sys.getuid() then return path .. ": another user owns it, so it stays" end
  return ""
end

--- Removes what a removal of `path` set aside, this one's or one cut short. Whether there was any and all of it
--- went; what stayed goes to `into`.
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

--- Renames the directory at `path` aside. Whether what is aside now is to be swept; why not goes to `into`. One that
--- is already gone, as another `clean` may have it, is no trouble.
local function set_aside(path: string, into: Removal): boolean
  local why = unsafe_parent(Fs.dirname(path))
  if why == "" and there(path) then why = unsafe(path) end
  if why == "" and there(path) then
    -- A free name: a process of the same id, in another container, may have left one.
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

--- Renames the build directory at `path` aside under its rebuild lock, as [`set_aside`] does. One that a live process
--- is seen to run from or have open stays; the caller asked for the removal, so one of which that cannot be told goes.
--- One whose record of use is no longer `use`, what it was when listed, stays too. That is read under the lock a run
--- records its use under ([`internal.build.paths`]' `gate`), so a run that records it later finds the directory gone and
--- makes a new one. One that recorded it before the listing and waits for the rebuild lock makes a new one once the wait
--- ends ([`rebuild_lock.take`]). One that recorded it before and takes no lock has had the directory open since before
--- it did ([`internal.build.paths`]' `enter`) and keeps it so until it enters another or ends
--- ([`internal.build.work`]' `open`), so it is among the live processes, which are asked for after the listing.
local function set_tree_aside(path: string, use: string, asker: host_holders.Asker, into: Removal): boolean
  local parent = Fs.dirname(path)
  local why = unsafe_parent(parent)
  local present = there(path)
  if why == "" and present then why = unsafe(path) end
  if why ~= "" then
    into.troubles[#into.troubles + 1] = why
    return false
  end
  -- Only what an earlier removal left has no lock to take.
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

--- Removes `places`, of [`cache_places.list`] for `root`, in turn. One that its rule keeps is a trouble.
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

--- The words `clean` takes, whether or not the place is there.
function cache_places.names(): {string}
  local out: mut {string} = { "tree", "trees" }
  for _, one in ipairs(shared) do
    out[#out + 1] = one.name
  end
  return out
end

--- Every name that a module of cosmic may give [`Fs.cache_dir`].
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
