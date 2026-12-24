--- The cases of the verbs' command-line contract (cmd/cosmic/verbs_tool_test.tl)
--- that read this program's store beyond their module's closure: help
--- and docs, which read every module's docs, and the verbs run in this
--- process ([`cmd.cosmic.invoke`]), which read every module's rows.

local Child = require("cosmic.child")
local Cli = require("cmd.cosmic.cli")
local Clock = require("cosmic.clock")
local exit_status = require("internal.build.exit_status")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local invoke = require("cmd.cosmic.invoke")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local verb_cases = require("cmd.cosmic.verb_cases")
local verb_list = require("cmd.cosmic.verb_list")
local verbs_fixture = require("cmd.cosmic.verbs_fixture")
local String = require("cosmic.string")
local support = require("internal.build.test_support_fixture")
local tool_fixture = require("internal.build.tool_fixture")
local Untyped = require("internal.build.untyped_fixture")

--- The tool itself, whose core a program `build` writes runs on, the CA
--- bundle `pack` reads, and what bin/zig reads to find or fetch zig.
--- `store`: the verbs it runs in this process ([`cmd.cosmic.invoke`]) read
--- every module's rows.
Test.policy{
  profiles = { "cosmic" },
  grants = {
    { path = "o/bin", letters = "rx" },
    { path = "vendor/cacert/certdata.txt", letters = "r" },
    { path = "o/cosmic.db", letters = "r" },
  },
  env = { "ALL_PROXY", "COSMIC_BOOTSTRAP", "COSMIC_BOOTSTRAP_ATTEMPTS", "COSMIC_BOOTSTRAP_VERIFY",
    "COSMIC_ZIG", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE", "CURL_CA_BUNDLE", "HTTPS_PROXY",
    "HTTP_PROXY", "NO_PROXY", "SSL_CERT_DIR", "SSL_CERT_FILE", "all_proxy", "http_proxy",
    "https_proxy", "no_proxy" },
}

--- The vendored bundle, which `pack` reads with no network; the
--- tree's root is where a test module loads.
local bundle = assert(Fs.absolute("vendor/cacert/certdata.txt"))

local cases = verb_cases.cases(bundle)

--- Asserts each verb whose cases run in this process passes and fails its case,
--- each run saying how it went.
local function says_how_it_went(tmp: string)
  local tree = verbs_fixture.write_tree(tmp)
  local _ = verbs_fixture.expect(tree, "build", { "build" }, 0)
  for _, verb in ipairs(Cli.order) do
    local case = cases[verb]
    if case ~= nil and verbs_fixture.in_process(verb) then
      local _ = verbs_fixture.expect(tree, verb, case.pass, 0)
      local fail = case.fail
      if fail is {string} then -- checked: is_on_record
        local fail_in = case.fail_in
        local dir = if fail_in ~= nil then tmp .. "/" .. fail_in else tree end
        local _ = verbs_fixture.expect(dir, verb, fail, case.fail_code or 1)
      end
    end
  end
end

local function test_every_verb_says_how_it_went(tmp: string)
  says_how_it_went(tmp)
end

local function test_help_takes_a_verb(tmp: string)
  local _ = verbs_fixture.expect(tmp, "help", { "help", "test" }, 0)
  local _ = verbs_fixture.expect(tmp, "help", { "test", "--help" }, 0)
  local _ = verbs_fixture.expect(tmp, "help", { "uses", "-h" }, 0)
  local _ = verbs_fixture.expect(tmp, "help", { "help", "--standalone" }, 0)
  -- Anywhere on the verb's line, before a "--".
  local late = verbs_fixture.expect(tmp, "help", { "test", "good", "--jobs", "2", "--help" }, 0).stdout
  assert(late:find("`cosmic test", 1, true), late)
  local _ = verbs_fixture.expect(tmp, "help", { "sql", "SELECT 1", "-h" }, 0)
  -- Not after a "--": there "-h" is the statement, with no file to ask.
  local _ = verbs_fixture.expect(tmp, "sql", { "sql", "--", "-h" }, 2)
  local refused = verbs_fixture.expect(tmp, "help", { "help", "tset" }, 2)
  local err = refused.stderr
  assert(err:find("help: no such verb: tset; did you mean test?", 1, true), err)
end

