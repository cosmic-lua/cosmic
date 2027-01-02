# evaluating cosmic with a fresh agent

doc/design.md's second promise sets the standard: a builder given only
the binary completes real work with less friction than elsewhere. The
measure is a fresh agent given only the binary, journaling what slows it
down. This directory makes that measure runnable: a task, an arena to
run it in, and a grader that checks the result without trusting the
agent's word.

Nothing here is part of the build, and CI never runs an eval. An eval
uses the network and spends money and minutes on a model.

eval/ is part of cosmic's own tree. Its modules are `eval.*`, and the
root's checks, tests and checked run (`--check-types`) cover it. The six
scripts listed in internal/ci/bootstrap-files.txt that live here
(`arena`, `check/grade`, `result`, `round`, `solve`, `summarize`) also
run standalone on the pinned release, so they use only the standard
library. To run the tests and checks:

```sh
bin/cosmic test eval
bin/cosmic check .
```

## what an eval is

One agent, one task, one binary. The agent starts with no memory of
cosmic and learns about it only from the binary itself. It builds what
the task asks and keeps a journal of every attempt. Afterward, the
grader runs the agent's project through cosmic and tests the built
executable. The journal's ranked summary shows what to fix next. The fix
goes in, the binary is rebuilt, and the same task runs again. The
numbers show whether it helped.

## running a round

[`eval/round`] runs a set of tasks for one model in a single command.
The steps below describe what it does and serve as the fallback when you
must run a part by hand.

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

The arena takes the tool itself from the build directory that
internal/build/paths.tl names. It does not take this checkout's
[`bin/cosmic`], which is a script that runs the tool.

Choose new absolute paths outside the checkout. An existing destination
is an error and is never deleted. The arena contains:

- [`bin/cosmic`]: that tool.
- `project/TASK.md`: the task and journal contract.
- `tmp/`: the solver's `TMPDIR`, its one sanctioned place outside
  `project/`.
- `PROMPT.md`: the entire launch prompt.
- `inputs.sha256`.

Give the solver only PROMPT.md's contents. The parent keeps metadata,
grading output and other runs out of the solver's project. The prompt
varies only in arena paths.

## conditions shared by both runners

- **No cosmic context.** Start a fresh agent with no inherited
  conversation, repository instructions, prior journals or coaching
  about cosmic. Generic platform instructions and ordinary tools are
  fine. The binary is the only source of cosmic information. No
  repository, skills, plugins, web searches or other outside sources may
  supply it. Tool availability alone is not contamination. Using an
  outside source about cosmic is. Record any known contamination and
  invalidate that run. A host can carry cosmic knowledge the solver
  never asks for, such as a synced cosmic skill under `~/.claude/skills`
  or repository instructions from environment variables. Isolate the
  runner's configuration (below) and confirm afterward that no tool call
  named this checkout or a skills directory.
- **Work in the arena.** For every shell call, explicitly set `project/`
  as the working directory, prepend the arena's `bin/` to PATH and set
  TMPDIR to the arena's `tmp/`. A Work subagent's default directory is
  still the parent's workspace. Reading the binary itself, including
  `strings`, is fair. Do not delegate.
- **Bounded.** Use a 600-second solver deadline. Claude's timeout
  enforces it. The Work parent monitors elapsed time and interrupts at
  the deadline. Record actual elapsed time and enforcement method. A
  turn cap is an additional runner-specific limit, not a claim of equal
  model budgets. eval/solve sets it to 150. At the several seconds a
  turn solvers take, the deadline usually binds first.
