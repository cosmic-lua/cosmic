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
    --- The names a `see` may give besides the commands and "help": the
    --- program's topics.
    topics?: {string}
    --- Whether every command of the program has an example.
    examples?: boolean
    --- Whether every command of the program names something to read next in `see`.
    see?: boolean
    --- The page of the command `name` beyond its record's lines, or nil (or
    --- "") where it has none. Nil where the program's commands have no pages.
    page?: function(name: string): string?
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

--- The name in `commands` of the command the word `word` runs, by its name or
--- by the word it is typed as; nil for "", and for a word that names none.
local function named_by(commands: {string: Flags.Command}, word: string): string?
  if word == "" then return nil end
  local named = commands[word]
  -- A command typed another way is not run by its name.
  if named ~= nil and named.typed == nil then return word end
  for name, command in pairs(commands) do
    if command.typed == word then return name end
  end
  return nil
end

--- The command of `command`'s tree that the words of `words` from `from` run,
--- and the slot of its first word, as [`Flags.dispatch`] reads them: a word
--- that names a subcommand runs it, and a line that names none runs the
--- subcommand typed by no word, if there is one. Where the words name no
--- subcommand, the command whose subcommands they miss, and the slot of the word.
local function chosen(command: Flags.Command, words: {string}, from: integer): Flags.Command, integer
  local subcommands = command.subcommands
  if subcommands == nil then return command, from end
  local named = named_by(subcommands, words[from] or "")
  if named ~= nil then return chosen(subcommands[named]!, words, from + 1) end
  for _, sub in pairs(subcommands) do
    if sub.typed == "" then return chosen(sub, words, from) end
  end
  return command, from
end

--- `typed`, then `word` where the line holds one.
local function joined(typed: string, word: string): string
  return if word ~= "" then typed .. " " .. word else typed end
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
  --- The names `see` may give besides siblings and "help": the program's topics
  --- among its commands, and none among a command's subcommands, which
  --- [`Flags.dispatch`] reads with no topics.
  topics: {string: boolean}
  --- Whether it reads its whole line itself, so its examples are not parsed.
  own_line: boolean
end

--- Holds `command` and each of its subcommands to their lines: each has a line
--- of its own, each example says what it does and, unless `own_line`, is a line
--- the command takes, and each `see` names another command beside it, a topic or
--- "help".
local function check_lines(command: Flags.Command, at: Level)
  local typed = at.typed
  if command.moved ~= nil then
    assert(command.moved ~= "", typed .. " says nothing of where it went")
    return
  end
  assert((command.about or "") ~= "", typed .. " has no line of its own")
  for _, example in ipairs(command.examples or {}) do
    local line = joined(typed, example.line)
    assert(example.about ~= "", line .. ": says nothing of what it does")
    local words = Testing.words(example.line)
    if command.typed == "" then
      -- A command typed by no word runs only where the first word names no other and asks for no help, at any
      -- level: dispatch chooses it before it reads its own line.
      local first = words[1] or ""
      local helps = first == "--help" or first == "-h" or (first == "help" and at.siblings["help"] == nil)
      local other = named_by(at.siblings, first) or (if helps then first else nil end)
      assert(other == nil, line .. ": runs " .. tostring(other) .. ", not " .. at.name)
    end
    if not at.own_line then
      local runs, from = chosen(command, words, 1)
      assert(runs.subcommands == nil, line .. ": no such command: " .. (words[from] or ""))
      -- The words from where `rest` says are the command's own, read by no spec.
      local rest = runs.rest
      local kept = if rest ~= nil then rest(words, from) else nil end
      assert(kept == nil or kept >= from, line .. ": its rest begins before its first word")
      local options: mut {string} = {}
      for i = from, if kept ~= nil then kept - 1 else #words end do
        options[#options + 1] = words[i]!
      end
      local parsed, refused = Flags.parse(options, 1, runs.spec or {})
      assert(parsed ~= nil, line .. ": " .. refused)
    end
  end
  for _, other in ipairs(command.see or {}) do
    assert(other ~= at.name, typed .. " points at itself")
    assert(at.siblings[other] ~= nil or at.topics[other] == true or other == "help",
      typed .. " points at " .. other .. ", which is no command or topic")
  end
  local subcommands = command.subcommands
  for word, sub in pairs(subcommands or {}) do
    check_lines(sub, { name = word, siblings = subcommands!, typed = joined(typed, sub.typed or word),
      topics = {}, own_line = at.own_line })
  end
end

--- Holds each command of `commands` to the rules of help, and to what `checks`
--- asks, and raises at the first that falls short, naming it as it is typed and
--- what it lacks. Every command and subcommand has a line of its own (`about`);
--- each example says what it does, which [`Flags.Example`] leaves optional, and
--- is a line that runs the command, its subcommands and `rest` read as
--- [`Flags.dispatch`] reads them; and each `see` names another command beside
--- it, a topic of `checks` or "help". As `checks` asks, every command of
--- `commands` (not each subcommand) also has an example, a section of the index,
--- something to read next, and a page.
function Testing.check(commands: {string: Flags.Command}, checks: Testing.Checks)
  local groups: mut {string: boolean} = {}
  for _, group in ipairs(checks.groups or {}) do
    groups[group] = true
  end
  local topics: mut {string: boolean} = {}
  for _, topic in ipairs(checks.topics or {}) do
    topics[topic] = true
  end
  local plain = checks.plain or {}
  local own_lines = checks.own_lines or {}
  for name, command in pairs(commands) do
    local typed = joined(checks.program, command.typed or name)
    check_lines(command, { name = name, siblings = commands, typed = typed, topics = topics,
      own_line = own_lines[name] == true })
    if checks.examples == true then
      assert(#(command.examples or {}) > 0, typed .. " has no example")
    end
    if checks.groups ~= nil then
      assert(groups[command.group or ""] == true, typed .. " is in no section of the index")
    end
    if checks.see == true then
      assert(#(command.see or {}) > 0, typed .. " says nothing to read next")
    end
    local page = checks.page
    if page ~= nil and plain[name] ~= true then
      local text = page(name)
      assert(text ~= nil and text ~= "", typed .. " has no page")
    end
  end
end

return Testing
