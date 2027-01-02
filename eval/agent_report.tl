--- The report of a round of the agent's evals ([`agent`]), and the earlier round it is set against.

local AgentTypes = require("eval.agent_types")
local Report = require("eval.report")
local ReportData = require("eval.report_data")
local Solved = require("eval.solved")

local record AgentReport
end

--- `earlier` with each tool the names of `renames` (NEW=OLD, `--against-as`) says it had under the name it has now.
function AgentReport.renamed(earlier: {string: AgentTypes.Earlier}, renames: {string: string}?): {string: AgentTypes.Earlier}
  local wanted: mut {string: string} = {}
  for now, then_ in pairs(renames or {}) do
    wanted[then_] = now
  end
  local out: mut {string: AgentTypes.Earlier} = {}
  for name, e in pairs(earlier) do
    out[wanted[name] or name] = e
  end
  return out
end

--- `earlier` with each tool of `shas` (its name and the sha256 of the binary its arm runs) that `earlier` has no tool
--- of its name for given the earlier tool that ran the same binary, where that one's name is none of `shas`': an arm
--- renamed since is set against itself with no `--against-as`. A binary that two earlier tools, or two tools of
--- `shas` with none of their names, ran is matched to none: which pairs up would be a guess.
function AgentReport.by_sha(earlier: {string: AgentTypes.Earlier}, shas: {string: string}): {string: AgentTypes.Earlier}
  local out: mut {string: AgentTypes.Earlier} = {}
  -- The earlier tool of each binary, false where two ran it.
  local ran: mut {string: string | boolean} = {}
  for name, e in pairs(earlier) do
    out[name] = e
    local sha = e.sha
    if sha ~= nil and shas[name] == nil then
      ran[sha] = if ran[sha] == nil then name else false end
    end
  end
  -- How many tools of `shas` with no earlier tool of their name ran each binary.
  local wanting: mut {string: integer} = {}
  for name, sha in pairs(shas) do
    if earlier[name] == nil then wanting[sha] = (wanting[sha] or 0) + 1 end
  end
  for name, sha in pairs(shas) do
    local was = ran[sha]
    if earlier[name] == nil and was is string and wanting[sha] == 1 then
      out[name] = earlier[was]!
      out[was] = nil
    end
  end
  return out
end

