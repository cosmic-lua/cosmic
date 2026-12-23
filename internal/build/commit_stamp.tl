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
--- the top. False after it where the way is not the commit's, and the path is where that shows: a link that `files`, the
--- commit's, does not have there, one that leaves the repository ("" then), or one to an absolute path, since what that
--- leads to depends on where the checkout is.
local function place_of(top: string, path: string, files: {string:GitModule.TreeEntry}): string, boolean
  local at, rest = "", path
  local links = 0
  while rest ~= "" do
    local part, after = rest:match("^([^/]*)/*(.*)$")
    rest = after or ""
    if part == ".." then
      if at == "" then return "", false end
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
          return place, false
        end
        rest = target .. "/" .. rest
      end
    end
  end
  return at, true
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

--- `files`, by path from `top` (a real path), with the files of the commit each submodule is recorded at in its place,
--- where it is checked out at that commit, and so for the submodules in it. Each is also given to `opened`, with its
--- path.
local function with_submodules(top: string, files: {string:GitModule.TreeEntry},
                               opened: function(repo: GitModule.Repo, at: string)): {string:GitModule.TreeEntry}
  local Git = require("cosmic.git")
  local waiting: mut {string} = {}
  for path, e in pairs(files) do
    if e.mode == "160000" then waiting[#waiting + 1] = path end
  end
  if #waiting == 0 then return files end
  local all: mut {string:GitModule.TreeEntry} = {}
  for path, e in pairs(files) do
    all[path] = e
  end
  while #waiting > 0 do
    local at = table.remove(waiting)!
    local repo, _ = Git.open(top .. "/" .. at, { plain = true })
    -- A submodule not checked out is an empty directory, from which the repository above is found.
    if repo ~= nil and Fs.absolute(repo.worktree) == top .. "/" .. at and repo:head() == all[at]!.oid then
      local inner, _ = repo:files(all[at]!.oid)
      if inner ~= nil then
        all[at] = nil
        for path, e in pairs(inner) do
          all[at .. "/" .. path] = e
          if e.mode == "160000" then waiting[#waiting + 1] = at .. "/" .. path end
        end
        opened(repo, at)
      end
    end
  end
  return all
end

--- Whether the build of the project at `root` (a real path) reads the bytes that `files`, the commit's, has, and all
--- of them: each file it reads holds what the commit has for it, and none it would read is gone. `prefix` is `root`
--- from the repository's top `top`. The walk is the build's ([`internal.build.work`]). `files` has the files of each
--- submodule ([`with_submodules`]); one it still has as a submodule is not checked out at the commit it records.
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
  local not_at_commit: mut {string} = {}
  for path, e in pairs(files) do
    if e.mode == "160000" then not_at_commit[#not_at_commit + 1] = path end
  end
  --- Whether `place` is, or is in, a submodule not checked out at its commit, so that nothing says what is there.
  local function unknown(place: string): boolean
    for _, path in ipairs(not_at_commit) do
      if under(place, path) then return true end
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
      local place, held = place_of(top, from_top(entry), files)
      local e = files[place]
      if not held or e == nil then return false end
      local data, _ = Fs.read(top .. "/" .. place)
      if data == nil or blob_name(data) ~= e.oid then return false end
    end
  end
  for _, entry in ipairs(links) do
    local st, _ = Fs.stat(root .. "/" .. entry)
    local no_file = st == nil or st.kind == "dir"
    -- A link that leads to a file was judged by its own name in the loop above. One into a submodule that is not at
    -- its commit may lead to a directory of inputs there.
    if no_file or #not_at_commit > 0 then
      local place, held = place_of(top, from_top(entry), files)
      if unknown(place) then return false end
      -- TODO: a link that is gone or whose way is not the commit's (one on it retargeted, gone, or out of the
      -- repository) may have led to an input that the walk no longer meets: compare with the same walk over the
      -- commit's files.
      if no_file and held and lacks(if place == "" then "." else place end, entry) then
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
--- ends, one a link leads to. A submodule's files are held in the same
--- way to the commit recorded for it. An ignored file the build does not
--- read, a log, does not count, nor does what earlier builds wrote under
--- `out` (an absolute path, `cosmic build -o`), nor a change elsewhere in
--- the repository.
--- Nil and why where there is no repository, no commit, or git cannot be
--- read: `--stamp` then fails the build rather than write a program that
--- names no version. Like `git status`, the read may refresh the stat data
--- in the index, and in that of a submodule under `root`.
function commit_stamp.read(root: string, out?: string): string?, string
  local Git = require("cosmic.git")
  local function refused(why: string): string?, string
    return nil, "--stamp names the commit the files are built from, and " .. why .. "; build without --stamp"
  end
  -- Plain: a git hook sets GIT_DIR, and with it the worktree would be `root`, not the repository's top, so every
  -- file of a project below the top would read as deleted.
  local repo, open_trouble = Git.open(root, { plain = true })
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
  --- Whether `st` shows a change that counts, in the repository at `at` from the top ("" for the top, else ending in
  --- `/`).
  local function changed(st: GitModule.Status, at: string): boolean
    for _, changes in ipairs({ st.staged, st.unstaged }) do
      for _, change in ipairs(changes) do
        if counts(at .. change.path) then return true end
      end
    end
    for _, paths in ipairs({ st.unmerged, st.untracked, st.filtered }) do
      for _, path in ipairs(paths) do
        if counts(at .. path) then return true end
      end
    end
    return false
  end
  local modified = changed(status, "")
  if not modified then
    local files, files_trouble = repo:files(head)
    if files == nil then
      return refused("HEAD's files cannot be read: " .. tostring(files_trouble))
    end
    local held = with_submodules(top, files, function(sub: GitModule.Repo, at: string)
      if under(at, prefix) then
        local st, _ = sub:status()
        if st == nil or changed(st, at .. "/") then modified = true end
      end
    end)
    if modified then return named(head, commit.committer.time) .. "+modified", "" end
    local same, trouble = reads_the_commit(here, top, prefix, held)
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
  local repo, _ = require("cosmic.git").open(root, { plain = true })
  if repo == nil then return nil end
  local head, _ = repo:head()
  if head == nil or head == false then return nil end
  local commit, _ = repo:commit_info(head)
  if commit == nil then return nil end
  return named(head, commit.committer.time)
end

return commit_stamp
