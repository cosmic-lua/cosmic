--- The `docs` and `uses` verbs: their command lines, and what they print of the databases [`build.docs`] opens.

local Clock = require("cosmic.clock")
local DocsCommand = require("cmd.cosmic.help.docs")
local Doc = require("cosmic.doc")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local UsesCommand = require("cmd.cosmic.help.uses")
local clock = require("build.clock")
local docs = require("build.docs")
local logger = require("build.logger")
local narrow = require("build.narrow")
local verb_spec = require("cmd.cosmic.verb_spec")
local log = logger.log

local record docs_verb
  --- The verbs' registrations: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  uses_spec: verb_spec.Spec
end

--- What a lookup's summary says of the result where its build did not
--- leave the projection as the tree stands ([`rebuild.here`]), "" where it
--- did: from the last build, or from cosmic's own docs alone where the
--- project has none this tool reads, and why -- the tree's refusal, or
--- another run holding the build ([`rebuild.held`]). The tree's refusal is said there alone, in
--- the summary a reader sees beside the result; any other trouble is said
--- on a line of its own too, being the host's rather than the tree's.
--- @param sources the databases the lookup reads ([`docs.databases`])
local function stale_note(verb: string, built: boolean, trouble: string, sources: docs.Sources): string
  local why = trouble
  if built then
    why = require("build.rebuild").held()
    if why == "" then return "" end
  elseif #require("build.rebuild").refused() == 0 then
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
    log:complain("docs: " .. parse_trouble)
    return 2
  end
  local exit = require("build.reboot").stale_exit(argv, true)
  if exit ~= nil then
    return exit
  end
  local built, build_trouble = require("build.rebuild").here("docs")
  local started = Clock.monotonic_ns()
  local sources = docs.databases()
  local stale = stale_note("docs", built, build_trouble, sources)
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then
    log:complain("docs: " .. view_trouble)
    return 1
  end
  if parsed.set["--json"] == true then
    local records, records_trouble = docs.record_lines(view, parsed.words, stale ~= "")
    if records == nil then
      log:complain("docs: " .. tostring(records_trouble))
      return 1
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
    return 1
  end
  for _, line in ipairs(answer.lines) do
    log:say(line)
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

--- `cosmic uses --unused [path...]`: each exported function of the tree's own modules -- in a file under the paths,
--- when given -- that no code outside its own file uses, tests left out ([`Doc.unused`]), as `file:line: Module.name`
--- and where it is used: `(used nowhere)`, `(used by its own file)`, `(used by tests)` or `(used by its own file and
--- tests)`.
local function run_unused(words: {string}): integer
  local built, build_trouble = require("build.rebuild").here_built("uses")
  local started = Clock.monotonic_ns()
  local sources = docs.databases()
  local stale = stale_note("uses", built, build_trouble, sources)
  if stale ~= "" then stale = ", " .. stale end
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then
    log:complain("uses: " .. view_trouble)
    return 1
  end
  local found, trouble = Doc.unused(view)
  if found == nil then
    log:complain("uses: " .. tostring(trouble))
    return 1
  end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain("uses: " .. tostring(root_trouble))
    return 1
  end
  local paths = narrow.paths(root, words)
  local shown = 0
  for _, unused in ipairs(found) do
    if narrow.holds(paths, unused.file) then
      local by: mut {string} = {}
      if unused.own_file then by[#by + 1] = "its own file" end
      if unused.tests then by[#by + 1] = "tests" end
      local where = if #by == 0 then "used nowhere" else "used by " .. table.concat(by, " and ") end
      log:say(unused.file .. ":" .. tostring(unused.line) .. ": " .. unused.symbol .. " (" .. where .. ")")
      shown = shown + 1
    end
  end
  local _, _ = logger.summary("uses", String.counted(shown, "function") .. " no other file uses" .. stale .. ", " ..
      clock.took(started))
  return 0
end

--- `cosmic uses <symbol> [path...]`: every place that refers to the
--- symbol, one `file:line` per line -- only those in a file under one
--- of the paths, when there are any -- then its summary on stderr. A link is
--- marked `link`; the symbol may be a file instead, which only links
--- name ([`doc/writing.md`], `doc/writing.md#every-example-runs`).
local function run_uses(argv: {string}): integer
  local parsed, parse_trouble = Flags.parse(argv, 2, assert(UsesCommand.spec))
  if parsed == nil then
    log:complain("uses: " .. parse_trouble)
    return 2
  end
  if parsed.set["--unused"] == true then
    local exit = require("build.reboot").stale_exit(argv, true)
    if exit ~= nil then return exit end
    return run_unused(parsed.words)
  end
  local query = parsed.words[1] or ""
  if query == "" then
    log:complain("uses: which symbol? as declared (Fs.read) or by its last name (read), " ..
        "or which file (doc/writing.md, doc/writing.md#heading)")
    return 2
  end
  local exit = require("build.reboot").stale_exit(argv, true)
  if exit ~= nil then
    return exit
  end
  local built, build_trouble = require("build.rebuild").here_built("uses")
  local started = Clock.monotonic_ns()
  local sources = docs.databases()
  local stale = stale_note("uses", built, build_trouble, sources)
  if stale ~= "" then stale = ", " .. stale end
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then
    log:complain("uses: " .. view_trouble)
    return 1
  end
  local found, trouble = Doc.uses(view, query)
  if found == nil then
    log:complain("uses: " .. tostring(trouble))
    return 1
  end
  local words: mut {string} = {}
  for slot, word in ipairs(parsed.words) do
    if slot >= 2 then words[#words + 1] = word end
  end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain("uses: " .. tostring(root_trouble))
    return 1
  end
  local paths = narrow.paths(root, words)
  local shown = 0
  for _, use in ipairs(found) do
    if narrow.holds(paths, use.from_file) then
      local target = if use.symbol ~= "" then use.module .. " " .. use.symbol else use.module end
      if use.link and use.module == "" then
        target = use.path .. (if use.anchor ~= "" then "#" .. use.anchor else "" end)
      end
      log:say(use.from_file .. ":" .. tostring(use.line) .. ": " .. (if use.link then "link " else "" end) .. target)
      shown = shown + 1
    end
  end
  if shown == 0 then
    local where = if #paths > 0 then " under " .. table.concat(paths, ", ") else "" end
    local _, _ = logger.summary("uses", "nothing" .. where .. " refers to '" .. query .. "'" .. stale .. ", " ..
        clock.took(started))
    return 1
  end
  local _, _ = logger.summary("uses", String.counted(shown, "place") .. stale .. ", " .. clock.took(started))
  return 0
end

--- The `docs` verb as [`cmd/cosmic/verb_list.tl`] lists it.
docs_verb.spec = {
  name = "docs",
  summarizes_failure = true,
  guide = "looking up a symbol and where it is used",
  tests = { "build.docs_test" },
  run = function(argv: {string}): integer return run(argv) end,
  bare = false,
  reads = true,
  takes = "words to search for",
}

--- The `uses` verb as [`cmd/cosmic/verb_list.tl`] lists it.
docs_verb.uses_spec = {
  name = "uses",
  summarizes_failure = true,
  guide = "looking up a symbol and where it is used",
  tests = { "build.docs_test" },
  run = run_uses,
  bare = false,
  reads = true,
  takes = "paths after its symbol",
}

return docs_verb
