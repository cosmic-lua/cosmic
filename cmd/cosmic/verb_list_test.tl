--- The verb registry (cmd/cosmic/verb_list.tl): each verb with a module
--- carries a `spec` that says what it is, its guide is a section of
--- doc/guides/quickstart.md, its tests are tests of the tree, and the verbs
--- listed are those its groups name (the prose of every verb is held in
--- cmd/cosmic/verbs_store_test.tl, which reads each one's help).

local Cli = require("cmd.cosmic.cli")
local Fs = require("cosmic.fs")
local verb_list = require("cmd.cosmic.verb_list")
local Test = require("cosmic.test")

--- The quickstart, cmd/cosmic and build are read for each verb's guide and
--- tests.
Test.policy{
  grants = {
    { path = "doc/guides/quickstart.md", letters = "r" },
    { path = "cmd/cosmic", letters = "r" },
    { path = "internal/build", letters = "r" },
  },
}

--- The verbs that run code -- a file, a chunk, `--version` -- which no
--- module of the list holds, and `help`, whose spec cmd/cosmic/help.tl holds
--- itself: the verbs [`Cli.groups`] names that the list has not.
local before <const> = { "run", "standalone", "eval", "version" }
local after <const> = { "help" }

local function test_every_listed_module_has_its_spec()
  for name, entry in pairs(verb_list.verbs) do
    local loader = entry.spec
    if loader ~= nil then
      local spec = loader()
      assert(spec.name == name, name .. ": its spec names " .. tostring(spec.name))
      local run: any = spec.run -- checked: any_use
      local bare: any = spec.bare -- checked: any_use
      assert(type(run) == "function", name .. ": no run")
      local takes: any = spec.takes -- checked: any_use
      assert(type(takes) == "string", name .. ": say what it takes")
      assert(type(bare) == "boolean", name .. ": say whether it is bare")
    end
  end
end

--- A verb that runs the line Flags.dispatch read (its spec's `parsed`) has no subcommands, which dispatch would
--- hand a subcommand's line for, and is typed by its name, the only verbs whose line dispatch reads.
local function test_a_verb_that_takes_the_read_line_has_no_subcommands()
  local taking = 0
  for name, entry in pairs(verb_list.verbs) do
    local loader = entry.spec
    if loader ~= nil and loader().parsed ~= nil then
      taking = taking + 1
      local command = entry.command()
      assert(command.subcommands == nil, name .. ": takes the read line, but has subcommands")
      assert(loader().fresh ~= true and loader().own_line ~= true, name .. ": reads its own line")
    end
  end
  assert(taking > 0, "some verb takes the line Flags.dispatch read")
end

local function test_a_name_is_listed_once()
  local seen: mut {string:boolean} = {}
  for _, spec in ipairs(verb_list.specs()) do
    assert(seen[spec.name] ~= true, spec.name .. " is listed twice")
    seen[spec.name] = true
  end
  for _, name in ipairs(before) do
    assert(seen[name] ~= true, name .. " runs code, not a listed module")
  end
  for _, name in ipairs(after) do
    assert(seen[name] ~= true, name .. " is not in the list")
  end
end

local function test_a_bare_verb_says_how_it_exits_and_why_it_is_uncased()
  for _, spec in ipairs(verb_list.specs()) do
    if spec.bare then
      local exits = spec.exits
      assert(exits ~= nil and exits:find("`" .. spec.name .. "`", 1, true) ~= nil,
        spec.name .. ": bare, so its exit codes are help's to state, starting with its name")
      assert(spec.passthrough ~= nil, spec.name .. ": bare, so verb_cases needs its reason")
    else
      assert(spec.exits == nil, spec.name .. ": not bare, so `cosmic help exit` covers it")
      assert(spec.passthrough == nil, spec.name .. ": not bare, so is cased")
    end
  end
end

local function test_the_verbs_with_a_spec_are_the_grouped_ones_not_code_or_help()
  local own: mut {string:boolean} = {}
  for _, name in ipairs(before) do
    own[name] = true
  end
  for _, name in ipairs(after) do
    own[name] = true
  end
  local want: mut {string} = {}
  for _, name in ipairs(verb_list.order) do
    local entry = assert(verb_list.verbs[name], name .. " is in verb_list.groups but not in verb_list.verbs")
    assert((entry.spec == nil) == (own[name] == true),
      name .. (if own[name] == true then ": runs code or is help, so has no spec" else ": has no spec" end))
    if own[name] ~= true then want[#want + 1] = name end
  end
  local got: mut {string} = {}
  for _, spec in ipairs(verb_list.specs()) do
    got[#got + 1] = spec.name
  end
  assert(table.concat(got, " ") == table.concat(want, " "),
    "specs answers the listed verbs in verb_list.order's order:\n  " .. table.concat(got, " ") .. "\n  " ..
      table.concat(want, " "))
end

local function test_the_groups_name_every_verb_once_and_nothing_else()
  local seen: mut {string:integer} = {}
  for _, group in ipairs(verb_list.groups) do
    for slot = 2, #group do
      seen[group[slot]] = (seen[group[slot]] or 0) + 1
    end
  end
  for name in pairs(verb_list.verbs) do
    assert(seen[name] == 1, name .. " is in " .. tostring((seen[name] or 0)) .. " groups of verb_list.groups")
  end
  for name in pairs(seen) do
    assert(verb_list.verbs[name] ~= nil, "verb_list.groups names " .. name .. ", which verb_list.verbs lacks")
  end
  assert(#Cli.order == #verb_list.order, "Cli.order is verb_list.order")
end

--- `cosmic help exit` gathers each bare verb's clause with the others', in the
--- order of [`Cli.order`], so a clause that leans on its neighbours ("instead", "likewise")
--- says something else there than in its own module.
local function test_a_spec_prose_stands_by_itself()
  for _, spec in ipairs(verb_list.specs()) do
    for _, prose in ipairs({ spec.takes, spec.exits or "" }) do
      for _, word in ipairs({ "instead", "likewise" }) do
        assert(not prose:find(word, 1, true),
          spec.name .. ": \"" .. word .. "\" leans on the verb before it in help")
      end
    end
  end
end

--- The words of an example line as a shell splits them: spaces apart,
--- and a word in single quotes kept whole.
local function example_words(line: string): {string}
  local words: mut {string} = {}
  local rest = line
  while true do
    rest = rest:gsub("^%s+", "")
    if rest == "" then break end
    local quoted, remaining = rest:match("^'([^']*)'(.*)$")
    if quoted ~= nil and remaining ~= nil then
      words[#words + 1] = quoted
      rest = remaining
    else
      local word, tail = rest:match("^(%S+)(.*)$")
      words[#words + 1] = assert(word)
      rest = tail or ""
    end
  end
  return words
end

--- Every verb's help shows at least one example, and each example's
--- options are ones the verb takes, so an example cannot name an option
--- that is gone.
local function test_every_verb_has_examples_its_options_take()
  local Flags = require("cosmic.flags")
  for _, verb in ipairs(Cli.order) do
    local command = assert(Cli.verbs[verb])
    local examples = command.examples or {}
    assert(#examples > 0, verb .. ": its help shows no example")
    for _, example in ipairs(examples) do
      assert(example.about ~= "", verb .. " " .. example.line .. ": says nothing of what it does")
      local words = example_words(example.line)
      -- A file run, `--standalone`, `-e` and `--version` read their own lines, with no spec.
      local spec = command.spec
      if spec ~= nil then
        local parsed, why = Flags.parse(words, 1, spec)
        assert(parsed ~= nil, verb .. " " .. example.line .. ": " .. why)
      end
    end
  end
end

--- A verb that runs at its tree's root is a listed verb: a key that names none would leave the verb it meant where it
--- was started.
local function test_every_tree_verb_is_listed()
  for name, kind in pairs(verb_list.tree_paths) do
    local entry = verb_list.verbs[name]
    assert(entry ~= nil and entry.spec ~= nil, name .. " runs at its tree's root but is no listed verb")
    assert(kind == "all" or kind == "rest" or kind == "named" or kind == "none", name .. ": " .. kind)
  end
end

--- Each verb's `guide` names a `## ` heading of doc/guides/quickstart.md,
--- outside a fenced block, whose section mentions `cosmic <name>`, or says
--- why the quickstart has none ("none: <why>").
local function test_each_verb_s_guide_is_a_quickstart_section_that_names_it()
  local quickstart = assert(Fs.read("doc/guides/quickstart.md"))
  local sections: mut {string:string} = {}
  local current: string? = nil
  local fenced = false
  for line in (quickstart .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^```") then fenced = not fenced end
    local heading = if not fenced then line:match("^## (.+)$") else nil end
    if heading ~= nil then
      current = heading
      sections[heading] = sections[heading] or ""
    elseif current ~= nil then
      sections[current] = (sections[current] or "") .. line .. "\n"
    end
  end
  for _, spec in ipairs(verb_list.specs()) do
    local guide = spec.guide
    if guide:sub(1, 5) == "none:" then
      assert(not guide:sub(6):match("^%s*$"), spec.name .. ": no guide, and no reason after \"none:\"")
    else
      local section = sections[guide]
      assert(section ~= nil, spec.name .. ": its guide \"" .. guide ..
          "\" is no `## ` heading of doc/guides/quickstart.md; name one, or \"none: <why>\"")
      assert(section:find("cosmic " .. spec.name, 1, true) ~= nil, spec.name .. ": the section \"" .. guide ..
          "\" never mentions `cosmic " .. spec.name .. "`; name the section that does, or \"none: <why>\"")
    end
  end
end

--- Each verb names at least one test module in `tests`, and each is a test
--- module of the tree, so a verb is never listed with nothing to hold it.
local function test_each_verb_s_tests_are_tests_of_the_tree()
  for _, spec in ipairs(verb_list.specs()) do
    assert(#spec.tests > 0, spec.name .. ": names no test module in `tests`")
    for _, test in ipairs(spec.tests) do
      local path = test:gsub("%.", "/") .. ".tl"
      assert(test:match("_test$") ~= nil and Fs.stat(path) ~= nil,
        spec.name .. ": its tests name " .. test .. ", which is no test module of the tree")
    end
  end
end

--- Each module of cmd/cosmic that assigns a spec (`<x>.spec = {` or
--- `<x>.<y>_spec = {` at the start of a line) is one cmd/cosmic/verb_list.tl
--- loads, so no verb is written and left with nothing to dispatch to it. `help`'s is the one
--- exception: cmd/cosmic/help.tl reads the table, so the table cannot load it, and dispatch asks it by name.
local function test_every_module_with_a_spec_is_listed()
  local listing = assert(Fs.read("cmd/cosmic/verb_list.tl"))
  for _, file in ipairs(assert(Fs.list("cmd/cosmic"))) do
    if file:match("%.tl$") ~= nil and file:match("_test%.tl$") == nil and file ~= "verb_list.tl" and file ~= "help.tl" then
      local text = assert(Fs.read("cmd/cosmic/" .. file))
      local module = "cmd.cosmic." .. file:sub(1, -4)
      for field in text:gmatch("\n[%w_]+%.([%w_]*spec) = {") do
        if field == "spec" or field:match("_spec$") ~= nil then
          assert(listing:find("require(\"" .. module .. "\")." .. field, 1, true) ~= nil,
            module .. " assigns `" .. field .. "`, but cmd/cosmic/verb_list.tl does not load it, " ..
              "so no verb dispatches to it: list it there")
        end
      end
    end
  end
end
