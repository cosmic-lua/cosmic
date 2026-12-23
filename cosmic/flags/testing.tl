--- Tests of a program built on [`cosmic.flags`]: [`Testing.capture`] runs its
--- `main` with what it writes caught, and [`Testing.check`] holds each of its
--- commands to the rules of help: a line of its own, examples that say what they
--- do and that its options take, and `see` names that exist. Only tests require
--- it, so no program's build carries it. [`Testing.words`] splits a command
--- line a test holds as text.
---
---     local Testing = require("cosmic.flags.testing")
---     local ran = Testing.capture(function(io: Flags.Io): integer
---       return Flags.main({ "help" }, commands, "ledger", nil, io)
---     end)
---     assert(ran.code == 0, ran.err)
---     Testing.check(commands, { program = "ledger", examples = true })
--- @public

local Flags = require("cosmic.flags")

local record Testing
  --- What a command line answered and wrote: its exit status, and each
  --- stream's lines joined by "\n" ("" where it wrote none).
  record Ran
    --- The exit status `main` returned.
    code: integer
    --- The lines written to out.
    out: string
    --- The lines written to err.
    err: string
  end

  --- What [`Testing.check`] holds the commands to, beyond the rules every
  --- command meets.
  record Checks
    --- The program's name, as a line is typed after it, for the messages.
    program: string
    --- The sections of the program's index: each command's `group` is one.
    --- Nil where the index has none.
    groups?: {string}
    --- What the program gives [`Flags.dispatch`] of its documentation: a `see` may name one of its `topics`, or
    --- "docs", and where it names `pages`, each command has a page there beyond its record's lines, unless
    --- `plain` lists it. The pages are read from the program's documentation, so the test declares
    --- `Test.policy { store_text = true }`. Nil for a program that hands `dispatch` none.
    documented?: Flags.Documented
    --- Whether every command of the program has an example.
    examples?: boolean
    --- Whether every command of the program names something to read next in `see`.
    see?: boolean
    --- The commands whose records say all there is, with no page.
    plain?: {string: boolean}
    --- The commands that read their whole line themselves, with no spec (a
    --- file to run, and its words): their examples, and their subcommands', are
    --- not parsed.
    own_lines?: {string: boolean}
  end
end

