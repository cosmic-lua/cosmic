--- A command line's options and the words among them. A spec lists each option and whether it takes a value.
--- Everything else that begins with "-" is refused, so a mistyped option is never read as a path. A program whose
--- first word is a command (`ledger report <file>`) reads it with [`Flags.dispatch`], which passes each command the
--- words after it. `Flags.parse(argv, 1, spec)` reads no command and would take "report" for the file.
--- `cosmic docs Flags.dispatch` shows such a program whole.
---
--- The command line is the `{string}` handed to a program's entry point (`return function(argv: {string}): integer`):
--- the words after the program's name. Slot 0, where the runtime puts the name, is not read. A function that prints
--- the name, as [`Flags.dispatch`] does in help, takes it as its own argument.
---
---     local got, why = Flags.parse(argv, 2, { ["--check"] = false, ["--jobs"] = true })
---     -- prog fix --check --jobs 4 a.tl
---     --   => got.set["--check"] == true, got.values["--jobs"] == "4", got.words = { "a.tl" }
---
--- An option that takes no value is read from `set`, and one that takes a value is read from `values` (or `all` when
--- it may be repeated).
---
--- A spec may describe its options rather than only list them, such as
--- `{ ["--jobs"] = { value = "n", about = "run n at once" } }`. [`Flags.help`] writes a command's help from those
--- descriptions. [`Flags.dispatch`] reads a command first (such as `prog build --jobs 4`), parses the rest with that
--- command's spec, and returns the help for `--help` from the same descriptions. A [`Flags.Documented`] adds what a
--- program's help holds beyond its commands (topics, group order, and text around its index) for both
--- [`Flags.dispatch`] and [`Flags.program_help`]. [`Flags.main`] runs a program's command line with them, writes its
--- help and refusals, and returns its exit status.
---
--- A test of such a program requires [`cosmic.flags.testing`]. It runs `main` with its output captured and checks
--- each command against the help rules.

local Distance = require("internal.cosmic.distance")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local source_run = require("internal.cosmic.source_run")
local type Doc = require("cosmic.doc")
local type Stream = require("cosmic.stream")

--- Standard input kept in a file of its own, made by [`Flags.spool`], for what opens a file by its path (a
--- SQLite database, an executable) where "-" is given. Held in a `<close>` local, it removes the file as
--- the block ends.
local class Spool
  --- The file that holds the bytes.
  path: string
  --- The directory made for it, removed with it.
  mut dir: string

  --- Removes the file and its directory. Safe to call more than once.
  function close(self)
    if self.dir == "" then return end
    local _, _ = Fs.remove_tree(self.dir)
    self.dir = ""
  end

  function __close(self)
    self:close()
  end
end

