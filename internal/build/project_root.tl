--- Finds the root of the project containing a directory, for a verb started below it.
---
--- A tree is established if its build directory ([`internal.build.paths`]) holds the projection `cosmic.db`. A
--- working directory belongs to an established tree when that tree's last build also staged a file at or under it: a
--- source (`build.db`'s `files`), a tool file (`tool`, which holds lang/check/init.tl), or a file whose links are
--- checked (`linked`: the prose of `doc/`). Nothing in the tree marks it; the climb checks each ancestor through the
--- resolver in turn. `build.db` alone is left by a failed run, including in the wrong directory, so it does not
--- establish a tree.
---
--- Any other directory is a root of its own, including one created since that build (which may be a new project) and
--- one that holds only scripts. The build reads scripts for TODOs (`scanned`), but it also reads the files of a
--- nested checkout, so `scanned` is not used here.
---
--- If the working directory's build directory holds a projection, the working directory is the tree. Otherwise, the
--- tree is the nearest ancestor with a projection whose last build staged a file in the working directory; it is
--- never the home directory or anything above it. If no ancestor qualifies, the working directory is the tree, so a
--- first `cosmic test` starts a project where it is run. `COSMIC_TREE=<dir>` sets the root instead, with `.` for the
--- working directory.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")
local narrow = require("internal.build.narrow")

local record project_root
  --- Returns true if a build wrote the projection for the project rooted at `dir`. Returns false if `dir` has no
  --- build directory (such as a directory that contains the build base, like an ancestor of COSMIC_BUILD_HOME) or if
  --- its build directory cannot be named.
  established: function(dir: string): boolean
  --- What `of` finds.
  record Found
    --- Absolute path to the tree's root if it differs from the queried directory; otherwise nil.
    root?: string
    --- Reason the environment was refused (`COSMIC_TREE` is not a directory), or "".
    refused: string
    --- Reason a found tree was not used, or "".
    note: string
  end
end

function project_root.established(dir: string): boolean
  local directory, _ = build_paths.optional(dir)
  if directory == nil then return false end
  local found, _ = Fs.status(build_paths.under(directory).projection)
  return found ~= nil and found.exists
end

--- Returns true if `root`'s last build staged a source, a tool file, or a link-checked file at or under `path`
--- (relative to `root`). Returns nil and an error message if `build.db` cannot be read, which settles nothing either
--- way.
local function staged(root: string, path: string): boolean?, string
  local file = build_paths.resolve(root).working
  local db, open_trouble = Sqlite.open(file)
  if db == nil then return nil, tostring(open_trouble) end
  local rows, trouble = db:rows("SELECT 1 FROM (SELECT path FROM files UNION ALL " ..
      "SELECT path FROM tool UNION ALL SELECT path FROM linked) WHERE path = ?1 OR " ..
      "substr(path, 1, length(?2)) = ?2 LIMIT 1", { { text = path }, { text = path .. "/" } })
  local _, _ = db:close()
  if rows == nil then return nil, file .. ": " .. tostring(trouble) end
  return #rows > 0, ""
end

--- Returns the absolute path of the nearest established ancestor of `dir` whose last build staged a file at or under
--- `dir`. Returns nil if none staged a file there, if `dir` is at or above `home`, or if `dir` is an established tree
--- itself. The climb stops at `home` and at the filesystem root, neither of which is a tree. The second return value
--- gives the reason if a tree was found but its database could not be read, leaving `dir` as a root of its own.
--- `home` is the resolved home directory, or nil if unset.
local function above(dir: string, home: string?): string?, string
  if project_root.established(dir) then return nil, "" end
  local here = dir
  while true do
    local parent = Fs.dirname(here)
    if parent == here or parent == "/" or parent == home then return nil, "" end
    if project_root.established(parent) then
      local rest, _ = Fs.relative(dir, parent)
      if rest == nil then return nil, "" end
      local found, trouble = staged(parent, rest)
      if found == nil then
        return nil, "not using the tree at " .. parent .. ": " .. trouble
      end
      if found then return parent, "" end
      return nil, ""
    end
    here = parent
  end
end

--- Returns the root of the tree containing the absolute directory `from`. `home` is the home directory where the
--- climb stops, or nil if unset. `named` is the value of `COSMIC_TREE` (nil or "" if unset), naming the root to use
--- instead, relative to `from`.
function project_root.of(from: string, home: string?, named?: string): project_root.Found
  if named ~= nil and named ~= "" then
    local root = narrow.lexical(if named:sub(1, 1) == "/" then named else from .. "/" .. named end)
    local status, _ = Fs.status(root)
    if status == nil or not status.is_dir then
      return { refused = "COSMIC_TREE=" .. named .. " is not a directory", note = "" }
    end
    local there, _ = Fs.absolute(root)
    return { root = if there ~= from then root else nil end, refused = "", note = "" }
  end
  -- Resolve `home` to match `from`, or fall back to `home` without trailing slashes.
  local resolved: string? = nil
  if home ~= nil and home ~= "" then
    local real, _ = Fs.absolute(home)
    resolved = real or narrow.lexical(home)
  end
  local root, note = above(from, resolved)
  return { root = root, refused = "", note = note }
end

return project_root
