--- The `docs` verb: its command line, and what it prints of the databases [`internal.build.docs`] opens.

local Clock = require("cosmic.clock")
local DocsCommand = require("cmd.cosmic.help.docs")
local Doc = require("cosmic.doc")
local Flags = require("cosmic.flags")
local String = require("cosmic.string")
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
--- on a line of its own too, being the host's rather than the tree's.
--- @param sources the databases the lookup reads ([`docs.databases`])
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

--- `cosmic docs <words...>`: prints what [`Doc.answer`] says of the
--- words, then its summary on stderr; fails when a word finds nothing.
--- With `--json` it prints [`Doc.records`] instead.
local function run(argv: {string}): integer
  local parsed, parse_trouble = Flags.parse(argv, 2, assert(DocsCommand.spec))
  if parsed == nil then
    log:complain("docs: " .. tostring(parse_trouble))
    return 2
  end
  local exit = require("internal.build.reboot").stale_exit(argv, true)
  if exit ~= nil then
    return exit
  end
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
  tests = { "internal.build.docs_test" },
  run = function(argv: {string}): integer return run(argv) end,
  bare = false,
  reads = true,
  takes = "words to search for",
}

return docs_verb
