--- Counts the work that Lua's patterns do, for a test that holds a function
--- to work in proportion to its text without a clock.
---
--- A pattern with no `^` that opens with a repeat, such as `%s+$` or `.*\n`,
--- is tried from each byte of a run, and each try reads the run to its end:
--- a run of n bytes costs n * n / 2 reads, all of them in one C call that no
--- count of VM instructions sees. [`PatternWork.of`] counts those reads. It
--- counts nothing past a pattern's first item, so it is a floor of the work
--- and not the whole of it.

local record PatternWork
end

--- Runs `work` with the pattern functions of `string` telling `heard` of each call first. Lua and not Teal, whose
--- checker lets no program put another function in the library's place. What `heard` itself calls is not told of.
local WATCH <const> = [[
local string, work, heard = ...
local find, matched, gsub = string.find, string.match, string.gsub
local busy = false
local function tell(s, pattern, init, all)
  if busy then return end
  busy = true
  heard(s, pattern, init or 1, all)
  busy = false
end
string.find = function(s, pattern, init, plain)
  if not plain then tell(s, pattern, init, false) end
  return find(s, pattern, init, plain)
end
string.match = function(s, pattern, init)
  tell(s, pattern, init, false)
  return matched(s, pattern, init)
end
string.gsub = function(s, pattern, ...)
  tell(s, pattern, 1, true)
  return gsub(s, pattern, ...)
end
local ok, why = pcall(work)
string.find, string.match, string.gsub = find, matched, gsub
if not ok then error(why, 0) end
]]

--- The first item of `pattern` where `*` or `+` repeats it, such as `%s` or
--- `[ \t]`, or nil.
local function repeated(pattern: string): string?
  local from = 1
  while pattern:byte(from) == 40 or pattern:byte(from) == 41 do from = from + 1 end -- "(" and ")"
  local stop = from
  local first = pattern:byte(from)
  if first == 37 then -- "%"
    stop = from + 1
  elseif first == 91 then -- "["
    stop = from + 1
    if pattern:byte(stop) == 94 then stop = stop + 1 end -- "^"
    repeat
      stop = stop + (if pattern:byte(stop) == 37 then 2 else 1 end)
    until pattern:byte(stop) == 93 or stop > #pattern -- "]"
  end
  local mark = pattern:byte(stop + 1)
  if mark ~= 42 and mark ~= 43 then return nil end -- "*" and "+"
  return pattern:sub(from, stop)
end

--- The bytes of `s` that searches for `pattern` from `init` read in its
--- first item, and one for each place a search is tried: to the first match,
--- or with `all` to the last.
local function reads(s: string, pattern: string, init: integer, all: boolean): integer
  local item = repeated(if pattern:byte(1) == 94 then pattern:sub(2) else pattern end)
  local anchored = pattern:byte(1) == 94
  local here = if anchored then pattern else "^" .. pattern end
  local count = 0
  local at = if init < 0 then math.max(#s + init + 1, 1) else math.max(init, 1) end
  while at <= #s + 1 do
    count = count + 1
    if item ~= nil then
      local _, run = s:find("^" .. item .. "*", at)
      count = count + (run or at - 1) - at + 1
    end
    local _, stop = s:find(here, at)
    if anchored or (stop ~= nil and not all) then break end
    at = math.max(at, stop or 0) + 1
  end
  return count
end

--- The reads of `string.find`, `string.match` and `string.gsub` while
--- `work` runs, which it runs once. What `work` raises is raised again.
function PatternWork.of(work: function()): integer
  local count = 0
  local watch = assert(load(WATCH, "=pattern_work", "t"))
  -- The library is handed over, since the chunk's own `string` is a copy, of which the work would call nothing.
  watch(string, work, function(s: string, pattern: string, init: integer, all: boolean)
    count = count + reads(s, pattern, init, all)
  end)
  return count
end

return PatternWork