local function test_help_lists_each_option_a_verb_parses(tmp: string)
  for verb, command in pairs(Cli.verbs) do
    local options = command.spec or {}
    local out = verbs_fixture.expect(tmp, "help", { "help", verb }, 0).stdout
    for name, entry in pairs(options) do
      assert(entry is Flags.Option, verb .. " " .. name .. " is not an option")
      local value = entry.value
      local shown = if value ~= nil then name .. " <" .. value .. ">" else name end
      -- A row with aliases begins with them: "-r, --raw".
      local row = "[\n ,] " .. shown:gsub("%p", "%%%0") .. "[ \n]"
      if entry.moved ~= nil then
        -- An old spelling is refused, so help leaves it out.
        assert(entry.moved ~= "", verb .. " " .. name .. " says nothing of where it went")
        assert(out:find(row) == nil, verb .. ": " .. name .. " is shown: " .. out)
      else
        assert(entry.about ~= nil and entry.about ~= "", verb .. " " .. name .. " says nothing of what it does")
        assert(out:find(row) ~= nil, verb .. ": " .. out)
      end
    end
  end
  -- `cosmic docs` asked nothing lists the modules there are.
  local index = verbs_fixture.expect(tmp, "docs", { "docs" }, 0).stdout
  assert(index:find("\ncosmic.fs  ", 1, true), index)
  -- It shows the options under the verb's module too.
  local docs = verbs_fixture.expect(tmp, "docs", { "docs", "cmd.cosmic.help.test" }, 0).stdout
  assert(docs:find("\n  options:\n", 1, true) and docs:find("\n    --jobs <n> ", 1, true) and
      docs:find("\n    --all ", 1, true), docs)
  -- And a search finds a verb by what one of its options does, though
  -- no doc comment says it: "launcher" is only in `build --host`'s.
  local found = verbs_fixture.expect(tmp, "docs", { "docs", "native", "launcher" }, 0).stdout
  assert(found:find("cmd.cosmic.help.build", 1, true), found)
  -- Its words may be split between the prose and the options.
  local split = verbs_fixture.expect(tmp, "docs", { "docs", "timeout", "processor" }, 0).stdout
  assert(split:find("cmd.cosmic.help.test", 1, true), split)
  -- A word joined by "_" is those words in a row, as FTS5 reads it, and
  -- the verb's own name counts, as it does in the index.
  local joined = verbs_fixture.expect(tmp, "docs", { "docs", "COSMIC_TEST_TIMEOUT" }, 0).stdout
  assert(joined:find("cmd.cosmic.help.test", 1, true), joined)
  -- Where the variable is declared (cosmic.env) it is listed too, first.
  assert(joined:find("Env.Name.COSMIC_TEST_TIMEOUT", 1, true), joined)
  local named = verbs_fixture.expect(tmp, "docs", { "docs", "help", "launcher" }, 0).stdout
  assert(named:find("cmd.cosmic.help.build", 1, true), named)
  -- A word neither holds finds no verb.
  local none = verbs_fixture.expect(tmp, "docs", { "docs", "launcher", "zzzqqq" }, 1).stdout
  assert(not none:find("cmd.cosmic.help.build", 1, true), none)
end

local function test_help_of_a_verb_is_that_verb_alone(tmp: string)
  local one = verbs_fixture.expect(tmp, "help", { "help", "test" }, 0).stdout
  assert(one:find("`cosmic test ", 1, true), one)
  assert(not one:find("`cosmic fix ", 1, true), one)
  assert(not one:find("cosmic -- a runtime", 1, true), one)
  local e = verbs_fixture.expect(tmp, "help", { "help", "-e" }, 0).stdout
  assert(e:find("`cosmic -e", 1, true), e)
  assert(not e:find("`cosmic test ", 1, true), e)
  -- Every verb's text opens with its usage line.
  for _, verb in ipairs(Cli.order) do
    local out = verbs_fixture.expect(tmp, "help", { "help", verb }, 0).stdout
    assert(out:sub(1, 14) == "usage: cosmic ", verb .. ": " .. out)
  end
end

--- A chunk or file the checker refuses exits [`exit_status.uncompiled`], as
--- [`internal/build/standalone_tool_test.tl`] holds it to; the help of `--standalone` and `-e` says so.
local function test_help_gives_the_exit_code_of_a_refused_chunk(tmp: string)
  local said = "and exits " .. tostring(exit_status.uncompiled) .. ","
  local refused = "it exits " .. tostring(exit_status.uncompiled) .. ","
  for verb, want in pairs({ standalone = said, eval = refused }) do
    local out = verbs_fixture.expect(tmp, "help", { "help", verb }, 0).stdout:gsub("%s+", " ")
    assert(out:find(want, 1, true) ~= nil, verb .. ": " .. out)
  end
end

--- `cosmic run` refuses a verb's name as its file, asks for help as every verb does, and hands any other
--- word to the file run, whose messages name a Lua file or a missing one; `eval --help` is `help eval`.
local function test_run_and_eval_are_read_as_their_pages_say(tmp: string)
  for _, word in ipairs({ "test", "help" }) do
    local r = verbs_fixture.run(tmp, { "run", word })
    assert(r.code == 2 and r.stderr:find("run takes a file to run", 1, true) ~= nil, word .. ": " .. r.stderr)
  end
  local lua, plain = verbs_fixture.run(tmp, { "run", "x.lua" }), verbs_fixture.run(tmp, { "x.lua" })
  assert(lua.code == plain.code and lua.stderr == plain.stderr, lua.stderr .. plain.stderr)
  local asks: {{string}} = { { "run", "--help" }, { "eval", "-h" }, { "-e", "--help" } }
  for _, words in ipairs(asks) do
    local page = if words[1] == "run" then "run" else "eval" end
    local r, shown = verbs_fixture.run(tmp, words), verbs_fixture.run(tmp, { "help", page })
    assert(r.code == 0 and r.stdout == shown.stdout and r.stdout ~= "", table.concat(words, " ") .. ": " .. r.stderr)
  end
end

