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
local sys = require("cosmic.sys")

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

--- The name git gives a file, or a link to it, that holds `data`; "" for bytes made to collide ([`Hash.sha1dc`]).
local function blob_name(data: string): string
  local digest, _ = Hash.sha1dc("blob " .. tostring(#data) .. "\0", data)
  return if digest ~= nil then Codec.hex(digest) else "" end
end

--- Where a read of `path`, from the repository's top `top`, ends once every link on the way is followed, as a path from
--- the top. False where one is not a link that `files`, the commit's, has there, where it leaves the repository, or
--- where it is to an absolute path: what that leads to depends on where the checkout is.
local function place_of(top: string, path: string, files: {string:GitModule.TreeEntry}): string | false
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
        local e = files[place]
        if e == nil or e.oid ~= blob_name(target) or target:sub(1, 1) == "/" or links > 40 then
          return false
        end
        rest = target .. "/" .. rest
      end
    end
  end
  return at
end

--- Whether the build's walk comes to `entry` (from the project's root), where every directory above it is there.
local function walks_to(entry: string): boolean
  local stop = 0
  while true do
    local slash = entry:find("/", stop + 1, true)
    local part = if slash ~= nil then entry:sub(1, slash - 1) else entry end
    if identity.skip_input(part, part:sub(stop + 1)) then return false end
    if slash == nil then return true end
    stop = slash
  end
end

--- Whether the build of the project at `root` (a real path) reads the bytes that `files`, the commit's, has, and all
--- of them: each file it reads holds what the commit has for it, and none it would read is gone. `prefix` is `root`
--- from the repository's top `top`. The walk is the build's ([`internal.build.work`]). A submodule it walks into is
--- not the commit's: cosmic.git opens none that git made, so nothing here says what is in one.
local function reads_the_commit(root: string, top: string, prefix: string,
                                files: {string:GitModule.TreeEntry}): (boolean) | (nil, Failure)
  local function from_top(entry: string): string
    return if prefix == "." then entry else prefix .. "/" .. entry end
  end
  --- Whether the commit has at or under `place` (from the top), which the build reads as `entry` of the project ("" for
  --- the project itself), a submodule or an input that is not there.
  local function lacks(place: string, entry: string): boolean
    for path, e in pairs(files) do
      if under(path, place) then
        local rest = if place == "." then path else path:sub(#place + 2) end
        local read = if entry == "" then rest elseif rest == "" then entry else entry .. "/" .. rest end
        if e.mode == "160000" then
          if walks_to(read) then return true end
        elseif identity.is_input(read, false) and walks_to(read) then
          local _, _, errno = sys.lstat(top .. "/" .. path)
          if errno ~= nil then return true end
        end
      end
    end
    return false
  end
  if lacks(prefix, "") then return false end
  local links: mut {string} = {}
  local walked, trouble = Fs.walk(root, { follow = true, skip = function(entry: string, name: string, kind: string): boolean
    if identity.skip_input(entry, name) then return true end
    if kind ~= "link" then return false end
    -- To the root, a loop; to a directory above it, which the build refuses.
    local to, _ = Fs.absolute(root .. "/" .. entry)
    if to ~= nil and (to == "/" or under(root, to)) then return true end
    links[#links + 1] = entry
    return false
  end })
  if walked == nil then return nil, trouble end
  for _, entry in ipairs(walked) do
    if identity.is_input(entry, false) then
      local place = place_of(top, from_top(entry), files)
      local e = if place ~= false then files[place] else nil end
      if place == false or e == nil then return false end
      local data, _ = Fs.read(top .. "/" .. place)
      if data == nil or blob_name(data) ~= e.oid then return false end
    end
  end
  for _, entry in ipairs(links) do
    local st, _ = Fs.stat(root .. "/" .. entry)
    if st == nil or st.kind == "dir" then
      local place = place_of(top, from_top(entry), files)
      if place ~= false and lacks(if place == "" then "." else place end, entry) then
        return false
      end
    end
  end
  return true
end

--- The stamp of the project at `root`: `YYYYMMDD-<commit>`, the UTC day of
--- HEAD's committer date and HEAD's full commit, with `+modified` after
--- where the files under `root` may not be that commit's. Two things say so:
--- a change git status shows under `root` (staged, unstaged, unmerged,
--- untracked, or one cosmic.git cannot tell, `filtered`), and a file the
--- build reads whose bytes are not the commit's, or that is gone, whatever
--- git says of it: one git ignores, one `git update-index` or a sparse
--- checkout told it to pass over, one a checkout wrote with other line
--- ends, one a link leads to, any of a submodule. An ignored file the build does not read, a log, does not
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
    local files, files_trouble = repo:files(head)
    if files == nil then
      return refused("HEAD's files cannot be read: " .. tostring(files_trouble))
    end
    local same, trouble = reads_the_commit(here, top, prefix, files)
    if same == nil then
      return refused("the project's files cannot be listed: " .. tostring(trouble))
    end
    modified = not same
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
