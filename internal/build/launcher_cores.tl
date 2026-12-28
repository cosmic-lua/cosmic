--- Removes unused cores from the launcher's cache ([`internal.build.launcher`]), using the age and method of
--- [`internal.build.retire`].

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local host_holders = require("internal.build.host_holders")
local holders = require("internal.cosmic.holders")
local retire = require("internal.build.retire")

local record launcher_cores
end

--- A core's name in the launcher's cache ([`internal.build.launcher`]'s `cosmic_key`).
local CORE <const> = "^core%-%d+%-%d+%-%d+%-" .. ("%x"):rep(64) .. "$"

--- Patterns for temporary files that a start creates in the cache with mktemp and removes. Any file left behind is
--- from a killed start.
local STAGED <const>: {string} = { "^%.core%.%w+$", "^%.stub%.%w+$", "^%.verified%.%w+$", "^%.repair%-owner%.%w+$" }

--- Removes from `leaf` (the launcher's cache of cores) each core except `keep` that no start used in the thirty days
--- before `now` and that no live process holds ([`host_holders.all`], using `procs`). Removes the stamp of each such
--- core with it, and any equally old files left by killed starts. A core is considered used at the date of its stamp,
--- which core/startup.c sets once a day (`stamp_date`), or at its own date if that is later. An older release leaves
--- the stamp's creation date, and a start by another user (root) sets no date and cannot be seen here. Such a program
--- continues to run because its core file stays while it runs, and the next start extracts the core again. If live
--- holders cannot be determined, every core stays. Inspects `leaf` only if it is owned by the current user, is not
--- writable by anyone else, and a pass is due. Returns the removed names.
function launcher_cores.retire(leaf: string, keep: string, now: integer, procs?: string): {string}
  local removed: mut {string} = {}
  local own, _ = sys.lstat(leaf)
  if own == nil or own.kind ~= "dir" or own.uid ~= sys.getuid() or (own.mode & 0x12) ~= 0 then
    return removed
  end
  if not retire.begin(leaf .. "/" .. retire.PASS, now) then return removed end
  local asker = host_holders.asker(procs)
  --- Returns true if live holders can be determined and no live process holds `path`.
  local function free(path: string): boolean
    local held = host_holders.held(asker)
    return held ~= nil and holders.holder_of(path, held) == nil
  end
  local names, _ = Fs.list(leaf)
  for _, name in ipairs(names or {}) do
    local path = leaf .. "/" .. name
    local aside = retire.aside_of(name)
    local age = retire.age_of(path, now)
    local old = age ~= nil and age > retire.KEPT_S
    if aside ~= nil then
      if aside.name:find(CORE) ~= nil and retire.abandoned(leaf, name, now) ~= nil and free(path) then
        local _, _ = Fs.remove(path)
      end
    elseif old and name ~= keep and name:find(CORE) ~= nil then
      local stamp = leaf .. "/.verified-" .. name
      -- Checked again after the core is moved aside: a start since the first check may have dated the stamp, and a
      -- start by a release that does not update stamps continues without its file.
      local function unused(_at: string): boolean
        local stamped = retire.age_of(stamp, now)
        return stamped == nil or stamped > retire.KEPT_S
      end
      if unused(path) and free(path) and retire.went(path, unused) then
        local _, _ = Fs.remove(stamp)
        removed[#removed + 1] = name
      end
    elseif old then
      local of = name:match("^%.verified%-(.+)$")
      local left = false
      if of ~= nil and of:find(CORE) ~= nil then
        local there, _, errno = sys.lstat(leaf .. "/" .. of)
        left = there == nil and errno == sys.ENOENT
      end
      for _, pattern in ipairs(STAGED) do
        left = left or name:find(pattern) ~= nil
      end
      if left then
        local _, _ = Fs.remove(path)
      end
    end
  end
  return removed
end

return launcher_cores
