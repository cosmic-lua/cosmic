local Array = require("cosmic.array")
local Flags = require("cosmic.flags")
local Test = require("cosmic.test")
local Testing = require("cosmic.flags.testing")
local support = require("internal.build.test_support_fixture")

local spec: {string:boolean} = { ["--check"] = false, ["--jobs"] = true }

local record Refusal
  word: string
  why: string
end

local record Dispatch
  line: {string}
  why: string
end

local function parsed(argv: {string}): Flags.Parsed
  local got, why = Flags.parse(argv, 2, spec)
  assert(got ~= nil, why)
  return got
end

local function test_options_and_words_are_told_apart()
  local got = parsed({ "fix", "a.tl", "--check", "b.tl" })
  assert(got.set["--check"] == true and #got.words == 2)
  assert(got.words[1] == "a.tl" and got.words[2] == "b.tl")
  assert(next(got.values) == nil)
end

local function test_a_value_is_the_next_word_or_after_equals()
  assert(parsed({ "x", "--jobs", "4" }).values["--jobs"] == "4")
  assert(parsed({ "x", "--jobs=4" }).values["--jobs"] == "4")
  assert(parsed({ "x", "--jobs=" }).values["--jobs"] == "")
  assert(parsed({ "x", "--jobs", "-1" }).values["--jobs"] == "-1")
  assert(parsed({ "x", "--jobs=1", "--jobs=2" }).values["--jobs"] == "2")
end

local function test_a_double_dash_ends_the_options()
  local got = parsed({ "x", "--", "--check", "-" })
  assert(got.set["--check"] ~= true and #got.words == 2 and got.words[1] == "--check")
  assert(parsed({ "x", "-" }).words[1] == "-")
end

local function test_mistakes_are_refused_with_why()
  local cases: {Refusal} = {
    { word = "--chek", why = "no such option: --chek; did you mean --check?" },
    { word = "-c", why = "no such option: -c" },
    { word = "--check=yes", why = "--check takes no value" },
    { word = "--jobs", why = "--jobs needs a value" },
    { word = "--nope=1", why = "no such option: --nope" },
    { word = "--=1", why = "no such option: --=1; an option's name goes before the \"=\"" },
  }
  for _, next_word in ipairs({ "--check", "--" }) do
    local got, why = Flags.parse({ "x", "--jobs", next_word }, 2, spec)
    assert(got == nil and tostring(why) == "--jobs needs a value, not " .. next_word ..
        "; give one that begins with \"-\" as --jobs=" .. next_word, why)
  end
  for _, case in ipairs(cases) do
    local got, why = Flags.parse({ "x", case.word }, 2, spec)
    assert(got == nil and tostring(why) == case.why, why)
  end
end

local function test_reading_starts_at_the_slot_given()
  local got = parsed({ "x", "--check" })
  assert(got.set["--check"] == true)
  local all = assert(Flags.parse({ "--check", "w" }, 1, spec))
  assert(all.set["--check"] == true and all.words[1] == "w")
end

local function test_a_spec_names_only_options()
  for _, key in ipairs({ "x", "-", "--", "--a=b", "-=" }) do
    assert(not pcall(Flags.parse, { "x" }, 1, { [key] = false }), key) -- checked: alternatives_as_value
  end
  local short = assert(Flags.parse({ "x", "-v", "-n", "3" }, 2, { ["-v"] = false, ["-n"] = true }))
  assert(short.set["-v"] == true and short.values["-n"] == "3")
end

local function test_a_repeated_option_keeps_every_value_and_its_order()
  local got = parsed({ "x", "--jobs=1", "--check", "--jobs", "2", "--check" })
  assert(got.values["--jobs"] == "2")
  local jobs = got.all["--jobs"]
  assert(jobs ~= nil, "--jobs was given")
  assert(#jobs == 2 and Array.at(jobs, 1) == "1" and Array.at(jobs, 2) == "2")
  assert(table.concat(got.given, " ") == "--jobs --check --jobs --check")
  assert(got.all["--check"] == nil)
end

local short: {string:boolean} = { ["-v"] = false, ["-q"] = false, ["-n"] = true }

local function test_one_letter_options_cluster_and_take_the_rest_as_a_value()
  local got = assert(Flags.parse({ "-vq", "a" }, 1, short))
  assert(got.set["-v"] == true and got.set["-q"] == true and got.words[1] == "a")
  assert(assert(Flags.parse({ "-n3" }, 1, short)).values["-n"] == "3")
  got = assert(Flags.parse({ "-vn3", "a" }, 1, short))
  assert(got.set["-v"] == true and got.values["-n"] == "3" and got.words[1] == "a")
  got = assert(Flags.parse({ "-vn", "3", "a" }, 1, short))
  assert(got.values["-n"] == "3" and got.words[1] == "a")
  assert(assert(Flags.parse({ "-nvq" }, 1, short)).values["-n"] == "vq")
  assert(assert(Flags.parse({ "-n=3" }, 1, short)).values["-n"] == "=3")
  assert(table.concat(assert(Flags.parse({ "-vqv" }, 1, short)).given, " ") == "-v -q -v")
  -- `after` is how many words stood before each.
  local mixed = assert(Flags.parse({ "-v", "a", "-q", "b", "-vq" }, 1, short))
  assert(table.concat(mixed.after, " ") == "0 1 2 2", table.concat(mixed.after, " "))
end

local function test_a_spec_may_name_a_one_dash_option_whole()
  local whole: mut {string:boolean} = { ["-v"] = false, ["-verbose"] = false }
  local got = assert(Flags.parse({ "-verbose" }, 1, whole))
  assert(got.set["-verbose"] == true and got.set["-v"] ~= true)
  whole["-e"] = false
  got = assert(Flags.parse({ "-ve" }, 1, whole))
  assert(got.set["-v"] == true and got.set["-e"] == true and got.set["-verbose"] ~= true)
  whole["-é"] = false
  assert(assert(Flags.parse({ "-é" }, 1, whole)).set["-é"] == true)
  local _, why = Flags.parse({ "-vé" }, 1, whole)
  assert(tostring(why) == "no such option: -vé", why)
end

local function test_a_cluster_is_refused_with_the_letter_at_fault()
  local cases: {Refusal} = {
    { word = "-vx", why = "no such option: -x in -vx" },
    { word = "-xv", why = "no such option: -xv" },
    { word = "-v=1", why = "-v takes no value" },
    { word = "-v-q", why = "no such option: -v-q" },
    { word = "-vn", why = "-n needs a value" },
  }
  for _, case in ipairs(cases) do
    local got, why = Flags.parse({ case.word }, 1, short)
    assert(got == nil and tostring(why) == case.why, why)
  end
end

local function test_a_value_is_never_a_word_that_looks_like_an_option()
  -- Whether or not the spec names it: a mistyped option is not a value.
  for _, next_word in ipairs({ "-v", "-vq", "--", "-n4", "-x", "--chek", "--check=1" }) do
    local got, why = Flags.parse({ "-n", next_word }, 1, short)
    assert(got == nil and tostring(why) == "-n needs a value, not " .. next_word ..
        "; give one that begins with \"-\" as -n" .. next_word, why)
  end
  local got, why = Flags.parse({ "x", "--jobs", "--chek" }, 2, spec)
  assert(got == nil and tostring(why) == "--jobs needs a value, not --chek; " ..
      "give one that begins with \"-\" as --jobs=--chek", why)
  for _, number in ipairs({ "-1", "-0.5", "-1e3", "-0x10" }) do
    assert(assert(Flags.parse({ "-n", number }, 1, short)).values["-n"] == number)
  end
  assert(assert(Flags.parse({ "-n", "-" }, 1, short)).values["-n"] == "-")
  assert(assert(Flags.parse({ "-n--chek" }, 1, short)).values["-n"] == "--chek")
  assert(assert(Flags.parse({ "x", "--jobs=--chek" }, 2, spec)).values["--jobs"] == "--chek")
  local _, missing = Flags.parse({ "-n" }, 1, short)
  assert(tostring(missing) == "-n needs a value", missing)
end

local function test_a_spec_may_describe_its_options()
  local described: {string:boolean | Flags.Option} = {
    ["--out"] = { value = "path", about = "where to write" },
    ["-q"] = { about = "say less" },
    ["--plain"] = true,
  }
  local got = assert(Flags.parse({ "-q", "--out", "o.txt", "--plain", "p" }, 1, described))
  assert(got.set["-q"] == true and got.values["--out"] == "o.txt" and got.values["--plain"] == "p")
  local _, why = Flags.parse({ "-q=1" }, 1, described)
  assert(tostring(why) == "-q takes no value", why)
end

local function test_an_alias_is_read_as_its_option()
  local described: {string:boolean | Flags.Option} = {
    ["--raw"] = { about = "as text", aliases = { "-r" } },
    ["--count"] = { value = "n", aliases = { "-n" } },
    ["-k"] = { about = "keys" },
  }
  local got = assert(Flags.parse({ "-r", "-n", "3" }, 1, described))
  assert(got.set["--raw"] == true and got.set["-r"] == nil and got.values["--count"] == "3")
  assert(got.given[1] == "--raw" and got.given[2] == "--count")
  got = assert(Flags.parse({ "-rkn4" }, 1, described))
  assert(got.set["--raw"] == true and got.set["-k"] == true and got.values["--count"] == "4")
  local _, why = Flags.parse({ "-n" }, 1, described)
  assert(tostring(why) == "-n needs a value", why)
  _, why = Flags.parse({ "--rwa" }, 1, described)
  assert(tostring(why) == "no such option: --rwa; did you mean --raw?", why)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["--a"] = { aliases = { "--b" } }, ["--b"] = false })
  end)
  Test.raises(function() local _, _ = Flags.parse({}, 1, { ["--a"] = { aliases = { "b" } } }) end)
  for _, alias in ipairs({ "-h", "--help" }) do
    local taken, refusal: boolean, any = pcall(function()
      local _, _ = Flags.parse({}, 1, { ["--host"] = { value = "h", aliases = { alias } } })
    end)
    assert(not taken and tostring(refusal):find("--host's alias " .. alias .. " is reserved for help", 1, true) ~= nil, tostring(refusal))
  end
  local one = assert(Flags.parse({ "-1" }, 1, { ["--one"] = { aliases = { "-1" } } }))
  assert(one.set["--one"] == true and #one.words == 0)
  local rows = Flags.help({ spec = { ["--count"] = { value = "n", aliases = { "--num", "-n" } } }, usage = "" }, "t")
  assert(rows:find("\n  -n, --count, --num <n>", 1, true) ~= nil, rows)
end

local function test_choices_and_whole_numbers_are_checked()
  local described: {string:boolean | Flags.Option} = {
    ["--level"] = { value = "level", choices = { "L", "M", "Q", "H" } },
    ["-n"] = { value = "n", integer = { min = 1, max = 100 } },
    ["--seed"] = { value = "n", integer = {} },
    ["--at-least"] = { value = "n", integer = { min = 0 } },
  }
  local got = assert(Flags.parse({ "--level", "Q", "-n", "7", "--seed=-3" }, 1, described))
  assert(got.values["--level"] == "Q" and got.integers["-n"] == 7 and got.values["-n"] == "7")
  assert(got.integers["--seed"] == -3)
  for _, case in ipairs({
      { line = { "--level", "Z" }, why = "--level takes L, M, Q or H, not Z" },
      { line = { "-n", "0" }, why = "-n takes a whole number from 1 to 100, not 0" },
      { line = { "-n101" }, why = "-n takes a whole number from 1 to 100, not 101" },
      { line = { "-n", "1.5" }, why = "-n takes a whole number from 1 to 100, not 1.5" },
      { line = { "-n", "0x10" }, why = "-n takes a whole number from 1 to 100, not 0x10" },
      { line = { "--seed", "abc" }, why = "--seed takes a whole number, not abc" },
      { line = { "--at-least", "-1" }, why = "--at-least takes a whole number, at least 0, not -1" },
  }) do
    local _, why = Flags.parse(case.line, 1, described)
    assert(tostring(why) == case.why, why)
  end
  Test.raises(function() local _, _ = Flags.parse({}, 1, { ["--a"] = { choices = { "x" } } }) end)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["--a"] = { value = "v", choices = {} } })
  end)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["--a"] = { value = "v", choices = { "1" }, integer = {} } })
  end)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["--a"] = { value = "v", integer = { min = 9, max = 1 } } })
  end)
  local _, empty = Flags.parse({ "-n", "" }, 1, described)
  assert(tostring(empty) == "-n takes a whole number from 1 to 100, not \"\"", empty)
