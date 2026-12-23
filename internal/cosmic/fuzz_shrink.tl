--- Shrinking a failing input by its draws. An input is what a generator
--- built from a list of integer draws, so a smaller list -- fewer draws,
--- or the same draws nearer the low end of each one's range -- builds a
--- simpler input. `shrink` cuts runs of draws and lowers single ones for
--- as long as the input they build still fails, keeping only a candidate
--- strictly simpler than the best so far, so it always ends.

local Array = require("cosmic.array")
local Number = require("cosmic.number")

local record Shrink
  --- One integer a generator drew, and the range it asked for.
  record Draw
    min: integer
    max: integer
    value: integer
  end

  --- Whether the input `values` build still fails, and the draws that
  --- building it actually made: a replay clamps a value out of range and
  --- supplies the low end for a draw past the list's end.
  type Fails = function(values: {integer}): boolean, {Draw}

  --- What a shrink found: the simplest failing draws, and how many
  --- candidates it checked to find them.
  record Shrunk
    draws: {Draw}
    --- Calls to the property's failure predicate.
    tries: integer
    --- Proposals settled without another predicate call.
    cached: integer
    improvements: integer
    --- `budget` stops at the proposal cap and `time` where `expired` said
    --- so; `exhausted` completes the available passes, without claiming a
    --- globally minimal failure.
    reason: string
  end
end

--- How far `d` sits above its range's low end, read as unsigned.
local function offset(d: Shrink.Draw): integer
  return Number.wrapping_sub(d.value, d.min)
end

--- Whether `a` is strictly simpler than `b`: fewer draws, or as many with
--- the first that differs lower in its range.
local function simpler(a: {Shrink.Draw}, b: {Shrink.Draw}): boolean
  if #a ~= #b then return #a < #b end
  -- `a` and `b` have the same length here.
  for i, draw in ipairs(a) do
    local x, y = offset(draw), offset(Array.at(b, i))
    if x ~= y then return math.ult(x, y) end
  end
  return false
end

--- The value of each draw, in order: the input to replay them.
function Shrink.values_of(draws: {Shrink.Draw}): {integer}
  local out: mut {integer} = {}
  for i, d in ipairs(draws) do
    out[i] = d.value
  end
  return out
end

--- The value of each draw, in order, but the draw at `at` takes `value`.
local function values_with(draws: {Shrink.Draw}, at: integer, value: integer): {integer}
  local out: mut {integer} = {}
  for i, d in ipairs(draws) do
    out[i] = if i == at then value else d.value end
  end
  return out
end

--- What a shrink has found and spent so far.
local record Search
  mut best: {Shrink.Draw}
  mut tries: integer
  mut proposals: integer
  mut cached: integer
  mut improvements: integer
  mut expired: boolean
end

