--- Test helpers for programs built on [`cosmic.flags`]. [`Testing.capture`] runs `main` and captures its output.
--- [`Testing.check`] verifies each command's help text: a summary line, valid examples with descriptions, and
--- existing `see` targets. [`Testing.words`] splits a command line held as text. Only tests require this module, so
--- program builds omit it.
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
  --- The exit status and output of a command run, with each stream's lines joined by "\n" ("" if empty).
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
    --- The program name as invoked on the command line, used in error messages.
    program: string
    --- The sections of the program's index: each command's `group` is one.
    --- Nil where the index has none.
    groups?: {string}
    --- The documentation value the program passes to [`Flags.dispatch`], or nil if it passes none to `dispatch`. A
    --- `see` entry may name one of its `topics` or "docs". If it sets `pages`, each command has a page there beyond
    --- its record's lines unless `plain` lists it. Because those pages come from the program's documentation, the
    --- test must declare `Test.policy { store_text = true }`.
    documented?: Flags.Documented
    --- Whether every command of the program has an example.
    examples?: boolean
    --- Whether every command of the program names something to read next in `see`.
    see?: boolean
    --- The commands whose records say all there is, with no page.
    plain?: {string: boolean}
    --- The commands that read their whole line themselves, without a spec (a file to run and its words). Their
    --- examples and their subcommands' examples are not parsed.
    own_lines?: {string: boolean}
  end
end

--- Splits `line` into words, as in a command example or a unit file's `ExecStart`. Words are split on spaces, except
--- words wrapped in single or double quotes. Quotes apply only around a whole word (`--name "x y"`, not
--- `--name="x y"`). Backslashes and `$` are literal, so a test of a line that may contain them refuses it first.
---
---     local parsed, why = Flags.parse(Testing.words("add 'two words'"), 2, spec)
---
--- Returns its words, in order; none for a blank line.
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

--- Returns an Io that discards all output, for tests that do not read command output.
function Testing.quiet(): Flags.Io
  return { out = function(_: string) end, err = function(_: string) end }
end

--- Runs `main` with an Io that records each line it writes, and returns its exit code and output.
function Testing.capture(main: function(io: Flags.Io): integer): Testing.Ran
  local out: mut {string} = {}
  local err: mut {string} = {}
  local code = main({
    out = function(line: string) out[#out + 1] = line end,
    err = function(line: string) err[#err + 1] = line end,
  })
  return { code = code, out = table.concat(out, "\n"), err = table.concat(err, "\n") }
end

--- The command that the last tried line ran.
local record Last
  --- The path of the command, "" for none.
  mut path: string
end

--- Returns a copy of `commands` for trial runs. Each command gets a `run` that records its path (its name after its
--- parent names) in `last` and does nothing else, and drops `see`, which [`check_lines`] reads. Commands listed in
--- `own_lines` keep every word after them, and none of their subcommands are tried.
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

--- Returns whether `commands` contains `name` and it has not moved.
local function holds(commands: {string: Flags.Command}, name: string): boolean
  local command = commands[name]
  return command ~= nil and command.moved == nil
end

--- Returns `typed` followed by `word`, or `typed` alone if `word` is empty.
local function joined(typed: string, word: string): string
  return if word ~= "" then typed .. " " .. word else typed end
end

--- Returns `words` followed by `more`.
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

--- The context [`check_lines`] needs for a command besides the command itself.
local record Level
  --- The command's name among `siblings`.
  name: string
  --- The sibling commands, including this one: either the program's commands or the parent command's subcommands.
  siblings: {string: Flags.Command}
  --- How the command is typed, starting with the program's name.
  typed: string
  --- The words that run it: `typed`, less the program's name.
  words: {string}
  --- The path [`tried`] gives it, or its parent command's path when the parent reads its own line.
  path: string
  --- What `see` may name besides siblings and "help": the program's topics and "docs" for top-level commands, or nil
  --- for subcommands, which [`Flags.dispatch`] reads without documentation.
  documented?: Flags.Documented
  --- Runs a line through [`Flags.dispatch`] with no-op commands. Returns the matched command's path, "" for help, or
  --- nil and why it refuses the line.
  try: function(words: {string}): string?, string
end

--- Checks `command` and each of its subcommands. Each must have an `about` line. Each example must say what it does
--- and run the command, a subcommand, or its help. Each `see` entry must name a sibling command, a topic, "docs", or
--- "help".
local function check_lines(command: Flags.Command, at: Level)
  local typed = at.typed
  if command.moved ~= nil then
    assert(command.moved ~= "", typed .. " does not say where it moved")
    return
  end
  assert((command.about or "") ~= "", typed .. " has no line of its own")
  local documented = at.documented
  for _, example in ipairs(command.examples or {}) do
    local line = joined(typed, example.line)
    assert(example.about ~= "", line .. ": does not say what it does")
    local words = Testing.words(example.line)
    local first = words[1] or ""
    if (command.typed or at.name) == "" then
      -- A command with no typed word leaves these to help, `docs` to the program's documentation, and another
      -- command's word to that command.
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
    assert(holds(at.siblings, other) or answered, typed .. " points at " .. other .. ", which is not a command or topic")
  end
end

--- Runs [`check_lines`] on each command in `commands` under `at`, and recursively on their subcommands.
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
      -- Dispatch raises here for subcommand errors that no line gets past, such as two subcommands typed alike.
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
  -- Each command keeps only its summary line, so none runs. Each is requested by its own name, which may be the word
  -- another command is typed as. A program's own `help` command would run when requesting another command's help, so
  -- it is included only for its own.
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

--- Checks each command in `commands` against the help rules and `checks`. Raises on the first failure, naming the
--- command as typed and what it lacks.
---
--- Every command and subcommand must follow these rules:
---
--- - It has an `about` line.
--- - Each example says what it does (which [`Flags.Example`] leaves optional) and is accepted by [`Flags.dispatch`]
---   to run the command, a subcommand, or the help of either.
--- - Each `see` entry names a sibling command, a topic, "docs" (when the program is `documented`), or "help".
---
--- Errors that [`Flags.dispatch`] raises on every line, such as two commands typed alike, raise here too, except
--- among the subcommands of a command that reads its own line. No command's `run` is called, and a command without
--- `run` passes. As `checks` asks, every top-level command in `commands` that has not moved (not subcommands) must
--- also have an example, an index section, something to read next, and a page.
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
  -- Example lines do not read pages, so pass only the program's topics.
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
