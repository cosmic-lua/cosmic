--- A fuzz property for [`cosmic.tailnet.wireguard.replay`]: the window
--- answers as a set of every counter taken does.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Number = require("cosmic.number")
local Replay = require("cosmic.tailnet.wireguard.replay")
local Test = require("cosmic.test")

Test.policy{}

--- 2^64 - 2^13 - 1, as an unsigned 64-bit integer.
local REJECT <const> = -(1 << 13) - 1

--- Counters, 8 bytes each: the first near 0, 2^63 or the limit, and each
--- after it a small step, a step about a block or the window long, or a
--- counter had before.
local function gen_counters(src: Fuzz.Source): string
  local counters: mut {integer} = {}
  local at = Fuzz.pick(src, { 0, math.maxinteger - 5000, REJECT - 20000 }) + src:int(0, 200)
  while Fuzz.more(src, #counters, 60) do
    local kind = src:int(0, 5)
    if kind == 0 then
      at = Number.wrapping_add(at, src:int(1, 3))
    elseif kind == 1 then
      at = Number.wrapping_add(at, 64 * src:int(1, 3) + src:int(-1, 1))
    elseif kind == 2 then
      at = Number.wrapping_add(at, Replay.WINDOW + src:int(-66, 66))
    elseif kind == 3 then
      at = Number.wrapping_add(at, src:int(-66, 66) - Replay.WINDOW)
    elseif kind == 4 then
      at = Number.wrapping_add(at, -src:int(1, 130))
    elseif #counters > 0 then
      at = counters[src:int(1, #counters)]!
    end
    counters[#counters + 1] = at
  end
  return string.pack("<" .. string.rep("i8", #counters), table.unpack(counters))
end

-- A counter is taken when it is below the limit, was not taken before, and
-- is no more than the window behind the newest taken.
local function fuzz_the_window_is_a_set_of_counters(): Fuzz.Target
  return Fuzz.target({
    name = "wireguard replay window",
    gen = gen_counters,
    requires = { "taken", "taken late", "had before", "too old", "past the limit" },
    check = function(input: string): boolean, string
      local filter = Replay.new()
      local had: mut {integer: boolean} = {}
      local newest = 0
      for at = 1, #input - 7, 8 do
        local counter: integer = string.unpack("<i8", input, at)
        local why = "taken"
        if not math.ult(counter, REJECT) then
          why = "past the limit"
        elseif had[counter] == true then
          why = "had before"
        elseif math.ult(counter, newest) then
          why = if math.ult(Replay.WINDOW, Number.wrapping_sub(newest, counter)) then "too old" else "taken late" end
        end
        Fuzz.label(why)
        local want = why == "taken" or why == "taken late"
        if filter:check(counter, REJECT) ~= want then
          return false, ("counter %d: %s, answered %s"):format(at // 8 + 1, why, tostring(not want))
        end
        if want then
          had[counter] = true
          if math.ult(newest, counter) then newest = counter end
        end
      end
      return true, ""
    end,
  })
end
