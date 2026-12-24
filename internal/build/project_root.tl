--- The root of the project that a directory is in, for a verb that is started below it.
---
--- A tree is established where its build directory ([`internal.build.paths`])
--- holds the projection, `cosmic.db`, and a working directory is in one
--- when that tree's last build also staged a file at or under it: a source
--- (`build.db`'s `files`), one of the tool's own (`tool`, which holds
--- lang/check/init.tl) or one whose links are checked (`linked`: the prose
--- of `doc/`). Nothing in the tree marks it: the climb asks
--- the resolver of each ancestor in turn. `build.db` alone is left by a
--- run that failed, in the wrong directory too, so it names no tree.
--- Any other directory is a root of its own: one made since that build,
--- which may be a new project, and one that holds only scripts. The
--- build reads those for TODOs (`scanned`), but it reads the files of a
--- nested checkout too, so that table says nothing here. The working
--- directory whose build directory holds a projection is the tree. Else the
--- tree is the nearest ancestor with a projection, if its last build staged
--- a file in the working directory; it is never the home directory or
--- anything above it; and where none does, the working directory is the
--- tree as before -- a first `cosmic test` starts a project where it is
--- run. `COSMIC_TREE=<dir>` names the root instead, `.` for the working
--- directory.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")
local narrow = require("internal.build.narrow")

local record project_root
  --- Whether a build wrote the projection of the project rooted at `dir`.
  --- A directory with no build directory to have one in -- one the base
  --- lies within, as an ancestor of COSMIC_BUILD_HOME does -- or whose
  --- build directory cannot be named is no tree.
  established: function(dir: string): boolean
  --- What `of` finds.
  record Found
    --- The tree's root where it is not the directory asked about, absolute; else nil.
    root?: string
    --- Why the environment is refused (`COSMIC_TREE` names no directory), or empty.
    refused: string
    --- Why a tree found was not used, or empty.
    note: string
  end
end

function project_root.established(dir: string): boolean
  local directory, _ = build_paths.optional(dir)
  if directory == nil then return false end
  local found, _ = Fs.status(build_paths.under(directory).projection)
  return found ~= nil and found.exists
end

--- Whether `root`'s last build staged a source, a file of the tool or one whose links are checked at `path` or under it,
--- `path` relative to `root`; nil and why when its `build.db` cannot be read, which settles nothing either way.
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

--- The nearest established ancestor of `dir`, absolute, where its last
--- build staged a file at or under `dir`; or nil: it staged none, or `dir` is at or above `home`,
--- or `dir` holds an established tree itself. The climb ends at `home`
--- and at the filesystem root, neither of which is a tree. A second
--- result says why when a tree was found but its database could not be
--- read, so `dir` is left a root of its own for that reason. `home` is the home directory,
--- resolved, or nil for none.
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

--- The root of the tree that the directory `from`, absolute, is in.
--- `home` is the home directory, or nil for none, where the climb ends.
--- `named` is what `COSMIC_TREE` holds, nil or "" for nothing: the root
--- to use instead, relative to `from`.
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
  -- The home directory as `from` is spelled: resolved, else as given
  -- less its trailing slashes.
  local resolved: string? = nil
  if home ~= nil and home ~= "" then
    local real, _ = Fs.absolute(home)
    resolved = real or narrow.lexical(home)
  end
  local root, note = above(from, resolved)
  return { root = root, refused = "", note = note }
end

return project_root