--- What to say where `earlier` names none of `options`' tools, as the report's comparison would then show nothing and
--- say nothing of why; nil where at least one matches.
function AgentReport.unmatched(options: AgentTypes.Options, earlier: {string: AgentTypes.Earlier}): string?
  for _, tool in ipairs(options.tools) do
    if earlier[tool.name] ~= nil then return nil end
  end
  local names: mut {string} = {}
  for name in pairs(earlier) do
    names[#names + 1] = name
  end
  table.sort(names)
  return "it has no tool named like a tool of this round, so nothing is compared; its tools are " ..
    (if #names > 0 then table.concat(names, ", ") else "none" end) .. ": name them with --against-as NEW=OLD."
end

--- `counts` as "key n, key n", most first, ties by key, each count written by `show`; nil when empty.
local function ranked(counts: {string: integer}, show: function(k: integer): string): string?
  local keys: mut {string} = {}
  for key in pairs(counts) do
    keys[#keys + 1] = key
  end
  if #keys == 0 then return nil end
  table.sort(keys, function(a: string, b: string): boolean
    local ka, kb = counts[a] or 0, counts[b] or 0
    if ka ~= kb then return ka > kb end
    return a < b
  end)
  local parts: mut {string} = {}
  for _, key in ipairs(keys) do
    parts[#parts + 1] = key .. " " .. show(counts[key] or 0)
  end
  return table.concat(parts, ", ")
end

--- How many guessed names a tool's section of the report lists.
local GUESSES_SHOWN <const> = 25

--- The report of `results` for `options`: for each task, each tool's passes and mean spending per run, as
--- Markdown, which the text template eval/report.tmpl writes.
function AgentReport.report(options: AgentTypes.Options, results: {AgentTypes.Result}, earlier?: {string: AgentTypes.Earlier}): string
  local set: mut {string} = {}
  for _, tool in ipairs(options.tools) do
    local effort = tool.effort
    if effort ~= nil then set[#set + 1] = tool.name .. " " .. effort end
  end
  local dropped: mut {string} = {}
  for _, tool in ipairs(options.tools) do
    local bullets = tool.drop
    if bullets ~= nil then dropped[#dropped + 1] = tool.name .. ": " .. bullets end
  end
  -- Each tool over every task: what a comparison reads first.
  local totals: mut {ReportData.Total} = {}
  for _, tool in ipairs(options.tools) do
    local passed, n, unfit, counted, broken = 0, 0, 0, 0, 0
    local cost, write, read, output, refused = 0.0, 0.0, 0.0, 0.0, 0.0
    for _, r in ipairs(results) do
      if r.tool == tool.name and r.grade == "unfit" then
        unfit = unfit + 1
      elseif r.tool == tool.name and r.grade == "broken" then
        broken = broken + 1
      elseif r.tool == tool.name then
        n = n + 1
        if r.grade == "pass" then passed = passed + 1 end
        local spent = r.spent
        if spent ~= nil then
          counted = counted + 1
          cost, write = cost + spent.cost, write + spent.cache_write
          read, output = read + spent.cache_read, output + spent.output
          refused = refused + spent.refused
        end
      end
    end
    local d = math.max(counted, 1)
    totals[#totals + 1] = { refused = refused / d, tool = tool.name, passed = passed, n = n, unfit = if unfit > 0 then unfit else nil end,
      broken = if broken > 0 then broken else nil end,
      cost = cost / d, cache_read = read / d, cache_write = write / d, output = output / d, total = cost }
  end
  -- What a solved task cost each tool, against the first; and where the text its model read came from.
  local solved: mut {ReportData.Solved} = {}
  local printed: mut {ReportData.Printed} = {}
  local base: {Solved.Run} = {}
  -- A task that is unfit for one tool compares none.
  local unfit_for: mut {string: boolean} = {}
  for _, r in ipairs(results) do
    if r.grade == "unfit" then unfit_for[r.task] = true end
  end
  for i, tool in ipairs(options.tools) do
    local graded: mut {Solved.Run} = {}
    local bytes: mut {string: integer} = {}
    local start, subagents = 0, 0.0
    for _, r in ipairs(results) do
      local spent = r.spent
      if r.tool == tool.name and spent ~= nil and unfit_for[r.task] ~= true and r.grade ~= "broken" then
        graded[#graded + 1] = { task = r.task, cost = spent.cost, passed = r.grade == "pass" }
        start = start + spent.start
        subagents = subagents + spent.subagents
        for source, n in pairs(spent.printed) do
          bytes[source] = (bytes[source] or 0) + n
        end
      end
    end
    local cost = Solved.cost(graded)
    if cost ~= nil then
      local line: string? = nil
      local ratio = if i > 1 then Solved.against(base, graded) else nil end
      if ratio ~= nil then
        local interval = ratio.interval
        line = string.format("%.2f times %s's", ratio.ratio, options.tools[1]!.name) .. (if interval == nil then
          ", from too few runs to say more"
          else
          string.format(" (95%%: %.2f to %.2f): ", interval.low, interval.high) ..
            (if interval.high < 1 then "cheaper" elseif interval.low > 1 then "dearer" else "no difference shown" end)
          end)
      end
      solved[#solved + 1] = { tool = tool.name, cost = cost, against = line, start = if start > 0 then start / #graded else nil end,
        subagents = if subagents > 0 then subagents / #graded else nil end }
    end
    if i == 1 then base = graded end
    local sources = ranked(bytes, function(n: integer): string
      -- About four bytes a token.
      return string.format("%.0f", (n / 4) / math.max(#graded, 1))
    end)
    if sources ~= nil then printed[#printed + 1] = { tool = tool.name, sources = sources } end
  end
  -- Each tool over the tuned tasks and over the held-out ones, where there are both.
  local held_of: mut {string: boolean} = {}
  local any_held, any_tuned = false, false
  for _, task in ipairs(options.tasks) do
    held_of[task.name] = task.held == true
    if task.held == true then any_held = true else any_tuned = true end
  end
  local sets: mut {ReportData.SetTotal} = {}
  if any_held and any_tuned then
    for _, tool in ipairs(options.tools) do
      for _, wanted in ipairs({ false, true }) do
        local passed, n, counted = 0, 0, 0
        local cost, refused = 0.0, 0.0
        for _, r in ipairs(results) do
          if r.tool == tool.name and r.grade ~= "unfit" and r.grade ~= "broken" and held_of[r.task] == wanted then
            n = n + 1
            if r.grade == "pass" then passed = passed + 1 end
            local spent = r.spent
            if spent ~= nil then
              counted = counted + 1
              cost, refused = cost + spent.cost, refused + spent.refused
            end
          end
        end
        local d = math.max(counted, 1)
        sets[#sets + 1] = { tool = tool.name, set = (if wanted then "held out" else "tuned" end), passed = passed, n = n,
          cost = cost / d, refused = refused / d }
      end
    end
  end
  -- Each tool that is not a control, against the controls' spread of one binary's noise.
  local bands: mut {ReportData.Band} = {}
  local is_control: mut {string: boolean} = {}
  local controls = options.controls or {}
  for _, name in ipairs(controls) do
    is_control[name] = true
  end
  if #controls > 0 then
    local function range(values: {number}): number, number
      local low, high = values[1] or 0, values[1] or 0
      for _, v in ipairs(values) do
        if v < low then low = v end
        if v > high then high = v end
      end
      return low, high
    end
    local function verdict(value: number, low: number, high: number, spread: boolean): string
      if not spread then return "one control, no spread" end
      if value < low then return "below the controls" end
      if value > high then return "above the controls" end
      return "inside the controls"
    end
    local rates: mut {number} = {}
    local costs: mut {number} = {}
    local refusals: mut {number} = {}
    for _, total in ipairs(totals) do
      if is_control[total.tool] == true then
        rates[#rates + 1] = total.passed / math.max(total.n, 1)
        costs[#costs + 1] = total.cost
        refusals[#refusals + 1] = total.refused
      end
    end
    local spread = #rates > 1
    local r_low, r_high = range(rates)
    local c_low, c_high = range(costs)
    local f_low, f_high = range(refusals)
    for _, total in ipairs(totals) do
      if is_control[total.tool] ~= true then
        local rate = total.passed / math.max(total.n, 1)
        bands[#bands + 1] = { tool = total.tool, lines = {
          string.format("passed %.1f%%; controls %.1f%% to %.1f%%: %s", rate * 100, r_low * 100, r_high * 100,
            verdict(rate, r_low, r_high, spread)),
          string.format("cost $%.4f a run; controls $%.4f to $%.4f: %s", total.cost, c_low, c_high,
            verdict(total.cost, c_low, c_high, spread)),
          string.format("refused %.2f a run; controls %.2f to %.2f: %s", total.refused, f_low, f_high,
            verdict(total.refused, f_low, f_high, spread)) } }
      end
    end
  end
  local tasks: mut {ReportData.Task} = {}
  for _, task in ipairs(options.tasks) do
    local rows: mut {ReportData.Row} = {}
    for _, tool in ipairs(options.tools) do
      local passed, unfit, n, counted, broken = 0, 0, 0, 0, 0
      local why: string? = nil
      local sum: mut {string: number} = { requests = 0, input = 0, output = 0, cache_read = 0, cache_write = 0,
        cost = 0, seconds = 0, tools = 0, runs = 0, refused = 0, first_read = 0, wall = 0, resends = 0, sorts = 0, compactions = 0 }
      local codes: mut {string: integer} = {}
      local helpers: mut {string: integer} = {}
      for _, r in ipairs(results) do
        if r.tool == tool.name and r.task == task.name then
          if r.grade ~= "broken" then n = n + 1 end
          if r.grade == "pass" then
            passed = passed + 1
          elseif r.grade == "unfit" then
            unfit = unfit + 1
          elseif r.grade == "broken" then
            broken = broken + 1
            why = why or r.why
          end
          if r.grade ~= "broken" then sum["wall"] = (sum["wall"] or 0) + r.wall end
          local s = r.spent
          if s ~= nil then
            counted = counted + 1
            sum["requests"] = (sum["requests"] or 0) + s.requests
            sum["input"] = (sum["input"] or 0) + s.input
            sum["output"] = (sum["output"] or 0) + s.output
            sum["cache_read"] = (sum["cache_read"] or 0) + s.cache_read
            sum["cache_write"] = (sum["cache_write"] or 0) + s.cache_write
            sum["cost"] = (sum["cost"] or 0) + s.cost
            sum["seconds"] = (sum["seconds"] or 0) + s.seconds
            sum["tools"] = (sum["tools"] or 0) + s.tools
            sum["runs"] = (sum["runs"] or 0) + s.runs
            sum["refused"] = (sum["refused"] or 0) + s.refused
            sum["first_read"] = (sum["first_read"] or 0) + s.first_read
            sum["resends"] = (sum["resends"] or 0) + s.resends
            sum["sorts"] = (sum["sorts"] or 0) + s.sorts
            sum["compactions"] = (sum["compactions"] or 0) + s.compactions
            for code, k in pairs(s.codes) do
              codes[code] = (codes[code] or 0) + k
            end
            for name, k in pairs(s.helpers) do
              helpers[name] = (helpers[name] or 0) + k
            end
          end
        end
      end
      local d = math.max(counted, 1)
      local function mean(k: string): number return (sum[k] or 0) / d end
      local grade = tostring(passed) .. " of " .. tostring(n) .. " passed"
      if unfit > 0 then grade = "unfit on this fixture" end
      if broken > 0 then grade = grade .. ", " .. tostring(broken) .. " broken" end
      rows[#rows + 1] = { tool = tool.name, grade = grade, requests = mean("requests"), cost = mean("cost"),
        wall = (sum["wall"] or 0) / math.max(n, 1), seconds = mean("seconds"), input = mean("input"),
        output = mean("output"), cache_read = mean("cache_read"), first_read = mean("first_read"),
        cache_write = mean("cache_write"), tools = mean("tools"), runs = mean("runs"), refused = mean("refused"),
        resends = if (sum["resends"] or 0) > 0 then mean("resends") else nil end,
        sorts = if (sum["sorts"] or 0) > 0 then mean("sorts") else nil end,
        compactions = if (sum["compactions"] or 0) > 0 then mean("compactions") else nil end, broken = why,
        refused_for = ranked(codes, function(k: integer): string return tostring(k) end),
        helpers = ranked(helpers, function(k: integer): string
          return string.format("%.1f", k / d)
        end) }
    end
    tasks[#tasks + 1] = { name = task.name, rows = rows }
  end
  local causes: mut {ReportData.Causes} = {}
  local guesses: mut {ReportData.Guesses} = {}
  for _, tool in ipairs(options.tools) do
    local refused, counted_runs = 0, 0
    local by_cause: mut {string: integer} = {}
    local cause_tasks: mut {string: mut {string: integer}} = {}
    local by_layer: mut {string: integer} = {}
    local by_name: mut {string: integer} = {}
    local name_tasks: mut {string: mut {string: integer}} = {}
    for _, r in ipairs(results) do
      local s = r.spent
      if r.tool == tool.name and s ~= nil then
        refused = refused + s.refused
        counted_runs = counted_runs + 1
        for tag, k in pairs(s.layers) do
          by_layer[tag] = (by_layer[tag] or 0) + k
        end
        for key, k in pairs(s.causes) do
          by_cause[key] = (by_cause[key] or 0) + k
          local per = cause_tasks[key] or {}
          per[r.task] = (per[r.task] or 0) + k
          cause_tasks[key] = per
        end
        for key, k in pairs(s.guesses) do
          by_name[key] = (by_name[key] or 0) + k
          local per = name_tasks[key] or {}
          per[r.task] = (per[r.task] or 0) + k
          name_tasks[key] = per
        end
      end
    end
    local listed: mut {ReportData.Cause} = {}
    local before = if earlier ~= nil then earlier[tool.name] else nil end
    local function shown(k: integer): string return tostring(k) end
    for key, k in pairs(by_cause) do
      local tag, name = key:match("^(%l+): (.*)$")
      local per_task = cause_tasks[key] or {}
      local breadth = 0
      for _, _ in pairs(per_task) do
        breadth = breadth + 1
      end
      local spread = (if breadth == 1 then "one task only, so fitting it is likely" else tostring(breadth) .. " tasks" end)
      listed[#listed + 1] = { tag = tag or "untagged", name = name or key, count = k,
        tasks = spread .. ": " .. (ranked(per_task, shown) or ""), was = if before ~= nil then before.causes[key] or 0 else nil end }
    end
    -- A cause the earlier round had and this one lacks is the change a fix is made for: it stays, at none.
    if before ~= nil then
      for key, k in pairs(before.causes) do
        if by_cause[key] == nil then
          local tag, name = key:match("^(%l+): (.*)$")
          listed[#listed + 1] = { tag = tag or "untagged", name = name or key, count = 0, tasks = "", was = k }
        end
      end
    end
    table.sort(listed, function(a: ReportData.Cause, b: ReportData.Cause): boolean
      if a.count ~= b.count then return a.count > b.count end
      if a.was ~= b.was then return (a.was or 0) > (b.was or 0) end
      return a.name < b.name
    end)
    if #listed > 0 then
      causes[#causes + 1] = { tool = tool.name, refused = refused, runs = counted_runs,
        layers = ranked(by_layer, shown) or "", causes = listed,
        was = if before ~= nil then tostring(before.refused) .. " refused snippets in " .. tostring(before.runs) ..
            " runs; by layer: " .. (ranked(before.layers, shown) or "none") else nil end }
    end
    local names: mut {ReportData.Guess} = {}
    for key, k in pairs(by_name) do
      names[#names + 1] = { name = key, runs = k, tasks = ranked(name_tasks[key] or {}, shown) or "" }
    end
    table.sort(names, function(a: ReportData.Guess, b: ReportData.Guess): boolean
      if a.runs ~= b.runs then return a.runs > b.runs end
      return a.name < b.name
    end)
    if #names > 0 then
      local more = #names - GUESSES_SHOWN
      while #names > GUESSES_SHOWN do names[#names] = nil end
      guesses[#guesses + 1] = { tool = tool.name, names = names, more = if more > 0 then more else nil end }
    end
  end
  return Report.render({ model = options.model, reps = options.reps, fixture = options.fixture, seed = options.seed or 0,
    effort = if #set > 0 then table.concat(set, ", ") else nil end, totals = totals, solved = solved, printed = printed, sets = sets, bands = bands,
    tasks = tasks, drop = if #dropped > 0 then table.concat(dropped, "; ") else nil end,
    against_note = if earlier ~= nil then AgentReport.unmatched(options, earlier) else nil end,
    agents_md = if options.without_agents_md == true then "AGENTS.md and CLAUDE.md left out of the fixture" else nil end,
    causes = causes, guesses = guesses })
end

return AgentReport