--- `help` refuses its own line in the form every verb does, ending in its usage.
local function test_help_refuses_its_line_ending_in_its_usage(tmp: string)
  for _, words in ipairs({ { "help", "--zz" }, { "help", "fix", "test" }, { "help", "tset" } }) do
    local r = verbs_fixture.run(tmp, words)
    local form = "^cosmic: help: [^\n]+; usage: cosmic help %[verb | exit | <verb> <subcommand>%.%.%.%]\n$"
    assert(r.code == 2 and r.stderr:find(form) ~= nil, table.concat(words, " ") .. ": " .. r.stderr)
  end
end

--- `help <verb> <word>` prints the help of a command, and says of a verb with
--- none that its page is all there is.
local function test_help_of_a_word_after_a_verb_with_no_subcommands(tmp: string)
  local add = verbs_fixture.run(tmp, { "help", "todos", "add" })
  assert(add.code == 0 and add.stdout:find("^usage: cosmic todos add ") ~= nil, add.stdout .. add.stderr)
  local list = verbs_fixture.run(tmp, { "help", "todos", "list" })
  assert(list.code == 0 and list.stdout:find("^usage: cosmic todos list ") ~= nil, list.stdout .. list.stderr)
  local todos = verbs_fixture.run(tmp, { "help", "todos" })
  for _, command in ipairs({ "list", "add", "pick", "done", "promote" }) do
    assert(todos.stdout:find("\n  " .. command .. " ", 1, true) ~= nil, command .. " is not in " .. todos.stdout)
  end
  local call = verbs_fixture.run(tmp, { "help", "mcp", "call" })
  assert(call.code == 0 and call.stdout:find("^usage: cosmic mcp call <tool> ") ~= nil, call.stdout .. call.stderr)
  local unknown = verbs_fixture.run(tmp, { "help", "todos", "ad" })
  assert(unknown.code == 2 and unknown.stderr:find("has no command ad; did you mean add?", 1, true) ~= nil, unknown.stderr)
  for word, page in pairs({ ["json"] = "json", ["run"] = "run", ["pack"] = "pack", ["exit"] = "exit", ["-e"] = "eval" }) do
    local none = verbs_fixture.run(tmp, { "help", word, "tools" })
    assert(none.code == 2 and none.stderr:find(word .. " has no command with help of its own, so not tools; `cosmic help " ..
        page .. "` is all of its help; usage: ", 1, true) ~= nil, none.stderr)
  end
  local empty = verbs_fixture.run(tmp, { "help", "json", "" })
  assert(empty.code == 2 and empty.stderr:find("json has no command named by an empty word; usage: ", 1, true) ~= nil,
    empty.stderr)
  -- Words after the command are refused, not handed to it: it could run.
  local written = tmp .. "/written.db"
  local runs = verbs_fixture.run(tmp, { "help", "todos", "--", "index", written, "--" })
  assert(runs.code == 2 and runs.stderr:find("todos index has no commands of its own, so not ", 1, true) ~= nil,
    runs.stderr)
  assert(not assert(Fs.status(written)).exists, "help ran the command")
  local mistyped = verbs_fixture.run(tmp, { "help", "tset", "x" })
  assert(mistyped.code == 2 and mistyped.stderr:find("no such verb: tset; did you mean test?", 1, true) ~= nil,
    mistyped.stderr)
end

--- `fetch` and `bom` take their modes as subcommands: help reaches each, a word no subcommand names is the
--- default's, and a refusal ends in the subcommand's own usage.
local function test_fetch_and_bom_take_their_modes_as_subcommands(tmp: string)
  local whole = verbs_fixture.run(tmp, { "help", "fetch" })
  local asked = verbs_fixture.run(tmp, { "fetch", "https://example.com/", "--help" })
  assert(asked.code == 0 and asked.stdout == whole.stdout and whole.stdout:find("\n  -o <file> ", 1, true) ~= nil, asked.stderr)
  local get = verbs_fixture.run(tmp, { "help", "fetch", "get" })
  assert(get.code == 0 and get.stdout:find("^usage: cosmic fetch %[options%] <url") ~= nil, get.stdout)
  local refusals: {{string}} = {
    { "fetch", "head", "--bogus", "https://example.com/" }, { "fetch", "--json", "https://example.com/" },
    { "bom", "a", "b" }, { "bom", "--licenses" }, { "bom", "list", "a", "b" }, { "bom", "cyclonedx", "-o" },
  }
  local endings: {string} = { "usage: cosmic fetch head [--json] [options] <url>\n", "usage: cosmic fetch [options] <url",
    "usage: cosmic bom [list", "usage: cosmic bom [list", "usage: cosmic bom list [--json] [file|-]\n",
    "usage: cosmic bom cyclonedx [-o path] [file|-]\n" }
  for slot, words in ipairs(refusals) do
    local r = verbs_fixture.run(tmp, words)
    local ending = assert(endings[slot])
    assert(r.code == 2 and r.stderr:find("^cosmic: " .. assert(words[1]) .. ": ") ~= nil and r.stderr:find(ending, 1, true) ~= nil,
      table.concat(words, " ") .. ": " .. r.stderr)
  end
end

