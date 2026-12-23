--- `cosmic cache clean` removes cosmic's own directories and nothing beside them. Every path here is under the
--- test's own directory: the environment given names the caches.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")
local cache_places = require("internal.build.cache_places")
local support = require("internal.build.test_support_fixture")
local Test = require("cosmic.test")

--- The PINs, whose downloads bin/vendor caches.
Test.policy{ grants = { { path = "vendor/", letters = "r" } } }

--- A cache directory with a project, and the environment that names it.
local record World
  root: string
  --- `$XDG_CACHE_HOME/cosmic`.
  cosmic: string
  --- The project's build directory.
  own: string
  environment: mut {string:string}
end

local function exists(path: string): boolean
  local st, _ = sys.lstat(path)
  return st ~= nil
end

--- A directory at `path` with one file, `keep`, in it.
local function filled(path: string)
  assert(Fs.mkdirs(path))
  assert(Fs.write(path .. "/keep", "kept"))
end

--- A shared cache named `name` in `w`, with a file that cosmic keeps in one by that name.
local function cached(w: World, name: string)
  local holds: {string:string} = {
    cores = "core-1-1-10-" .. ("a"):rep(64), build = "cache.db", verdicts = "verdicts.db",
    standalone = ("a"):rep(64) .. ".lua", version = "digests", zig = "0.17.1-x86_64-linux-3581863e3cbcfd0f/zig",
    ["zig-global"] = "h/x", ["zig-project"] = "z/x", vendor = "lua-5.5.0.tar.gz", ["vendor-libs"] = ("a"):rep(64) .. ".tar.zst",
    bootstrap = "cosmic-" .. ("a"):rep(64),
  }
  local path = w.cosmic .. "/" .. name .. "/" .. assert(holds[name], "a new shared cache needs a file here: " .. name)
  assert(Fs.mkdirs(Fs.dirname(path)))
  assert(Fs.write(path, "made"))
end

--- A build directory of the project at `root`, with a build's files in it.
local function built(root: string, environment: {string:string}): string
  assert(Fs.mkdirs(root))
  local directory = assert(build_paths.directory(root, environment))
  assert(Fs.mkdirs(directory .. "/bin"))
  assert(Fs.write(directory .. "/build.db", "x"))
  return directory
end

local function world(tmp: string): World
  local real = assert(sys.realpath(tmp))
  local environment: mut {string:string} = { XDG_CACHE_HOME = real .. "/xdg", HOME = real .. "/home",
    TMPDIR = real .. "/temp" }
  assert(Fs.mkdirs(real .. "/project"))
  return { root = real .. "/project", cosmic = real .. "/xdg/cosmic", environment = environment,
    own = built(real .. "/project", environment) }
end

--- The place named `name` of `w`, which is there.
local function place(w: World, name: string): cache_places.Place
  for _, one in ipairs(cache_places.list(w.root, w.environment).places) do
    if one.name == name then return one end
  end
  error("no place is named " .. name)
end

