--- The stamp `cosmic build --stamp` writes into each program's database
--- (doc/decisions/0003-build-stamp.md): the commit the project's files
--- were built from, as cosmic names a release, read from git through
--- [`cosmic.git`] with no git binary. [`Store.stamp`] reads it back.

local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local type GitModule = require("cosmic.git")
local Time = require("cosmic.time")
local identity = require("internal.build.identity")

local record commit_stamp
  --- The key of the program database's `meta` row that holds the stamp.
  KEY: string
end

commit_stamp.KEY = "commit_stamp"

--- Whether the worktree path `path` (from the top, `/` between parts; a
--- nested repository ends in `/`) is under `prefix`, the project root
--- relative to the top: "." holds every path.
local function under(path: string, prefix: string): boolean
  if prefix == "." then return true end
  return path == prefix or path:sub(1, #prefix + 1) == prefix .. "/"
end

--- Whether what a read of `path` (from the repository's top `top`, `/` between parts) finds is the commit's: a file, or
--- a file of a submodule, that `files`, the commit's, names and `changed` does not. Each link on the way must be the
--- commit's too, and lead to a place in the repository.
local function from_commit(top: string, path: string, files: {string:GitModule.TreeEntry},
                           changed: {string:boolean}): boolean
  local at, rest = "", path
  local hops = 0
  while rest ~= "" do
    local part, after = rest:match("^([^/]*)/*(.*)$")
    rest = after or ""
    if part == ".." then
      if at == "" then return false end
      at = at:match("^(.*)/[^/]*$") or ""
    elseif part ~= nil and part ~= "" and part ~= "." then
      local next_one = if at == "" then part else at .. "/" .. part end
      local e = files[next_one]
      local target, _ = Fs.readlink(top .. "/" .. next_one)
      if e ~= nil and e.mode == "160000" then return changed[next_one] ~= true end
      if target ~= nil then
        hops = hops + 1
        if e == nil or e.mode ~= "120000" or changed[next_one] == true or target:sub(1, 1) == "/" or hops > 40 then
          return false
        end
        rest = target .. "/" .. rest
      else
        at = next_one
      end
    end
  end
  return files[at] ~= nil and changed[at] ~= true
end

--- Whether the build of the project at `root` reads a file that is not the commit's ([`from_commit`]), as one git
--- ignores is not, by whatever rule. `root` is a real path ([`Fs.absolute`]). `named` gives the path from the repository's top of one from `root`, and `out`
--- whether a build wrote there. The walk is the build's ([`internal.build.work`]).
local function builds_unnamed(root: string, files: {string:GitModule.TreeEntry}, named: function(string): string,
                              out: function(string): boolean,
                              is_commits: function(string): boolean): (boolean) | (nil, Failure)
  local walked, trouble = Fs.walk(root, { follow = true, skip = function(entry: string, name: string, kind: string): boolean
    local path = named(entry)
    if identity.skip_input(entry, name) or out(path) then return true end
    -- A submodule: its commit is what the commit names of it.
    local e = files[path]
    if e ~= nil and e.mode == "160000" then return true end
    if kind ~= "link" then return false end
    -- A link to a directory `root` is in: the build refuses it.
    local to, _ = Fs.absolute(root .. "/" .. entry)
    return to ~= nil and (to == "/" or under(root, to))
  end })
  if walked == nil then return nil, trouble end
  for _, entry in ipairs(walked) do
    if identity.is_input(entry, false) then
      local path = named(entry)
      local e = files[path]
      if (e == nil or e.mode == "120000") and not is_commits(path) then return true end
    end
  end
  return false
end

--- The stamp of the project at `root`, leaving out what is under `out`
--- (an absolute path, `cosmic build --out`), where earlier builds wrote: `YYYYMMDD-<commit>`, the UTC day of
--- HEAD's committer date and HEAD's full commit, with `+modified` after
--- where the files under `root` may not be that commit's -- a change git
--- status shows under it, staged, unstaged, unmerged, untracked, or one
--- cosmic.git cannot tell (`filtered`). The build reads the tree from disk,
--- so an untracked file under `root` can be built; a change elsewhere in
--- the repository is not one of the project's, unless a link under `root` leads the build to it. A file git ignores counts
--- where the build reads it (a source, a template, a static file, a guide):
--- a log or a cache does not. What git is told to say nothing of
--- (`update-index --assume-unchanged`, status.showUntrackedFiles) counts
--- all the same, since the build reads it. Nil and why where there is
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
  local changed: mut {string:boolean} = {}
  for _, changes in ipairs({ status.staged, status.unstaged }) do
    for _, change in ipairs(changes) do
      changed[change.path] = true
      if counts(change.path) then modified = true end
    end
  end
  for _, paths in ipairs({ status.unmerged, status.untracked, status.filtered }) do
    for _, path in ipairs(paths) do
      changed[path] = true
      if counts(path) then modified = true end
    end
  end
  if not modified then
    local files, files_trouble = repo:files(head)
    if files == nil then
      return refused("HEAD's files cannot be read: " .. tostring(files_trouble))
    end
    local read, read_trouble = builds_unnamed(here, files,
      function(entry: string): string
        return if prefix == "." then entry else prefix .. "/" .. entry end
      end,
      function(path: string): boolean return written ~= nil and under(path, written) end,
      function(path: string): boolean return from_commit(top, path, files, changed) end)
    if read == nil then
      return refused("the project's files cannot be listed: " .. tostring(read_trouble))
    end
    modified = read
  end
  local day = Time.format_date(commit.committer.time * 1000000000):gsub("-", "")
  return day .. "-" .. head .. (if modified then "+modified" else "" end), ""
end

return commit_stamp