- **Independent grading.** After the solver stops, run
  `eval/check/<task> <absolute-arena>` and save stdout/stderr as
  `grade.log` outside `project/`. ([`eval/round`] saves it in the
  grade's `grades/<n>/`.) The grader has its own deadline (`deadline` in
  `TASKS`): 30 seconds by default, or 60 seconds for jobs, mirror and
  relay because their checks wait out timeouts of their own. If the
  grader overruns its deadline, it ends the grade, prints
  `check: TIMEOUT` and exits 124. A timeout is distinct from an
  assertion failure, which prints `check: FAIL` and exits 1. The grader
  checks formatting, requires recorded tests and examples (including
  guide doctests), and runs a hidden test of the library API that the
  task names. It then builds exactly `o/bin/<task>` and exercises the
  binary without supporting files or environment (see
  [grading](#grading)). The grader runs on the pinned bootstrap cosmic,
  which is not a solver dependency. Run [`bin/cosmic-bootstrap`] once
  beforehand so its first download does not count against the grader's
  time. The grader runs cold builds. The arena's cosmic runs with `HOME`
  and `XDG_CACHE_HOME` in the arena's `grade-home/` and with the shared
  compile and verdict caches off. A grade writes nothing under the
  evaluator's `~/.cache` and does not depend on earlier runs. Delete
  `grade-home/` with the arena.
- **Evidence.** Preserve the project and journal. Record any path a tool
  call named outside the arena as a boundary breach. Read the transcript
  to find them, because no tool lists them all. Preserve a full
  transcript where the runner supplies one. A journal is not a
  replacement transcript. Validate claims against available outputs and
  reproduce uncertain ones.
- **Named.** Record runner, exact model/settings, commit, input hashes,
  start/end times, completion or timeout, grading exit code and verdict.
  Keep usage metrics if supplied. Unavailable metrics are `null`, not
  zero. Compare commits within a fixed runner/model/settings first. A
  paired Claude/Codex result compares the whole agent setup, not only
  the model.

## Claude Code

Use a fresh noninteractive session, without resume or inherited project
instructions, and set the model explicitly. [`eval/solve`] launches it
for an arena in a sandbox, and writes `transcript.jsonl`, `stderr`,
`started_at`, `finished_at` and `exit_code` beside PROMPT.md:

```sh
eval/solve "$dir" --model "$model"    # --max-turns 150 --timeout 600 by default
```

The sandbox is a [`cosmic.sandbox`] policy, like the one `cosmic test`
uses for its workers. The solver and every process it starts have their
own root containing only:

- Writable: the arena's `project/`, `tmp/` (its `TMPDIR`), and `config/`
  and `home/` (its `CLAUDE_CONFIG_DIR` and `HOME`, fresh each run,
  outside `project/`). Read-only: the arena's `bin/`.
- The `claude` found on PATH with links resolved: either a native
  executable alone, or a script's directory and its interpreter.
- Read-only `/usr` (and the links `/bin`, `/lib`, `/lib64` into it) and
  `/etc`, for the shell, the tools its Bash calls start, the loader,
  passwd, resolv.conf and the CA store. Because `/etc` is included,
  `/etc/claude-code` (Claude Code's managed settings) is visible on
  hosts that have it. Check that your host does not. Also `/dev/null`,
  `zero`, `full`, `random` and `urandom`, plus a `/proc` for its own pid
  namespace.
- The CA bundle named by `SSL_CERT_FILE` and `NODE_EXTRA_CA_CERTS`. In a
  Claude Code cloud session, `/home/claude/.claude/remote/.oauth_token`
  alone, because the CLI is not logged in without it.
- A private `/tmp` that is removed when the sandbox exits. A stray
  `/tmp/x` write lands nowhere on the host.

No checkout of this repository, `~/.claude`, `~/.cache/cosmic`, skills
directory (`/mnt/skills`, `/home/claude/.claude/skills`), other arena or
user config is visible. The sandbox passes only these environment
variables: the CA bundle variables, any Anthropic credential or endpoint
variable the host sets, PATH (with the arena's `bin/` first), `HOME`,
`CLAUDE_CONFIG_DIR`, `TMPDIR` and `COSMIC_TEST_SANDBOX=0`. It never
passes the cloud-session variables that bring the checkout's
instructions or a synced skill back in
(`CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD`,
`CLAUDE_ADDITIONAL_DIRECTORIES`, `CLAUDE_CODE_SYNC_SKILLS`). The sandbox
network allows only one host: the API host (api.anthropic.com, or the
host `ANTHROPIC_BASE_URL` names). Traffic goes through the sandbox's
relay, which uses the host's proxy if the host has one. The relay
refuses every other host, including the CLI's telemetry and updates. The
solver runs in its own user namespace with no capabilities, and every
path except the arena's four writable directories is read-only. It runs
as the caller's user, or as a sandbox-owned user when the caller is
root. A Landlock ruleset restricts the solver. Because the kernel
refuses a new root to any test worker the solver starts under Landlock,
the environment sets `COSMIC_TEST_SANDBOX=0`. The solver's `cosmic test`
runs its workers unsandboxed (which it would do anyway) and reports
that. The grader runs under the same pin (below).

The sandbox requires Linux with Landlock and user namespaces that the
caller can create. Wherever `cosmic test` sandboxes its workers,
eval/solve sandboxes the solver. A host that refuses them to an
unprivileged user (such as Ubuntu's AppArmor restriction) cannot run the
sandbox. If the kernel refuses Landlock, user namespaces or a private
`/proc` (such as a container that masks `/proc`), eval/solve fails
before the solver starts rather than running it unconfined. On those
hosts and on macOS, launch the solver by hand as shown below. That
isolation is by convention only: an empty `CLAUDE_CONFIG_DIR` excludes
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
run [`eval/summarize`] over the transcript. Its `CONTAMINATION` lines
are the second line of evidence for the few names it searches for
(below).

`eval/summarize <transcript.jsonl>` is a Claude stream-json reader. It
reports:

- turns, tool calls, minutes and cost;
- failed tool calls;
- `cosmic docs` lookups with no exact match;
- the call at which `cosmic test` first passed (a Bash call whose
  command names it and whose result holds
  `test: N tests passed in ...`);
- journal writes;
- a `CONTAMINATION` line for each of these names that a tool call held:
  this checkout, `.claude`, `/mnt/skills`, `/etc/claude-code`, CLAUDE.md
  and AGENTS.md.

Because it searches all text passed to each call (including text it
writes), confirm each `CONTAMINATION` line in the transcript. It does
not report other paths outside the arena (another arena, a home
directory, `../..`). Only reading the transcript finds those, which
matters most after a manual launch. The sandbox is the enforcement.

Use `eval/summarize` only for Claude. Do not feed Work results into it.
Neither `--bare` nor bypassing permissions is required for this eval
(`--bare` drops the credential helper, and bypassing permissions is
refused).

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
normal tools. Do not mediate individual commands or help when it gets
stuck. Monitor from the parent without sending hints. On completion,
retain the final response and independently run the same grader. At the
deadline, interrupt the agent and record a timeout before grading
partial work. Do not resume it to repair the result.

The current collaboration interface does not export the full transcript,
turn count or cost. Mark those unavailable. Record the journal, final
response, elapsed time and grader log rather than claiming a full trace.
Fresh-context and repo-access probes found no accidental cosmic leakage
with this setup. It is not a filesystem security boundary.

## reporting a run

[`eval/result`] writes `result.json` next to PROMPT.md from the arena's
transcript, timestamps, exit status, summary, and grade. The command is
`eval/result <arena> [--grade-exit N] [--grade-log PATH]`, and
[`eval/round`] runs it for you. It takes the turn count, cost, and token
usage from the transcript's final `result` event, and the model, Claude
Code version, tools, skills, and MCP servers from the `init` event.

`status` is one of:

- `completed`: the run completed.
- `turn_cap`: the CLI stopped at `--max-turns`.
- `timeout`: the solver exited 124.
- `no_result`: no `result` event and another exit status (a crash).
- `api_error`: the CLI reported an error of another kind.

`commit` is the binary's commit when the checkout built it, and
`harness_commit` is this checkout's commit. `output_tokens` includes
thinking tokens. `thinking_tokens` is the CLI's own breakdown
(`usage.output_tokens_details.thinking_tokens`), or `null` when the CLI
gives none.

For a manual run, the evaluator writes a small `result.json` next to
PROMPT.md with these fields: `runner`, `model`, `reasoning_effort`,
`commit`, `started_at`, `finished_at`, `elapsed_seconds`, `status`,
`deadline_method`, `grade_exit_code`, `grade_verdict`, `contamination`,
`transcript`, `turns`, `tool_calls`, and `cost_usd`. Use `null` for
unavailable fields. `inputs.sha256` identifies all solver inputs. Record
the harness commit separately when it differs from the binary commit.

A run commits nothing. If a run reveals a real fix, that fix is the PR.
Cite the run's evidence and limitations.

## writing a task

A task file is Markdown under `eval/task/`, and [`eval/arena`] appends
[`eval/journal.md`] to it. Whatever the task asks the agent to build,
hold it to the same bar and grade every part of it for real:

1. **Tests.** The project must ship tests that `cosmic test` discovers
   and passes. This is required, whatever else the task asks for.
2. **Examples, or another form of code docs, where the task's code has a
   public shape worth demonstrating.** `cosmic test` runs worked
   examples and `cosmic docs` shows them under the symbols they
   demonstrate. Name this requirement explicitly, like any other, rather
   than leaving it implied.
3. **A fast, green build.** `cosmic test` and `cosmic check` both pass
   in seconds. The grader runs them for real, like a project's own CI,
   rather than only checking that the files exist. A task too big to
   build and test quickly is too big for this harness.
4. **A standalone binary with usage text, when the task asks for one.**
   `cosmic build` builds it, and it runs with nothing beside it. It
   prints real usage text for `--help` (or whatever the task names). A
   binary that only works when its author already knows the commands is
   not finished.

The grader runs every requirement the task names. State each requirement
in the task's own words so the grader never checks something the agent
was not told. Beyond that bar:

- **Say what is allowed and what is not**, in the task's own words: the
  binary is the only source, no skills, no web, no prior knowledge of
  anything called cosmic, and work only in this directory.
- **Ask for something a grader can check**: named commands with exact
  output, a file where tests must live, and an executable that runs with
  nothing beside it.
- **Use the standard library that exists.** A task that needs a module
  cosmic does not have yet measures the gap, not the tool.
- **Pair the task with checks** in the grader (below).
  `eval/check/<task>` runs them, takes the arena directory, and ends
  with a verdict line.
- **Say what, never how.** Describe the outcome (tests that pass,
  examples that cosmic checks, code formatted the way cosmic formats it,
  a binary that runs alone) and never name the cosmic command that
  achieves it. Finding the command is what the eval measures. A task
  that names `cosmic test` already gives the answer. The grader, not the
  task, runs the commands.
- **Say what the binary's environment will be.** The grader runs the
  binary with an empty environment. Say so in the task in the same
  words.
- **Keep the journal contract out of the task.** It is the same for
  every task and lives in [`eval/journal.md`].
- **Name a library API that the grader holds the project to.** If a task
  only checks the executable, a solver can write glue around the
  standard library and cast every decoded value to its assumed shape.
  Every task except pack also names its module and a small API (exact
  names, records, enums, an interface, a generic, methods, and a
  `<close>`-able value). A hidden test (below) compiles against and
  calls that API, so a type exported as `any`, or a value cast rather
  than checked, fails it.
- **Write the task as `cosmic fix` leaves it, whatever the project
  declares.** The task becomes the solver's TASK.md inside the project
  where the grader runs `cosmic check`. Name each API item at the start
  of a list item before a `:` (`` - `jobs.Plan`: a record ``). Write no
  other code span that spells a name in the module (for example, a file
  named `notes.db` under notes spells its `db`). Otherwise `fix` links
  it once the project declares it
  ([`internal/build/eval_task_links_test.tl`] enforces this on every
  task).

## grading

One grader, [`eval/check/grade.tl`], grades every task. Each
`eval/check/<task>` runs it for that task on the bootstrap cosmic with
`--standalone`. Because `--standalone` loads no module beside the file,
the plumbing and every task's checks live in that one file and require
only `cosmic.*` modules. For each task, the grader:

1. Requires `project/JOURNAL.md` to be a regular, non-empty file, as the
   journal contract asks. Judging what the journal says is left to the
   reader, not the grader.
2. Clears the runs recorded in `project/o/build.db`, runs the arena's
   `bin/cosmic test` (with unsandboxed workers, as in step 4), and
   requires at least one passing test and one passing example (or
   doctest) among the recorded runs.
3. Runs `cosmic check` with `JOURNAL.md` set aside.
4. For a task that names a library API, copies the project (excluding
   `o/`) into a temporary directory, adds the hidden test
   [`eval/check/testdata/<task>_api_test.tl`](check/testdata), and runs
   `cosmic test` on that file alone (unsandboxed, as in step 2). Each
   failing test, and each line the compiler refuses (a missing module,
   type, or method, or a type that does not fit), prints a
   `check: FAIL hidden api: ...` line. The solver never sees the test,
   the project never holds it, and the copy is removed afterward. Its
   output is kept as `check-<n>.out`.
5. Runs `cosmic build`.
6. When that build passes and produces `o/bin/<task>`, copies
   `o/bin/<task>` alone into the arena's `empty/` directory and runs the
   task's checks there. The executable runs with an empty environment,
   except for any variable a check names.

Both `cosmic test` steps run with `COSMIC_TEST_SANDBOX=0` and with
`COSMIC_CI_REQUIRE_SANDBOX` removed, regardless of the grader's own
environment. A Landlock ruleset confines the solver, so cosmic cannot
sandbox a worker there and the solver's `cosmic test` runs unsandboxed,
while the grader's host can sandbox. Without this setting, a test that
uses the network or a socket file without declaring it in
[`Test.policy`] would pass for the solver and fail during grading. The
hidden tests still declare what they use
([`eval/check/testdata_test.tl`] enforces this), so they also pass
sandboxed.

Each step's output is saved in the arena as `grades/<n>/check-<k>.out`,
where n is one past the previous grade so a re-grade keeps earlier
evidence. A server task's output is `check-serve.out` in that directory
(or `check-relay*.out` for relay). The grader's first line,
`check: logs <dir>`, names that directory. Every check prints one
`check: ok` or `check: FAIL` line. The last line is `check: PASS`
(exiting 0), `check: FAIL` (exiting 1), or `check: TIMEOUT` (exiting 124)
when the task's deadline expires first.

To add a task, add these pieces:

- `eval/task/<task>.md`: the task description.
- `<task>(g)` in grade.tl's task section, built from the helpers above
  it (`expect`, `refuses`, `help`, `run`, `write`, `check`, and for a
  server `serves`, `stops`, and `exchange`).
- An entry in `TASKS` setting how long one run may take, the whole
  grade's `deadline` (30 seconds, or 60 for a task that waits out its
  own timeouts), whether its stdin is /dev/null and its children outlive
  it, the files a solver's own runs leave in the project that could
  stand in for the executable, and whether the task has a hidden API
  test.
- `eval/check/testdata/<task>_api_test.tl` for the hidden API test,
  under `testdata/` so this tree neither builds nor runs it.
- `eval/check/<task>`, copied from a sibling and naming the task.

Before running a model on the new task, add a passing solution at
`eval/check/testdata/project/<task>` and add three tests to
[`eval/check/fixtures_test.tl`]: one where the solution passes, one
where a fault a solver could make fails the right checks, and one for a
solution where nothing works. Mutate the solution by hand for each other
check that matters, including the hidden test, and verify that it fails
where expected. `bin/cosmic test eval/check` grades every solution
there, so a language change that breaks a solution or hidden test fails
in this tree rather than in a paid round.

A solver cannot reach the solutions. Its arena holds the task and the
tool, [`eval/solve`] confines it to that directory and the system
directories, and the tool carries nothing from `eval/check/testdata`
(enforced by the same test). A solver run by hand without that sandbox
can read this checkout, so run it on a host or as a user that does not
have this checkout.

## reading a journal

The summary at the top ranks what slowed the agent and cites log
entries. Read those entries, not the ranking alone. The solver rewrites
the summary after every entry, so a run stopped at the deadline or turn
cap still has a current summary. A journal written once at the end
(`journal_writes` of one or two) is a retelling. Weigh the transcript
and [`eval/summarize`]'s counts over its ranking. Then:

- **Check every claim about the tool against the transcript and the
  grader.** An agent that misread its own probe ranks the misreading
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

The evals above measure a builder that knows nothing of cosmic.
[`eval/agent`] measures `cosmic agent` itself: what it spends to do
fixed work, and whether the work is right. To judge a change to the
agent, such as code mode (the run tool and [`cosmic.agent.host`]), run
the same tasks with the binary before and after the change.

```sh
fixture=$(mktemp -d) && git archive "$commit" | tar -x -C "$fixture"
ANTHROPIC_API_KEY=... eval/agent --tool before=/path/to/old/cosmic --tool after=/path/to/new/cosmic \
  --fixture "$fixture" --out ~/.cache/cosmic/evals/agent-$(date +%Y%m%d)    # --tasks all --reps 2 --model sonnet
```

Each task ([`AgentTasks.all`] in [`eval/agent_tasks.tl`]) asks the agent to leave
a result in a fixed form, most often `answer.txt`. A task has two
commands: `truth`, run in an untouched copy of the fixture, and `check`,
run in the run's copy once the agent ends. The run passes when their
outputs match, line by line, with trailing blanks dropped. Grading never
reads the agent's words. Because `truth` computes the expected output
from the fixture, a task stays right on any fixture. If `truth` prints
nothing, such as for a rename of a name the fixture does not have, the
task is marked unfit and not graded.

A task named `search-<x>` is not in [`AgentTasks.all`]; it is a directory
at `eval/testdata/files/search-<x>`. The directory holds the prompt,
what the model's program must print, and the starting files. These tasks
find what in cosmic makes a model fail or lose turns, so `all` leaves
them out and each run keeps its whole conversation. Adding one needs no
code. A pass means only that the program checks and prints what it must.
Read the run to see how it got there. Each run has a 5-cent limit, which
its last request can exceed. A round whose combined limits exceed $2 is
refused. On GitHub, once a `search-<x>` task is on main, list it in
`tasks` in agent-eval.yml with `reps` 1. The workflow's two arms use the
same binary, so that gives two runs of each task.

The task `long-letters` tests what a long conversation loses. Its 24
letters are about 180,000 tokens. The agent must read them whole, so
`cosmic agent` compacts the conversation at least once on the way. The
prompt also gives facts to hold on to, which the second prompt asks for.
`all` leaves `long-letters` out because a run costs several times as
much as other tasks. The report lists how many times a run compacted. A
run with none says nothing about compaction.

Each tool has its own `HOME` and `XDG_DATA_HOME`, so each keeps its own
sessions.db. From sessions.db, the report reads each run's requests
(turns), input, output and cache tokens, cost, seconds, and tool calls
(including how many were run). The output files are:

- `<out>/report.md`: the passes and the mean of each number for each
  task and tool.
- `<out>/results.json`: each run.
- `<out>/<tool>/<task>-<rep>.txt`: what the run left, the truth, the
  agent's words, and its stderr.

The exit status is 1 if any graded run fails.

Nine tasks are templates: largest, todos, requires, tests, undocumented,
imports, error-lines, longest-lines and append-many. Each run draws the
directory it reads from a short list using `--seed N` (0 where not
given), the task and the rep. That way, the reps of a round meet
different directories and a prompt cannot fit one answer's shape. The
same seed draws the same directories. A resumed round requires its
original seed, and the report names it. Compare two seeds' pass rates to
see whether a change helps beyond the targets it was tuned on.

`--no-agents-md` leaves AGENTS.md and CLAUDE.md out of every copy of the
fixture, including the truth copy. The agent then has only what the
binary tells it, and the report says so. For example:

```sh
eval/agent --tool base=/opt/evaltools/cosmic --fixture /tmp/evfix --out /tmp/ev/r1 --model haiku \
  --tasks json-legs,write-dirs --reps 6 --no-agents-md
```

The report also gives the cost per solved task: the cost of every graded
run, including failed ones, divided by the passing runs, with each task
weighted equally ([`eval/solved.tl`]). It compares each tool against the
first tool named with a 95% interval, and calls a tool cheaper or more
expensive only when the interval excludes 1. This requires at least
three runs of each task in each arm. "What the tools printed" estimates
how many tokens of a run came from each `cosmic` verb, from reading
files, and from refusals ([`eval/printed.tl`]). It also shows the
starting token count sent in the first request.

Every run is also a row in `<out>/runs.db`, an SQLite database
(`--db PATH` puts it elsewhere). Each row records the round, arm, task,
rep, model, grade, requests, tokens, cost, refusal codes, causes,
layers, and the sha256 of the binary that ran it. The database is the
source of truth; report.md and results.json are built from it. Each
round has an id (`--round ID`, defaulting to the name of `--out`).
Running the same command again resumes where the round stopped: it skips
runs already in the database and reruns any graded "broken".

When a round begins, it copies each arm's binary to
`<out>/<arm>/tool/cosmic`, so rebuilding the tree does not change an
arm. A resumed round refuses an arm whose binary does not match the
original. A new round id in the same `--out` copies each binary again. A
resumed round also requires the original model, reps, `--fixture` and
`--no-agents-md`. If the database cannot report whether a run was made
(for example, because it is locked), the round ends rather than pay for
the run again. If the database refuses a graded run, the round retries
up to five tries in all before giving up. `<out>/round.log` records what
each step did.

Other flags control execution, ablations and comparisons:

- `--jobs N`: runs N arms at once, each in its own process.
- `--arm NAME`: runs one arm alone and writes only to the database, for
  spreading a round across calls. It exits 0 when it stops early because
  the database notes the stop. Any other exit status is a crash, and the
  round that started it writes no report.
- `--drop BULLETS` (or `--drop NAME=BULLETS`): drops bullets from an
  arm's run text by their first words, such as
  `--drop Host.check,Host.edit`. To ablate a bullet, compare two rounds
  that differ only in this flag. The round reads the arm's text with
  `cosmic agent ask --run-text`, drops those bullets, and refuses before
  the first run if any word starts no bullet or if the binary has no
  `--run-text`.
- `--against RUNS.db`: compares the report against an earlier round in
  that database (the newest other round, or `--against-round ID`).
  `--against-as NEW=OLD` names the earlier arm that an arm here compares
  against, and the report notes when no arm matches. A renamed arm
  matches by the sha256 of its binary without `--against-as`.

Point `--out` to a directory in /tmp. On a network mount, such as the
project's, every run ends with "cache leaf has a different owner". Once
the round ends, copy runs.db (which a later `--against` reads),
report.md and results.json where they should stay. A run that ends with
an error before its first request is graded "broken", not "fail", with
the first line of its error in the report. If no earlier run made a
request, that error ends the round at once and prints why, so a wrong
flag or path costs seconds.

The report also reads each run's refusals. "refusals by root cause"
lists each cause of a refused snippet with its layer: `lang` (a rule of
the language or checker), `stdlib` (a name or shape the library lacks)
or `prompt` (only the run text's wording). The rules are in
[`causes.tl`], each with its reason. A refusal that no rule matches is
`untagged`, listed by its code, and needs a new rule. The layer with the
most refusals is where the next change should go. "names the model
guessed that do not exist" lists each unknown field, module and variable
the model tried, ordered by run count. A recurring name is a candidate
for an alias, a function or a better hint. Each task row also counts the
snippets sent again to the letter and the snippets that sort.

To add a task, add it to [`AgentTasks.all`]. Its prompt must say exactly
what to leave and in what form. Its truth must be a plain shell command
that gives the one right answer. Prefer work of several steps over a
fixture as large as this repository, where the agent's way of working
shows in what it spends.

[`AgentTasks.all`]: agent_tasks.tl
[`causes.tl`]: causes.tl
[`cosmic.agent.host`]: ../cosmic/agent/host.tl
[`eval/agent.tl`]: agent.tl
[`eval/agent_tasks.tl`]: agent_tasks.tl
[`eval/agent`]: agent
[`eval/printed.tl`]: printed.tl
[`eval/solved.tl`]: solved.tl

## work on cosmic's own tree

[`eval/tree`] measures what an agent spends to change cosmic. It shows
which of two commits of cosmic, or which of two agents or models on one
commit, costs less per solved task.

```sh
eval/tree --arm old=origin/main~40 --arm new=HEAD --out /tmp/tree --prepare       # asks no model
ANTHROPIC_API_KEY=... eval/tree --arm old=origin/main~40 --arm new=HEAD --out /tmp/tree --model haiku \
  --reps 6 --run-usd 0.2 --round-usd 10
```

A task ([`eval/tree_tasks.tl`]) is a small fix that has landed. Its
change is in `eval/testdata/files/<task>/change.diff`. Each arm undoes
the change in its own commit instead of taking the commit before the
fix. A checkout builds its own tool, so two arms on one old commit would
measure one tool. A run gets the tree without the fix and without its
tests, as a repository of one commit with no remote. Those tests grade
the run.

`--prepare` checks the graders and costs nothing. On each commit, the
tests must fail without the change and pass with it. A task is marked
UNFIT if it fails that check or its change does not undo. An UNFIT task
is removed from every arm and causes exit status 1. Remove such a task
or replace it with a later fix. The first tree in each of the `--jobs`
slots takes a few minutes to build, and each later tree takes about a
minute. A prepared task uses about 0.7 GB in `--out`, and each slot uses
about 4 GB.

The pinned release that a checkout builds with is newer than some of the
fixes. If a run asks the pinned release for documentation, which may
reveal the fix, the run fails. The report shows that failure under the
"pinned release" source.

Both sandboxes refuse servers on the loopback address and Unix sockets.
During a run, `cosmic test` skips tests that need one, and the grader
runs them instead. In a Claude Code cloud session, `git` is a wrapper
that can fail during a run. Run a paid round elsewhere.

A round spends money, so it requires `--round-usd`. A run starts only if
`--run-usd` still fits in the remaining budget, and `--run-usd` caps
each run. Each agent checks the cap between requests, so a run can
exceed `--run-usd` by the cost of its last request. A round resumes
where it stopped, as [`eval/agent`] does, and uses the same report
format.

`--runner pi` runs the tasks with the host's Pi ([`eval/pi.tl`]) in the
same sandbox. It gives Pi the checkout's AGENTS.md, its four usual
tools, and no user additions. It uses the binary from Pi's GitHub
release with the files beside it. Because Pi has no dollar limit, a run
extension stops each run at `--run-usd`. Its "refused" count records
each command that exits with a status other than 0. It calls only the
Claude API.

`--runner claude` runs the tasks with the host's Claude Code instead of
the arm's `cosmic agent` ([`eval/claude.tl`]). Pass
`--runner new=claude` to set it for one arm. It gets what the checkout
provides (AGENTS.md, `.claude/`), its usual tools, and its subagents in
a sandbox that reaches only the API host. It has no web tools because
the fixes are public. It also excludes user additions (connectors,
plugins, memory, and custom instructions), so it starts with fewer
tokens than a normal session. Two arms on one commit compare the two
agents. The report shows each run's starting token count and how much of
its cost came from subagents. Its "refused" count records failed tool
calls. With either agent, a run that exceeds `--timeout` counts as
spending `--run-usd`, because the cost of the cut-off request is
unknown. `--provider openrouter` sends either agent to OpenRouter.

On GitHub, agent-eval.yml runs a round for `cosmic agent` with Haiku on
two commits of main (`old`, `new`). Setting `runner` to claude runs
Claude Code in `new`, and setting it to pi runs Pi in `new`. In both
cases, `new` may be the same commit as `old`. Each agent has its own
default effort for Haiku: low for `cosmic agent`, and medium for Claude
Code and Pi. The `effort` input overrides the effort for `new`, so two
arms on one commit compare two efforts. Both commits must include #6391,
the last of the tasks to land.

The round runs 8 jobs of two tasks each. The two slowest tasks rebuild
cosmic in every run, so `--part` splits their reps across five of the
jobs. `usd` is the maximum spend for the whole round. Each job gets a
share proportional to its reps, so set `usd` higher than you expect to
spend. Dispatch a new round instead of a re-run, because re-runs are
refused. Because a run outlasts a job's access token,
[`eval/signer.tl`] sits between the agents and the API and signs each
request with the current token. Each job's log contains its runs.db.

[`eval/claude.tl`]: claude.tl
[`eval/pi.tl`]: pi.tl
[`eval/signer.tl`]: signer.tl
[`eval/tree`]: tree
[`eval/tree_tasks.tl`]: tree_tasks.tl

## recording the agent guide

doc/guides/agent.md quotes real `cosmic agent ask --model haiku` runs on
`tidy`, a folder of five Markdown files in eval/guide/testdata/tidy.
Each file has a `.fixture` extension so the tree's link checks skip the
links that the guide's steps fix. [`eval/guide.tl`] copies `tidy` into a
fresh home directory and runs the seven Haiku steps again. It requires
`ANTHROPIC_API_KEY`:

```sh
bin/cosmic eval/guide.tl <cosmic-binary> /tmp/guide-run   # a directory that does not exist yet
```

Copy each step's output (`rN.out`) and stderr (`rN.err`, which holds the
session ids the guide quotes) into the guide by hand. Also copy
`policy.out`, `nokey.err` (the missing-key error), and `sessions.out`
(the session list). The test verifies that the steps match the guide's
commands and that the fixture contains no `TODO`, since the public guide
cannot quote one. Record again when the guide's steps change.

[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`eval/guide.tl`]: guide.tl
