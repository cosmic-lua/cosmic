--- The `uses` verb: its command line, and what it prints of where the tree's symbols are used, from the databases
--- [`internal.build.docs`] opens.

local Clock = require("cosmic.clock")
local Doc = require("cosmic.doc")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local UsesCommand = require("cmd.cosmic.help.uses")
local clock = require("internal.build.clock")
local docs = require("internal.build.docs")
local docs_verb = require("cmd.cosmic.docs")
local logger = require("internal.build.logger")
local narrow = require("internal.build.narrow")
local verb_spec = require("cmd.cosmic.verb_spec")
local TerminalText = require("internal.build.terminal_text")
local log = logger.log

local record uses_verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- `object` as one line of JSON, for `--json`: each string in it as UTF-8 ([`String.as_utf8`]), so a path of other
--- bytes is still a line.
local function json_line(object: {string: Json.Value})
  local text: mut {string: Json.Value} = {}
  for key, value in pairs(object) do
    text[key] = if value is string then String.as_utf8(value) else value end
  end
  log:say(Json.encode(text)!)
end

--- `cosmic uses --unused [path...]`: each exported function of the tree's own modules -- in a file under the paths,
--- when given -- that no code outside its own file uses, tests left out ([`Doc.unused`]), as `file:line: Module.name`
--- and where it is used: `(used nowhere)`, `(used by its own file)`, `(used by tests)` or `(used by its own file and
--- tests)`. With `--json` each is a line of JSON instead: `path`, `line`, `module`, `symbol`, `own_file` and `tests`.
local function run_unused(words: {string}, json: boolean): integer
  local built, build_trouble = require("internal.build.rebuild").here_built("uses")
  local started = Clock.monotonic_ns()
  local sources = docs.databases()
  local stale = docs_verb.stale_note("uses", built, build_trouble, sources)
  if stale ~= "" then stale = ", " .. stale end
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then
    log:complain("uses: " .. view_trouble)
    return 5
  end
  local found, trouble = Doc.unused(view)
  if found == nil then
    log:complain("uses: " .. tostring(trouble))
    return 5
  end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain("uses: " .. tostring(root_trouble))
    return 5
  end
  local paths = narrow.paths(root, words)
  local shown = 0
  for _, unused in ipairs(found) do
    if narrow.holds(paths, unused.file) then
      local by: mut {string} = {}
      if unused.own_file then by[#by + 1] = "its own file" end
      if unused.tests then by[#by + 1] = "tests" end
      local where = if #by == 0 then "used nowhere" else "used by " .. table.concat(by, " and ") end
      if json then
        json_line({ path = unused.file, line = unused.line, module = unused.module, symbol = unused.symbol,
          own_file = unused.own_file, tests = unused.tests })
      else
        log:say(TerminalText.lines(unused.file .. ":" .. tostring(unused.line) .. ": " .. unused.symbol .. " (" .. where .. ")"))
      end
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
--- name ([`doc/writing.md`], `doc/writing.md#every-example-runs`). With
--- `--json` each place is a line of JSON instead: `path`, `line`, `link`,
--- and what it refers to, `module` and `symbol`, or a link's `file` and
--- `anchor`.
local function run_uses(argv: {string}): integer
  local parsed, parse_trouble = Flags.parse(argv, 2, assert(UsesCommand.spec))
  if parsed == nil then
    log:complain("uses: " .. tostring(parse_trouble))
    return 2
  end
  if parsed.set["--unused"] == true then
    local exit = require("internal.build.reboot").stale_exit(argv, true)
    if exit ~= nil then return exit end
    return run_unused(parsed.words, parsed.set["--json"] == true)
  end
  local query = parsed.words[1] or ""
  if query == "" then
    log:complain("uses: which symbol? as declared (Fs.read) or by its last name (read), " ..
        "which module (cosmic.fs), " ..
        "or which file (doc/writing.md, doc/writing.md#heading)")
    return 2
  end
  local exit = require("internal.build.reboot").stale_exit(argv, true)
  if exit ~= nil then
    return exit
  end
  local built, build_trouble = require("internal.build.rebuild").here_built("uses")
  local started = Clock.monotonic_ns()
  local sources = docs.databases()
  local stale = docs_verb.stale_note("uses", built, build_trouble, sources)
  if stale ~= "" then stale = ", " .. stale end
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then
    log:complain("uses: " .. view_trouble)
    return 5
  end
  local found, trouble = Doc.uses(view, query)
  if found == nil then
    log:complain("uses: " .. tostring(trouble))
    return 5
  end
  local words: mut {string} = {}
  for slot, word in ipairs(parsed.words) do
    if slot >= 2 then words[#words + 1] = word end
  end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    log:complain("uses: " .. tostring(root_trouble))
    return 5
  end
  local paths = narrow.paths(root, words)
  local shown = 0
  for _, use in ipairs(found) do
    if narrow.holds(paths, use.from_file) then
      local target = if use.symbol ~= "" then use.module .. " " .. use.symbol else use.module end
      if use.link and use.module == "" then
        target = use.path .. (if use.anchor ~= "" then "#" .. use.anchor else "" end)
      end
      if parsed.set["--json"] == true then
        json_line({ path = use.from_file, line = use.line, link = use.link, module = use.module, symbol = use.symbol,
          file = use.path, anchor = use.anchor })
      else
        log:say(TerminalText.lines(use.from_file .. ":" .. tostring(use.line) .. ": " .. (if use.link then "link " else "" end) .. target))
      end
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

--- The verb as [`cmd/cosmic/verb_list.tl`] lists it.
uses_verb.spec = {
  name = "uses",
  summarizes_failure = true,
  guide = "looking up a symbol and where it is used",
  tests = { "internal.build.docs_test" },
  run = run_uses,
  bare = false,
  reads = true,
  takes = "paths after its symbol",
}

return uses_verb