--- The words of the command line `line`, as an example of a command or a
--- unit file's `ExecStart` writes one: split at spaces, but for a word that
--- single or double quotes hold whole. A quote counts only around a whole
--- word (`--name "x y"`, not `--name="x y"`), and a backslash or a `$` is
--- itself, so a test of a line that may hold one of these refuses it first.
---
---     local parsed, why = Flags.parse(Testing.words("add 'two words'"), 2, spec)
--- @param line the line, with no newline
--- @return its words, in order; none for a blank line
function Testing.words(line: string): {string}
  local words: mut {string} = {}
  local rest = line
  while true do
    rest = rest:gsub("^%s+", "")
    if rest == "" then return words end
    local quote = rest:sub(1, 1)
    local quoted, after: string?, string? = nil, nil
    if quote == "'" or quote == "\"" then
      quoted, after = rest:match("^" .. quote .. "([^" .. quote .. "]*)" .. quote .. "(.*)$")
    end
    if quoted ~= nil and after ~= nil and (after == "" or after:find("^%s") ~= nil) then
      words[#words + 1] = quoted
      rest = after
    else
      local word, more = rest:match("^(%S+)(.*)$")
      words[#words + 1] = word or rest
      rest = more or ""
    end
  end
end

--- Writes nowhere: the Io for a command line whose words a test does not
--- read.
function Testing.quiet(): Flags.Io
  return { out = function(_: string) end, err = function(_: string) end }
end

--- Runs `main` with an Io that keeps each line it writes, and returns what it
--- answered and wrote.
function Testing.capture(main: function(io: Flags.Io): integer): Testing.Ran
  local out: mut {string} = {}
  local err: mut {string} = {}
  local code = main({
    out = function(line: string) out[#out + 1] = line end,
    err = function(line: string) err[#err + 1] = line end,
  })
  return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
end

--- What the line tried last ran.
local record Last
  --- The path of the command, "" for none.
  mut path: string
end

--- `commands` as a line is tried on them: each with a `run` that puts its path, its name after those it is under,
--- in `last` and does nothing else, and with no `see`, which [`check_lines`] reads. One that `own_lines` lists keeps
--- every word after it, and none of its subcommands is tried.
local function tried(commands: {string: Flags.Command}, under: string, own_lines: {string: boolean},
                     last: Last): {string: Flags.Command}
  local out: mut {string: Flags.Command} = {}
  for name, command in pairs(commands) do
    local path = under .. "\0" .. name
    local function run(_: Flags.Parsed): integer
      last.path = path
      return 0
    end
    if own_lines[name] == true then
      out[name] = { typed = command.typed, moved = command.moved, run = run,
        rest = function(_: {string}, from: integer): integer? return from end }
    else
      local subcommands = command.subcommands
      out[name] = { ...command, see = {}, run = run,
        subcommands = if subcommands ~= nil then tried(subcommands, path, {}, last) else nil end }
    end
  end
  return out
end

--- Whether `commands` holds `name`, and it is not gone.
local function holds(commands: {string: Flags.Command}, name: string): boolean
  local command = commands[name]
  return command ~= nil and command.moved == nil
end

--- `typed`, then `word` where the line holds one.
local function joined(typed: string, word: string): string
  return if word ~= "" then typed .. " " .. word else typed end
end

--- `words`, then `more`.
local function followed(words: {string}, more: {string}): {string}
  local out: mut {string} = {}
  for _, word in ipairs(words) do
    out[#out + 1] = word
  end
  for _, word in ipairs(more) do
    out[#out + 1] = word
  end
  return out
end

--- What [`check_lines`] holds a command to besides the command itself.
local record Level
  --- The command's name among `siblings`.
  name: string
  --- The commands beside it, itself among them: those of the program, or its
  --- command's subcommands.
  siblings: {string: Flags.Command}
  --- How it is typed, after the program's name.
  typed: string
  --- The words that run it: `typed`, less the program's name.
  words: {string}
  --- The path [`tried`] gives it, or its command's where that one reads its whole line itself.
  path: string
  --- What `see` may name besides siblings and "help": the program's topics, and
  --- "docs", among its commands, and nil among a command's subcommands, which
  --- [`Flags.dispatch`] reads with no documentation.
  documented?: Flags.Documented
  --- What [`Flags.dispatch`] answers a line with, of commands that do nothing: the path of the one it
  --- runs, "" for help, or nil and why it refuses the line.
  try: function(words: {string}): string?, string
end

--- Holds `command` and each of its subcommands to their lines: each has a line
--- of its own, each example says what it does and is a line that runs the command,
--- or one below it, or shows its help, and each `see` names another command beside
--- it, a topic, "docs" or "help".
local function check_lines(command: Flags.Command, at: Level)
  local typed = at.typed
  if command.moved ~= nil then
    assert(command.moved ~= "", typed .. " says nothing of where it went")
    return
  end
  assert((command.about or "") ~= "", typed .. " has no line of its own")
  local documented = at.documented
  for _, example in ipairs(command.examples or {}) do
    local line = joined(typed, example.line)
    assert(example.about ~= "", line .. ": says nothing of what it does")
    local words = Testing.words(example.line)
    local first = words[1] or ""
    if (command.typed or at.name) == "" then
      -- Typed by no word, it leaves these to help, `docs` to the program's documentation, and a word that
      -- runs another command to that one.
      local other = first == "--help" or first == "-h" or (first == "help" and not holds(at.siblings, "help")) or
        (first == "docs" and documented ~= nil and not holds(at.siblings, "docs"))
      for name, sibling in pairs(at.siblings) do
        if first ~= "" and sibling.moved == nil and (sibling.typed or name) == first then
          other = true
        end
      end
      assert(not other, line .. ": runs " .. first .. ", not " ..
          (if at.name ~= "" then at.name else "the command of no name" end))
    end
    local ran, why = at.try(followed(at.words, words))
    assert(ran ~= nil, line .. ": " .. why)
    if ran ~= "" and ran ~= at.path and ran:sub(1, #at.path + 1) ~= at.path .. "\0" then
      error(line .. ": runs " .. ran:sub(2):gsub("%z", " ") .. ", not " .. at.path:sub(2):gsub("%z", " "))
    end
  end
  local topics = (documented and documented.topics) or {}
  for _, other in ipairs(command.see or {}) do
    assert(other ~= at.name, typed .. " points at itself")
    local answered = other == "help" or (other == "docs" and documented ~= nil) or topics[other] ~= nil
    assert(holds(at.siblings, other) or answered, typed .. " points at " .. other .. ", which is no command or topic")
  end
end

--- [`check_lines`] of each of `commands`, which are all under `at`, and of each one's subcommands.
local function check_level(commands: {string: Flags.Command}, at: Level, own_lines: {string: boolean}, whole: boolean)
  for name, command in pairs(commands) do
    local word = command.typed or name
    local level: Level = { ...at, name = name, siblings = commands, typed = joined(at.typed, word),
      words = if word ~= "" then followed(at.words, { word }) else at.words end,
      path = if whole then at.path else at.path .. "\0" .. name end }
    check_lines(command, level)
    local subcommands = command.subcommands
    if command.moved == nil and subcommands ~= nil then
      local own = whole or own_lines[name] == true
      -- Dispatch raises here for subcommands that none of their lines gets past, as two typed alike.
      if not own then
        local _, _ = Flags.dispatch({ "--help" }, 1, tried(subcommands, "", {}, { path = "" }), level.typed)
      end
      check_level(subcommands, { ...level, documented = nil }, {}, own)
    end
  end
end

--- Asserts that the command `name` of `commands` has a page: that its help says more than its record does.
local function check_page(commands: {string: Flags.Command}, name: string, typed: string, checks: Testing.Checks,
                          documented: Flags.Documented)
  -- Each holds its line alone, so none runs, and is asked for by its name, which may be the word another is typed as.
  -- A program's own `help` command would be run by the line that asks for another's help, so it is there only for its own.
  local asked: mut {string: Flags.Command} = {}
  for held, command in pairs(commands) do
    if command.moved == nil and (held ~= "help" or name == "help") then
      asked[held] = { about = command.about }
    end
  end
  local line = if name == "help" then { "help", "--help" } else { "help", name } end
  local shown, why = Flags.dispatch(line, 1, asked, checks.program, documented)
  assert(shown ~= nil, typed .. ": " .. tostring(why))
  assert(shown.help ~= Flags.help(asked[name]!, joined(checks.program, name), documented.width), typed .. " has no page")
end

--- Holds each command of `commands` to the rules of help, and to what `checks`
--- asks, and raises at the first that falls short, naming it as it is typed and
--- what it lacks. Every command and subcommand has a line of its own (`about`);
--- each example says what it does, which [`Flags.Example`] leaves optional, and
--- is a line that [`Flags.dispatch`] takes, to run the command, one of its
--- subcommands or the help of either; and each `see` names another command
--- beside it, a topic, "docs" where the program is `documented`, or "help". What
--- [`Flags.dispatch`] raises for on every line, as two commands typed alike, raises
--- here, but among the subcommands of a command that reads its own line. No command's `run` is called, and one that has none passes. As
--- `checks` asks, every command of `commands` that is not gone (nor each
--- subcommand) also has an example, a section of the index, something to read
--- next, and a page.
function Testing.check(commands: {string: Flags.Command}, checks: Testing.Checks)
  local groups: mut {string: boolean} = {}
  for _, group in ipairs(checks.groups or {}) do
    groups[group] = true
  end
  local documented = checks.documented
  local plain = checks.plain or {}
  local own_lines = checks.own_lines or {}
  local last: Last = { path = "" }
  local held = tried(commands, "", own_lines, last)
  -- A line of an example reads no page, so the pages are not named: a program's topics alone are held.
  local topics: Flags.Documented? = if documented ~= nil then { topics = documented.topics } else nil end
  local function try(words: {string}): string?, string
    last.path = ""
    local answered, why = Flags.dispatch(words, 1, held, checks.program, topics)
    if answered == nil then return nil, tostring(why) end
    return last.path, ""
  end
  assert(try({ "--help" }))
  check_level(commands, { name = "", siblings = commands, typed = checks.program, words = {}, path = "",
    documented = documented, try = try }, own_lines, false)
  for name, command in pairs(commands) do
    local typed = joined(checks.program, command.typed or name)
    if checks.examples == true and command.moved == nil then
      assert(#(command.examples or {}) > 0, typed .. " has no example")
    end
    if checks.groups ~= nil and command.moved == nil then
      assert(groups[command.group or ""] == true, typed .. " is in no section of the index")
    end
    if checks.see == true and command.moved == nil then
      assert(#(command.see or {}) > 0, typed .. " says nothing to read next")
    end
  end
  if documented ~= nil and documented.pages ~= nil then
    for name, command in pairs(commands) do
      if plain[name] ~= true and command.moved == nil then
        check_page(commands, name, joined(checks.program, command.typed or name), checks, documented)
      end
    end
  end
end

return Testing
