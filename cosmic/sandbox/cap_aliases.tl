--- The other paths at which a capped directory or file can be reached: another mount of it, or a mount whose source
--- holds it (cosmic/sandbox/caps.tl).

local Fs = require("cosmic.fs")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")
local within = rules.within
local MountTable = require("cosmic.sandbox.mount_table")
local type Mount = MountTable.Mount
local type Place = MountTable.Place

--- A place that holds files of a cap ([`cap_aliases`]):
---
--- - `through`: the file systems passed on the way to it, so none is passed twice.
--- - `behind`: whether it is behind the cap (a source of what the cap shows).
--- - `copied`: whether a write there leaves the cap's files as they are.
--- - `crossed`: whether a FUSE mount led to it by a name.
--- - `exact`: for a source, whether it is where the cap's files are rather than all that may hold them.
local record Holding
  place: Place
  through: {string:boolean}
  behind: boolean
  copied: boolean
  crossed: boolean
  exact?: boolean
end

--- A place where a source of a cap's files may be ([`cap_aliases`]). `source` keys it by the device of the mount that
--- names it and the path that mount gives it. `exact` is as in [`Holding`], and `nearest` is as in [`Source`].
local record Sought
  source: string
  path: string
  place: Place
  exact: boolean
  nearest: boolean
end

--- Another name for a cap ([`cap_aliases`]):
---
--- - `copied`: whether a write there is copied, leaving the cap's files as they are.
--- - `made_of`: whether the files there are those the cap's files are made of (an overlay's directory), which have
---   other names of their own.
--- - `exact`: whether the alias covers those files alone rather than others too.
local record Alias
  path: string
  copied: boolean
  made_of: boolean
  exact: boolean
end

--- A directory that a cap's files are made of, when no name shows it whole now: the path its mount names it by, and
--- its device.
local record Unseen
  path: string
  dev: string
end

