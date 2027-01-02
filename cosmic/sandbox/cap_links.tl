--- Hard links: whether a granted file, or a file in a granted directory, is another name of a capped one
--- (cosmic/sandbox/caps.tl).

local Fs = require("cosmic.fs")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")
local within = rules.within
local MountTable = require("cosmic.sandbox.mount_table")
local CapAliases = require("cosmic.sandbox.cap_aliases")
local type Mount = MountTable.Mount
local type Alias = CapAliases.Alias
local type Unseen = CapAliases.Unseen

--- A name of a file that has more than one name ([`names_beneath`]):
---
--- - `path`: the path of the name.
--- - `key`: the file it names (its device and inode).
--- - `nlink`: how many names the file has.
--- - `on`: the file system it is on (the mount's device, or the file's own device when mounts are not known).
--- - `place`: where the name is on that file system, which is the same across two mounts of one directory.
local record LinkedName
  path: string
  key: string
  nlink: integer
  on: string
  place: string
end

--- A directory [`names_beneath`] could not read, with its file system (`on`) and its location there (`place`). `open`
--- is true if this process can still reach what the directory holds by name, or owns the directory and can make it
--- readable.
local record Unread
  path: string
  on: string
  place: string
  open: boolean
end

--- What [`names_beneath`] read: the names of files that have more than
--- one, and the directories that may hold more of them.
local record LinkedNames
  names: mut {LinkedName}
  unread: mut {Unread}
end

--- A directory or file that a grant writes:
---
--- - `path`: its path.
--- - `mount`: the mount `path` is on.
--- - `shown`: the path the grant shows it by.
--- - `by`: the mount that writes it there, when it is a mount's source.
--- - `hidden_at`: the points of mounts that hide it, or part of it, from every name except those `by` shows.
local record Root
  path: string
  mount: Mount?
  shown: string
  by?: Mount
  hidden_at?: {string}
end

local record CapLinks
  type Alias = Alias
  type Mount = Mount
  type Unseen = Unseen
end

--- File systems the kernel makes up, whose files have one name each, and
--- which hold too many to read for nothing.
local ONE_NAME: {string:boolean} = { proc = true, sysfs = true, cgroup = true, cgroup2 = true, devpts = true,
  tracefs = true, debugfs = true, securityfs = true, bpf = true }

--- Returns the mount in `by_point` (keyed by mount point) that shows the absolute path `path`, or nil.
local function mount_at(path: string, by_point: {string:Mount}): Mount?
  local at = path
  while true do
    local mount = by_point[at]
    if mount ~= nil or at == "/" or at == "." then return mount end
    at = Fs.dirname(at)
  end
end

