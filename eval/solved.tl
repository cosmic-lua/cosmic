--- What an agent's work costs for each task it solves: the dollars of every run, the failed ones too, over the runs
--- that passed. [`Solved.against`] sets two arms of a round against each other, with the interval their runs leave open.

local record Solved
  --- One graded run.
  record Run
    task: string
    cost: number
    passed: boolean
  end

  --- The 95% interval of a ratio.
  record Interval
    low: number
    high: number
  end

  --- The dollars for each solved task of one arm over those of another.
  record Ratio
    ratio: number
    --- What the runs leave open; nil where a task has fewer than [`Solved.LEAST`] runs in an arm.
    interval?: Interval
  end

  --- The fewest runs of a task in each arm that an interval is taken from.
  LEAST: integer
end

Solved.LEAST = 3

--- How often the runs are drawn anew for the interval.
local DRAWS <const> = 2000

--- The dollars for each solved task of `groups`, the runs of one task each: a run of each task costs its mean and passes
--- as often as its runs did, so a task that ran more often weighs no more. Of each group, `draw` says which runs count:
--- all where it is nil. Nil where none passed.
local function per_solved(groups: {{Solved.Run}}, draw?: function(integer): integer): number?
  local cost, passed = 0.0, 0.0
  for _, group in ipairs(groups) do
    local n = #group - (if draw ~= nil then 1 else 0 end)
    for i = 1, n do
      local run = group[if draw ~= nil then draw(#group) else i end]!
      cost = cost + run.cost / n
      if run.passed then passed = passed + 1 / n end
    end
  end
  if passed == 0 then return nil end
  return cost / passed
end

--- `runs` by task, for the tasks `tasks` holds.
local function by_task(runs: {Solved.Run}, tasks: {string: boolean}): {{Solved.Run}}
  local groups: mut {{Solved.Run}} = {}
  local of: mut {string: mut {Solved.Run}} = {}
  for _, run in ipairs(runs) do
    if tasks[run.task] == true then
      local group = of[run.task] or {}
      if #group == 0 then
        of[run.task] = group
        groups[#groups + 1] = group
      end
      group[#group + 1] = run
    end
  end
  return groups
end

local function names_of(runs: {Solved.Run}): {string: boolean}
  local names: mut {string: boolean} = {}
  for _, run in ipairs(runs) do
    names[run.task] = true
  end
  return names
end

--- The dollars of `runs` for each task solved, the failed ones paid for too; nil where none passed.
function Solved.cost(runs: {Solved.Run}): number?
  return per_solved(by_task(runs, names_of(runs)))
end

--- What `runs` cost for each solved task against `base`, over the tasks both ran. The interval is a bootstrap: each
--- task's runs are drawn anew, with replacement and one fewer than there are (drawing all of them shows too little spread
--- where they are few), so the spread between tasks, which both arms share, widens nothing. The draws are the same in
--- each call. Nil where an arm solved nothing.
function Solved.against(base: {Solved.Run}, runs: {Solved.Run}): Solved.Ratio?
  local ours, theirs = by_task(runs, names_of(base)), by_task(base, names_of(runs))
  local seed = 1
  local function draw(n: integer): integer
    seed = (seed * 1103515245 + 12345) % 2147483648
    return (seed // 65536) % n + 1
  end
  local function ratio(anew: boolean): number?
    local above, below = per_solved(ours, if anew then draw else nil end), per_solved(theirs, if anew then draw else nil end)
    if above == nil or below == nil or below == 0 then return nil end
    return above / below
  end
  local found = ratio(false)
  if found == nil then return nil end
  for _, groups in ipairs({ ours, theirs }) do
    for _, group in ipairs(groups) do
      if #group < Solved.LEAST then return { ratio = found } end
    end
  end
  local drawn: mut {number} = {}
  for _ = 1, DRAWS do
    local one = ratio(true)
    if one ~= nil then drawn[#drawn + 1] = one end
  end
  -- A draw where an arm solved nothing has no ratio, and an interval that left many out would be too narrow.
  if #drawn < (DRAWS * 99) // 100 then return { ratio = found } end
  table.sort(drawn)
  return { ratio = found, interval = { low = drawn[(#drawn * 25) // 1000]!, high = drawn[(#drawn * 975) // 1000]! } }
end

return Solved
