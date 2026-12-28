local Flags = require("cosmic.flags")
local Test = require("cosmic.test")
local Testing = require("cosmic.flags.testing")
local support = require("internal.build.test_support_fixture")

--- A check of pages reads the documentation this tree's store carries.
Test.policy{ store_text = true }

--- A program's commands that meet every rule [`Testing.check`] holds them to.
local function commands(): {string: Flags.Command}
  return {
    add = {
      about = "Adds an entry.",
      spec = { ["--amount"] = true, ["--note"] = true },
      group = "Entries",
      see = { "report", "accounts" },
      examples = {
        { line = "--amount 5", about = "add five" },
        { line = "--note \"a --b\" --amount 1", about = "a note that holds a space and a dash" },
        { line = "--note 'a --b'", about = "single quotes keep a word whole too" },
      },
    },
    report = {
      about = "Reports the entries.",
      group = "Entries",
      see = { "help" },
      examples = { { line = "", about = "report them all" } },
    },
    exec = {
      about = "Runs a program with the ledger open.",
      spec = { ["--dry"] = false },
      group = "Other",
      see = { "add" },
      -- The program's words start at the first that is no option.
      rest = function(argv: {string}, from: integer): integer?
        for i = from, #argv do
          if argv[i]!:sub(1, 1) ~= "-" then return i end
        end
        return nil
      end,
      examples = { { line = "--dry ls -l", about = "the program's own options are not exec's" } },
    },
    time = {
      about = "Works with times.",
      group = "Other",
      see = { "exec" },
      subcommands = {
        now = { about = "Prints now.", spec = { ["--utc"] = false }, see = { "between", "help" } },
        between = {
          about = "Prints a span.",
          typed = "",
          spec = { ["--days"] = false },
          examples = { { line = "", about = "the span, by no word" }, { line = "--days", about = "in days" } },
        },
        zone = {
          about = "Works with time zones.",
          typed = "tz",
          subcommands = {
            set = {
              about = "Sets the zone.",
              spec = { ["--name"] = true },
              examples = { { line = "--name UTC", about = "set it to UTC" } },
            },
          },
        },
      },
      examples = {
        { line = "now --utc", about = "now, in UTC" },
        { line = "--days", about = "the span, by the subcommand typed by no word" },
        { line = "tz set --name UTC", about = "a subcommand typed another way, and its own" },
      },
    },
  }
end

--- The program's topics, which a `see` may name.
local documented: Flags.Documented = { topics = { accounts = { about = "Accounts.", text = "Each has a name." } } }

local function checks(): Testing.Checks
  return {
    program = "ledger",
    groups = { "Entries", "Other" },
    documented = documented,
    examples = true,
    see = true,
  }
end

local function test_capture_keeps_each_stream_s_lines_and_the_status()
  local ran = Testing.capture(function(io: Flags.Io): integer
    io.out("one")
    io.out("two")
    io.err("trouble")
    return 3
  end)
  assert(ran.code == 3 and ran.out == "one\ntwo" and ran.err == "trouble", ran.out .. "|" .. ran.err)
  local silent = Testing.capture(function(_: Flags.Io): integer return 0 end)
  assert(silent.out == "" and silent.err == "", silent.out)
end

local function test_capture_runs_flags_main()
  local ran = Testing.capture(function(io: Flags.Io): integer
    return Flags.main({ "help", "add" }, commands(), "ledger", documented, io)
  end)
  assert(ran.code == 0 and ran.out:find("Adds an entry.", 1, true) ~= nil, ran.out)
end

local function test_quiet_writes_nowhere(tmp: string)
  local function refused()
    assert(Flags.main({ "nope" }, commands(), "ledger", documented, Testing.quiet()) == Flags.REFUSED)
    assert(Flags.main({ "help" }, commands(), "ledger", documented, Testing.quiet()) == 0)
  end
  assert(support.captured(1, tmp, refused) == "")
  assert(support.captured(2, tmp, refused) == "")
end

--- The commands of [`commands`], with `name`'s made by `change` from its own.
local function changed(name: string, change: function(Flags.Command): Flags.Command): {string: Flags.Command}
  local out: mut {string: Flags.Command} = {}
  for key, command in pairs(commands()) do
    out[key] = if key == name then change(command) else command end
  end
  return out
