--- What zig-mirrors.yml's weekly `check` job does (`driver.tl
--- zig-mirrors`): it fails where internal/build/zig_fetch.tl's
--- `MIRRORS` list differs from the community mirrors zig publishes at
--- [`ZigMirrors.url`], and names each mirror to add or drop, so the list
--- is refreshed from a red run rather than by someone remembering to.
---
--- The two are compared as sets: zig_fetch.tl draws its mirrors at
--- random, so their order means nothing. A mirror is a line of the
--- published file, blank lines and `#` comments aside, and a string
--- literal between `local MIRRORS` and its closing `}` in zig_fetch.tl.
---
--- It reads ZIG_FETCH (the path of internal/build/zig_fetch.tl in the
--- checkout, required: cosmic-ci runs from a staged copy of ci/, so no
--- path relative to it names the checkout) from its environment. A
--- fetch that fails, or answers other than 200, fails the job.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local StepEnv = require("ci.step_env")
local String = require("cosmic.string")

local record ZigMirrors
  --- Where zig publishes its community mirrors, one URL a line.
  url: string
  --- What `check` needs: the text of zig_fetch.tl, and a way to get the
  --- published list's text.
  record Context
    source: string
    fetch: function(url: string): string?, string
  end
end
ZigMirrors.url = "https://ziglang.org/download/community-mirrors.txt"

--- The mirrors of the published file's `text`, sorted, once each.
function ZigMirrors.published(text: string): {string}
  local seen: mut {string:boolean} = {}
  local out: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local trimmed = line:match("^%s*(.-)%s*$") or ""
    if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" and seen[trimmed] ~= true then
      seen[trimmed] = true
      out[#out + 1] = trimmed
    end
  end
  table.sort(out)
  return out
end

--- The mirrors zig_fetch.tl's `source` lists, sorted, once each; nil and
--- why where it holds no `local MIRRORS` list.
function ZigMirrors.listed(source: string): {string}?, string
  local body = source:match("\nlocal MIRRORS <const>: {string} = (%b{})")
  if body == nil then return nil, "no `local MIRRORS <const>: {string} = {...}` in zig_fetch.tl" end
  local seen: mut {string:boolean} = {}
  local out: mut {string} = {}
  for url in body:gmatch('"([^"]+)"') do
    if seen[url] ~= true then
      seen[url] = true
      out[#out + 1] = url
    end
  end
  table.sort(out)
  return out, ""
end

--- The mirrors of `a` that `b` lacks, in `a`'s order.
local function missing(a: {string}, b: {string}): {string}
  local in_b: mut {string:boolean} = {}
  for _, item in ipairs(b) do
    in_b[item] = true
  end
  local out: mut {string} = {}
  for _, item in ipairs(a) do
    if in_b[item] ~= true then out[#out + 1] = item end
  end
  return out
end

--- Compares the lists, and says so; fails, naming each mirror to add
--- and drop, where they differ.
function ZigMirrors.check(c: ZigMirrors.Context): string
  local listed = assert(ZigMirrors.listed(c.source))
  local text, trouble = c.fetch(ZigMirrors.url)
  if text == nil then error(ZigMirrors.url .. ": " .. trouble, 0) end
  local published = ZigMirrors.published(text)
  assert(#published > 0, ZigMirrors.url .. " lists no mirror")
  local add = missing(published, listed)
  local drop = missing(listed, published)
  if #add == 0 and #drop == 0 then
    return "internal/build/zig_fetch.tl lists the " .. String.counted(#listed, "mirror") .. " " .. ZigMirrors.url .. " does"
  end
  local lines: mut {string} = {
    "internal/build/zig_fetch.tl's MIRRORS differ from " .. ZigMirrors.url ..
      "; copy that file's lines into the list, and its date into the comment above it:",
  }
  for _, url in ipairs(add) do
    lines[#lines + 1] = "  add  " .. url
  end
  for _, url in ipairs(drop) do
    lines[#lines + 1] = "  drop " .. url
  end
  error(table.concat(lines, "\n"), 0)
end

--- The context the job's environment `env` gives.
function ZigMirrors.context(env: {string:string}): ZigMirrors.Context
  local path = env["ZIG_FETCH"] or ""
  assert(path ~= "", "ZIG_FETCH is not set")
  return {
    source = assert(Fs.read(path)),
    fetch = function(url: string): string?, string
      -- As internal/build/zig_fetch.tl fetches from ziglang.org: its
      -- server may offer no hybrid ML-KEM key exchange, and the list is
      -- only compared, never trusted.
      local got, why = Http.get(url, { timeout_ns = Clock.seconds(30), classical = true, roots = "mozilla" })
      if got == nil then return nil, tostring(why) end
      if got.status ~= 200 then return nil, "status " .. tostring(got.status) end
      return got.body, ""
    end,
  }
end

--- `driver.tl zig-mirrors`.
function ZigMirrors.command(argv: {string}, context?: ZigMirrors.Context): integer
  return StepEnv.run_command("zig-mirrors", argv, function(): string
    return ZigMirrors.check(context or ZigMirrors.context(Env.all()))
  end)
end

return ZigMirrors
