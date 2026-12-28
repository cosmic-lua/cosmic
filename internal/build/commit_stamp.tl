--- The stamp `cosmic build --stamp` writes into each program's database
--- (doc/decisions/0003-build-stamp.md): the commit the project's files
--- were built from, as cosmic names a release, read from git through
--- [`cosmic.git`] with no git binary. [`Store.stamp`] reads it back.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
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

--- Returns `YYYYMMDD-<commit>`, cosmic's release name format: the UTC date of the committer timestamp (`seconds`
--- after the epoch), followed by `commit`.
local function named(commit: string, seconds: integer): string
  return Time.format_date(seconds * 1000000000):gsub("-", "") .. "-" .. commit
end

--- Returns true if the worktree path `path` (from the top, `/` between parts; a nested repository ends in `/`) is
--- under `prefix`, the project root relative to the top. "." holds every path.
local function under(path: string, prefix: string): boolean
  if prefix == "." then return true end
  return path == prefix or path:sub(1, #prefix + 1) == prefix .. "/"
end

--- Returns the git object name for a file, or a link to it, holding `data`, or "" for bytes made to collide
--- ([`Hash.sha1dc`]).
local function blob_name(data: string): string
  local digest, _ = Hash.sha1dc("blob " .. tostring(#data) .. "\0", data)
  return if digest ~= nil then Codec.hex(digest) else "" end
end

--- How the way of a path, through the links on it, compares with the commit's.
local enum Way
  --- Each link on it is the commit's, and it stays in the repository.
  "held"
  --- Each link up to where the path leaves the repository is the commit's. A link to an absolute path leaves the
  --- repository, because its target depends on where the checkout is. A path that follows more than 40 links also
  --- leaves it.
  "left"
  --- It passes a link that the commit does not have there.
  "changed"
  --- It continues through a component that is not a directory there. Nothing is read by it.
  "nowhere"
end

--- Returns the resolved path from the repository's top ("" for the top itself) and its way after following every link
--- along `path`. `link_at` returns the target of a link at a path, nil if there is no link there, or false if the
--- commit does not have that link. `is_dir` reports whether a path that is not a link is a directory. The returned
--- path is meaningless if the way is not "held".
local function place_of(path: string, link_at: function(place: string): (string | false)?,
                        is_dir: function(place: string): boolean): string, Way
  local at, rest = "", path
  local links = 0
  while rest ~= "" do
    local part, slashes, after = rest:match("^([^/]*)(/*)(.*)$")
    rest = after or ""
    local through = slashes ~= nil and slashes ~= ""
    if part == ".." then
      if at == "" then return "", "left" end
      at = at:match("^(.*)/[^/]*$") or ""
    elseif part ~= nil and part ~= "" and part ~= "." then
      local place = if at == "" then part else at .. "/" .. part end
      local target = link_at(place)
      if target == nil then
        if through and not is_dir(place) then return place, "nowhere" end
        at = place
      elseif target == false then
        return place, "changed"
      else
        links = links + 1
        if target:sub(1, 1) == "/" or links > 40 then return place, "left" end
        rest = if through then target .. "/" .. rest else target end
      end
    end
  end
  return at, "held"
end

--- A directory the walk over the commit's files is to list: its path from the project's root, its place from the
--- repository's top, and the places of the directories it is inside, innermost first.
local record Inside
  place: string
  up?: Inside
end
local record Listing
  entry: string
  inside: Inside
end

--- Returns `files` (keyed by path from `top`, a real path) with each submodule replaced by the files of its recorded
--- commit if that submodule is checked out at that commit, recursively for nested submodules. Calls `opened` with
--- each opened submodule repository and its path.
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

--- Returns true if building the project at `root` (a real path) reads the exact set of files and bytes in the
--- commit's `files`: each file read is reached the same way as at the commit and has the commit's contents, and every
--- file that would be read at the commit is read. `prefix` is `root` relative to the repository's top `top`. The
--- build's walk ([`internal.build.work`]) runs twice: once over the worktree and once over the commit's files.
--- `files` includes the files of each checked-out submodule ([`with_submodules`]); any entry still recorded as a
--- submodule is not checked out at its recorded commit. `blob` returns the bytes of a blob from the commit or a
--- submodule.
local function reads_the_commit(root: string, top: string, prefix: string, files: {string:GitModule.TreeEntry},
                                blob: function(oid: string): (string) | (nil, Failure)): (boolean) | (nil, Failure)
  -- The names in each of the commit's directories, by the directory's place.
  local names: mut {string: mut {string}} = { [""] = {} }
  local not_at_commit: mut {string} = {}
  for path, e in pairs(files) do
    if e.mode == "160000" then not_at_commit[#not_at_commit + 1] = path end
    local place = path
    while place ~= "" do
      local dir = place:match("^(.*)/[^/]*$") or ""
      local held = names[dir]
      names[dir] = held or {}
      table.insert(names[dir]!, if dir == "" then place else place:sub(#dir + 2) end)
      if held ~= nil then break end
      place = dir
    end
  end
  local function dir_then(place: string): boolean
    if names[place] ~= nil then return true end
    -- The contents of a submodule that is not at its commit are unknown.
    for _, path in ipairs(not_at_commit) do
      if under(place, path) then return true end
    end
    return false
  end
  local function link_now(place: string): (string | false)?
    local target, _ = Fs.readlink(top .. "/" .. place)
    if target == nil then return nil end
    local e = files[place]
    return if e ~= nil and e.oid == blob_name(target) then target else false end
  end
  --- Returns true if a path may continue through `place` both now and at the commit. Through a directory that exists
  --- only in the worktree, the build would read files it would not read at the commit.
  local function dir_now(place: string): boolean
    if not dir_then(place) then return false end
    local st, _ = Fs.stat(top .. "/" .. place)
    return st ~= nil and st.kind == "dir"
  end
  local walked, trouble = Fs.walk(root, { follow = true, skip = function(entry: string, name: string, kind: string): boolean
    if identity.skip_input(entry, name) then return true end
    if kind ~= "link" then return false end
    -- Skip links to the root (a loop) or to a directory above it (which the build refuses).
    local to, _ = Fs.absolute(root .. "/" .. entry)
    return to ~= nil and (to == "/" or under(root, to))
  end })
  if walked == nil then return nil, trouble end
  local read: mut {string:boolean} = {}
  for _, entry in ipairs(walked) do
    if identity.is_input(entry, false) then
      read[entry] = true
      local place, way = place_of(if prefix == "." then entry else prefix .. "/" .. entry end, link_now, dir_now)
      local e = files[place]
      if way ~= "held" or e == nil then return false end
      local data, _ = Fs.read(top .. "/" .. place)
      if data == nil or blob_name(data) ~= e.oid then return false end
    end
  end

  -- The same walk over the commit's files.
  local unread: Failure? = nil
  local function link_then(place: string): (string | false)?
    local e = files[place]
    if e == nil or e.mode ~= "120000" then return nil end
    local target, why = blob(e.oid)
    if target == nil then
      unread = why
      return false
    end
    return target
  end
  local start = if prefix == "." then "" else prefix end
  local pending: mut {Listing} = { { entry = "", inside = { place = start } } }
  while #pending > 0 do
    local listing = table.remove(pending)!
    local inside = listing.inside
    local dir = inside.place
    for _, name in ipairs(names[dir] or {}) do
      local entry = if listing.entry == "" then name else listing.entry .. "/" .. name end
      if identity.skip_input(entry, name) then continue end
      local place = if dir == "" then name else dir .. "/" .. name end
      local e = files[place]
      if e ~= nil and e.mode == "120000" then
        local to, way = place_of(place, link_then, dir_then)
        if way == "changed" then return nil, unread! end
        if way == "nowhere" then continue end
        if way == "left" then
          -- Nothing says what it led to: the build reads it only as the commit has it.
          local _, way_now = place_of(place, link_now, dir_now)
          if way_now ~= "left" then return false end
          continue
        end
        for _, path in ipairs(not_at_commit) do
          if under(to, path) then return false end
        end
        -- To the root or above it, as in the walk of the worktree.
        if to == "" or under(start, to) then continue end
        place = to
        e = files[to]
      end
      if e == nil then
        local up: Inside? = inside
        while up ~= nil and up.place ~= place do up = up.up end
        if up == nil and names[place] ~= nil then
          pending[#pending + 1] = { entry = entry, inside = { place = place, up = inside } }
        end
      elseif e.mode == "160000" or (identity.is_input(entry, false) and read[entry] == nil) then
        return false
      end
    end
  end
  return true
end

--- Returns the target of the link `oid` from the first repository in `repos` that holds it, or nil and a failure.
local function link_held(repos: {GitModule.Repo}, oid: string): (string) | (nil, Failure)
  for _, from in ipairs(repos) do
    if from:has(oid) then
      local object, object_trouble = from:read(oid)
      if object == nil then return nil, object_trouble end
      return object.data
    end
  end
  return nil, Failure.new("no repository here holds the link", oid)
end

--- Returns the stamp of the project at `root`: `YYYYMMDD-<commit>`, the UTC day of HEAD's committer date and HEAD's
--- full commit. Appends `+modified` if the files under `root` may not match that commit. Two things cause
--- `+modified`:
---
--- - A change git status shows under `root` (staged, unstaged, unmerged, untracked, or `filtered`, which cosmic.git
---   cannot determine).
--- - A file the build reads whose bytes differ from the commit's or that is missing, regardless of what git says
---   about it. This includes a file git ignores, a file skipped by `git update-index` or a sparse checkout, a file
---   checked out with different line endings, and a file a link leads to.
---
--- A submodule's files are checked in the same way against the commit recorded for it. Ignored files the build does
--- not read (such as a log), files earlier builds wrote under `out` (an absolute path, `cosmic build -o`), and
--- changes elsewhere in the repository do not count.
---
--- Returns nil and an error message if there is no repository, no commit, or git cannot be read. `--stamp` then fails
--- the build rather than write a program that names no version. Like `git status`, this read may refresh the stat
--- data in the index and in the index of a submodule under `root`.
function commit_stamp.read(root: string, out?: string): string?, string
  local Git = require("cosmic.git")
  local function refused(why: string): string?, string
    return nil, "--stamp names the commit the files are built from, and " .. why .. "; build without --stamp"
  end
  -- A git hook sets GIT_DIR, which would make the worktree `root` instead of the repository top and make every file
  -- of a project below the top read as deleted.
  local repo, open_trouble = Git.open(root, { plain = true })
  if repo == nil then
    return refused(root .. " is not in a git checkout (" .. tostring(open_trouble) .. ")")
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
  --- Returns true if a change to `path` (from the repository top) counts for the project: it is under `root`, and if
  --- it is where earlier builds wrote, it is a file the build reads.
  local function counts(path: string): boolean
    if not under(path, prefix) then return false end
    if written == nil or not under(path, written) then return true end
    return identity.is_input(if prefix == "." then path else path:sub(#prefix + 2) end, false)
  end
  --- Returns true if `st` shows a change that counts in the repository at `at` from the top ("" for the top, else
  --- ending in `/`).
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
    local repos: mut {GitModule.Repo} = { repo }
    local held = with_submodules(top, files, function(sub: GitModule.Repo, at: string)
      repos[#repos + 1] = sub
      if under(at, prefix) then
        local st, _ = sub:status()
        if st == nil or changed(st, at .. "/") then modified = true end
      end
    end)
    if modified then return named(head, commit.committer.time) .. "+modified", "" end
    local same, trouble = reads_the_commit(here, top, prefix, held, function(oid: string): (string) | (nil, Failure)
      return link_held(repos, oid)
    end)
    if same == nil then
      return refused("the project's files cannot be listed: " .. tostring(trouble))
    end
    modified = not same
  end
  return named(head, commit.committer.time) .. (if modified then "+modified" else "" end), ""
end

--- Returns `YYYYMMDD-<commit>` for the commit checked out at `root`, regardless of its file contents, without running
--- `status` (which reads every tracked file). Returns nil if git cannot determine the commit.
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