end

--- The commands of [`commands`], with the subcommand `name` of `time` made by `change` from its own.
local function changed_sub(name: string, change: function(Flags.Command): Flags.Command): {string: Flags.Command}
  return changed("time", function(c: Flags.Command): Flags.Command
    local subs: mut {string: Flags.Command} = {}
    for word, sub in pairs(assert(c.subcommands)) do
      subs[word] = if word == name then change(sub) else sub end
    end
    return { ...c, subcommands = subs }
  end)
end

--- Asserts that [`Testing.check`] of `given` against `asked` raises a message that holds `says`.
local function refuses(given: {string: Flags.Command}, asked: Testing.Checks, says: string)
  Test.raises(function() Testing.check(given, asked) end, says)
end

local function test_check_passes_commands_that_meet_the_rules()
  Testing.check(commands(), checks())
  -- The rules each check names are off where it does not ask for them.
  Testing.check(changed("add", function(_: Flags.Command): Flags.Command
    return { about = "Adds an entry." }
  end),
    { program = "ledger", documented = documented })
end

local function test_check_refuses_a_command_with_no_line_of_its_own()
  refuses(changed("add", function(c: Flags.Command): Flags.Command return { ...c, about = "" } end), checks(),
    "ledger add has no line of its own")
end

local function test_check_refuses_an_example_that_says_nothing()
  refuses(changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "", about = "" } } }
  end), checks(), "ledger report: does not say what it does")
end

local function test_check_refuses_an_example_the_spec_refuses()
  refuses(changed("add", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "--amont 5", about = "a typo" } } }
  end), checks(), "ledger add --amont 5: add: no such option: --amont")
  refuses(changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "--all", about = "takes no options" } } }
  end), checks(), "ledger report --all: report: no such option")
  -- A quoted word is one word, whatever it holds, and an unquoted one is not.
  refuses(changed("add", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "--note a --b", about = "unquoted" } } }
  end), checks(), "ledger add --note a --b: add: no such option: --b")
end

local function test_check_reads_rest_and_subcommands_as_dispatch_does()
  refuses(changed("exec", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "--wet ls", about = "not exec's" } } }
  end), checks(), "ledger exec --wet ls: exec: no such option: --wet")
  refuses(changed("time", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "now --days", about = "now's spec" } } }
  end), checks(), "ledger time now --days: time: now: no such option: --days")
  -- A subcommand typed another way is not run by its name, and its own subcommands read on.
  refuses(changed("time", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "zone --utc", about = "zone is typed tz" } } }
  end), checks(), "ledger time zone --utc: time: no such option: --utc")
  refuses(changed("time", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "tz --name UTC", about = "names no subcommand of tz" } } }
  end), checks(), "ledger time tz --name UTC: time: zone: no such command: --name")
  refuses(changed("time", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "tz set --utc", about = "set's spec" } } }
  end), checks(), "ledger time tz set --utc: time: zone: set: no such option: --utc")
  refuses(changed("exec", function(c: Flags.Command): Flags.Command
    return { ...c, rest = function(_: {string}, _: integer): integer? return 0 end }
  end), checks(), "exec's rest begins at slot 0, before its first word")
  refuses(changed("time", function(c: Flags.Command): Flags.Command
    local now = assert(assert(c.subcommands)["now"])
    return { ...c, subcommands = { now = now }, examples = { { line = "later", about = "no such one" } } }
  end), checks(), "ledger time later: time: no such command: later")
end

--- A subcommand is held to the lines its command is: its own line, and examples that say what they do and parse.
local function test_check_holds_each_subcommand_to_its_lines()
  local function zone(set: Flags.Command): {string: Flags.Command}
    return changed("time", function(c: Flags.Command): Flags.Command
      local subs = assert(c.subcommands)
      return { ...c, subcommands = { now = subs["now"]!, between = subs["between"]!,
        zone = { ...subs["zone"]!, subcommands = { set = set } } } }
    end)
  end
  refuses(zone({ about = "", spec = { ["--name"] = true } }), checks(), "ledger time tz set has no line of its own")
  refuses(zone({ about = "Sets.", spec = { ["--name"] = true }, examples = { { line = "", about = "" } } }), checks(),
    "ledger time tz set: does not say what it does")
  refuses(zone({ about = "Sets.", spec = { ["--name"] = true }, examples = { { line = "--bad", about = "bad" } } }), checks(),
    "ledger time tz set --bad: time: zone: set: no such option: --bad")
