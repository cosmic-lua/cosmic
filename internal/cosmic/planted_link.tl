--- The walk of a path to be granted that meets a link a program held to a
--- writable grant may have planted: macOS's start ([`Seatbelt.resolve`]) and
--- the agent's policy ([`Policy.of`]) grant what it reaches. Linux's start
--- walks in C (core/sandbox_rules.c's `cosmic_grant_open`).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local WebPage = require("internal.cosmic.web_page")

local record planted_link
  --- A grant's real path, and whether it gives `w` or `c`.
  record Root
    real: string
    writes: boolean
  end

  --- What a walk reached.
  record Walked
    --- Why the path is refused, or ""; its caller says what to do.
    refused: string
    --- The real path it reaches; nil where it is refused, or a part of it
    --- is not there.
    real?: string
  end
end

--- Whether the link at `step`, in the directory `dir` (absolute, walked
--- with no link on it), is the system's: root's, in a directory only root
--- writes, and each above it root's too, written by root alone or sticky
--- (as /nix/store is: no one else moves a directory of root's in one), so that what the link says next is the
--- system's too. core/sandbox_rules.c's [`system_link`] judges the link and
--- its directory alone, by descriptors it holds. In a web page every file is root's, so no link is known to be the system's.
local function system_link(step: string, dir: string): boolean
  if WebPage.here() then return false end
  local link, _ = sys.lstat(step)
  if link == nil or link.uid ~= 0 then return false end
  local at = dir
  while true do
    local held, _ = sys.lstat(at)
    if held == nil or held.kind ~= "dir" or held.uid ~= 0 then return false end
    if (held.mode & 18) ~= 0 and (at == dir or (held.mode & 512) == 0) then return false end
    if at == "/" or at == "." then return at == "/" end
    at = Fs.dirname(at)
  end
end

--- The most links a walk follows, as many as macOS does itself (Linux
--- follows 40): a loop ends there.
local MAX_LINKS <const> = 32

--- A link met beneath a root, which what it says must not lead out of.
local record Hold
  --- How many parts were left to walk after the link: once no more are,
  --- the walk stands where the link leads.
  left: integer
  link: string
  root: planted_link.Root
end

--- Why a walk stopped at `path`, where another name was put on the way.
local function changed(path: string): string
  return string.format("%q", path) .. " changed while it was walked: a link was put on its way"
end

--- The real path of `here`, a path walked with no link on it, in the
--- spelling the disk has, which may differ from the walk's in case alone
--- (APFS folds it): one that differs in more has had a link put on it
--- since. Nil and "" where it is not there, or nil and why.
local function settled(here: string): string?, string
  local real, _ = sys.realpath(here)
  if real == nil then return nil, "" end
  if real:lower() ~= here:lower() then return nil, changed(here) end
  return real, ""
end

--- Why the link `hold` holds is refused.
local function leads_out(hold: Hold): string
  local through = "reached through the link " .. string.format("%q", hold.link) .. ", which leads out of "
  local named = string.format("%q", hold.root.real)
  if hold.root.writes then
    return through .. "a grant that gives w or c (" .. named .. "): a program a sandbox held there may have " ..
      "put it there"
  end
  return through .. "the grant " .. named .. " and is not the system's (root's, in a directory only root " ..
    "writes): a program a sandbox held may have put it there"
end

--- Walks `at`, an absolute path, a part at a time, to the real path it
--- reaches or why it is refused. A link in a directory beneath any of
--- `roots` (each grant's real path) must not lead out of that one, since a
--- program a sandbox held there may have planted it; out of one that only
--- reads, the system's links may lead. It is held to every root and not to
--- the outermost: a root may itself be what a planted link names, a
--- directory above the link, and would vouch for it. A link beneath no
--- grant is the policy's own name, and followed. What any link says is
--- walked a part at a time too, so each link on that way is held so, and
--- where a held one leads is judged by where the walk arrives, not by
--- another look at the link, which may say something else by then. A `..`
--- past such a link must not climb out of its root either, from a place the
--- link chose. Linux's
--- start holds a link so too (core/sandbox_rules.c's `cosmic_grant_open`).
--- What is granted is to be the real path the walk reached, so a link
--- swapped after it names nothing granted.
function planted_link.walk(at: string, roots: {planted_link.Root}): planted_link.Walked
  local here = "/"
  -- The parts still to walk, the next one last.
  local parts: mut {string} = {}
  local function ahead(path: string)
    local said: mut {string} = {}
    for part in path:gmatch("[^/]+") do
      said[#said + 1] = part
    end
    for i = #said, 1, -1 do
      parts[#parts + 1] = said[i]!
    end
  end
  ahead(at)
  local holds: mut {Hold} = {}
  -- The holds the walk is past.
  local passed: mut {Hold} = {}
  local links = 0
  while true do
    while #holds > 0 and #parts <= holds[#holds]!.left do
      local hold = assert(table.remove(holds))
      local real, why = settled(here)
      if real == nil then return { refused = why } end
      if not Fs.within(real, hold.root.real) then
        return { refused = leads_out(hold) }
      end
      passed[#passed + 1] = hold
    end
    local part = table.remove(parts)
    if part == nil then break end
    if part == "." then
      -- Nothing to walk.
    elseif part == ".." then
      -- No link is on the way here, so its parent is the name before it.
      local stat, _ = sys.lstat(here)
      if stat == nil or stat.kind ~= "dir" then return { refused = "" } end
      if #passed > 0 then
        local real, why = settled(here)
        if real == nil then return { refused = why } end
        for _, hold in ipairs(passed) do
          if real ~= "/" and real == hold.root.real then return { refused = leads_out(hold) } end
        end
      end
      here = Fs.dirname(here)
    else
      local step = if here == "/" then "/" .. part else here .. "/" .. part end
      local stat, _ = sys.lstat(step)
      if stat == nil then return { refused = "" } end
      if stat.kind == "link" then
        links = links + 1
        if links > MAX_LINKS then
          return { refused = "reached through more than " .. tostring(MAX_LINKS) .. " links" }
        end
        local dir, why = settled(here)
        if dir == nil then return { refused = why } end
        for _, root in ipairs(roots) do
          if Fs.within(dir, root.real) and (root.writes or not system_link(step, here)) then
            holds[#holds + 1] = { left = #parts, link = step, root = root }
          end
        end
        local says, _ = sys.readlink(step)
        if says == nil then return { refused = changed(step) } end
        if says:sub(1, 1) == "/" then here = "/" end
        ahead(says)
      else
        here = step
      end
    end
  end
  local real, why = settled(here)
  return { refused = why, real = real }
end

return planted_link
