--- The `help` verb and the text of every verb's help: the index `cosmic help` prints, each verb's page from its
--- module's overview ([`cmd.cosmic.help.test`], ...) and its spec, and the exit codes. [`cmd.cosmic.dispatch`]
--- requires this module only when a command asks for help or needs a suggestion for a mistyped verb, so `-e` and
--- `--version` do not load it.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local reflow = require("cmd.cosmic.reflow")
local logger = require("internal.build.logger")
local sys = require("cosmic.sys")
local type Doc = require("cosmic.doc")
local type flags = require("cosmic.flags")
local type help_source = require("internal.build.help_source")
local type verb_spec = require("cmd.cosmic.verb_spec")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the overviews of `docs`.
local _ = require("internal.build.reads.all")
local log = logger.log

local record help
  --- The verbs spelled as options, by that spelling.
  as_option: {string:string}
  --- The verb's registration; see cmd/cosmic/verb_spec.tl. cmd/cosmic/verb_list.tl does not load it because this
  --- module reads that table. [`cmd.cosmic.dispatch`]'s `spec_of` and [`spec_for`] return it.
  mut spec: verb_spec.Spec
  --- `cosmic help [verb | exit]`, or `cosmic <verb> --help` where `asked` is the verb.
  page: function(argv: {string}, asked: string?, asked_subs?: {string}): integer
  --- Every text `cosmic help` prints, by what asks for it.
  texts: function(): {string: string}
  --- The verbs as internal/build/ reads them ([`internal.build.help_source`]).
  verbs: function(): help_source.Verbs
end

--- The verbs spelled as options, by that spelling.
local as_option <const>: {string:string} = {
  ["--standalone"] = "standalone",
  ["-e"] = "eval",
  ["--version"] = "version",
}

--- How `cosmic help` names `verb` on its page's usage line: `cosmic`
--- and the word the verb is typed as, or `cosmic` alone for a file run.
local function typed_name(verb: string): string
  if verb == "run" then
    return "cosmic"
  end
  for spelled, name in pairs(as_option) do
    if name == verb then return "cosmic " .. spelled end
  end
  return "cosmic " .. verb
end

--- The width Flags.help wraps a verb's options and examples to.
local page_width <const> = 80

--- The width `cosmic help` wraps prose to: the prose it generates, and
--- each verb's own text, laid out again ([`cmd.cosmic.reflow`]).
local help_width <const> = 70

--- Returns the reader's width in columns, capped at [`page_width`]. Uses `COLUMNS` first (as POSIX specifies), then
--- the terminal's width, then [`page_width`]. A value below 1 is ignored, and a value below 20 becomes 20.
local function reader_width(): integer
  local width = math.tointeger(tonumber(Env.get("COLUMNS") or ""))
  if (width == nil or width < 1) and Proc.tty(Fs.stdout.fd) then
    local size, _ = sys.winsize(Fs.stdout.fd)
    if size ~= nil then width = size.columns end
  end
  if width == nil or width < 1 then return page_width end
  return math.max(20, math.min(width, page_width))
end

