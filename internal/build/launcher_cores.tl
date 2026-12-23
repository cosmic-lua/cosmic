--- What removes the cores no start used from the launcher's cache ([`internal.build.launcher`]), by the age and the way
--- of [`internal.build.retire`].

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local host_holders = require("internal.build.host_holders")
local holders = require("internal.cosmic.holders")
local retire = require("internal.build.retire")

local record launcher_cores
end

--- A core's name in the launcher's cache ([`internal.build.launcher`]'s `cosmic_key`).
local CORE <const> = "^core%-%d+%-%d+%-%d+%-" .. ("%x"):rep(64) .. "$"

--- What a start writes in that cache under a name of mktemp's, and removes: one left is a killed start's.
local STAGED <const>: {string} = { "^%.core%.%w+$", "^%.stub%.%w+$", "^%.verified%.%w+$", "^%.repair%-owner%.%w+$" }

--- Removes from `leaf`, the launcher's cache of cores, each core but `keep` that no start used for thirty days before
--- `now` and that no live process holds ([`host_holders.all`], by `procs`), with its stamp, and what killed starts left as
--- old. A core is used at the date of its stamp, which core/startup.c sets once a day (`stamp_date`), or at its own
--- where that is later. A release from before that leaves the date the stamp was made at, and a start by another user
--- (root) dates nothing and cannot be seen here: such a program goes on, as its core's file stays while it runs, and
--- the next start extracts the core again. Where what is held cannot be told, every core stays. Only a leaf that is
--- this user's, and that no one else can write, is looked at, and only where a pass is due. Returns the names it
--- removed.
function launcher_cores.retire(leaf: string, keep: string, now: integer, procs?: string): {string}
  local removed: mut {string} = {}
  local own, _ = sys.lstat(leaf)
  if own == nil or own.kind ~= "dir" or own.uid ~= sys.getuid() or (own.mode & 0x12) ~= 0 then
    return removed
  end
  if not retire.begin(leaf .. "/" .. retire.PASS, now) then return removed end
  local asker = host_holders.asker(procs)
  --- Whether no live process holds `path`, as far as can be told.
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
      -- Asked again once the core is aside: a start since dated the stamp, and one by a release that dates none goes on
      -- without its file.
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
