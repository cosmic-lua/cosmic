--- The stamp `cosmic build --stamp` writes into each program's database
--- (doc/decisions/0003-build-stamp.md): the commit the project's files
--- were built from, as cosmic names a release, read from git through
--- [`cosmic.git`] with no git binary. [`Store.stamp`] reads it back.

local Fs = require("cosmic.fs")
local Time = require("cosmic.time")

local record commit_stamp
  --- The key of the program database's `meta` row that holds the stamp.
  KEY: string
end

commit_stamp.KEY = "commit_stamp"

--- `YYYYMMDD-<commit>`: how cosmic names a release, the UTC day of the committer date, `seconds` after the epoch, then
--- the commit.
local function named(commit: string, seconds: integer): string
  return Time.format_date(seconds * 1000000000):gsub("-", "") .. "-" .. commit
end

--- Whether the worktree path `path` (from the top, `/` between parts; a
--- nested repository ends in `/`) is under `prefix`, the project root
--- relative to the top: "." holds every path.
local function under(path: string, prefix: string): boolean
  if prefix == "." then return true end
  return path == prefix or path:sub(1, #prefix + 1) == prefix .. "/"
end

--- The stamp of the project at `root`, leaving out what is under `out`
--- (an absolute path, `cosmic build --out`), where earlier builds wrote: `YYYYMMDD-<commit>`, the UTC day of
--- HEAD's committer date and HEAD's full commit, with `+modified` after
--- where the files under `root` may not be that commit's -- a change git
--- status shows under it, staged, unstaged, unmerged, untracked, or one
--- cosmic.git cannot tell (`filtered`). The build reads the tree from disk,
--- so an untracked file under `root` can be built; a change elsewhere in
--- the repository is not one of the project's. An ignored file is not
--- looked at: one the build reads is not named by the stamp. Nil and why where there is
--- no repository, no commit, or git cannot be read: `--stamp` then fails
--- the build rather than write a program that names no version.
--- Like `git status`, the read may refresh the stat data in the index.
function commit_stamp.read(root: string, out?: string): string?, string
  local Git = require("cosmic.git")
  local function refused(why: string): string?, string
    return nil, "--stamp names the commit the files are built from, and " .. why .. "; build without --stamp"
  end
  -- Plain: a git hook sets GIT_DIR, and with it the worktree would be `root`, not the repository's top, so every
  -- file of a project below the top would read as deleted.
  local repo, open_trouble = Git.open(root, true)
  if repo == nil then
    return refused(root .. " is in no git checkout (" .. tostring(open_trouble) .. ")")
  end
  local head, head_trouble = repo:head()
  if head == nil then return refused("HEAD cannot be read: " .. tostring(head_trouble)) end
  if head == false then
    return refused("the repository at " .. repo.worktree .. " has no commit yet")
  end
  local commit, commit_trouble = repo:commit_info(head)
  if commit == nil then
    return refused("HEAD's commit cannot be read: " .. tostring(commit_trouble))
  end
  local status, status_trouble = repo:status()
  if status == nil then
    return refused("git status cannot be read: " .. tostring(status_trouble))
  end
  local top, top_trouble = Fs.absolute(repo.worktree)
  if top == nil then return refused(tostring(top_trouble)) end
  local here, here_trouble = Fs.absolute(root)
  if here == nil then return refused(tostring(here_trouble)) end
  local prefix, prefix_trouble = Fs.relative(here, top)
  if prefix == nil then
    return refused(root .. " is not in the worktree " .. top .. " (" .. tostring(prefix_trouble) .. ")")
  end
  local written: string? = nil
  if out ~= nil then
    local out_path, _ = Fs.absolute(out)
    if out_path ~= nil then
      local relative, _ = Fs.relative(out_path, top)
      written = relative
    end
  end
  --- Whether `path` (from the top) is the project's: under `root`, and not where a build wrote.
  local function counts(path: string): boolean
    return under(path, prefix) and not (written ~= nil and under(path, written))
  end
  local modified = false
  for _, changes in ipairs({ status.staged, status.unstaged }) do
    for _, change in ipairs(changes) do
      if counts(change.path) then modified = true end
    end
  end
  for _, paths in ipairs({ status.unmerged, status.untracked, status.filtered }) do
    for _, path in ipairs(paths) do
      if counts(path) then modified = true end
    end
  end
  return named(head, commit.committer.time) .. (if modified then "+modified" else "" end), ""
end

--- `YYYYMMDD-<commit>` of the commit the checkout at `root` is at, whatever its files hold: it takes no `status`,
--- which reads every tracked file. Nil where git cannot say.
function commit_stamp.head(root: string): string?
  local repo, _ = require("cosmic.git").open(root, true)
  if repo == nil then return nil end
  local head, _ = repo:head()
  if head == nil or head == false then return nil end
  local commit, _ = repo:commit_info(head)
  if commit == nil then return nil end
  return named(head, commit.committer.time)
end

return commit_stamp