end

--- A subcommand's `see` names another subcommand beside it, a topic or help.
local function test_check_holds_a_subcommand_s_see()
  local function now_sees(see: {string}): {string: Flags.Command}
    return changed_sub("now", function(c: Flags.Command): Flags.Command
      return { ...c, see = see }
    end)
  end
  refuses(now_sees({ "add" }), checks(), "ledger time now points at add, which is not a command or topic")
  refuses(now_sees({ "now" }), checks(), "ledger time now points at itself")
  -- Flags.dispatch reads subcommands with no topics.
  refuses(now_sees({ "accounts" }), checks(), "ledger time now points at accounts, which is not a command or topic")
end

--- An example of a command typed by no word whose first word names another command runs that one.
local function test_check_refuses_a_line_typed_by_no_word_that_runs_another()
  refuses(changed_sub("between", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "now", about = "now" } } }
  end), checks(), "ledger time now: runs now, not between")
  refuses(changed_sub("between", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "tz set", about = "tz" } } }
  end), checks(), "ledger time tz set: runs tz, not between")
  local function report_runs(line: string): {string: Flags.Command}
    return changed("report", function(c: Flags.Command): Flags.Command
      return { ...c, typed = "", examples = { { line = line, about = "a file" } } }
    end)
  end
  Testing.check(report_runs("ledger.txt"), checks())
  refuses(report_runs("add"), checks(), "ledger add: runs add, not report")
  refuses(report_runs("help"), checks(), "ledger help: runs help, not report")
  refuses(report_runs("--help"), checks(), "ledger --help: runs --help, not report")
  -- A subcommand's line that starts with "help" asks for help too.
  refuses(changed_sub("between", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "help", about = "help" } } }
  end), checks(), "ledger time help: runs help, not between")
  -- The choice is dispatch's, made before a command reads its own line.
  refuses(report_runs("add"), { ...checks(), own_lines = { report = true } }, "ledger add: runs add, not report")
end

--- A command typed another way is named as it is typed.
local function test_check_names_a_command_as_it_is_typed()
  refuses(changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, typed = "", about = "" }
  end),
    checks(), "ledger has no line of its own")
  refuses(changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, typed = "--report", about = "" }
  end),
    checks(), "ledger --report has no line of its own")
end

local function test_check_skips_parsing_a_command_that_reads_its_own_line()
  local given = changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "--anything f.tl", about = "its own" } } }
  end)
  refuses(given, checks(), "ledger report --anything f.tl: report: no such option")
  Testing.check(given, { ...checks(), own_lines = { report = true } })
  -- Its subcommands read their own lines too.
  local own_time = changed_sub("now", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "--x", about = "its own" } } }
  end)
  refuses(own_time, checks(), "ledger time now --x: time: now: no such option: --x")
  Testing.check(own_time, { ...checks(), own_lines = { time = true } })
  refuses(changed_sub("between", function(c: Flags.Command): Flags.Command
    return { ...c, examples = { { line = "now", about = "now" } } }
  end), { ...checks(), own_lines = { time = true } }, "ledger time now: runs now, not between")
end

local function test_check_refuses_a_see_that_names_nothing()
  refuses(changed("add", function(c: Flags.Command): Flags.Command
    return { ...c, see = { "reprot" } }
  end), checks(),
    "ledger add points at reprot, which is not a command or topic")
  refuses(changed("add", function(c: Flags.Command): Flags.Command
    return { ...c, see = { "add" } }
  end), checks(),
    "ledger add points at itself")
end

local function test_check_asks_what_checks_asks()
  refuses(changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, examples = {} }
  end), checks(),
    "ledger report has no example")
  refuses(changed("report", function(c: Flags.Command): Flags.Command
    return { ...c, group = "Elsewhere" }
  end),
    checks(), "ledger report is in no section of the index")
  refuses(changed("report", function(c: Flags.Command): Flags.Command return { ...c, see = {} } end), checks(),
    "ledger report says nothing to read next")