--- Removes every place that goes by default, as `cosmic cache clean` does; what was removed and what stayed.
local function clean(w: World): {string}, {string}
  local removed: mut {string} = {}
  local troubles: mut {string} = {}
  for _, one in ipairs(cache_places.list(w.root, w.environment).places) do
    if one.rule == "removed" then
      local did = cache_places.clean({ one }, w.root, w.environment)
      for _, path in ipairs(did.removed) do
        removed[#removed + 1] = path
      end
      for _, why in ipairs(did.troubles) do
        troubles[#troubles + 1] = why
      end
    end
  end
  return removed, troubles
end

local function test_clean_removes_cosmic_s_directories_and_nothing_beside_them(tmp: string)
  local w = world(tmp)
  for _, name in ipairs(cache_places.names()) do
    if name ~= "tree" and name ~= "trees" then cached(w, name) end
  end
  -- What is not cosmic's: another program's directory, one that is named nearly as a cache, one another tool set
  -- aside, a file, the agent's home, and everything outside cosmic's directory.
  local others: {string} = { "notes", "zig2", "build.old", "build.pruning-x", "agent" }
  for _, name in ipairs(others) do
    filled(w.cosmic .. "/" .. name)
  end
  assert(Fs.write(w.cosmic .. "/file", "kept"))
  filled(Fs.dirname(w.cosmic) .. "/zig")
  local other = built(w.root .. "/inner", w.environment)
  -- What an earlier removal left goes too.
  filled(w.cosmic .. "/zig.pruning-123")
  local removed, troubles = clean(w)
  assert(#troubles == 0, table.concat(troubles, "; "))
  assert(#removed == #cache_places.names() - 1, table.concat(removed, "\n"))
  for _, name in ipairs(cache_places.names()) do
    if name ~= "trees" then assert(not exists(w.cosmic .. "/" .. name), name .. " stayed") end
  end
  assert(not exists(w.own) and not exists(w.cosmic .. "/zig.pruning-123"))
  for _, name in ipairs(others) do
    assert(assert(Fs.read(w.cosmic .. "/" .. name .. "/keep")) == "kept", name)
  end
  assert(assert(Fs.read(w.cosmic .. "/file")) == "kept")
  assert(assert(Fs.read(Fs.dirname(w.cosmic) .. "/zig/keep")) == "kept")
  assert(exists(other .. "/build.db"), "another project's build directory went")
  assert(exists(w.root), "the project went")
end

--- `trees` removes the build directories of other projects, and nothing else in the base.
local function test_trees_removes_other_projects_build_directories_alone(tmp: string)
  local w = world(tmp)
  local base = tmp .. "/chosen"
  assert(Fs.mkdirs(base))
  w.environment["COSMIC_BUILD_HOME"] = assert(sys.realpath(base))
  local own = built(w.root, w.environment)
  local other = built(w.root .. "/inner", w.environment)
  filled(base .. "/" .. ("a"):rep(64))
  filled(base .. "/photos")
  local trees = place(w, "trees")
  assert(trees.rule == "named" and trees.path == Fs.dirname(own), trees.path)
  local did = cache_places.clean({ trees }, w.root, w.environment)
  assert(#did.troubles == 0 and #did.removed == 1 and did.removed[1] == other, table.concat(did.removed, "\n"))
  assert(not exists(other) and exists(own .. "/build.db"))
  assert(exists(base .. "/photos/keep") and exists(base .. "/" .. ("a"):rep(64) .. "/keep"))
end

--- A link that has a cache's name is not followed and not removed, and a link in a cache goes without what it
--- leads to.
local function test_links_are_not_followed(tmp: string)
  local w = world(tmp)
  local outside = assert(sys.realpath(tmp)) .. "/outside"
  filled(outside)
  assert(Fs.symlink(outside, w.cosmic .. "/zig"))
  assert(Fs.write(w.cosmic .. "/vendor", "a file"))
  cached(w, "zig-global")
  assert(Fs.symlink(outside, w.cosmic .. "/zig-global/h/link"))
  local removed, _ = clean(w)
  assert(#removed == 2 and not exists(w.cosmic .. "/zig-global"), table.concat(removed, "\n"))
  assert(exists(w.cosmic .. "/zig") and exists(w.cosmic .. "/vendor"))
  assert(assert(Fs.read(outside .. "/keep")) == "kept")
end

--- A link at a cache's name to a directory that looks like that cache stays, and so does the directory.
local function test_a_link_to_what_looks_like_a_cache_stays(tmp: string)
  local w = world(tmp)
  cached(w, "zig")
  local moved = assert(sys.realpath(tmp)) .. "/elsewhere"
  assert(Fs.rename(w.cosmic .. "/zig", moved))
  assert(Fs.symlink(moved, w.cosmic .. "/zig"))
  local did = cache_places.clean({ place(w, "zig") }, w.root, w.environment)
  assert(#did.removed == 0 and support.nth(did.troubles, 1):find("is not a directory, so it stays", 1, true) ~= nil)
  assert(exists(w.cosmic .. "/zig") and exists(moved .. "/0.17.1-x86_64-linux-3581863e3cbcfd0f/zig"))
end

--- Where the directory of the caches is itself a link, what it leads to is not taken for cosmic's.
local function test_a_link_above_the_caches_is_not_followed(tmp: string)
  local w = world(tmp)
  cached(w, "zig")
  local work = assert(sys.realpath(tmp)) .. "/work"
  assert(Fs.rename(w.cosmic, work))
  assert(Fs.symlink(work, w.cosmic))
  local did = cache_places.clean({ place(w, "zig") }, w.root, w.environment)
  assert(#did.removed == 0 and support.nth(did.troubles, 1):find("it is a link", 1, true) ~= nil)
  assert(exists(work .. "/zig"))
end

--- A directory with a cache's name that holds something else stays: `$XDG_CACHE_HOME/cosmic` may be a checkout.
local function test_a_directory_that_only_has_a_cache_s_name_stays(tmp: string)
  local w = world(tmp)
  assert(Fs.mkdirs(w.cosmic .. "/vendor/lua"))
  assert(Fs.write(w.cosmic .. "/vendor/lua/lapi.c", "source"))
  for _, name in ipairs({ "build", "verdicts", "zig", "zig-global", "standalone", "bootstrap", "cores", "vendor-libs", "version" }) do
    filled(w.cosmic .. "/" .. name)
  end
  local removed, troubles = clean(w)
  assert(#removed == 1 and removed[1] == w.own and #troubles == 0, table.concat(removed, "\n"))
  assert(exists(w.cosmic .. "/vendor/lua/lapi.c") and exists(w.cosmic .. "/build/keep"))
  local vendor = place(w, "vendor")
  assert(vendor.rule == "kept" and vendor.why:find("it holds lua, which cosmic does not keep there", 1, true) ~= nil, vendor.why)
end

--- A directory that others can write may hold anything under a cache's name, and so may one they can replace.
local function test_a_directory_others_can_write_is_left(tmp: string)
  local w = world(tmp)
  cached(w, "zig")
  local function refused()
    local did = cache_places.clean({ place(w, "zig") }, w.root, w.environment)
    assert(#did.removed == 0 and support.nth(did.troubles, 1):find("other users can write", 1, true) ~= nil)
    assert(exists(w.cosmic .. "/zig"))
  end
  for _, mode in ipairs({ 0x1ff, 0x1fd }) do -- 0777, 0775
    assert(sys.chmod(w.cosmic, mode))
    refused()
  end
  assert(sys.chmod(w.cosmic, 0x1c0))
  assert(sys.chmod(Fs.dirname(w.cosmic), 0x1ff))
  refused()
  -- Sticky, as /tmp is: no one else can replace this user's directory there.
  assert(sys.chmod(Fs.dirname(w.cosmic), 0x3ff))
  assert(#cache_places.clean({ place(w, "zig") }, w.root, w.environment).removed == 1)
end

--- What a removal that was cut short left is listed, and the next one takes it, though the cache is gone since.
local function test_what_a_removal_left_goes_with_the_next(tmp: string)
  local w = world(tmp)
  filled(w.cosmic .. "/zig.pruning-7")
  assert(Fs.rename(w.own, w.own .. ".pruning-" .. tostring(sys.getpid())))
  assert(cache_places.size(place(w, "zig"), w.root, w.environment) == 4)
  local removed, troubles = clean(w)
  assert(#removed == 2 and #troubles == 0, table.concat(troubles, "\n"))
  assert(not exists(w.cosmic .. "/zig.pruning-7") and not exists(w.own .. ".pruning-" .. tostring(sys.getpid())))
end

--- A removal that leaves something names it, and does not say that the cache went.
local function test_a_removal_that_leaves_something_is_not_called_removed(tmp: string)
  local w = world(tmp)
  cached(w, "zig")
  assert(Fs.write(w.cosmic .. "/zig.pruning-7", "a file"))
  local did = cache_places.clean({ place(w, "zig") }, w.root, w.environment)
  assert(#did.removed == 0 and support.nth(did.troubles, 1):find("zig.pruning-7: it is not a directory", 1, true) ~= nil)
  assert(exists(w.cosmic .. "/zig.pruning-7") and not exists(w.cosmic .. "/zig"))
end

--- A cache that holds a path a variable names, or that is the base of the build directories, stays whole.
local function test_a_cache_with_a_chosen_path_in_it_stays(tmp: string)
  local w = world(tmp)
  cached(w, "verdicts")
  cached(w, "build")
  w.environment["COSMIC_VERDICT_CACHE"] = w.cosmic .. "/verdicts/verdicts.db"
  w.environment["COSMIC_BUILD_HOME"] = w.cosmic .. "/build/"
  local removed, troubles = clean(w)
  assert(#removed == 0 and #troubles == 0, table.concat(removed, "\n"))
  assert(exists(w.cosmic .. "/verdicts/verdicts.db") and exists(w.cosmic .. "/build/cache.db"))
  assert(place(w, "build").why:find("$COSMIC_BUILD_HOME", 1, true) ~= nil)
end

--- So does a build directory with such a path in it, this project's and another's, and one that is another cache's.
local function test_a_build_directory_with_a_chosen_path_in_it_stays(tmp: string)
  local w = world(tmp)
  local other = built(w.root .. "/inner", w.environment)
  cached(w, "zig-global")
  filled(other .. "/zig-cache")
  filled(w.own .. "/mine")
  w.environment["COSMIC_ZIG_CACHE"] = other .. "/zig-cache"
  w.environment["COSMIC_VERDICT_CACHE"] = w.own .. "/mine/new.db"
  w.environment["COSMIC_BUILD_CACHE"] = w.cosmic .. "/zig-global"
  local removed, troubles = clean(w)
  assert(#removed == 0 and #troubles == 0, table.concat(removed, "\n"))
  local did = cache_places.clean({ place(w, "trees") }, w.root, w.environment)
  assert(#did.removed == 0 and support.nth(did.troubles, 1):find("$COSMIC_ZIG_CACHE names a path in it", 1, true) ~= nil)
  assert(exists(other .. "/zig-cache/keep") and exists(w.own .. "/mine/keep") and exists(w.cosmic .. "/zig-global/h/x"))
end

--- One entry that is not cosmic's keeps the cache it is in, whatever else is there.
local function test_a_cache_with_another_file_in_it_stays(tmp: string)
  local w = world(tmp)
  for _, name in ipairs({ "build", "vendor", "zig", "zig-global" }) do
    cached(w, name)
    assert(Fs.write(w.cosmic .. "/" .. name .. "/thesis.odt", "mine"))
  end
  local removed, _ = clean(w)
  assert(#removed == 1 and removed[1] == w.own, table.concat(removed, "\n"))
  assert(place(w, "build").why:find("it holds thesis.odt", 1, true) ~= nil)
end

--- What a run that was cut short leaves in a cache is known for cosmic's.
local function test_a_cache_with_an_unfinished_download_is_known(tmp: string)
  local w = world(tmp)
  for _, path in ipairs({ "bootstrap/.cosmic-ab12.77.part", "zig/.scratch.a1B2c3/owner", "vendor/.writing.12.1",
      "build/cache.db-wal", "build/cache.db.corrupt-12", "cores/.core.a1B2c3D4" }) do
    assert(Fs.mkdirs(Fs.dirname(w.cosmic .. "/" .. path)))
    assert(Fs.write(w.cosmic .. "/" .. path, "part"))
  end
  local removed, troubles = clean(w)
  assert(#removed == 6 and #troubles == 0, table.concat(removed, "\n"))
end

--- Every download that a vendor/*/PIN names is known for one.
local function test_every_vendored_download_is_known(tmp: string)
  local w = world(tmp)
  assert(Fs.mkdirs(w.cosmic .. "/vendor"))
  local count = 0
  for _, name in ipairs(assert(Fs.list("vendor"))) do
    local text, _ = Fs.read("vendor/" .. name .. "/PIN")
    if text ~= nil then
      local lines = "\n" .. text
      local file = if lines:find("\nfeed ", 1, true) ~= nil then lines:match("\nfile (%S+)") else lines:match("\nurl %S*/([^/%s]+)") end
      assert(Fs.write(w.cosmic .. "/vendor/" .. assert(file, name), "a download"))
      count = count + 1
    end
  end
  assert(count > 10 and place(w, "vendor").rule == "removed", place(w, "vendor").why)
end

--- The build directories of projects are listed from a directory that can have none itself.
local function test_trees_are_listed_from_above_the_cache(tmp: string)
  local w = world(tmp)
  local trees: cache_places.Place? = nil
  for _, one in ipairs(cache_places.list(assert(sys.realpath(tmp)), w.environment).places) do
    if one.name == "trees" then trees = one end
  end
  assert(trees ~= nil and trees.path == Fs.dirname(w.own))
  local did = cache_places.clean({ trees }, tmp, w.environment)
  assert(#did.removed == 1 and did.removed[1] == w.own, table.concat(did.troubles, "\n"))
end

--- What a cut-short removal of another project's build directory left goes, though its lock and databases went first.
local function test_what_a_removal_of_trees_left_goes(tmp: string)
  local w = world(tmp)
  local left = Fs.dirname(w.own) .. "/" .. ("b"):rep(64) .. ".pruning-5"
  filled(left .. "/bin")
  local did = cache_places.clean({ place(w, "trees") }, w.root, w.environment)
  assert(#did.removed == 1 and not exists(left), table.concat(did.troubles, "\n"))
end

--- A base that names no build directory is said, not passed over.
local function test_a_build_home_that_cannot_be_used_is_told(tmp: string)
  local w = world(tmp)
  w.environment["COSMIC_BUILD_HOME"] = "relative"
  local found = cache_places.list(w.root, w.environment)
  assert(found.trouble:find("is not an absolute path", 1, true) ~= nil, found.trouble)
  for _, one in ipairs(found.places) do
    assert(one.name ~= "tree" and one.name ~= "trees", one.path)
  end
end

--- A path a variable names is the user's: it is listed and stays.
local function test_a_path_a_variable_names_is_kept(tmp: string)
  local w = world(tmp)
  local chosen = assert(sys.realpath(tmp)) .. "/chosen"
  filled(chosen)
  w.environment["COSMIC_VERDICT_CACHE"] = chosen
  w.environment["COSMIC_BUILD_CACHE"] = "0"
  local kept = place(w, "$COSMIC_VERDICT_CACHE")
  assert(kept.rule == "kept" and kept.path == chosen)
  local did = cache_places.clean({ kept }, w.root, w.environment)
  assert(#did.removed == 0 and #did.troubles == 1)
  local _removed, troubles = clean(w)
  assert(#troubles == 0 and exists(chosen .. "/keep"))
end

--- A build directory another run holds the lock of is named as busy, and is not removed.
local function test_a_held_build_directory_is_busy_and_stays(tmp: string)
  local w = world(tmp)
  local other = built(w.root .. "/inner", w.environment)
  assert(#cache_places.busy(w.environment) == 0)
  -- A run in the user's cache is seen by one whose build directories are elsewhere.
  local home = assert(sys.realpath(tmp)) .. "/builds"
  assert(Fs.mkdirs(home))
  local elsewhere: mut {string:string} = { XDG_CACHE_HOME = w.environment["XDG_CACHE_HOME"]!, COSMIC_BUILD_HOME = home }
  local holding = assert(sys.open(other .. "/rebuild.lock", sys.O_RDWR | sys.O_CREAT, 0x1a4))
  assert(sys.flock(holding, "exclusive"))
  local busy = cache_places.busy(w.environment)
  assert(#busy == 1 and busy[1] == other .. ": another cosmic run uses it", table.concat(busy, "\n"))
  assert(cache_places.busy(elsewhere)[1] == busy[1])
  local did = cache_places.clean({ place(w, "trees") }, w.root, w.environment)
  assert(#did.removed == 0 and support.nth(did.troubles, 1):find("another cosmic run uses it", 1, true) ~= nil)
  assert(exists(other .. "/build.db"))
  assert(sys.close(holding))
  assert(#cache_places.busy(w.environment) == 0)
  assert(#cache_places.clean({ place(w, "trees") }, w.root, w.environment).removed == 1)
end

local function test_a_place_is_listed_with_its_size_and_databases(tmp: string)
  local w = world(tmp)
  cached(w, "zig")
  local names: mut {string} = {}
  for _, one in ipairs(cache_places.list(w.root, w.environment).places) do
    names[#names + 1] = one.name
  end
  assert(table.concat(names, " ") == "tree zig", table.concat(names, " "))
  local tree = place(w, "tree")
  assert(tree.path == w.own and #tree.files == 1 and tree.files[1] == w.own .. "/build.db")
  assert(cache_places.size(tree, w.root, w.environment) >= 1)
  assert(cache_places.size(place(w, "zig"), w.root, w.environment) == 4)
end

--- The launcher's cache of cores for a run with no `$HOME` is listed, in the temporary directory, and stays.
local function test_the_cores_in_the_temporary_directory_are_listed_and_stay(tmp: string)
  local w = world(tmp)
  local cores = assert(w.environment["TMPDIR"]) .. "/cosmic-cores-" .. tostring(sys.getuid())
  filled(cores)
  local found = place(w, "temp-cores")
  assert(found.path == cores and found.rule == "kept", found.path)
  local _, troubles = clean(w)
  assert(#troubles == 0 and exists(cores .. "/keep"))
  -- What the launcher would refuse is not cosmic's.
  assert(Fs.rename(cores, cores .. ".moved"))
  assert(Fs.symlink(cores .. ".moved", cores))
  for _, one in ipairs(cache_places.list(w.root, w.environment).places) do
    assert(one.name ~= "temp-cores", "a link was listed")
  end
end
