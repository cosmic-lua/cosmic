--- The record eval/report.tmpl writes the agent evals' report.md from, and the stages that write its numbers.
--- [`agent.tl`] fills it.

local record Data
  --- One tool over every task.
  record Total
    --- The tool's name.
    tool: string
    --- The runs that passed.
    passed: integer
    --- The runs graded.
    n: integer
    --- Runs left out as unfit on the fixture, when there are any.
    unfit: integer?
    --- The mean cost of a run, in dollars.
    cost: number
    --- The mean tokens read from the cache in a run.
    cache_read: number
    --- The mean tokens written to the cache in a run.
    cache_write: number
    --- The mean output tokens of a run.
    output: number
    --- The cost of every run, in dollars.
    total: number
    --- Runs that ended with an error before their first request (left out of the passes above), when there are any.
    broken: integer?
    --- The mean of snippets the checker refused in a run.
    refused: number
  end

  --- What a solved task cost one tool: the dollars of its graded runs, failed ones too, over those that passed.
  record Solved
    --- The tool's name.
    tool: string
    --- Dollars for each run that passed.
    cost: number
    --- That cost against the first tool's, with its 95% interval; nil for the first, or where one solved nothing.
    against?: string
    --- The mean tokens of a graded run's first request, where it is known.
    start?: number
    --- The mean dollars its subagents spent, where they spent any.
    subagents?: number
  end

  --- Where the text one tool's model read came from.
  record Printed
    --- The tool's name.
    tool: string
    --- "source tokens, source tokens", most first: about how many tokens of a run each source printed.
    sources: string
  end

  --- One tool over the tasks of one set: the tuned tasks, or the tasks held out from tuning.
  record SetTotal
    --- The tool's name.
    tool: string
    --- "tuned" or "held out".
    set: string
    --- The runs that passed, and the runs graded.
    passed: integer
    n: integer
    --- The mean cost of a run, in dollars, and the mean of snippets the checker refused in a run.
    cost: number
    refused: number
  end

  --- One tool against the controls: a line for each of passes, cost and refusals.
  record Band
    --- The tool's name.
    tool: string
    --- Each line says the tool's value, the controls' range, and whether the tool is inside it.
    lines: {string}
  end

  --- One tool on one task: means of a run.
  record Row
    --- The tool's name.
    tool: string
    --- "N of M passed", or "unfit on this fixture".
    grade: string
    --- Requests (turns).
    requests: number
    --- Cost, in dollars.
    cost: number
    --- Seconds of wall time.
    wall: number
    --- Seconds spent in requests.
    seconds: number
    --- Input tokens.
    input: number
    --- Output tokens.
    output: number
    --- Tokens read from the cache.
    cache_read: number
    --- Tokens the first request read from the cache.
    first_read: number
    --- Tokens written to the cache.
    cache_write: number
    --- Tool calls.
    tools: number
    --- Of them, `run` calls.
    runs: number
    --- Of them, snippets the checker refused.
    refused: number
    --- The checker's codes and how many runs each refused, most first, when any.
    refused_for: string?
    --- Each Host helper and the mean of snippets that name it, most first, when any.
    helpers: string?
    --- The mean of snippets that repeated the one before to the letter, when any did.
    resends: number?
    --- The mean of snippets that sorted, when any did.
    sorts: number?
    --- The mean of times the conversation was summed up, when any was.
    compactions: number?
    --- The first line of the error of a run that ended before a request was answered, when one did.
    broken: string?
  end

  --- One root cause of refused snippets, from one tool.
  record Cause
    --- "lang", "stdlib", "prompt" or "untagged": the layer whose change removes it.
    tag: string
    --- What it is.
    name: string
    --- The refused snippets it was named in.
    count: integer
    --- Each task that had it, with how often, most first.
    tasks: string
    --- The refused snippets it was named in, in the earlier round the run is set against, when there is one.
    was: integer?
  end

  --- One tool's refusals by root cause.
  record Causes
    --- The tool's name.
    tool: string
    --- The snippets the checker refused.
    refused: integer
    --- The runs they come from.
    runs: integer
    --- The causes of the refusals by layer ("lang 4, stdlib 2"), most first.
    layers: string
    --- Each cause, most first.
    causes: {Cause}
    --- The same line of the earlier round the run is set against ("N refused snippets in M runs; by layer: ..."), when there is one.
    was: string?
  end

  --- One name a tool's agent tried that does not exist.
  record Guess
    --- The name and the code the checker gave ("Json.string_of (field_unknown)").
    name: string
    --- The runs that tried it.
    runs: integer
    --- Each task that had it, with how often, most first.
    tasks: string
  end

  --- One tool's guessed names.
  record Guesses
    --- The tool's name.
    tool: string
    --- The names, most tried first.
    names: {Guess}
    --- How many more there are than are listed, when there are.
    more: integer?
  end

  --- One task's rows, a row a tool.
  record Task
    --- The task's name.
    name: string
    --- Each tool's row.
    rows: {Row}
  end

  --- The report.
  record Report
    --- The model the agent ran.
    model: string
    --- Runs of each task with each tool.
    reps: integer
    --- The fixture tree's name.
    fixture: string
    --- What drew each template task's target (`--seed`).
    seed: integer
    --- The tools given an effort, as "name level, ...", when any.
    effort: string?
    --- Each tool over every task.
    totals: {Total}
    --- What a solved task cost each tool that solved one.
    solved: {Solved}
    --- Where the text each tool's model read came from, for the tools whose calls printed any.
    printed: {Printed}
    --- Each tool over each set of tasks, when some are held out and some are tuned.
    sets: {SetTotal}
    --- Each tool that is not a control, against the controls' spread, when there are controls.
    bands: {Band}
    --- Each task.
    tasks: {Task}
    --- The tools run with run text bullets left out, as "name: bullets; ...", when any.
    drop?: string
    --- Says that the earlier round (`--against`) has no tool of the names this round gives, and what names it has.
    against_note?: string
    --- Says the fixture's AGENTS.md and CLAUDE.md were left out, when they were.
    agents_md?: string
    --- Each tool's refusals by root cause, for the tools that had any.
    causes: {Causes}
    --- Each tool's guessed names, for the tools that had any.
    guesses: {Guesses}
  end
end

--- `n` with no decimal.
function Data.fixed0(n: number): string
  return string.format("%.0f", n)
end

--- `n` with one decimal.
function Data.fixed1(n: number): string
  return string.format("%.1f", n)
end

--- `n` with two decimals.
function Data.fixed2(n: number): string
  return string.format("%.2f", n)
end

--- `n` with three decimals.
function Data.fixed3(n: number): string
  return string.format("%.3f", n)
end

--- `n` with four decimals.
function Data.fixed4(n: number): string
  return string.format("%.4f", n)
end

return Data
