--- Whether the kernel can hold a policy's caps against what its grants reach: [`cosmic.sandbox`]'s `caps_unreached`.

local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")
local named_beneath = rules.named_beneath
local within = rules.within
local MountTable = require("cosmic.sandbox.mount_table")
local CapAliases = require("cosmic.sandbox.cap_aliases")
local CapLinks = require("cosmic.sandbox.cap_links")
local type Alias = CapAliases.Alias
local type Unseen = CapAliases.Unseen
local type Shown = CapAliases.Shown

local record Caps
end

--- Returns true if `grant` gives a letter that `cap` leaves out, ignoring `w` and `c` when writes are `copied`
--- ([`Alias`]).
local function gives_more(grant: rules.Path, cap: rules.Cap, copied: boolean): boolean
  for letter in grant.letters:gmatch(".") do
    if not cap.letters:find(letter, 1, true) and not (copied and (letter == "w" or letter == "c")) then
      return true
    end
  end
  return false
end

--- Returns why another grant that gives more than a cap reaches a directory that a grant shows from elsewhere
--- (`from`) at or beneath the cap's name, either by its own name or by another mount's (`shown`), or nil. The cap
--- holds that directory only where the first grant shows it. A cap on the reached name that gives no more holds it
--- there too.
local function shown_source_meets_cap(grants: {rules.Path}, names: {string}, reals: {string}, caps: {rules.Cap},
                                      shown: Shown, named: function(string): string): string?
  for i, path in ipairs(names) do
    if reals[i] ~= path then
      for _, cap in ipairs(caps) do
        local at = named(cap.at_most)
        local source: string? = nil
        if within(at, path) then
          source = MountTable.joined(reals[i]!, MountTable.tail_of(at, path))
        elseif within(path, at) then
          source = reals[i]
        end
        if source ~= nil then
          local places: mut {Alias} = { { path = source, copied = false, made_of = false, exact = true } }
          local aliases, _ = CapAliases.cap_aliases(source, shown)
          for _, alias in ipairs(aliases) do
            places[#places + 1] = alias
          end
          for _, alias in ipairs(places) do
            local place = alias.path
            local covered = false
            for _, other in ipairs(caps) do
              if within(place, named(other.at_most)) and not gives_more({ path = place, letters = other.letters }, cap, alias.copied) then
                covered = true
              end
            end
            for k, grant in ipairs(grants) do
              local meets = within(place, reals[k]!) or within(reals[k]!, place)
              -- A grant that shows it at the cap's name too is cut there, by the merge or by the cap's bind.
              local cut = within(names[k]!, at) or
                (within(at, names[k]!) and MountTable.joined(reals[k]!, MountTable.tail_of(at, names[k]!)) == place)
              if meets and not covered and not cut and gives_more(grant, cap, alias.copied) then
                return "grant \"" .. grant.path .. "\" reaches " .. place .. ", which grant \"" .. grants[i]!.path ..
                  "\" shows where cap \"" .. cap.at_most .. "\" holds it: a cap meets a grant by name; cap " .. place ..
                  " too, or give the grant no letter the cap leaves out"
              end
            end
          end
        end
      end
    end
  end
  return nil
end

--- Returns why the caps in `merged` cannot be enforced against what its grants reach, or nil if they can. A cap must
--- name an existing directory or file by its real path, with no link on the way. A bind or rule holds the file a name
--- reaches, not the name itself.
---
--- The merge matches caps to grants by name ([`rules.live_caps`]), but a Landlock rule or a bind holds the file a
--- grant reaches, including through a link or `from`. A grant would give back what a cap takes away if it grants a
--- letter the cap leaves out and reaches a capped file through any of these:
---
--- - A real path beneath or above a cap where the grant's name is not.
--- - Another mount of a capped directory: a bind of it, of a directory above it, or of what it holds (read from the
---   cap's device and directory in /proc/self/mountinfo), or an overlay, FUSE or loop mount that shows a path beneath
---   it.
--- - Another name (a hard link) of a capped file, granted itself or in a granted directory.
--- - The directory another grant shows at a cap's name (`from`).
---
--- Seatbelt holds grants and caps by their real paths, so macOS refuses only the hard link. A relative path is
--- resolved beneath `base`, the absolute directory the program runs in. Defaults to this process's working directory
--- if `base` is nil.
function Caps.unreached(merged: rules.Policy, base?: string): string?
  local here = base
  if here == nil then
    local real, trouble = sys.realpath(".")
    if real == nil then return "the working directory: " .. trouble end
    here = real
  end
  local function named(path: string): string return named_beneath(path, here) end
  local caps = rules.caps(merged)
  for _, cap in ipairs(caps) do
    local at = named(cap.at_most)
    local real, trouble = sys.realpath(at)
    if real == nil then
      return "cap \"" .. cap.at_most .. "\": " .. trouble .. "; a cap names what is there"
    end
    if real ~= at then
      return "cap \"" .. cap.at_most .. "\" is reached through a link, to " .. real ..
        "; name the real path, which is what a bind holds"
    end
  end
  if #caps == 0 then return nil end
  local grants = rules.paths(merged)
  local names: mut {string} = {}
  local reals: mut {string} = {}
  for _, grant in ipairs(grants) do
    local name = named(grant.path)
    local found, _ = sys.realpath(named(grant.from or grant.path))
    names[#names + 1] = name
    reals[#reals + 1] = found or name
  end
  if rules.on_macos() then
    return CapLinks.linked_name_meets_cap(grants, names, reals, caps, {}, {}, {}, named)
  end
  -- A bind of a cap, of a directory above it, or of what it holds, or a mount from a path beneath it, shows the
  -- capped files at another name that the merge does not match. A grant on that name or above it reaches those files
  -- with its own letters, unless a cap on that name gives no more and holds it there too. If the mounts cannot be
  -- read, nothing is known about them, so the caps are not treated as held.
  local mounts = MountTable.mounts_of()
  if mounts == nil then
    return "cap \"" .. caps[1]!.at_most .. "\": cannot read /proc/self/mountinfo to check if another mount " ..
      "shows what the cap holds at a name it does not meet; mount /proc"
  end
  local shown = CapAliases.shown_by(mounts)
  local made_of: mut {Alias} = {}
  local unseen: mut {Unseen} = {}
  for _, cap in ipairs(caps) do
    local at = named(cap.at_most)
    local aliases, hidden = CapAliases.cap_aliases(at, shown)
    for _, each in ipairs(hidden) do
      unseen[#unseen + 1] = each
    end
    for _, other_name in ipairs(aliases) do
      local alias, copied = other_name.path, other_name.copied
      if other_name.made_of then made_of[#made_of + 1] = other_name end
      local covered = false
      for _, other in ipairs(caps) do
        if within(alias, named(other.at_most)) and not gives_more({ path = alias, letters = other.letters }, cap, copied) then
          covered = true
        end
      end
      for i, grant in ipairs(grants) do
        local path, real = names[i]!, reals[i]!
        if not covered and gives_more(grant, cap, copied) and (within(alias, path) or within(path, alias) or
            within(alias, real) or within(real, alias)) then
          return "grant \"" .. grant.path .. "\" reaches " .. alias .. ", which a mount makes another name of cap \"" ..
            cap.at_most .. "\" or of what it holds, and which the cap does not meet: a cap meets " ..
            "a grant by name; cap " .. alias .. " too, grant no path that holds or lies beneath it, or give the " ..
            "grant no letter the cap leaves out"
        end
      end
    end
  end
  for _, grant in ipairs(rules.paths(merged)) do
    local path = named(grant.path)
    local real, _ = sys.realpath(named(grant.from or grant.path))
    if real ~= nil and real ~= path then
      for _, cap in ipairs(caps) do
        local at = named(cap.at_most)
        local past = (within(at, real) and not within(at, path)) or (within(real, at) and not within(path, at))
        local more = false
        for letter in grant.letters:gmatch(".") do
          if not cap.letters:find(letter, 1, true) then more = true end
        end
        if past and more then
          return "grant \"" .. grant.path .. "\" is reached through a link, or from " .. real ..
            ", and cap \"" .. cap.at_most .. "\" holds that path but not the grant's name: a cap meets " ..
            "a grant by name; name the grant's real path"
        end
      end
    end
  end
  local shown_why = shown_source_meets_cap(grants, names, reals, caps, shown, named)
  if shown_why ~= nil then return shown_why end
  return CapLinks.linked_name_meets_cap(grants, names, reals, caps, mounts, made_of, unseen, named)
end

return Caps
