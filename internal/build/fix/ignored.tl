--- Determines which paths in a tree `cosmic fix` skips when reading Markdown: paths ignored by the tree's own
--- `.gitignore` files and anything under `node_modules/`. Only `fix` uses this. The build, the link index and the
--- projection never do, so what they hold does not depend on git, on a user's excludes or on what the tree ignores.
---
--- The result is the same on every host. [`cosmic.git`] reads only the tree's own `.gitignore` files without running
--- git, so it does not read the user's global excludes (`core.excludesFile`), `.git/info/exclude`, or global or
--- system git configuration. If the root is not in a repository, or is in a repository that [`cosmic.git`] refuses or
--- cannot read, only `node_modules/` is skipped; in the second case, [`ignored.of`] calls `say` once. A project below
--- the repository root is read with the `.gitignore` files above it.

local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local sys = require("cosmic.sys")

local record ignored
  --- Returns a single string describing what [`ignored.of`] reads from `root`: the paths it skips, or why it could
  --- not read them. Two runs with the same string skip the same paths, so a tree verdict keys on it
  --- ([`internal.build.fix.verdict`]).
  answer: function(root: string): string
end

--- Returns the untracked, ignored files and directories under `root`, keyed by their paths relative to `root`
--- (directories are listed whole). Returns nil, nil if they cannot be read.
local function listed(root: string, say?: function(string)): {string: boolean}?, {string: boolean}?
  -- `plain`: no GIT_DIR or GIT_WORK_TREE of a hook may name another repository.
  local opened, why = Git.open(root, { plain = true })
  local function unread(trouble: any): {string: boolean}?, {string: boolean}?
    if say ~= nil and trouble ~= nil then
      say("the ignored paths of " .. root .. " cannot be read (" .. tostring(trouble) ..
          "), so only node_modules/ is left alone")
    end
    return nil, nil
  end
  if opened == nil then
    -- A missing repository is not an error: the project is not under git.
    if why.errno == sys.ENOENT then return nil, nil end
    return unread(why)
  end
  local all, trouble = opened:ignored()
  if all == nil then return unread(trouble) end
  -- The paths come from the top of the worktree, and the project may lie below it.
  local absolute, _ = Fs.absolute(root)
  local below, _ = Fs.relative(absolute or root, opened.worktree)
  local prefix = if below == nil or below == "." or below == "" then "" else below .. "/" end
  local paths: mut {string} = {}
  for _, path in ipairs(all) do
    if path:sub(1, #prefix) == prefix then paths[#paths + 1] = path:sub(#prefix + 1) end
  end
  local files: mut {string: boolean} = {}
  local directories: mut {string: boolean} = {}
  for _, path in ipairs(paths) do
    if path:sub(-1) == "/" then
      directories[path:sub(1, -2)] = true
    else
      files[path] = true
    end
  end
  return files, directories
end

function ignored.answer(root: string): string
  local said: mut {string} = {}
  local files, directories = listed(root, function(line: string)
    said[#said + 1] = line
  end)
  if files == nil or directories == nil then
    return "unread\0" .. table.concat(said, "\0")
  end
  local out: mut {string} = {}
  for path in pairs(files) do
    out[#out + 1] = "f " .. path
  end
  for path in pairs(directories) do
    out[#out + 1] = "d " .. path
  end
  table.sort(out)
  return table.concat(out, "\0")
end

--- Returns a function that reports whether a path relative to `root` is skipped. The tree is read once, on the first
--- lookup.
function ignored.of(root: string, say?: function(string)): function(string): boolean
  local files: {string: boolean}? = nil
  local directories: {string: boolean}? = nil
  local asked = false
  return function(path: string): boolean
    if ("/" .. path .. "/"):find("/node_modules/", 1, true) ~= nil then return true end
    if not asked then
      asked = true
      files, directories = listed(root, say)
    end
    local known, whole = files, directories
    if known == nil or whole == nil then return false end
    if known[path] == true or whole[path] == true then return true end
    local at = 0
    while true do
      at = path:find("/", at + 1, true) or 0
      if at == 0 then return false end
      if whole[path:sub(1, at - 1)] == true then return true end
    end
  end
end

return ignored