end

--- Each command has a page in the module `documented` names, but one `plain` lists or that is gone. A program's
--- commands that have pages are cmd/cosmic/embed_tool_test.tl's, as this tree's modules document no such program.
local function test_check_asks_for_a_page_where_the_program_documents_them()
  local paged: Testing.Checks = { program = "clock", documented = { pages = "clock.commands" } }
  local zone: Flags.Command = { about = "Shows a zone." }
  refuses({ zone = zone }, paged, "clock zone has no page")
  Testing.check({ zone = zone }, { ...paged, plain = { zone = true } })
  Testing.check({ zone = zone, gone = { moved = "`clock zone` shows one" } }, { ...paged, plain = { zone = true } })
  -- A program's own help command is asked for its help, and never run.
  local own: Flags.Command = { about = "Its own help.", run = function(_: Flags.Parsed): integer
    error("run")
  end }
  refuses({ help = own }, paged, "clock help has no page")
  -- Its help is its own, where its name is the word another is typed as.
  refuses({ a = { about = "A.", typed = "b" }, b = { about = "B.", typed = "c" } }, { ...paged, plain = { a = true } },
    "clock c has no page")
  refuses({ zone = zone, help = own }, { ...paged, plain = { help = true } }, "clock zone has no page")
end

--- An example may be a line that asks for help, as [`Flags.dispatch`] takes one.
local function test_check_passes_an_example_that_asks_for_help()
  local function example(name: string, line: string): {string: Flags.Command}
    return changed(name, function(c: Flags.Command): Flags.Command
      return { ...c, examples = { { line = line, about = "its help" } } }
    end)
  end
  for _, line in ipairs({ "--help", "-h", "--amount --help" }) do
    Testing.check(example("add", line), checks())
  end
  for _, line in ipairs({ "--help", "-h", "help", "help --help", "help help", "help now", "help between", "help tz",
      "help tz set", "now --help", "tz --help", "tz help set" }) do
    Testing.check(example("time", line), checks())
    -- What the check takes, dispatch takes.
    local words = Testing.words("time " .. line)
    local ran, why = Flags.dispatch(words, 1, commands(), "ledger", documented)
    assert(ran ~= nil and ran.help ~= "", line .. ": " .. tostring(why))
  end
  for _, case in ipairs({
      { line = "help later", why = "time: no such command: later" },
      { line = "help now tz", why = "time: help: one command at a time" },
      { line = "help tz later", why = "time: zone: no such command: later" },
  }) do
    refuses(example("time", case.line), checks(), "ledger time " .. case.line .. ": " .. case.why)
    local ran, _ = Flags.dispatch(Testing.words("time " .. case.line), 1, commands(), "ledger", documented)
    assert(ran == nil, case.line)
  end
  -- The words a command keeps are not read, so a `--help` among them asks for nothing.
  Testing.check(example("exec", "ls --help"), checks())
end

--- A subcommand whose name is "", with no `typed`, runs where the line holds no word after the command, and nowhere else.
local function test_check_reads_a_subcommand_named_by_no_word()
  local function spans(line: string, own?: string): {string: Flags.Command}
    local today: Flags.Command = { about = "Prints today's span.", spec = { ["--days"] = false },
      examples = if own ~= nil then { { line = own, about = "its own" } } else {} end }
    return { span = { about = "Prints spans.", examples = { { line = line, about = "a span" } },
      subcommands = { [""] = today, week = { about = "Prints a week's." } } } }
  end
  local asked: Testing.Checks = { program = "ledger" }
  Testing.check(spans(""), asked)
  Testing.check(spans("week", ""), asked)
  refuses(spans("--days"), asked, "ledger span --days: span: no such command: --days")
  refuses(spans("", "--days"), asked, "ledger span --days: span: no such command: --days")
  local ran, _ = Flags.dispatch({ "span", "--days" }, 1, spans(""), "ledger")
  assert(ran == nil)
end

