--- One turn of a loop that copies between descriptors while it looks, every
--- few milliseconds, at what none of them announces: the wait
--- [`HeldRun.run`] and [`TermRelay.run`] make. In a task of [`Poll.run`] the
--- other tasks run meanwhile, one that serves the program's routes among
--- them; anywhere else it holds the thread.

local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")

local record Turn
end

--- Waits until one of `fds` has what `events` asks of it, or for `ms`
--- milliseconds (no limit when nil): the events of each, by its place, all 0
--- where the time passed first. A place whose descriptor is negative, or that
--- asks for no events, is not waited on, and has 0. Nil and a Failure
--- where the wait failed, of kind "cancelled" once the task is cancelled.
--- @param fds {integer} The descriptors
--- @param events {integer} The `sys.POLL*` events asked of each
--- @param ms integer|nil The most milliseconds to wait
--- @return {integer}|nil The events each had
--- @return Failure The failure
function Turn.wait(fds: {integer}, events: {integer}, ms?: integer): ({integer}) | (nil, Failure)
  local had: mut {integer} = {}
  local watched: mut {integer} = {}
  local masks: mut {integer} = {}
  local places: mut {integer} = {}
  for place, fd in ipairs(fds) do
    had[#had + 1] = 0
    local mask = events[place] or 0
    if fd >= 0 and mask ~= 0 then
      watched[#watched + 1], masks[#masks + 1], places[#places + 1] = fd, mask, place
    end
  end
  local limit = if ms ~= nil then Clock.ms(ms) else nil end
  if #watched == 0 then
    if limit == nil then error("turn: a wait with no limit needs a descriptor", 2) end
    local slept, why = Clock.sleep(limit)
    if slept == nil then return nil, why end
    return had
  end
  local answers, why = Poll.ready(watched, masks, limit)
  if answers == nil then
    if why.kind == "timeout" then return had end
    return nil, why
  end
  local answered: mut {integer: integer} = {}
  for at, place in ipairs(places) do
    answered[place] = answers[at] or 0
  end
  local out: mut {integer} = {}
  for place = 1, #had do
    out[#out + 1] = answered[place] or 0
  end
  return out
end

return Turn
