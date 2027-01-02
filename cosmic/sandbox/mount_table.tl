--- The mounts of this process, read from /proc/self/mountinfo, and the host paths whose files each one shows.

local Fs = require("cosmic.fs")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")
local clean_path = rules.clean_path
local within = rules.within

--- A mount from /proc/self/mountinfo. `id` and `parent` are the mount's id and its parent's id, `dev` is its device
--- (`major:minor`), `root` is the directory on that device it shows, and `point` is where it is mounted. `kind` is
--- its file system type and `readonly` is whether it accepts no writes. `sources` lists the host paths whose files it
--- shows besides its device's, each as its real path when readable: an overlay's lower, upper and data directories; a
--- FUSE mount's source when it names a path (bindfs) or `:`-separated branches; an ecryptfs or shiftfs directory; and
--- a loop device's backing file. `written` lists the `sources` that a write to the mount changes in place: an
--- overlay's upper directory (lower files are copied up first) and every source that is not an overlay's or a loop
--- device's. `beneath` holds the mounts that only this mount's file system, with what lies on it, hides, plus for a
--- hidden mount, those beneath the mount that hides it; they were present when this mount was created, so its sources
--- may lie on them. `over` holds the devices of the file systems that hide this mount, or hide one that does; they
--- may not have been present yet, so a source may lie on what they hide as well.
local record Mount
  id: string
  parent: string
  dev: string
  root: string
  point: string
  kind: string
  readonly: boolean
  mut sources: {string}
  mut written: {string}
  mut beneath: {Mount}
  mut over: {string:boolean}
end

--- A directory or file of a file system: the device it is on and its path
--- there. Mounts nested in each other, or shown twice, name one place.
local record Place
  dev: string
  file: string
end

local record MountTable
  type Mount = Mount
  type Place = Place
end

