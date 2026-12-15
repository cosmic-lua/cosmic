--- How long the build directories under `$XDG_CACHE_HOME/cosmic/trees`
--- (or `COSMIC_BUILD_HOME`) live, and the one place that removes them.
---
--- The rule is the one the shared caches' rows follow
--- ([`internal.build.shared_compiles`], [`internal.build.shared_verdicts`]): what no run
--- has used in thirty days goes, and so does what was built for a
--- checkout that is gone. A build directory's use is the
--- modification time of its `used` file ([`internal.build.paths`]' [`Layout.used`]),
--- which [`internal.build.paths`]' `prepare` sets for every run that builds,
--- tests or opens the working database there. Each worktree, and each
--- project a test builds outside a sandbox's scratch directory, keeps a
--- directory that outlives the tree it was made for; nothing in it but
--- the tree's own projection, tool and stores, all made again by a build.
---
--- A pass runs in the `cosmic test` that holds its own checkout's
--- rebuild lock, at most once a day per base, and removes a sibling
--- directory only when every one of these holds:
---
--- - its name is a SHA-256 in lower-case hex, and it is a directory (not a
---   link) of this user's, holding a build's files, in the base the
---   caller's own directory is in, which is this user's and writable by no
---   one else;
--- - its `used` file is a regular file last modified over thirty days
---   ago, or it names a checkout that is gone ([`orphaned`]).
---   It is read again once the lock is held;
--- - its rebuild lock ([`internal.build.rebuild_lock`]) is taken, so no run is
---   building, testing or writing there, and stays held to the end;
--- - the directory is renamed aside before anything is removed, and put
---   back if a use was recorded or its checkout came back in the
---   meantime, so a run that records its use before the pass reads it is
---   never pruned.
---
--- A record written before records named their root, one a pass
--- dated, or one written in another view of the file system names none,
--- and its directory waits out its thirty days.
---
--- A directory without a `used` file that holds a build's files is not
--- removed, only dated from now, so one made before the rule began lives
--- thirty days from the first pass that sees it. Nothing else in the
--- base is touched, and a removal never follows a link
--- ([`Fs.remove_tree`]).
---
--- A pass also removes the checkout `cosmic test --bench --against
--- <commit>` writes into the caller's own directory ([`internal.build.test_against`]),
--- `against/`, where no compare has used it in thirty days: the
--- modification time of its stamp, `against.commit`, which each compare
--- against a commit sets; or at once where the stamp is gone, a write
--- that did not finish, which the next compare makes again. It takes the compare's lock, `against.lock`,
--- without waiting, and sets the checkout aside before removing it. The
--- checkout's own build directory is then one whose checkout is gone, and
--- goes as such. This removal is not held to the pass's five seconds; it
--- comes at most once a day.
---
--- A pass stops starting removals after five seconds and runs again at
--- the next `cosmic test`, so one run is not held up by a base of many
--- large directories; it spares its base for a day only once it has
--- walked all of it.

-- TODO: close the window between a run's `prepare` and its taking the
-- lock, in which a pass that read the record before the run wrote it
-- moves the directory aside and the run's lock file cannot be opened
-- (the run fails with a missing file, and is run again): take the lock
-- inside `prepare` and check the locked file is still the directory's
-- own, once a caller of `prepare` that takes no lock (a verb that only
-- opens the working database) can hold one.
-- TODO: keep a directory a run uses without the rebuild lock for over
-- thirty days (a tool left running, with no other `cosmic` run in the
-- checkout) by recording its use again while it runs, once a verb has a
-- loop to record it in: the directory is removed from under it as a
-- file is from under a process that has it open, and the next build
-- makes it again.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")
local rebuild_lock = require("internal.build.rebuild_lock")

local record cache_lifetime
  --- What a pass did.
  record Report
    --- The build directories it removed.
    removed: mut {string}
    --- The commit checkouts of compares it removed ([`prune_against`]).
    checkouts: mut {string}
    --- The directories it left because a run held their lock.
    busy: mut {string}
    --- What it could not do, one line each; a failure keeps what it
    --- touched.
    troubles: mut {string}
    --- Whether it began: not when the base was pruned in the day before.
    mut ran: boolean
  end
end

--- Thirty days, in seconds: the same age the shared caches' rows keep
--- ([`internal.build.shared_compiles`]'s `kept_ns`).
local kept_s <const> = 30 * 24 * 3600

--- How long a pass spares its base after the one before.
local spared_s <const> = 24 * 3600

--- Where a build directory is set aside to be removed: its name and this.
local aside_infix <const> = ".pruning-"

--- How long a pass goes on starting removals.
local budget_ns <const> = Clock.seconds(5)

--- The file whose modification time dates the last pass over a base.
local pass_name <const> = ".pruned"

--- Whether `name` is a build directory's: [`internal.build.paths`]' `in_home`
--- names it by a SHA-256 in lower-case hex.
local function named(name: string): boolean
  return #name == 64 and name:find("^[0-9a-f]+$") ~= nil
end

--- What `path` is, without following a link; nil where there is nothing,
--- or nothing that can be looked at.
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

--- The age of the record of use at `path`: stale when it is a regular
--- file last modified more than `kept_s` before `now`, recent when not,
--- missing where there is none, and odd for anything else (a link, a
--- directory), or what cannot be looked at, or is dated after `now`.
local function age(path: string, now: integer): Age
  local st, _, errno = sys.lstat(path)
  if st == nil then
    if errno == sys.ENOENT then return "missing" end
    return "odd"
  end
  if st.kind ~= "file" or st.mtime > now then return "odd" end
  return if now - st.mtime > kept_s then "stale" else "recent" end
end

--- Whether the record of use at `path` ([`internal.build.paths`]' `record`), in
--- the build directory `name`, names a checkout that is gone: it was
--- written in this process's view, it names a root whose SHA-256 is
--- `name`, the directory that held the root is there on the device it
--- was on, and nothing is at the root. A volume not mounted, a directory
--- above the root that is gone or cannot be searched, or a root that
--- cannot be looked at for another reason is not gone.
local record Viewing
  --- The view a pass judges records in ([`internal.build.paths`]' `view`).
  mut current: string
end
local viewing: Viewing = { current = "" }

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

--- Whether the build directory `name`'s record of use at `path` lets a
--- pass remove it at `now`: stale, or recent but naming a checkout that
--- is gone.
local function expired(path: string, name: string, now: integer): boolean
  local dated = age(path, now)
  return dated == "stale" or (dated == "recent" and orphaned(path, name))
end

--- Whether `directory` holds anything a build writes, which only a
--- build directory does ([`internal.build.paths`]' `Layout`).
local function built(layout: build_paths.Layout): boolean
  for _, path in ipairs({ layout.lock, layout.projection, layout.working, layout.bin }) do
    if look(path) ~= nil then return true end
  end
  return false
end

--- Removes `path`, a build directory under the held `lock`.
local function remove(path: string, name: string, base: string, now: integer,
                      report: cache_lifetime.Report)
  -- Read again under the lock: a run may have recorded its use since.
  if not expired(build_paths.under(path).used, name, now) then return end
  local aside = base .. "/" .. name .. aside_infix .. tostring(sys.getpid())
  local moved, move_why = Fs.rename(path, aside)
  if not moved then
    local said = tostring(move_why)
    report.troubles[#report.troubles + 1] = said
    return
  end
  -- A run that recorded its use after the check above, and has not yet
  -- taken the lock, or a checkout made again at the root, is given its
  -- directory back.
  if not expired(build_paths.under(aside).used, name, now) then
    local back, back_why = Fs.rename(aside, path)
    if not back then
      local said = tostring(back_why)
      report.troubles[#report.troubles + 1] = said
    end
    return
  end
  local gone, gone_why = Fs.remove_tree(aside)
  if not gone then
    local said = tostring(gone_why)
    report.troubles[#report.troubles + 1] = said
    return
  end
  report.removed[#report.removed + 1] = path
end

--- One entry of the base, a candidate by its name.
local function consider(base: string, name: string, now: integer,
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

--- A directory set aside by a pass that ended before it removed it:
--- removed if its record of use is stale, names a checkout that is gone,
--- or is missing (a removal that began takes it first), as the pass
--- would have.
local function sweep(base: string, name: string, now: integer, report: cache_lifetime.Report)
  local path = base .. "/" .. name
  local st = look(path)
  if st == nil or st.kind ~= "dir" or st.uid ~= sys.getuid() then return end
  local used = build_paths.under(path).used
  if age(used, now) ~= "missing" and not expired(used, name:sub(1, 64), now) then return end
  local gone, gone_why = Fs.remove_tree(path)
  if gone then
    report.removed[#report.removed + 1] = path
  else
    local said = tostring(gone_why)
    report.troubles[#report.troubles + 1] = said
  end
end

--- Removes `own`/against, the checkout a compare against a commit wrote, where its stamp is stale, under the
--- compare's lock, and any such checkout a pass set aside and did not finish removing.
local function prune_against(own: string, now: integer, report: cache_lifetime.Report)
  local names, _ = Fs.list(own)
  if names == nil then return end
  for _, name in ipairs(names) do
    if name:find("^against" .. aside_infix:gsub("%p", "%%%0") .. "%d+$") ~= nil then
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
  -- A checkout with no stamp is one a compare began to write and did not finish: it is written again.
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
    local aside = checkout .. aside_infix .. tostring(sys.getpid())
    local moved, move_why = Fs.rename(checkout, aside)
    if not moved then
      local said = tostring(move_why)
      report.troubles[#report.troubles + 1] = said
    else
      local gone, gone_why = Fs.remove_tree(aside)
      if gone then
        report.checkouts[#report.checkouts + 1] = checkout
      else
        local said = tostring(gone_why)
        report.troubles[#report.troubles + 1] = said
      end
    end
  end
  local _, _ = sys.close(fd)
end

--- Prunes the build directories beside `own`, the one a run of this
--- checkout holds the lock of ([`rebuild_lock.hold`]), as the rules above
--- say, at `now` (default the present), starting no removal after `budget`
--- nanoseconds (default five seconds), judging records of use in `view`
--- (default this process's, [`internal.build.paths`]' `view`). Never removes `own`, only the checkout a compare
--- wrote in it.
function cache_lifetime.prune(own: string, now?: integer, budget?: integer, view?: string): cache_lifetime.Report
  local report: cache_lifetime.Report = { removed = {}, checkouts = {}, busy = {}, troubles = {}, ran = false }
  viewing.current = view or build_paths.view()
  now = now or (Clock.now_ns() // 1000000000)
  local base = Fs.dirname(own)
  local base_stat = look(base)
  if base_stat == nil or base_stat.kind ~= "dir" or base_stat.uid ~= sys.getuid() or
      base_stat.mode & 0x12 ~= 0 then
    return report
  end
  local pass = base .. "/" .. pass_name
  local last = look(pass)
  if last ~= nil and last.kind == "file" and now - last.mtime >= 0 and now - last.mtime < spared_s then
    return report
  end
  local names, list_why = Fs.list(base)
  if names == nil then
    report.troubles[1] = tostring(list_why)
    return report
  end
  report.ran = true
  prune_against(own, now, report)
  local own_name = Fs.basename(own)
  local started_ns = Clock.monotonic_ns()
  local finished = true
  for _, name in ipairs(names) do
    if Clock.monotonic_ns() - started_ns >= (budget or budget_ns) then
      finished = false
      break
    end
    if named(name) and name ~= own_name then
      consider(base, name, now, report)
    elseif named(name:sub(1, 64)) and name:sub(65):find("^" .. aside_infix:gsub("%p", "%%%0") .. "%d+$") ~= nil then
      sweep(base, name, now, report)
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
