--- The stamp `cosmic build --stamp` writes into each program's database
--- (doc/decisions/0003-build-stamp.md): the commit the project's files
--- were built from, as cosmic names a release, read from git through
--- [`cosmic.git`] with no git binary. [`Store.stamp`] reads it back.

local Codec = require("cosmic.codec")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local type GitModule = require("cosmic.git")
local Hash = require("cosmic.hash")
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

--- The name git gives a file, or a link to it, that holds `data`; "" for bytes made to collide ([`Hash.sha1dc`]).
local function blob_name(data: string): string
  local digest, _ = Hash.sha1dc("blob " .. tostring(#data) .. "\0", data)
  return if digest ~= nil then Codec.hex(digest) else "" end
end

--- Puts in `into` the files of `commit` of `repo`, `prefix` before each path, and those of each submodule's commit that
--- its own checkout can read: the files of one that is not checked out are then no commit's.
local function put_files(repo: GitModule.Repo, commit: string, prefix: string,
                         into: mut {string:string}): (true) | (nil, Failure)
  local Git = require("cosmic.git")
  local files, trouble = repo:files(commit)
  if files == nil then return nil, trouble end
  for path, e in pairs(files) do
    into[prefix .. path] = e.oid
    if e.mode == "160000" then
      local place = repo.worktree .. "/" .. path
      local nested, _ = Git.open(place, true)
      -- The repository around it answers for a directory that has none of its own.
      if nested ~= nil then
        local here, _ = Fs.absolute(place)
        local top, _ = Fs.absolute(nested.worktree)
        if here ~= nil and here == top then
          local _, _ = put_files(nested, e.oid, prefix .. path .. "/", into)
        end
      end
    end
  end
  return true
end

--- Whether a read of `path`, from the repository's top `top`, gives bytes that `files` (names by path) has there. Each
--- link on the way must be one that `files` has too. One to an absolute path is not followed: what it leads to
--- depends on where the checkout is.
local function reads_committed(top: string, path: string, files: {string:string}): boolean
  local at, rest = "", path
  local links = 0
  while rest ~= "" do
    local part, after = rest:match("^([^/]*)/*(.*)$")
    rest = after or ""
    if part == ".." then
      if at == "" then return false end
      at = at:match("^(.*)/[^/]*$") or ""
    elseif part ~= nil and part ~= "" and part ~= "." then
      local place = if at == "" then part else at .. "/" .. part end
      local target, _ = Fs.readlink(top .. "/" .. place)
      if target == nil then
        at = place
      else
        links = links + 1
        if files[place] ~= blob_name(target) or target:sub(1, 1) == "/" or links > 40 then
          return false
        end
        rest = target .. "/" .. rest
      end
    end
  end
  local data, _ = Fs.read(top .. "/" .. at)
  return data ~= nil and files[at] == blob_name(data)
end

--- Whether each file the build of the project at `root` (a real path) reads holds what `files` has for it. `named`
--- gives the path from the repository's top `top` of one from `root`. The walk is the build's
--- ([`internal.build.work`]).
local function reads_only_committed(root: string, top: string, files: {string:string},
                                    named: function(string): string): (boolean) | (nil, Failure)
  local walked, trouble = Fs.walk(root, { follow = true, skip = function(entry: string, name: string, kind: string): boolean
    if identity.skip_input(entry, name) then return true end
    if kind ~= "link" then return false end
    -- To the root, a loop; to a directory above it, which the build refuses.
    local to, _ = Fs.absolute(root .. "/" .. entry)
    return to ~= nil and (to == "/" or under(root, to))
  end })
  if walked == nil then return nil, trouble end
  for _, entry in ipairs(walked) do
    if identity.is_input(entry, false) and not reads_committed(top, named(entry), files) then
      return false
    end
  end
  return true
end

--- The stamp of the project at `root`: `YYYYMMDD-<commit>`, the UTC day of
--- HEAD's committer date and HEAD's full commit, with `+modified` after
--- where the files under `root` may not be that commit's. Two things say so:
--- a change git status shows under `root` (staged, unstaged, unmerged,
--- untracked, or one cosmic.git cannot tell, `filtered`), and a file the
--- build reads whose bytes are not the commit's, whatever git says of it:
--- one git ignores, one `git update-index` told it to pass over, one a
--- checkout wrote with other line ends, one of a submodule, one a link
--- leads to. An ignored file the build does not read, a log, does not
--- count, nor does what earlier builds wrote under `out` (an absolute
--- path, `cosmic build --out`), nor a change elsewhere in the repository.
--- Nil and why where there is no repository, no commit, or git cannot be
--- read: `--stamp` then fails the build rather than write a program that
--- names no version. Like `git status`, the read may refresh the stat data
--- in the index.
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
  --- Whether a change to `path` (from the top) is the project's: under `root`, and where earlier builds wrote only
  --- to a file the build reads.
  local function counts(path: string): boolean
    if not under(path, prefix) then return false end
    if written == nil or not under(path, written) then return true end
    return identity.is_input(if prefix == "." then path else path:sub(#prefix + 2) end, false)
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
  if not modified then
    local files: mut {string:string} = {}
    local listed, list_trouble = put_files(repo, head, "", files)
    if listed == nil then
      return refused("HEAD's files cannot be read: " .. tostring(list_trouble))
    end
    local same, trouble = reads_only_committed(here, top, files, function(entry: string): string
      return if prefix == "." then entry else prefix .. "/" .. entry end
    end)
    if same == nil then
      return refused("the project's files cannot be listed: " .. tostring(trouble))
    end
    modified = not same
  end
  local day = Time.format_date(commit.committer.time * 1000000000):gsub("-", "")
  return day .. "-" .. head .. (if modified then "+modified" else "" end), ""
end

return commit_stamp