--- The smallest failing draws found from `draws`, which must fail, and
--- how many candidates were checked. At most `max_tries` proposals are
--- considered, including cache hits, bounding work on repetitive traces.
--- @param draws {Draw} Draws whose input fails
--- @param fails Fails Whether a candidate's input still fails
--- @param max_tries integer The most candidates to check
--- @param expired function Whether the time to shrink in is over, asked
--- before each check; a shrink given none has only `max_tries`
--- @return Shrunk The simplest failing draws found, and how many
--- candidates were checked
function Shrink.shrink(draws: {Shrink.Draw}, fails: Shrink.Fails,
                       max_tries: integer, expired?: function(): boolean): Shrink.Shrunk
  local search: Search = { best = draws, tries = 0, proposals = 0, cached = 0, improvements = 0, expired = false }
  local seen: mut {string: boolean} = {}
  local settled: mut {integer: string} = {}

  local function key(values: {integer}): string
    local parts: mut {string} = {}
    for i, value in ipairs(values) do
      parts[i] = string.pack("<i8", value)
    end
    return table.concat(parts)
  end

  seen[key(Shrink.values_of(draws))] = true

  local function try(values: {integer}): boolean
    if search.proposals >= max_tries then return false end
    search.proposals = search.proposals + 1
    local name = key(values)
    -- Best only becomes simpler: a candidate already accepted or
    -- rejected cannot improve it later. Keep keys, not replay trees.
    if seen[name] == true then
      search.cached = search.cached + 1
      return false
    end
    if expired ~= nil and expired() then
      -- As if every proposal were spent, which ends each pass.
      search.proposals, search.expired = max_tries, true
      return false
    end
    seen[name] = true
    search.tries = search.tries + 1
    local failed, used = fails(values)
    if failed and simpler(used, search.best) then
      search.best = used
      search.improvements = search.improvements + 1
      return true
    end
    return false
  end

  local function cut(size: integer, limit: integer): boolean
    local changed = false
    local i = #search.best - size + 1
    while i >= 1 and search.proposals < limit do
      local values: mut {integer} = {}
      for j, d in ipairs(search.best) do
        if j < i or j >= i + size then values[#values + 1] = d.value end
      end
      if try(values) then
        changed = true
        if i > #search.best - size + 1 then i = #search.best - size + 1 end
      else
        i = i - 1
      end
    end
    return changed
  end

  local improved = true
  while improved and search.proposals < max_tries do
    improved = false
    -- Coarse deletions cheaply remove large stretches. Try intervening
    -- lengths only after the cheap passes stop making progress.
    local sizes: mut {integer: boolean} = {}
    local size = #search.best
    -- Repetitive deletions must leave work for reducing draw values.
    local deletion_limit = search.proposals + (max_tries - search.proposals) // 2
    while size > 0 and search.proposals < deletion_limit do
      if cut(size, deletion_limit) then improved = true end
      if search.proposals < deletion_limit then sizes[size] = true end
      size = size // 2
    end
    local i = 1
    while i <= #search.best and search.proposals < max_tries do
      -- The loop tests `i <= #search.best`. A reduction below keeps `i`
      -- in range: it goes on only while `#search.best == count`.
      local d = Array.at(search.best, i)
      local delta = offset(d)
      if delta ~= 0 and settled[i] ~= key(Shrink.values_of(search.best)) then
        local count = #search.best
        local before = search.best
        local values = values_with(search.best, i, d.min)
        if try(values) then
          improved = true
        else
          while #search.best == count and Array.at(search.best, i).min == d.min and search.proposals < max_tries do
            local previous = search.best
            -- Probe disconnected failing regions across the full width;
            -- passing midpoints do not rule out smaller failures.
            local half = offset(Array.at(search.best, i)) >> 1
            while half ~= 0 and #search.best == count and search.proposals < max_tries do
              values = values_with(search.best, i, Number.wrapping_add(d.min, half))
              if try(values) then improved = true end
              half = half >> 1
            end
            -- Search below a known failure using unsigned differences.
            -- Revisit halves when this changes the high end: a different
            -- sequence can expose another disconnected failing region.
            local low = 0
            while #search.best == count and Array.at(search.best, i).min == d.min and search.proposals < max_tries do
              local high = offset(Array.at(search.best, i))
              if not math.ult(low, high) or Number.wrapping_sub(high, low) == 1 then break end
              local middle = Number.wrapping_add(low, Number.wrapping_sub(high, low) >> 1)
              values = values_with(search.best, i, Number.wrapping_add(d.min, middle))
              if try(values) then improved = true else low = middle end
            end
            if search.best == previous then break end
          end
        end
        -- A later draw's reduction can change this one's constraints.
        -- Reuse its completed search only while every other draw and
        -- its own range remain what they were when the search began.
        local unchanged = #search.best == count
        if unchanged then
          for j, old in ipairs(before) do
            -- `unchanged` still holds `#search.best == count`, the length of
            -- `before`, which `j` walks.
            local now = Array.at(search.best, j)
            if now.min ~= old.min or now.max ~= old.max or (j ~= i and now.value ~= old.value) then
              unchanged = false
              break
            end
          end
        end
        if unchanged then settled[i] = key(Shrink.values_of(search.best)) end
      end
      i = i + 1
    end
    if not improved then
      for length = #search.best, 1, -1 do
        if search.proposals >= max_tries then break end
        if sizes[length] ~= true and cut(length, max_tries) then
          improved = true
          break
        end
      end
    end
  end
  return { draws = search.best, tries = search.tries, cached = search.cached,
    improvements = search.improvements,
    reason = if search.expired then "time" elseif search.proposals >= max_tries then "budget" else "exhausted" end }
end

return Shrink
