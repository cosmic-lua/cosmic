# evaluating cosmic with a fresh agent

doc/design.md's second promise names the measure: a builder given only the
binary completes real work with less friction than elsewhere, and the
measure is a fresh agent given the binary and nothing else, journaling
what slowed it down. This directory is that measure, runnable: a task,
an arena to run it in, and a grader that checks the result without
trusting the agent's word.

Nothing here is part of the build, and CI never runs an eval: an eval
spends money and minutes on a model, and reaches the network to do so.

eval/ is part of cosmic's own tree: its modules are `eval.*`, and the
root's checks, tests and checked run (`--check-types`) cover it. The six
scripts of ci/bootstrap-files.txt that live here (`arena`, `check/grade`,
`result`, `round`, `solve`, `summarize`) also run standalone on the pinned
release, so they require the standard library alone. To run the tests and
the checks:

```sh
bin/cosmic test eval
bin/cosmic check .
```

## what an eval is

One agent, one task, one binary. The agent starts with no memory of
cosmic and no way to learn about it except from the binary itself. It
builds what the task asks, and keeps a journal of every attempt as it
goes. Afterward the grader runs the agent's project through cosmic and
the built executable through its paces, and the journal's ranked
summary says what to fix next. The fix goes in, the binary is rebuilt,
and the same task runs again: the numbers say whether it helped.

## running a round

[`eval/round`] runs a set of tasks for one model in one go, and is the way
to run a round; the steps below are what it does, and the fallback when
a part of it must be done by hand.

```sh
bin/zig build boot
eval/round all --model "$model"      # or notes,kv --jobs 2 --max-turns 150 --timeout 600
```

