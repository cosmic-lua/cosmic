--- The `help` verb, and the text of every verb's help: the index `cosmic help` prints, each verb's page from its
--- module's overview ([`cmd.cosmic.help.test`], ...) and its spec, and the exit codes. [`cmd.cosmic.dispatch`]
--- requires it only where a line asks for help, or a mistyped verb is told what was meant, so `-e` and `--version`
--- load none of it.

local reflow = require("cmd.cosmic.reflow")
local logger = require("internal.build.logger")
local type Doc = require("cosmic.doc")
local String = require("cosmic.string")
local type flags = require("cosmic.flags")
local type help_source = require("internal.build.help_source")
local type verb_spec = require("cmd.cosmic.verb_spec")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the overviews of `docs`.
local _ = require("internal.build.reads.all")
local log = logger.log

local record help
  --- The verbs spelled as options, by that spelling.
  as_option: {string:string}
  --- The verb's registration: see cmd/cosmic/verb_spec.tl. cmd/cosmic/verb_list.tl does not load it, as
  --- this module reads that table: [`cmd.cosmic.dispatch`]'s `spec_of` and [`spec_for`] here answer it.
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

--- The verb `verb`'s command, loaded from its own module of cmd/cosmic/help/ alone ([`cmd.cosmic.cli`] loads every
--- verb's), or nil for a word that names none.
local function command_of(verb: string): flags.Command?
  local entry = require("cmd.cosmic.verb_list").verbs[verb]
  return if entry ~= nil then entry.command() else nil end
end

--- The overview of `module` in the program's own databases, or nil where none documents it. The program's own is
--- the tree's, as [`help.page`] holds the tool to the tree first; it is read by the one row it is, as resolving every
--- module's owner ([`cosmic.doc`]'s view) costs more than the rest of the page.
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