local record Flags
  type Spool = Spool

  --- One option described, for a spec to name and [`Flags.help`] to show.
  record Option
    --- What its value is called in help ("n", "path"), for an option
    --- that takes one; nil for one that takes none.
    value?: string
    --- One line on what it does.
    about?: string
    --- Whether the line must give it: [`Flags.parse`] refuses a line
    --- without it, and [`Flags.help`] marks it. An empty value
    --- (`--out=`) counts as given.
    required?: boolean
    --- Other spellings of the option (`{ "-r" }` for "--raw"). A line may give any of them;
    --- [`Flags.Parsed`] holds the option under its spec name alone, and help shows them on its row,
    --- one-dash spellings first ("-r, --raw"). An alias that is no option, that names another option,
    --- or that is "-h" or "--help" raises.
    aliases?: {string}
    --- The values the option takes, for one that takes a value. [`Flags.parse`] refuses any other
    --- ("--level takes L, M, Q or H, not Z"), and help lists them after what the option does.
    choices?: {string}
    --- Requires the value to be a whole number within the range's bounds. [`Flags.parse`] refuses any other value
    --- ("-n takes a whole number from 1 to 100, not 0") and stores it in [`Flags.Parsed`]'s `integers`. Help shows
    --- the bounds.
    integer?: Range
    --- The value used when the line omits an option that takes a value. [`Flags.parse`] puts it in `values` (and
    --- `integers`), not in `all` or `given`, which hold what the line gave. Help shows it ("default: M"). A value
    --- that the option's `choices` or `integer` refuses, or a default on a `required` option, raises.
    default?: string
    --- Where a removed option moved, for a line that still gives it. [`Flags.parse`] refuses the option with this
    --- text after its name ("no such option: --read; `prog read` reads one back"), and help leaves the option out.
    moved?: string
    --- Allows "-" in place of a file as the option's value: "input" for standard input, or "output" for standard
    --- output. The command reads or writes it with [`Flags.read`], [`Flags.reader`] or [`Flags.write`], and help
    --- notes it ("-: standard input").
    dash?: Dash
  end

  --- What "-" stands for as an [`Option`]'s value: standard input or standard output.
  enum Dash
    "input"
    "output"
  end

  --- The bounds of a whole number an option takes, each inclusive; no bound where nil.
  record Range
    --- The least whole number taken.
    min?: integer
    --- The greatest whole number taken.
    max?: integer
  end

  --- What a command line held.
  record Parsed
    --- Each option given that takes no value.
    set: mut {string:boolean}
    --- Each option given with a value, by name; the last one given wins. An option the line does
    --- not give holds its `default`, where its spec gives one.
    values: mut {string:string}
    --- The value of each option in `values` whose spec marks it as an `integer`, parsed as an integer.
    integers: mut {string:integer}
    --- Each option given with a value, by name: every value it was
    --- given, in order, for an option that may be repeated.
    all: mut {string: mut {string}}
    --- Every option given, by name, in order, with one entry per occurrence. Use this to count repeats or check which
    --- option came first.
    given: mut {string}
    --- How many `words` appeared before each entry in `given`. A command reads this to tie an option to the word it
    --- follows (`prog a.txt --as csv b.txt`).
    after: mut {integer}
    --- Every other word, in order.
    words: mut {string}
    --- The unread words the command keeps for itself, in order. [`Flags.dispatch`] sets this for a command that
    --- defines `rest` on [`Flags.Command`]. It is nil for other commands and from [`Flags.parse`].
    mut rest?: {string}
  end

  --- What [`Flags.dispatch`] did.
  record Dispatched
    --- The exit status: what the command's `run` returned, or 0 when
    --- help was asked for instead.
    code: integer
    --- The help asked for, for the caller to print; "" when a command
    --- ran.
    help: string
  end

  --- An example command line to show in a command's help.
  record Example
    --- What follows the command's name on the line ("--jobs 4 src");
    --- "" for the command alone.
    line: string
    --- One line on what that does; "" to show the line alone.
    about: string
  end

  --- One command [`Flags.dispatch`] can run.
  record Command
    --- The options the command takes, as [`Flags.parse`] reads a spec;
    --- none when nil.
    spec?: {string:boolean | Option}
    --- One line on what the command does, for help.
    about?: string
    --- What follows the command in its usage line ("[options] <file>"),
    --- for help; "[options]" when nil and the command takes any.
    usage?: string
    --- Lines to type, each with what it does, for help to show under
    --- "examples:" in the order given; none when nil.
    examples?: {Example}
    --- Names of other commands or topics to list under "see also:" in help, in the order given; none when nil.
    --- [`Flags.dispatch`] raises if a name is neither another command (including "help") nor one of its
    --- [`Flags.Topic`]s.
    see?: {string}
    --- The help section the command is listed under ("Reports"). When nil or "", it appears under "commands:", or
    --- under "other commands:" if another command names a section.
    group?: string
    --- The word that runs the command when it is not its name in `commands`: an option's spelling ("--version"), or
    --- "" for the fallback command that runs when the first word matches no other command. That unmatched first word
    --- becomes the command's own first word (such as a file to run). [`Flags.dispatch`] raises if two commands are
    --- typed the same way.
    typed?: string
    --- Returns the index in `argv` where the command's own words begin (not parsed by any spec), such as arguments
    --- for a program it starts whose options are not its own. It receives `argv` and the index `from` of the first
    --- word after the command, and returns nil when there are none. Those words become `rest` in the value passed to
    --- `run`.
    rest?: function(argv: {string}, from: integer): integer?
    --- Subcommands of this command, keyed by name (`time add`, `cache clean`), each with its own `spec`, `usage`,
    --- `about` and `run`. [`Flags.dispatch`] runs the subcommand named after this command, parses the line with its
    --- spec alone, and reports errors with its usage. Both `prog help cmd sub` and `prog cmd sub --help` show its
    --- help. This command's help lists subcommands under "commands:", and its usage defaults to `<a|b> ...`. A
    --- command with subcommands must have at least one and no `spec` or `rest` of its own, or [`Flags.dispatch`]
    --- raises. Nil when the command has no subcommands.
    subcommands?: {string:Command}
    --- Hides a command that the program starts itself or keeps for a script. It still runs and responds to `--help`,
    --- but the program's help, its parent's help and usage, and the names a refusal lists leave it out.
    hidden?: boolean
    --- Where a removed command moved, for a line that still names it. [`Flags.dispatch`] refuses the command with
    --- this text after its name ("no such command: draw; `prog rand` draws one"), and help and usage leave it out.
    --- Such a command needs no other field, and none is read.
    moved?: string
    --- Runs the command with the parsed line and returns its exit status. Nil for a command that is only described
    --- (such as the `cosmic` verbs in cmd/cosmic/cli.tl), which [`Flags.dispatch`] refuses to run.
    run?: function(Parsed): integer
  end

  --- A help page that is not a command ("pairing", "exit"). `prog help pairing` prints it, and the program's index
  --- lists it under "topics:".
  record Topic
    --- One line on what it covers, for the index and the page's first
    --- line.
    about?: string
    --- The page: paragraphs, printed as written, so already wrapped.
    text?: string
    --- The name of a guide to use as the page in place of `text` (for example, `pairing` for
    --- `doc/guides/pairing.md`), carried by the program like every public guide of its project. [`Flags.dispatch`]
    --- reads it from the program's documentation and refuses `help` for the topic if no such guide exists. It raises
    --- if a topic sets both `text` and `guide`, or if `guide` is "" or contains "." or "/". [`Flags.topic_help`] does
    --- not read guides.
    guide?: string
    --- Names of commands and topics to list under "see also:" at the end of the page, in the order given; none when
    --- nil. [`Flags.dispatch`] raises if a name is neither a command nor a topic.
    see?: {string}
  end

  --- What [`Flags.dispatch`] reads of the program's documentation when commands are documented in doc comments, which
  --- the build indexes and the built program carries. When this record is passed, even empty, the program handles
  --- `docs`.
  record Documented
    --- The module whose record documents the commands: the doc comment on its field `add` is the page of the command
    --- `add`, shown after what [`Flags.help`] writes. The record may be the commands themselves, with each field a
    --- [`Flags.Command`], which the program then passes to [`Flags.dispatch`] by name. A command with no matching
    --- field gets only the [`Flags.help`] text, as does every command when the documentation holds no such module.
    ---
    --- A built program carries and documents any module under its own `cmd/<name>/` (other than a test or an example)
    --- whether its main requires it or not. It carries other modules when its main requires them, and documents any
    --- carried module that any module may require. It also carries and documents a module named by a string `pages`
    --- field (`{ pages = "commands" }`) in a carried module, except a test, an example, a module under `internal/`,
    --- or a module under another program's `cmd/<name>/`.
    ---
    --- The build follows that string through locals, fields, and modules reached by `require`
    --- (`{ pages = Names.pages }`). It does not follow function arguments, return values, loops, non-literal indexes,
    --- or strings built from other strings, and carries no module for those.
    pages?: string
    --- The titles of the program's help sections ([`Flags.Command`]'s `group`), in display order. Any unlisted title
    --- follows in order by title. When nil, all sections appear in order by title.
    groups?: {string}
    --- The command names in the order to list them within their sections. Any unlisted command follows in order by
    --- name. When nil, all commands appear in order by name.
    order?: {string}
    --- Whether the program's help lists each command by its full usage line from [`Flags.help`] ("prog count
    --- [options] <file>") instead of its name.
    usages?: boolean
    --- What the program's help opens with, in place of its usage line.
    before?: string
    --- What the program's help ends with, in place of the lines that say how to read more.
    after?: string
    --- The program's topics, keyed by the word `help` takes for each, listed under "topics:" after the commands. A
    --- topic's page may be one of the program's guides ([`Flags.Topic`]'s `guide`). A topic name raises if it is "",
    --- "help", "docs", starts with "-", or matches a command's name or `typed` word. A program with a command named
    --- "help" handles `prog help` itself, so [`Flags.dispatch`] does not print topics for it; that command can use
    --- [`Flags.topic_help`].
    topics?: {string:Topic}
    --- Maximum line width in columns (at least 1) for a command's examples, its options, and the index, laid out as
    --- [`Flags.help`] lays out examples. When nil, examples wrap to 80 columns and the rest are not wrapped.
    --- `before`, `after`, and a topic's text are printed as written.
    width?: integer
  end

  --- Output streams for a command: `out` for normal output and `err` for errors. [`Flags.std_io`] returns the
  --- standard streams. A test passes functions that capture the lines.
  record Io
    --- Writes a line of output.
    out: function(line: string)
    --- Writes a line of error output.
    err: function(line: string)
  end

  --- Ends a command: reports `why` and returns an exit code.
  type Verdict = function(why: string): integer

  --- The three verdicts returned by [`Flags.verdicts`].
  record Verdicts
    --- Writes `why` to `err` and returns [`Flags.FAILED`].
    failed: Verdict
    --- Writes `why` to `err` and returns [`Flags.REFUSED`].
    refused: Verdict
    --- Writes `why` to `err` and returns [`Flags.UNDONE`].
    undone: Verdict
  end

  --- The exit code of a command that failed: 1.
  FAILED: integer
  --- The exit code for a refused command line: 2. For example, [`Flags.dispatch`] uses it for a word that names no
  --- command.
  REFUSED: integer
  --- The exit code of a command that could not complete its work: 5. Examples are an unreadable or unwritable file, a
  --- failed request, or refused input data. [`Flags.FAILED`] means "no" (not found, or a check that did not pass).
  --- This code means "could not tell".
  UNDONE: integer
end

Flags.FAILED = 1
Flags.REFUSED = 2
Flags.UNDONE = 5

--- Whether `word`, the word after an option that takes a value, looks
--- like an option rather than a value: it begins with "-", and is
--- neither a lone "-" nor a number ("-1", "-0.5").
local function looks_like_option(word: string): boolean
  return word:sub(1, 1) == "-" and word ~= "-" and tonumber(word) == nil
end

--- Whether the option a spec entry describes takes a value.
local function takes_value(entry: boolean | Flags.Option): boolean
  if entry is boolean then
    return entry
  end
  return entry.value ~= nil
end

--- Whether the option a spec entry describes must be given.
local function is_required(entry: boolean | Flags.Option): boolean
  if entry is boolean then
    return false
  end
  return entry.required == true
end

--- Returns the phrase describing `range` for help and refusal messages: "a whole number from 1 to 9", "a whole
--- number, at least 1", "a whole number, at most 9", or "a whole number".
local function range_text(range: Flags.Range): string
  local min, max = range.min, range.max
  if min ~= nil and max ~= nil then
    return "a whole number from " .. tostring(min) .. " to " .. tostring(max)
  elseif min ~= nil then
    return "a whole number, at least " .. tostring(min)
  elseif max ~= nil then
    return "a whole number, at most " .. tostring(max)
  end
  return "a whole number"
end

--- Checks `value` against the `choices` or `integer` rule of option `name`. Returns a refusal message on mismatch, or
--- "" when accepted. For an `integer` option, also returns the parsed integer.
local function refusal_of(name: string, entry: Flags.Option, value: string): string, integer?
  local shown = if value == "" then "\"\"" else value end
  local choices = entry.choices
  if choices ~= nil then
    local found = false
    for _, choice in ipairs(choices) do
      if choice == value then found = true end
    end
    if not found then
      return name .. " takes " .. String.listed(choices, "or") .. ", not " .. shown, nil
    end
  end
  local range = entry.integer
  if range ~= nil then
    local number = math.tointeger(tonumber(value))
    if number == nil or value:find("^[+-]?%d+$") == nil or (range.min ~= nil and number < range.min) or
        (range.max ~= nil and number > range.max) then
      return name .. " takes " .. range_text(range) .. ", not " .. shown, nil
    end
    return "", number
  end
  return "", nil
end

--- Returns at most three entries from `names` that a mistyped `word` most likely meant, likeliest first, or none when
--- nothing is near. [`Flags.parse`] and [`Flags.dispatch`] use this rule for their "did you mean" refusals, and a
--- program can use it to word its own. A name is near when:
---
--- - `word` is a shorter prefix of it ("rep" for "report"); or
--- - it is within reach by edit distance: the fewest byte insertions, deletions, replacements, or adjacent-pair swaps
---   that turn one into the other. Reach grows with `word`'s length in characters without leading dashes: none under
---   3, then 1, 2 from 8, and 3 from 12. So "biuld" is near "build", "--chek" is near "--check", and "ab" is not near
---   "ac".
---
--- An exact match to `word` comes first, then names that start with `word`, then the rest by distance. Ties break by
--- shorter length, then by name. A duplicate name is returned once.
---
---     Flags.nearest("stauts", { "start", "status", "stash" })  -- => { "status" }
---
--- `names` lists the valid names.
function Flags.nearest(word: string, names: {string}): {string}
  local bare = word:gsub("^%-+", "")
  local reach = Distance.reach(bare)
  local record Near
    name: string
    rank: integer
  end
  local near: mut {Near} = {}
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    if seen[name] == nil then
      seen[name] = true
      if name == word then
        near[#near + 1] = { name = name, rank = 0 }
      elseif word ~= "" and #name > #word and name:sub(1, #word) == word then
        near[#near + 1] = { name = name, rank = 1 }
      elseif reach > 0 then
        local far = Distance.between(word, name, reach)
        if far <= reach then
          near[#near + 1] = { name = name, rank = far + 1 }
        end
      end
    end
  end
  table.sort(near, function(a: Near, b: Near): boolean
    if a.rank ~= b.rank then return a.rank < b.rank end
    if #a.name ~= #b.name then return #a.name < #b.name end
    return a.name < b.name
  end)
  local out: mut {string} = {}
  for slot, found in ipairs(near) do
    if slot > 3 then break end
    out[slot] = found.name
  end
  return out
end

--- Returns the "did you mean" suffix for a mistyped `word` using [`Flags.nearest`] on `names`: "; did you mean
--- build?", or "; did you mean one of build, built?". Returns "" when no name is near.
---
---     Flags.meant("biuld", { "build", "test" })  -- => "; did you mean build?"
---
--- `names` lists the valid names.
function Flags.meant(word: string, names: {string}): string
  local found = Flags.nearest(word, names)
  if #found == 0 then
    return ""
  elseif #found == 1 then
    return "; did you mean " .. found[1] .. "?"
  end
  return "; did you mean one of " .. table.concat(found, ", ") .. "?"
end

--- Returns a sorted copy of `names`.
local function sorted(names: {string}): {string}
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

--- The keys of `map`, in no order.
local function keys<V>(map: {string:V}): {string}
  local out: mut {string} = {}
  for key in pairs(map) do
    out[#out + 1] = key
  end
  return out
end

--- Implements [`Flags.parse`] and is also called by [`Flags.dispatch`]. `also` lists extra option names not in `spec`
--- (such as "--help") to include in "did you mean" suggestions. `listed` is the suffix appended to a refusal when no
--- option is near.
local function read(argv: {string}, from: integer, spec: {string:boolean | Flags.Option},
                    also: {string}, listed?: string): (Flags.Parsed) | (nil, Failure)
  local function nameable(name: string): boolean
    return name:sub(1, 1) == "-" and name ~= "-" and name ~= "--" and name:find("=", 2, true) == nil
  end
  -- Maps each option name a command line may give to its spec name.
  local named: mut {string:string} = {}
  for name in pairs(spec) do
    if not nameable(name) then
      error("flags: " .. name .. " is not an option a spec can name", 3)
    end
    named[name] = name
  end
  for name, entry in pairs(spec) do
    if entry is Flags.Option then
      if entry.value == "" then
        error("flags: " .. name .. "'s value name is empty", 3)
      end
      if (entry.choices ~= nil or entry.integer ~= nil or entry.default ~= nil) and entry.value == nil then
        error("flags: " .. name .. " has choices, an integer range or a default, and takes no value", 3)
      end
      if entry.choices ~= nil and #entry.choices == 0 then
        error("flags: " .. name .. "'s choices are empty", 3)
      end
      if entry.choices ~= nil and entry.integer ~= nil then
        error("flags: " .. name .. " has both choices and an integer range", 3)
      end
      local range = entry.integer
      if range ~= nil and range.min ~= nil and range.max ~= nil and range.min > range.max then
        error("flags: " .. name .. "'s integer range is empty", 3)
      end
      if entry.dash ~= nil and entry.value == nil then
        error("flags: " .. name .. " reads or writes \"-\", and takes no value", 3)
      end
      if entry.default ~= nil and entry.required == true then
        error("flags: " .. name .. " is required and has a default", 3)
      end
      local default = entry.default
      if default ~= nil and refusal_of(name, entry, default) ~= "" then
        error("flags: " .. name .. "'s default " .. default .. " is not a value it takes", 3)
      end
      for _, alias in ipairs(entry.aliases or {}) do
        if alias == "-h" or alias == "--help" then
          error("flags: " .. name .. "'s alias " .. alias .. " is reserved for help and cannot be an alias: `Flags.dispatch` handles it, " ..
              "and `Flags.asks_help` says whether a line that `Flags.parse` reads gives it", 3)
        end
        if not nameable(alias) or named[alias] ~= nil then
          error("flags: " .. name .. "'s alias " .. alias .. " is not an option of its own", 3)
        end
        named[alias] = name
      end
    end
  end
  local known: mut {string} = {}
  for name, spec_name in pairs(named) do
    local entry = spec[spec_name]
    if not (entry is Flags.Option and entry.moved ~= nil) then known[#known + 1] = name end
  end
  for _, name in ipairs(also) do
    known[#known + 1] = name
  end
  local function unknown(word: string, shown: string): string
    local meant = Flags.meant(word, known)
    return "no such option: " .. shown .. (if meant ~= "" then meant else listed or "" end)
  end
  -- True when the spec names an option that begins with a digit ("-1"); then such words are parsed as options.
  local digits = false
  for name in pairs(named) do
    if name:match("^%-%d") ~= nil then digits = true end
  end
  local parsed: Flags.Parsed = { set = {}, values = {}, integers = {}, all = {}, given = {}, after = {}, words = {} }
  local cursor: integer = from
  local function flag(name: string)
    parsed.set[name] = true
    parsed.given[#parsed.given + 1] = name
    parsed.after[#parsed.after + 1] = #parsed.words
  end
  -- Records the value of `name`: `value` when attached to the same word, or the next word when it does not look like
  -- an option. `same` is the separator used to attach a value in one word, shown in refusal messages. `typed` is how
  -- the command line spelled `name` (the name or an alias), also for refusal messages.
  local function valued(name: string, value: string?, same: string, typed: string): string
    if value == nil then
      cursor = cursor + 1
      value = argv[cursor]
      if value == nil then
        return typed .. " needs a value"
      elseif looks_like_option(value) and (digits or value:match("^%-%d") == nil) then
        return typed .. " needs a value, not " .. value .. "; give one that " ..
          "begins with \"-\" as " .. typed .. same .. value
      end
    end
    local entry = spec[name]
    if entry is Flags.Option then
      local why, number = refusal_of(typed, entry, value)
      if why ~= "" then
        return why
      end
      if number ~= nil then parsed.integers[name] = number end
    end
    parsed.values[name] = value
    local list = parsed.all[name]
    if list == nil then
      parsed.all[name] = { value }
    else
      list[#list + 1] = value
    end
    parsed.given[#parsed.given + 1] = name
    parsed.after[#parsed.after + 1] = #parsed.words
    return ""
  end
  -- Returns whether `word` is a multi-letter single-dash option named whole in the spec with a value after "="
  -- ("-std=c99"), rather than a cluster like "-n=3".
  local function whole(word: string): boolean
    local name = word:match("^(%-[^=]+)=")
    return name ~= nil and #name > 2 and named[name] ~= nil
  end
  local options = true
  while argv[cursor] ~= nil do
    local word = argv[cursor]
    if not options or word == "-" or word:sub(1, 1) ~= "-" or (not digits and word:match("^%-%d") ~= nil) then
      parsed.words[#parsed.words + 1] = word
    elseif word == "--" then
      options = false
    elseif word:sub(2, 2) == "-" or named[word] ~= nil or whole(word) then
      if word:sub(1, 3) == "--=" then
        return nil, Failure.new("no such option: " .. word .. "; an option's name goes before the \"=\"")
      end
      local typed, value = word:match("^(%-%-?[^=]+)=(.*)$")
      if typed == nil then typed = word end
      local name = named[typed] or typed
      local entry = spec[name]
      if entry == nil then
        return nil, Failure.new(unknown(name, name))
      elseif entry is Flags.Option and entry.moved ~= nil then
        return nil, Failure.new("no such option: " .. typed .. "; " .. entry.moved)
      elseif takes_value(entry) then
        local trouble = valued(name, value, if #typed > 2 then "=" else "" end, typed)
        if trouble ~= "" then
          return nil, Failure.new(trouble)
        end
      elseif value ~= nil then
        return nil, Failure.new(typed .. " takes no value")
      else
        flag(name)
      end
    elseif named[word:sub(1, 2)] == nil then
      return nil, Failure.new(unknown(word, word))
    else
      local at = 2
      while at <= #word do
        local letter = word:sub(at, at)
        local typed = "-" .. letter
        local name = named[typed] or typed
        local entry = spec[name]
        if letter == "=" then
          return nil, Failure.new("-" .. word:sub(at - 1, at - 1) .. " takes no value")
        elseif not letter:match("^%w$") then
          return nil, Failure.new(unknown(word, word))
        elseif entry == nil then
          return nil, Failure.new(unknown(word, typed .. " in " .. word))
        elseif entry is Flags.Option and entry.moved ~= nil then
          return nil, Failure.new("no such option: " .. typed .. "; " .. entry.moved)
        elseif takes_value(entry) then
          local rest = word:sub(at + 1)
          local trouble = valued(name, if rest ~= "" then rest else nil end, "", typed)
          if trouble ~= "" then
            return nil, Failure.new(trouble)
          end
          break
        end
        flag(name)
        at = at + 1
      end
    end
    cursor = cursor + 1
  end
  local missing: mut {string} = {}
  for name, entry in pairs(spec) do
    if is_required(entry) and parsed.set[name] == nil and parsed.values[name] == nil then
      missing[#missing + 1] = name
    end
  end
  table.sort(missing)
  local first = missing[1]
  if first ~= nil then
    return nil, Failure.new(first .. " is required")
  end
  for name, entry in pairs(spec) do
    if entry is Flags.Option and entry.default ~= nil and parsed.values[name] == nil then
      local default = entry.default
      parsed.values[name] = default
      local _, number = refusal_of(name, entry, default)
      if number ~= nil then parsed.integers[name] = number end
    end
  end
  return parsed
end

--- Parses command line options from `argv`, starting at slot `from`: 1 for a program's own `argv`, or 2 for a verb
--- whose slot 1 is the verb. `spec` maps each option as typed ("--check", "-v") to `true` (takes a value), `false`
--- (takes no value), or a [`Flags.Option`] (takes a value when `value` is set).
---
--- An option's value is the next word, or the text after "=" in the same word for a "--" option or a whole one-dash
--- option ("--jobs=4", "-std=c99"). A lone "-" is a word. "--" ends the options, so every word after it is a word
--- even when it begins with "-". A word starting with "-" and a digit ("-5", "-0.5", "-90m") is a word too, such as a
--- negative number or a span of time, and may be an option's value. If `spec` names any option that begins with "-"
--- and a digit ("-1"), every such word is read as an option. A file run as `cosmic f.tl` gets its words as typed,
--- including "--". For `cosmic f.tl -- --email x`, Flags.parse from slot 1 reads "--email" and "x" as words. Write
--- `cosmic f.tl --email x`.
---
--- A word with one "-" that `spec` does not name whole is a cluster of one-letter options, as getopt reads one. "-vq"
--- is "-v -q". A letter that takes a value takes the rest of the word ("-n3", "-vn3"; "-n=3" is "=3", as in getopt)
--- or, at the word's end, the next word ("-vn 3"). A letter in a cluster is one ASCII letter or digit. A spec may
--- name "-foo" or "-é" whole, and then that word is that option, never a cluster.
---
--- Returns nil and a failure when:
---
--- - the line gives an option not in `spec` ("no such option: --chek; did you mean --check?", using [`Flags.nearest`]
---   when any name is near);
--- - a value is given to an option that takes none;
--- - a `required` option is missing ("--jobs is required", reporting the first missing option by name);
--- - an option's value is missing at the end of the line, or the next word looks like an option (starts with "-", and
---   is not a lone "-", a number `tonumber` reads like "-1" or "-0.5" but not "-inf", or a word starting with "-" and
---   a digit like "-90m"), so a mistyped option ("--jobs --chek") is never read as a value; or
--- - a value is outside an option's `choices` or `integer` range ("-n takes a whole number from 1 to 9, not 0").
---
--- Pass a value that begins with "-" in the same word: "--jobs=--x", "-std=-x", "-n--x". An alias is recorded as the
--- option it stands for. An omitted option holds its `default`.
---
--- Raises when a spec key is not an option ("x", "-", "--") or contains "=" ("--a=b"), when an [`Option`] has `value`
--- set to "", or when `aliases`, `choices`, `integer`, or `default` breaks the rules documented on [`Option`].
function Flags.parse(argv: {string}, from: integer,
                     spec: {string:boolean | Flags.Option}): (Flags.Parsed) | (nil, Failure)
  return read(argv, from, spec, {})
end

--- Returns the length of `text` in UTF-8 characters, or in bytes when it is not valid UTF-8.
local function columns(text: string): integer
  return utf8.len(text) or #text
end

--- One row of a help table: its `head` and its description (`about`).
local record Row
  head: string
  about: string?
end

--- Returns the width of the widest `head` in `rows`.
local function row_width(rows: {Row}): integer
  local width = 0
  for _, row in ipairs(rows) do
    if columns(row.head) > width then width = columns(row.head) end
  end
  return width
end

--- Returns the maximum width of `row` with its head padded to `column`. The first line of `about` follows the head;
--- lines after a newline start at the left margin.
local function row_reach(row: Row, column: integer): integer
  local about = row.about
  if about == nil or about == "" then
    return 2 + columns(row.head)
  end
  local reach = 0
  for line in (about .. "\n"):gmatch("([^\n]*)\n") do
    reach = if reach == 0 then 2 + column + 2 + columns(line) else math.max(reach, columns(line)) end
  end
  return reach
end

--- Wraps `text` into lines of at most `room` columns. A word wider than `room` goes on its own line.
local function wrapped(text: string, room: integer): {string}
  local lines: mut {string} = {}
  local line = ""
  for word in text:gmatch("%S+") do
    if line == "" then
      line = word
    elseif columns(line) + 1 + columns(word) <= room then
      line = line .. " " .. word
    else
      lines[#lines + 1] = line
      line = word
    end
  end
  lines[#lines + 1] = line
  return lines
end

--- Formats `rows` for help output: each row is indented two spaces, with its head padded to `column` when `about`
--- follows. When `wrap` is given and a row exceeds `wrap` columns, `about` wraps to fit under `column` (starting on
--- the next line if the head is wider than `column`). Rows that fit, rows with newlines in `about`, and rows whose
--- `about` is only spaces are left as written.
local function row_lines(rows: {Row}, column: integer, wrap?: integer): {string}
  local lines: mut {string} = {}
  local indent = string.rep(" ", 2 + column + 2)
  for _, row in ipairs(rows) do
    local about = row.about
    if about == nil or about == "" then
      lines[#lines + 1] = "  " .. row.head
    elseif wrap == nil or about:find("\n", 1, true) ~= nil or about:find("%S") == nil or
        (columns(row.head) <= column and row_reach(row, column) <= wrap) then
      lines[#lines + 1] = "  " .. row.head .. string.rep(" ", column - columns(row.head)) .. "  " .. about
    else
      local beside = columns(row.head) <= column
      if not beside then
        lines[#lines + 1] = "  " .. row.head
      end
      for slot, said in ipairs(wrapped(about, wrap - #indent)) do
        if slot == 1 and beside then
          lines[#lines + 1] = "  " .. row.head .. string.rep(" ", column - columns(row.head)) .. "  " .. said
        else
          lines[#lines + 1] = indent .. said
        end
      end
    end
  end
  return lines
end

--- Precomputed measurements of a row for [`line_count`], measured once and reused across candidate columns.
local record Measure
  --- The head's width.
  head: integer
  --- Whether the row's line stays as written at any column: nothing beside the head, text on lines of its own, or
  --- only spaces.
  whole: boolean
  --- The single-line width of `about`.
  first: integer
  --- The width of each word in `about`, as [`wrapped`] splits them.
  words: {integer}
end

--- The [`Measure`] of each of `rows`.
local function measures(rows: {Row}): {Measure}
  local out: mut {Measure} = {}
  for i, row in ipairs(rows) do
    local about = row.about or ""
    local whole = about == "" or about:find("\n", 1, true) ~= nil or about:find("%S") == nil
    local words: mut {integer} = {}
    if not whole then
      for word in about:gmatch("%S+") do
        words[#words + 1] = columns(word)
      end
    end
    out[i] = { head = columns(row.head), whole = whole, first = if whole then 0 else columns(about) end,
      words = words }
  end
  return out
end

--- Returns the number of lines [`row_lines`] would produce for `measured` at `column` within `wrap`, without building
--- the strings.
local function line_count(measured: {Measure}, column: integer, wrap: integer): integer
  local count = 0
  local room = wrap - (2 + column + 2)
  for _, m in ipairs(measured) do
    if m.whole or (m.head <= column and 2 + column + 2 + m.first <= wrap) then
      count = count + 1
    else
      -- As [`wrapped`] fills its lines.
      local lines, width = 1, -1
      for _, w in ipairs(m.words) do
        if width < 0 then
          width = w
        elseif width + 1 + w <= room then
          width = width + 1 + w
        else
          lines, width = lines + 1, w
        end
      end
      count = count + lines + (if m.head <= column then 0 else 1 end)
    end
  end
  return count
end

--- Returns the column where descriptions start (counted from the end of the indent) to keep lines within `wrap`
--- columns. Returns the widest head when `wrap` is nil or every row fits there. Otherwise starts with the widest head
--- of a row that fits alone (or 0 if none fits), so an overly wide head takes a line of its own. Another row's head
--- width or 0 wins if it lays out `rows` in fewer lines, so one wide head with a short description does not push
--- every other row past `wrap`. Rows with no description do not affect the column.
local function row_column(rows: {Row}, wrap?: integer): integer
  local widest = row_width(rows)
  if wrap == nil then
    return widest
  end
  local fits = true
  for _, row in ipairs(rows) do
    local about = row.about
    if about ~= nil and about ~= "" and row_reach(row, widest) > wrap then fits = false end
  end
  if fits then
    return widest
  end
  local column = 0
  for _, row in ipairs(rows) do
    local about = row.about
    if about ~= nil and about ~= "" and row_reach(row, columns(row.head)) <= wrap then
      column = math.max(column, columns(row.head))
    end
  end
  local measured = measures(rows)
  local fewest = line_count(measured, column, wrap)
  -- Each head width once, in the order first seen: rows share widths, and the first of equal counts wins.
  local candidates: mut {integer} = { 0 }
  local tried: mut {integer: boolean} = { [0] = true }
  for _, row in ipairs(rows) do
    local width = columns(row.head)
    if row.about ~= nil and row.about ~= "" and tried[width] == nil then
      tried[width] = true
      candidates[#candidates + 1] = width
    end
  end
  for _, candidate in ipairs(candidates) do
    if 2 + candidate + 2 < wrap then
      local count = line_count(measured, candidate, wrap)
      if count < fewest then
        column, fewest = candidate, count
      end
    end
  end
  return column
end

--- Returns `rows` as [`row_lines`] lays them out within `wrap` columns, or in one column, unwrapped, when `wrap` is
--- nil.
local function laid_out(rows: {Row}, wrap?: integer): {string}
  return row_lines(rows, row_column(rows, wrap), wrap)
end

--- Returns the help rows for the options in `spec`, sorted by name without leading dashes. Each row holds an option's
--- name, its value's name, and what it does.
local function option_rows(spec: {string:boolean | Flags.Option}): {Row}
  local names: mut {string} = {}
  for name, entry in pairs(spec) do
    -- An option that moved is refused, not offered.
    if not (entry is Flags.Option and entry.moved ~= nil) then names[#names + 1] = name end
  end
  table.sort(names, function(a: string, b: string): boolean
    local bare_a, bare_b = a:gsub("^%-+", ""), b:gsub("^%-+", "")
    if bare_a ~= bare_b then return bare_a < bare_b end
    return a < b
  end)
  local rows: mut {Row} = {}
  for _, name in ipairs(names) do
    local entry = spec[name]
    local head = name
    if entry is Flags.Option and entry.aliases ~= nil and #entry.aliases > 0 then
      local spellings: mut {string} = {}
      for _, alias in ipairs(entry.aliases) do
        spellings[#spellings + 1] = alias
      end
      spellings[#spellings + 1] = name
      table.sort(spellings, function(a: string, b: string): boolean
        local long_a, long_b = a:sub(2, 2) == "-", b:sub(2, 2) == "-"
        if long_a ~= long_b then return long_b end
        if a == name or b == name then return a == name end
        return a < b
      end)
      head = table.concat(spellings, ", ")
    end
    local value = if entry is Flags.Option then entry.value else nil end
    if value ~= nil then
      head = head .. " <" .. value .. ">"
    elseif entry == true then
      head = head .. " <value>"
    end
    local about = if entry is Flags.Option then entry.about else nil end
    local notes: mut {string} = {}
    if entry is Flags.Option then
      if entry.choices ~= nil then notes[#notes + 1] = String.listed(entry.choices, "or") end
      local range = entry.integer
      if range ~= nil then notes[#notes + 1] = range_text(range) end
      if entry.default ~= nil then notes[#notes + 1] = "default: " .. entry.default end
      if entry.dash ~= nil then notes[#notes + 1] = "-: standard " .. entry.dash end
    end
    if entry ~= nil and is_required(entry) then notes[#notes + 1] = "required" end
    if #notes > 0 then
      local said = "(" .. table.concat(notes, "; ") .. ")"
      about = if about ~= nil and about ~= "" then about .. " " .. said else said end
    end
    rows[#rows + 1] = { head = head, about = about }
  end
  return rows
end

--- Returns the options in `spec`, one per line as [`Flags.help`] lists them, without a trailing newline. Each line is
--- indented two spaces, sorted by name, with what each option does aligned in a column. Returns "" when `spec` has no
--- options. Use this for help of another shape that still lists options the same way.
function Flags.options(spec: {string:boolean | Flags.Option}): string
  local rows = option_rows(spec)
  return table.concat(row_lines(rows, row_width(rows)), "\n")
end

--- A subcommand and the word that runs it.
local record Typed
  word: string
  command: Flags.Command
end

--- Returns the subcommands of `command` as they are typed, sorted by word, excluding hidden ones and those that are
--- gone.
local function typed_subcommands(command: Flags.Command): {Typed}
  local listed: mut {Typed} = {}
  local subcommands = command.subcommands or {}
  for _, held in ipairs(sorted(keys(subcommands))) do
    local sub = assert(subcommands[held], "a name of subcommands names one")
    local typed = sub.typed or held
    if typed ~= "" and sub.hidden ~= true and sub.moved == nil then
      listed[#listed + 1] = { word = typed, command = sub }
    end
  end
  table.sort(listed, function(a: Typed, b: Typed): boolean return a.word < b.word end)
  return listed
end

--- Returns `commands` without the commands that moved, which are refused and not offered.
local function standing(commands: {string:Flags.Command}): {string:Flags.Command}
  local kept: mut {string:Flags.Command} = {}
  for held, command in pairs(commands) do
    if command.moved == nil then kept[held] = command end
  end
  return kept
end

--- Returns what follows `command` in its usage line. Uses its `usage` if set. Otherwise, returns its subcommand words
--- ("<add|now> ..."), "[options]" if it takes options, or "" if it takes none.
local function usage_of(command: Flags.Command): string
  local given = command.usage
  if given ~= nil then return given end
  local listed = typed_subcommands(command)
  if #listed > 0 then
    local words: mut {string} = {}
    for _, pair in ipairs(listed) do
      words[#words + 1] = pair.word
    end
    return "<" .. table.concat(words, "|") .. "> ..."
  end
  return if next(command.spec or {}) ~= nil then "[options]" else "" end
end

--- Returns how `command` is typed in help: `program`, the word that runs it (`name` or its `typed`), and its usage
--- ([`usage_of`]).
local function typed_line(program: string, name: string, command: Flags.Command): string
  local words: mut {string} = { program }
  local typed = command.typed or name
  if typed ~= "" then words[#words + 1] = typed end
  local usage = usage_of(command)
  if usage ~= "" then words[#words + 1] = usage end
  return table.concat(words, " ")
end

--- Returns the label for `command` (held as `name`): the word that runs it, or `name` wrapped in "<" and ">" when no
--- word runs it.
local function shown(name: string, command: Flags.Command): string
  local typed = command.typed or name
  return if typed ~= "" then typed else "<" .. name .. ">" end
end

--- Returns how help names `command` (held as `name`): `program` followed by the word that runs it, or `program` alone
--- when no word runs it.
local function called(program: string, name: string, command: Flags.Command): string
  local typed = command.typed or name
  return if typed ~= "" then program .. " " .. typed else program end
end

--- Returns a command's help text built from its record, with no trailing newline. It includes:
---
--- - the usage line and `about`, when given
--- - each option in `spec` with its value's name and description, as [`Flags.Option`] describes: an option set to
---   `false` is listed bare, one set to `true` is listed with "<value>", and a required option ends with "(required)"
--- - `subcommands` under "commands:", each with its word, usage, and `about`, plus a line showing how to ask for a
---   subcommand's help
--- - `examples`, each shown after `name` beside what it does
--- - `see` names after "see also:", shown as written because this function sees only one command and cannot check
---   whether a name exists
---
--- If `examples` or `see` is absent, that section is omitted. Columns are aligned by characters, not bytes. `run` is
--- not read, so a single-command program or a tool that runs its own command can format help the same way
--- [`Flags.dispatch`] does.
---
---     usage: prog count [options] <file>...
---
---     Counts the lines of each file.
---
---     options:
---       --jobs <n>  run n at once
---       -v          say more
---
---     examples:
---       prog count notes.txt     the lines of one file
---       prog count -v src/*.tl   each file's count, then the total
---
---     see also: words
---
--- Examples wrap within `width` columns (80 when nil) where word lengths allow. When `width` is given, `about` and
--- options wrap within it too. An `about` wider than `width` is wrapped unless it spans multiple lines or contains
--- only spaces, in which case it is left as written. If every line of a section fits beside the widest head, the
--- section uses the layout above. Otherwise, each row's description wraps in a column as wide as the widest head of a
--- row that fits alone. A head wider than that gets its own line, with its description on the lines under it:
---
---     examples:
---       prog count notes.txt  the lines of one file
---       prog count --jobs 8 --exclude 'output/**' src/*.tl
---                             each file's count, eight at once, leaving out the
---                             generated files
---
--- `name` is what the usage line prints for the command: the program name, followed by the command's own word when it
--- has one ("prog count"). Raises if `name` is empty. `width` is the maximum line width in columns and must be at
--- least 1, or this raises. When `width` is nil, examples wrap at 80 columns, while options and `about` are
--- unwrapped.
function Flags.help(command: Flags.Command, name: string, width?: integer): string
  if name == "" then
    error("flags: help's name is empty", 2)
  elseif width ~= nil and width < 1 then
    error("flags: help's width is not a positive number of columns", 2)
  end
  if command.moved ~= nil then return name .. " is gone: " .. command.moved end
  -- A subcommand typed by no word runs when the line names none, so its options are shown with the command's own.
  local spec: mut {string: boolean | Flags.Option} = {}
  for option_name, option in pairs(command.spec or {}) do
    spec[option_name] = option
  end
  for _, sub in pairs(command.subcommands or {}) do
    if sub.typed == "" then
      for option_name, option in pairs(sub.spec or {}) do
        spec[option_name] = option
      end
    end
  end
  local parts: mut {string} = { Flags.usage(command, name) }
  local about = command.about
  if about ~= nil and about ~= "" then
    if width ~= nil and columns(about) > width and about:find("\n", 1, true) == nil and
        about:find("%S") ~= nil then
      about = table.concat(wrapped(about, width), "\n")
    end
    parts[#parts + 1] = "\n" .. about
  end
  if next(spec) ~= nil then
    parts[#parts + 1] = "\noptions:\n" .. table.concat(laid_out(option_rows(spec), width), "\n")
  end
  local listed = typed_subcommands(command)
  if #listed > 0 then
    local rows: mut {Row} = {}
    for _, pair in ipairs(listed) do
      local sub, described = pair.word, pair.command
      local sub_usage = usage_of(described)
      rows[#rows + 1] = {
        head = if sub_usage ~= "" then sub .. " " .. sub_usage else sub end,
        about = described.about,
      }
    end
    parts[#parts + 1] = "\ncommands:\n" .. table.concat(laid_out(rows, width), "\n") ..
      "\n\n`" .. name .. " <command> --help` says more."
  end
  local examples = command.examples or {}
  if #examples > 0 then
    local rows: mut {Row} = {}
    for _, example in ipairs(examples) do
      rows[#rows + 1] = {
        head = if example.line ~= "" then name .. " " .. example.line else name end,
        about = example.about,
      }
    end
    parts[#parts + 1] = "\nexamples:\n" .. table.concat(laid_out(rows, width or 80), "\n")
  end
  local see = command.see or {}
  if #see > 0 then
    parts[#parts + 1] = "\nsee also: " .. table.concat(see, ", ")
  end
  return table.concat(parts, "\n")
end

--- Returns the usage line of `command` as shown at the top of its help and at the end of each refusal ("usage: prog
--- count [options] <file>"). When `words` is given, walks one subcommand level per word: "usage: prog time add <time>
--- <duration>" for `Flags.usage(time, "prog time", { "add" })`. The walk stops at a word that names no
--- subcommand, returning the usage line of the last command reached. `name` is what the usage line prints for the
--- command: the program name, followed by the command's own word when it has one ("prog time"). Raises if `name` is
--- empty. `words` lists subcommand names from outermost to innermost, or none when nil.
function Flags.usage(command: Flags.Command, name: string, words?: {string}): string
  if name == "" then
    error("flags: usage's name is empty", 2)
  end
  local reached, called_as = command, name
  for _, word in ipairs(words or {}) do
    local sub = (reached.subcommands or {})[word]
    if sub == nil then break end
    reached, called_as = sub, called_as .. " " .. word
  end
  local usage = usage_of(reached)
  return "usage: " .. (if usage ~= "" then called_as .. " " .. usage else called_as end)
end

--- Returns a topic's help page as `prog help <topic>` prints it: its name and `about` ("pairing: how a device is
--- paired with"), its `text`, and its `see` names after "see also:". Omits any part that is nil or empty, and adds no
--- trailing newline. A topic's `guide` is not read here. [`Flags.dispatch`] reads it as the topic's `text`.
---
---     pairing: how a device is paired with
---
---     A device is paired with once. ...
---
---     see also: pair, unpair
---
--- `name` is the word `help` takes for the topic. Raises if `name` is empty.
function Flags.topic_help(topic: Flags.Topic, name: string): string
  if name == "" then
    error("flags: a topic's name is empty", 2)
  end
  local about = topic.about
  local parts: mut {string} = { if about ~= nil and about ~= "" then name .. ": " .. about else name end }
  local text = topic.text
  if text ~= nil and text ~= "" then
    parts[#parts + 1] = "\n" .. text
  end
  local see = topic.see or {}
  if #see > 0 then
    parts[#parts + 1] = "\nsee also: " .. table.concat(see, ", ")
  end
  return table.concat(parts, "\n")
end

--- Returns the top-level help for `program` as `prog help` prints it: a usage line followed by each command and its
--- `about` under "commands:", sorted by name. If any command sets `group`, each group becomes a section under its
--- title, sorted by title, and ungrouped commands come last under "other commands:". If any command takes options,
--- the output ends with a line showing how to ask for a command's help.
---
--- `documented` customizes this layout ([`Flags.Documented`]):
---
--- - `groups` and `order` set the order of sections and commands.
--- - `usages` lists each command as typed.
--- - `before` replaces the usage line, and `after` replaces the trailing lines.
--- - `topics` adds a "topics:" section after the commands, sorted by name.
---
--- When `documented` is given and `commands` has no `docs` command, the index ends with a line showing how to search
--- the documentation, which [`Flags.dispatch`] handles. All sections, including topics, share one name column. When
--- `width` is given, descriptions wrap within it as [`Flags.help`] wraps examples. Raises if `width` is below 1.
---
---     usage: prog <command> [options]
---
---     Counting:
---       count    Counts the lines of each file.
---
---     other commands:
---       version  Says which build this is.
---
---     topics:
---       globs    How a file is named by a pattern.
---
---     `prog help <command or topic>` says more.
---
--- Returns the help, without a newline after the last line.
function Flags.program_help(program: string, commands: {string:Flags.Command},
                            documented?: Flags.Documented): string
  local wrap = documented and documented.width
  if wrap ~= nil and wrap < 1 then
    error("flags: help's width is not a positive number of columns", 2)
  end
  local names: mut {string} = {}
  local sections: mut {string: mut {Row}} = {}
  local titles: mut {string} = {}
  local every: mut {Row} = {}
  local any_options = false
  for name, command in pairs(standing(commands)) do
    if command.hidden ~= true then names[#names + 1] = name end
  end
  -- The commands the caller orders come first, in its order.
  local listed: mut {string: integer} = {}
  for place, name in ipairs((documented and documented.order) or {}) do
    if listed[name] == nil then listed[name] = place end
  end
  table.sort(names, function(a: string, b: string): boolean
    local at_a, at_b = listed[a], listed[b]
    if at_a ~= nil and at_b ~= nil then return at_a < at_b end
    if at_a ~= nil or at_b ~= nil then return at_a ~= nil end
    return a < b
  end)
  local usages = documented ~= nil and documented.usages == true
  for _, name in ipairs(names) do
    local command = commands[name]
    if command ~= nil then
      local spec = command.spec
      if spec ~= nil and next(spec) ~= nil then any_options = true end
      local title = command.group or ""
      local row: Row = { head = if usages then typed_line(program, name, command) else shown(name, command) end, about = command.about }
      local rows = sections[title]
      if rows == nil then
        sections[title] = { row }
        if title ~= "" then titles[#titles + 1] = title end
      else
        rows[#rows + 1] = row
      end
      every[#every + 1] = row
    end
  end
  -- The titles the caller orders come first, in its order.
  local placed: mut {string: integer} = {}
  for place, title in ipairs((documented and documented.groups) or {}) do
    if placed[title] == nil then placed[title] = place end
  end
  table.sort(titles, function(a: string, b: string): boolean
    local at_a, at_b = placed[a], placed[b]
    if at_a ~= nil and at_b ~= nil then return at_a < at_b end
    if at_a ~= nil or at_b ~= nil then return at_a ~= nil end
    return a < b
  end)
  local topic_rows: mut {Row} = {}
  local topics = (documented and documented.topics) or {}
  for _, name in ipairs(sorted(keys(topics))) do
    local topic = topics[name]
    local row: Row = { head = name, about = if topic ~= nil then topic.about else nil end }
    topic_rows[#topic_rows + 1] = row
    every[#every + 1] = row
  end
  local width = row_column(every, wrap)
  local lines: mut {string} = {
    (documented and documented.before) or
      ("usage: " .. program .. " <command>" .. (if any_options then " [options]" else "" end)),
  }
  local function section(heading: string, rows: {Row})
    lines[#lines + 1] = ""
    lines[#lines + 1] = heading .. ":"
    for _, line in ipairs(row_lines(rows, width, wrap)) do
      lines[#lines + 1] = line
    end
  end
  for _, title in ipairs(titles) do
    section(title, sections[title] or {})
  end
  local ungrouped = sections[""]
  if ungrouped ~= nil then
    section(if #titles > 0 then "other commands" else "commands" end, ungrouped)
  end
  if #topic_rows > 0 then
    section("topics", topic_rows)
  end
  local after = documented and documented.after
  if after ~= nil then
    lines[#lines + 1] = ""
    lines[#lines + 1] = after
    return table.concat(lines, "\n")
  end
  if any_options then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Run `" .. program .. " <command> --help` for a command's options."
  end
  if documented ~= nil and commands["docs"] == nil then
    if not any_options then lines[#lines + 1] = "" end
    lines[#lines + 1] = "Run `" .. program .. " docs <words>` to search the documentation, `" .. program ..
      " docs` to list it."
  end
  return table.concat(lines, "\n")
end

--- Returns whether the words from `from` onward ask for a command's help. Matches "--help" or "-h" before any "--"
--- when `spec` does not define that option, even where an option's value would go (which [`Flags.parse`] refuses
--- anyway). Use this in a program that parses its own arguments instead of using [`Flags.dispatch`], so its help and
--- refusal rules match.
function Flags.asks_help(argv: {string}, from: integer,
                         spec: {string:boolean | Flags.Option}): boolean
  local slot = from
  while argv[slot] ~= nil and argv[slot] ~= "--" do
    local word = argv[slot]
    if (word == "--help" or word == "-h") and spec[word] == nil then
      return true
    end
    slot = slot + 1
  end
  return false
end

--- Returns the program's documentation via [`cosmic.doc`] from the program's own store. For each command documented
--- by a field in the pages record, includes its usage line, `about`, options, and examples for display and search.
--- The modules are required lazily here so a program that never asks for documentation loads neither, though its
--- build still carries both.
local function documentation(program: string, commands: {string:Flags.Command},
                             documented: Flags.Documented): Doc.View?, string
  local library = require("cosmic.doc")
  local view, trouble = library.program(require("cosmic.store").databases(), program, nil, documented.pages)
  if view == nil then
    return nil, tostring(trouble)
  end
  local pages = documented.pages
  if pages == nil then
    return view, ""
  end
  local described: mut {Doc.Command} = {}
  for _, name in ipairs(sorted(keys(commands))) do
    local row, row_trouble = library.member(view, pages, name)
    if row == nil then
      return nil, tostring(row_trouble)
    end
    if row is Doc.Entry then
      local command = assert(commands[name], "a name of commands names a command")
      local spec = command.spec
      local options = if spec ~= nil and next(spec) ~= nil then
        table.concat(laid_out(option_rows(spec), documented.width), "\n")
        else
        nil
        end
      local examples: mut {Row} = {}
      local said = called(program, name, command)
      for _, example in ipairs(command.examples or {}) do
        examples[#examples + 1] = {
          head = if example.line ~= "" then said .. " " .. example.line else said end, about = example.about,
        }
      end
      local about = command.about
      if command.hidden ~= true then
        described[#described + 1] = {
          name = name, module = row.module, symbol = row.symbol, options = options,
          about = if about ~= nil and about ~= "" then about else nil end,
          usage = typed_line(program, name, command),
          examples = if #examples > 0 then table.concat(laid_out(examples, documented.width or 80), "\n") else nil end,
        }
      end
    end
  end
  view.commands = described
  return view, ""
end

--- Returns whether `usage` omits an option from `spec`, ignoring options that moved.
local function unshown(spec: {string:boolean | Flags.Option}, usage: string): boolean
  local named: mut {string:boolean} = {}
  for word in usage:gmatch("%-[%w-]+") do
    named[word] = true
  end
  for name, entry in pairs(spec) do
    if named[name] ~= true and not (entry is Flags.Option and entry.moved ~= nil) then
      return true
    end
  end
  return false
end

--- Returns the help for command `name`: the output of [`Flags.help`], followed by the doc comment of its field in the
--- pages record when `documented` names one and that field has a comment.
local function command_help(program: string, name: string, commands: {string:Flags.Command},
                            documented?: Flags.Documented): string?, string
  local described = assert(commands[name])
  local help = Flags.help(described, called(program, name, described), documented and documented.width)
  local pages = documented and documented.pages
  if documented == nil or pages == nil then
    return help, ""
  end
  local view, trouble = documentation(program, commands, documented)
  if view == nil then
    return nil, trouble
  end
  local library = require("cosmic.doc")
  local row, row_trouble = library.member(view, pages, name)
  if row == nil then
    return nil, tostring(row_trouble)
  end
  local comment = if row is Doc.Entry then library.shown(row.text) else "" end
  return if comment ~= "" then help .. "\n\n" .. comment else help end, ""
end

--- Returns the help text for the built-in `help` command handled by [`Flags.dispatch`], including topics when any are
--- defined.
local function help_help(program: string, topics: boolean): string
  local what = if topics then "command or topic" else "command" end
  return "usage: " .. program .. " help [" .. what .. "]\n\n" ..
    "What a " .. what .. " is and how to use it; with none, every command there is."
end

--- Returns the help page for topic `name` via [`Flags.topic_help`], reading its text from its guide when it names
--- one. Returns nil and an error message if the documentation cannot be read or has no such guide.
local function topic_page(program: string, name: string, topic: Flags.Topic, commands: {string:Flags.Command},
                          documented: Flags.Documented): string?, string
  local guide = topic.guide
  if guide == nil then
    return Flags.topic_help(topic, name), ""
  end
  local view, trouble = documentation(program, commands, documented)
  if view == nil then
    return nil, trouble
  end
  local text, text_trouble = require("cosmic.doc").guide(view, guide)
  if text == nil then
    return nil, tostring(text_trouble)
  end
  if text is string then
    return Flags.topic_help({ about = topic.about, text = text, see = topic.see }, name), ""
  end
  return nil, "the topic " .. name .. "'s guide, doc/guides/" .. guide .. ".md, is not in the documentation"
end

--- Returns the help text for the built-in `docs` command handled by [`Flags.dispatch`].
local function docs_help(program: string): string
  return "usage: " .. program .. " docs [words...]\n\n" ..
    "What the program's documentation says of the words: a module or a symbol by its name, or the pages\n" ..
    "that hold the words. With no words, every module there is."
end

--- Returns the output for `prog docs <words...>` from the program's own documentation via [`cosmic.doc`], or nil and
--- a failure when nothing matches. Accepts no option other than `--help`.
local function docs_answer(argv: {string}, from: integer, program: string, commands: {string:Flags.Command},
                           documented: Flags.Documented): (Flags.Dispatched) | (nil, Failure)
  if Flags.asks_help(argv, from, {}) then
    return { code = 0, help = docs_help(program) }
  end
  local parsed, why = read(argv, from, {}, { "--help" })
  if parsed == nil then
    return nil, Failure.new("docs: " .. why.message .. "; usage: " .. program .. " docs [words...]")
  end
  local view, trouble = documentation(program, commands, documented)
  if view == nil then
    return nil, Failure.new("docs: " .. trouble)
  end
  local answer, answer_trouble = require("cosmic.doc").answer(view, parsed.words)
  if answer == nil then
    return nil, Failure.new("docs: " .. tostring(answer_trouble))
  end
  if not answer.found then
    return nil, Failure.new("docs: " .. answer.said)
  end
  local lines: mut {string} = {}
  for _, line in ipairs(answer.lines) do
    lines[#lines + 1] = line
  end
  while lines[#lines] == "" do lines[#lines] = nil end
  return { code = 0, help = table.concat(lines, "\n") }
end

-- Returns whether Flags.dispatch runs one of `commands` or help for `word`. When it does, a refusal ends with that
-- command's own usage line.
local function reaches(commands: {string:Flags.Command}, word?: string): boolean
  if word == "help" then return true end
  local named = if word ~= nil then commands[word] else nil end
  if named ~= nil and named.moved ~= nil then return false end
  for held, command in pairs(commands) do
    if command.typed == "" or (word ~= nil and word ~= "" and (command.typed or held) == word) then
      return true
    end
  end
  return false
end

--- Runs the command named at `argv[from]`. Parses the remaining arguments with that command's spec, as
--- `Flags.parse(argv, from + 1, spec)` does, and returns what its `run` returns.
---
--- Returns nil and `why`, without running anything, if:
---
--- - the line names no command
--- - the command is not in `commands`, including when an option appears before the command (suggests "no such
---   command: biuld; did you mean build?" when [`Flags.nearest`] matches a command or "help", just as it suggests
---   from a command's options and "--help")
--- - the command's spec refuses the line
--- - the command has no `run`
---
--- When the spec refuses the line, `why` includes the command's name, the refusal, and its usage line ("build: --jobs
--- is required; usage: prog build [options] <file>"), so printing `why` shows how to type the line. For an unknown
--- option with no close match, if the usage line includes `[options]`, the refusal includes the option help list.
--- Only the first line of a multi-line `usage` is shown.
---
--- Raises on invalid definitions regardless of the input, so caller mistakes fail on the first run:
---
--- - `commands` is empty
--- - a topic is named "", "help" or "docs", has a command's name or the word one is typed as, or starts with "-" like
---   an option
--- - a command's `see` names itself, or names neither a command in `commands` ("help" counts whether defined or not)
---   nor a topic in `documented`
--- - a topic's `see` names itself, or names neither a command nor a topic
---
--- Invalid commands are reported first by name, followed by invalid topics.
---
--- Help is returned instead of running a command, with `code` 0 and `help` for the caller to print, in three cases:
---
--- - the command is "--help" or "-h"
--- - the command is "help" and `commands` holds no command of that name (`prog help build` returns build's help;
---   `prog help --help` returns the program's)
--- - "--help" or "-h" appears after a command whose spec does not name it, before any "--", even in the position of
---   an option's value (which [`Flags.parse`] refuses anyway)
---
--- Each command's help comes from [`Flags.help`], using its spec, `usage`, `about`, `examples` and `see`. The
--- program's help comes from [`Flags.program_help`]. It lists every command's `about` in order by name under
--- "commands:". When any command names a `group`, it lists each group under its title in order, with the rest last
--- under "other commands:".
---
--- `help` with more than one word is refused. `prog help help` returns its own page, and `prog help docs` does the
--- same when the program handles `docs`. When `documented` holds topics, `prog help <topic>` returns
--- [`Flags.topic_help`]'s page, reading its text from the program's guide when the topic names one (`guide` in
--- [`Flags.Topic`]). A word given to `help` that matches neither a command nor a topic is refused as "no such command
--- or topic". The error suggests nearby names from both, including "help" and, when the program handles it, "docs".
---
--- A command is matched by its name in `commands`, or by its `typed` field ([`Flags.Command`]). When `typed` is set,
--- the command's name in `commands` does not run it. `typed` can be an option spelling ("--version") or an empty
--- string. A command with an empty `typed` runs when the first word matches no other command, taking that word as its
--- own first argument ("prog notes.txt"), and also runs on an empty line. When such a command exists, no first word
--- is refused as an unknown command, including a mistyped one, and a file named "help" is not run. Help shows each
--- command as it is typed, and `help` accepts either the `typed` word or the command's name. A command's `rest` says
--- from which slot the remaining words belong to the command; its spec does not parse them, and `run` receives them
--- as `rest`. Dispatch raises if two commands are typed alike, if one is typed as "help", "-h" or "--help", or if
--- `rest` begins before the command's first word.
---
--- A command with `subcommands` runs the subcommand named by the word after it, in the same way `commands` are
--- dispatched. The subcommand's spec parses the rest of the line. A refusal names both the command and the
--- subcommand, with the subcommand's usage: "time: add: --days needs a value; usage: prog time add [options] <time>".
--- `prog help time add`, `prog time help add` and `prog time add --help` return the subcommand's help.
--- `prog time --help` returns the command's help, which lists its subcommands. Dispatch raises if a command has
--- `subcommands` along with `spec` or `rest`, or if `subcommands` is empty. A subcommand's own record is checked when
--- the line reaches it.
---
--- With `documented`, the program reads the documentation that `cosmic build` embeds in it ([`Flags.Documented`]).
--- Each command's help ends with the doc comment of its field in the `pages` record. When `commands` holds no command
--- named `docs`, `docs` shows what [`cosmic.doc`] produces for the words after it:
---
--- - with no words, every documented module
--- - a documented module or symbol, by name
--- - otherwise, the doc comments, guides and commands whose help matches the words (a command's `about`, usage line,
---   options and examples, shown on the command's page), correcting a misspelled word
---
--- Words that match and find nothing are refused, as an unknown command is. The program's help mentions `docs`. It
--- orders its sections by `groups` and its commands by `order`, and lists each command as it is typed when `usages`
--- is set. It opens with `before` and ends with `after` when they are given, and lays out its lines within `width`.
--- A test of `help` or `docs` reads the documentation, so it declares `Test.policy { store_text = true }`.
---
---     local ran, why = Flags.dispatch(argv, 1, commands, "prog")
---     if ran == nil then local _, _ = Fs.stderr:write("prog: " .. tostring(why) .. "\n") return 2 end
---     if ran.help ~= "" then print(ran.help) end
---     return ran.code
---
--- `program` is the name help shows for the program ("prog" in `prog build --help`). It is not read from `argv`,
--- which holds only the words after the program's name.
function Flags.dispatch(argv: {string}, from: integer,
                        commands: {string:Flags.Command}, program: string,
                        documented?: Flags.Documented): (Flags.Dispatched) | (nil, Failure)
  -- Refusal messages for removed commands; everything else uses only the active commands.
  local gone: mut {string:string} = {}
  for held, command in pairs(commands) do
    if command.moved ~= nil then gone[held] = command.moved end
  end
  if next(gone) ~= nil then commands = standing(commands) end
  if next(commands) == nil then
    error("flags: dispatch needs a command to choose among", 2)
  end
  -- Record the pages module so a run from source can read error guidance from it.
  if documented ~= nil and documented.pages ~= nil and source_run.script ~= nil then
    source_run.pages = documented.pages
  end
  local topics = (documented and documented.topics) or {}
  local spelled: mut {string: string} = {}
  for _, held in ipairs(sorted(keys(commands))) do
    local command = commands[held]
    local typed = if command ~= nil then command.typed or held else held end
    local alike = spelled[typed]
    if alike ~= nil then
      error("flags: " .. alike .. " and " .. held .. " are typed alike: " ..
          (if typed ~= "" then typed else "by no word" end), 2)
    end
    spelled[typed] = held
    if (typed == "help" and held ~= "help") or typed == "-h" or typed == "--help" then
      error("flags: " .. held .. " is typed as " .. typed .. ", which asks for help", 2)
    end
    local subcommands = if command ~= nil then command.subcommands else nil end
    if subcommands ~= nil and command ~= nil and (command.spec ~= nil or command.rest ~= nil) then
      error("flags: " .. held .. " has subcommands, so it reads no options or rest of its own", 2)
    elseif subcommands ~= nil and next(subcommands) == nil then
      error("flags: " .. held .. "'s subcommands are empty; give none, or one at least", 2)
    end
    local see = if command ~= nil then command.see else nil end
    if see ~= nil then
      for _, other in ipairs(see) do
        local answered = other == "help" or (other == "docs" and documented ~= nil) or topics[other] ~= nil
        if other == held or (commands[other] == nil and not answered) then
          error("flags: " .. held .. "'s see names no other command: " .. other, 2)
        end
      end
    end
  end
  for _, held in ipairs(sorted(keys(topics))) do
    if held == "" then
      error("flags: a topic's name is empty", 2)
    elseif commands[held] ~= nil or spelled[held] ~= nil or held == "help" or held == "docs" then
      error("flags: the topic " .. held .. " has the same name as a command", 2)
    elseif held:sub(1, 1) == "-" then
      error("flags: the topic " .. held .. " starts with a hyphen, like an option, which help does not accept", 2)
    end
    local topic = topics[held]
    local guide = if topic ~= nil then topic.guide else nil end
    if guide ~= nil and topic ~= nil and topic.text ~= nil then
      error("flags: the topic " .. held .. " gives both a text and a guide", 2)
    elseif guide ~= nil and (guide == "" or guide:find("[./]") ~= nil) then
      error("flags: the topic " .. held .. "'s guide is not a valid guide name: " .. guide, 2)
    end
    local see = if topic ~= nil then topic.see else nil end
    if see ~= nil then
      for _, other in ipairs(see) do
        local answered = other == "help" or other == "docs" or topics[other] ~= nil
        if other == held or (commands[other] == nil and not answered) then
          error("flags: the topic " .. held .. "'s see names no other command or topic: " .. other, 2)
        end
      end
    end
  end
  local name = argv[from]
  if name == "--help" or name == "-h" or (name == "help" and commands["help"] == nil) then
    local asked = if name == "help" then argv[from + 1] else nil end
    if asked == "--help" or asked == "-h" then
      asked = nil
    end
    if asked == nil then
      return { code = 0, help = Flags.program_help(program, commands, documented) }
    end
    -- Match a `typed` word to its command name; an empty `typed` has no word to match.
    for _, held in ipairs(sorted(keys(commands))) do
      local other = commands[held]
      if other ~= nil and other.typed == asked and asked ~= "" then asked = held end
    end
    local asked_command = commands[asked]
    local asked_subcommands = if asked_command ~= nil then asked_command.subcommands else nil end
    if asked_command ~= nil and asked_subcommands ~= nil and argv[from + 2] ~= nil then
      -- `prog help cmd sub` is `prog cmd help sub`.
      local line: mut {string} = { "help" }
      for slot, word in ipairs(argv) do
        if slot >= from + 2 then line[#line + 1] = word end
      end
      local answered, why = Flags.dispatch(line, 1, asked_subcommands, called(program, asked, asked_command))
      if answered == nil then
        return nil, Failure.within(why, asked)
      end
      return answered
    end
    if argv[from + 2] ~= nil then
      return nil, Failure.new(if next(topics) ~= nil then "help: one command or topic at a time" else "help: one command at a time" end)
    end
    if asked_command == nil and asked == "help" then
      return { code = 0, help = help_help(program, next(topics) ~= nil) }
    end
    if asked_command == nil and asked == "docs" and documented ~= nil then
      return { code = 0, help = docs_help(program) }
    end
    local asked_topic = topics[asked]
    if asked_command == nil and asked_topic ~= nil and documented ~= nil then
      local page, page_trouble = topic_page(program, asked, asked_topic, commands, documented)
      if page == nil then
        return nil, Failure.new("help: " .. page_trouble)
      end
      return { code = 0, help = page }
    end
    local asked_gone = gone[asked]
    if asked_command == nil and asked_gone ~= nil then
      return nil, Failure.new("no such command: " .. asked .. "; " .. asked_gone)
    end
    if asked_command == nil then
      local held: mut {string} = { "help" }
      if documented ~= nil then held[#held + 1] = "docs" end
      for other, command in pairs(commands) do
        local typed = command.typed or other
        if command.hidden ~= true then
          held[#held + 1] = if typed ~= "" then typed else other end
        end
      end
      for other in pairs(topics) do
        held[#held + 1] = other
      end
      local what = if next(topics) ~= nil then "no such command or topic: " else "no such command: " end
      return nil, Failure.new(what .. asked .. Flags.meant(asked, held))
    end
    local asked_help, asked_trouble = command_help(program, asked, commands, documented)
    if asked_help == nil then
      return nil, Failure.new("help: " .. asked_trouble)
    end
    return { code = 0, help = asked_help }
  end
  if name == "docs" and documented ~= nil and commands["docs"] == nil then
    return docs_answer(argv, from + 1, program, commands, documented)
  end
  if name == nil then
    local names: mut {string} = {}
    local defaulted = false
    for known, other in pairs(commands) do
      local typed = other.typed or known
      if typed == "" then
        defaulted = true
      elseif other.hidden ~= true then
        names[#names + 1] = typed
      end
    end
    if not defaulted then
      table.sort(names)
      return nil, Failure.new("needs a command: " .. table.concat(names, ", "))
    end
  end
  -- An empty line runs the command with an empty `typed`, just like an unrecognized first word.
  name = name or ""
  local went = gone[name]
  if went ~= nil then
    return nil, Failure.new("no such command: " .. name .. "; " .. went)
  end
  local command = commands[name]
  -- The slot of the command's first word: after its name, or the word itself where no command is named.
  local first = from + 1
  if command ~= nil and command.typed ~= nil then
    -- A command typed another way is not run by its name in `commands`.
    command = nil
  end
  if command == nil then
    local unnamed: string? = nil
    for _, held in ipairs(sorted(keys(commands))) do
      local other = commands[held]
      -- An empty word does not match a command; it goes to the command with an empty `typed` as its first word (such
      -- as a file named "").
      if other ~= nil and other.typed == name and name ~= "" then
        command, name = other, held
      elseif other ~= nil and other.typed == "" then
        unnamed = held
      end
    end
    if command == nil and unnamed ~= nil then
      command, name, first = commands[unnamed], unnamed, from
    end
  end
  if command == nil and name == "" then
    return nil, Failure.new("no such command: an empty word names none")
  end
  if command == nil then
    local known: mut {string} = { "help" }
    if documented ~= nil and commands["docs"] == nil then known[#known + 1] = "docs" end
    for held, other in pairs(commands) do
      local typed = other.typed or held
      if typed ~= "" and other.hidden ~= true then known[#known + 1] = typed end
    end
    return nil, Failure.new("no such command: " .. name .. Flags.meant(name, known))
  end
  -- Split off the words the command keeps in `rest` so its spec does not parse them.
  local own = argv
  local kept: {string} = {}
  local keeps = command.rest
  local at = if keeps ~= nil then keeps(argv, first) else nil end
  if at ~= nil and at < first then
    error("flags: " .. name .. "'s rest begins at slot " .. tostring(at) .. ", before its first word", 2)
  end
  if at ~= nil then
    local before: mut {string} = {}
    local after: mut {string} = {}
    for slot, word in ipairs(argv) do
      if slot < at then before[#before + 1] = word else after[#after + 1] = word end
    end
    own, kept = before, after
  end
  local subcommands = command.subcommands
  if subcommands ~= nil and argv[first] ~= "--help" and argv[first] ~= "-h" then
    -- Dispatch the word after the command to its subcommands, which parse the rest of the line.
    local answered, why = Flags.dispatch(argv, first, subcommands, called(program, name, command))
    if answered == nil then
      -- Append the command's usage when the line names no subcommand. A refusal from a subcommand or from help
      -- already ends with its own usage.
      local usage = if reaches(subcommands, argv[first]) then "" else "; " .. Flags.usage(command, called(program, name, command)) end
      return nil, Failure.new(name .. ": " .. why.message .. usage)
    end
    return answered
  end
  local spec = command.spec or {}
  if Flags.asks_help(own, first, spec) then
    local help, help_trouble = command_help(program, name, commands, documented)
    if help == nil then
      return nil, Failure.new(name .. ": " .. help_trouble)
    end
    return { code = 0, help = help }
  end
  local usage_line = Flags.usage(command, called(program, name, command))
  -- When the program defines its own `help` command, it handles help for a command with an empty `typed`.
  local helped = command.typed ~= "" or commands["help"] == nil
  -- `--help` after the program's name asks about the program, so a command with an empty `typed` is asked about by
  -- name.
  local asks = if command.typed == "" then program .. " help " .. name else called(program, name, command) .. " --help" end
  local listed = if spec["--help"] == nil and helped and unshown(spec, usage_line) then
    "; `" .. asks .. "` lists the options" else "" end
  local parsed, why = read(own, first, spec, { "--help" }, listed)
  if parsed == nil then
    -- A command with an empty `typed` is not named in its refusal, because the line never named it.
    local label = if command.typed == "" then "" else name .. ": " end
    return nil, Failure.new(label .. why.message .. "; " .. usage_line)
  end
  local run = command.run
  if run == nil then
    return nil, Failure.new(name .. ": the command has no run")
  end
  if keeps ~= nil then parsed.rest = kept end
  return { code = run(parsed), help = "" }
end

--- Runs `argv` (the words after the program's name) as a program's main function and returns its exit status. An
--- empty line writes the program's help ([`Flags.program_help`]) to `to.out` and returns [`Flags.REFUSED`], even when
--- a command has an empty `typed` (which [`Flags.dispatch`] runs for an empty line). Any other line is passed to
--- [`Flags.dispatch`] from slot 1: returned help goes to `to.out` with status 0, a command's `run` returns its own
--- status, and a refusal goes to `to.err` with a hint showing how to list the commands, returning [`Flags.REFUSED`].
--- `to` defaults to [`Flags.std_io`] when nil. Raises in the same cases as [`Flags.dispatch`].
---
---     return function(argv: {string}): integer
---       return Flags.main(argv, commands, "prog", documented, Flags.std_io(function(line: string): string
---         return "prog: " .. line
---       end))
---     end
---     -- prog biuld => prog: no such command: biuld; did you mean build?
---     --               prog: `prog help` lists the commands.
---
--- `documented`: as [`Flags.dispatch`] takes it.
function Flags.main(argv: {string}, commands: {string:Flags.Command}, program: string,
                    documented?: Flags.Documented, to?: Flags.Io): integer
  local streams = to or Flags.std_io()
  if argv[1] == nil then
    streams.out(Flags.program_help(program, commands, documented))
    return Flags.REFUSED
  end
  local ran, why = Flags.dispatch(argv, 1, commands, program, documented)
  if ran == nil then
    streams.err(tostring(why))
    local listed = if documented ~= nil and documented.topics ~= nil and next(documented.topics) ~= nil
      then "commands and topics" else "commands" end
    streams.err("`" .. program .. " help` lists the " .. listed .. ".")
    return Flags.REFUSED
  end
  if ran.help ~= "" then streams.out(ran.help) end
  return ran.code
end

--- Returns standard output and standard error writers. `out` writes a line to standard output as given. `err` writes
--- a line to standard error, transformed by `said` when provided (for example, to prefix the program's name). Write
--- failures, such as a closed pipe, are ignored because a command has nowhere else to report them.
---
---     local streams = Flags.std_io(function(line: string): string return "prog: " .. line end)
---     streams.err("no such file") -- prog: no such file
function Flags.std_io(said?: function(line: string): string): Flags.Io
  return {
    out = function(line: string)
      local _, _ = Fs.stdout:write(line .. "\n")
    end,
    err = function(line: string)
      local worded = if said ~= nil then said(line) else line end
      local _, _ = Fs.stderr:write(worded .. "\n")
    end,
  }
end

--- Returns helpers that write a reason to `err` and return an exit status: `failed` returns [`Flags.FAILED`],
--- `refused` returns [`Flags.REFUSED`], and `undone` returns [`Flags.UNDONE`].
---
---     local ends = Flags.verdicts(Flags.std_io().err)
---     return ends.refused("give one path") -- 2
function Flags.verdicts(err: function(line: string)): Flags.Verdicts
  return {
    failed = function(why: string): integer
      err(why)
      return Flags.FAILED
    end,
    refused = function(why: string): integer
      err(why)
      return Flags.REFUSED
    end,
    undone = function(why: string): integer
      err(why)
      return Flags.UNDONE
    end,
  }
end

--- Returns a function that refuses a command line for `command` (called as `name`). It writes `<why>; <usage line>`
--- to `err` and returns [`Flags.REFUSED`]. Extra arguments after `why` name the subcommand whose usage line is shown,
--- outermost first, as [`Flags.usage`] takes them; an unrecognized word stops traversal.
---
---     local refuse = Flags.refuser(command, "prog", Flags.std_io().err)
---     return refuse("give one path", "count") -- give one path; usage: prog count [options] <file>...
---
--- `name` is how the command is called. It must not be empty, or a refusal raises.
function Flags.refuser(command: Flags.Command, name: string, err: function(line: string)):
    function(why: string, ...: string): integer
  return function(why: string, ...: string): integer
    err(why .. "; " .. Flags.usage(command, name, { ... }))
    return Flags.REFUSED
  end
end

--- Returns the display name for input `path`: "standard input" for "-", and `path` itself otherwise. For an output
--- path, use [`Flags.output_name`].
function Flags.input_name(path: string): string
  return if path == "-" then "standard input" else path end
end

--- Returns the display name for output `path`: "standard output" for "-", and `path` itself otherwise.
function Flags.output_name(path: string): string
  return if path == "-" then "standard output" else path end
end

--- Returns a Reader for `path`, or for standard input when `path` is "-". If standard input is a terminal, it fails
--- with "standard input is a terminal; pipe the input in, or name a file". A Reader over standard input borrows the
--- descriptor and leaves it open. A Reader over a file closes it at end of input or on `close` ([`Stream.open`]).
---
---     local reader, why = Flags.reader(parsed.words[1] or "-")
function Flags.reader(path: string): (Stream.Reader) | (nil, Failure)
  local streams = require("cosmic.stream")
  if path ~= "-" then return streams.open(path) end
  if require("cosmic.proc").tty(Fs.stdin.fd) then
    return nil, Failure.new("standard input is a terminal; pipe the input in, or name a file")
  end
  return streams.from_fd(Fs.stdin.fd)
end

--- Reads and returns all bytes of `path`, or of standard input when `path` is "-". Fails when standard input is a
--- terminal ([`Flags.reader`]) or when the input cannot be read, returning nil and a failure naming the file.
---
---     local text, why = Flags.read(parsed.values["--key"])
---     -- cosmic tool --key - < key.pem: the key from standard input
function Flags.read(path: string): (string) | (nil, Failure)
  if path ~= "-" then return Fs.read(path) end
  local reader, why = Flags.reader(path)
  if reader == nil then return nil, why end
  local text, trouble = require("cosmic.stream").read_all(reader)
  if text == nil then return nil, Failure.within(trouble, "standard input") end
  return text
end

--- Writes all of `data` to `path` through [`Fs.write_output`], or to standard output when `path` is "-".
--- [`Fs.write_output`] renames a new file into place once complete, and writes standard output or a device in place.
--- `mode` sets the file's mode as [`Fs.write_output`] takes it; nil keeps a replaced file's mode, minus the umask.
--- Returns true on success, or nil and a failure naming the file if not all bytes were written.
function Flags.write(path: string, data: string, mode?: integer): (true) | (nil, Failure)
  if path ~= "-" then return Fs.write_output(path, data, mode) end
  local wrote, why = Fs.stdout:write(data)
  if not wrote then return nil, Failure.within(why, "standard output") end
  return true
end

--- Prefixes `why` with "standard input: ", because the path inside `why` is the internal spool path rather than one
--- the caller gave.
local function unspooled(why: Failure): Failure
  local words = "standard input: " .. tostring(why)
  return if why.errno ~= 0 then Failure.system(why.errno, nil, words) else Failure.new(words) end
end

--- Writes `bytes` (for example, standard input read with [`Flags.read`]`("-")`) to a new file named `name` in its own
--- temporary directory, for callers that need a file path when "-" is given. Closing the returned [`Flags.Spool`]
--- removes the file:
---
---     local bytes, why = Flags.read("-")
---     if bytes == nil then return refused(why) end
---     local spool, trouble = Flags.spool(bytes, "db")
---     if spool == nil then return undone(trouble) end
---     local _ <close> = spool
---     open(spool.path)
---
--- `name` is the file's name, which appears in messages that name the file. `mode` is the file's mode as [`Fs.write`]
--- takes it (0755 for an executable).
function Flags.spool(bytes: string, name: string, mode?: integer): (Flags.Spool) | (nil, Failure)
  local dir, dir_why = Fs.mkdtemp("cosmic-stdin-")
  if dir == nil then return nil, unspooled(dir_why) end
  local path = dir .. "/" .. name
  local wrote, why = Fs.write(path, bytes, mode)
  if not wrote then
    local _, _ = Fs.remove_tree(dir)
    return nil, unspooled(why)
  end
  return { path = path, dir = dir }
end

--- Returns a refusal when more than one of `names` in `values` (such as from [`Flags.Parsed`]) is "-", since standard
--- input is read once. For example: "--account and --key both read standard input, which is read once; give one of
--- them a file". Returns "" when at most one is "-".
---
---     local why = Flags.one_stdin(parsed.values, { "--account", "--key" })
---
--- `names` lists the keys of `values` that are read as files. Any name absent from `values` is skipped.
function Flags.one_stdin(values: {string:string}, names: {string}): string
  local named: mut {string} = {}
  for _, name in ipairs(names) do
    if values[name] == "-" then named[#named + 1] = name end
  end
  if #named < 2 then return "" end
  table.sort(named)
  local listed = String.listed(named)
  if #named == 2 then
    return listed .. " both read standard input, which is read once; give one of them a file"
  end
  return listed .. " all read standard input, which is read once; give each but one a file"
end

return Flags