It takes `<task,...|all>`, `--model` (required), `--tool PATH` (the
binary under test; by default this checkout's, from internal/build/paths.tl),
`--out DIR` (default `~/.cache/cosmic/evals/<model>-<short commit>`;
a shared directory such as /tmp lets another user swap what a round runs),
`--run N` (the arena is `<out>/<task>/run-<NNN>`, 1 by default),
`--jobs N` (solvers at once, 3), `--max-turns N` (150) and `--timeout S`
(600). It lays every arena, runs the solvers up to `--jobs` at a time,
and only when the last has ended grades each arena in turn, so a solver
still running cannot slow a check that times something. Each arena then
holds `summary.txt` ([`eval/summarize`]'s report), `solve.log`, the
grades under `grades/<n>/` and `result.json` ([`eval/result`]); `<out>/index.txt`
has a line per task, `task status turns cost verdict`, and the exit
status is 1 when any task did not pass. Its concurrency is not
measured: `--jobs` is the only limit on solvers, and a host too busy for
the timing checks shows as a `check: TIMEOUT` or a flaky check, not as a
warning.

## preparing a run

Build once at the commit under test (`bin/zig build boot`). Claude and
Codex use the same task, journal, binary and grader, but each gets a new
arena and a fresh agent. Do not show either agent another run's output.

```sh
tool=$(bin/cosmic-bootstrap --standalone internal/build/paths.tl "$PWD")/bin/cosmic
eval/arena notes "$tool" ~/.cache/cosmic/evals/notes/claude/run-001
eval/arena notes "$tool" ~/.cache/cosmic/evals/notes/codex/run-001
```

The arena takes the tool itself, from the build directory internal/build/paths.tl
names, not this checkout's [`bin/cosmic`], a script that runs it.

Choose new absolute paths outside the checkout; an existing destination
is an error, never deleted. The arena contains [`bin/cosmic`] (that tool),
`project/TASK.md` (task plus journal contract), `tmp/` (the solver's
`TMPDIR`, its one sanctioned place outside `project/`), `PROMPT.md` (the
entire launch prompt), and `inputs.sha256`. Give the solver only PROMPT.md's
contents. The parent keeps metadata, grading output and other runs out
of the solver's project. The prompt varies only in arena paths.

## conditions shared by both runners

- **No cosmic context.** A fresh agent, no inherited conversation,
  repository instructions, prior journals or coaching about cosmic.
  Generic platform instructions and ordinary tools are fine. The
  binary is the only source of cosmic information: no repository,
  skills, plugins, web searches or other outside sources may supply it.
  Tool availability alone is not contamination; using an outside source
  about cosmic is. Record any known contamination and invalidate that run.
  A host can carry cosmic knowledge the solver never asks for: a synced
  cosmic skill under `~/.claude/skills`, or repository instructions pulled
  in through environment variables. Isolate the runner's configuration
  (below) and confirm afterward that no tool call named this checkout or
  a skills directory.
- **Work in the arena.** Explicitly set `project/` as the working directory,
  prepend the arena's `bin/` to PATH and set TMPDIR to the arena's `tmp/`
  for every shell call. A Work
  subagent's default directory is still the parent's workspace. Reading
  the binary itself, including `strings`, is fair. No delegation.
- **Bounded.** Use a 600-second solver deadline. Claude's timeout enforces
  it; the Work parent monitors elapsed time and interrupts at the deadline.
  Record actual elapsed time and enforcement method. A turn cap is an
  additional runner-specific limit, not a claim of equal model budgets;
  eval/solve sets it to 150 so that, at the several seconds a turn
  solvers have taken, the deadline usually binds first.
- **Independent grading.** After the solver stops, run
  `eval/check/<task> <absolute-arena>` and save stdout/stderr as
  `grade.log` outside `project/` ([`eval/round`] saves it in the grade's
  `grades/<n>/`). The grader keeps its own deadline, 30 seconds (60 for
  jobs, mirror and relay, whose checks wait out timeouts of their own;
  `deadline` in `TASKS`), and on overrunning it ends the grade, prints
  `check: TIMEOUT` and exits 124: a timeout is distinct from an
  assertion failure, `check: FAIL`, exit 1. The grader requires recorded tests and
  examples (including guide doctests), checks formatting, runs a hidden
  test of the library API the task names, builds exactly
  `o/bin/<task>`, then exercises it without supporting files or
  environment (see [grading](#grading)). It runs on the pinned bootstrap
  cosmic, which is no solver dependency either; run
  [`bin/cosmic-bootstrap`] once beforehand, so its first download is not
  counted against the grader's time. Its builds are cold: the arena's
  cosmic runs with `HOME` and `XDG_CACHE_HOME` in the arena's
  `grade-home/`, and the shared compile and verdict caches off, so a
  grade writes nothing under the evaluator's `~/.cache` and does not
  depend on what ran before; delete `grade-home/` with the arena.
- **Evidence.** Preserve the project and journal. Any path a tool call
  named outside the arena is a boundary breach to record; read the
  transcript for them, as no tool lists them all. Preserve a full transcript
  where the runner supplies one; a journal is not a replacement transcript.
  Validate claims against available outputs and reproduce uncertain ones.
- **Named.** Record runner, exact model/settings, commit, input hashes,
  start/end times, completion or timeout, grading exit code and verdict.
  Keep usage metrics if supplied; unavailable metrics are `null`, not zero.
  Compare commits within a fixed runner/model/settings first. A paired
  Claude/Codex result compares the whole agent setup, not just the model.

## Claude Code

Use a fresh noninteractive session, without resume or inherited project
instructions, and set the model explicitly. [`eval/solve`] launches it
for an arena in a sandbox, and writes `transcript.jsonl`, `stderr`,
`started_at`, `finished_at` and `exit_code` beside PROMPT.md:

```sh
eval/solve "$dir" --model "$model"    # --max-turns 150 --timeout 600 by default
```

The sandbox is a [`cosmic.sandbox`] policy, as `cosmic test` holds its
workers: the solver, and every process it starts, has a root of its own
holding only

- the arena's `project/`, `tmp/` (its `TMPDIR`), and `config/` and
  `home/` (its `CLAUDE_CONFIG_DIR` and `HOME`, fresh each run, outside
  `project/`), to change; the arena's `bin/`, read-only;
- the `claude` found on PATH, links resolved: a native executable alone,
  or a script's directory and its interpreter;
- read-only, `/usr` (and the links `/bin`, `/lib`, `/lib64` into it) and
  `/etc`, for the shell, the tools its Bash calls start, the loader, and
  passwd, resolv.conf and the CA store (and so `/etc/claude-code`,
  Claude Code's managed settings, on a host that has them: check that
  it does not); `/dev/null`, `zero`, `full`,
  `random` and `urandom`; a `/proc` of its own pid namespace;
- the CA bundle `SSL_CERT_FILE` and `NODE_EXTRA_CA_CERTS` name, and, in a
  Claude Code cloud session, `/home/claude/.claude/remote/.oauth_token`
  alone, without which the CLI is not logged in;
- a `/tmp` of its own, gone with it: a stray `/tmp/x` write lands
  nowhere on the host.

No checkout of this repository, `~/.claude`, `~/.cache/cosmic`, skills
directory (`/mnt/skills`, `/home/claude/.claude/skills`), other arena or
user config is there to read. Its environment is the CA bundle variables, any Anthropic credential or endpoint variable
the host sets, and its own PATH (the arena's `bin/` first), `HOME`,
`CLAUDE_CONFIG_DIR`, `TMPDIR` and `COSMIC_TEST_SANDBOX=0`, and nothing
else: the variables a cloud session sets that bring the checkout's instructions or a synced
skill back in (`CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD`,
`CLAUDE_ADDITIONAL_DIRECTORIES`, `CLAUDE_CODE_SYNC_SKILLS`) are never
passed. Its network holds one host, the API's (api.anthropic.com, or
the one `ANTHROPIC_BASE_URL` names), reached through the sandbox's
relay, which goes through the host's proxy where the host has one; the
relay refuses every other host, the CLI's telemetry and updates among
them. The solver runs as the caller's user, or, for a root caller, as a
user of the sandbox's own, in a user namespace of its own, holding no
capability, with every path but the arena's four read-only. A Landlock
ruleset holds it, under which the kernel refuses a root of its own to a
test worker it starts, so the environment also carries
`COSMIC_TEST_SANDBOX=0`: the solver's `cosmic test` runs its workers
unsandboxed, which it would do anyway, and says so. The grader runs
under the same pin (below).

The sandbox needs Linux with Landlock and user namespaces the caller may
make: where `cosmic test` sandboxes its workers, eval/solve sandboxes the
solver. A host whose policy refuses them to an unprivileged user
(Ubuntu's AppArmor restriction) does not.
Where the kernel refuses one, or a `/proc` of the sandbox's own (a
container that masks `/proc`), eval/solve
fails before the solver starts
rather than running it unconfined. There, and on macOS, launch by hand
as below, where the isolation is by convention only: an empty `CLAUDE_CONFIG_DIR` leaves out
user skills, plugins, hooks and instructions (credentials still come
from the environment), and the three variables above are unset. Probe
once with `claude -p "list your skills"` under the same settings before
trusting the setup.

```sh
config=$(mktemp -d)
cd "$dir/project" && env -u CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD \
  -u CLAUDE_ADDITIONAL_DIRECTORIES -u CLAUDE_CODE_SYNC_SKILLS \
  CLAUDE_CONFIG_DIR="$config" TMPDIR="$dir/tmp" PATH="$dir/bin:$PATH" \
  COSMIC_TEST_SANDBOX=0 timeout 600 \
  claude -p "$(cat "$dir/PROMPT.md")" \
  --model "$model" --disable-slash-commands \
  --tools "Bash,Read,Write,Edit,Glob,Grep" \
  --allowedTools "Bash,Read,Write,Edit,Glob,Grep" \
  --disallowedTools "Skill,WebSearch,WebFetch,Agent,Task,ToolSearch,SearchSkills,ListSkills,SearchPlugins,ListPlugins,SearchMcpRegistry,Workflow,SendMessage,Artifact,NotebookEdit,SendUserFile" \
  --max-turns 150 --output-format stream-json --verbose \
  < /dev/null > "$dir/transcript.jsonl" 2> "$dir/stderr"
```

Record `deadline_method` as [`eval/solve`] or `timeout 600`. Either way,
run [`eval/summarize`] over the transcript: its `CONTAMINATION` lines are
the second line of evidence, for the few names it searches for (below).

`eval/summarize <transcript.jsonl>` is specifically a Claude stream-json
reader. Beyond turns, tool calls, minutes and cost it counts failed tool
calls, `cosmic docs` lookups with no exact match, the call at which
`cosmic test` first passed (a Bash call whose command names it, its result
holding its passing summary, `test: N tests passed in ...`) and the
journal's writes, then gives a `CONTAMINATION` line for each of this
checkout, `.claude`, `/mnt/skills`, `/etc/claude-code`, CLAUDE.md and
AGENTS.md that a tool call named. It is a search of the text each call was
given, what it writes included, so each line is a lead to confirm in the
transcript. Any other path out of the arena (another arena, a home
directory, `../..`) is not reported, and only reading the transcript finds
it, which matters most after a manual launch. The sandbox
is the enforcement. Keep it for Claude; do not feed Work results into it. `--bare`
previously dropped the credential helper, and bypassing permissions was
refused; neither is required for this eval.

## Codex in ChatGPT Work

The parent reads PROMPT.md and uses its exact contents as `message` in
`collaboration.spawn_agent`, with these settings:

```json
{
  "task_name": "notes_eval",
  "fork_turns": "none",
  "model": "gpt-5.6-sol",
  "reasoning_effort": "medium"
}
```

Supply no repo context or launch explanation to the child. Let it use
normal tools; do not mediate individual commands or help when it gets
stuck. Monitor from the parent without sending hints. On completion,
retain the final response and independently run the same grader. At the
deadline interrupt the agent and record a timeout before grading partial
work; do not resume it to repair the result.

The current collaboration interface does not export the full transcript,
turn count or cost. Mark those unavailable. Record the journal, final
response, elapsed time and grader log rather than claiming a full trace.
Fresh-context and repo-access probes found no accidental cosmic leakage
with this setup; it is not a filesystem security boundary.

## reporting a run

[`eval/result`] writes `result.json` next to PROMPT.md from the arena's
transcript, timestamps, exit status, summary and the grade
(`eval/result <arena> [--grade-exit N] [--grade-log PATH]`, which
[`eval/round`] runs for you). It takes the turn count, cost and token
usage from the transcript's final `result` event and the model, Claude
Code version, tools, skills and MCP servers from its `init` event.
`status` is `completed`; `turn_cap` (the CLI stopped at `--max-turns`);
`timeout` (the solver exited 124); `no_result` (no `result` event and
another exit status: a crash); or `api_error` (the CLI reported an
error of another kind).
`commit` is the binary's, when the checkout built it, and
`harness_commit` this checkout's. Thinking tokens are counted in
`output_tokens`; `thinking_tokens` is the CLI's own breakdown
(`usage.output_tokens_details.thinking_tokens`), `null` where it gives none. By hand, keep a small `result.json` next to PROMPT.md,
written by the evaluator:
`runner`, `model`, `reasoning_effort`, `commit`, `started_at`, `finished_at`,
`elapsed_seconds`, `status`, `deadline_method`, `grade_exit_code`,
`grade_verdict`, `contamination`, `transcript`, `turns`, `tool_calls`, and
`cost_usd`. Use `null` for unavailable fields. `inputs.sha256` identifies
all solver inputs; record the harness commit separately when it differs
from the binary commit. A run commits nothing. If it reveals a real fix,
that fix is the PR; cite the run's evidence and limitations.

## writing a task

A task file is Markdown under `eval/task/`, and [`eval/arena`] appends
[`eval/journal.md`] to it. Whatever the task itself asks the agent to
build, hold it to the same bar, and grade every part of it for real:

1. **Tests.** The project must ship tests `cosmic test` discovers and
   passes. Non-negotiable, whatever else the task asks for.
2. **Examples, or another form of code docs, where the task's own
   code has a public shape worth demonstrating.** Worked examples
   `cosmic test` also runs and `cosmic docs` shows under the symbols
   they demonstrate; name this requirement explicitly rather than
   leaving it implied, the same as any other.
3. **A green build, fast.** `cosmic test` and `cosmic check`
   both pass, and pass in seconds -- the grader runs them for real,
   the way a project's own CI would, not just checks that the files
   exist. A task too big to build and test quickly is too big for
   this harness.
4. **A binary that stands on its own and says what it does, when the
   task asks for one.** Built by `cosmic build`, runs with nothing
   beside it -- and answers `--help` (or whatever the task names) with
   real usage text; a binary that only works when its author already
   knows the commands is not yet a finished tool.

Each requirement the task names is one the grader runs; a task must
say what it asks for in its own words, so the grader is never checking
something the agent was never told. Beyond that bar, what has worked:

- **Say what is fair game and what is not**, in the task's own words:
  the binary is the only source, no skills, no web, no prior knowledge
  of anything called cosmic, work only in this directory.
- **Ask for something a grader can check**: named commands with exact
  output, a file the tests must live in, an executable that must run
  with nothing beside it.
- **Use the standard library that exists.** A task that needs a module
  cosmic does not have yet measures the gap, not the tool.
- **Pair it with checks** in the grader (below), run by
  `eval/check/<task>`, which takes the arena directory and ends in a
  verdict line.
- **Say what, never how.** Name the outcome -- tests that pass, examples
  cosmic checks, code formatted the way cosmic formats it, a binary that
  runs alone -- and never the cosmic command that gets it. Finding the
  command is the thing being measured; a task that names `cosmic test`
  has already answered it. The grader, not the task, runs the commands.
- **Say what the binary's environment will be.** The grader runs it with
  an empty environment; the task says so in the same words.
- **Keep the journal contract out of the task.** It is the same for
  every task and lives in [`eval/journal.md`].
- **Name a library API the grader holds the project to.** A task whose
  checks only run the executable is met by glue around the standard
  library, with every decoded value cast to the shape it is assumed to
  have. Each task but pack also names its module and a small API --
  exact names, records, enums, an interface, a generic, methods, a
  `<close>`-able value -- that a hidden test (below) compiles against
  and calls, so a type the project exports as `any`, or a value cast
  rather than checked, fails it.
- **Write it as `cosmic fix` leaves it, whatever the project
  declares.** The task is the solver's TASK.md, inside the project
  whose `cosmic check` the grader runs. Name the API as a list
  item's head before a `:` (`` - `jobs.Plan`: a record ``), and write
  no other code span spelling a name in the module (a file named
  `notes.db`, under notes, spells its `db`): `fix` would link it once
  the project declares it ([`internal/build/eval_task_links_test.tl`] holds every task to
  this).

## grading

One grader, [`eval/check/grade.tl`], grades every task; each
`eval/check/<task>` runs it for that task on the bootstrap cosmic with
`--standalone`, which loads no module beside the file, so the plumbing
and every task's checks live in that one file, requiring `cosmic.*`
modules only. For each task it

1. requires `project/JOURNAL.md` to be a regular file with something
   in it, as the journal contract asks -- what it says is the
   reader's to judge, not the grader's;
2. clears the runs `project/o/build.db` records, runs the arena's own
   `bin/cosmic test` (workers unsandboxed, as for step 4), and requires
   a passing test and a passing example (or doctest) among the runs
   that test recorded;
3. runs `cosmic check` with `JOURNAL.md` set aside;
4. for a task that names a library API, copies the project, but for
   its `o/`, into a temporary directory, adds the task's hidden test,
   [`eval/check/testdata/<task>_api_test.tl`](check/testdata), and runs
   `cosmic test` on that file alone there (unsandboxed, as step 2):
   each test that fails, or each line the compiler refuses (a module, type or method missing, a
   type that does not fit), is a `check: FAIL hidden api: ...` line.
   The solver never sees the test, the project never holds it, and
   the copy is removed afterward; its output is kept as a
   `check-<n>.out`;
5. runs `cosmic build`;
6. copies `o/bin/<task>` -- only when that build passed and named it --
   alone into the arena's `empty/`, and runs the task's checks there,
   the executable with an empty environment but for a variable a check
   names.

Both `cosmic test` steps run with `COSMIC_TEST_SANDBOX=0`, and
`COSMIC_CI_REQUIRE_SANDBOX` removed, whatever the grader's own
environment holds: a Landlock ruleset holds the solver, where cosmic
cannot sandbox a worker, so its `cosmic test` ran unsandboxed, while the grader's host can sandbox. Left
to the host, a test that reached the network or a socket file without
declaring it in [`Test.policy`] would pass for the solver and fail at
grading. The hidden tests still declare what they use
([`eval/check/testdata_test.tl`] holds them to it), so they also pass
sandboxed.

Each step's output is kept in the arena as `grades/<n>/check-<k>.out`, n
one past the last grade's, so a re-grade keeps the evidence of the one
before; a server task's is `check-serve.out` there (relay's
`check-relay*.out`). The grader's first line, `check: logs <dir>`, names
that directory. Every check prints one `check: ok` or `check: FAIL`
line, and the last line is `check: PASS` or `check: FAIL`, exiting 0 or
1, or `check: TIMEOUT`, exiting 124, when the task's deadline passed
first.

To add a task: write `eval/task/<task>.md`, a function `<task>(g)` in
grade.tl's section for it, built from the helpers above them (`expect`,
`refuses`, `help`, `run`, `write`, `check`, and for a server `serves`,
`stops` and `exchange`), an entry in `TASKS` (how long one run may take, and the whole grade's
`deadline`, 30 seconds or 60 for a task that waits out timeouts of its
own, whether its stdin is /dev/null and its children outlive it, and the
files a solver's own runs leave in the project that would answer for
the executable, and whether it has a hidden API test),
`eval/check/testdata/<task>_api_test.tl` for that test -- under
`testdata/`, so this tree neither builds nor runs it -- and
`eval/check/<task>`, a copy of a sibling naming the task. Before running
a model on it, add a solution that passes, at
`eval/check/testdata/project/<task>`, and to
[`eval/check/fixtures_test.tl`] a test that it does, one that it fails
the right checks with a fault a solver could make, and one for a
solution where nothing works. Grade a mutation for each other check that
matters by hand, the hidden test's included, and see it fail where it
should. `bin/cosmic test eval/check` grades every solution there, so a
change of the language that a solution or a hidden test does not follow
fails in this tree and not in a paid round.

A solver cannot reach the solutions: its arena holds the task and the
tool, [`eval/solve`] confines it to that directory and the system's, and
the tool carries nothing of `eval/check/testdata`, which the same test
holds it to. A solver run by hand without that sandbox could read this
checkout, so run it on a host, or as a user, that has none.

## reading a journal

The summary at the top ranks what slowed the agent, with the log
entries it refers to; read those entries, not the ranking alone. The
solver rewrites it after every entry, so a run stopped at the deadline
or the turn cap still has one, current as of its last write. A journal
written once at the end (`journal_writes` of one or two) is a
retelling: weigh the transcript and [`eval/summarize`]'s counts over its
ranking. Then:

- **Check every claim about the tool against the transcript and the
  grader.** An agent that misread its own probe will rank the misreading
  first.
- **A guess that held up is still a gap**: the agent learned it from
  trying, not from the tool. The "guessed rather than learned" list is
  where the next help line or error message comes from.
- **"The one change that would have helped most"** has been right every
  time so far, and cheap. Start there.

[`bin/cosmic-bootstrap`]: https://github.com/cosmic-lua/cosmic/blob/main/bin/cosmic-bootstrap
[`bin/cosmic`]: https://github.com/cosmic-lua/cosmic/blob/main/bin/cosmic
[`internal/build/eval_task_links_test.tl`]: https://github.com/cosmic-lua/cosmic/blob/main/internal/build/eval_task_links_test.tl
[`eval/arena`]: arena
[`eval/check/fixtures_test.tl`]: check/fixtures_test.tl
[`eval/check/grade.tl`]: check/grade.tl
[`eval/check/testdata_test.tl`]: check/testdata_test.tl
[`eval/journal.md`]: journal.md
[`eval/result`]: result
[`eval/round`]: round
[`eval/solve`]: solve
[`eval/summarize`]: summarize
[`Test.policy`]: https://github.com/cosmic-lua/cosmic/blob/main/cosmic/test.tl

## cosmic agent's own evals

The evals above measure a builder that knows nothing of cosmic. [`eval/agent`] measures `cosmic agent` itself: what
it spends to do fixed work, and whether the work is right. A change to the agent, such as code mode (the run tool
and [`cosmic.agent.host`]), is judged by running the same tasks with the binary before it and the binary after it.

```sh
fixture=$(mktemp -d) && git archive "$commit" | tar -x -C "$fixture"
ANTHROPIC_API_KEY=... eval/agent --tool before=/path/to/old/cosmic --tool after=/path/to/new/cosmic \
  --fixture "$fixture" --out ~/.cache/cosmic/evals/agent-$(date +%Y%m%d)    # --tasks all --reps 2 --model sonnet
```

Each task ([`Agent.tasks`] in [`eval/agent.tl`]) asks the agent to leave a result in a fixed form, most often
`answer.txt`. A task has two commands: `truth`, run in an untouched copy of the fixture, and `check`, run in the
run's copy once the agent ends. The run passes when their outputs match, line by line, with trailing blanks dropped.
So grading never reads the agent's words, and a task stays right on any fixture, because its truth is computed from
that fixture. A task that changes the fixture's sources is run with `--grant .:rwxc`, as the agent holds a checkout's
sources read-only to its snippets. A task whose truth comes out empty, such as a rename of a name the fixture no longer has, is marked
unfit, not graded.

A task named `search-<x>` is not in [`Agent.tasks`] but is a directory, `eval/testdata/files/search-<x>`: the prompt,
what the program that the model writes must print, and the files it starts from. These tasks look for what in cosmic
makes a model fail or lose turns, so `all` leaves them out, and each run keeps its whole conversation. A new one needs
no code. A pass says only that the program checks and prints what it must: read the run to see how. Each run has a limit of 5
cents, which it can pass by its last request, and a round is refused where those limits come to more than $2. On GitHub, name them in the `tasks` of agent-eval.yml once they are on main, with `reps` 1: its two arms are
one binary, so they are two runs of each task.

The task `long-letters` is there for what a long conversation loses. Its 24 letters are about 180,000 tokens, which the
agent must read whole, so `cosmic agent` sums the conversation up at least once on the way. The prompt also gives facts to hold on
to, which the second prompt asks for. `all` leaves it out, as a run costs several times what another does. The report
says how many times a run was summed up: a run with none says nothing of compaction.

Each tool has its own `HOME` and `XDG_DATA_HOME`, so each keeps its own sessions.db. The report reads from it, for
each run, the requests (turns), the input, output and cache tokens, the cost, the seconds, and the tool calls (and
how many of them were run). `<out>/report.md` gives, for each task and tool, the passes and the mean of each number;
`<out>/results.json` has each run; `<out>/<tool>/<task>-<rep>.txt` has what the run left, the truth, the agent's
words and its stderr. The exit status is 1 when a graded run failed.

Nine tasks are templates (largest, todos, requires, tests, undocumented, imports, error-lines, longest-lines,
append-many): each run draws the directory it reads from a short list, by `--seed N` (0 where not given), the task
and the rep, so the reps of one round meet different directories and a prompt cannot fit one answer's shape. The
same seed draws the same directories; a round goes on only with its seed, and the report names it. Compare two
seeds' pass rates to see whether a change helps beyond the targets it was tuned on.

`--no-agents-md` leaves AGENTS.md and CLAUDE.md out of every copy of the fixture (the truth's too), so the agent has
only what the binary tells it, and the report says so. Run a round with it, for example:

```sh
eval/agent --tool base=/opt/evaltools/cosmic --fixture /tmp/evfix --out /tmp/ev/r1 --model haiku \
  --tasks json-legs,write-dirs --reps 6 --no-agents-md
```

The report also gives the dollars for each solved task: the cost of every graded run, the failed ones too, over the
runs that passed, with each task weighed alike ([`eval/solved.tl`]). It sets each tool against the first one named, with a 95% interval, and calls it
cheaper or dearer only where the interval leaves out 1. It takes three runs of each task in each arm at the least. "What
the tools printed" says about how many tokens of a run came from each `cosmic` verb, from reading files and from
refusals ([`eval/printed.tl`]). It also says at how many tokens a run starts, what its first request sent.

Every run is also a row of `<out>/runs.db` (SQLite; `--db PATH` puts it elsewhere): its round, arm, task, rep,
model, grade, requests, tokens, cost, refusal codes, causes and layers, and the sha256 of the binary that ran it. The
database is the source of truth: report.md and results.json are built from it. A round has an id (`--round ID`;
the name of `--out` where not given), so the same command, run again, goes on where the round stopped: it skips each
run the database holds, and runs again each run that was "broken". Each arm's binary is copied to
`<out>/<arm>/tool/cosmic` when the round begins, so a rebuild of the tree under the round does not change an arm, and
a round refuses an arm whose binary is not the one it began with (a new round id in the same `--out` copies each
binary again). A round also goes on only with the model, reps, `--fixture` and `--no-agents-md` it began with, and a
database that cannot say whether a run was made (it is locked, say) ends the round rather than pay for the run again. A graded run
the database refuses is put again, five tries in all, before the round gives up.
`<out>/round.log` says what each step did.

`--jobs N` runs N arms at once, each in a process of its own (`--arm NAME` runs one arm alone and writes only the
database, for a round spread over calls; it exits 0 when it stops early, as the database notes the stop, so any other
exit is a crash, and the round that started it writes no report). `--drop BULLETS` (or `--drop NAME=BULLETS`) leaves bullets out of the run
text of an arm, by their first words, such as `--drop Host.check,Host.edit`: the ablation of a
bullet is a round that differs from another in this flag alone. The round gives the arm its own text less them (`cosmic
agent ask --run-text`), and refuses, before the first run, words that start no bullet, and a binary with no
`--run-text`. `--against RUNS.db` sets the report against an earlier
round of that database (the newest other round in it, or `--against-round ID`); `--against-as NEW=OLD`
names the arm of that round an arm here is set against, and the report says when no arm matches. An
arm renamed since is matched by the sha256 of its binary with no `--against-as`.

Give `--out` a directory in /tmp, then, once the round has ended, copy runs.db (which a later `--against` reads),
report.md and results.json where they should stay: on a network mount
(such as the project's) every run ends with "cache leaf has a different owner". A run that ends with an error before
its first request is graded "broken", not "fail", with the first line of its error in the report. When no run before
it made a request, it ends the round at once and the command prints why, so a wrong flag or path costs seconds.

The report also reads each run's refusals. "refusals by root cause" names each cause of a refused snippet, with its
layer: `lang` (a rule of the language or checker), `stdlib` (a name or shape the library lacks) or `prompt` (only the
run text's wording). The rules are in [`causes.tl`], each with the reason beside it; a refusal no rule names is
`untagged`, listed by its code, and wants a new rule. The layer with the most refusals is where the next change
should go. "names the model guessed that do not exist" lists each unknown field, module and variable the model tried,
by the number of runs, and a name that recurs is a candidate for an alias, a function or a better hint. Each task row
also counts the snippets sent again to the letter and the snippets that sort.

To add a task, add it to [`Agent.tasks`]. Its prompt must say exactly what to leave and in what form. Its truth must
be a plain shell command that gives the one right answer. Prefer work of several steps over a fixture as large as
this repository, where the agent's way of working shows in what it spends.

[`Agent.tasks`]: agent.tl
[`causes.tl`]: causes.tl
[`cosmic.agent.host`]: ../cosmic/agent/host.tl
[`eval/agent.tl`]: agent.tl
[`eval/agent`]: agent
[`eval/printed.tl`]: printed.tl
[`eval/solved.tl`]: solved.tl

## work on cosmic's own tree

[`eval/tree`] measures what an agent pays to change cosmic: it says which of two commits of cosmic, or which of two
agents or models on one commit, costs less for each solved task.

```sh
eval/tree --arm old=origin/main~40 --arm new=HEAD --out /tmp/tree --prepare       # asks no model
ANTHROPIC_API_KEY=... eval/tree --arm old=origin/main~40 --arm new=HEAD --out /tmp/tree --model haiku \
  --reps 6 --run-usd 0.2 --round-usd 10
```

A task ([`eval/tree_tasks.tl`]) is a small fix that has landed. Its change is kept in
`eval/testdata/files/<task>/change.diff`. It is undone in each arm's own commit, not taken from the commit before it: a
checkout builds its own tool, so two arms on one old commit would measure one tool. A run gets the tree without the
fix and without its tests, as a repository of one commit with no remote, and is graded by those tests.

`--prepare` proves the graders and costs nothing: on each commit, the tests must fail without the change and pass with
it. A task that fails that, or whose change no longer undoes, is said to be UNFIT, leaves every arm, and makes the exit
status 1. Take such a task out, or put a later fix in its place. The first tree in each of the `--jobs` slots
takes some minutes to build, and each further one about a minute. A prepared task takes about 0.7 GB in `--out`, and
each slot about 4 GB.

The pinned release that a checkout builds with is newer than some of the fixes. A run that asks it for
documentation, which may tell the fix, fails, and the report's "pinned release" source shows it.

Both sandboxes refuse a server on the loopback address or a Unix socket, so `cosmic test` skips the tests that need one
in a run, and the grade runs them. In a Claude Code cloud session, `git` is a wrapper that can fail in a run: run a
paid round elsewhere.

A round spends money, so it needs `--round-usd`: no run starts unless `--run-usd` more still fits, and `--run-usd` ends
each run. Each agent looks at it between requests, so a run can pass it by its last request. It goes on where it stopped, as [`eval/agent`] does, and its report is the same.

`--runner pi` has the host's Pi do them ([`eval/pi.tl`]), in the same sandbox, with the checkout's AGENTS.md, its four
usual tools, and nothing that a user adds. It is the program of Pi's GitHub release, with the files beside it. Pi has
no limit of dollars, so an extension of the run's own ends one at `--run-usd`. Its
"refused" counts each command that did not exit with 0. It asks the Claude API alone.

`--runner claude` has the host's Claude Code do the tasks in place of the arm's `cosmic agent` ([`eval/claude.tl`]), as
`--runner new=claude` for one arm. It has what the checkout gives it (AGENTS.md, `.claude/`), its usual tools and its
subagents, in a sandbox that reaches the API's host alone. It has no web tools, as the fixes are public, and nothing
that a user adds: no connectors, plugins, memory or instructions of their own. So it starts at fewer tokens than a
session in use does. Two arms on one commit compare the two agents. The report says at how many tokens a run starts and
what of its cost its subagents spent. Its "refused" are tool calls that failed, and a run past `--timeout` counts as
having spent `--run-usd` with either agent, as nobody says what the request that was cut off cost. `--provider openrouter` sends either agent to OpenRouter.

On GitHub, agent-eval.yml runs such a round for `cosmic agent` with Haiku on two commits of main (`old`, `new`). With
`runner` claude, Claude Code works in `new`, and with pi, Pi does; `new` may be the same commit. Each agent has its own default effort for
Haiku: low for `cosmic agent`, medium for Claude Code and Pi. `effort` gives `new` another one, so with one commit it compares
two efforts. Both commits must hold #6391, the last of the tasks to land.

The round is 8 jobs of two tasks. The two slowest tasks rebuild cosmic in each run, so `--part` shares their reps among
five of the jobs. `usd` is the most that the whole round may spend: each job has a share by its reps, so give more than you
expect to pay, and dispatch a new round in place of a re-run, which is refused. A run lasts longer than the access token of a job, so [`eval/signer.tl`] stands between the agents and the
API, and signs each request in with the token of that moment. The log of each job holds its runs.db.

[`eval/claude.tl`]: claude.tl
[`eval/pi.tl`]: pi.tl
[`eval/signer.tl`]: signer.tl
[`eval/tree`]: tree
[`eval/tree_tasks.tl`]: tree_tasks.tl

## recording the agent guide

doc/guides/agent.md quotes real `cosmic agent ask --model haiku` runs on
`tidy`, a folder of five Markdown files kept at eval/guide/testdata/tidy
(each under `.fixture`, so the tree's link checks pass over the links the
guide's steps fix). [`eval/guide.tl`] lays `tidy` in a fresh home and runs
the guide's steps again, seven Haiku runs; it needs
`ANTHROPIC_API_KEY`:

```sh
bin/cosmic eval/guide.tl <cosmic-binary> /tmp/guide-run   # a directory that does not exist yet
```

Each step's answer (`rN.out`) and its stderr (`rN.err`, which holds the
session numbers the guide quotes) go into the guide by hand, as do
`policy.out`, the no-key `nokey.err` and the session list,
`sessions.out`. Its test holds the steps to the guide's commands, and the
fixture to no `TODO`, which the guide, a public doc, may not quote. Record again when the guide's steps change.

[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`eval/guide.tl`]: guide.tl