--- A line that names a command that is gone runs nothing, not even the command typed by no word.
local function test_check_refuses_an_example_of_a_command_that_is_gone()
  local week: Flags.Command = { about = "Prints a week's." }
  local gone: Flags.Command = { moved = "use `week`" }
  local open: Flags.Command = { about = "Opens a file.", typed = "", examples = { { line = "old", about = "gone" } } }
  local asked: Testing.Checks = { program = "ledger" }
  refuses({ span = { about = "Prints spans.", examples = { { line = "old", about = "gone" } },
    subcommands = { old = gone, week = week } } }, asked, "ledger span old: span: no such command: old; use `week`")
  refuses({ old = gone, open = open }, asked, "ledger old: no such command: old; use `week`")
  refuses({ span = { about = "Prints spans.", subcommands = { old = gone, open = open } } }, asked,
    "ledger span old: span: no such command: old; use `week`")
  refuses({ old = gone, week = { ...week, see = { "old" } } }, asked, "ledger week points at old, which is not a command or topic")
  -- One that is gone needs nothing else.
  Testing.check({ old = gone, week = { ...week, group = "Spans", see = { "help" }, examples = { { line = "", about = "it" } } } },
    { program = "ledger", groups = { "Spans" }, examples = true, see = true })
  -- With its own `help` gone, a program answers the word itself.
  Testing.check({ span = { about = "Prints spans.", examples = { { line = "help week", about = "a week's help" } },
    subcommands = { help = gone, week = week } } }, asked)
end

--- What dispatch raises for on every line, the check raises for with no example of it, and it runs no command.
local function test_check_raises_as_dispatch_does_and_runs_nothing()
  local one: Flags.Command = { about = "Runs.", examples = { { line = "", about = "run it" } },
    run = function(_: Flags.Parsed): integer
      error("run")
    end }
  Testing.check({ one = one }, { program = "ledger" })
  refuses({ one = { about = "One.", typed = "-x" }, two = { about = "Two.", typed = "-x" } }, { program = "ledger" },
    "one and two are typed alike: -x")
  local alike: {string: Flags.Command} = { one = { about = "One.", typed = "q" }, two = { about = "Two.", typed = "q" } }
  refuses({ span = { about = "Spans.", subcommands = alike } }, { program = "ledger" }, "one and two are typed alike: q")
  refuses({ span = { about = "Spans.", typed = "", subcommands = alike } }, { program = "ledger" },
    "one and two are typed alike: q")
  refuses({ one = one }, { program = "ledger", documented = { topics = { one = { text = "A page." } } } },
    "the topic one has the same name as a command")
end

--- The command typed by no word does not get the word `docs`, which the program's documentation answers.
local function test_check_leaves_docs_to_the_documentation()
  local open: Flags.Command = { about = "Opens a file.", typed = "", examples = { { line = "docs", about = "a file" } } }
  Testing.check({ open = open }, { program = "ledger" })
  refuses({ open = open }, { program = "ledger", documented = {} }, "ledger docs: runs docs, not open")
end

--- A `see` may name `docs` where the program hands [`Flags.dispatch`] its documentation.
local function test_check_takes_a_see_of_docs_where_the_program_is_documented()
  local given: {string: Flags.Command} = { add = { about = "Adds.", see = { "docs" } } }
  Testing.check(given, { program = "ledger", documented = {} })
  refuses(given, { program = "ledger" }, "ledger add points at docs, which is not a command or topic")
end

local function test_words_splits_a_line_at_spaces_but_not_in_a_quoted_word()
  local function split(line: string, expected: {string})
    local found = Testing.words(line)
    assert(#found == #expected and table.concat(found, "|") == table.concat(expected, "|"),
      line .. ": " .. table.concat(found, "|"))
  end
  split("", {})
  split("  \t ", {})
  split(" add  one\ttwo ", { "add", "one", "two" })
  split("add 'two words' \"it's\" ''", { "add", "two words", "it's", "" })
  -- A quote that does not hold a whole word is a character of it.
  split("--name=\"x y\"", { "--name=\"x", "y\"" })
  split("'x y'z", { "'x", "y'z" })
  split("it's 'open", { "it's", "'open" })
end
