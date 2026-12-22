--- Whether a pull request's checks let internal/build/batch.tl stack it: every
--- job of its CI at its head has finished and passed. macOS's leg is not among
--- them: a pull request's run has none, only the daily run, main's
--- manual ones and a manual run that asks for it (ci.yml).
---
--- The checks are the check runs GitHub lists for the head, one for each
--- job of each ci run there (only ci.yml runs on a pull request). The
--- newest run of each name decides: a re-run takes the place of the older
--- one. The gate alone (`gate`) does not: GitHub adds a run's gate only once
--- its other jobs end, so while a newer run's legs run, the newest `gate`
--- check is still the older run's green one (batch 77 stacked #4484 so).
local record batch_checks
  record CheckRun
    name: string
    status: string
    conclusion: string?
    started_at: string
  end
end

local PASSING <const>: {string: boolean} = { success = true, skipped = true, neutral = true }

--- Why a pull request holds itself out of a batch, whatever its checks
--- say, or nil. A draft's check is a ready one's, so its green says
--- nothing of whether its author is done.
--- @param state open or closed, as GitHub says it
--- @param base the branch it is for
--- @param draft whether it is a draft
--- @return the reason, or nil
function batch_checks.unready(state: string, base: string, draft: boolean): string?
  if state ~= "open" then return "not open" end
  if base ~= "main" then return "for " .. base .. ", not main" end
  if draft then return "a draft: mark it ready for review" end
  return nil
end

--- Why the checks `runs` hold a pull request out of a batch, or nil when
--- they let it in.
--- @param runs the head's check runs, as GitHub lists them
--- @return the reason, or nil
function batch_checks.refusal(runs: {batch_checks.CheckRun}): string?
  local newest: mut {string: batch_checks.CheckRun} = {}
  local names: mut {string} = {}
  for _, check in ipairs(runs) do
    -- A cancelled run is a run a newer one took over (or one stopped by hand): it holds no verdict, so
    -- it neither fails the head nor takes the place of the run before it.
    if check.conclusion ~= "cancelled" then
      local known = newest[check.name]
      if known == nil then names[#names + 1] = check.name end
      if known == nil or check.started_at > known.started_at then newest[check.name] = check end
    end
  end
  table.sort(names)
  if newest["gate"] == nil then return "no gate check at its head" end
  local running: mut {string} = {}
  for _, name in ipairs(names) do
    if newest[name]!.status ~= "completed" then running[#running + 1] = name end
  end
  if #running > 0 then return "its checks are still running: " .. table.concat(running, ", ") end
  -- A job's own failure first: the gate fails whenever one does.
  table.sort(names, function(a: string, b: string): boolean
    if (a == "gate") ~= (b == "gate") then return b == "gate" end
    return a < b
  end)
  for _, name in ipairs(names) do
    local conclusion = newest[name]!.conclusion
    if conclusion == nil or PASSING[conclusion] ~= true then
      return "its newest " .. name .. " check is " .. tostring(conclusion)
    end
  end
  return nil
end

return batch_checks
