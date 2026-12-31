--- The record type for every verb module's `spec`. Defining it once lets a verb register through one value in its own
--- module (listed in cmd/cosmic/verb_list.tl) instead of adding lines to the dispatch table, the no-summary set, the
--- exit-status help prose, and cmd/cosmic/verb_cases.tl. A verb's description and options stay in its
--- [`cmd.cosmic.cli`] module (cmd/cosmic/help/<verb>.tl).

local Flags = require("cosmic.flags")

local record verb_spec
  --- What a verb's module says about itself.
  record Spec
    --- The word that names the verb on the command line. Its prose is the overview of `cmd.cosmic.help.<name>`.
    name: string
    --- Runs the command line with `name` at slot 1 and returns the exit code. Nil for a verb that defines `parsed`
    --- and runs no program ([`program_slot`]), because the parsed command line runs it directly.
    run?: function(argv: {string}): integer
    --- Runs the command line that [`Flags.dispatch`] already parsed for [`cmd/cosmic/dispatch.tl`]
    --- ([`verb_spec.read`]), so the line is parsed once. Nil for a verb that parses its own line in `run`.
    parsed?: function(read: verb_spec.Read): integer
    --- True when the verb prints no summary and skips the post-run staleness check. Its output is data for a pipe,
    --- and its exit status reports the result.
    bare: boolean
    --- True when a tool older than the tree rebuilds itself before reading the verb's command line. Used for a verb
    --- whose rows or own code come from the tree and that does not check staleness as it runs
    --- ([`internal.build.reboot`]'s `stale_exit`).
    fresh?: boolean
    --- True for a verb that only reads the tree's databases. It reads what is there without waiting for another run's
    --- lock, either the working database's write lock or the checkout's rebuild lock
    --- ([`internal.build.rebuild_lock`]). It writes only when no other run holds the lock it writes under. Its
    --- staleness check stages the tree, recreates a working database of another schema ([`work.try_open_remaking`])
    --- and rebuilds a stale tool ([`reboot.stale_exit`]). When that check held the tool to the tree
    --- ([`reboot.unchecked`]), its lookup builds ([`rebuild.here`]) and `todos` stages and blames. This field also
    --- marks `sql`, which opens a database read-only and checks no staleness, as the contract it keeps. A verb that
    --- writes waits, as its build would.
    reads?: boolean
    --- False when [`cmd/cosmic/dispatch.tl`] does not recheck the tool after the verb refuses its command line (exit
    --- 2). Other verbs check whether a tool older than the tree refused an option the tree added. False is for verbs
    --- that check before reading their line (`help`, `todos`) or must never stage the tree to check (`sql`). Bare
    --- verbs and `fresh` verbs (checked before they run) are never rechecked.
    recheck_on_refusal?: boolean
    --- True when the verb reads its own command line and [`cmd/cosmic/dispatch.tl`] does not let Flags.dispatch
    --- refuse it first. Used for verbs whose line may name no subcommand even though `list` is typed by its name too
    --- (`bom`, `todos`), which [`Flags.Command`] cannot express.
    own_line?: boolean
    --- True when a failure also ends with a summary on stderr: what the run found nothing of (`docs`, `uses`,
    --- `todos`) or what is left to fix (`fix`). Other verbs summarize only passing runs. On failure, their error
    --- message says why.
    summarizes_failure?: boolean
    --- One-line sentence that `cosmic help <verb>` prints for a bare verb's output and exit codes ("`json` prints its
    --- value ... and exits 0 when it ..."). It starts with the verb's name in backticks, and help wraps it. Nil for
    --- non-bare verbs, which `cosmic help exit` covers.
    exits?: string
    --- Returns what `--help` prints in place of the verb's help, for the words of `argv` that are the verb's, or nil.
    page?: function(argv: {string}): string?
    --- Why cmd/cosmic/verb_cases.tl requires no pass, fail or refusal cases for the verb, when it has none.
    passthrough?: string
    --- For a verb that runs another program, returns that program's slot in `argv` (nil when `argv` names none).
    --- Words from that slot on belong to the program, so `cosmic <verb> prog --help` runs prog with `--help`. Only
    --- words before that slot can ask for the verb's help.
    program_slot?: function(argv: {string}): integer?
    --- The verb's `## ` heading text in doc/guides/quickstart.md (without the marks), or a string starting with
    --- "none: " explaining why the guide has no section for it. cmd/cosmic/verb_list_test.tl checks that the heading
    --- exists in the guide.
    guide: string
    --- The verb's test modules ("cmd.cosmic.json_test"). Must list at least one test in the tree so every verb is
    --- tested.
    tests: {string}
  end

  --- What [`verb_spec.read`] read of a verb's line.
  record Read
    --- The line's options and words, as the command it chose read them.
    line: Flags.Parsed
    --- The subcommand words that read the line, outermost first (`{ "trim", "compiles" }`). Empty for the verb
    --- itself.
    path: {string}
    --- The whole line, the verb's name at slot 1: what a stale tool runs again once it is rebuilt.
    argv: {string}
  end
end

--- Returns a copy of `command` for [`verb_spec.read`] to pass to Flags.dispatch. Keeps its options, usage and
--- subcommands, but replaces each `run` so it only records the parsed line and subcommand path in `read`.
local function described_only(command: Flags.Command, read: mut {verb_spec.Read}, path: {string}, argv: {string}): Flags.Command
  local given = command.subcommands
  local subcommands: mut {string:Flags.Command} = {}
  if given ~= nil then
    for word, sub in pairs(given) do
      local deeper: mut {string} = { table.unpack(path) }
      deeper[#deeper + 1] = word
      subcommands[word] = described_only(sub, read, deeper, argv)
    end
  end
  -- `typed` stays: a subcommand typed by no word (`fetch`'s `get`) is what a line naming none runs.
  return { spec = command.spec, usage = command.usage, typed = command.typed, moved = command.moved,
    hidden = command.hidden, rest = command.rest,
    subcommands = if given ~= nil then subcommands else nil end, run = function(line: Flags.Parsed): integer
      read[1] = { line = line, path = path, argv = argv }
      return 0
    end }
end

--- Reads `argv` (with `verb` at slot 1) through Flags.dispatch using the options and subcommands in `command`,
--- without running anything. Refusal messages use the standard wording shared by all verbs ("time: no such command:
--- tme; usage: cosmic time <add|between|convert|now> ..."). Returns three values: the refusal reason (or ""), what
--- was read (nil when refused or help was requested), and the requested help text (or "").
function verb_spec.read(verb: string, command: Flags.Command, argv: {string}): string, verb_spec.Read?, string
  local read: mut {verb_spec.Read} = {}
  local ran, why = Flags.dispatch(argv, 1, { [verb] = described_only(command, read, {}, argv) }, "cosmic")
  if ran == nil then return tostring(why), nil, "" end
  return "", read[1], ran.help
end

--- Runs `argv` (with `verb` at slot 1) as cmd/cosmic/dispatch.tl does: reads it with [`verb_spec.read`] and passes
--- the result to `parsed`. Used by a verb's `run` function so its tests can call it with custom arguments. `command`
--- defines the verb's options and subcommands. A refused line writes the reason to `err` with a "cosmic: " prefix and
--- returns 2. A help request writes the help text to `out` and returns 0.
function verb_spec.run(verb: string, command: Flags.Command, argv: {string}, parsed: function(read: verb_spec.Read): integer,
                       out: function(text: string), err: function(line: string)): integer
  local refusal, read, help = verb_spec.read(verb, command, argv)
  if refusal ~= "" then
    err("cosmic: " .. refusal)
    return Flags.REFUSED
  end
  if read == nil then
    out(help)
    return 0
  end
  return parsed(read)
end

return verb_spec
