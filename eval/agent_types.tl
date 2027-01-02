--- What the modules of the agent's evals share ([`agent`]): a task, a tool under test, and the options of a round.

local Runs = require("eval.runs")

local record AgentTypes
  --- One task: what the agent is asked, and how its work is graded.
  record Task
    name: string
    --- The prompt, which says what to leave and in what form.
    prompt: string
    --- A second prompt, asked once the first's turn ended, in the same session (ask --continue): for a task about what the first turn saw.
    follow_up?: string
    --- A bash command run in an untouched copy of the fixture (after `setup`): its output is what a right answer
    --- leaves. `$tool` is the path of the first tool, and `$files` that of eval/testdata/files/<task name>, which
    --- holds what the task's truth and setup need, such as files written out in full. `$shared` is that of
    --- eval/testdata/files/truth, whose truth.tl answers the tasks that count, list or hash the tree: a
    --- cosmic program, run as `"$tool" - NAME ["$data"] < "$shared/truth.tl"`, not a pipeline of shell tools.
    truth: string
    --- A bash command run in the run's copy once the agent ended: its output must be the truth's. `$tool` is the
    --- path of the tool under test, for a task whose answer is a program to run, and `$files` as for the truth.
    check: string
    --- The project of eval/testdata the task works in, such as "shop", in place of `--fixture`: a small cosmic
    --- project of its own, whose builds and tests take a second, so a check may build it. Nil for `--fixture`.
    fixture?: string
    --- A bash command run in each copy before the truth and before the agent: what makes the tree the task starts
    --- from, such as a change that breaks its build; `$tool` and `$files` as for the truth. Nil for none.
    setup?: string
    --- The MCP servers the run is given, in one config, where the task needs them. Its truth runs with `$data`
    --- the path of the first one's data: the others are there to be passed over.
    servers?: {Server}
    --- A web API the run reaches over HTTP at a loopback port, where the task needs one: `{url}` in the prompt is
    --- its URL, and the run is given `--connect` to it. Its truth runs with `$data` the path of its data.
    site?: Site
    --- True for a task held out from tuning: the run text and the checker were not changed from its refusals, so
    --- the report's per-set totals say whether a change helps beyond the tasks it was made from. A task moves to
    --- the tuned set when a change is made from its refusals.
    held?: boolean
    --- True for a task on cosmic's own tree, `--fixture` a checkout of the tool's own source: each run's copy gets
    --- the tool in its build directory, its `built_from` row naming the copy ([`eval.artifact_row.with`]), so the copy is
    --- cosmic's own tree to it, as CI's copies of the tree are. A fixture that is not the tool's source makes the tool
    --- rebuild itself, which takes minutes.
    own?: boolean
    --- The targets of a task that is a template: each binds names to texts, and `{name}` in the prompt, truth, check
    --- and setup stands for its text. Each run binds one, drawn by the round's seed, the task and the rep
    --- ([`Agent.bound`]), so one task is many surfaces for the same skill and its answer's shape is not learned. Nil
    --- for a task with one target.
    choices?: {{string: string}}
    --- The limit of a run of it, in dollars (`agent ask --budget`); nil for none.
    usd?: number
    --- True for a task that `all` leaves out, as it costs far more than the rest.
    apart?: boolean
  end

  --- A web API of a task: a program started for each run, which serves its data at 127.0.0.1 on a port the
  --- kernel chose, and writes that port to the file its second argument names once it serves.
  record Site
    --- The Teal of its program, a main taking the data's path and the port file's.
    source: string
    --- The data it serves, in data.tsv beside it.
    data: string
  end

  --- An MCP server of a task: written for each run to a directory of its own beside its config, which the
  --- agent's tools may not read, so the agent reaches the data through the server alone.
  record Server
    --- Its name in the config: the agent requires `mcp.<name>`.
    name: string
    --- What it is for, as the config says to the model; nil for none.
    about?: string
    --- The Teal of its program, a main taking the data's path as its first argument.
    source: string
    --- The data it serves, in data.tsv beside it.
    data: string
  end

  --- A tool under test: its name in the report, and the cosmic binary.
  record Tool
    name: string
    path: string
    --- The run text bullets left out of its run tool (`--drop`), as the comma-apart starts of each; nil for none.
    drop?: string
    --- The file of the run text its runs give the agent ([`Agent.ablate`]); nil for the tool's own text.
    run_text?: string
    --- How hard its agent thinks (`--effort`); nil for the agent's default.
    effort?: string
    --- True to let its agent's snippets run programs (`--commands`), in the agent's sandbox, with the tool itself
    --- first on PATH as `cosmic`, so a snippet may run `cosmic test` or `cosmic fix`.
    commands?: boolean
  end

  --- What the command line asked for.
  record Options
    tools: {Tool}
    fixture: string
    out: string
    tasks: {Task}
    reps: integer
    model: string
    --- Each ask's deadline, in seconds: a task with a follow-up asks twice.
    timeout: integer
    --- True to leave AGENTS.md and CLAUDE.md out of each copy of the fixture (the truth's too), so the agent has
    --- only what the binary tells it; the report says so.
    without_agents_md?: boolean
    --- The runs database of the earlier round whose refusal causes the report sets beside this round's; nil for none.
    against?: string
    --- The round of the `against` database to read; nil for its newest.
    against_round?: string
    --- The names the earlier round gave its tools, by the names they have here (`--against-as NEW=OLD`).
    against_as?: {string: string}
    --- The round's name in the database (`--round`), as given; nil for the name of `out`.
    round?: string
    --- The database of the rounds (`--db`); nil for runs.db in `out`.
    db?: string
    --- The names of the only tools whose runs this process makes (`--arm`); nil for every tool.
    arms?: {string}
    --- How many tools run at once, each in a process of its own (`--jobs`); nil for [`Agent.default_jobs`] of the tools.
    jobs?: integer
    --- The tools that repeat one base tool's binary, named by `--control`: the report puts every other tool's
    --- totals against their spread, so a difference inside the noise of one binary reads as one.
    controls?: {string}
    --- eval/testdata, which holds the projects of the tasks that name one (`fixture`) and their wanted trees
    --- (files/<task>); eval/agent gives it. Nil where not given: then such a task is refused.
    testdata?: string
    --- What draws each template task's target (`--seed`): two rounds of one seed run the same targets. Nil for 0.
    seed?: integer
  end

  --- What an earlier round says of one tool ([`Runs.Earlier`]).
  type Earlier = Runs.Earlier

  --- A finished command: its exit status (124 for a timeout), and its standard output and error.
  record Output
    code: integer
    stdout: string
    stderr: string
    --- How long it ran, by the wall clock; nil where not timed.
    seconds?: number
  end

  --- What one run spent, from its session in sessions.db ([`Runs.Spent`]).
  type Spent = Runs.Spent

  --- One run's result ([`Runs.Result`]).
  type Result = Runs.Result

  --- What the evals do to the world. Tests give a fake.
  record System
    --- Runs `argv` in `cwd` with `env` (nil for this process's) for at most `seconds`.
    run: function(argv: {string}, cwd: string, env: {string: string}?, seconds: integer): AgentTypes.Output
    --- A new, empty directory, its name starting `prefix`.
    fresh: function(prefix: string): string
    --- Removes the directory `dir` that `fresh` made, and all in it.
    discard: function(dir: string)
    --- What one run spent: the session of `tool` whose directory's name holds `marker`.
    spent: function(tool: string, marker: string): AgentTypes.Spent?
    --- Writes `text` to the file `path`, making the directories it is in.
    put: function(path: string, text: string)
    --- Starts `argv` in `cwd` and waits, for at most `seconds`, until the file `ready` holds a port: the port,
    --- and a call that ends the program. Nil and why where it ended or did not say so in time.
    serve: function(argv: {string}, cwd: string, ready: string, seconds: integer): (string, function()) | (nil, string)
    --- Writes the tool `from` at `to`, executable, as one built from the tree at `root` (its real path).
    retarget: function(from: string, to: string, root: string)
  end

  --- What [`Agent.main`] runs in: the system, the environment, and the pause between two tries to commit a run.
  record World
    system: System
    env: {string: string}
    pause: function()
  end

  --- What a round keeps of its runs, where it keeps them: the result a run already has, which a round that goes on
  --- does not run again, and a call that takes each result as it is graded. Tests give none.
  record Store
    known: function(tool: string, task: string, rep: integer): AgentTypes.Result?
    record: function(tool: AgentTypes.Tool, result: AgentTypes.Result)
  end

  --- What [`Agent.freeze`] made of a tool: the tool as the round runs it, its arm for the database, and what to tell.
  record Frozen
    tool: Tool
    arm: Runs.Arm
    --- Said where the copy kept is not the binary now at the tool's path, or where the tool is no binary to copy.
    note?: string
  end
end

return AgentTypes
