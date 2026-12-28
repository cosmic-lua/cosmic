--- Where cosmic keeps what it builds for a project: its build directory, which a project's tests name `o`
--- (`o/cosmic.db`, a grant of `o/...` in [`Test.policy`]). It lies outside the project's sources, under the absolute
--- base `COSMIC_BUILD_HOME` names, or `$XDG_CACHE_HOME/cosmic/trees` (`$HOME/.cache/cosmic/trees` without it). Each
--- project root gets its own directory: every link to a root names that root's directory, and no two roots share a
--- directory, under one base or not.
---
---     local location = assert(Project.directory("."))
---     assert(location.none == "", location.none)
---     local projection = location.directory .. "/cosmic.db"

local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")

local record Project
  --- Where [`Project.directory`] puts a project's build, or why there
  --- can be none here.
  record Location
    --- The absolute path of the build directory; "" where `none` says
    --- why there is none.
    directory: string
    --- Why this root has no build directory when no configuration is wrong: either there is no cache directory to put
    --- it in and COSMIC_BUILD_HOME is not set, or the build directory would be inside the root. "" when a build
    --- directory exists.
    none: string
  end
end

--- Returns `path` with its links resolved. If `path` does not exist yet, resolves its nearest existing ancestor and
--- appends the rest. A base that does not exist yet then names the same directory from every working directory and
--- through every link.
local function named(path: string): string?, string
  local found, trouble = sys.realpath(path)
  if found ~= nil then return found, "" end
  local _, stat_trouble, errno = sys.stat(path)
  if errno ~= sys.ENOENT then return nil, path .. ": " .. (stat_trouble or trouble) end
  local parent = Fs.dirname(path)
  if parent == path then return nil, path .. ": " .. trouble end
  local resolved, resolve_trouble = named(parent)
  if resolved == nil then return nil, resolve_trouble end
  local name = path:match("([^/]+)/*$") or ""
  if name == "." then return resolved, "" end
  if name == ".." then return Fs.dirname(resolved), "" end
  return (if resolved == "/" then "" else resolved end) .. "/" .. name, ""
end

--- Returns whether the directory at `path`, if it exists, is safe to hold builds: owned by this user and writable by
--- no one else, since a later run executes the tool kept there.
local function trusted(path: string): boolean, string
  local st, trouble, errno = sys.stat(path)
  if st == nil then
    if errno == sys.ENOENT then return true, "" end
    return false, path .. ": " .. trouble
  end
  if st.kind ~= "dir" then return false, path .. ": not a directory" end
  if st.uid ~= sys.getuid() then return false, path .. ": owned by another user" end
  if (st.mode & 0x12) ~= 0 then return false, path .. ": writable by its group or others" end
  return true, ""
end

--- Returns the build directory location for the project at `root` without creating it or its parent directories; the
--- directory may not exist yet. `environment` supplies the variables to read (`COSMIC_BUILD_HOME`, `XDG_CACHE_HOME`,
--- `HOME`), defaulting to the process environment. If there is no cache directory to put it in, or the build
--- directory would be inside `root`, `none` explains why. Returns nil and a Failure when there is a problem to fix:
--- `root` is not a directory, COSMIC_BUILD_HOME is set but not absolute, or the base or build directory is not this
--- user's alone.
function Project.directory(root: string, environment?: {string:string}):
    (Project.Location) | (nil, Failure)
  if root == "" then return nil, Failure.new("project root is empty") end
  local canonical, root_trouble, root_errno = sys.realpath(root)
  if canonical == nil then
    return nil, Failure.system(root_errno, nil, "project root " .. root .. ": " .. root_trouble)
  end
  local root_stat, root_stat_trouble, stat_errno = sys.stat(canonical)
  if root_stat == nil then
    return nil, Failure.system(stat_errno, nil, canonical .. ": " .. root_stat_trouble)
  end
  if root_stat.kind ~= "dir" then
    return nil, Failure.new(canonical .. ": the project root is not a directory")
  end
  local given: string
  if environment ~= nil then
    given = environment["COSMIC_BUILD_HOME"] or ""
  else
    given = Env.read("COSMIC_BUILD_HOME") or ""
  end
  local home: string
  local cache = given == ""
  if cache then
    local selected, home_trouble = Fs.cache_dir("trees",
      { environment = environment, make = false })
    if selected == nil then
      return { directory = "", none = "no build directory for " .. canonical .. ": " ..
          tostring(home_trouble) .. "; set COSMIC_BUILD_HOME to an absolute directory" }
    end
    home = selected
  elseif given:sub(1, 1) ~= "/" then
    return nil, Failure.new("COSMIC_BUILD_HOME=" .. given .. " is not an absolute path")
  else
    home = given
  end
  local where = if cache then "build directory base " else "COSMIC_BUILD_HOME " end
  local base, base_trouble = named(home)
  if base == nil then return nil, Failure.new(where .. base_trouble) end
  local valid, trust_trouble = trusted(base)
  if not valid then return nil, Failure.new(where .. trust_trouble) end
  local output = (base:gsub("/+$", "")) .. "/" .. Hash.hex_sha256(canonical)
  if Fs.within(output, canonical) then
    return { directory = "", none = "the build directory " .. output ..
        " is inside the project root " .. canonical ..
        "; set COSMIC_BUILD_HOME to a directory outside it" }
  end
  local output_valid, output_trouble = trusted(output)
  if not output_valid then return nil, Failure.new("build directory " .. output_trouble) end
  return { directory = output, none = "" }
end

return Project
