--- The walk of a path to be granted that meets a link a program held to a
--- writable grant may have planted: macOS's start ([`Seatbelt.resolve`]) and
--- the agent's policy ([`Policy.of`]) grant what it reaches. Linux's start
--- walks in C (core/sandbox_rules.c's `cosmic_grant_open`).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record planted_link
  --- A grant's real path, and whether it gives `w` or `c`.
  record Root
    real: string
    writes: boolean
  end

  --- What a walk reached.
  record Walked
    --- Why the path is refused, or "".
    refused: string
    --- The real path it reaches; nil where it is refused, or a part of it
    --- is not there.
    real?: string
  end
end

--- Whether the link at `step`, in the directory `dir`, is the system's:
--- root's, in a directory root owns that no one else may write, as
--- core/sandbox_rules.c's [`system_link`] has it on Linux.
local function system_link(step: string, dir: string): boolean
  local link, _ = sys.lstat(step)
  local parent, _ = sys.stat(dir)
  return link ~= nil and parent ~= nil and link.uid == 0 and parent.uid == 0 and (parent.mode & 18) == 0
end

--- Walks `at`, an absolute path, a part at a time, to the real path it
--- reaches or why it is refused. A link in a directory beneath any of
--- `roots` (each grant's real path) must not lead out of that one, since a
--- program a sandbox held there may have planted it; out of one that only
--- reads, the system's links may lead. It is held to every root and not to
--- the outermost: a root may itself be what a planted link names, a
--- directory above the link, and would vouch for it. A link beneath no
--- grant is the policy's own name, and followed. Linux's start holds a link
--- so too (core/sandbox_rules.c's `cosmic_grant_open`). What is granted is to
--- be the real path the walk reached, so a link swapped after it names
--- nothing granted.
function planted_link.walk(at: string, roots: {planted_link.Root}): planted_link.Walked
  local here = "/"
  for part in at:gmatch("[^/]+") do
    if part == "." then
      -- Nothing to walk.
    elseif part == ".." then
      local up, trouble = sys.realpath(here .. "/..")
      if up == nil then
        return { refused = "the parent of " .. string.format("%q", here) .. ": " .. trouble }
      end
      here = up
    else
      local step = if here == "/" then "/" .. part else here .. "/" .. part end
      local stat, _ = sys.lstat(step)
      if stat == nil then return { refused = "" } end
      if stat.kind == "link" then
        local real, _ = sys.realpath(step)
        -- A link nowhere (a loop, a target not there) is the caller's to refuse.
        if real == nil then return { refused = "" } end
        -- The directory as the grants' real paths spell it (APFS folds case).
        local real_dir, _ = sys.realpath(here)
        local dir = real_dir or here
        local named = string.format("%q", step)
        for _, root in ipairs(roots) do
          local leaves = Fs.within(dir, root.real) and not Fs.within(real, root.real)
          if leaves and root.writes then
            return { refused = "reached through the link " .. named .. ", which leads out of a grant that gives w or c (" ..
                string.format("%q", root.real) .. "): a program a sandbox held there may have put it there; grant the " ..
                "real path" }
          end
          if leaves and not system_link(step, here) then
            return { refused = "reached through the link " .. named .. ", which leads out of the grant " ..
                string.format("%q", root.real) .. " and is not the system's (root's, in a directory only root " ..
                "writes): a program a sandbox held may have put it there; grant the real path" }
          end
        end
        here = real
      else
        here = step
      end
    end
  end
  -- The real path in the spelling the disk has, which may differ from the
  -- walk's in case alone: a link swapped in since the walk differs more.
  local real, _ = sys.realpath(here)
  if real == nil then return { refused = "" } end
  if real:lower() ~= here:lower() then
    return { refused = string.format("%q", at) .. " changed while it was walked: a link was put on its way" }
  end
  return { refused = "", real = real }
end

return planted_link