--- Fits `text` (written by hand for [`page_width`]) to `width` columns. Returns `text` unchanged when `width` is at
--- least [`page_width`]. Otherwise rewraps its prose and each list entry (" word what it does", with deeper-indented
--- continuation lines). The description sits beside a short word and below a longer one.
local function fitted(text: string, width: integer): string
  if width >= page_width then return text end
  local lines: mut {string} = {}
  local entry, does = "", ""
  local function flush()
    if entry == "" then return end
    if does ~= "" then
      local short = #entry <= 4
      local indent = string.rep(" ", if short then #entry + 2 else 4 end)
      local set = reflow.wrapped(does, width - #indent):gsub("\n", "\n" .. indent)
      entry = entry .. (if short then "  " else "\n" .. indent end) .. set
    end
    lines[#lines + 1] = entry
    entry, does = "", ""
  end
  for line in reflow.text(text, math.min(width, help_width)):gmatch("[^\n]*") do
    local more = line:match("^   +(%S.*)$")
    if entry ~= "" and more ~= nil then
      does = if does == "" then more else does .. " " .. more end
    else
      flush()
      local head, said = line:match("^(  %S.-)   *(%S.*)$")
      if line:find("^  %S") == nil then
        lines[#lines + 1] = line
      elseif head ~= nil and said ~= nil and line:find("%S  ") ~= nil then
        entry, does = head, said
      else
        entry = line
      end
    end
  end
  flush()
  return table.concat(lines, "\n")
end

--- Returns the command for `verb`, loaded only from its module under cmd/cosmic/help/ ([`cmd.cosmic.cli`] loads every
--- verb), or nil if `verb` matches no command.
local function command_of(verb: string): flags.Command?
  local load_command = require("cmd.cosmic.verb_help").commands[verb]
  return if load_command ~= nil then load_command() else nil end
end

--- Returns the overview of `module` from the program's own databases, or nil if none documents it. Those databases
--- match the tree because [`help.page`] checks the tool against the tree first. Reads only the one row needed,
--- because resolving every module's owner ([`cosmic.doc`]'s view) costs more than the rest of the page.
local function overview_of(module: string): (string | false) | (nil, string)
  for _, db in ipairs(require("cosmic.store").databases()) do
    local holds, why = db:rows("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'docs'")
    if holds == nil then return nil, tostring(why) end
    if #holds > 0 then
      local rows, trouble = db:rows("SELECT text FROM docs WHERE module = ?1 AND symbol = ''", { { text = module } })
      if rows == nil then return nil, tostring(trouble) end
      local row = rows[1]
      if row ~= nil then return row:text(1) end
    end
  end
  return false
end

--- Returns whether this is a lean tool ([`internal.build.writer.lean_key`]), which holds no docs. A lean tool is
--- asked for help only when it could not be rebuilt ([`cmd.cosmic.dispatch`]).
local function lean(): boolean
  return require("cosmic.store").meta("lean") ~= nil
end

--- Returns the full `cosmic help <verb>` text for each verb in `verbs`, wrapped to `width` columns. Generates each
--- text from the overview of the verb's module ([`cmd.cosmic.help.run`], [`cmd.cosmic.help.test`], ...) so it never
--- duplicates what `cosmic docs build` (or any verb [`cmd.cosmic.cli.order`] lists) already says. If a verb module's
--- database row is missing, falls back to naming the failed lookup rather than silently dropping the verb.
local function verb_help(verbs: {string}, width: integer): {string: string}
  local link_text = require("internal.cosmic.link_text")
  local out: mut {string: string} = {}
  for _, verb in ipairs(verbs) do
    local module = "cmd.cosmic.help." .. verb
    local text, trouble = overview_of(module)
    local lines: mut {string} = {}
    if text == nil then
      lines[#lines + 1] = "(" .. module .. ": " .. trouble .. ")"
    elseif text == false and not lean() then
      lines[#lines + 1] = "(" .. module .. ": not found)"
    else
      local command = command_of(verb)
      if command ~= nil then
        lines[#lines + 1] = require("cosmic.flags").help(command, typed_name(verb), width)
        lines[#lines + 1] = ""
      end
      if text == false then
        text = "The rest is in the docs, which this tool lacks until it is rebuilt."
      end
      -- Each verb's text is laid out at help_width, whatever its source's breaks.
      lines[#lines + 1] = reflow.text(link_text.unlinked(text), math.min(width, help_width))
    end
    lines[#lines + 1] = ""
    out[verb] = table.concat(lines, "\n")
  end
  return out
end

--- The text of `cosmic help exit`: the exit codes and the summary every verb shares. What a code means for one verb
--- is in that verb's help ([`spec_notes`]).
local exit_text = [[
Every verb exits with one of these codes:

  0  done
  1  the answer is no: a test failed, a file needs a fix, nothing was found,
     two digests differ
  2  the command line was refused: a verb, an option or a word it does not take
  3  the tool is missing or older than the tree, and no build made it anew
     (`COSMIC_AUTO_BOOT=0`, or a build that failed)
  4  the code to build, test or run does not compile; `check` and `fix`, which
     are asked whether it does, give 1
  5  it could not be done: a file that is not there or cannot be read or
     written, input that was refused, a request that failed

`cosmic sandbox` adds 124 to 127, and `cosmic lsp` gives 1 the meaning its
protocol does. A verb that runs a program (a file run, `-e`, `--standalone`,
`sandbox`, `tailscale run`) exits with the program's status, or 1 if it raised.

Standard output holds the result alone. Standard error says what went wrong,
and ends with a summary: `fix: 3 Teal files, 0 fixed, 12 ms`. A verb whose
output is data for a pipe prints no summary. `cosmic test` prints its summary
last on standard output, or on standard error with `--json`.

`cosmic help <verb>` says more of a verb whose output is data.
]]

--- The columns a line of the index may reach. A usage too wide to
--- leave room for its summary takes a line of its own, with the summary
--- under it.
local index_width <const> = 80

--- What `cosmic help fix` says of how it lays a file out, after the
--- options: the design of the formatter, which no other verb's help
--- needs.
local fix_layout = [[
Each line is decided from the parsed tree, not from adjacent tokens:
every keyword, operator, bracket and the spacing around it, so `local
x <const> = 5` cannot come back as `local x < const > = 5`. Lines keep
the breaks they had and are never rewrapped; type syntax keeps its
original bytes. Nothing is written until the result parses again to
the same tree, comments included.

Two columns of indentation per block apply to lines that open
something: a statement or a block's closing keyword. A line that
continues one keeps its column, moved with its statement, as do table
entries spread over several lines, a comment on a line of its own,
and the body of a record or enum, which is copied as read. Lining
those up is the author's judgement, not the tool's.]]

--- Returns the command-line notes shown after a verb's options: how it ends, taken from `spec`
--- (cmd/cosmic/verb_spec.tl) and wrapped here. `spec` is nil for a verb with none (a file run, `--standalone`, `-e`,
--- `--version`).
local function spec_notes(verb: string, spec: verb_spec.Spec?, width: integer): string
  local wide = math.min(width, help_width)
  if spec == nil then
    return reflow.wrapped("Prints only what its program prints, and exits with what it returns, " ..
        "as `cosmic help exit` says.", wide)
  end
  local paragraphs: mut {string} = {}
  if verb == "fix" then
    paragraphs[1] = if width < page_width then reflow.text(fix_layout, wide) else fix_layout end
  end
  local exits = spec.exits
  if exits ~= nil then
    paragraphs[#paragraphs + 1] = reflow.wrapped(exits, wide)
  elseif verb == "test" then
    paragraphs[#paragraphs + 1] = reflow.wrapped("After running tests, ends stdout with their summary, " ..
        "`test: 9 tests passed in 2 modules; ...` or `test: 2 of 9 tests failed, ...` (on stderr with `--json`), and exits " ..
        "as `cosmic help exit` says.", wide)
  elseif spec.summarizes_failure == true then
    paragraphs[#paragraphs + 1] = reflow.wrapped("Ends a run with a summary on stderr, `" .. verb ..
        ": ...`, whether it passed or failed, and exits as `cosmic help exit` says.", wide)
  else
    paragraphs[#paragraphs + 1] = reflow.wrapped("Ends a run that passes with a summary on stderr, `" ..
        verb .. ": ...`, and exits as `cosmic help exit` says.", wide)
  end
  return table.concat(paragraphs, "\n\n")
end

--- Returns the spec for `verb`: its own for `help`, the spec from `verb`'s own module ([`verb_list.find`]), or nil
--- for a verb with none (`run`, `standalone`, `eval`, `version`). Loading only that verb's module keeps
--- `cosmic help <verb>` and `cosmic <verb> --help` from loading every verb's requires.
local function spec_for(verb: string): verb_spec.Spec?
  if verb == "help" then return help.spec end
  return require("cmd.cosmic.verb_list").find(verb)
end

--- The text of `cosmic help <verb>`: the verb's docs, its options, then
--- what its spec says of its command line. `spec` is the verb's spec
--- ([`spec_for`]). `docs` is the verb's own text if already read
--- ([`verb_help`]).
local function verb_text(verb: string, spec: verb_spec.Spec?, width: integer, docs?: string): string
  local text = docs or verb_help({ verb }, width)[verb]
  assert(text, "verb_help answers each verb it is asked")
  return text .. "\n" .. spec_notes(verb, spec, width)
end

--- Returns the index `cosmic help` prints: what `cosmic` is, the starting guides, each verb's usage and purpose in
--- the sections [`cmd.cosmic.cli.groups`] lists, and where to read more. It is the help [`Flags.dispatch`] writes for
--- a program whose commands are the verbs. Each verb is listed as it is typed: a file run by the file, and
--- `--standalone`, `-e` and `--version` by their spelling.
local function index_help(width: integer): string
  local Cli = require("cmd.cosmic.cli")
  local Flags = require("cosmic.flags")
  local titles: mut {string} = {}
  local order: mut {string} = {}
  local group_of: mut {string: string} = {}
  for _, group in ipairs(Cli.groups) do
    local title = assert(group[1], "a group of Cli.groups opens with its title")
    titles[#titles + 1] = title
    for slot, verb in ipairs(group) do
      if slot > 1 then
        order[#order + 1] = verb
        group_of[verb] = title
      end
    end
  end
  local typed: mut {string: string} = { run = "" }
  for spelled, name in pairs(as_option) do
    typed[name] = spelled
  end
  local commands: mut {string: Flags.Command} = {}
  for _, verb in ipairs(order) do
    local command = assert(Cli.verbs[verb], "a grouped verb is one of Cli.verbs")
    local subcommands = command.subcommands
    -- A command that Flags.dispatch takes has one of the two.
    commands[verb] = { spec = if subcommands == nil then command.spec else nil end, subcommands = subcommands, about = assert(command.about),
      usage = command.usage, group = group_of[verb], typed = typed[verb] }
  end
  local index = assert(Flags.dispatch({ "--help" }, 1, commands, "cosmic", {
    groups = titles, order = order, usages = true, width = math.min(width, index_width),
    before = fitted(table.concat({
      "cosmic -- a runtime for self-contained command-line software",
      "",
      "cosmic runs Teal programs with a standard library that needs",
      "nothing installed, and builds them into single executables. Its",
      "verbs run code, work on a project, do quick jobs at the shell, and",
      "look things up.",
      "",
      "Start here: `cosmic docs quickstart` tours the standard library, and",
      "`cosmic docs project` builds a project with a module, tests, an",
      "example, a record with methods and a program with commands.",
    }, "\n"), width),
    after = fitted(table.concat({
      "More:",
      "  cosmic help <verb>       a verb's full text, with its options",
      "  cosmic help exit         exit codes and summaries",
      "  cosmic docs              every module: your own, then the library's",
      "  cosmic docs <module>     a module, or a symbol such as Fs.read",
      "  cosmic - [args]          run the Teal that standard input holds",
      "  cosmic --profile <dir> <file.tl|verb> ...",
      "                           record where a command's time goes",
      "  - for a file             standard input or output, where help says so",
      "",
      "Lua's io, os and debug are absent (print stays): `cosmic docs",
      "cosmic.removed` lists what replaces each.",
    }, "\n"), width),
  }))
  return index.help .. "\n"
end

--- The ending of each refusal of `help`'s own line, as Flags.dispatch ends every other verb's.
local help_usage <const> = "; usage: cosmic help [verb | exit | <verb> <subcommand>...]"

--- `cosmic help [verb | exit]`: the index, or one verb's full text, or the
--- exit codes, with no summary after it. `asked` is the verb `cosmic <verb> --help` asked about, or nil to
--- read the words after `help` itself. `asked_subs` are the words of the verb's subcommand `cosmic <verb>
--- <sub>... --help` asked about, if any.
function help.page(argv: {string}, asked: string?, asked_subs?: {string}): integer
  local order = require("cmd.cosmic.verb_help").order
  local verb_list = require("cmd.cosmic.verb_list")
  -- Cache maintenance must remain usable when this directory's candidate
  -- cannot build. Its help comes from this binary too, without opening a
  -- candidate database or passing through the stale-tool guard.
  if (asked == "cache" and #(asked_subs or {}) == 0) or (asked == nil and argv[2] == "cache" and argv[3] == nil) then
    local spec = assert(verb_list.find("cache"))
    log:say(verb_text("cache", spec, reader_width(), verb_help({ "cache" }, reader_width())["cache"]) .. "\n")
    return 0
  end
  -- The staleness guard `test` applies: a fingerprint compare when the
  -- tool is fresh. A verb's help is this binary's own ([`verb_help`]), so an edit to it must
  -- rebuild. A cache subcommand's help is this binary's alone, as above. A lean tool was held to the tree already.
  local cache_asked = asked == "cache" or (asked == nil and argv[2] == "cache")
  local code = if cache_asked or lean() then nil else require("cmd.cosmic.stale").exit(argv, true) end
  if code ~= nil then
    return code
  end
  local words: mut {string} = {}
  if asked ~= nil then words[#words + 1] = asked end
  if asked ~= nil then
    for _, word in ipairs(asked_subs or {}) do
      words[#words + 1] = word
    end
  end
  if asked == nil then
    local line = argv
    local second = argv[2]
    local spelled = if second ~= nil then as_option[second] else nil end
    if spelled ~= nil then
      -- A verb spelled as an option (`cosmic --standalone <file>`,
      -- `cosmic -e <chunk>`) is asked about by either spelling.
      local spelled_line: mut {string} = {}
      for slot, word in ipairs(argv) do
        spelled_line[#spelled_line + 1] = if slot == 2 then spelled else word end
      end
      line = spelled_line
    end
    local parsed, parse_trouble = require("cosmic.flags").parse(line, 2, { ["--help"] = { about = "the index" }, ["-h"] = { about = "the index" } })
    if parsed == nil then
      log:complain("help: " .. tostring(parse_trouble) .. help_usage)
      return 2
    end
    words = parsed.words
  end
  local requested = words[1]
  local asked_verb = if requested ~= nil then command_of(requested) else nil end
  local subcommands = if asked_verb ~= nil then asked_verb.subcommands else nil end
  if #words >= 2 and requested ~= nil and subcommands ~= nil then
    -- `cosmic help time add`, `cosmic help tailscale file get`: the subcommand's own help, as cosmic.flags
    -- writes it.
    local level: {string:flags.Command} = subcommands
    local named = typed_name(requested)
    local sub: flags.Command = assert(asked_verb)
    for slot = 2, #words do
      local word = assert(words[slot])
      local found = level[word]
      if found == nil then
        local names: mut {string} = {}
        for name, command in pairs(level) do
          if command.hidden ~= true and command.moved == nil then names[#names + 1] = name end
        end
        local what = if word == "" then "named by an empty word" else word .. require("cosmic.flags").meant(word, names) end
        log:complain("help: " .. named .. " has no command " .. what .. help_usage)
        return 2
      end
      -- A subcommand typed by no word is called as its parent alone.
      sub, named = found, if found.typed == "" then named else named .. " " .. word end
      local deeper = found.subcommands
      if deeper == nil and slot < #words then
        log:complain("help: " .. named .. " has no commands of its own, so " ..
            (if words[slot + 1] == "" then "none named by an empty word" else "not " .. assert(words[slot + 1]) end) .. help_usage)
        return 2
      end
      level = deeper or {}
    end
    log:say(require("cosmic.flags").help(sub, named, reader_width()) .. "\n")
    return 0
  end
  if requested ~= nil then
    local known = requested == "exit"
    for _, verb in ipairs(order) do
      if verb == requested then
        known = true
        break
      end
    end
    local gone = verb_list.removed[requested]
    if gone ~= nil and not known then
      log:complain("help: cosmic " .. requested .. " was removed: " .. gone)
      return 2
    end
    if requested == "" then
      log:complain("help: no such verb: an empty word names none" .. help_usage)
      return 2
    end
    if not known then
      local topics: mut {string} = { "exit" }
      for _, verb in ipairs(order) do
        topics[#topics + 1] = verb
      end
      local hint = verb_list.hints[requested]
      log:complain("help: no such verb: " .. requested ..
          (if hint ~= nil then "; " .. hint else require("cosmic.flags").meant(requested, topics) end) .. help_usage)
      return 2
    end
    local extra = words[2]
    if extra ~= nil then
      local named = if requested == "exit" or requested == "run" then requested else typed_name(requested) end
      if extra == "" then
        log:complain("help: " .. named .. " has no command named by an empty word" .. help_usage)
        return 2
      end
      log:complain("help: " .. named .. " has no command with help of its own, so not " .. extra ..
          "; `cosmic help " .. requested .. "` is all of its help" .. help_usage)
      return 2
    end
    if requested == "exit" then
      log:say(fitted(exit_text, reader_width()))
    else
      log:say(verb_text(requested, spec_for(requested), reader_width()) .. "\n")
    end
    return 0
  end
  log:say(index_help(reader_width()))
  return 0
end

help.spec = {
  name = "help",
  guide = "none: the verb that describes the others, itself described by `cosmic help help`",
  tests = { "cmd.cosmic.verbs_store_test" },
  run = function(argv: {string}): integer
    return help.page(argv, nil)
  end,
  -- Its output is the text asked for, and nothing after it: a summary would be one more line to read past.
  bare = true,
  exits = "`help` prints only the requested text. It exits 0 on success, 2 when it refuses its " ..
    "command line or does not know the verb or topic, and 3 when the tool is older than the tree and does not " ..
    "rebuild itself.",
  reads = true,
  recheck_on_refusal = false,
}

--- Every text `cosmic help` prints, by what asks for it: `""` is the
--- index, `exit` its page, and each verb of [`cmd.cosmic.cli.order`] its own,
--- so a check reads what a user reads.
function help.texts(): {string: string}
  local Cli = require("cmd.cosmic.cli")
  local out: mut {string: string} = { [""] = index_help(page_width), exit = exit_text }
  local texts = verb_help(Cli.order, page_width)
  for _, verb in ipairs(Cli.order) do
    out[verb] = verb_text(verb, spec_for(verb), page_width, texts[verb])
  end
  return out
end

--- Returns the verbs as internal/build/ reads them ([`internal.build.help_source`]), in the order help prints them.
--- Each verb is a command in a docs view, documented by its module's overview ([`cmd.cosmic.help.test`]), with its
--- options as data (a `spec` of [`cmd.cosmic.cli.verbs`]). They are shown and searched as the binary doing the lookup
--- has them.
function help.verbs(): help_source.Verbs
  local Cli = require("cmd.cosmic.cli")
  local Flags = require("cosmic.flags")
  local names: mut {string} = {}
  for verb in pairs(Cli.verbs) do
    names[#names + 1] = verb
  end
  table.sort(names)
  local commands: mut {Doc.Command} = {}
  for _, verb in ipairs(names) do
    local spec = assert(Cli.verbs[verb]).spec
    local options = if spec ~= nil then Flags.options(spec) else nil end
    commands[#commands + 1] = { name = verb, module = "cmd.cosmic.help." .. verb, symbol = "", options = options }
  end
  return { order = Cli.order, commands = commands }
end

help.as_option = as_option

return help
