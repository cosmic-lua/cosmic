--- Controls how long build directories under `$XDG_CACHE_HOME/cosmic/trees` (or `COSMIC_BUILD_HOME`) live.
--- `cosmic cache clean` ([`internal.build.cache_places`]) removes them when asked, whatever their age.
---
--- The rule matches [`internal.build.retire`]: a directory goes if no run has used it in thirty days, or if its
--- checkout is gone. A build directory's last use is the modification time of its `used` file
--- ([`internal.build.paths`]' [`Layout.used`]). [`internal.build.paths`]' `prepare` updates it on every run that
--- builds, tests or opens the working database there. Each worktree, and each project a test builds outside a
--- sandbox's scratch directory, keeps a build directory that outlives its tree. It holds only the tree's projection,
--- tool and stores, which a build can recreate.
---
--- A pass runs during a `cosmic test` that holds its own checkout's rebuild lock, at most once a day per base. It
--- removes a sibling directory only if all of these hold:
---
--- - its name is a lower-case hex SHA-256. It is a directory (not a link) owned by this user, holds build files, and
---   sits in the same base as the caller's own directory (which is also owned by this user and writable by no one
---   else).
--- - its `used` file is a regular file last modified over thirty days ago, or names a checkout that is gone
---   ([`orphaned`]). The pass reads it again once the lock is held.
--- - its rebuild lock ([`internal.build.rebuild_lock`]) is taken and held to the end, so no run is building, testing
---   or writing there.
--- - no live process has the directory open, or runs or has open a file in it ([`host_holders.all`]). A tool left
---   running for weeks with no other run in its checkout reads its modules from there. If process holders cannot be
---   determined, every directory stays.
--- - the directory is renamed aside before anything is removed, under the lock that a run uses to record its use
---   ([`internal.build.paths`]' `gate`). A run that has prepared its directory therefore keeps it, both before taking
---   the rebuild lock and if it takes no rebuild lock. Because an older tool does not take `gate`, the pass reads the
---   directory again once it is aside, and puts it back if a use was recorded or its checkout came back in the
---   meantime.
---
--- A directory waits out its thirty days if its `used` record names no root: an older record, a record dated by a
--- pass, or a record written in another view of the file system.
---
--- A directory without a `used` file that holds build files is not removed. Instead, the pass dates it from now, so
--- it lives thirty days from the first pass that sees it. Nothing else in the base is touched, and a removal never
--- follows a link ([`Fs.remove_tree`]).
---
--- A pass also removes the checkout `cosmic test --bench --against
--- <commit>` writes into the caller's own directory ([`internal.build.test_against`]),
--- `against/`, if no compare has used it in thirty days. Use is measured by the modification time of
--- `against.commit`, which each compare against a commit sets. If `against.commit` is missing (from an unfinished
--- write that the next compare will redo), the pass removes `against/` immediately. It takes the compare's lock,
--- `against.lock`, without waiting and sets the checkout aside before removing it. The checkout's own build directory
--- then belongs to a missing checkout and is removed accordingly. This removal is not limited by the pass's
--- five-second budget, and runs at most once a day.
---
--- A pass stops starting removals after five seconds, excluding the time spent checking which processes hold files,
--- and runs again at the next `cosmic test` so one run is not held up by many large directories. It spares its base
--- for a day only after walking all of it.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")
local rebuild_lock = require("internal.build.rebuild_lock")
local retire = require("internal.build.retire")
local host_holders = require("internal.build.host_holders")
local holders = require("internal.cosmic.holders")

local record cache_lifetime
  --- What a pass did.
  record Report
    --- The build directories it removed.
    removed: mut {string}
    --- Compare commit checkouts removed ([`prune_against`]).
    checkouts: mut {string}
    --- Directories left because a run held their lock or a process held a file in them.
    busy: mut {string}
    --- Operations that failed, one line each. A failure keeps what it touched.
    troubles: mut {string}
    --- True if the pass ran, or false if the base was pruned within the last day.
    mut ran: boolean
  end
end

--- How long a pass goes on starting removals.
local budget_ns <const> = Clock.seconds(5)

--- The file whose modification time dates the last pass over a base.
local pass_name <const> = ".pruned"

--- Returns true if `name` is a valid build directory name (a lower-case hex SHA-256, as produced by
--- [`internal.build.paths`]' `in_home`).
local function named(name: string): boolean
  return #name == 64 and name:find("^[0-9a-f]+$") ~= nil
end

--- Returns stat info for `path` without following a link, or nil if `path` does not exist or cannot be inspected.
local function look(path: string): sys.Stat?
  local st, _ = sys.lstat(path)
  return st
end

--- How old a record of use is.
local enum Age
  "stale"
  "recent"
  "missing"
  "odd"
end

--- Returns the age of the record of use at `path` relative to `now`. Returns "stale" if it is a regular file last
--- modified more than thirty days before `now`, "recent" if newer, "missing" if absent, and "odd" for anything else
--- (a link, a directory, an unreadable entry, or a date after `now`).
local function age(path: string, now: integer): Age
  local st, _, errno = sys.lstat(path)
  if st == nil then
    if errno == sys.ENOENT then return "missing" end
    return "odd"
  end
  if st.kind ~= "file" or st.mtime > now then return "odd" end
  return if now - st.mtime > retire.KEPT_S then "stale" else "recent" end
end

local record Viewing
  --- The view a pass judges records in ([`internal.build.paths`]' `view`).
  mut current: string
end
local viewing: Viewing = { current = "" }

--- Returns true if the record of use at `path` ([`internal.build.paths`]' `record`), in the build directory `name`,
--- names a checkout that is gone. All of these must hold: the record was written in this process's view, its root has
--- SHA-256 `name`, the directory that held the root still exists on the same device, and nothing exists at the root.
--- A checkout is not considered gone if its volume is unmounted, a directory above the root is missing or cannot be
--- searched, or the root cannot be inspected for another reason.
local function orphaned(path: string, name: string): boolean
  local text, _ = Fs.read(path)
  if text == nil then return false end
  local view, root, device = text:match("^([^\n]+)\n(/[^\n]*)\n(%d+)$")
  if view == nil or root == nil or device == nil or view == "" or view ~= viewing.current or Hash.hex_sha256(root) ~= name then
    return false
  end
  local parent, _ = sys.stat(Fs.dirname(root))
  if parent == nil or parent.kind ~= "dir" or tostring(parent.dev) ~= device then return false end
  local _, _, errno = sys.lstat(root)
  return errno == sys.ENOENT
end

--- Returns true if the record of use at `path` allows removing build directory `name` at `now`: the record is stale,
--- or recent but names a checkout that is gone.
local function expired(path: string, name: string, now: integer): boolean
  local dated = age(path, now)
  return dated == "stale" or (dated == "recent" and orphaned(path, name))
end

--- Returns true if the directory of `layout` ([`internal.build.paths`]' `Layout`) holds anything a build writes,
--- which only a build directory does.
local function built(layout: build_paths.Layout): boolean
  for _, path in ipairs({ layout.lock, layout.projection, layout.working, layout.bin }) do
    if look(path) ~= nil then return true end
  end
  return false
end

--- Removes `path`, a build directory under the held `lock`.
local function remove(path: string, name: string, base: string, now: integer,
                      report: cache_lifetime.Report)
  local gate = build_paths.gate(base, "exclusive")
  if gate == nil then
    report.busy[#report.busy + 1] = path
    return
  end
  local aside, why: string?, string = nil, ""
  -- Read again under the gate: a run may have recorded its use since.
  if expired(build_paths.under(path).used, name, now) then
    aside, why = retire.set_aside(path, function(at: string): boolean
      return expired(build_paths.under(at).used, name, now)
    end)
  end
  local _, _ = sys.close(gate)
  if aside ~= nil then
    local gone, gone_why = Fs.remove_tree(aside)
    if gone then
      report.removed[#report.removed + 1] = path
    else
      why = tostring(gone_why)
    end
  end
  if why ~= "" then report.troubles[#report.troubles + 1] = why end
end

--- Evaluates one candidate entry in `base`, matched by its name.
local function consider(base: string, name: string, now: integer, asker: host_holders.Asker,
                        report: cache_lifetime.Report)
  local path = base .. "/" .. name
  local st = look(path)
  if st == nil or st.kind ~= "dir" or st.uid ~= sys.getuid() then return end
  local layout = build_paths.under(path)
  local dated = age(layout.used, now)
  if dated == "missing" then
    if built(layout) then
      local _, _ = Fs.write(layout.used, "", 0x180)
    end
    return
  end
  if not expired(layout.used, name, now) then return end
  if not built(layout) then return end
  -- Before the lock: a run in that checkout would wait for the answer.
  local held = host_holders.held(asker)
  if held == nil or holders.holder_of(path, held) ~= nil then
    report.busy[#report.busy + 1] = path
    return
  end
  local lock, lock_why = rebuild_lock.claim(path)
  if lock == nil then
    if lock_why == "" then
      report.busy[#report.busy + 1] = path
    else
      report.troubles[#report.troubles + 1] = lock_why
    end
    return
  end
  local _held <close> = lock
  remove(path, name, base, now, report)
end

--- Removes a directory set aside by a pass that ended before removing it. Removes the directory if no process holds
--- it and its record of use is stale, names a checkout that is gone, or is missing (a removal that began deletes the
--- record first).
local function sweep(base: string, name: string, now: integer, asker: host_holders.Asker, report: cache_lifetime.Report)
  local path = base .. "/" .. name
  local st = look(path)
  if st == nil or st.kind ~= "dir" or st.uid ~= sys.getuid() then return end
  local used = build_paths.under(path).used
  if age(used, now) ~= "missing" and not expired(used, name:sub(1, 64), now) then return end
  local held = host_holders.held(asker)
  if held == nil or holders.holder_of(path, held) ~= nil then return end
  local gone, gone_why = Fs.remove_tree(path)
  if gone then
    report.removed[#report.removed + 1] = path
  else
    local said = tostring(gone_why)
    report.troubles[#report.troubles + 1] = said
  end
end

--- Removes `own`/against (the checkout written by a compare against a commit) under the compare's lock if its stamp
--- is stale. Also removes any such checkout that a pass set aside and did not finish removing.
local function prune_against(own: string, now: integer, report: cache_lifetime.Report)
  local names, _ = Fs.list(own)
  if names == nil then return end
  for _, name in ipairs(names) do
    local left = retire.aside_of(name)
    if left ~= nil and left.name == "against" then
      local path = own .. "/" .. name
      local st = look(path)
      if st ~= nil and st.kind == "dir" and st.uid == sys.getuid() then
        local gone, gone_why = Fs.remove_tree(path)
        if not gone then
          local said = tostring(gone_why)
          report.troubles[#report.troubles + 1] = said
        end
      end
    end
  end
  local checkout = own .. "/against"
  local st = look(checkout)
  if st == nil or st.kind ~= "dir" or st.uid ~= sys.getuid() then return end
  local stamp = own .. "/against.commit"
  -- A checkout with no stamp is from an unfinished write and will be written again.
  local dated = age(stamp, now)
  if dated ~= "stale" and dated ~= "missing" then return end
  local fd, open_why = sys.open(own .. "/against.lock", sys.O_RDWR | sys.O_CREAT, 0x180)
  if fd == nil then
    report.troubles[#report.troubles + 1] = own .. "/against.lock: " .. open_why
    return
  end
  local held, _ = sys.flock(fd, "exclusive", 0)
  if not held then
    report.busy[#report.busy + 1] = checkout
    local _, _ = sys.close(fd)
    return
  end
  -- Read again under the lock: a compare may have used it since.
  dated = age(stamp, now)
  if dated == "stale" or dated == "missing" then
    local _, _ = Fs.remove(stamp)
    local gone, gone_why = retire.remove(checkout, function(_at: string): boolean return true end)
    if gone == true then
      report.checkouts[#report.checkouts + 1] = checkout
    elseif gone == nil then
      report.troubles[#report.troubles + 1] = gone_why
    end
  end
  local _, _ = sys.close(fd)
end

--- Prunes the build directories beside `own` (the directory locked by this run with [`rebuild_lock.hold`]) according
--- to the rules above. `now` defaults to the current time. The pass goes on to no further directory after `budget`
--- nanoseconds (defaults to five seconds), not counting the time it takes to find which processes hold files. The
--- budget does not limit the removal of the compare checkout. `view` sets the view for judging records of use
--- (defaults to this process's [`internal.build.paths`]' `view`), and process holders are judged using `procs`
--- ([`host_holders.all`]). Never removes `own`, only the compare checkout inside it.
function cache_lifetime.prune(own: string, now?: integer, budget?: integer, view?: string,
                              procs?: string): cache_lifetime.Report
  local report: cache_lifetime.Report = { removed = {}, checkouts = {}, busy = {}, troubles = {}, ran = false }
  viewing.current = view or build_paths.view()
  now = now or (Clock.now_ns() // 1000000000)
  local base = Fs.dirname(own)
  local base_stat = look(base)
  if base_stat == nil or base_stat.kind ~= "dir" or base_stat.uid ~= sys.getuid() or
      (base_stat.mode & 0x12) ~= 0 then
    return report
  end
  local pass = base .. "/" .. pass_name
  if not retire.due(pass, now) then return report end
  local names, list_why = Fs.list(base)
  if names == nil then
    report.troubles[1] = tostring(list_why)
    return report
  end
  report.ran = true
  prune_against(own, now, report)
  local own_name = Fs.basename(own)
  local asker = host_holders.asker(procs)
  local started_ns = Clock.monotonic_ns()
  local finished = true
  for _, name in ipairs(names) do
    local aside = retire.aside_of(name)
    if Clock.monotonic_ns() - started_ns - asker.took_ns >= (budget or budget_ns) then
      finished = false
      break
    end
    if named(name) and name ~= own_name then
      consider(base, name, now, asker, report)
    elseif aside ~= nil and named(aside.name) then
      sweep(base, name, now, asker, report)
    end
  end
  if finished then
    local written, write_why = Fs.write(pass, "", 0x180)
    if not written then
      local said = tostring(write_why)
      report.troubles[#report.troubles + 1] = said
    end
  end
  return report
end

return cache_lifetime