--- Bare `cosmic help` is an index, not the text of every verb.
local function test_help_is_a_short_index_of_every_verb(tmp: string)
  local all = verbs_fixture.expect(tmp, "help", { "help" }, 0).stdout
  local lines = 0
  for _ in all:gmatch("\n") do
    lines = lines + 1
  end
  -- A usage too wide to share its line with the summary takes a line of
  -- its own.
  local alone = 0
  for _, verb in ipairs(Cli.order) do
    local command = Cli.verbs[verb]
    assert(command ~= nil, verb .. " is in Cli.order but has no command")
    local usage = assert(command.usage)
    local beside = all:find(usage .. "  ", 1, true) ~= nil
    if not beside then
      assert(all:find(usage .. "\n", 1, true), verb .. " is not in the index:\n" .. all)
      alone = alone + 1
    end
    assert(all:find(assert(command.about), 1, true), verb .. " has no line:\n" .. all)
  end
  -- A line a verb, and about 32 more: the guides, a heading and a blank
  -- line a group, and the closing pointers.
  assert(lines <= #Cli.order + alone + 34, tostring(lines) .. " lines:\n" .. all)
  -- A usage follows the word that names its verb, or what is typed
  -- where a verb has no word of its own.
  for _, line in ipairs({ "\n  cosmic test [options] [selector...]\n", "\n  cosmic <file.tl|-> [args]  ",
      "\n  cosmic --standalone <file.tl> [args]\n", "\n  cosmic -e '<chunk>' [args]  ",
      "\n  cosmic --version  ", "\n  cosmic bom [list | licenses | cyclonedx] [file|-]\n" }) do
    assert(all:find(line, 1, true), line .. ":\n" .. all)
  end
  for _, pointer in ipairs({ "cosmic help <verb>", "cosmic help exit", "cosmic docs <module>",
      "cosmic --profile <dir> <file.tl|verb> ...", "cosmic.removed" }) do
    assert(all:find(pointer, 1, true), pointer .. ":\n" .. all)
  end
  assert(not all:find("--jobs", 1, true), all)
  local bare_run = verbs_fixture.expect(tmp, "help", {}, 0)
  local bare = bare_run.stdout
  assert(bare_run.stderr == "", bare_run.stderr)
  assert(all:find("(print stays)", 1, true), all)
  local asked = verbs_fixture.expect(tmp, "help", { "help", "--help" }, 0).stdout
  assert(asked:find("\nMore:\n", 1, true), asked)
  assert(bare:find("\nMore:\n", 1, true) and bare:find("\nQuick tools:\n", 1, true), bare)
end

--- Every line of the index fits a terminal of 80 columns. A usage too
--- wide for that is one line alone, and its summary is under it.
local function test_help_index_fits_80_columns(tmp: string)
  local all = verbs_fixture.expect(tmp, "help", { "help" }, 0).stdout
  for line in all:gmatch("[^\n]+") do
    local alone = false
    for _, verb in ipairs(Cli.order) do
      local command = assert(Cli.verbs[verb])
      if line:find(assert(command.usage), 1, true) ~= nil and line:find("%S  +%S") == nil then
        alone = true
      end
    end
    assert(alone or #line <= 80, tostring(#line) .. " columns: " .. line)
  end
end

--- The index names the guides to start from, each by a `cosmic docs`
--- command that shows it, ahead of the verbs.
local function test_help_starts_from_the_guides(tmp: string)
  local all = verbs_fixture.expect(tmp, "help", { "help" }, 0).stdout
  local verbs = assert(all:find("\nRunning code:\n", 1, true), all)
  for _, guide in ipairs({ "quickstart", "project" }) do
    local at = all:find("`cosmic docs " .. guide .. "`", 1, true)
    assert(at ~= nil and at < verbs, guide .. ":\n" .. all)
    local page = verbs_fixture.expect(tmp, "docs", { "docs", guide }, 0).stdout
    assert(String.starts_with(page, "doc.guides." .. guide .. " ("), page)
  end
end

--- `cosmic help test` says what a test is and how to run one before
--- how verdicts and compiles are kept and how the tree is found.
local function test_help_of_test_leads_with_writing_one(tmp: string)
  local page = verbs_fixture.expect(tmp, "help", { "help", "test" }, 0).stdout
  -- The prose after the usage, options and examples.
  local out = page:sub((assert(page:find("\n`cosmic test ", 1, true), page)))
  local caching = assert(out:find("COSMIC_VERDICT_CACHE", 1, true), out)
  for _, first in ipairs({ "`<name>_test.tl`", "`<name>_example.tl`", "doc/guides/",
      "\n    local function test_", "tally_test.tl:test_words" }) do
    local at = out:find(first, 1, true)
    assert(at ~= nil and at < caching, first .. ":\n" .. out)
  end
  assert(caching < assert(out:find("COSMIC_TREE", 1, true), out), out)
end

--- What each verb's spec says of it (cmd/cosmic/verb_spec.tl) is what `cosmic
--- help <verb>` prints: how a bare verb exits, told once on its page.
local function test_help_prints_what_each_spec_says(tmp: string)
  for _, spec in ipairs(verb_list.specs()) do
    local out = verbs_fixture.expect(tmp, "help", { "help", spec.name }, 0).stdout
    -- Help wraps what the specs say, so it is read with its lines joined.
    local joined = " " .. out:gsub("%s+", " ") .. " "
    local exits = spec.exits
    if exits ~= nil then
      assert(joined:find(exits, 1, true), spec.name .. ": exits")
      -- A page of its own says no second time that it prints no summary.
      assert(not joined:find("prints no summary", 1, true), spec.name .. ": a second passage on its exit codes")
      -- `help exit` prints another verb's after it.
      assert(exits:sub(-1) == ".", spec.name .. ": exits is no whole sentence")
    end
  end
  local exit = verbs_fixture.expect(tmp, "help", { "help", "exit" }, 0).stdout
  local lines = 0
  for _ in exit:gmatch("\n") do
    lines = lines + 1
  end
  assert(lines < 25, "help exit is " .. tostring(lines) .. " lines")
  for code = 0, 5 do
    assert(exit:find("\n  " .. tostring(code) .. "  %l") ~= nil, tostring(code) .. " is not in the table:\n" .. exit)
  end
end

--- An input file that is not there exits 5 whatever verb reads it, and a word that names nothing in what was read 1.
local function test_a_missing_input_file_exits_5_everywhere(tmp: string)
  local missing = tmp .. "/missing"
  for _, words in ipairs({
      { "pack", missing }, { "bom", "list", missing }, { "sql", "SELECT 1", missing .. ".db" }, { "sql", "SELECT 1", missing .. ".csv" },
      { "archive", "list", missing .. ".tar" }, { "hash", missing }, { "json", "$", missing }, { "codec", "hex", missing },
      { "qr", "read", missing }, { "compile", missing .. ".tl" }, { "profile", missing }, { "rand", "pick", missing },
      { "check", missing .. ".tl" }, { "fix", missing .. ".tl" }, { "check", "--standalone", missing .. ".tl" }, { "test", missing .. "_test.tl" },
      { missing .. ".tl" }, { "--standalone", missing .. ".tl" },
      { "acme", "issue", "--account", missing, "--key", missing, "--webroot", tmp, "example.com" },
  }) do
    local ran = verbs_fixture.run(tmp, words)
    assert(ran.code == 5, table.concat(words, " ") .. ": " .. tostring(ran.code) .. ": " .. ran.stdout .. ran.stderr)
  end
  local absent = verbs_fixture.run(tmp, { "docs", "zzqqx_nothing_named" })
  assert(absent.code == 1, absent.stderr)
end

--- A tree with two programs and a module that reads a file.
local function write_programs(tmp: string): string
  local tree = tmp .. "/programs"
  local main = "return function(): integer\n  return 0\nend\n"
  for _, name in ipairs({ "hi", "bye" }) do
    assert(Fs.mkdirs(tree .. "/cmd/" .. name))
    assert(Fs.write(tree .. "/cmd/" .. name .. "/main.tl", main))
  end
  assert(Fs.mkdirs(tree .. "/lib"))
  assert(Fs.write(tree .. "/lib/reader.tl", "local Fs = require(\"cosmic.fs\")\nlocal function read(path: string): string? local text, _ = Fs.read(path) return text end\nreturn read\n"))
  return tree
end

--- `build` narrowed by paths, writing host programs: the portable ones need a
--- tool of every core ([`cmd.cosmic.embed_portable_tool_test`] runs them).
local function test_build_takes_paths_to_narrow_it(tmp: string)
  local tree = write_programs(tmp)
  local one = verbs_fixture.expect(tree, "build", { "build", "--host", "./cmd/hi/" }, 0).stdout
  assert(one == support.build_dir(tree) .. "/bin/hi\n", one)
  do
    assert(assert(Fs.status(support.build_dir(tree) .. "/bin/hi")).exists)
  end
  assert(not assert(Fs.status(support.build_dir(tree) .. "/bin/bye")).exists)
  local refused = verbs_fixture.expect(tree, "build", { "build", "--host", "cmd/hi", "lib" }, 5)
  assert(refused.stderr:find("no cmd/<name>/main.tl under lib; the programs are in cmd/bye and cmd/hi\n", 1, true) ~= nil,
    refused.stderr)
  local named = verbs_fixture.expect(tree, "build", { "build", "--host", "hi" }, 5)
  assert(named.stderr:find("no cmd/<name>/main.tl under hi; did you mean cmd/hi?\n", 1, true) ~= nil, named.stderr)
  local bare = verbs_fixture.run(tree, { "bye" })
  assert(bare.stderr:find("no such verb or file: bye; did you mean cmd/bye/main.tl?", 1, true) ~= nil, bare.stderr)
  local _ = verbs_fixture.expect(tree, "build", { "build", "--host", "cmd" }, 0)
  do
    assert(assert(Fs.status(support.build_dir(tree) .. "/bin/bye")).exists)
  end
  -- A program named whole is the one meant, whatever it is near.
  assert(Fs.mkdirs(tree .. "/cmd/hit"))
  assert(Fs.write(tree .. "/cmd/hit/main.tl", "print(1)\n"))
  local whole = verbs_fixture.expect(tree, "build", { "build", "--host", "hi" }, 5)
  assert(whole.stderr:find("under hi; did you mean cmd/hi?\n", 1, true) ~= nil, whole.stderr)
end

local function test_uses_takes_paths_to_narrow_it(tmp: string)
  local tree = write_programs(tmp)
  local _ = verbs_fixture.expect(tree, "build", { "build", "--host" }, 0)
  local narrowed = verbs_fixture.expect(tree, "uses", { "uses", "Fs.read", "lib" }, 0).stdout
  assert(narrowed:find("lib/reader.tl:2:", 1, true), narrowed)
  assert(not narrowed:find("cosmic/", 1, true), narrowed)
  local all = verbs_fixture.expect(tree, "uses", { "uses", "Fs.read" }, 0).stdout
  assert(all:find("lib/reader.tl:2:", 1, true), all)
  local none = verbs_fixture.expect(tree, "uses", { "uses", "Fs.read", "cmd" }, 1)
  assert(none.stdout == "", none.stdout)
  assert(none.stderr:find("uses: nothing under cmd refers to 'Fs.read'", 1, true) ~= nil, none.stderr)
end

--- `uses` marks each link, and names what it links to: a symbol by its
--- module and name, a module by its name alone, a file by its path and
--- anchor.
local function test_uses_prints_each_link_it_finds(tmp: string)
  local tree = write_programs(tmp)
  assert(Fs.write(tree .. "/notes.md", "# Usage\n"))
  assert(Fs.write(tree .. "/lib/waves.tl", table.concat({
    "--- Waves at people.",
    "local record waves",
    "end",
    "",
    "--- Waves.",
    "function waves.go(): string",
    "  return \"\"",
    "end",
    "",
    "return waves",
    "",
  }, "\n")))
  assert(Fs.write(tree .. "/lib/links.tl", table.concat({
    "local waves = require(\"lib.waves\")",
    "-- [`waves.go`], [`lib.waves`] and [the notes](../notes.md#usage).",
    "local said: string = waves.go()",
    "return said",
    "",
  }, "\n")))
  local _ = verbs_fixture.expect(tree, "build", { "build", "--host" }, 0)
  local function printed(query: string): string
    return verbs_fixture.expect(tree, "uses", { "uses", query }, 0).stdout
  end
  local go = printed("waves.go")
  assert(go:find("lib/links.tl:2: link lib.waves go\n", 1, true), go)
  assert(go:find("lib/links.tl:3: lib.waves go\n", 1, true), go)
  local module = printed("lib.waves")
  assert(module:find("lib/links.tl:2: link lib.waves\n", 1, true), module)
  assert(printed("waves"):find("lib/links.tl:2: link lib.waves\n", 1, true))
  local notes = printed("notes.md#usage")
  assert(notes:find("lib/links.tl:2: link notes.md#usage\n", 1, true), notes)
end

--- The summary counts one file as one file.
local function test_fix_says_one_file_not_one_files(tmp: string)
  local tree = verbs_fixture.write_tree(tmp)
  local one = verbs_fixture.expect(tree, "fix", { "fix", "good/ok_test.tl" }, 0).stderr
  assert(one:find("fix: 1 Teal file, 0 fixed", 1, true), one)
  local two = verbs_fixture.expect(tree, "fix",
    { "fix", "good/ok_test.tl", "bad/no_test.tl" }, 0).stderr
  assert(two:find("fix: 2 Teal files, 0 fixed", 1, true), two)
end

--- `sql` reads o/ and nothing else: it never lists a directory of the
--- tree, and never checks the tool is as new as the tree, which would
--- stage it, not even after refusing its command line. Here that check
--- would fail: the directory is cosmic's own tree, structurally, and
--- its working database will not open.
local function test_sql_never_stages_the_tree(tmp: string)
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  assert(Fs.write(tmp .. "/internal/build/importer.tl", ""))
  assert(support.build_dir(tmp))
  local garbage = string.rep("not a database. ", 16)
  assert(Fs.write(support.build_dir(tmp) .. "/build.db", garbage))
  local staged = verbs_fixture.expect(tmp, "uses", { "uses", "Fs.read" }, 0)
  assert(staged.stderr:find("file is not a database", 1, true) ~= nil, staged.stderr)
  -- Every listing `sql` makes, through [`cosmic.sys`]'s shared table,
  -- which `Fs` lists through: it runs in-process.
  local listed: mut {string} = {}
  local calls = sys as mut {string:any} -- checked: cast_refused
  local readdir = calls["readdir"] as function(...: any): any... -- checked: cast_refused
  Untyped.put(calls, "readdir", function(...: any): any...
    local given: any = ...
    if given is string then
      local here, _ = sys.getcwd()
      table.insert(listed, if given:sub(1, 1) == "/" then given else (here or "") .. "/" .. given end)
    end
    return readdir(...)
  end)
  assert(Fs.write(tmp .. "/one.csv", "n\n1\n"))
  local ok, asked = pcall(function(): string
    local said = verbs_fixture.expect(tmp, "sql", { "sql", "SELECT 1", "one.csv" }, 0).stdout
    local _ = verbs_fixture.expect(tmp, "sql", { "sql", "--no-such-flag" }, 2)
    return said
  end)
  Untyped.put(calls, "readdir", readdir)
  assert(ok, tostring(asked))
  assert((asked as string):find("^1\n1\n"), asked as string) -- checked: cast_refused*2
  -- A path may be named resolved: /var/... is /private/var/... on macOS.
  local real = assert(Fs.absolute(tmp))
  for _, path in ipairs(listed) do
    local under = String.starts_with(path, tmp) or String.starts_with(path, real)
    assert(not under, "sql listed " .. path)
  end
  assert(assert(Fs.read(support.build_dir(tmp) .. "/build.db")) == garbage)
  -- `used` is the record of use that build_dir's own `prepare` made.
  local names = assert(Fs.list(support.build_dir(tmp)))
  assert(table.concat(names, " ") == "build.db used", table.concat(names, " "))
end

--- `cosmic help` lists no verb that was removed, and `help agent` lists no `worker`, which the agent starts itself;
--- the help of a removed verb names what does its work.
local function test_help_lists_no_removed_verb_and_no_worker(tmp: string)
  local index = verbs_fixture.expect(tmp, "help", { "help" }, 0).stdout
  for _, gone in ipairs({ "db", "refresh", "tailnet" }) do
    assert(index:find("\n +cosmic " .. gone .. "[ \n]") == nil, index)
    local refused = verbs_fixture.expect(tmp, "help", { "help", gone }, 2).stderr
    assert(refused:find("cosmic " .. gone .. " was removed: ", 1, true) ~= nil, refused)
  end
  assert(index:find("\n +cosmic cache[ \n]") ~= nil, index)
  local agent = verbs_fixture.expect(tmp, "help", { "help", "agent" }, 0).stdout
  assert(agent:find("\n +worker[ \n]") == nil and agent:find("|worker", 1, true) == nil, agent)
  assert(agent:find("\n +policy[ \n]") ~= nil, agent)
end

--- Every verb refuses a mistyped option by one rule, Flags.dispatch's: it names the option meant, `--help`
--- among them, and how the verb is typed; and it exits 2 with nothing on standard output.
local function test_a_verb_refuses_a_mistyped_option_naming_the_one_meant_and_its_usage(tmp: string)
  verbs_fixture.write_tree(tmp)
  for verb, mistyped in pairs({ fix = "--hlep", docs = "--jsno", test = "--jbos", hash = "--hlp" }) do
    local refused = verbs_fixture.run(tmp, { verb, mistyped })
    local first = "cosmic: " .. verb .. ": no such option: " .. mistyped .. "; did you mean "
    assert(refused.code == 2 and refused.stdout == "" and refused.stderr:find(first, 1, true) == 1 and
        refused.stderr:find("; usage: cosmic " .. verb, 1, true) ~= nil, verb .. ": " .. refused.stdout .. refused.stderr)
  end
  local helped = verbs_fixture.run(tmp, { "fix", "--hlep" })
  assert(helped.stderr:find("did you mean --help?", 1, true) ~= nil, helped.stderr)
end

--- A negative number or span of time is a word of a verb's line, with no `--` before it.
local function test_a_verb_takes_a_negative_number_as_a_word(tmp: string)
  verbs_fixture.write_tree(tmp)
  local earlier = verbs_fixture.run(tmp, { "time", "add", "2026-01-31", "-1d" })
  assert(earlier.code == 0 and earlier.stdout == "2026-01-30\n", earlier.stdout .. earlier.stderr)
  local drawn = verbs_fixture.run(tmp, { "rand", "int", "--seed", "1", "-5", "-5" })
  assert(drawn.code == 0 and drawn.stdout == "-5\n", drawn.stdout .. drawn.stderr)
end

--- A verb whose line is its own to read (`todos`, which rebuilds a stale tool before it reads its line, and `bom`)
--- refuses an option in the form Flags.dispatch gives every other verb: `cosmic: <verb>: <why>; usage: <line>`.
local function test_a_verb_that_reads_its_own_line_refuses_it_as_the_others_do(tmp: string)
  verbs_fixture.write_tree(tmp)
  for _, verb in ipairs({ "todos", "bom" }) do
    local refused = verbs_fixture.run(tmp, { verb, "--zzqq" })
    local form = "^cosmic: " .. verb .. ": no such option: %-%-zzqq; usage: cosmic " .. verb .. " [^\n]+\n$"
    assert(refused.code == 2 and refused.stderr:find(form) ~= nil, verb .. ": " .. refused.stderr)
  end
end

--- Whether the tool these tests start is a checkout's own ([`tree.checkout`]): it is unsandboxed, where the
--- tool runs from its checkout's build directory, and is not in the sandbox, where that checkout is out of sight.
--- Only a tool that is no checkout's own skips internal.build.reboot, as a release does.
local function checkouts_own_tool(tmp: string): boolean
  local started = Test.cosmic({ "-e",
    'local Fs = require("cosmic.fs") local own = require("internal.build.tree").checkout(require("cosmic.store").meta(' ..
      '"built_from")) local _, _ = Fs.stdout:write(tostring(own ~= nil))' },
    { env = Test.environment(), cwd = tmp, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stdout) .. tostring(r.stderr))
  return r.stdout == "true"
end

--- `help <verb>` and `<verb> --help` read that verb's spec alone: the modules of the other verbs are not loaded.
--- On a tool that is no checkout's own, nor are internal.build.reboot and the build modules cmd/cosmic/docs.tl requires only
--- where it reads a projection or checks the tool is fresh.
local function test_one_verbs_help_loads_no_other_verb(tmp: string)
  local own = checkouts_own_tool(tmp)
  for slot, words in ipairs({ { "help", "hash" }, { "hash", "--help" } }) do
    local env = Test.environment()
    local dir = tmp .. "/prof-" .. tostring(slot)
    env["COSMIC_PROFILE"] = dir
    local started = Test.cosmic(words, { env = env, cwd = tmp, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(30) })
    local r = assert(Child.run(started.argv, started.options))
    assert(r.ok and (r.stdout or ""):find("cosmic hash", 1, true) ~= nil, tostring(r.stdout) .. tostring(r.stderr))
    local loaded = tool_fixture.loaded(dir)
    assert(loaded["cmd.cosmic.hash"] == true, "the profile names no load of cmd.cosmic.hash")
    -- Nor is another verb's overview, or the view of every module's docs: the page is this verb's one row.
    local absent: mut {string} = { "internal.build.test", "internal.build.test_selection", "internal.build.fix", "internal.build.lsp", "cmd.cosmic.sql", "cmd.cosmic.archive",
      "cmd.cosmic.cli", "cmd.cosmic.help.sql", "cosmic.doc", "internal.build.docs" }
    if not own then
      for _, name in ipairs({ "internal.build.reboot", "internal.build.rebuild", "internal.build.work", "internal.build.writer" }) do
        absent[#absent + 1] = name
      end
    end
    for _, name in ipairs(absent) do
      assert(loaded[name] ~= true, table.concat(words, " ") .. " loaded " .. name)
    end
  end
end

--- A verb that is not bare, fresh or `reads` asks internal.build.reboot's checkout check only of a tool that is a
--- checkout's own, so on any other `build` in a directory with no program loads no internal.build.reboot. A refused line
--- (exit 2) would load it all the same, for the stale-tool check after a refusal.
local function test_a_tool_of_no_checkout_loads_no_reboot(tmp: string)
  if checkouts_own_tool(tmp) then
    Test.skip("the tool is its checkout's own, which internal.build.reboot holds to that checkout")
  end
  local spec = assert(verb_list.find("build"))
  assert(not spec.bare and spec.fresh ~= true and spec.reads ~= true, "build no longer reaches the checkout check")
  local env = Test.environment()
  env["COSMIC_PROFILE"] = tmp .. "/prof"
  local started = Test.cosmic({ "build", "missing.tl" }, { env = env, cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  local said = r.stderr or ""
  assert(r.code == 5, tostring(r.code) .. ": " .. said:sub(-400))
  assert(said:find("no cmd/<name>/main.tl", 1, true), said:sub(-400))
  local loaded = tool_fixture.loaded(tmp .. "/prof")
  assert(loaded["internal.build.embed"] == true, "the profile names no load of internal.build.embed")
  assert(loaded["internal.build.reboot"] ~= true, "build loaded internal.build.reboot")
end

--- `-e` holds the tool to no tree and only says whether it is older than its checkout, which reads the checkout's
--- working database without internal.build.reboot ([`internal.build.fresh_tool`]), on any tool. A run of a file that
--- runs alone asks the checkout check of a checkout's own tool alone, so on any other it loads no reboot either.
local function test_a_run_held_to_no_checkout_loads_no_reboot(tmp: string)
  assert(Fs.write(tmp .. "/p.tl", "print(\"ran\")\n"))
  local own = checkouts_own_tool(tmp)
  for slot, words in ipairs({ { "-e", "print(\"ran\")" }, { "run", "p.tl" } }) do
    if slot == 1 or not own then
      local env = Test.environment()
      local dir = tmp .. "/prof-" .. tostring(slot)
      env["COSMIC_PROFILE"] = dir
      local started = Test.cosmic(words, { env = env, cwd = tmp, stdout = "capture", stderr = "capture",
        timeout_ns = Clock.seconds(30) })
      local r = assert(Child.run(started.argv, started.options))
      assert(r.ok and r.stdout == "ran\n", tostring(r.stdout) .. tostring(r.stderr))
      local loaded = tool_fixture.loaded(dir)
      assert(loaded["internal.build.reboot"] ~= true, table.concat(words, " ") .. " loaded internal.build.reboot")
    end
  end
end

--- Help keeps within a narrow terminal: its prose, its lists and its options. Only a usage, a command and an example,
--- which are typed as they stand, may be wider, and the list inside a list that `fix` has; a wide terminal changes nothing.
local function test_help_keeps_within_a_narrow_terminal(tmp: string)
  for _, words in ipairs({ { "help" }, { "help", "exit" }, { "help", "hash" }, { "help", "fix" }, { "help", "archive", "create" } }) do
    local wide = invoke.run(words, { cwd = tmp, env = {} })
    assert(wide.code == 0 and invoke.run(words, { cwd = tmp, env = { COLUMNS = "200" } }).stdout == wide.stdout)
    local ran = invoke.run(words, { cwd = tmp, env = { COLUMNS = "42" } })
    assert(ran.code == 0, ran.stderr)
    for line in ran.stdout:gmatch("[^\n]+") do
      assert(#line <= 42 or line:find("^  %S") ~= nil or line:find("^usage: ") ~= nil or
          (words[2] == "fix" and line:find("^    ") ~= nil), line)
    end
    -- Nothing is lost on the way.
    assert(ran.stdout:gsub("%s+", "") == wide.stdout:gsub("%s+", ""), ran.stdout)
  end
end