end

local function test_a_default_stands_where_the_line_gives_none()
  local described: {string:boolean | Flags.Option} = {
    ["-n"] = { value = "n", integer = { min = 1 }, default = "1" },
    ["--level"] = { value = "level", choices = { "L", "M" }, default = "M" },
  }
  local got = assert(Flags.parse({}, 1, described))
  assert(got.values["-n"] == "1" and got.integers["-n"] == 1 and got.values["--level"] == "M")
  assert(#got.given == 0 and got.all["-n"] == nil)
  got = assert(Flags.parse({ "-n", "5" }, 1, described))
  assert(got.integers["-n"] == 5 and #got.given == 1)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["-n"] = { value = "n", integer = { min = 1 }, default = "0" } })
  end)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["--a"] = { value = "v", choices = { "x" }, default = "y" } })
  end)
  Test.raises(function()
    local _, _ = Flags.parse({}, 1, { ["--a"] = { value = "v", required = true, default = "y" } })
  end)
end

--- A usage line is that of the subcommand the words name, down to the last one that names one.
local function test_usage_names_the_subcommand_the_words_reach()
  local tool: Flags.Command = { subcommands = {
    file = { subcommands = { get = { usage = "[options] <dir>", spec = { ["--keep"] = {} } }, list = {} } },
    status = { spec = { ["--json"] = {} } },
  } }
  assert(Flags.usage(tool, "tool") == "usage: tool <file|status> ...", Flags.usage(tool, "tool"))
  assert(Flags.usage(tool, "tool", { "status" }) == "usage: tool status [options]")
  assert(Flags.usage(tool, "tool", { "file" }) == "usage: tool file <get|list> ...")
  assert(Flags.usage(tool, "tool", { "file", "get" }) == "usage: tool file get [options] <dir>")
  assert(Flags.usage(tool, "tool", { "file", "list" }) == "usage: tool file list")
  assert(Flags.usage(tool, "tool", { "file", "nope", "get" }) == "usage: tool file <get|list> ...")
  Test.raises(function() Flags.usage(tool, "") end, "usage's name is empty")
end

local function test_help_shows_aliases_choices_bounds_and_defaults()
  local described: {string:boolean | Flags.Option} = {
    ["--raw"] = { about = "as text", aliases = { "-r" } },
    ["--level"] = { value = "level", about = "error correction", choices = { "L", "M" }, default = "M" },
    ["-n"] = { value = "n", about = "how many", integer = { min = 1, max = 9 }, default = "1" },
  }
  local help = Flags.help({ spec = described, usage = "" }, "tool")
  assert(help == table.concat({
    "usage: tool",
    "",
    "options:",
    "  --level <level>  error correction (L or M; default: M)",
    "  -n <n>           how many (a whole number from 1 to 9; default: 1)",
    "  -r, --raw        as text",
  }, "\n"), help)
end

local function test_help_lists_each_option_sorted_beside_what_it_does()
  local described: {string:boolean | Flags.Option} = {
    ["--verbose"] = { about = "say more" },
    ["-o"] = { value = "path", about = "where to write" },
    ["--jobs"] = { value = "n" },
    ["--color"] = false,
    ["-n"] = true,
  }
  local help = Flags.help({ spec = described, usage = "[options] <file>" }, "tool")
  assert(help == table.concat({
    "usage: tool [options] <file>",
    "",
    "options:",
    "  --color",
    "  --jobs <n>",
    "  -n <value>",
    "  -o <path>   where to write",
    "  --verbose   say more",
  }, "\n"), help)
  assert(Flags.help({}, "tool") == "usage: tool")
  assert(Flags.help({ about = "Does one thing." }, "tool") == "usage: tool\n\nDoes one thing.")
end

local function test_help_of_a_command_says_options_where_its_usage_is_unwritten()
  local described: {string:boolean | Flags.Option} = { ["-v"] = { about = "say more" } }
  local lines = "\n\noptions:\n  -v  say more"
  assert(Flags.help({ spec = described }, "prog run") == "usage: prog run [options]" .. lines)
  assert(Flags.help({ spec = described, usage = "<file>" }, "prog run") ==
      "usage: prog run <file>" .. lines)
  assert(Flags.help({ spec = described, usage = "" }, "prog run") == "usage: prog run" .. lines)
  assert(Flags.help({ about = "Runs." }, "prog run") == "usage: prog run\n\nRuns.")
  Test.raises(function() Flags.help({}, "") end)
end

local function test_asks_help_stops_at_the_double_dash_and_defers_to_the_spec()
  local line: {string} = { "run", "a", "--help" }
  assert(Flags.asks_help(line, 2, {}))
  assert(Flags.asks_help({ "run", "-j", "-h" }, 2, { ["-j"] = true }))
  assert(not Flags.asks_help({ "run", "--", "--help" }, 2, {}))
  assert(not Flags.asks_help(line, 2, { ["--help"] = false }))
  assert(not Flags.asks_help(line, 4, {}))
  assert(not Flags.asks_help({ "run", "a" }, 2, {}))
end