--- Returns the mounts strictly beneath each absolute path in `tops`, keyed by that path. Each mount climbs its own
--- path once, so many tops cost no more.
local function mounts_beneath(tops: {string}, mounts: {Mount}): {string:mut {Mount}}
  local out: mut {string:mut {Mount}} = {}
  for _, top in ipairs(tops) do
    out[top] = {}
  end
  for _, mount in ipairs(mounts) do
    local at = mount.point
    while at ~= "/" do
      at = Fs.dirname(at)
      local under = out[at]
      if under ~= nil then under[#under + 1] = mount end
    end
  end
  return out
end

--- Returns the entry names to skip in each directory during [`names_beneath`]: the mount points in `by_point` and the
--- absolute paths in `capped`. A mount's own files are read with that mount, and a file with a mount on it must not
--- be queried at all because its server may not respond.
local function skipped_names(by_point: {string:Mount}, capped: {string}): {string:{string:boolean}}
  local out: mut {string:mut {string:boolean}} = {}
  local function add(path: string)
    if path == "/" then return end
    local dir = Fs.dirname(path)
    local names: mut {string:boolean} = out[dir] or {}
    names[Fs.basename(path)] = true
    out[dir] = names
  end
  for point in pairs(by_point) do
    add(point)
  end
  for _, path in ipairs(capped) do
    add(path)
  end
  return out
end

--- Returns the names at and beneath `root` of files with more than one name, along with the directories that cannot
--- be read. Entries in `skip` ([`skipped_names`]) and everything beneath them are skipped, though `root` itself is
--- read. No link is followed. `mount` is the mount `root` is on, or nil when mounts are not known (macOS).
local function names_beneath(root: string, mount: Mount?, skip: {string:{string:boolean}}): LinkedNames
  local out: LinkedNames = { names = {}, unread = {} }
  local function place_on(path: string, on: string): string
    local place = path
    if mount ~= nil then
      place = MountTable.joined(mount.root, MountTable.tail_of(path, mount.point))
    elseif place:sub(1, 21) == "/System/Volumes/Data/" then
      -- macOS shows its data volume's directories at / too.
      place = place:sub(21)
    end
    return on .. " " .. place
  end
  local function unread(dir: string, errno: integer)
    if errno == sys.ENOENT or errno == sys.ENOTDIR then return end
    local st, _, st_errno = sys.lstat(dir)
    -- A directory that cannot be queried lies in a parent that lists its names but cannot be entered; record that
    -- parent instead.
    if st == nil and (st_errno == sys.EACCES or st_errno == sys.EPERM) and dir ~= "/" then
      return unread(Fs.dirname(dir), st_errno)
    end
    local enters, _ = sys.access(dir, sys.X_OK)
    local on = if mount ~= nil then mount.dev elseif st ~= nil then tostring(st.dev) else "" end
    local open = (errno ~= sys.EACCES and errno ~= sys.EPERM) or enters or (st ~= nil and st.uid == sys.geteuid())
    local place = place_on(dir, on)
    out.unread[#out.unread + 1] = { path = dir, on = on, place = place, open = open }
  end
  local function seen(path: string, file: sys.LinkedName)
    local on = if mount ~= nil then mount.dev else tostring(file.dev) end
    local key = tostring(file.dev) .. ":" .. tostring(file.ino)
    local place = place_on(path, on)
    out.names[#out.names + 1] = { path = path, key = key, nlink = file.nlink, on = on, place = place }
  end
  local pending: mut {string} = { root }
  while #pending > 0 do
    local dir = assert(table.remove(pending), "pending is not empty inside the loop")
    local found, _, errno = sys.linked_names(dir, skip[dir])
    if found ~= nil then
      for _, name in ipairs(found.dirs) do
        pending[#pending + 1] = MountTable.joined(dir, "/" .. name)
      end
      for _, file in ipairs(found.files) do
        seen(MountTable.joined(dir, "/" .. file.name), file)
      end
      if found.untold ~= 0 then unread(dir, found.untold) end
    elseif errno == sys.ENOTDIR and dir == root then
      local st, _, file_errno = sys.lstat(dir)
      if st == nil then
        unread(Fs.dirname(dir), file_errno)
      elseif st.kind ~= "dir" and st.kind ~= "link" and st.nlink > 1 then
        seen(dir, { name = Fs.basename(dir), dev = st.dev, ino = st.ino, nlink = st.nlink })
      end
    else
      unread(dir, errno)
    end
  end
  return out
end

--- Returns where a write at `path` on `mount` changes the mount's sources in place: at the same place in each source,
--- or somewhere in them when none has it (an encrypting mount names it differently).
local function written_at(path: string, mount: Mount): {string}
  local tail = MountTable.tail_of(MountTable.joined(mount.root, MountTable.tail_of(path, mount.point)), "/")
  local out: mut {string} = {}
  local kept = mount.kind == "overlay"
  for _, written in ipairs(mount.written) do
    local at = MountTable.joined(written, tail)
    out[#out + 1] = at
    if not kept then
      local st, _ = sys.lstat(at)
      kept = st ~= nil
    end
  end
  return if kept then out else mount.written end
end

--- Returns the roots that `mount` writes in place when it writes `source` ([`written_at`]), shown at `shown`. A FUSE
--- server follows names, so its source is what the name leads to now. Any other mount writes the directory it was
--- mounted from, regardless of what a mount beneath that directory or `mount`'s own now shows at that name. The
--- source is then on the mount that holds that directory, and `hidden_at` lists what hides it or part of it. That
--- mount may be one that `mount`'s own file system hides whole ([`Mount`]'s `beneath`). A mount of the very directory
--- it lies on hides nothing, and is read as well.
local function roots_of(source: string, shown: string, mount: Mount, by_point: {string:Mount}, mounts: {Mount}): {Root}
  if mount.kind:sub(1, 4) == "fuse" then
    return { { path = source, mount = mount_at(source, by_point), shown = shown, by = mount } }
  end
  local top = source
  for _, written in ipairs(mount.written) do
    if within(source, written) then top = written end
  end
  local out: mut {Root} = {}
  -- What shows by the source's name now, which hides a `beneath` one.
  local over = mount_at(top, by_point)
  local function add(holds: Mount, is_hidden: boolean)
    local hidden_at: mut {string} = {}
    for _, each in ipairs(mounts) do
      -- One above the directory is told to hide it where it is the mount's own, and not where what holds it lies within,
      -- unless it hides that.
      local at = within(each.point, top) or (each.dev == mount.dev and
        within(each.point, holds.point)) or (is_hidden and each == over)
      if at and each ~= holds and (within(each.point, source) or within(source, each.point)) then
        if each.dev ~= holds.dev or each.root ~= MountTable.joined(holds.root, MountTable.tail_of(each.point, holds.point)) then
          hidden_at[#hidden_at + 1] = each.point
        elseif each.point ~= source and within(each.point, source) then
          out[#out + 1] = { path = each.point, mount = each, shown = shown, by = mount }
        end
      end
    end
    out[#out + 1] = { path = source, mount = holds, shown = shown, by = mount, hidden_at = hidden_at }
  end
  local hidden = MountTable.hidden_holder(top, mount.beneath)
  if hidden ~= nil then add(hidden, true) end
  local holds = mount_at(top, by_point)
  while holds ~= nil and (holds.dev == mount.dev or mount.over[holds.dev] == true) and holds.point ~= "/" do
    -- One that hides the mount now may have held the source as it was mounted, where it was there first.
    if holds.dev ~= mount.dev and (hidden == nil or #holds.point >= #hidden.point) then
      add(holds, false)
    end
    holds = mount_at(Fs.dirname(holds.point), by_point)
  end
  -- One above what the mount hides did not hold the source.
  if holds ~= nil and (hidden == nil or #holds.point >= #hidden.point) then add(holds, false) end
  return out
end

--- Returns the reason a write grant (`w`, which every cap leaves out) reaches a capped file through another name (a
--- hard link), or nil. `names` and `reals` hold the named and real paths of `grants`. `mounts` is empty where mounts
--- are not known (macOS), so the walk crosses mounts. `made_of` lists where the files backing the capped ones live
--- ([`Alias`]). `unseen` lists the ones that cannot be read.
---
--- Reads the files beneath the caps first, on file systems that a grant writes. Reads the grants' directories only
--- when a capped file has more names than the caps hold, or when a capped directory cannot be read. The common policy
--- therefore costs only a stat of each capped file.
---
--- A hard link made after this check by an unsandboxed program is not caught. A sandboxed program cannot link a file
--- that its own caps hold.
function CapLinks.linked_name_meets_cap(grants: {rules.Path}, names: {string}, reals: {string}, caps: {rules.Cap},
                                        mounts: {Mount}, made_of: {Alias}, unseen: {Unseen},
                                        named: function(string): string): string?
  local plain: mut {string:boolean} = {}
  for i, grant in ipairs(grants) do
    if grant.letters:find("w", 1, true) ~= nil and names[i] == reals[i] then
      plain[reals[i]!] = true
    end
  end
  local over: mut {integer} = {}
  local over_reals: mut {string} = {}
  for i, grant in ipairs(grants) do
    -- A grant beneath another that shows the same directory by the same name is read with it.
    local covered = false
    local at = names[i]!
    while at ~= "/" and at ~= "." and names[i] == reals[i] and not covered do
      at = Fs.dirname(at)
      covered = plain[at] == true
    end
    if grant.letters:find("w", 1, true) ~= nil and not covered then
      over[#over + 1] = i
      over_reals[#over_reals + 1] = reals[i]!
    end
  end
  if #over == 0 then return nil end
  local by_point: mut {string:Mount} = {}
  for _, mount in ipairs(mounts) do
    by_point[mount.point] = mount
  end
  local points = skipped_names(by_point, {})
  -- The directories each such grant writes, each with the mount it is on: its own, the mounts beneath it, and the
  -- host's paths those write in place. The file systems they are on are the only ones that matter.
  local under_grants = mounts_beneath(over_reals, mounts)
  local roots: mut {mut {Root}} = {}
  local written_on: mut {string:boolean} = {}
  for _, real in ipairs(over_reals) do
    local own: mut {Root} = {}
    local function add(path: string, mount: Mount?)
      if mount == nil then
        own[#own + 1] = { path = path, mount = nil, shown = path }
        return
      end
      if mount.readonly or ONE_NAME[mount.kind] ~= nil then return end
      own[#own + 1] = { path = path, mount = mount, shown = path }
      written_on[mount.dev] = true
      for _, source in ipairs(written_at(path, mount)) do
        for _, root in ipairs(roots_of(source, path, mount, by_point, mounts)) do
          local on = root.mount
          if on ~= nil then
            own[#own + 1] = root
            written_on[on.dev] = true
          end
        end
      end
    end
    add(real, mount_at(real, by_point))
    for _, mount in ipairs(under_grants[real] or {}) do
      add(mount.point, mount)
    end
    roots[#roots + 1] = own
  end
  -- Where each cap's files are: at its own path, and where a grant shows another directory there (`from`).
  local cap_paths: mut {string} = {}
  local held: mut {string} = {}
  for _, cap in ipairs(caps) do
    local at = named(cap.at_most)
    cap_paths[#cap_paths + 1] = at
    held[#held + 1] = at
  end
  for i, path in ipairs(names) do
    if reals[i] ~= path then
      for _, at in ipairs(cap_paths) do
        if within(at, path) then
          held[#held + 1] = MountTable.joined(reals[i]!, MountTable.tail_of(at, path))
        elseif within(path, at) then
          held[#held + 1] = reals[i]!
        end
      end
    end
  end
  local places: mut {string:boolean} = {}
  local counts: mut {string:integer} = {}
  local function count(name: LinkedName)
    if places[name.place] == nil then
      places[name.place] = true
      counts[name.key] = (counts[name.key] or 0) + 1
    end
  end
  -- The places at the caps' own paths: a name there is held. One a cap's files are made of is held only where a grant
  -- shows it by a capped name, which the walks of the grants leave out.
  local held_places: mut {string:boolean} = {}
  local inside: mut {string:LinkedName} = {}
  local shut_on: mut {string:string} = {}
  local function read_cap(root: string, mount: Mount?, own: boolean)
    if mount ~= nil and written_on[mount.dev] == nil then return end
    local found = names_beneath(root, mount, points)
    for _, name in ipairs(found.names) do
      count(name)
      if own then
        held_places[name.place] = true
        inside[name.key] = name
      elseif inside[name.key] == nil then
        inside[name.key] = { path = name.path .. " (which a mount shows at a cap)", key = name.key, nlink = name.nlink,
          on = name.on, place = name.place }
      end
    end
    for _, dir in ipairs(found.unread) do
      shut_on[dir.on] = shut_on[dir.on] or dir.path
      if own and within(dir.path, root) then held_places[dir.place] = true end
    end
  end
  local under_caps = mounts_beneath(held, mounts)
  local read: mut {string:boolean} = {}
  for _, path in ipairs(held) do
    if read[path] == nil then
      read[path] = true
      read_cap(path, mount_at(path, by_point), true)
      for _, mount in ipairs(under_caps[path] or {}) do
        read_cap(mount.point, mount, true)
      end
    end
  end
  local source_paths: mut {string} = {}
  for _, each in ipairs(made_of) do
    source_paths[#source_paths + 1] = each.path
  end
  local under_sources = mounts_beneath(source_paths, mounts)
  for _, path in ipairs(source_paths) do
    local mount = mount_at(path, by_point)
    if read[path] == nil then
      read[path] = true
      read_cap(path, mount, false)
    end
    -- What a mount beneath it hides is read by no name.
    local under = (under_sources[path] or {})[1]
    if under ~= nil and mount ~= nil then
      shut_on[mount.dev] = shut_on[mount.dev] or (path .. " with a part beneath the mount at " .. under.point)
    end
  end
  for _, each in ipairs(unseen) do
    shut_on[each.dev] = shut_on[each.dev] or ("files of " .. each.path .. " by another mount")
  end
  -- The file systems another name may be on, each with a capped file that has one.
  local outside: mut {string:LinkedName} = {}
  for key, name in pairs(inside) do
    if counts[key]! >= name.nlink then
      inside[key] = nil
    else
      local first = outside[name.on]
      if first == nil or name.path < first.path then outside[name.on] = name end
    end
  end
  if next(outside) == nil and next(shut_on) == nil and #made_of == 0 then return nil end
  -- On a file system with a capped directory that cannot be read, the grants' other names, each with its grant.
  local loose: mut {{name: LinkedName, grant: string}} = {}
  for at, i in ipairs(over) do
    local grant, path, real = grants[i]!, names[i]!, over_reals[at]!
    -- A cap named beneath the grant holds what the grant shows there.
    local capped: mut {string} = {}
    for _, cap_path in ipairs(cap_paths) do
      if within(cap_path, path) then
        local shown = MountTable.joined(real, MountTable.tail_of(cap_path, path))
        capped[#capped + 1] = shown
      end
    end
    local function reach(at_root: Root): string?
      local root, mount, by = at_root.path, at_root.mount, at_root.by
      for _, shown in ipairs(capped) do
        if within(at_root.shown, shown) then return nil end
      end
      local hidden = capped
      if by ~= nil then
        -- What is capped where the grant shows it, where it is written.
        local at_source: mut {string} = {}
        for _, shown in ipairs(capped) do
          if mount_at(shown, by_point) == by then
            for _, source in ipairs(written_at(shown, by)) do
              at_source[#at_source + 1] = source
            end
          end
        end
        hidden = at_source
        for _, each in ipairs(made_of) do
          local path_there = each.path
          local left_out = not each.exact
          for _, held_there in ipairs(hidden) do
            if within(path_there, held_there) then left_out = true end
          end
          if not left_out and (within(path_there, root) or within(root, path_there)) then
            return "grant \"" .. grant.path .. "\" writes " .. root .. ", which holds files that a mount shows at a " ..
              "cap, in " .. path_there .. ": a cap meets a grant by name; cap those files where the grant shows them " ..
              "too, or give the grant no w"
          end
        end
      end
      if mount ~= nil and outside[mount.dev] == nil and shut_on[mount.dev] == nil then
        return nil
      end
      local hiding: string? = nil
      for _, point in ipairs(at_root.hidden_at or {}) do
        local left_out = false
        for _, held_there in ipairs(hidden) do
          if within(point, held_there) or within(root, held_there) then left_out = true end
        end
        if not left_out then hiding = point end
      end
      local first_there = if mount ~= nil then outside[mount.dev] else nil end
      if hiding ~= nil and first_there ~= nil then
        return "grant \"" .. grant.path .. "\" writes " .. root .. ", which the mount at " .. hiding ..
          " hides, or a part of it, so it cannot be read, and " .. first_there.path .. ", which a cap holds with " ..
          "fewer letters, has another name that may lie there: a cap meets a grant by name, not by file; unmount " ..
          hiding .. ", make the capped file a copy, or give the grant no w"
      end
      local found: LinkedNames
      if hiding ~= nil and mount ~= nil and by ~= nil then
        -- Which file a name is there `by` need not tell, but it shows each, with how many names it has.
        local seen = names_beneath(at_root.shown, by, skipped_names(by_point, capped))
        found = { names = {}, unread = {} }
        for _, name in ipairs(seen.names) do
          found.names[#found.names + 1] = { ...name, on = mount.dev }
        end
        for _, dir in ipairs(seen.unread) do
          found.unread[#found.unread + 1] = { ...dir, on = mount.dev }
        end
      else
        found = names_beneath(root, mount, if #hidden == 0 then points else skipped_names(by_point, hidden) end)
      end
      for _, name in ipairs(found.names) do
        local other = inside[name.key]
        -- A name in a place a cap holds is the capped name itself, shown by another mount, which is judged as one.
        if other ~= nil and held_places[name.place] == nil then
          return "grant \"" .. grant.path .. "\" reaches " .. name.path .. ", another name of " .. other.path ..
            ", which a cap holds with fewer letters: a cap meets a grant by name, not by file; make one of the " ..
            "two a copy, cap " .. name.path .. " too, or give the grant no w"
        end
        -- Whether this process may enter the capped directory or not, a file there may have this name too.
        -- One in a place a cap holds is no other name.
        if shut_on[name.on] ~= nil and held_places[name.place] == nil then
          loose[#loose + 1] = { name = name, grant = grant.path }
        end
      end
      for _, dir in ipairs(found.unread) do
        local first = outside[dir.on]
        -- One in a place a cap holds is held there.
        local reached = dir.open and held_places[dir.place] == nil
        if reached and first ~= nil then
          return "grant \"" .. grant.path .. "\" holds " .. dir.path .. ", which cannot be read, and " ..
            first.path .. ", which a cap holds with fewer letters, has another name that may lie there: a cap " ..
            "meets a grant by name, not by file; make the directory readable, or the capped file a copy"
        end
        local shut = shut_on[dir.on]
        if reached and shut ~= nil then
          return "grant \"" .. grant.path .. "\" holds " .. dir.path .. ", and a cap holds " .. shut ..
            ": neither can be read, and a file in both may be written by its name in the first: a cap meets a grant " ..
            "by name, not by file; make one of the two readable, or give the grant no w"
        end
      end
      return nil
    end
    for _, root in ipairs(roots[at]!) do
      local why = reach(root)
      if why ~= nil then return why end
    end
  end
  for _, each in ipairs(loose) do
    count(each.name)
  end
  for _, each in ipairs(loose) do
    local name = each.name
    if counts[name.key]! < name.nlink then
      return "grant \"" .. each.grant .. "\" reaches " .. name.path .. ", a file with " .. tostring(name.nlink) ..
        " names, and a cap holds " .. shut_on[name.on]! .. ", which cannot be read and may hold another of " ..
        "them: a cap meets a grant by name, not by file; make the file a copy, make the cap's directory readable " ..
        "or cap only what can be read, or give the grant no w"
    end
  end
  return nil
end

return CapLinks
