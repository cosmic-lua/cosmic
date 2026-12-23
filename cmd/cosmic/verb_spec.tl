--- The record every verb module's `spec` is, defined once so a verb is
--- registered by one value in its own module (listed in cmd/cosmic/verb_list.tl)
--- rather than by a line in each place that has to know it: the dispatch
--- table, the set of verbs that print no summary, the help prose that says
--- how a verb exits, and the cases in cmd/cosmic/verb_cases.tl.
--- What a person reads about a verb -- its description and options -- stays
--- in its module of [`cmd.cosmic.cli`] (cmd/cosmic/help/<verb>.tl).

local Flags = require("cosmic.flags")

local record verb_spec
  --- What a verb's module says about itself.
  record Spec
    --- The word that names it on the command line; the overview of `cmd.cosmic.help.<name>` is its prose.
    name: string
    --- Runs the command line, `name` at slot 1, and returns the exit code; nil for a verb that has `parsed` and is
    --- always handed the line read: one that runs no program ([`program_slot`]) and has no `own_line`.
    run?: function(argv: {string}): integer
    --- Runs the line [`Flags.dispatch`] already read for [`cmd/cosmic/dispatch.tl`] ([`verb_spec.read`]), so the
    --- line is parsed once; nil for a verb that reads its own line in `run`.
    parsed?: function(read: verb_spec.Read): integer
    --- True when the verb prints no summary, its output being data for a
    --- pipe and its exit status saying how it went, and the tool's
    --- staleness is not checked after it.
    bare: boolean
    --- True when a tool older than the tree rebuilds itself before the verb's
    --- line is read, for a verb that does not check as it goes ([`internal.build.reboot`]'s
    --- `stale_exit`): one whose rows, or whose own code, are the tree's.
    fresh?: boolean
    --- True for a verb that only reads the tree's databases: it waits for
    --- no other run's lock, the working database's write lock or the
    --- checkout's rebuild lock ([`internal.build.rebuild_lock`]), and reads
    --- what is there. It writes only where no other run holds the lock it
    --- writes under: its staleness check stages the tree, makes a working
    --- database of another schema again ([`work.try_open_remaking`]) and
    --- rebuilds a stale tool ([`reboot.stale_exit`]); and, where that check
    --- held the tool to the tree ([`reboot.unchecked`]), its lookup builds
    --- ([`rebuild.here`]) and `todos` stages and blames. It marks `sql` too, which opens a database
    --- read-only and checks no staleness, as the contract it keeps. A verb
    --- that writes waits, as its build would.
    reads?: boolean
    --- False when, after the verb refuses its command line (exit 2),
    --- [`cmd/cosmic/dispatch.tl`] does not ask whether a tool older than the
    --- tree refused an option the tree added, as it asks of other verbs:
    --- for one that asks before it reads its line (`help`, `todos`), or
    --- that must never stage the tree to ask (`sql`). A bare verb, and a
    --- `fresh` one, which was asked about before it ran, never are.
    recheck_on_refusal?: boolean
    --- True when the verb's line is its own to read, and [`cmd/cosmic/dispatch.tl`] does not have Flags.dispatch
    --- refuse it first: one whose line may name no subcommand though `list` is typed by its name too (`bom`,
    --- `todos`), which a [`Flags.Command`] cannot say.
    own_line?: boolean
    --- True when a failure, too, ends in a summary on stderr: what the run
    --- found nothing of (`docs`, `uses`, `todos`) or what is left to
    --- fix (`fix`). Another verb summarizes only a run that passed; a
    --- failure's complaint says why.
    summarizes_failure?: boolean
    --- The sentence `cosmic help <verb>` gives a bare verb's output and exit codes
    --- ("`json` prints its value ... and exits 0 when it ..."), starting
    --- with its name in backticks, on one line: help wraps it. Nil for a
    --- verb that is not bare, which `cosmic help exit` covers.
    exits?: string
    --- Why cmd/cosmic/verb_cases.tl holds the verb to no pass, fail and refusal
    --- cases, when it has none.
    passthrough?: string
    --- For a verb that runs another program, the slot of that program in
    --- its command line (nil when it names none): the words from it on
    --- are the program's own, so `cosmic <verb> prog --help` runs prog with
    --- `--help` rather than asking for the verb's help, which only the
    --- words before it can.
    program_slot?: function(argv: {string}): integer?
    --- The verb's section of doc/guides/quickstart.md: the text of its `## `
    --- heading, without the marks, or a string beginning "none: " that says
    --- why the quickstart has none. cmd/cosmic/verb_list_test.tl holds it to
    --- a heading the guide has.
    guide: string
    --- The test modules of the verb ("cmd.cosmic.json_test"), at least one, each a
    --- test of the tree, so a verb is never listed with nothing to hold it.
    tests: {string}
  end

  --- What [`verb_spec.read`] read of a verb's line.
  record Read
    --- The line's options and words, as the command it chose read them.
    line: Flags.Parsed
    --- The words that name the subcommand that read it, outermost first (`{ "trim", "compiles" }`); none for the
    --- verb itself.
    path: {string}
    --- The whole line, the verb's name at slot 1: what a stale tool runs again once it is rebuilt.
    argv: {string}
  end
end

--- `command` as [`verb_spec.read`] hands it to Flags.dispatch: its options, usage and subcommands, each with a `run`
--- that only keeps the line it is given in `read`, and the words that name it.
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

--- The line `argv` of the verb `verb` (its name at slot 1), whose options and subcommands `command` names, as
--- Flags.dispatch reads it. Why it refuses the line is the one wording every verb refuses an option or a
--- subcommand with ("time: no such command: tme; usage: cosmic time <add|between|convert|now> ..."). Nothing is
--- run.
--- @param verb the verb's name
--- @param command the verb's options and subcommands
--- @param argv the line, the verb's name at slot 1
--- @return why the line is refused, or ""
--- @return what was read; nil where the line is refused or asks for help
--- @return the help the line asks for, or ""
function verb_spec.read(verb: string, command: Flags.Command, argv: {string}): string, verb_spec.Read?, string
  local read: mut {verb_spec.Read} = {}
  local ran, why = Flags.dispatch(argv, 1, { [verb] = described_only(command, read, {}, argv) }, "cosmic")
  if ran == nil then return tostring(why), nil, "" end
  return "", read[1], ran.help
end

--- Runs the line `argv` of the verb `verb` as cmd/cosmic/dispatch.tl does: read by [`verb_spec.read`], then run
--- by `parsed`; for a verb's `run`, which its tests call with a line of their own. A refused line goes to `err`
--- after "cosmic: " and returns 2; help asked for goes to `out` and returns 0.
--- @param verb the verb's name
--- @param command the verb's options and subcommands
--- @param argv the line, the verb's name at slot 1
--- @param parsed runs what was read
--- @param out where help goes
--- @param err where a refusal goes
--- @return the exit status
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
