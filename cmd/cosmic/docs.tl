--- The `docs` verb: its command line, and what it prints of the databases [`internal.build.docs`] opens.

local Clock = require("cosmic.clock")
local Doc = require("cosmic.doc")
local String = require("cosmic.string")
local type Flags = require("cosmic.flags")
local type Json = require("cosmic.json")
local clock = require("internal.build.clock")
local docs = require("internal.build.docs")
local logger = require("internal.build.logger")
local verb_spec = require("cmd.cosmic.verb_spec")
local TerminalText = require("internal.build.terminal_text")
local log = logger.log

local record docs_verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- What a lookup's summary says of a result its build did not leave as the tree stands; `uses` says it too.
  stale_note: function(verb: string, built: boolean, trouble: string, sources: docs.Sources): string
end

--- What a lookup's summary says of the result where its build did not
--- leave the projection as the tree stands ([`rebuild.here`]), "" where it
--- did: from the last build, or from cosmic's own docs alone where the
--- project has none this tool reads, and why -- the tree's refusal, or
--- another run holding the build ([`rebuild.held`]). The tree's refusal is said there alone, in
--- the summary a reader sees beside the result; any other trouble is said
--- on a line of its own too, being the host's rather than the tree's. `sources` are the
--- databases the lookup reads ([`docs.databases`]).
function docs_verb.stale_note(verb: string, built: boolean, trouble: string, sources: docs.Sources): string
  local why = trouble
  if built then
    why = require("internal.build.rebuild").held()
    if why == "" then return "" end
  elseif #require("internal.build.rebuild").refused() == 0 then
    log:complain(verb .. ": not rebuilt: " .. trouble)
    why = "not rebuilt"
  end
  local from = if #sources.opened > 0 then "from the last build"
    else "from cosmic's own docs, there being no build of the tree by this tool" end
  return from .. " (" .. why .. ")"
end

--- `cosmic docs --book`: prints [`DocsBook.read`] of this cosmic as one line of JSON.
local function printed_book(parsed: Flags.Parsed): integer
  local bare = require("internal.build.bare")
  local function complain(line: string) log:complain("docs: " .. line) end
  if #parsed.words > 0 or parsed.set["--json"] == true or parsed.set["--brief"] == true then
    return require("cosmic.flags").refuser(require("cmd.cosmic.help.docs"), "cosmic docs", complain)("--book prints every page, and takes nothing else")
  end
  local databases = require("cosmic.store").databases()
  -- It loads the help of every verb, which no other use of this module is to pay for.
  local book, why = require("cmd.cosmic.docs_book").read(require("cosmic.array").at(databases, #databases))
  if book == nil then
    complain(tostring(why))
    return bare.undone
  end
  local pages: mut {string: Json.Value} = {}
  for address, page in pairs(book.pages) do
    pages[address] = { title = page.title, about = page.about, markdown = page.markdown }
  end
  return bare.print_json(bare.out, complain, { version = book.version, names = book.names, programs = book.programs, pages = pages })
end

--- `cosmic docs <words...>`: prints what [`Doc.answer`] says of the
--- words, then its summary on stderr; fails when a word finds nothing.
--- With `--json` it prints [`Doc.records`] instead.
local function run(read: verb_spec.Read): integer
  local parsed = read.line
  local exit = require("internal.build.reboot").stale_exit(read.argv, true)
  if exit ~= nil then
    return exit
  end
  if parsed.set["--book"] == true then return printed_book(parsed) end
  local built, build_trouble = require("internal.build.rebuild").here("docs")
  local started = Clock.monotonic_ns()
  local sources = docs.databases()
  local stale = docs_verb.stale_note("docs", built, build_trouble, sources)
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then
    log:complain("docs: " .. view_trouble)
    return 5
  end
  if parsed.set["--json"] == true then
    local records, records_trouble = docs.record_lines(view, parsed.words, stale ~= "")
    if records == nil then
      log:complain("docs: " .. tostring(records_trouble))
      return 5
    end
    for _, line in ipairs(records.lines) do
      log:say(line)
    end
    -- The records have no summary but this one, for a stale result, which a query that finds nothing hears too.
    if stale ~= "" then local _, _ = logger.summary("docs", "answered " .. stale) end
    return if records.found then 0 else 1 end
  end
  local ask = if parsed.set["--brief"] == true then Doc.brief else Doc.answer end
  local answer, trouble = ask(view, parsed.words)
  if answer == nil then
    log:complain("docs: " .. tostring(trouble))
    return 5
  end
  for _, line in ipairs(answer.lines) do
    log:say(TerminalText.lines(line))
  end
  local said = answer.said .. (if stale ~= "" then ", " .. stale else "" end)
  if not answer.found then
    local _, _ = logger.summary("docs", said .. ", " .. clock.took(started))
    return 1
  end
  local _, _ = logger.summary("docs", said .. ", " ..
      String.counted(#view.databases, "database") .. ", " .. clock.took(started))
  return 0
end

--- The `docs` verb as [`cmd/cosmic/verb_list.tl`] lists it.
docs_verb.spec = {
  name = "docs",
  summarizes_failure = true,
  guide = "looking up a symbol and where it is used",
  tests = { "internal.build.docs_test", "cmd.cosmic.docs_book_tool_test" },
  parsed = run,
  bare = false,
  reads = true,
}

return docs_verb