--- The full text of each verb's `cosmic help <verb>`, generated from
--- the overview of the verb's own module ([`cmd.cosmic.help.run`],
--- [`cmd.cosmic.help.test`], ...) so this wording is never a second,
--- hand-kept copy of what `cosmic docs build` (or any verb
--- [`cmd.cosmic.cli.order`] names) already says.
--- Falls back to naming the lookup that failed, rather than silently
--- dropping a verb from its own help, if a verb module's database row
--- is ever missing.
--- @param verbs the verbs to print
--- @return each verb's text, by verb
local function verb_help(verbs: {string}): {string: string}
  local link_text = require("internal.cosmic.link_text")
  local out: mut {string: string} = {}
  for _, verb in ipairs(verbs) do
    local module = "cmd.cosmic.help." .. verb
    local text, trouble = overview_of(module)
    local lines: mut {string} = {}
    if text == nil then
      lines[#lines + 1] = "(" .. module .. ": " .. trouble .. ")"
    elseif text == false then
      lines[#lines + 1] = "(" .. module .. ": not found)"
    else
      local command = command_of(verb)
      if command ~= nil then
        lines[#lines + 1] = require("cosmic.flags").help(command, typed_name(verb), page_width)
        lines[#lines + 1] = ""
      end
      -- Each verb's text is laid out at help_width, whatever its source's breaks.
      lines[#lines + 1] = reflow.text(link_text.unlinked(text), help_width)
    end
    lines[#lines + 1] = ""
    out[verb] = table.concat(lines, "\n")
  end
  return out
end

--- What follows the list of bare verbs in the paragraph that names them,
--- before the sentence each bare verb's spec gives for its exit codes.
local help_exit = "exits 0 when it passed; 1 when it failed; 2 when its command line was refused -- an option, an argument or a verb it does not know; 3 when the tool is older than the tree and did not rebuild itself (`COSMIC_AUTO_BOOT=0`, or a boot that failed); 4 when `test` or `build` found that the tree, or a module a named run needs (all of it, for a test named without its file), did not compile -- the checker refused it, or it does not parse -- even when tests failed too, since they ran on a tree that is not whole; a failing test alone is 1, as is a line-coverage floor `test --min` or `--min-file` was given and the run did not meet, as is a failure to read, stage or write (a database, a file). Exit 5 is a run that could not do what was asked: a file it could not read or write, input data it refused, or a request that failed; the verbs whose sentences below name it give it. Its stdout is its result alone. Its stderr says what went wrong, and a run that passed ends there in a summary of how it went, `fix: 3 Teal files, 0 fixed, 12 ms`. `test`'s summary is its result instead, last on stdout once its tests ran (on stderr with `--json`), whether they passed or not: `test: 9 tests passed in 2 modules; ...` or `test: 2 of 9 tests failed, ...` (a floor not met adds `; coverage floor not met: ...` to either)."

--- What `cosmic help exit` says of what is not a verb.
local help_programs = "A file run, `--standalone` and `-e` are not verbs of that kind: each prints only what its program prints and exits with what it returns, or 4 when the file, or a module it requires, did not compile (a program that returns 4 itself reads the same). `--version` is not one either: it prints its one line."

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

--- What each verb's own text says of its command line, after its
--- options: what it takes and how it ends, from the verb's spec
--- (cmd/cosmic/verb_spec.tl) and wrapped here.
--- @param verb the verb's name
--- @param spec the verb's spec, or nil for a verb that has none (a file
---   run, `--standalone`, `-e`, `--version`)
local function spec_notes(verb: string, spec: verb_spec.Spec?): string
  if spec == nil then
    return reflow.wrapped("Prints only what its program prints, and exits with what it returns, " ..
        "as `cosmic help exit` says.", help_width)
  end
  local paragraphs: mut {string} = {}
  if verb == "fix" then
    paragraphs[1] = fix_layout
  end
  paragraphs[#paragraphs + 1] = reflow.wrapped("Takes " .. spec.takes .. ".", help_width)
  local exits = spec.exits
  if exits ~= nil then
    paragraphs[#paragraphs + 1] = reflow.wrapped(exits, help_width)
  elseif verb == "test" then
    paragraphs[#paragraphs + 1] = reflow.wrapped("Once its tests ran, ends its stdout in their summary, " ..
        "`test: 9 tests passed in 2 modules; ...` or `test: 2 of 9 tests failed, ...` (on stderr with `--json`), and exits " ..
        "as `cosmic help exit` says.", help_width)
  elseif spec.summarizes_failure == true then
    paragraphs[#paragraphs + 1] = reflow.wrapped("Ends a run with a summary on stderr, `" .. verb ..
        ": ...`, whether it passed or failed, and exits as `cosmic help exit` says.", help_width)
  else
    paragraphs[#paragraphs + 1] = reflow.wrapped("Ends a run that passed with a summary on stderr, `" ..
        verb .. ": ...`, and exits as `cosmic help exit` says.", help_width)
  end
  return table.concat(paragraphs, "\n\n")
end

--- The text of `cosmic help exit`: the exit codes and summary the verbs
--- share, then how each bare verb exits.
--- @param specs every verb's spec, in help's order
local function exit_help(specs: {verb_spec.Spec}): string
  local bare: mut {string} = {}
  local failing: mut {string} = {}
  local sentences: mut {string} = {}
  for _, spec in ipairs(specs) do
    if spec.bare then
      bare[#bare + 1] = "`" .. spec.name .. "`"
      sentences[#sentences + 1] = spec.exits or ""
    end
    if spec.summarizes_failure == true then
      failing[#failing + 1] = "`" .. spec.name .. "`"
    end
  end
  return reflow.wrapped("Every verb but " .. String.listed(bare) .. " " .. help_exit .. " " ..
      String.listed(failing) .. " end a failed run in one too: what it found nothing of, or what is left " ..
      "to fix. " ..
      help_programs .. " " .. table.concat(sentences, " "), help_width) .. "\n"
end

--- The spec `help` reads for `verb`: its own for `help`, else the verb's
--- from its module alone ([`verb_list.find`]), or nil for a verb with
--- none (`run`, `standalone`, `eval`, `version`). Loading no other verb's
--- module keeps `cosmic help <verb>` and `cosmic <verb> --help` from
--- paying for every verb's requires.
local function spec_for(verb: string): verb_spec.Spec?
  if verb == "help" then return help.spec end
  return require("cmd.cosmic.verb_list").find(verb)
end

--- The text of `cosmic help <verb>`: the verb's docs, its options, then
--- what its spec says of its command line.
--- @param spec the verb's spec ([`spec_for`])
--- @param docs the verb's own text if already read ([`verb_help`])
local function verb_text(verb: string, spec: verb_spec.Spec?, docs?: string): string
  local text = docs or verb_help({ verb })[verb]
  assert(text, "verb_help answers each verb it is asked")
  return text .. "\n" .. spec_notes(verb, spec)
end

--- The index `cosmic help` prints: what `cosmic` is, the guides to
--- start from, each verb's usage and purpose in the sections
--- [`cmd.cosmic.cli.groups`] names, and where to read more. It is the help
--- [`Flags.dispatch`] writes of a program whose commands are the verbs,
--- each listed as it is typed: a file run by the file, and
--- `--standalone`, `-e` and `--version` by their spelling.
local function index_help(): string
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
    commands[verb] = { spec = command.spec, about = assert(command.about), usage = command.usage,
      group = group_of[verb], typed = typed[verb] }
  end
  local index = assert(Flags.dispatch({ "--help" }, 1, commands, "cosmic", {
    groups = titles, order = order, usages = true, width = index_width,
    before = table.concat({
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
    }, "\n"),
    after = table.concat({
      "More:",
      "  cosmic help <verb>       a verb's full text, with its options",
      "  cosmic help exit         exit codes and summaries",
      "  cosmic docs              every module of the standard library",
      "  cosmic docs <module>     a module, or a symbol such as Fs.read",
      "  cosmic - [args]          run the Teal that standard input holds",
      "  cosmic --profile <dir> <file.tl|verb> ...",
      "                           record where a command's time goes",
      "  - for a file             standard input or output, where help says so",
      "",
      "Lua's io, os and debug are absent (print stays): `cosmic docs",
      "cosmic.removed` names what replaces each.",
    }, "\n"),
  }))
  return index.help .. "\n"
end

--- The ending of each refusal of `help`'s own line, as Flags.dispatch ends every other verb's.
local help_usage <const> = "; usage: cosmic help [verb | exit | <verb> <subcommand>...]"

--- `cosmic help [verb | exit]`: the index, or one verb's full text, or the
--- exit codes, with no summary after it.
--- @param asked the verb `cosmic <verb> --help` asked about, or nil to
---   read the words after `help` itself
--- @param asked_subs the words of the verb's subcommand `cosmic <verb> <sub>... --help` asked about, if any
function help.page(argv: {string}, asked: string?, asked_subs?: {string}): integer
  local verb_list = require("cmd.cosmic.verb_list")
  -- Cache maintenance must remain usable when this directory's candidate
  -- cannot build. Its help comes from this binary too, without opening a
  -- candidate database or passing through the stale-tool guard.
  if (asked == "cache" and #(asked_subs or {}) == 0) or (asked == nil and argv[2] == "cache" and argv[3] == nil) then
    local spec = assert(verb_list.find("cache"))
    log:say(verb_text("cache", spec, verb_help({ "cache" }).cache) .. "\n") -- checked: map_field
    return 0
  end
  -- The staleness guard `test` applies: a fingerprint compare when the
  -- tool is fresh. A verb's help is this binary's own ([`verb_help`]), so an edit to it must
  -- rebuild. A cache subcommand's help is this binary's alone, as above.
  local cache_asked = asked == "cache" or (asked == nil and argv[2] == "cache")
  local code = if cache_asked then nil else require("cmd.cosmic.stale").exit(argv, true) end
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
      log:complain("help: " .. parse_trouble .. help_usage)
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
        log:complain("help: " .. named .. " has no commands of its own, so not " .. assert(words[slot + 1]) .. help_usage)
        return 2
      end
      level = deeper or {}
    end
    log:say(require("cosmic.flags").help(sub, named, page_width) .. "\n")
    return 0
  end
  if requested ~= nil then
    local known = requested == "exit"
    for _, verb in ipairs(verb_list.order) do
      if verb == requested then
        known = true
        break
      end
    end
    local gone = verb_list.removed[requested]
    if gone ~= nil then
      log:complain("help: cosmic " .. requested .. " was removed: " .. gone)
      return 2
    end
    if not known then
      local topics: mut {string} = { "exit" }
      for _, verb in ipairs(verb_list.order) do
        topics[#topics + 1] = verb
      end
      local hint = verb_list.hints[requested]
      log:complain("help: no such verb: " .. requested ..
          (if hint ~= nil then "; " .. hint else require("cosmic.flags").meant(requested, topics) end) .. help_usage)
      return 2
    end
    local extra = words[2]
    if extra ~= nil then
      local spec = spec_for(requested)
      local slot_of = if spec ~= nil and spec.own_line == true then spec.program_slot else nil end
      local named = if requested == "exit" or requested == "run" then requested else typed_name(requested) end
      local beyond = words[3]
      if extra == "" then
        log:complain("help: " .. named .. " has no command named by an empty word" .. help_usage)
        return 2
      elseif spec == nil or slot_of == nil then
        log:complain("help: " .. named .. " has no command with help of its own, so not " .. extra ..
            "; `cosmic help " .. requested .. "` is all of its help" .. help_usage)
        return 2
      elseif beyond ~= nil then
        log:complain("help: " .. named .. " " .. extra .. " is asked about alone, not with " .. ("%q"):format(beyond) .. help_usage)
        return 2
      end
      -- A verb that reads its own line and names commands in it (`todos`) prints their help itself. One whose help
      -- is the verb's (`todos list`) has no slot. The line is the command and `--help` alone, so it runs nothing.
      if slot_of(words) ~= nil then return spec.run({ requested, extra, "--help" }) end
    end
    if requested == "exit" then
      local specs = verb_list.specs()
      specs[#specs + 1] = help.spec
      log:say(exit_help(specs))
    else
      log:say(verb_text(requested, spec_for(requested)) .. "\n")
    end
    return 0
  end
  log:say(index_help())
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
  exits = "`help` prints the text asked for and nothing after; it exits 0 when it did, 2 when it refuses its " ..
    "command line or does not know the verb or topic, and 3 when the tool is older than the tree and did not " ..
    "rebuild itself.",
  reads = true,
  recheck_on_refusal = false,
  takes = "a verb, or `exit`",
}

--- Every text `cosmic help` prints, by what asks for it: `""` is the
--- index, `exit` its page, and each verb of [`cmd.cosmic.cli.order`] its own,
--- so a check reads what a user reads.
function help.texts(): {string: string}
  local Cli = require("cmd.cosmic.cli")
  local verb_list = require("cmd.cosmic.verb_list")
  local specs = verb_list.specs()
  specs[#specs + 1] = help.spec
  local out: mut {string: string} = { [""] = index_help(), exit = exit_help(specs) }
  local texts = verb_help(Cli.order)
  for _, verb in ipairs(Cli.order) do
    out[verb] = verb_text(verb, spec_for(verb), texts[verb])
  end
  return out
end

--- The verbs as internal/build/ reads them ([`internal.build.help_source`]): in the order help prints them, and each as a command of
--- a docs view, documented by its module's overview ([`cmd.cosmic.help.test`]), with its options as data (a `spec` of
--- [`cmd.cosmic.cli.verbs`]), shown and searched as the binary doing the lookup has them.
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