--- A host path that file system `dev` of type `kind` shows ([`Mount`]'s `sources`), with a `place` it may be:
---
--- - `nearest`: whether its name leads to `place` except for the file system's own mounts, rather than to a place
---   hidden by another mount.
--- - `is_file`: whether it is a file (a loop device's).
--- - `written`: whether a write to the file system changes it in place.
local record Source
  dev: string
  kind: string
  path: string
  place: Place
  nearest: boolean
  is_file: boolean
  written: boolean
end

--- The mounts indexed for [`cap_aliases`]:
---
--- - `by_dev` and `by_point`: mounts by device and by mount point.
--- - `sources`: what each file system shows, by its device.
--- - `at_place` and `beneath`: those sources by their place ([`place_key`]) and by each directory that holds them.
local record Shown
  by_dev: {string:mut {Mount}}
  by_point: {string:mut {Mount}}
  sources: {string:mut {Source}}
  at_place: {string:mut {Source}}
  beneath: {string:mut {Source}}
end

local record CapAliases
  type Alias = Alias
  type Mount = Mount
  type Place = Place
  type Source = Source
  type Unseen = Unseen
  type Shown = Shown
end

local function place_key(dev: string, file: string): string return dev .. " " .. file end

--- Returns the place of `path`, or nil if no mount shows it.
local function place_of(path: string, by_point: {string:mut {Mount}}): Place?
  local at = path
  while true do
    local here = by_point[at]
    if here ~= nil then
      local mount = here[#here]!
      return { dev = mount.dev, file = MountTable.joined(mount.root, MountTable.tail_of(path, mount.point)) }
    end
    if at == "/" or at == "." then return nil end
    at = Fs.dirname(at)
  end
end

--- Returns the places that `path` (a source of `mount`'s file system) may have pointed to when that file system was
--- mounted, each with whether it is `nearest` ([`Source`]). It checks every mount that holds `path`, because a later
--- mount (including `mount`'s own) may hide the one `path` was read from. Mounts hidden by `mount`'s own file system
--- ([`Mount`]'s `beneath`) are known, so anything above them is not `nearest`.
local function source_places(path: string, mount: Mount, by_point: {string:mut {Mount}}): {{place: Place, nearest: boolean}}
  local out: mut {{place: Place, nearest: boolean}} = {}
  local hidden = MountTable.hidden_holder(path, mount.beneath)
  local nearest = true
  local function add(holder: Mount, is_nearest: boolean)
    local file = MountTable.joined(holder.root, MountTable.tail_of(path, holder.point))
    out[#out + 1] = { place = { dev = holder.dev, file = file }, nearest = is_nearest }
  end
  if hidden ~= nil then add(hidden, true) end
  local at = path
  while true do
    if hidden ~= nil and #at < #hidden.point then nearest = false end
    for _, each in ipairs(by_point[at] or {}) do
      if each.dev ~= mount.dev then
        add(each, nearest)
        if mount.over[each.dev] == nil then nearest = false end
      end
    end
    if at == "/" or at == "." then return out end
    at = Fs.dirname(at)
  end
end

--- Indexes `mounts` for [`cap_aliases`].
function CapAliases.shown_by(mounts: {Mount}): Shown
  local by_dev: mut {string:mut {Mount}} = {}
  local by_point: mut {string:mut {Mount}} = {}
  for _, mount in ipairs(mounts) do
    local same: mut {Mount} = by_dev[mount.dev] or {}
    same[#same + 1] = mount
    by_dev[mount.dev] = same
    local here: mut {Mount} = by_point[mount.point] or {}
    here[#here + 1] = mount
    by_point[mount.point] = here
  end
  local sources: mut {string:mut {Source}} = {}
  local at_place: mut {string:mut {Source}} = {}
  local beneath: mut {string:mut {Source}} = {}
  local function put(into: mut {string:mut {Source}}, key: string, source: Source)
    local list: mut {Source} = into[key] or {}
    list[#list + 1] = source
    into[key] = list
  end
  -- One mount per file system, since all mounts of a file system show the same sources. This includes hidden file
  -- systems that another is made of.
  local firsts: mut {string:Mount} = {}
  local pending: mut {Mount} = {}
  for _, mount in ipairs(mounts) do
    pending[#pending + 1] = mount
  end
  while #pending > 0 do
    local mount = assert(table.remove(pending), "pending is not empty inside the loop")
    if firsts[mount.dev] == nil then
      firsts[mount.dev] = mount
      for _, under in ipairs(mount.beneath) do
        pending[#pending + 1] = under
      end
    end
  end
  for dev, first in pairs(firsts) do
    local kind = first.kind
    for _, path in ipairs(first.sources) do
      local is_file = false
      if kind ~= "overlay" then
        local st, _ = sys.lstat(path)
        is_file = st ~= nil and st.kind ~= "dir"
      end
      local written = kind ~= "overlay"
      for _, one in ipairs(first.written) do
        written = written or one == path
      end
      for _, found in ipairs(source_places(path, first, by_point)) do
        local place = found.place
        local source: Source = { dev = dev, kind = kind, path = path, place = place, nearest = found.nearest,
          is_file = is_file, written = written }
        put(sources, dev, source)
        put(at_place, place_key(place.dev, place.file), source)
        local above = place.file
        while true do
          put(beneath, place_key(place.dev, above), source)
          if above:sub(1, 1) ~= "/" or above == "/" then break end
          above = Fs.dirname(above)
        end
      end
    end
  end
  return { by_dev = by_dev, by_point = by_point, sources = sources, at_place = at_place, beneath = beneath }
end

--- Returns the other absolute paths by which the mounts in `shown` reach all or some of the files held by the cap at
--- `at` (a real path):
---
--- - Each mount of the device the cap is on, or of the device of a mount beneath the cap, shows the cap's files if
---   its root holds or lies beneath what the cap holds on that device. It shows them at its mount point. This
---   includes a bind of the cap, of a directory above it, or of what it holds.
--- - A cap on a mount that shows host paths ([`Mount`]'s `sources`) holds what those sources hold at its place, such
---   as an overlay's directories or a loop device's file. Such a place is `behind` the cap.
--- - A mount that shows a host path beneath or holding the cap shows the cap's files at its mount point (such as an
---   overlay whose upper directory lies beneath the cap, a bindfs of it, or a loop mount of a file beneath it). An
---   overlay that shares a directory behind the cap shows the same files, but copies a file written there unless that
---   directory is its upper directory.
---
--- Each place found is followed in turn by its file. A FUSE mount shows what its source's names lead to, including
--- mounts beneath it, so it is also followed by name, once along a chain.
function CapAliases.cap_aliases(at: string, shown: Shown): ({Alias}, {Unseen})
  if at == "/" then return {}, {} end
  local found: mut {Holding} = {}
  local known: mut {string:boolean} = {}
  local fuse: mut {Source} = {}
  for _, sources in pairs(shown.sources) do
    for _, source in ipairs(sources) do
      if source.kind:sub(1, 4) == "fuse" then fuse[#fuse + 1] = source end
    end
  end
  local function add(more: Holding)
    local key = place_key(more.place.dev, more.place.file)
    -- A place whose writes are copied on one way may be written on another.
    if known[key] == false or (known[key] == true and more.copied) then return end
    known[key] = more.copied
    found[#found + 1] = more
  end
  local function passed(from: Holding, dev: string): {string:boolean}
    local through: mut {string:boolean} = { [dev] = true }
    for each in pairs(from.through) do
      through[each] = true
    end
    return through
  end
  -- Returns the names of `place`, including those hidden by a mount, because a hidden path may be an overlay's own
  -- directory.
  local function names(place: Place): {string}
    local out: mut {string} = {}
    for _, mount in ipairs(shown.by_dev[place.dev] or {}) do
      if within(place.file, mount.root) then
        local name = MountTable.joined(mount.point, MountTable.tail_of(place.file, mount.root))
        out[#out + 1] = name
      elseif within(mount.root, place.file) then
        out[#out + 1] = mount.point
      end
    end
    return out
  end
  local sought: mut {Sought} = {}
  -- Records a source behind the file system `from` is on.
  local function behind(from: Holding, dev: string, file: string, source: string, exact: boolean, nearest: boolean)
    if from.through[dev] ~= nil then return end
    local place: Place = { dev = dev, file = file }
    -- Keyed by each file system that names it, because one file system's name may still lead to the place while
    -- another's leads elsewhere.
    local named = place_key(from.place.dev, source)
    sought[#sought + 1] = { source = named, path = source, place = place, exact = exact, nearest = nearest }
    add({ place = place, through = passed(from, from.place.dev), behind = true, copied = false, crossed = false,
      exact = exact })
  end
  -- Records `file` on `source`'s file system as showing `from`'s place.
  local function shows(from: Holding, source: Source, file: string, by_name: boolean)
    if source.dev == from.place.dev or from.through[source.dev] ~= nil then return end
    add({ place = { dev = source.dev, file = file }, through = passed(from, source.dev), behind = from.behind,
      copied = from.copied or (from.behind and not source.written), crossed = from.crossed or by_name })
  end
  -- A cap also holds the mounts beneath it, except those that hide a file or directory of it: devices such as
  -- /dev/null, and the empty mounts systemd keeps for that.
  local own = place_of(at, shown.by_point)
  if own ~= nil then
    add({ place = own, through = {}, behind = false, copied = false, crossed = false })
  end
  for point, here in pairs(shown.by_point) do
    if point ~= at and within(point, at) then
      local st, _ = sys.lstat(point)
      local mount = here[#here]!
      local empty = mount.root:find("/systemd/inaccessible/", 1, true) ~= nil
      if not empty and (st == nil or (st.kind ~= "char" and st.kind ~= "block")) then
        add({ place = { dev = mount.dev, file = mount.root }, through = {}, behind = false, copied = false,
          crossed = false })
      end
    end
  end
  local i = 1
  while i <= #found do
    local from = found[i]!
    local tail = MountTable.tail_of(from.place.file, "/")
    local sources = shown.sources[from.place.dev] or {}
    -- A file system that keeps a file by another name than it shows (an encrypted one) holds it somewhere in its source.
    local kept = false
    for _, source in ipairs(sources) do
      if not kept and source.kind ~= "overlay" then
        local st, _ = sys.lstat(MountTable.joined(source.path, tail))
        kept = st ~= nil
      else
        kept = true
      end
    end
    for _, source in ipairs(sources) do
      if source.is_file or not kept then
        behind(from, source.place.dev, source.place.file, source.path, source.is_file, source.nearest)
      else
        behind(from, source.place.dev, MountTable.joined(source.place.file, tail), MountTable.joined(source.path, tail), true, source.nearest)
        if source.kind ~= "overlay" then
          local place = place_of(MountTable.joined(source.path, tail), shown.by_point)
          if place ~= nil then
            behind(from, place.dev, place.file, MountTable.joined(source.path, tail), true, true)
          end
        end
      end
    end
    i = i + 1
  end
  i = 1
  while i <= #found do
    local from = found[i]!
    local place = from.place
    for _, source in ipairs(shown.beneath[place_key(place.dev, place.file)] or {}) do
      shows(from, source, "/", false)
    end
    local above = place.file
    while above:sub(1, 1) == "/" and above ~= "/" do
      above = Fs.dirname(above)
      for _, source in ipairs(shown.at_place[place_key(place.dev, above)] or {}) do
        shows(from, source, MountTable.joined("/", MountTable.tail_of(place.file, above)), false)
      end
    end
    if fuse[1] ~= nil and not from.crossed then
      for _, name in ipairs(names(place)) do
        for _, source in ipairs(fuse) do
          if within(source.path, name) then
            shows(from, source, "/", true)
          elseif within(name, source.path) then
            shows(from, source, MountTable.joined("/", MountTable.tail_of(name, source.path)), true)
          end
        end
      end
    end
    i = i + 1
  end
  local out: mut {Alias} = {}
  -- The places whose files are read by some name: a mount that shows what is hidden there shows another directory.
  local is_read: mut {string:boolean} = {}
  for _, each in ipairs(found) do
    -- The cap's own are read with it.
    if not each.behind then is_read[place_key(each.place.dev, each.place.file)] = true end
    for _, name in ipairs(names(each.place)) do
      if not within(name, at) then
        -- A mount made later may show something else by the name.
        local here = place_of(name, shown.by_point)
        local shows_it = here ~= nil and here.dev == each.place.dev and within(here.file, each.place.file)
        local made_of = each.behind and not each.copied and shows_it
        out[#out + 1] = { path = name, copied = each.copied, made_of = made_of,
          exact = each.exact ~= false }
        -- A bind of a part of it shows that part alone.
        if made_of and here!.file == each.place.file then
          is_read[place_key(each.place.dev, each.place.file)] = true
        end
      end
    end
  end
  -- The sources that may be where no name reads them.
  local lost: mut {string:boolean} = {}
  for _, each in ipairs(sought) do
    if each.nearest and is_read[place_key(each.place.dev, each.place.file)] == nil then
      lost[each.source] = true
    end
  end
  local unseen: mut {Unseen} = {}
  for _, each in ipairs(sought) do
    if each.exact and lost[each.source] == true and is_read[place_key(each.place.dev, each.place.file)] == nil then
      unseen[#unseen + 1] = { path = each.path, dev = each.place.dev }
    end
  end
  return out, unseen
end

return CapAliases