-- TODO: Some mount sources cannot be resolved here: a source named relative to its mount-time directory, through a
-- symlink now hidden by a mount, or renamed, removed or hidden by another mount since (a container's root overlay
-- names its layers in the runtime's namespace, so failing closed would refuse every grant). Also not detected: aufs
-- sources (branches in /sys/fs/aufs); NFS of this host; FUSE mounts whose source is not a path (fuse-overlayfs,
-- mergerfs, which shortens its branch names); the plain name of a file an encrypting mount shows from a capped one; a
-- capped file that is a hard link of a loop mount's backing file; a source of a mount hidden by a later one, even if
-- an overlay uses it (when its path now leads elsewhere, that target is used); and the lower-directory name of a
-- directory renamed in an overlay (`redirect_dir`). Waits on a way to ask the kernel which directory a mount shows
-- (overlayfs and FUSE show theirs only by name).

--- Decodes octal escapes in a mountinfo field `text` (such as `\040` for space, `\134` for backslash, and `\054` for
--- a comma in an option).
local function mount_field(text: string): string
  return (text:gsub("\\(%d%d%d)", function(octal: string): string
    return string.char(tonumber(octal, 8)!)
  end))
end

--- Returns the directories named in an overlay's mountinfo super options. Options are separated by commas (a comma
--- inside a value appears as `\054`). `upperdir=`, `lowerdir+=` and `datadir+=` each name one directory as given.
--- `lowerdir=` lists directories separated by `:`, where `\` escapes the next character.
local function overlay_dirs(options: string): mut {string}
  local out: mut {string} = {}
  for option in options:gmatch("[^,]+") do
    local key, value = mount_field(option):match("^([%a+]+)=(.*)$")
    if key == "upperdir" or key == "lowerdir+" or key == "datadir+" then
      out[#out + 1] = value!
    elseif key == "lowerdir" then
      local name: mut {string} = {}
      local i = 1
      while i <= #value! + 1 do
        local c = value!:sub(i, i)
        if c == "\\" and i < #value! then
          local kept = value!:sub(i + 1, i + 1)
          name[#name + 1] = kept
          i = i + 1
        elseif c == ":" or c == "" then
          if #name > 0 then out[#out + 1] = table.concat(name) end
          name = {}
        else
          name[#name + 1] = c
        end
        i = i + 1
      end
    end
  end
  return out
end

--- Returns the backing files behind the block device at /sys directory `block`, as the kernel names them. Follows a
--- loop device, a partition of a loop device, and any underlying devices in `slaves` (such as device-mapper targets
--- or arrays) recursively.
function MountTable.backing_files(block: string): mut {string}
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local pending: mut {string} = { block }
  while #pending > 0 do
    local named = assert(table.remove(pending), "pending is not empty inside the loop")
    local at, _ = sys.realpath(named)
    if at ~= nil and seen[at] == nil then
      seen[at] = true
      -- A partition's directory lies in its device's.
      for _, dir in ipairs({ at, Fs.dirname(at) }) do
        local backing, _ = Fs.read(dir .. "/loop/backing_file")
        if backing ~= nil then
          local file = backing:gsub("\n$", "")
          out[#out + 1] = file
        end
        local slaves, _ = sys.readdir(dir .. "/slaves")
        for name in pairs(slaves or {}) do
          pending[#pending + 1] = dir .. "/slaves/" .. name
        end
      end
    end
  end
  return out
end

--- Returns the host paths shown by a mount of type `kind`, mountinfo `source`, device `dev`, and super options
--- `options` besides its device's ([`Mount`]). A block device is identified by its device number regardless of mount
--- name, or by its name when the file system uses its own device number (such as btrfs). Returns four lists: resolved
--- `sources`, resolved `written`, and the same two as named by the mount whether or not each path currently exists.
local function sources_of(kind: string, source: string, dev: string, options: string): ({string}, {string}, {string}, {string})
  local named: mut {string} = {}
  local in_place = true
  local upper: string? = nil
  local upper_named: {string} = {}
  if kind == "overlay" then
    named = overlay_dirs(options)
    in_place = false
    local value = ("," .. options):match(",upperdir=([^,]*)")
    if value ~= nil then
      upper_named = { mount_field(value) }
      local real, _ = sys.realpath(mount_field(value))
      upper = real
    end
  elseif kind == "ecryptfs" or kind == "shiftfs" then
    named = { mount_field(source) }
  elseif kind == "fuse" or kind:sub(1, 5) == "fuse." then
    -- Keep the whole source because a name may contain `:`. Split at each `:` only when the source starts as a path,
    -- because `host:/dir` is on another host. A union puts a branch's mode after its path (`/dir=RW`), which a
    -- directory's own name may also contain.
    local whole = mount_field(source)
    named = { whole }
    if whole:sub(1, 1) == "/" then
      for branch in whole:gmatch("[^:]+") do
        named[#named + 1] = branch
        local plain = branch:match("^(.*)=[^/=]*$")
        if plain ~= nil then named[#named + 1] = plain end
      end
    end
  else
    in_place = false
    local block = "/sys/dev/block/" .. dev
    if dev:sub(1, 2) == "0:" then
      local name = mount_field(source)
      local device, _ = sys.realpath(if name:sub(1, 5) == "/dev/" then name else "" end)
      if device ~= nil then block = "/sys/class/block/" .. Fs.basename(device) end
    end
    named = MountTable.backing_files(block)
  end
  local out: mut {string} = {}
  for _, path in ipairs(named) do
    if path:sub(1, 1) == "/" then
      local real, _ = sys.realpath(path)
      if real ~= nil then out[#out + 1] = real end
    end
  end
  return out, if in_place then out elseif upper ~= nil then { upper } else {} end, named,
    if in_place then named else upper_named end
end

-- TODO: Does not detect a loop device whose backing file /sys cannot report (no /sys in this root, or an unreadable
-- /sys directory), or a loop device that btrfs adds to the mounted device. Waits on a caller that needs caps where
-- /sys is not mounted.

--- Returns the ids of mounts in `all` that no other mount hides. A mount is hidden by a mount stacked on it at its
--- own mount point, or by a sibling mount at an ancestor directory on the same parent mount. A mount lying on a
--- hidden mount is also hidden, except the mount that hides it. A parent mount never hides mounts lying on it. Mounts
--- of device `without`, and mounts lying on them, are treated as absent.
local function shown_ids(all: {Mount}, by_id: {string:Mount}, without?: string): {string:boolean}
  -- The points of the mounts that lie on each mount, by its id.
  local on: mut {string:mut {string:boolean}} = {}
  for _, mount in ipairs(all) do
    -- The first mount of all may name itself as its parent.
    if mount.parent ~= mount.id and mount.dev ~= without then
      local siblings: mut {string:boolean} = on[mount.parent] or {}
      siblings[mount.point] = true
      on[mount.parent] = siblings
    end
  end
  -- Returns whether an ancestor directory of `mount.point` has a sibling mount on `mount`'s parent.
  local function covered(mount: Mount): boolean
    local siblings = on[mount.parent] or {}
    local at = mount.point
    while at ~= "/" and at:sub(1, 1) == "/" do
      at = Fs.dirname(at)
      if siblings[at] == true then return true end
    end
    return false
  end
  local is_covered: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    is_covered[mount.id] = mount.dev == without or covered(mount)
  end
  local out: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    local lying = on[mount.id]
    local hidden = lying ~= nil and lying[mount.point] == true
    local seen: mut {string:boolean} = {}
    local at: Mount? = mount
    while at ~= nil and seen[at.id] == nil do
      seen[at.id] = true
      if is_covered[at.id] == true then hidden = true end
      at = by_id[at.parent]
    end
    if not hidden then out[mount.id] = true end
  end
  return out
end

--- Returns the deepest mount in `beneath` ([`Mount`]) that contains `path`, or nil.
function MountTable.hidden_holder(path: string, beneath: {Mount}): Mount?
  local out: Mount? = nil
  for _, mount in ipairs(beneath) do
    if within(path, mount.point) and (out == nil or #mount.point > #out.point) then out = mount end
  end
  return out
end

--- Returns `path` cleaned, with each `..` resolved lexically as if it crosses no symlink (even if `path` leads
--- nowhere).
local function plain_path(path: string): string
  local at = clean_path(path)
  if path:sub(1, 1) ~= "/" or at:find("/..", 1, true) == nil then return at end
  local parts: mut {string} = {}
  for part in at:gmatch("[^/]+") do
    if part == ".." then
      parts[#parts] = nil
    else
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

--- Returns this process's mounts, excluding those hidden by another mount ([`shown_ids`]), which show nothing.
--- Returns nil if /proc cannot be read.
function MountTable.mounts_of(): {Mount}?
  local text, _ = Fs.read("/proc/self/mountinfo")
  if text == nil then return nil end
  local all: mut {Mount} = {}
  local by_id: mut {string:Mount} = {}
  -- Maps each device to the sources its mounts list, and to those they write.
  local named: mut {string:{string}} = {}
  local named_written: mut {string:{string}} = {}
  for line in text:gmatch("[^\n]+") do
    local id, parent, dev, root, point, flags = line:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+)")
    local kind, source, options = line:match(" %- (%S+) (%S*) (%S*)$")
    if id ~= nil and parent ~= nil and dev ~= nil and root ~= nil and point ~= nil then
      local sources: {string} = {}
      local written: {string} = {}
      if kind ~= nil then
        local names: {string}
        local names_written: {string}
        sources, written, names, names_written = sources_of(kind, source!, dev, options!)
        if #names > 0 then
          named[dev], named_written[dev] = names, names_written
        end
      end
      local readonly = ("," .. (flags or "") .. ","):find(",ro,", 1, true) ~= nil
      local mount: Mount = { id = id, parent = parent, dev = dev, root = mount_field(root), point = mount_field(point),
        kind = kind or "", readonly = readonly, sources = sources, written = written, beneath = {}, over = {} }
      all[#all + 1] = mount
      by_id[id] = mount
    end
  end
  local shown = shown_ids(all, by_id)
  -- Where a mount hides another ([`shown_ids`]): the mount it lies on, and its point.
  local taken: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    taken[mount.parent .. " " .. mount.point] = true
  end
  local hiding: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    if shown[mount.id] == nil then
      local at = mount.point
      hiding[mount.id .. " " .. at] = true
      while at ~= "/" and at:sub(1, 1) == "/" do
        at = Fs.dirname(at)
        local key = mount.parent .. " " .. at
        if taken[key] == true then hiding[key] = true end
      end
    end
  end
  local beneath: mut {string:mut {Mount}} = {}
  for _, mount in ipairs(all) do
    if hiding[mount.parent .. " " .. mount.point] == true and named[mount.dev] ~= nil and beneath[mount.dev] == nil then
      local without = shown_ids(all, by_id, mount.dev)
      local only: mut {Mount} = {}
      for _, each in ipairs(all) do
        if without[each.id] == true and shown[each.id] == nil then only[#only + 1] = each end
      end
      beneath[mount.dev] = only
    end
  end
  -- What is beneath a mount was already there when a mount it hides was mounted, so the hidden mount's sources may
  -- lie there too.
  local pending: mut {string} = {}
  for dev in pairs(beneath) do
    pending[#pending + 1] = dev
  end
  while #pending > 0 do
    local under = beneath[assert(table.remove(pending), "pending is not empty inside the loop")] or {}
    for _, hidden in ipairs(under) do
      if named[hidden.dev] ~= nil then
        local of_hidden: mut {Mount} = beneath[hidden.dev] or {}
        beneath[hidden.dev] = of_hidden
        local has: mut {string:boolean} = {}
        for _, each in ipairs(of_hidden) do
          has[each.id] = true
        end
        local before = #of_hidden
        for _, each in ipairs(under) do
          if each.dev ~= hidden.dev and has[each.id] == nil then
            of_hidden[#of_hidden + 1] = each
          end
        end
        if #of_hidden > before then pending[#pending + 1] = hidden.dev end
      end
    end
  end
  -- Maps each device to the devices of the file systems that hide it, and then to the devices that hide those too
  -- (`over`).
  local hiders: mut {string:mut {string:boolean}} = {}
  for dev, under in pairs(beneath) do
    for _, hidden in ipairs(under) do
      if named[hidden.dev] ~= nil and hidden.dev ~= dev then
        local of_hidden: mut {string:boolean} = hiders[hidden.dev] or {}
        of_hidden[dev] = true
        hiders[hidden.dev] = of_hidden
      end
    end
  end
  local over_of: mut {string:{string:boolean}} = {}
  for dev in pairs(hiders) do
    local all_over: mut {string:boolean} = {}
    local left: mut {string} = { dev }
    while #left > 0 do
      for above in pairs(hiders[assert(table.remove(left), "left is not empty inside the loop")] or {}) do
        if all_over[above] == nil and above ~= dev then
          all_over[above] = true
          left[#left + 1] = above
        end
      end
    end
    over_of[dev] = all_over
  end
  -- Maps each device to the mounts of a file system that lists sources, excluding any mount at /, when at least one
  -- of them is whole. A container's root lists host sources, and so does a bind of part of it.
  local own: mut {string:mut {Mount}} = {}
  local whole: mut {string:boolean} = {}
  for _, mount in ipairs(all) do
    if named[mount.dev] ~= nil and mount.root == "/" and mount.point ~= "/" then
      whole[mount.dev] = true
    end
  end
  for _, mount in ipairs(all) do
    if whole[mount.dev] == true and mount.point ~= "/" then
      local same: mut {Mount} = own[mount.dev] or {}
      same[#same + 1] = mount
      own[mount.dev] = same
    end
  end
  -- Returns `paths` plus each path in `names` hidden by the mounts of `dev`. Those mounts lie above the path or above
  -- what holds it, so the name now leads elsewhere or nowhere.
  local function with_hidden(paths: {string}, names: {string}, dev: string): {string}
    local out: mut {string} = {}
    local has: mut {string:boolean} = {}
    for _, path in ipairs(paths) do
      out[#out + 1] = path
      has[path] = true
    end
    for _, given in ipairs(names) do
      local path = plain_path(given)
      if path:sub(1, 1) == "/" and has[path] == nil then
        has[path] = true
        local is_hidden = MountTable.hidden_holder(path, own[dev] or {}) ~= nil or MountTable.hidden_holder(path, beneath[dev] or {}) ~= nil
        for above in pairs(over_of[dev] or {}) do
          is_hidden = is_hidden or MountTable.hidden_holder(path, own[above] or {}) ~= nil
        end
        if is_hidden then out[#out + 1] = path end
      end
    end
    return out
  end
  local out: mut {Mount} = {}
  for _, mount in ipairs(all) do
    if named[mount.dev] ~= nil then
      mount.beneath = beneath[mount.dev] or {}
      mount.over = over_of[mount.dev] or {}
      mount.sources = with_hidden(mount.sources, named[mount.dev]!, mount.dev)
      mount.written = with_hidden(mount.written, named_written[mount.dev]!, mount.dev)
    end
    if shown[mount.id] == true then out[#out + 1] = mount end
  end
  return out
end

--- Returns the part of `path` after `outer` (`path` is `within` `outer`), or "" for `outer` itself.
function MountTable.tail_of(path: string, outer: string): string
  if path == outer then return "" end
  if outer == "/" then return path end
  return path:sub(#outer + 1)
end

--- Returns `outer` and `rest` ("" or a path from /) joined as one path.
function MountTable.joined(outer: string, rest: string): string
  if rest == "" then return outer end
  if outer == "/" then return rest end
  return outer .. rest
end

return MountTable
