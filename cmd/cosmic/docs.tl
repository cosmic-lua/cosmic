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
local TerminalText = require("cosmic.terminal_text")
local log = logger.log

local record docs_verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- Returns the summary note when a lookup's build could not match the current tree. `uses` calls this too.
  stale_note: function(verb: string, built: boolean, trouble: string, sources: docs.Sources): string
end

--- Returns the summary note when the build could not update the projection to match the tree ([`rebuild.here`]), or
--- "" when it did. The note says whether the result comes from the last build or from cosmic's own docs alone (when
--- the project has no database this tool can read), and gives the reason: either the tree refused to build, or
--- another run held the build ([`rebuild.held`]). A tree refusal is shown only in this summary beside the result. Any
--- other error is also logged on its own line, because it comes from the host rather than the tree. `sources` are the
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
    else "from cosmic's own docs, because this tool has no build of the tree" end
  return from .. " (" .. why .. ")"
end

--- `cosmic docs --book`: prints [`DocsBook.read`] of this cosmic as one line of JSON.
local function printed_book(parsed: Flags.Parsed): integer
  local bare = require("internal.build.bare")
  local function complain(line: string) log:complain("docs: " .. line) end
  if #parsed.words > 0 or parsed.set["--json"] == true or parsed.set["--brief"] == true then
    return require("cosmic.flags").refuser(require("cmd.cosmic.help.docs"), "cosmic docs", complain)("--book prints every page, and takes nothing else")
  end
  -- Loaded here because it loads every verb's help, which other callers of this module do not need.
  local book, why = require("cmd.cosmic.docs_book").own()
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
    -- JSON output prints no summary unless the result is stale, even when the query finds nothing.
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