local function test_dispatch_runs_the_command_with_its_own_options()
  local ran: mut {string} = {}
  local commands: {string:Flags.Command} = {
    build = {
      spec = { ["--jobs"] = true },
      run = function(got: Flags.Parsed): integer
        local jobs = got.values["--jobs"]
        assert(jobs ~= nil, "build was given --jobs")
        local word = Array.at(got.words, 1)
        ran[#ran + 1] = "build " .. jobs .. " " .. word
        return 3
      end,
    },
    clean = {
      run = function(got: Flags.Parsed): integer
        table.insert(ran, "clean " .. tostring(#got.words))
        return 0
      end,
    },
  }
  local done, why = Flags.dispatch({ "build", "--jobs=2", "a" }, 1, commands, "prog")
  assert(done ~= nil and done.code == 3 and done.help == "" and why == nil, why)
  local cleaned = assert(Flags.dispatch({ "prog", "clean" }, 2, commands, "prog"))
  assert(cleaned.code == 0 and cleaned.help == "")
  assert(ran[1] == "build 2 a" and ran[2] == "clean 0", table.concat(ran, "|"))
  local refusals: {Dispatch} = {
    { line = {}, why = "needs a command: build, clean" },
    { line = { "bulid" }, why = "no such command: bulid; did you mean build?" },
    { line = { "--jobs" }, why = "no such command: --jobs" },
  }
  for _, case in ipairs(refusals) do
    local refused, trouble = Flags.dispatch(case.line, 1, commands, "prog")
    assert(refused == nil and tostring(trouble) == case.why, trouble)
  end
  local refused, trouble = Flags.dispatch({ "clean", "--jobs=2" }, 1, commands, "prog")
  assert(refused == nil and tostring(trouble) == "clean: no such option: --jobs; usage: prog clean", trouble)
  assert(#ran == 2)
  Test.raises(function() local _, _ = Flags.dispatch({ "x" }, 1, {}, "prog") end)
end

--- A refusal of an option that no other is near names the `--help` that lists them, where its usage line does not.
local function test_an_unknown_option_is_refused_with_where_the_options_are_listed()
  local quiet: {string: boolean | Flags.Option} = { ["--quiet"] = { about = "say less" } }
  local count: Flags.Command = { spec = quiet, usage = "[options] <file>",
    run = function(_: Flags.Parsed): integer return 0 end }
  local size: Flags.Command = { spec = quiet, usage = "[--quiet] <file>",
    run = function(_: Flags.Parsed): integer return 0 end }
  local listing = "; `prog count --help` lists the options"
  for _, case in ipairs({
      { line = { "count", "--zz" }, why = "count: no such option: --zz" .. listing .. "; usage: prog count [options] <file>" },
      { line = { "count", "--quite" }, why = "count: no such option: --quite; did you mean --quiet?; usage: prog count " ..
            "[options] <file>" },
      { line = { "size", "--zz" }, why = "size: no such option: --zz; usage: prog size [--quiet] <file>" },
  }) do
    local ran, why = Flags.dispatch(case.line, 1, { count = count, size = size }, "prog")
    assert(ran == nil and tostring(why) == case.why, why)
  end
  -- `prog --help` lists the commands, so one typed by no word is asked about by its name.
  local alone: Flags.Command = { spec = quiet, usage = "[options] <file>", typed = "", run = count.run }
  local ran, why = Flags.dispatch({ "--zz" }, 1, { count = alone }, "prog")
  assert(ran == nil and tostring(why) == "no such option: --zz; `prog help count` lists the options; usage: prog [options] <file>", why)
  local own_help: Flags.Command = { run = count.run }
  local answers, unsaid = Flags.dispatch({ "--zz" }, 1, { count = alone, help = own_help }, "prog")
  assert(answers == nil and tostring(unsaid) == "no such option: --zz; usage: prog [options] <file>", unsaid)
  -- A usage line that names some of the options does not show the rest.
  local two: Flags.Command = { usage = "[--quiet] <file>", run = count.run,
    spec = { ["--quiet"] = { about = "say less" }, ["--slowly"] = { about = "take care" } } }
  local part, partly = Flags.dispatch({ "count", "--zz" }, 1, { count = two }, "prog")
  assert(part == nil and tostring(partly) == "count: no such option: --zz" .. listing .. "; usage: prog count [--quiet] <file>", partly)
  local listed = assert(Flags.dispatch({ "help", "count" }, 1, { count = alone }, "prog"))
  assert(listed.help:find("--quiet", 1, true) ~= nil, listed.help)
  -- None is named where the help would list no option, or `--help` is the command's own.
  local none: {string: boolean | Flags.Option} = {}
  local aided: {string: boolean | Flags.Option} = { ["--help"] = { about = "aid" } }
  for _, options in ipairs({ none, aided }) do
    local own: Flags.Command = { spec = options, usage = "[options] <file>", run = count.run }
    local _, plain = Flags.dispatch({ "own", "--zz" }, 1, { own = own }, "prog")
    assert(tostring(plain) == "own: no such option: --zz; usage: prog own [options] <file>", plain)
  end
end

--- A hidden command runs, and its own help says so; no list of commands and no "did you mean" names it.
local function test_a_hidden_command_runs_and_is_listed_nowhere()
  local worker: Flags.Command = { about = "started by the program", hidden = true,
    run = function(_: Flags.Parsed): integer return 7 end }
  local commands: {string: Flags.Command} = {
    build = { about = "builds", run = function(_: Flags.Parsed): integer return 0 end },
    worker = worker,
    group = { about = "a group", subcommands = { worker = worker,
      list = { about = "lists", run = function(_: Flags.Parsed): integer return 0 end } } },
  }
  local ran = assert(Flags.dispatch({ "group", "worker" }, 1, commands, "prog"))
  assert(ran.code == 7, tostring(ran.code))
  assert(assert(Flags.dispatch({ "worker" }, 1, commands, "prog")).code == 7)
  local asked = assert(Flags.dispatch({ "worker", "--help" }, 1, commands, "prog"))
  assert(asked.help:find("started by the program", 1, true) ~= nil, asked.help)
  local whole = Flags.program_help("prog", commands)
  assert(whole:find("worker", 1, true) == nil and whole:find("build", 1, true) ~= nil, whole)
  local group = assert(Flags.dispatch({ "group", "--help" }, 1, commands, "prog"))
  assert(group.help:find("worker", 1, true) == nil and group.help:find("list", 1, true) ~= nil, group.help)
  local none: {string} = {}
  for _, line in ipairs({ { "wroker" }, { "group", "wroker" }, { "help", "wroker" }, none }) do
    local refused, why = Flags.dispatch(line, 1, commands, "prog")
    assert(refused == nil and tostring(why):gsub("wroker", ""):find("worker", 1, true) == nil, why)
  end
end

local function test_dispatch_refuses_a_command_with_no_run()
  local commands: {string:Flags.Command} = { told = { about = "described, not run" } }
  local refused, trouble = Flags.dispatch({ "told" }, 1, commands, "prog")
  assert(refused == nil and tostring(trouble) == "told: the command has no run", trouble)
  local helped = assert(Flags.dispatch({ "help", "told" }, 1, commands, "prog"))
  assert(helped.help:find("described, not run", 1, true) ~= nil, helped.help)
end

--- A command's subcommands each read the line with their own spec, refuse it with their own usage, and show
--- their own help; the command's help lists them.
local function test_dispatch_runs_a_subcommand_with_its_own_options()
  local ran: mut {string} = {}
  local commands: {string:Flags.Command} = {
    time = {
      about = "Times and dates.",
      subcommands = {
        add = {
          about = "Adds a duration.",
          usage = "[options] <time>",
          spec = { ["--days"] = { value = "n", about = "whole days" } },
          run = function(got: Flags.Parsed): integer
            local said = "add " .. (got.values["--days"] or "") .. " " .. table.concat(got.words, " ")
            ran[#ran + 1] = said
            return 5
          end,
        },
        now = {
          about = "The time now.",
          spec = { ["--utc"] = { about = "in UTC" } },
          run = function(_: Flags.Parsed): integer return 0 end,
        },
      },
    },
  }
  local added = assert(Flags.dispatch({ "time", "add", "--days", "2", "t" }, 1, commands, "prog"))
  assert(added.code == 5 and ran[1] == "add 2 t", ran[1])
  local refused, why = Flags.dispatch({ "time", "add", "--utc" }, 1, commands, "prog")
  assert(refused == nil and tostring(why):find("^time: add: ") ~= nil and tostring(why):find("usage: prog time add [options] <time>",
    1, true) ~= nil and tostring(why):find("now", 1, true) == nil, why)
  local none, none_why = Flags.dispatch({ "time" }, 1, commands, "prog")
  assert(none == nil and tostring(none_why) == "time: needs a command: add, now; usage: prog time <add|now> ...", none_why)
  local wrong, wrong_why = Flags.dispatch({ "time", "ad" }, 1, commands, "prog")
  assert(wrong == nil and tostring(wrong_why) == "time: no such command: ad; did you mean add?; usage: prog time <add|now> ...", wrong_why)
  for _, line in ipairs({ { "help", "time", "add" }, { "time", "add", "--help" }, { "time", "help", "add" } }) do
    local helped = assert(Flags.dispatch(line, 1, commands, "prog"))
    assert(helped.code == 0 and helped.help:find("^usage: prog time add %[options%] <time>") ~= nil and
        helped.help:find("--days", 1, true) ~= nil, helped.help)
  end
  local listed = assert(Flags.dispatch({ "time", "--help" }, 1, commands, "prog"))
  assert(listed.help:find("^usage: prog time <add|now> %.%.%.") ~= nil, listed.help)
  assert(listed.help:find("commands:\n  add [options] <time>  Adds a duration.\n  now [options]", 1, true) ~= nil,
    listed.help)
  local unknown, unknown_why = Flags.dispatch({ "help", "time", "later" }, 1, commands, "prog")
  assert(unknown == nil and tostring(unknown_why):find("^time: no such command: later") ~= nil, unknown_why)
  Test.raises(function()
    local _, _ = Flags.dispatch({ "x" }, 1, { x = { spec = {}, subcommands = assert(commands["time"]).subcommands } }, "prog")
  end)
  Test.raises(function()
    local _, _ = Flags.dispatch({ "x" }, 1, { x = { subcommands = {} } }, "prog")
  end)
  local extra, extra_why = Flags.dispatch({ "help", "time", "add", "more" }, 1, commands, "prog")
  assert(extra == nil and tostring(extra_why) == "time: help: one command at a time", extra_why)
  -- A subcommand typed as another word is listed, and run, by that word.
  local typed: {string:Flags.Command} = {
    cmd = { subcommands = { other = { typed = "oth", run = function(_: Flags.Parsed): integer
      return 4
    end } } },
  }
  local shown = assert(Flags.dispatch({ "cmd", "--help" }, 1, typed, "prog"))
  assert(shown.help:find("usage: prog cmd <oth> ...", 1, true) ~= nil and shown.help:find("other", 1, true) == nil,
    shown.help)
  assert(assert(Flags.dispatch({ "cmd", "oth" }, 1, typed, "prog")).code == 4)
end

local help_commands: {string:Flags.Command} = {
  build = {
    about = "Builds the target.",
    usage = "[options] <target>",
    spec = { ["-j"] = { value = "n", about = "run n at once" } },
    run = function(_: Flags.Parsed): integer error("help runs nothing") end,
  },
  clean = {
    run = function(_: Flags.Parsed): integer error("help runs nothing") end,
  },
}

local build_help = table.concat({
  "usage: prog build [options] <target>",
  "",
  "Builds the target.",
  "",
  "options:",
  "  -j <n>  run n at once",
}, "\n")

local function test_dispatch_answers_help_rather_than_running()
  local program_help = table.concat({
    "usage: prog <command> [options]",
    "",
    "commands:",
    "  build  Builds the target.",
    "  clean",
    "",
    "Run `prog <command> --help` for a command's options.",
  }, "\n")
  local asks: {{string}} = {
    { "--help" },
    { "-h", "build" },
    { "help" },
  }
  for _, argv in ipairs(asks) do
    local done, why = Flags.dispatch(argv, 1, help_commands, "prog")
    assert(done ~= nil and done.code == 0 and done.help == program_help, why)
  end
  for _, argv in ipairs({
      { "help", "build" }, { "build", "--help" }, { "build", "-j", "2", "-h" },
      { "build", "--nope", "--help" },
  }) do
    local done = assert(Flags.dispatch(argv, 1, help_commands, "prog"))
    assert(done.code == 0 and done.help == build_help, done.help)
  end
  local clean = assert(Flags.dispatch({ "clean", "-h" }, 1, help_commands, "prog"))
  assert(clean.help == "usage: prog clean", clean.help)
  local unknown, why = Flags.dispatch({ "help", "bulid" }, 1, help_commands, "prog")
  assert(unknown == nil and tostring(why) == "no such command: bulid; did you mean build?", why)
  local missing, why_missing = Flags.dispatch({}, 1, help_commands, "prog")
  assert(missing == nil and tostring(why_missing) == "needs a command: build, clean", why_missing)
end

local function test_help_after_a_double_dash_or_named_by_the_spec_is_not_help()
  local seen: mut {string} = {}
  local commands: {string:Flags.Command} = {
    grep = {
      spec = { ["-h"] = false },
      run = function(got: Flags.Parsed): integer
        table.insert(seen, tostring(got.set["-h"]) .. " " .. table.concat(got.words, " "))
        return 0
      end,
    },
    help = {
      run = function(got: Flags.Parsed): integer
        table.insert(seen, "own help " .. tostring(#got.words))
        return 0
      end,
    },
  }
  assert(assert(Flags.dispatch({ "grep", "-h", "x" }, 1, commands, "prog")).help == "")
  assert(assert(Flags.dispatch({ "grep", "--", "--help" }, 1, commands, "prog")).help == "")
  assert(assert(Flags.dispatch({ "help" }, 1, commands, "prog")).help == "")
  assert(seen[1] == "true x" and seen[2] == "nil --help" and seen[3] == "own help 0",
    table.concat(seen, "|"))
end

local function test_a_one_dash_option_named_whole_takes_a_value_after_equals()
  local whole: {string:boolean | Flags.Option} = { ["-std"] = true, ["-é"] = true, ["-n"] = true }
  local got = assert(Flags.parse({ "-std=-x", "-é=c99", "-std", "c11" }, 1, whole))
  local std = got.all["-std"]
  assert(std ~= nil and std[1] == "-x" and std[2] == "c11" and got.values["-é"] == "c99")
  local _, why = Flags.parse({ "-std", "-x" }, 1, whole)
  assert(tostring(why) == "-std needs a value, not -x; give one that begins with \"-\" as -std=-x", why)
  -- One letter is a cluster, as getopt reads it: the "=" is the value's.
  assert(assert(Flags.parse({ "-n=3" }, 1, whole)).values["-n"] == "=3")
end

local function test_a_described_value_needs_a_name()
  Test.raises(function() local _, _ = Flags.parse({}, 1, { ["-o"] = { value = "" } }) end)
end

local function test_help_aligns_by_characters_not_bytes()
  local described: {string:boolean | Flags.Option} = {
    ["-é"] = { value = "n", about = "accented" },
    ["--long"] = { about = "plain" },
  }
  assert(Flags.help({ spec = described }, "t") == table.concat({
    "usage: t [options]", "", "options:", "  --long  plain", "  -é <n>  accented",
  }, "\n"), Flags.help({ spec = described }, "t"))
  local commands: {string:Flags.Command} = {
    ["héllo"] = { about = "Greets.", run = function(_: Flags.Parsed): integer return 0 end },
    build = { about = "Builds.", run = function(_: Flags.Parsed): integer return 0 end },
  }
  local done = assert(Flags.dispatch({ "--help" }, 1, commands, "p"))
  assert(done.help == table.concat({
    "usage: p <command>", "", "commands:", "  build  Builds.", "  héllo  Greets.",
  }, "\n"), done.help)
end

local function test_help_of_help_and_help_of_too_much()
  local done = assert(Flags.dispatch({ "help", "--help" }, 1, help_commands, "prog"))
  assert(done.help:sub(1, 30) == "usage: prog <command> [options", done.help)
  local refused, why = Flags.dispatch({ "help", "build", "extra" }, 1, help_commands, "prog")
  assert(refused == nil and tostring(why) == "help: one command at a time", why)
  -- "-h" where a value would go is still help: parse would refuse it.
  local asked = assert(Flags.dispatch({ "build", "-j", "-h" }, 1, help_commands, "prog"))
  assert(asked.help == build_help, asked.help)
end

local function test_the_program_is_named_by_its_own_argument_not_read_from_argv()
  for _, name in ipairs({ "C:\\x\\prog.exe", "dir/", "p" }) do
    -- A typed array has no slot 0 to plant a name in (`table.move` into 0 is refused): internal/build/flags_argv_tool_test.tl
    -- shows, in a program run as a script is, that the path in slot 0 is not the name.
    local line: {string} = { "--help" }
    local done = assert(Flags.dispatch(line, 1, help_commands, name))
    assert(done.help:sub(1, 7 + #name) == "usage: " .. name, done.help)
    local one = assert(Flags.dispatch({ "build", "-h" }, 1, help_commands, name))
    assert(one.help:sub(1, 13 + #name) == "usage: " .. name .. " build", one.help)
  end
end

local function test_options_lists_them_as_help_does()
  local described: {string:boolean | Flags.Option} = {
    ["--out"] = { value = "path", about = "where to write" },
    ["-q"] = { about = "say less" },
  }
  assert(Flags.options(described) == "  --out <path>  where to write\n  -q            say less",
    Flags.options(described))
  assert(Flags.options({}) == "")
end

local required_spec: {string:boolean | Flags.Option} = {
  ["--out"] = { value = "path", about = "where to write", required = true },
  ["--jobs"] = { value = "n" },
  ["--force"] = { required = true },
}

local function test_parse_refuses_a_missing_required_option_by_name()
  local got, why = Flags.parse({ "x", "--force" }, 2, required_spec)
  assert(got == nil and tostring(why) == "--out is required", why)
  got, why = Flags.parse({ "x", "--out", "a" }, 2, required_spec)
  assert(got == nil and tostring(why) == "--force is required", why)
  got, why = Flags.parse({ "x", "--out=a", "--force", "w" }, 2, required_spec)
  assert(got ~= nil and got.values["--out"] == "a" and got.set["--force"] == true, why)
  -- Another refusal comes first: a bad line is not reported as a missing option.
  got, why = Flags.parse({ "x", "--nope" }, 2, required_spec)
  assert(got == nil and tostring(why) == "no such option: --nope", why)
end

local function test_an_empty_value_counts_as_given()
  local got, why = Flags.parse({ "x", "--out=", "--force" }, 2, required_spec)
  assert(got ~= nil and got.values["--out"] == "", why)
  got, why = Flags.parse({ "x", "--out", "", "--force" }, 2, required_spec)
  assert(got ~= nil and got.values["--out"] == "", why)
end

local function test_a_required_option_given_in_a_cluster_is_given()
  local clustered: {string:boolean | Flags.Option} = {
    ["-v"] = { required = true },
    ["-n"] = { value = "n", required = true },
  }
  local got, why = Flags.parse({ "-vn3" }, 1, clustered)
  assert(got ~= nil and got.values["-n"] == "3" and got.set["-v"] == true, why)
end

local function test_dispatch_refuses_a_missing_required_option_with_usage()
  local ran = false
  local commands: {string:Flags.Command} = {
    put = {
      usage = "[options] <file>",
      spec = required_spec,
      run = function(_: Flags.Parsed): integer
        ran = true
        return 0
      end,
    },
  }
  local refused, why = Flags.dispatch({ "put", "--force", "a" }, 1, commands, "prog")
  assert(refused == nil and tostring(why) == "put: --out is required; usage: prog put [options] <file>", why)
  assert(not ran)
  -- Help is returned before the line is parsed, so it needs no required option.
  local helped = assert(Flags.dispatch({ "put", "--help" }, 1, commands, "prog"))
  assert(helped.code == 0 and helped.help ~= "" and not ran)
  local done = assert(Flags.dispatch({ "put", "--out", "o", "--force" }, 1, commands, "prog"))
  assert(done.code == 0 and ran)
end

local function test_help_marks_a_required_option()
  local help = Flags.help({ spec = required_spec }, "prog put")
  assert(help == table.concat({
    "usage: prog put [options]",
    "",
    "options:",
    "  --force       (required)",
    "  --jobs <n>",
    "  --out <path>  where to write (required)",
  }, "\n"), help)
end

local function test_nearest_finds_a_swap_an_edit_and_a_prefix()
  local commands = { "build", "built", "clean", "report", "status" }
  local function near(word: string): string
    return table.concat(Flags.nearest(word, commands), " ")
  end
  -- Two adjacent letters swapped count one, as one letter dropped,
  -- added or replaced does.
  assert(near("biuld") == "build", near("biuld"))
  assert(near("rport") == "report", near("rport"))
  assert(near("cleann") == "clean", near("cleann"))
  assert(near("statis") == "status", near("statis"))
  -- A word that begins a name finds it at any length.
  assert(near("rep") == "report", near("rep"))
  assert(near("s") == "status", near("s"))
  assert(near("") == "", near(""))
end

local function test_nearest_names_nothing_far_off()
  local commands = { "build", "clean", "mv", "report" }
  local function near(word: string): string
    return table.concat(Flags.nearest(word, commands), " ")
  end
  -- Under three letters no edit is near: one is half the word.
  assert(near("rm") == "", near("rm"))
  assert(near("nv") == "", near("nv"))
  -- Two edits are out of reach of a word under eight letters.
  assert(near("biulx") == "", near("biulx"))
  assert(near("import") == "", near("import"))
  assert(near("xyzzy") == "", near("xyzzy"))
  -- Dashes do not lengthen a word: "--mv" is two letters.
  assert(table.concat(Flags.nearest("--nv", { "--mv" }), " ") == "")
  -- Nor do a character's bytes: "né" is two letters.
  assert(table.concat(Flags.nearest("né", { "né!", "n" }), " ") == "né!")
end

local function test_nearest_reaches_further_for_a_longer_word()
  local function near(word: string, name: string): boolean
    return Flags.nearest(word, { name })[1] == name
  end
  assert(near("--dry-rnu", "--dry-run"))
  assert(not near("--dyr-rnu", "--dry-run"))
  assert(near("--no-colour", "--no-color"))
  -- Eight letters reach two edits, twelve reach three.
  assert(near("checkuot-al", "checkout-all") and not near("chekcuot-al", "checkout-all"))
  assert(near("chekcuot-alll", "checkout-all"))
  assert(near("--no-vreify-singatuers", "--no-verify-signatures"))
  assert(not near("--on-vreify-singatuers", "--no-verify-signatures"))
end

local function test_nearest_orders_the_same_name_a_prefix_then_distance_and_stops_at_three()
  local names = { "stats", "stat", "start", "status", "state", "stat" }
  -- "stat" itself, then what it begins, shortest first, then by name;
  -- "start", one edit away, is fourth and left out.
  assert(table.concat(Flags.nearest("stat", names), " ") == "stat state stats")
  assert(table.concat(Flags.nearest("stta", names), " ") == "stat")
  -- One edit each: shorter first, then by name.
  assert(table.concat(Flags.nearest("stats", { "start", "status", "state", "stat" }), " ") == "stat state status")
end

local function test_a_refusal_names_what_was_probably_meant()
  local described: {string:boolean} = { ["--check"] = false, ["--jobs"] = true, ["--jobserver"] = true,
    ["-v"] = false, ["-verbose"] = false }
  local cases: {Refusal} = {
    { word = "--chek", why = "no such option: --chek; did you mean --check?" },
    { word = "--chek=1", why = "no such option: --chek; did you mean --check?" },
    { word = "--job", why = "no such option: --job; did you mean one of --jobs, --jobserver?" },
    { word = "-jobs", why = "no such option: -jobs; did you mean --jobs?" },
    -- A cluster's letter at fault, and the option the whole word is near.
    { word = "-verbos", why = "no such option: -e in -verbos; did you mean -verbose?" },
    { word = "--nope", why = "no such option: --nope" },
    { word = "-x", why = "no such option: -x" },
  }
  for _, case in ipairs(cases) do
    local got, why = Flags.parse({ "fix", case.word }, 2, described)
    assert(got == nil and tostring(why) == case.why, why)
  end
  -- A spec that names no "--help" has none to mean.
  local _, unhelped = Flags.parse({ "--hlep" }, 1, described)
  assert(tostring(unhelped) == "no such option: --hlep", unhelped)
  local commands: {string:Flags.Command} = {
    build = { spec = { ["--jobs"] = true }, usage = "[options] <target>" },
    clean = {},
  }
  local lines: {Dispatch} = {
    { line = { "biuld" }, why = "no such command: biuld; did you mean build?" },
    { line = { "help", "claen" }, why = "no such command: claen; did you mean clean?" },
    { line = { "deploy" }, why = "no such command: deploy" },
    -- What dispatch handles itself is named as a command's own is.
    { line = { "hlep" }, why = "no such command: hlep; did you mean help?" },
    { line = { "clean", "--hlep" }, why = "clean: no such option: --hlep; did you mean --help?; usage: prog clean" },
    { line = { "build", "--jbos", "2" },
      why = "build: no such option: --jbos; did you mean --jobs?; usage: prog build [options] <target>" },
    { line = { "clean", "--jobs" }, why = "clean: no such option: --jobs; usage: prog clean" },
  }
  for _, case in ipairs(lines) do
    local ran, why = Flags.dispatch(case.line, 1, commands, "prog")
    assert(ran == nil and tostring(why) == case.why, why)
  end
end

local paged: {string:Flags.Command} = {
  count = {
    about = "Counts the lines of each file.",
    usage = "[options] <file>...",
    spec = { ["-v"] = { about = "say more" } },
    examples = {
      { line = "notes.txt", about = "the lines of one file" },
      { line = "-v src/héllo.tl", about = "each file's count, then the total" },
      { line = "", about = "" },
    },
    see = { "words", "top" },
    group = "Counting",
  },
  words = { about = "Counts the words of each file.", group = "Counting" },
  top = { about = "Lists the most frequent words.", group = "Reports", see = { "words" } },
  version = { about = "Says which build this is." },
}

local function test_help_shows_examples_then_see_also()
  local help = Flags.help(assert(paged["count"]), "prog count")
  assert(help == table.concat({
    "usage: prog count [options] <file>...",
    "",
    "Counts the lines of each file.",
    "",
    "options:",
    "  -v  say more",
    "",
    "examples:",
    "  prog count notes.txt        the lines of one file",
    "  prog count -v src/héllo.tl  each file's count, then the total",
    "  prog count",
    "",
    "see also: words, top",
  }, "\n"), help)
  -- What dispatch returns for the command is the same page.
  local asked = assert(Flags.dispatch({ "help", "count" }, 1, paged, "prog"))
  assert(asked.help == help, asked.help)
  local dashed = assert(Flags.dispatch({ "count", "--help" }, 1, paged, "prog"))
  assert(dashed.help == help, dashed.help)
  -- A command with only a see-also has no examples section.
  assert(Flags.help(assert(paged["top"]), "prog top") == table.concat({
    "usage: prog top", "", "Lists the most frequent words.", "", "see also: words",
  }, "\n"))
  local empty: Flags.Command = { about = "Builds.", examples = {}, see = {}, group = "" }
  assert(Flags.help(empty, "p build") == "usage: p build\n\nBuilds.")
end

local function test_the_index_lists_each_group_by_title_and_the_rest_last()
  local index = assert(Flags.dispatch({ "--help" }, 1, paged, "prog")).help
  assert(index == table.concat({
    "usage: prog <command> [options]",
    "",
    "Counting:",
    "  count    Counts the lines of each file.",
    "  words    Counts the words of each file.",
    "",
    "Reports:",
    "  top      Lists the most frequent words.",
    "",
    "other commands:",
    "  version  Says which build this is.",
    "",
    "Run `prog <command> --help` for a command's options.",
  }, "\n"), index)
  -- Every command in a group leaves no "other commands:", and an empty
  -- group is none.
  local grouped: {string:Flags.Command} = {
    a = { about = "First.", group = "Zed" },
    b = { about = "Second.", group = "Alpha" },
  }
  assert(assert(Flags.dispatch({ "help" }, 1, grouped, "p")).help ==
      "usage: p <command>\n\nAlpha:\n  b  Second.\n\nZed:\n  a  First.")
  local bare: {string:Flags.Command} = { a = { about = "First.", group = "" }, b = {} }
  assert(assert(Flags.dispatch({ "help" }, 1, bare, "p")).help ==
      "usage: p <command>\n\ncommands:\n  a  First.\n  b")
end

local function test_dispatch_raises_for_a_see_that_names_no_other_command()
  local ran = 0
  local function run(_: Flags.Parsed): integer
    ran = ran + 1
    return 0
  end
  local missing: {string:Flags.Command} = { build = { run = run, see = { "bulid" } }, clean = { run = run } }
  local itself: {string:Flags.Command} = { build = { run = run, see = { "build" } }, clean = { run = run } }
  -- Whatever the line asks: the mistake is the program's, not the line's.
  local lines: {{string}} = { { "clean" }, { "--help" }, { "nope" }, {} }
  for _, line in ipairs(lines) do
    Test.raises(function() local _, _ = Flags.dispatch(line, 1, missing, "prog") end, "build's see names no other command: bulid")
    Test.raises(function() local _, _ = Flags.dispatch(line, 1, itself, "prog") end, "build's see names no other command: build")
  end
  assert(ran == 0)
  -- Of two mistaken commands the first by name is named, and "help",
  -- which dispatch handles itself, is a command to see.
  local both: {string:Flags.Command} = { b = { see = { "x" } }, a = { see = { "y" } }, c = {} }
  Test.raises(function() local _, _ = Flags.dispatch({ "c" }, 1, both, "prog") end, "a's see names no other command: y")
  local helped: {string:Flags.Command} = { build = { run = run, see = { "help" } } }
  assert(assert(Flags.dispatch({ "build" }, 1, helped, "prog")).code == 0 and ran == 1)
  assert(assert(Flags.dispatch({ "build", "-h" }, 1, helped, "prog")).help == "usage: prog build\n\nsee also: help")
end

--- The sections of a program's help come in the order the program gives their titles, a title it does not give
--- after them by name, and the help of a program that says where its documentation is says how to search it.
local function test_the_programs_help_orders_its_sections_as_told()
  local commands: {string:Flags.Command} = {
    add = { about = "adds", group = "Writing" },
    list = { about = "lists", group = "Reading" },
    audit = { about = "audits", group = "Checks" },
    zap = { about = "zaps", group = "Aftermath" },
  }
  local ran = assert(Flags.dispatch({ "--help" }, 1, commands, "prog", { groups = { "Writing", "Reading" } }))
  local last = 0
  for _, title in ipairs({ "Writing", "Reading", "Aftermath", "Checks" }) do
    local at = assert(ran.help:find("\n" .. title .. ":\n", 1, true), title .. ": " .. ran.help)
    assert(at > last, title .. " is out of its place: " .. ran.help)
    last = at
  end
  local closing = "\nRun `prog docs <words>` to search the documentation, `prog docs` to list it."
  assert(ran.help:sub(-#closing) == closing, ran.help)
  -- A program that says nothing of its documentation has the titles by name, no `docs`, and the help it had.
  local plain = assert(Flags.dispatch({ "--help" }, 1, commands, "prog"))
  assert(assert(plain.help:find("\nAftermath:\n", 1, true)) < assert(plain.help:find("\nWriting:\n", 1, true)))
  assert(not plain.help:find("docs", 1, true), plain.help)
  local ran_docs, why = Flags.dispatch({ "docs" }, 1, commands, "prog")
  assert(ran_docs == nil and tostring(why) == "no such command: docs", why)
end

--- A program with a command of its own named `docs` runs it, whatever it says of its documentation.
local function test_a_command_named_docs_is_the_programs_own()
  local commands: {string:Flags.Command} = {
    docs = { about = "opens the manual", run = function(_: Flags.Parsed): integer return 7 end },
  }
  local ran = assert(Flags.dispatch({ "docs", "x" }, 1, commands, "prog", { groups = {} }))
  assert(ran.code == 7 and ran.help == "")
  local help = assert(Flags.dispatch({ "help" }, 1, commands, "prog", { groups = {} }))
  assert(not help.help:find("search the documentation", 1, true), help.help)
end

--- A word that begins with "-" and a digit is a word, not an option: a negative number needs no "--" before
--- it. Where the spec names an option that begins with a digit, such a word is an option as before.
local function test_a_negative_number_is_a_word_unless_the_spec_names_a_digit_option()
  local got = assert(Flags.parse({ "-5", "--jobs", "2", "-0.5", "-90m" }, 1, { ["--jobs"] = true }))
  assert(table.concat(got.words, " ") == "-5 -0.5 -90m" and got.values["--jobs"] == "2", table.concat(got.words, " "))
  local numbered = assert(Flags.parse({ "-1", "x" }, 1, { ["-1"] = false }))
  assert(numbered.set["-1"] == true and table.concat(numbered.words, " ") == "x")
  local refused, why = Flags.parse({ "-5" }, 1, { ["-1"] = false })
  assert(refused == nil and tostring(why):find("no such option: -5", 1, true) == 1, why)
  -- A letter after the dash is an option still.
  local lettered, lettered_why = Flags.parse({ "-x5" }, 1, {})
  assert(lettered == nil and tostring(lettered_why):find("no such option: -x5", 1, true) == 1, lettered_why)
end

--- A program whose commands are not all typed by a name: one by an option's spelling, one by no word at all,
--- which a first word that names no other runs, and which keeps its words for itself.
local function odd_commands(seen: mut {string}): mut {string:Flags.Command}
  return {
    version = { about = "says which", typed = "--version", run = function(_: Flags.Parsed): integer
      seen[#seen + 1] = "version"
      return 0
    end },
    run = {
      about = "runs a file", typed = "", usage = "<file> [args...]", spec = { ["--quiet"] = false },
      rest = function(argv: {string}, from: integer): integer?
        for slot = from, #argv do
          local word = argv[slot]
          if word ~= nil and word:sub(1, 1) ~= "-" then return slot end
        end
        return nil
      end,
      run = function(got: Flags.Parsed): integer
        local said = "run " .. table.concat(got.rest or {}, " ") .. (if got.set["--quiet"] == true then " quietly" else "" end)
        seen[#seen + 1] = said
        return 3
      end,
    },
    check = { about = "checks", spec = { ["--all"] = false }, run = function(got: Flags.Parsed): integer
      local said = "check " .. table.concat(got.words, " ") .. "/" .. tostring(#(got.rest or {}))
      seen[#seen + 1] = said
      return 0
    end },
  }
end

--- A command is run by the word it says it is typed as, and not by its name; the command typed by no word runs
--- for a first word that names none, with the words it keeps unread by its spec.
local function test_a_command_runs_by_its_spelling_or_by_no_word()
  local seen: mut {string} = {}
  local commands = odd_commands(seen)
  assert(assert(Flags.dispatch({ "--version" }, 1, commands, "prog")).code == 0)
  assert(assert(Flags.dispatch({ "check", "--all", "x" }, 1, commands, "prog")).code == 0)
  -- The file's own options are not the command's: `--all` after the file is kept, where the spec has none.
  assert(assert(Flags.dispatch({ "f.tl", "--all", "-5" }, 1, commands, "prog")).code == 3)
  assert(assert(Flags.dispatch({ "--quiet", "f.tl", "--quiet" }, 1, commands, "prog")).code == 3)
  assert(table.concat(seen, "; ") == "version; check x/0; run f.tl --all -5; run f.tl --quiet quietly",
    table.concat(seen, "; "))
  -- A command typed another way is not run by its name: `version` is a file to run here.
  assert(assert(Flags.dispatch({ "version" }, 1, commands, "prog")).code == 3 and seen[#seen] == "run version")
  -- Its help calls it as it is typed, and an option before the file that it lacks is refused with that usage.
  local help = assert(Flags.dispatch({ "f.tl", "--help" }, 1, commands, "prog"))
  assert(help.help == "", "the file's own --help was read as the command's")
  local asked = assert(Flags.dispatch({ "--help", "f.tl" }, 1, commands, "prog"))
  assert(asked.help:find("usage: prog <command>", 1, true) == 1, asked.help)
  local refused, why = Flags.dispatch({ "--loud", "f.tl" }, 1, commands, "prog")
  -- The line never named `run`, so its refusal does not either.
  assert(refused == nil and tostring(why) == "no such option: --loud; `prog help run` lists the options; usage: prog <file> [args...]", why)
  assert(assert(Flags.dispatch({ "help", "version" }, 1, commands, "prog")).help:find("usage: prog --version", 1, true) == 1)
end

--- An option that moved is refused with where it went, offered to no mistyped name, and left out of help.
local function test_a_moved_option_says_where_it_went()
  local moved_spec: {string:boolean | Flags.Option} = {
    ["--read"] = { moved = "`prog read` reads one back" }, ["-v"] = { about = "say more" },
  }
  local refused, why = Flags.parse({ "prog", "--read" }, 2, moved_spec)
  assert(refused == nil and tostring(why) == "no such option: --read; `prog read` reads one back", why)
  local _, near = Flags.parse({ "prog", "--rea" }, 2, moved_spec)
  assert(tostring(near):find("--read", 1, true) == nil, near)
  local command: Flags.Command = { spec = moved_spec, run = function(_: Flags.Parsed): integer
    return 0
  end }
  assert(Flags.help(command, "prog"):find("--read", 1, true) == nil)
end

--- Flags.usage is help's first line: the name, then the usage, or the name alone.
local function test_usage_is_the_first_line_of_help()
  local command: Flags.Command = { usage = "[options] <file>", spec = { ["-v"] = { about = "say more" } },
    run = function(_: Flags.Parsed): integer return 0 end }
  assert(Flags.usage(command, "prog count") == "usage: prog count [options] <file>")
  assert(Flags.help(command, "prog count"):find(Flags.usage(command, "prog count") .. "\n", 1, true) == 1)
  assert(Flags.usage({ run = function(_: Flags.Parsed): integer return 0 end }, "prog") == "usage: prog")
end

--- A command whose subcommand typed by no word runs for a line that names none shows that subcommand's options
--- as its own: `prog fetch [options] <url>` takes them.
local function test_help_shows_the_options_of_a_subcommand_typed_by_no_word()
  local command: Flags.Command = {
    about = "gets a URL",
    usage = "[head] <url>",
    subcommands = {
      get = { typed = "", about = "the body", spec = { ["-o"] = { value = "file", about = "write it here" } } },
      head = { about = "the headers", spec = { ["--json"] = { about = "as JSON" } } },
    },
  }
  local help = Flags.help(command, "prog fetch")
  assert(help:find("\noptions:\n  %-o <file> +write it here\n") ~= nil, help)
  assert(help:find("--json", 1, true) == nil and help:find("\n  head ", 1, true) ~= nil, help)
end

--- A line of no words runs the command typed by no word, as a first word that names no command does.
local function test_an_empty_line_runs_the_command_typed_by_no_word()
  local ran_as = ""
  local commands: {string:Flags.Command} = {
    get = { typed = "", run = function(_: Flags.Parsed): integer
      ran_as = "get"
      return 0
    end },
    head = { run = function(_: Flags.Parsed): integer
      ran_as = "head"
      return 0
    end },
  }
  local ran, why = Flags.dispatch({}, 1, commands, "prog")
  assert(ran ~= nil and ran.code == 0 and ran_as == "get", why)
end

--- An empty word names no command: it is the first word of the command typed by no word, as a file named "" is.
local function test_an_empty_word_is_a_word_of_the_command_typed_by_no_word()
  local words: {string} = {}
  local commands: {string:Flags.Command} = {
    get = { typed = "", run = function(line: Flags.Parsed): integer
      words = line.words
      return 0
    end },
  }
  local ran, why = Flags.dispatch({ "" }, 1, commands, "prog")
  assert(ran ~= nil and ran.code == 0 and #words == 1 and words[1] == "", why)
end

--- Without a command typed by no word, an empty word is refused as one that names no command, and the
--- refusal says it was empty.
local function test_an_empty_word_names_no_command()
  local commands: {string:Flags.Command} = {
    time = { subcommands = { add = { run = function(_: Flags.Parsed): integer return 0 end } } },
  }
  local ran, why = Flags.dispatch({ "time", "" }, 1, commands, "prog")
  assert(ran == nil and tostring(why) == "time: no such command: an empty word names none; usage: prog time <add> ...", why)
  local top, top_why = Flags.dispatch({ "" }, 1, commands, "prog")
  assert(top == nil and tostring(top_why) == "no such command: an empty word names none", top_why)
end

--- A refusal by a subcommand typed by no word ends with its usage line alone, not the command's after it.
local function test_a_refusal_by_the_subcommand_typed_by_no_word_ends_with_one_usage()
  local command: Flags.Command = {
    usage = "[head] <url>",
    subcommands = {
      get = { typed = "", usage = "<url>", run = function(_: Flags.Parsed): integer return 0 end },
      head = { run = function(_: Flags.Parsed): integer return 0 end },
    },
  }
  local ran, why = Flags.dispatch({ "fetch", "--bogus" }, 1, { fetch = command }, "prog")
  assert(ran == nil and tostring(why) == "fetch: no such option: --bogus; usage: prog fetch <url>", why)
  -- A subcommand held under "" but typed by its name is no fallback: a word that names nothing gets the usage.
  local keyed: Flags.Command = {
    usage = "<add> ...",
    subcommands = {
      [""] = { run = function(_: Flags.Parsed): integer return 0 end },
      add = { run = function(_: Flags.Parsed): integer return 0 end },
    },
  }
  local bogus, bogus_why = Flags.dispatch({ "tool", "bogus" }, 1, { tool = keyed }, "prog")
  assert(bogus == nil and tostring(bogus_why):find("^tool: no such command: bogus.*; usage: prog tool ") ~= nil, bogus_why)
end

--- Without a command typed by no word, a first word that names none is refused, and a mistyped spelling is
--- named.
local function test_a_spelling_is_among_the_names_a_mistyped_command_meant()
  local commands = odd_commands({})
  commands["run"] = nil
  local refused, why = Flags.dispatch({ "--versoin" }, 1, commands, "prog")
  assert(refused == nil and tostring(why) == "no such command: --versoin; did you mean --version?", why)
end

--- Two commands typed alike are the caller's mistake, met by its first run.
local function test_two_commands_typed_alike_raise()
  local commands: {string:Flags.Command} = {
    a = { typed = "go", run = function(_: Flags.Parsed): integer return 0 end },
    go = { run = function(_: Flags.Parsed): integer return 0 end },
  }
  local ok, raised = pcall(Flags.dispatch, { "go" }, 1, commands, "prog")
  assert(not ok and tostring(raised):find("a and go are typed alike: go", 1, true) ~= nil, tostring(raised))
end

--- The program's help lists each command as it is typed, in the order given, between the text given to open
--- and to close it.
local function test_the_programs_help_lists_usages_in_order_between_its_own_words()
  local commands = odd_commands({})
  local ran = assert(Flags.dispatch({ "help" }, 1, commands, "prog",
    { usages = true, order = { "run", "version" }, before = "prog -- a program", after = "More: prog help <command>" }))
  assert(ran.help == table.concat({
    "prog -- a program",
    "",
    "commands:",
    "  prog <file> [args...]  runs a file",
    "  prog --version         says which",
    "  prog check [options]   checks",
    "",
    "More: prog help <command>",
  }, "\n"), ran.help)
end

--- A command is asked about by the word that runs it or by its name, a program with none given names the words
--- that run its commands, and a word that begins with a dash and a digit may be an option's value.
local function test_help_and_refusals_name_commands_as_they_are_typed()
  local commands = odd_commands({})
  local by_word = assert(Flags.dispatch({ "help", "--version" }, 1, commands, "prog"))
  assert(by_word.help == assert(Flags.dispatch({ "help", "version" }, 1, commands, "prog")).help and
      by_word.help:find("usage: prog --version", 1, true) == 1, by_word.help)
  commands["run"] = nil
  local none, why = Flags.dispatch({}, 1, commands, "prog")
  assert(none == nil and tostring(why) == "needs a command: --version, check", why)
  local missed, missed_why = Flags.dispatch({ "help", "--versoin" }, 1, commands, "prog")
  assert(missed == nil and tostring(missed_why) == "no such command: --versoin; did you mean --version?", missed_why)
  local listed = assert(Flags.dispatch({ "help" }, 1, commands, "prog")).help
  assert(listed:find("\n  --version  says which", 1, true) ~= nil, listed)
  local valued = assert(Flags.parse({ "--zone", "-90m", "x" }, 1, { ["--zone"] = true }))
  assert(valued.values["--zone"] == "-90m" and valued.words[1] == "x")
end

--- A command typed as a word that asks for help, and one whose own words begin before its first, are the
--- caller's mistakes.
local function test_a_command_typed_as_help_or_keeping_words_before_its_own_raises()
  local run = function(_: Flags.Parsed): integer return 0 end
  local typed_help: {string:Flags.Command} = { a = { typed = "--help", run = run } }
  local ok, raised = pcall(Flags.dispatch, { "a" }, 1, typed_help, "prog")
  assert(not ok and tostring(raised):find("a is typed as --help, which asks for help", 1, true) ~= nil, tostring(raised))
  local early: {string:Flags.Command} = {
    b = { run = run, rest = function(_: {string}, _: integer): integer? return 1 end },
  }
  local fine, said = pcall(Flags.dispatch, { "b", "x" }, 1, early, "prog")
  assert(not fine and tostring(said):find("b's rest begins at slot 1, before its first word", 1, true) ~= nil, tostring(said))
end

local wide: Flags.Command = {
  about = "Counts the lines of each file.",
  usage = "[options] <file>...",
  examples = {
    { line = "notes.txt", about = "the lines of one file" },
    { line = "--jobs 8 --exclude 'output/**' src/*.tl", about = "each file's count, eight at once, leaving out the generated files" },
  },
}

local function test_help_puts_what_an_example_does_under_a_head_too_wide_for_the_width()
  local help = Flags.help(wide, "prog count")
  assert(help == table.concat({
    "usage: prog count [options] <file>...",
    "",
    "Counts the lines of each file.",
    "",
    "examples:",
    "  prog count notes.txt  the lines of one file",
    "  prog count --jobs 8 --exclude 'output/**' src/*.tl",
    "                        each file's count, eight at once, leaving out the",
    "                        generated files",
  }, "\n"), help)
  for line in help:gmatch("[^\n]+") do
    assert(#line <= 80, line)
  end
  -- Wide enough for every line, the examples share the widest head's column.
  local roomy = Flags.help(wide, "prog count", 200)
  assert(roomy:find("\n  prog count notes.txt" .. string.rep(" ", 32) .. "the lines of one file\n", 1, true), roomy)
  -- Narrower, what a row does wraps in its column, and where no row fits
  -- beside its head, every one goes under its head.
  assert(Flags.help(wide, "prog count", 30):match("examples:\n(.*)$") == table.concat({
    "  prog count notes.txt",
    "    the lines of one file",
    "  prog count --jobs 8 --exclude 'output/**' src/*.tl",
    "    each file's count, eight",
    "    at once, leaving out the",
    "    generated files",
  }, "\n"))
end

local function test_help_wraps_an_option_past_the_width()
  local described_wide: {string:boolean | Flags.Option} = {
    ["--exclude"] = { value = "glob", about = "leave out the files the glob matches; may be given more than once" },
    ["-v"] = { about = "say more" },
  }
  local help = Flags.help({ spec = described_wide }, "prog", 50)
  assert(help == table.concat({
    "usage: prog [options]",
    "",
    "options:",
    "  --exclude <glob>",
    "      leave out the files the glob matches; may be",
    "      given more than once",
    "  -v  say more",
  }, "\n"), help)
  -- With no width, options are listed in one
  -- column, unwrapped, as Flags.options lists them.
  assert(Flags.help({ spec = described_wide }, "prog") == "usage: prog [options]\n\noptions:\n" ..
      Flags.options(described_wide))
  assert(Flags.options(described_wide) == "  --exclude <glob>  leave out the files the glob matches; may be given more than once\n" ..
      "  -v                say more")
end

local function test_program_help_takes_a_group_order_an_opening_topics_and_an_ending()
  local program: Flags.Documented = {
    before = "usage: prog <command> [options]\n\nCounts what files hold.",
    groups = { "Reports", "Counting" },
    topics = { globs = { about = "How a file is named by a pattern.", text = "A glob names files.", see = { "count" } } },
    after = "`prog help <command or topic>` says more.",
  }
  local index = Flags.program_help("prog", paged, program)
  assert(index == table.concat({
    "usage: prog <command> [options]",
    "",
    "Counts what files hold.",
    "",
    "Reports:",
    "  top      Lists the most frequent words.",
    "",
    "Counting:",
    "  count    Counts the lines of each file.",
    "  words    Counts the words of each file.",
    "",
    "other commands:",
    "  version  Says which build this is.",
    "",
    "topics:",
    "  globs    How a file is named by a pattern.",
    "",
    "`prog help <command or topic>` says more.",
  }, "\n"), index)
  assert(assert(Flags.dispatch({ "help" }, 1, paged, "prog", program)).help == index)
  -- With none of it, the index is the one dispatch returns with none.
  assert(Flags.program_help("prog", paged) == assert(Flags.dispatch({ "--help" }, 1, paged, "prog")).help)
  -- Given at all, the index says how to search the documentation.
  assert(Flags.program_help("prog", paged, {}) == Flags.program_help("prog", paged) ..
      "\nRun `prog docs <words>` to search the documentation, `prog docs` to list it.")
  -- An order that leaves a title out lists it after, by title.
  local partial = Flags.program_help("prog", paged, { groups = { "Reports" }, after = "end" })
  assert(partial:find("Reports:.*Counting:.*other commands:") ~= nil, partial)
  assert(partial:sub(-#"Says which build this is.\n\nend") == "Says which build this is.\n\nend", partial)
end

local function test_program_help_wraps_what_a_command_does_past_the_width()
  local commands: {string:Flags.Command} = {
    a = { about = "Short." },
    b = { about = "A longer line on what this does, past the width." },
  }
  -- With no width the index is unwrapped.
  assert(Flags.program_help("p", commands) ==
      "usage: p <command>\n\ncommands:\n  a  Short.\n  b  A longer line on what this does, past the width.")
  assert(Flags.program_help("p", commands, { width = 30, after = "end" }) == table.concat({
    "usage: p <command>",
    "",
    "commands:",
    "  a  Short.",
    "  b  A longer line on what",
    "     this does, past the",
    "     width.",
    "",
    "end",
  }, "\n"))
end

--- One wide name that fits beside a short line would push every other
--- command's line to the right and wrap it; it takes a line of its own
--- instead, and the column stays as narrow as the rest.
local function test_program_help_keeps_the_column_that_takes_the_fewest_lines()
  local commands: {string:Flags.Command} = {
    a = { about = "One line on what a does." },
    b = { about = "One line on what b does." },
    ["a-very-long-name"] = { about = "Short." },
  }
  assert(Flags.program_help("p", commands, { width = 30, after = "end" }) == table.concat({
    "usage: p <command>",
    "",
    "commands:",
    "  a  One line on what a does.",
    "  a-very-long-name",
    "     Short.",
    "  b  One line on what b does.",
    "",
    "end",
  }, "\n"))
end

local function test_dispatch_answers_a_topic_and_lets_see_name_one()
  local ran = 0
  local function run(_: Flags.Parsed): integer
    ran = ran + 1
    return 0
  end
  local commands: {string:Flags.Command} = {
    pair = { about = "Pairs with a device.", see = { "pairing" }, run = run },
  }
  local program: Flags.Documented = {
    topics = {
      pairing = { about = "how a device is paired with", text = "Once, for each protocol.", see = { "pair", "exit" } },
      exit = { text = "0 is success." },
    },
  }
  local page = assert(Flags.dispatch({ "help", "pairing" }, 1, commands, "prog", program))
  assert(page.code == 0 and page.help == table.concat({
    "pairing: how a device is paired with",
    "",
    "Once, for each protocol.",
    "",
    "see also: pair, exit",
  }, "\n"), page.help)
  assert(assert(Flags.dispatch({ "help", "exit" }, 1, commands, "prog", program)).help == "exit\n\n0 is success.")
  assert(Flags.topic_help({}, "bare") == "bare")
  Test.raises(function() Flags.topic_help({}, "") end, "a topic's name is empty")
  assert(assert(Flags.dispatch({ "pair" }, 1, commands, "prog", program)).code == 0 and ran == 1)
  local _, why = Flags.dispatch({ "help", "pairnig" }, 1, commands, "prog", program)
  assert(tostring(why) == "no such command or topic: pairnig; did you mean pairing?", why)
  -- A topic is no command to run, and a program without topics names no topic.
  _, why = Flags.dispatch({ "pairing" }, 1, commands, "prog", program)
  assert(tostring(why) == "no such command: pairing", why)
  local plain: {string:Flags.Command} = { pair = { run = run } }
  _, why = Flags.dispatch({ "help", "pairnig" }, 1, plain, "prog")
  assert(tostring(why) == "no such command: pairnig", why)
end

local function test_dispatch_raises_for_a_topic_that_clashes_or_sees_nothing()
  local commands: {string:Flags.Command} = { pair = {}, scan = { see = { "pairing" } } }
  local function topics(named: {string:Flags.Topic}): Flags.Documented
    return { topics = named }
  end
  Test.raises(function() local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog") end,
    "scan's see names no other command: pairing")
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", topics({ pairing = {}, pair = {} }))
  end,
    "the topic pair has the same name as a command")
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", topics({ pairing = {}, help = {} }))
  end,
    "the topic help has the same name as a command")
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", topics({ pairing = {}, docs = {} }))
  end,
    "the topic docs has the same name as a command")
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", topics({ pairing = { see = { "nope" } } }))
  end,
    "the topic pairing's see names no other command or topic: nope")
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", topics({ pairing = { see = { "pairing" } } }))
  end,
    "the topic pairing's see names no other command or topic: pairing")
end

local function test_dispatch_lays_out_a_command_s_help_in_the_width_given()
  local commands: {string:Flags.Command} = { count = wide }
  local asked = assert(Flags.dispatch({ "help", "count" }, 1, commands, "prog", { width = 30 })).help
  assert(asked == Flags.help(wide, "prog count", 30), asked)
  local dashed = assert(Flags.dispatch({ "count", "-h" }, 1, commands, "prog", { width = 30 })).help
  assert(dashed == asked, dashed)
  assert(assert(Flags.dispatch({ "count", "-h" }, 1, commands, "prog")).help == Flags.help(wide, "prog count"))
end

local function test_a_row_that_fits_is_left_as_written()
  local spaced: Flags.Command = {
    examples = {
      { line = "x", about = "prints  a  b" },
      { line = "y", about = " " },
      { line = string.rep("z", 90), about = "" },
    },
  }
  local help = Flags.help(spaced, "prog")
  assert(help == "usage: prog\n\nexamples:\n  prog x  prints  a  b\n  prog y   \n  prog " .. string.rep("z", 90), help)
  -- Only the row past the width is wrapped; the one that fits keeps its spaces.
  local mixed: Flags.Command = {
    examples = { { line = "x", about = "prints  a  b" }, { line = "y", about = string.rep("word ", 20) } },
  }
  assert(Flags.help(mixed, "prog", 40):match("examples:\n(.*)$") == table.concat({
    "  prog x  prints  a  b",
    "  prog y  word word word word word word",
    "          word word word word word word",
    "          word word word word word word",
    "          word word",
  }, "\n"))
end

local function test_a_name_too_wide_with_nothing_beside_it_stands_alone()
  local commands: {string:Flags.Command} = { a = { about = "First." } }
  local program: Flags.Documented = { topics = { [string.rep("t", 90)] = {} }, after = "end" }
  local long = string.rep("t", 90)
  -- Unwrapped, every row shares the widest name's column; within a width,
  -- the name with nothing beside it stands alone and the rest keep theirs.
  assert(Flags.program_help("p", commands, program) ==
      "usage: p <command>\n\ncommands:\n  a" .. string.rep(" ", 89) .. "  First.\n\ntopics:\n  " .. long .. "\n\nend")
  assert(Flags.program_help("p", commands, { topics = program.topics, width = 80, after = "end" }) ==
      "usage: p <command>\n\ncommands:\n  a  First.\n\ntopics:\n  " .. long .. "\n\nend")
end

local function test_dispatch_raises_for_a_topic_named_nothing_whatever_the_line()
  local ran = 0
  local function run(_: Flags.Parsed): integer
    ran = ran + 1
    return 0
  end
  local commands: {string:Flags.Command} = { build = { run = run } }
  Test.raises(function()
    local _, _ = Flags.dispatch({ "build" }, 1, commands, "prog", { topics = { [""] = {} } })
  end,
    "a topic's name is empty")
  assert(ran == 0)
  -- A topic may see "help", which dispatch handles itself.
  local program: Flags.Documented = { topics = { usage = { text = "How to ask.", see = { "help" } } } }
  assert(assert(Flags.dispatch({ "help", "usage" }, 1, commands, "prog", program)).help ==
      "usage\n\nHow to ask.\n\nsee also: help")
  local _, why = Flags.dispatch({ "help", "usage", "more" }, 1, commands, "prog", program)
  assert(tostring(why) == "help: one command or topic at a time", why)
end

local function test_a_program_s_own_help_command_answers_help_with_topics()
  local asked: mut {string} = {}
  local commands: {string:Flags.Command} = {
    help = {
      run = function(got: Flags.Parsed): integer
        local words = table.concat(got.words, " ")
        asked[#asked + 1] = words
        return 0
      end,
    },
  }
  local program: Flags.Documented = { topics = { pairing = { text = "Once." } } }
  local ran = assert(Flags.dispatch({ "help", "pairing" }, 1, commands, "prog", program))
  assert(ran.code == 0 and ran.help == "" and asked[1] == "pairing")
end

local function test_a_row_written_over_lines_of_its_own_is_left_as_written()
  local first, second = string.rep("a", 40), "    " .. string.rep("b", 40)
  local lined: Flags.Command = { examples = { { line = "x", about = first .. "\n" .. second } } }
  assert(Flags.help(lined, "prog") == "usage: prog\n\nexamples:\n  prog x  " .. first .. "\n" .. second)
  -- Beside a row too wide for the width, it keeps its lines and its indent.
  local long = string.rep("z", 90)
  local beside: Flags.Command = {
    examples = { { line = "x", about = first .. "\n" .. second }, { line = long, about = " " } },
  }
  assert(Flags.help(beside, "prog") == table.concat({
    "usage: prog", "", "examples:", "  prog x  " .. first, second, "  prog " .. long .. "   ",
  }, "\n"))
end

local function test_a_width_below_one_and_a_topic_named_as_an_option_raise()
  Test.raises(function() Flags.help({}, "prog", 0) end, "help's width is not a positive number of columns")
  Test.raises(function() Flags.program_help("prog", paged, { width = -1 }) end,
    "help's width is not a positive number of columns")
  local commands: {string:Flags.Command} = { pair = {} }
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", { topics = { ["-h"] = {} } })
  end,
    "the topic -h starts with a hyphen")
end

local function test_a_help_command_of_the_program_s_own_can_print_a_topic()
  local pairing: Flags.Topic = { about = "how", text = "", see = {} }
  local topics: {string:Flags.Topic} = { pairing = pairing }
  local printed: mut {string} = {}
  local function help(got: Flags.Parsed): integer
    local topic = topics[got.words[1] or ""]
    if topic == nil then return 2 end
    local page = Flags.topic_help(topic, assert(got.words[1]))
    printed[#printed + 1] = page
    return 0
  end
  local commands: {string:Flags.Command} = { help = { run = help } }
  local ran = assert(Flags.dispatch({ "help", "pairing" }, 1, commands, "prog", { topics = topics }))
  -- An empty text and see-also are left out of the page.
  assert(ran.code == 0 and printed[1] == "pairing: how", printed[1])
end

local function test_help_wraps_a_command_s_about_at_the_width_given()
  local long = "Counts the lines of each file given, and the words and bytes of each where asked, then the total."
  local command: Flags.Command = { about = long }
  -- With no width it is left as written, however long.
  assert(Flags.help(command, "prog count") == "usage: prog count\n\n" .. long)
  assert(Flags.help(command, "prog count", 40) == table.concat({
    "usage: prog count",
    "",
    "Counts the lines of each file given, and",
    "the words and bytes of each where asked,",
    "then the total.",
  }, "\n"))
  -- One exactly as wide as the width fits; a word wider than it has a line of its own.
  local forty = string.rep("x", 40)
  assert(Flags.help({ about = forty }, "p", 40) == "usage: p\n\n" .. forty)
  assert(Flags.help({ about = "a " .. forty .. "x b" }, "p", 40) == "usage: p\n\na\n" .. forty .. "x\nb")
  -- One that fits, runs over lines of its own, or says only spaces is left as written.
  assert(Flags.help({ about = string.rep(" ", 50) }, "p", 40) == "usage: p\n\n" .. string.rep(" ", 50))
  assert(Flags.help({ about = "Counts  lines." }, "prog count", 40) == "usage: prog count\n\nCounts  lines.")
  local lined = string.rep("a", 50) .. "\n" .. string.rep("b", 50)
  assert(Flags.help({ about = lined }, "prog count", 40) == "usage: prog count\n\n" .. lined)
  -- Dispatch lays a command's page out at the program's width.
  local commands: {string:Flags.Command} = { count = command }
  assert(assert(Flags.dispatch({ "help", "count" }, 1, commands, "prog", { width = 40 })).help ==
      Flags.help(command, "prog count", 40))
end

--- `help` shows a page of its own where the program has no `help` command, and is a word a mistyped one is
--- put right to, by `help` and as a command alike.
local function test_dispatch_answers_help_of_help_and_names_it_to_a_mistyped_word()
  local commands: {string:Flags.Command} = { pair = { about = "Pairs." } }
  local asked = assert(Flags.dispatch({ "help", "help" }, 1, commands, "prog")).help
  assert(asked == "usage: prog help [command]\n\nWhat a command is and how to use it; with none, every command there is.",
    asked)
  local program: Flags.Documented = { topics = { pairing = { text = "Once." } } }
  local with_topics = assert(Flags.dispatch({ "help", "help" }, 1, commands, "prog", program)).help
  assert(with_topics:find("usage: prog help [command or topic]\n", 1, true) == 1, with_topics)
  local _, why = Flags.dispatch({ "help", "hlep" }, 1, commands, "prog")
  assert(tostring(why) == "no such command: hlep; did you mean help?", why)
  _, why = Flags.dispatch({ "help", "hlep" }, 1, commands, "prog", program)
  assert(tostring(why) == "no such command or topic: hlep; did you mean help?", why)
  _, why = Flags.dispatch({ "hlep" }, 1, commands, "prog")
  assert(tostring(why) == "no such command: hlep; did you mean help?", why)
  -- `docs` has its page beside `help`'s where the program handles it.
  local docs = assert(Flags.dispatch({ "help", "docs" }, 1, commands, "prog", program)).help
  assert(docs:find("usage: prog docs [words...]", 1, true) == 1, docs)
  -- A program's own `help` command handles `help help` itself.
  local told: mut {string} = {}
  local own: {string:Flags.Command} = {
    help = { run = function(got: Flags.Parsed): integer
      local words = table.concat(got.words, " ")
      told[#told + 1] = words
      return 0
    end },
  }
  local ran = assert(Flags.dispatch({ "help", "help" }, 1, own, "prog"))
  assert(ran.help == "" and told[1] == "help", tostring(told[1]))
end

--- A topic names a guide or gives a text, not both, and a guide by a name a file of `doc/guides/` has.
local function test_dispatch_raises_for_a_topic_whose_guide_is_no_guide()
  local commands: {string:Flags.Command} = { pair = {} }
  Test.raises(function()
    local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", { topics = { pairing = { text = "Once.", guide = "pairing" } } })
  end,
    "the topic pairing gives both a text and a guide")
  for _, name in ipairs({ "", "internal.pairing", "internal/pairing" }) do
    Test.raises(function()
      local _, _ = Flags.dispatch({ "pair" }, 1, commands, "prog", { topics = { pairing = { guide = name } } })
    end,
      "the topic pairing's guide is not a valid guide name: " .. name)
  end
  -- The index lists a guide's topic by its about, read from no store.
  local index = Flags.program_help("prog", commands, { topics = { pairing = { guide = "pairing", about = "Once." } } })
  assert(index:find("\ntopics:\n  pairing  Once.\n", 1, true) ~= nil, index)
end

local function test_the_verdicts_say_why_on_err_and_answer_their_codes()
  local said: mut {string} = {}
  local ends = Flags.verdicts(function(line: string) said[#said + 1] = line end)
  assert(ends.failed("no catalog") == Flags.FAILED and Flags.FAILED == 1)
  assert(ends.refused("give one path") == Flags.REFUSED and Flags.REFUSED == 2)
  assert(ends.undone("disk full") == Flags.UNDONE and Flags.UNDONE == 5)
  assert(#said == 3 and said[1] == "no catalog" and said[2] == "give one path" and said[3] == "disk full",
    table.concat(said, "|"))
end

local function test_a_refuser_ends_why_with_the_usage_line_of_the_named_subcommand()
  local said: mut {string} = {}
  local command: Flags.Command = { usage = "<command> ...", subcommands = {
    count = { usage = "[options] <file>..." } } }
  local refuse = Flags.refuser(command, "prog", function(line: string) said[#said + 1] = line end)
  assert(refuse("give one path", "count") == Flags.REFUSED)
  assert(refuse("no such command", "nope") == Flags.REFUSED)
  assert(refuse("name a command") == Flags.REFUSED)
  assert(said[1] == "give one path; usage: prog count [options] <file>...", said[1])
  assert(said[2] == "no such command; usage: prog <command> ...", said[2])
  assert(said[3] == "name a command; usage: prog <command> ...", said[3])
end

local function test_std_io_writes_out_to_stdout_and_err_as_said_to_stderr(tmp: string)
  local streams = Flags.std_io(function(line: string): string return "prog: " .. line end)
  assert(support.captured(1, tmp, function() streams.out("asked") end) == "asked\n")
  assert(support.captured(2, tmp, function() streams.err("wrong") end) == "prog: wrong\n")
  local plain = Flags.std_io()
  assert(support.captured(2, tmp, function() plain.err("wrong") end) == "wrong\n")
end

--- An empty line is the program's help and a refusal; help gets the
--- status 0, a command's status is its own, and a refused line says where
--- the commands are listed.
local function test_main_answers_help_runs_a_command_and_says_where_to_look()
  local commands: {string: Flags.Command} = {
    hello = { about = "Says hello.", run = function(_: Flags.Parsed): integer return 3 end },
  }
  local function main(argv: {string}, documented?: Flags.Documented): Testing.Ran
    return Testing.capture(function(io: Flags.Io): integer
      return Flags.main(argv, commands, "prog", documented, io)
    end)
  end
  local empty = main({})
  assert(empty.code == Flags.REFUSED and empty.err == "", empty.err)
  assert(empty.out == Flags.program_help("prog", commands), empty.out)
  local asked = main({ "--help" })
  assert(asked.code == 0 and asked.out == empty.out and asked.err == "", asked.out .. asked.err)
  local ran = main({ "hello" })
  assert(ran.code == 3 and ran.out == "" and ran.err == "", ran.out .. ran.err)
  local page = main({ "help", "hello" })
  assert(page.code == 0 and page.out:find("Says hello.", 1, true) ~= nil and page.err == "", page.out)
  local flagged = main({ "hello", "--help" })
  assert(flagged.code == 0 and flagged.out == page.out and flagged.err == "", flagged.out .. flagged.err)
  local refused = main({ "helo" })
  assert(refused.code == Flags.REFUSED and refused.out == "", refused.out)
  assert(refused.err == "no such command: helo; did you mean one of help, hello?\n`prog help` lists the commands.",
    refused.err)
  local topical = main({ "helo" }, { topics = { greeting = { about = "How.", text = "Wave." } } })
  assert(topical.code == Flags.REFUSED, topical.err)
  assert(topical.err:match("\n([^\n]*)$") == "`prog help` lists the commands and topics.", topical.err)
end

--- A command that moved is refused with where it went, by its name and through help, and left out of what is offered.
local function test_a_moved_command_says_where_it_went()
  local function ran(_: Flags.Parsed): integer return 0 end
  local draw: Flags.Command = { subcommands = {
    int = { about = "an integer", run = ran },
    normal = { moved = "a program draws one" },
  } }
  local commands: {string: Flags.Command} = { rand = draw, old = { moved = "`prog rand` replaced it" } }
  local function refused(line: {string}, says: string)
    local got, why = Flags.dispatch(line, 1, commands, "prog")
    assert(got == nil and tostring(why) == says, why)
  end
  refused({ "old" }, "no such command: old; `prog rand` replaced it")
  refused({ "help", "old" }, "no such command: old; `prog rand` replaced it")
  refused({ "rand", "normal", "--mean", "2" },
    "rand: no such command: normal; a program draws one; usage: prog rand <int> ...")
  refused({ "help", "rand", "normal" }, "rand: no such command: normal; a program draws one")
  refused({ "rand", "norma" }, "rand: no such command: norma; usage: prog rand <int> ...")
  local help = assert(Flags.dispatch({ "rand", "--help" }, 1, commands, "prog")).help
  assert(help:find("int", 1, true) ~= nil and help:find("normal", 1, true) == nil, help)
  local index = Flags.program_help("prog", commands)
  assert(index:find("rand", 1, true) ~= nil and index:find("old", 1, true) == nil, index)
  assert(Flags.help({ moved = "a program draws one" }, "prog rand normal") ==
      "prog rand normal is gone: a program draws one")
end

--- Where a word that names no command runs one, a word that moved is still refused, not taken for its first word.
local function test_a_moved_command_is_not_the_first_word_of_the_one_typed_by_none()
  local commands: {string: Flags.Command} = {
    run = { typed = "", run = function(_: Flags.Parsed): integer return 0 end },
    old = { moved = "use a file" },
  }
  assert(assert(Flags.dispatch({ "notes.txt" }, 1, commands, "prog")).code == 0)
  local got, why = Flags.dispatch({ "old" }, 1, commands, "prog")
  assert(got == nil and tostring(why) == "no such command: old; use a file", why)
end
