--- Implements `cosmic test --mutate <file>`, which finds refusals in a module that no test catches. A refusal is an
--- `if` or `elseif` arm whose body is a single refusing statement: `return nil, ...`, `return false`, `error(...)`,
--- or a return of a call whose name indicates refusal (`refuse`, `refusal`, `fail`, `problem`, `challenge`, `deny`).
--- The run writes the module with one or more refusal conditions disabled (`if (COND) and false then`) and runs the
--- chosen tests against it. A refusal is caught when a test fails with only that refusal disabled, and is reported at
--- once. A refusal survives when every test passes, and is reported after the last stage has run.
---
--- The tests are chosen in stages ([`mutate.chosen`]), and a mutant runs the next stage only if the previous stage
--- let it through: first, test modules that directly import the module; next, those whose names share a word with the
--- module's name; and then the rest. A test module reaches the target module through its imports, or, in cosmic's own
--- tree, by starting the program, which holds the module. Test modules that only start the program form the final
--- stage.
---
--- When the first mutant reaches a stage, that stage runs on the unmodified file first. Any test module that fails
--- then cannot judge mutants, so it is skipped and reported. Tests named by hand form a single stage and must pass.
--- In cosmic's own tree, the CI driver's fixtures, which `cosmic test` does not run there, are never chosen.
---
--- That run also records which lines of the file each test reached ([`internal.build.test_reached`]). A mutant
--- differs from the original file only when its refusal's condition holds, so a stage runs only the tests that
--- reached the refusal, plus tests that may depend on it unseen: a test that copies its process, a test whose worker
--- receives the file or a store of the tree's text, and a test that starts this program (unless each of its processes
--- reported reading none of the module). A mutant that no test in a stage reached passes through without running. The
--- recorded lines come from one run, so a test that reaches the refusal only in some runs can be missed.
---
--- When several refusals reach a stage, the stage runs once to completion with all of them disabled. A test that
--- passes that run judges none of them, so only the tests that failed run next, on each mutant alone. A test that
--- fails with one refusal disabled and passes when another is disabled as well is missed; naming the mutant alone
--- (`<file>:<line>`) runs it.
---
--- Disabling a refusal can lose a narrowing that later lines need (`if x == nil then return nil, why end` before
--- `x.field`), so the checker refuses the mutant. In cosmic's own tree, the run marks each reported finding
--- ([`lang.markers`]) and builds again, so the mutant runs with the nil it let through. A project's tree holds no
--- markers, so its mutant is reported as not compiled.
---
--- A comment line directly above a refusal that reads `-- mutation: redundant: <why>` or `-- mutation: race: <why>`
--- marks the refusal as known to survive: an earlier layer refuses the same input, or only a race or a failing system
--- call reaches it. If such a refusal survives, it is reported as accepted with its reason. If a test catches it,
--- that is reported too, because the comment is then wrong.
---
--- With `--old` and `--new`, the single mutant replaces the `--old` text with `--new`. The `--old` text must appear
--- in the file exactly once; this checks that a test fails without a fix. Line coverage does not say which tests
--- depend on such an edit, so every chosen test runs.
---
--- The file is written in place in the tree and restored at the end of the run unless the process is killed. If a run
--- is killed while the file holds a mutant, it leaves a record in the build directory, and the next `--mutate` run
--- restores that file first if it still holds the mutant. Editing the file ends the run; no other file is watched, so
--- leave the tree alone while it runs.

local Ast = require("lang.ast")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local TestReached = require("internal.build.test_reached")
local test_checked = require("internal.build.test_checked")
local build_paths = require("internal.build.paths")
local refusals = require("internal.build.refusals")
local identity = require("internal.build.identity")
local logger = require("internal.build.logger")
local log = logger.log
local plural = require("lang.plural")
local rebuild = require("internal.build.rebuild")
local tree = require("internal.build.tree")
-- Reads the source of each test module, for the policy it declares.
local _ = require("internal.build.reads.all")

local record mutate
  --- One refusal of a module.
  record Site
    --- The line of its `if` or `elseif`.
    line: integer
    --- That line as written.
    text: string
    --- The 1-based start and end byte offsets of its condition.
    from: integer
    to: integer
    --- The first and last lines reached when the arm is taken. These are the body's lines, unless the body starts on
    --- a line of the condition, in which case they include the condition's lines (which a run that only tests the
    --- condition also reaches).
    first: integer
    last: integer
    --- "redundant" or "race" if a comment above the refusal says it survives.
    accepted?: string
    --- That comment's reason.
    why?: string
    --- Replacement text for the bytes from `from` to `to`, when the mutant is an [`Edit`] rather than a refusal.
    put?: string
  end

  --- What a refusal's mutant did.
  enum Kind
    --- A test failed.
    "caught"
    --- Every test passed, and no comment says it may.
    "survived"
    --- Every test passed, and a comment says it may ([`Site.accepted`]).
    "accepted"
    --- A test failed, though a comment says the refusal survives: the comment is wrong.
    "marked but caught"
    --- The checker refused the mutant, and markers could not hold its findings.
    "not compiled"
    --- The test run exceeded its time limit.
    "timed out"
    --- The test run failed with no failing test and no refusal; `detail` holds what it printed.
    "error"
  end

  --- A refusal and what its mutant did.
  record Verdict
    site: Site
    kind: Kind
    --- The first failing test, the refusal, or the end of what the run printed.
    detail: string
  end

  --- One edit of the file, tried in place of its refusals.
  record Edit
    --- The text it replaces, which the file holds exactly once.
    old: string
    new: string
  end

  --- Options for a `--mutate` run.
  record Options
    --- The command line, which a tool older than the tree runs again once it has rebuilt itself.
    argv: {string}
    --- The tree's root.
    root: string
    --- The module, as a path relative to the root.
    file: string
    --- The lines to mutate, each a refusal's `if` line; defaults to every refusal when nil.
    lines?: {integer}
    --- The one edit to try, in place of the refusals.
    edit?: Edit
    --- The test selectors to run, as `cosmic test` takes them; if empty, uses those [`mutate.chosen`] finds.
    selectors: {string}
    --- Arguments passed on to each `cosmic test` (`--jobs 4`).
    passed: {string}
    --- The maximum duration of one test run, in seconds.
    seconds: integer
  end

  --- The result of a `cosmic test` run, as used to determine a verdict.
  record Ran
    --- Whether it passed.
    ok: boolean
    --- Whether the run exceeded its time limit.
    timed_out: boolean
    --- The exit code, or nil if a signal ended the run.
    code?: integer
    --- What it printed on stdout and stderr.
    output: string
  end
end

--- Lowercase patterns that match a called function's name when returning its call counts as a refusal.
local REFUSING <const>: {string} = { "refus", "fail", "challenge", "deny", "deni", "problem$" }

--- Returns the final name of the callee in `call`: `f`, `m.f`, and `m:f` all return "f". Returns "" if `call` has
--- none.
local function called(call: Ast.Node): string
  if call.kind == "MethodCall" then return call.name end
  if call.kind ~= "Call" then return "" end
  local callee = call.callee
  if callee.kind == "Name" then return callee.text end
  if callee.kind == "Field" then return callee.name end
  return ""
end

--- Returns true if `statement` is a refusal.
local function refusing(statement: Ast.Stat): boolean
  if statement.kind == "CallStat" then
    local call = statement.call
    return call.kind == "Call" and call.callee.kind == "Name" and called(call) == "error"
  end
  if statement.kind ~= "Return" then return false end
  local value = statement.values[1]
  if value == nil then return false end
  if value.kind == "Nil" then return true end
  if value.kind == "Boolean" then return not value.value end
  local name = called(value):lower()
  for _, word in ipairs(REFUSING) do
    if name:find(word) ~= nil then return true end
  end
  return false
end

local function trimmed(line: string): string
  return (line:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Returns the set of line numbers in `text` that end inside a multi-line token (such as a long string) closed on a
--- later line.
local function open_lines(text: string, name: string): {integer: boolean}
  local open: mut {integer: boolean} = {}
  local tokens = Lexer.lex(text, name).tokens
  for i = 1, Lexer.count(tokens) do
    for line = Lexer.y(tokens, i), Lexer.yend(tokens, i) - 1 do
      open[line] = true
    end
  end
  return open
end

--- Returns the lines of `text`, without an empty last line for a trailing newline.
local function lines_of(text: string): mut {string}
  local out: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = line
  end
  if #out > 0 and out[#out] == "" and text:sub(-1) == "\n" then out[#out] = nil end
  return out
end

--- Returns the kind and reason from a `-- mutation: <kind>: <why>` comment directly above line `at`, or `""`, `""` if
--- none is found.
local function accepted_above(lines: {string}, at: integer): string, string
  local i = at - 1
  local above = lines[i]
  while above ~= nil and trimmed(above):sub(1, 2) == "--" do
    local kind, why = trimmed(above):match("^%-%- mutation: (%a+): (.+)$")
    if (kind == "redundant" or kind == "race") and why ~= nil then return kind, why end
    i = i - 1
    above = lines[i]
  end
  return "", ""
end

--- Returns the refusals in `text`, in the order they appear.
function mutate.sites(text: string): {mutate.Site}
  local chunk = Parser.parse(Lexer.lex(text, "mutate"), "mutate", "tl").chunk
  local tokens = chunk.tokens
  local lines = lines_of(text)
  local out: mut {mutate.Site} = {}
  Ast.walk(chunk, function(node: Ast.Node): boolean
    if node.kind ~= "If" then return true end
    for _, arm in ipairs(node.arms) do
      local only = arm.body.stats[1]
      if only ~= nil and #arm.body.stats == 1 and refusing(only) then
        -- The arm's first token is its condition's; the `if` or `elseif` is the one before.
        local line = Lexer.y(tokens, arm.first - 1)
        local kind, why = accepted_above(lines, line)
        local first, last = Lexer.y(tokens, only.first), Lexer.yend(tokens, only.last)
        if first <= Lexer.yend(tokens, arm.cond.last) then first = line end
        local site: mutate.Site = { line = line, text = lines[line] or "", first = first, last = last,
          from = Lexer.offset(tokens, arm.cond.first), to = Lexer.stop(tokens, arm.cond.last) - 1,
          accepted = if kind ~= "" then kind else nil end, why = if kind ~= "" then why else nil end }
        out[#out + 1] = site
      end
    end
    return true
  end)
  table.sort(out, function(a: mutate.Site, b: mutate.Site): boolean return a.from < b.from end)
  return out
end

--- Returns the site of `edit` in `text`. Returns nil and an error message if `text` does not contain `edit.old`
--- exactly once.
function mutate.edited(text: string, edit: mutate.Edit): mutate.Site?, string
  local found, count = 0, 0
  local at = text:find(edit.old, 1, true)
  while at ~= nil and edit.old ~= "" do
    if count == 0 then found = at end
    count = count + 1
    at = text:find(edit.old, at + 1, true)
  end
  if count ~= 1 then
    return nil, "holds the text of --old " .. plural.count(count, "time") .. "; give a text it holds once"
  end
  local _, before = text:sub(1, found - 1):gsub("\n", "")
  local line = before + 1
  return { line = line, text = lines_of(text)[line] or "", from = found, to = found + #edit.old - 1,
    first = line, last = line, put = edit.new }, ""
end

--- Returns `text` with the refusals at `sites` disabled by rewriting each condition as `(COND) and false`, or with
--- the replacement applied when `sites` holds a single edit.
function mutate.mutant(text: string, sites: {mutate.Site}): string
  local only = sites[1]
  if only ~= nil and only.put ~= nil then
    return text:sub(1, only.from - 1) .. only.put .. text:sub(only.to + 1)
  end
  local before: mut {integer: string} = {}
  local places: mut {integer} = {}
  local function put(at: integer, words: string)
    local there = before[at]
    if there == nil then places[#places + 1] = at end
    before[at] = (there or "") .. words
  end
  for _, site in ipairs(sites) do
    put(site.to + 1, ") and false")
  end
  for _, site in ipairs(sites) do
    put(site.from, "(")
  end
  table.sort(places)
  local out: mut {string} = {}
  local from = 1
  for _, at in ipairs(places) do
    out[#out + 1] = text:sub(from, at - 1)
    out[#out + 1] = before[at] or ""
    from = at
  end
  out[#out + 1] = text:sub(from)
  return table.concat(out)
end

--- Maps each finding location word in a checker refusal to its marker stage.
local STAGE_OF <const>: {string: string} = {
  scopes = "scoped", declarations = "declared", bodies = "checked", calls = "untyped",
}

--- Returns `text` (the contents of `file` as refused by a run) with a marker added for each finding in `file` counted
--- by the refusal in `output` ("<file>: 2 errors of nil_not_allowed in its bodies on line 9, marked 0; ..."), so the
--- build holds them. Returns nil if `output` counted no finding that a marker can hold.
function mutate.marked(text: string, file: string, output: string): string?
  local adds: mut {integer: mut {string}} = {}
  local any = false
  local prefix = "^" .. file:gsub("%p", "%%%0") .. ": (%d+) errors? of ([%w_]+) in its (%a+) on line (%d+), marked (%d+);"
  for line in output:gmatch("[^\n]+") do
    local n, code, what, at, marked = line:match(prefix)
    local stage = if what ~= nil then STAGE_OF[what] else nil end
    local count, held = math.tointeger(tonumber(n)), math.tointeger(tonumber(marked))
    local y = math.tointeger(tonumber(at))
    if stage ~= nil and code ~= nil and count ~= nil and held ~= nil and y ~= nil and count > held then
      local more = count - held
      local list: mut {string} = adds[y] or {}
      adds[y] = list
      local marker = "-- " .. stage .. ": " .. code .. (if more > 1 then "*" .. tostring(more) else "" end)
      list[#list + 1] = marker
      any = true
    end
  end
  if not any then return nil end
  -- A line that ends inside a long string takes no trailing comment: its findings are not held here.
  local open = open_lines(text, file)
  for y in pairs(adds) do
    if open[y] == true then return nil end
  end
  local lines = lines_of(text)
  for y, add in pairs(adds) do
    local l = lines[y]
    local joined_add = table.concat(add, " ")
    if l ~= nil and y >= 1 and y <= #lines then lines[y] = l .. " " .. joined_add end
  end
  local joined = table.concat(lines, "\n")
  if text:sub(-1) == "\n" then joined = joined .. "\n" end
  return joined
end

--- Returns true if the checker refused the tree that `ran` tried to test.
function mutate.refused(ran: mutate.Ran): boolean
  if ran.ok or ran.timed_out or ran.output:find("^test: FAIL") ~= nil or
      ran.output:find("\ntest: FAIL", 1, true) ~= nil then
    return false
  end
  -- A file that does not parse is reported as a finding alone, with exit code 4 from the build or 3 from the tool
  -- rebuilding itself.
  if (ran.code == 3 or ran.code == 4) and ran.output:find("%.tl:%d+:%d+: [^\n]*%([%w_]+%)") ~= nil then
    return true
  end
  return ran.output:find("[^\n]*%([%w_]+%): [^\n]*") ~= nil and ran.output:find("refused", 1, true) ~= nil
end

--- Returns the verdict for a run of `site`'s mutant: a failing test catches it, and a passing run lets it survive.
function mutate.judged(site: mutate.Site, ran: mutate.Ran): mutate.Verdict
  local failed = ran.output:match("\n(test: FAIL[^\n]*)") or ran.output:match("^(test: FAIL[^\n]*)")
  if failed ~= nil then
    return { site = site, kind = if site.accepted ~= nil then "marked but caught" else "caught" end, detail = failed }
  end
  if ran.ok then
    if site.accepted ~= nil then
      return { site = site, kind = "accepted", detail = site.accepted .. ": " .. (site.why or "") }
    end
    return { site = site, kind = "survived", detail = trimmed(site.text) }
  end
  if ran.timed_out then return { site = site, kind = "timed out", detail = "" } end
  if mutate.refused(ran) then
    local first = ran.output:match("[^\n]*:%d+:%d+: [^\n]*%([%w_]+%)[^\n]*") or ""
    return { site = site, kind = "not compiled", detail = first }
  end
  local tail = ran.output:sub(-400):gsub("%s+", " ")
  return { site = site, kind = "error", detail = "exited " .. tostring(ran.code) .. ": " .. tail }
end

--- Returns `v` formatted as `<file>:<line> <kind>: <detail>`.
function mutate.line(file: string, v: mutate.Verdict): string
  local detail = if v.detail ~= "" then ": " .. v.detail else "" end
  return file .. ":" .. tostring(v.site.line) .. " " .. v.kind .. detail
end

--- Words of a module's path that say where it is or what kind it is, not what it is about.
local GENERIC <const>: {string: boolean} = {
  cosmic = true, internal = true, build = true, cmd = true, lang = true, core = true, ci = true, init = true,
  tool = true, test = true, tl = true,
}

--- Returns the words in `file`'s path that name what it is about.
local function words_of(file: string): {string: boolean}
  local out: mut {string: boolean} = {}
  for word in file:gmatch("[%w]+") do
    if GENERIC[word] ~= true then out[word] = true end
  end
  return out
end

--- Returns true if the test module `source` declares that its tests start the program (via [`Test.policy`]'s "cosmic"
--- profile, named as a literal).
local function starts_program(source: string): boolean
  for named in source:gmatch("profiles%s*=%s*(%b{})") do
    if named:find('"cosmic"', 1, true) ~= nil then return true end
  end
  return false
end

--- A test module from the projection and its relation to the mutated module.
local record Candidate
  file: string
  --- The stage it is in, from 1.
  stage: integer
  --- The number of imports between the two modules, or the greatest integer if it does not reach the module by
  --- imports.
  depth: integer
  --- The number of words shared with the mutated module's name.
  shared: integer
end

--- Returns the test module files to run against a mutant of `file`, grouped into non-empty stages as described in the
--- module comment and ordered nearest first within each stage, read from `projection`. Only in cosmic's own tree
--- (`own`) does a started program hold the tree's modules; a project's tests come from its import closure alone.
--- Returns nil and an error message if `projection` cannot be read or `file` is not a module of the tree.
function mutate.chosen(projection: string, file: string, own: boolean): {{string}}?, string
  local db, why = Sqlite.open(projection)
  if db == nil then return nil, tostring(why) end
  local named, named_why = db:map("SELECT path FROM modules WHERE file = ?1", { file },
    function(r: Sqlite.Row): string return r:text(1) end)
  if named == nil or #named == 0 then
    local _, _ = db:close()
    if named == nil then return nil, projection .. ": " .. tostring(named_why) end
    return nil, file .. " is not a module of the tree"
  end
  local about = words_of(file)
  local all: mut {Candidate} = {}
  local read, read_why = db:map([[
WITH RECURSIVE near(path, depth) AS (
  SELECT ?1, 0
  UNION
  SELECT imports.path, near.depth + 1 FROM imports JOIN near ON imports.requires = near.path WHERE near.depth < 64
), nearest AS (SELECT path, min(depth) AS depth FROM near GROUP BY path)
SELECT modules.file, coalesce(nearest.depth, -1),
  CASE WHEN nearest.depth IS NULL THEN CAST(inflate(modules.source) AS TEXT) ELSE '' END
FROM modules LEFT JOIN nearest ON nearest.path = modules.path
WHERE modules.kind = 'test' AND (?2 OR nearest.depth IS NOT NULL)]], { { text = named[1] }, { integer = if own then 1 else 0 end } },
    function(r: Sqlite.Row): boolean
      local at, depth = r:text(1), r:integer(2)
      if own and identity.is_driver_fixture(at) then return false end
      if depth < 0 and not starts_program(r:text(3)) then return false end
      local shared = 0
      for word in pairs(words_of(at)) do
        if about[word] == true then shared = shared + 1 end
      end
      local stage = if depth == 0 or depth == 1 then 1 elseif shared > 0 then 2 elseif depth > 1 then 3 else 4 end
      local one: Candidate = { file = at, stage = stage, depth = if depth < 0 then math.maxinteger else depth end, shared = shared }
      all[#all + 1] = one
      return true
    end)
  local _, _ = db:close()
  if read == nil then return nil, projection .. ": " .. tostring(read_why) end
  table.sort(all, function(a: Candidate, b: Candidate): boolean
    if a.stage ~= b.stage then return a.stage < b.stage end
    if a.shared ~= b.shared then return a.shared > b.shared end
    if a.depth ~= b.depth then return a.depth < b.depth end
    return a.file < b.file
  end)
  local out: mut {{string}} = {}
  for stage = 1, 4 do
    local files: mut {string} = {}
    for _, one in ipairs(all) do
      if one.stage == stage then files[#files + 1] = one.file end
    end
    if #files > 0 then out[#out + 1] = files end
  end
  return out, ""
end

--- Returns the path where a run records the file it changed, so a killed run can be restored.
local function record_path(root: string): string?, string
  local dir, why = build_paths.prepare(root)
  if dir == nil then return nil, why end
  return dir .. "/mutate-pending.json", ""
end

--- Returns the mode of the file at `path`, kept when it is written again, or nil if it cannot be read.
local function mode_of(path: string): integer?
  local stat, _ = Fs.stat(path)
  if stat == nil then return nil end
  return stat.mode & 0xfff
end

--- Returns true if the file at `path` holds `original` or one of `mutants`, the texts a run wrote there, and no edit
--- made since.
local function ours(path: string, original: string, mutants: {string}): boolean
  local now, _ = Fs.read(path)
  if now == original then return true end
  for _, text in ipairs(mutants) do
    if now == text then return true end
  end
  return false
end

--- Returns the message for a `file` that was edited during a run ([`ours`]).
local function changed(file: string): string
  return file .. " changed while mutated; left as is. Check it (git diff " .. file .. ")"
end

--- Writes `original` back to `path` (`file`, as the tree names it) if it already holds `original` or one of
--- `mutants`, the texts a run wrote there. If `path` holds neither, leaves it untouched so an edit made during the
--- run is never overwritten, and returns false and an error message.
local function put_back(path: string, file: string, original: string, mutants: {string}): boolean, string
  local now, _ = Fs.read(path)
  if now == original then return true, "" end
  if not ours(path, original, mutants) then return false, changed(file) end
  local wrote, why = Fs.write(path, original, mode_of(path))
  if not wrote then return false, "cannot put back " .. file .. ": " .. tostring(why) end
  return true, ""
end

--- Puts back the file a killed run left mutated if it still holds the mutant, and removes the record.
local function recover(root: string, record: string): boolean, string
  local kept, _ = Fs.read(record)
  if kept == nil then return true, "" end
  local value, _ = Json.decode(kept)
  local fields = if value ~= nil then Json.object_of(value) else nil end
  local path = if fields ~= nil then Json.string_of(fields["path"]) else nil end
  local original = if fields ~= nil then Json.string_of(fields["original"]) else nil end
  local listed = if fields ~= nil then Json.array_of(fields["mutants"]) else nil end
  if path ~= nil and original ~= nil and listed ~= nil then
    local mutants: mut {string} = {}
    for _, item in ipairs(listed) do
      local text = Json.string_of(item)
      if text ~= nil then mutants[#mutants + 1] = text end
    end
    local before, _ = Fs.read(root .. "/" .. path)
    local put, why = put_back(root .. "/" .. path, path, original, mutants)
    if not put then return false, why .. ", then delete " .. record end
    if before ~= original then
      log:complain("test: --mutate: put back " .. path .. ", left mutated by an ended run")
    end
  end
  local removed, why = Fs.remove(record)
  if not removed then return false, tostring(why) end
  return true, ""
end

--- Environment variables dropped from `env` for a child run: the reboot marker (set by a tool from before it named
--- its process, [`internal.build.reboot`]), the portable startup test's handshake, and COSMIC_TEST_BAIL. A child that
--- inherits the reboot marker refuses to rebuild for its mutant as still stale. A child that inherits the handshake
--- waits for a signal no one sends. A child that stops at its first failure does not report each failing test. No
--- child goes on to the checked core ([`test_checked`]).
local DROPPED <const>: {string: boolean} = {
  COSMIC_TEST_BAIL = true, COSMIC_REBOOTED = true,
  COSMIC_PORTABLE_STARTUP_TEST_READY = true, COSMIC_PORTABLE_STARTUP_TEST_GO = true,
}

function mutate.child_environment(env: {string: string}): mut {string: string}
  local out: mut {string: string} = {}
  for name, value in pairs(env) do
    if DROPPED[name] ~= true then out[name] = value end
  end
  out[test_checked.VARIABLE] = "0"
  return out
end

--- The path of this program and a link that keeps it, used in cosmic's own tree where a mutant's build is renamed
--- over this program.
local record Tool
  program: string
  kept: string
end

--- Restores the program this process runs from its link back to its path, where a mutant's run left its own build.
--- Otherwise, the next run on the original file finds itself as new as the tree and builds nothing, so its tests
--- would start the mutant's program. The next mutant would also be built by the previous mutant's program, which may
--- not be able to. Returns nil on success, or an error message if restoring fails.
local function tool_back(tool: Tool): string?
  local now, _ = sys.stat(tool.program)
  local held, why = sys.stat(tool.kept)
  if held == nil then return tostring(why) end
  if now ~= nil and now.dev == held.dev and now.ino == held.ino then return nil end
  local next_to = tool.kept .. ".put"
  local _, _ = Fs.remove(next_to)
  local linked, link_why = sys.link(tool.kept, next_to)
  if not linked then return tostring(link_why) end
  local moved, move_why = Fs.rename(next_to, tool.program)
  return if moved then nil else tostring(move_why) end
end

--- Runs `cosmic test` on `tests` using this program, restoring `tool` first, for at most `seconds`. If `bail` is
--- true, stops at the first failing test. If `into` is given, writes which lines of the file each test reached to
--- `into`.
local function run_tests(options: mutate.Options, tool: Tool?, tests: {string}, bail: boolean,
                         into?: string): mutate.Ran?, string
  if tool ~= nil then
    local why = tool_back(tool)
    if why ~= nil then return nil, "cannot put this program back: " .. why end
  end
  local words: mut {string} = { "test" }
  if bail then words[#words + 1] = "--bail" end
  for _, word in ipairs(options.passed) do
    words[#words + 1] = word
  end
  for _, test in ipairs(tests) do
    words[#words + 1] = test
  end
  -- Relaunches past the launcher, the same way this process was started. Once a mutant is written, the child's verb
  -- finds the tree's tool stale and rebuilds it, as any verb of the tree's own tool does.
  local argv, env, fds = Proc.relaunch_command(words, nil, nil, false)
  if argv == nil then return nil, "cannot start this program again: " .. tostring(env) end
  local given = mutate.child_environment(env or Env.all())
  if into ~= nil then TestReached.ask(given, { file = options.file, into = into }) end
  local result, trouble = Child.run(argv, { cwd = options.root, env = given,
    fds = fds, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(options.seconds) })
  if result == nil then return nil, tostring(trouble) end
  return { ok = result.ok, timed_out = result.timed_out == true, code = result.code,
    output = (result.stdout or "") .. (result.stderr or "") }, ""
end

--- The maximum number of times a refused mutant is marked and built again before it is reported as not compiled.
local MARK_ROUNDS <const> = 4

--- The tests a mutant is run against before any later stage's.
local record Stage
  --- Its test modules or selectors, less those found to fail on the file as it is.
  mut tests: {string}
  --- Whether they were run on the file as it is.
  mut proven: boolean
  --- What each test reached in the file as it is once proven, or nil if the run did not report it.
  mut reached?: {TestReached.Test}
end

--- The tests of a run, in the stages a mutant is run through.
local record Stages
  list: mut {Stage}
  --- Whether the tests were named by hand, so that a failing test ends the run.
  named: boolean
  --- Whether a stage was found unable to judge a mutant, which ends the run.
  mut unproven: boolean
  mut tool?: Tool
end

--- Returns the dotted paths of test modules whose tests failed in the run that printed `output`.
function mutate.failed_modules(output: string): {string: boolean}
  local out: mut {string: boolean} = {}
  for line in output:gmatch("[^\n]+") do
    -- `<module> <test>: <why>`, or `<module>: <why>` when the module did not load.
    local module = line:match("^test: FAIL%s+([^%s:]+)")
    if module ~= nil then out[module] = true end
  end
  return out
end

--- Returns the dotted path for the test module or guide in `file`: `a/b_test.tl` becomes a.b_test, and
--- `doc/guides/x.md` becomes doc.guides.x.
local function dotted(file: string): string
  return (file:gsub("%.%a+$", ""):gsub("/", "."))
end

--- Returns the selectors in `tests` whose tests failed in `ran`, expanding each file selector to its failed tests.
--- Returns nil if the run did not report each failing test, such as a run cut short or a run whose failures are of
--- the tree.
function mutate.failed_tests(tests: {string}, ran: mutate.Ran): {string}?
  if ran.ok then return {} end
  if ran.timed_out or ran.output:find("\ntest: ERROR", 1, true) ~= nil then return nil end
  local files: mut {string: string} = {}
  for _, selector in ipairs(tests) do
    local file = selector:match("^(.+%.%a+):") or selector
    files[dotted(file)] = file
  end
  local failed: mut {string: boolean} = {}
  local any = false
  for line in ran.output:gmatch("[^\n]+") do
    local said = line:match("^test: FAIL%s+(.*)$")
    if said ~= nil then
      local module, rest = said:match("^([^%s:]+)(.*)$")
      local file = if module ~= nil then files[module] else nil end
      if file == nil then return nil end
      local name = (rest or ""):match("^ ([%a_][%w_]*):")
      failed[if name ~= nil then TestReached.selector(file, name) else file end] = true
      any = true
    end
  end
  if not any then return nil end
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local function add(selector: string)
    if seen[selector] ~= true then out[#out + 1] = selector end
    seen[selector] = true
  end
  local names: mut {string} = {}
  for selector in pairs(failed) do
    names[#names + 1] = selector
  end
  table.sort(names)
  for _, selector in ipairs(tests) do
    local file = selector:match("^(.+%.%a+):") or selector
    -- A module that did not load failed each of its tests.
    if failed[selector] == true or failed[file] == true then
      add(selector)
    elseif file == selector then
      for _, name in ipairs(names) do
        if name:sub(1, #file + 1) == file .. ":" then add(name) end
      end
    end
  end
  return out
end

--- Returns the selectors in `failed` that are also chosen by `tests`, with a file standing for its tests in either.
function mutate.both(tests: {string}, failed: {string}): {string}
  local chosen: mut {string: boolean} = {}
  for _, selector in ipairs(tests) do
    chosen[selector] = true
  end
  local out: mut {string} = {}
  local taken: mut {string: boolean} = {}
  for _, selector in ipairs(failed) do
    local file = selector:match("^(.+%.%a+):") or selector
    if chosen[selector] == true or chosen[file] == true then
      out[#out + 1] = selector
      taken[selector] = true
    end
  end
  for _, selector in ipairs(tests) do
    local file = selector:match("^(.+%.%a+):")
    if file ~= nil and taken[selector] ~= true then
      for _, whole in ipairs(failed) do
        if whole == file then out[#out + 1] = selector end
      end
    end
  end
  return out
end

--- Runs `stage` (at index `at` in `stages`) on the file as it is until it passes, dropping modules whose tests fail
--- on each pass so existing failures are not mistaken for a mutant's. Returns false and an error message if the stage
--- cannot judge a mutant.
local function prove(options: mutate.Options, path: string, record: string, original: string, stages: Stages,
                     stage: Stage, at: integer): boolean, string
  local into = record .. ".reached"
  local _, _ = logger.summary("test", "--mutate: the tests on the file as it is" ..
      (if #stages.list > 1 then ", stage " .. tostring(at) .. " of " .. tostring(#stages.list) else "" end))
  while #stage.tests > 0 do
    -- A leftover file from a killed run may describe another file.
    local _, _ = Fs.remove(into)
    local base, trouble = run_tests(options, stages.tool, stage.tests, stages.named, into)
    local told, _ = Fs.read(into)
    local _, _ = Fs.remove(into)
    if base == nil then return false, trouble end
    -- Failures on an edited file say nothing about the original file.
    local held, _ = Fs.read(path)
    if held ~= original then return false, changed(options.file) end
    if base.ok then
      stage.reached = if told ~= nil then TestReached.decode(told) else nil end
      stage.proven = true
      return true, ""
    end
    local failed = mutate.failed_modules(base.output)
    local kept: mut {string} = {}
    for _, file in ipairs(stage.tests) do
      if failed[dotted(file)] ~= true then kept[#kept + 1] = file end
    end
    if base.timed_out then
      stages.unproven = true
      return false, "the tests on " .. options.file .. " as it is ran past " .. tostring(options.seconds) .. " s"
    end
    if stages.named or #kept == #stage.tests then
      stages.unproven = true
      return false, "the tests fail on " .. options.file .. " as it is, so they cannot judge a mutant:\n" ..
        base.output:sub(-2000)
    end
    for _, file in ipairs(stage.tests) do
      if failed[dotted(file)] == true then
        log:complain("test: --mutate: " .. file .. " fails on " .. options.file ..
            " as it is, so it judges no mutant and is left out")
      end
    end
    stage.tests = kept
  end
  stage.proven = true
  return true, ""
end

--- A refusal no test caught yet.
local record Pending
  site: mutate.Site
  --- The file with only this refusal turned off, including any markers the build asked for so far.
  mut text: string
  --- The tests in the current stage that may catch this refusal.
  mut tests: {string}
  --- Whether a test run judged this refusal.
  mut judged: boolean
end

--- Returns the unique test selectors across the refusals in `group`.
local function tests_of(group: {Pending}): {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, one in ipairs(group) do
    for _, selector in ipairs(one.tests) do
      if seen[selector] ~= true then
        seen[selector] = true
        out[#out + 1] = selector
      end
    end
  end
  return out
end

--- What a run works on: its options, the file and its text, and the texts it wrote there.
local record Work
  options: mutate.Options
  path: string
  --- Path to the recovery record used to restore the file ([`recover`]).
  record: string
  original: string
  mode?: integer
  stages: Stages
  written: mut {string}
end

--- What the tests did on a mutant, and the text they ran on.
local record Tried
  ran: mutate.Ran
  text: string
end

--- Writes the mutant `text` and runs `tests` on it, stopping at the first failure if `bail` is true. Returns the test
--- result and the final text that ran, including any markers a refused build asked for. Adds the text to `written`
--- and to the record before writing the file, so a kill while the file holds a mutant leaves a record that names it.
--- Returns nil and an error message if the run cannot continue.
local function run_mutant(work: Work, text: string, tests: {string}, bail: boolean): Tried?, string
  local options, written = work.options, work.written
  local now = text
  local rounds = 0
  while true do
    if not ours(work.path, work.original, written) then return nil, changed(options.file) end
    if written[#written] ~= now then written[#written + 1] = now end
    local mutants: mut {Json.Value} = {}
    for _, kept_text in ipairs(written) do
      mutants[#mutants + 1] = kept_text
    end
    local kept: {string: Json.Value} = { path = options.file, original = work.original, mutants = Json.array(mutants) }
    local wrote_record, record_why = Fs.write(work.record, Json.encode(kept)!)
    if not wrote_record then return nil, tostring(record_why) end
    local wrote, why = Fs.write(work.path, now, work.mode)
    if not wrote then return nil, tostring(why) end
    local ran, ran_trouble = run_tests(options, work.stages.tool, tests, bail)
    if ran == nil then return nil, ran_trouble end
    -- If the file does not still hold the mutant, even if restored to the original, it is not what the tests judged.
    local held, _ = Fs.read(work.path)
    if held ~= now then return nil, changed(options.file) end
    rounds = rounds + 1
    local again = if rounds < MARK_ROUNDS and mutate.refused(ran) then mutate.marked(now, options.file, ran.output) else nil end
    if again == nil then return { ran = ran, text = now }, "" end
    now = again
  end
end

--- Runs stage `at` on `pending`, calls `tell` for each refusal that a test caught or that no test could judge, and
--- returns the remaining refusals. Returns nil and an error message if the run cannot continue.
local function run_stage(work: Work, at: integer, pending: {Pending}, guard: Signal.Guard,
                         tell: function(mutate.Verdict)): {Pending}?, string
  local options, stages = work.options, work.stages
  local stage = assert(stages.list[at])
  if not stage.proven then
    local put, put_why = put_back(work.path, options.file, work.original, work.written)
    if not put then return nil, put_why end
    -- The file holds no mutant while the stage is proven, so a kill there leaves nothing to put back.
    local _, _ = Fs.remove(work.record)
    local proven, why = prove(options, work.path, work.record, work.original, stages, stage, at)
    if not proven then return nil, why end
  end
  local reached = stage.reached
  local reaching: mut {Pending} = {}
  for _, one in ipairs(pending) do
    -- A test that did not take a refusal's arm does the same on its mutant, so it is not run.
    one.tests = if reached ~= nil and one.site.put == nil then TestReached.of_lines(reached, one.site.first, one.site.last, stage.tests) else stage.tests end
    if #one.tests > 0 then reaching[#reaching + 1] = one end
  end
  local caught: mut {Pending: boolean} = {}
  local function run_alone(one: Pending): boolean, string
    if guard:cancelled() ~= 0 then
      return false, "stopped by signal " .. tostring(guard:cancelled())
    end
    local tried, trouble = run_mutant(work, one.text, one.tests, true)
    if tried == nil then return false, trouble end
    one.judged, one.text = true, tried.text
    local verdict = mutate.judged(one.site, tried.ran)
    if verdict.kind ~= "survived" and verdict.kind ~= "accepted" then
      caught[one] = true
      tell(verdict)
    end
    return true, ""
  end
  local suspects: {Pending} = reaching
  if #reaching > 1 then
    local _, _ = logger.summary("test", "--mutate: " .. plural.count(#reaching, "refusal") .. " off at once, stage " ..
        tostring(at) .. " of " .. tostring(#stages.list))
    local sites: mut {mutate.Site} = {}
    for i, one in ipairs(reaching) do
      sites[i] = one.site
    end
    local tried, trouble = run_mutant(work, mutate.mutant(work.original, sites), tests_of(reaching), false)
    if tried == nil then return nil, trouble end
    local failed = mutate.failed_tests(tests_of(reaching), tried.ran)
    if failed ~= nil then
      local left: mut {Pending} = {}
      for _, one in ipairs(reaching) do
        one.judged = true
        one.tests = mutate.both(one.tests, failed)
        if #one.tests > 0 then left[#left + 1] = one end
      end
      suspects = left
    end
  end
  for _, one in ipairs(suspects) do
    local went, why = run_alone(one)
    if not went then return nil, why end
  end
  local left: mut {Pending} = {}
  for _, one in ipairs(pending) do
    if caught[one] ~= true then left[#left + 1] = one end
  end
  return left, ""
end

--- Runs the stages on `sites` and calls `tell` with each verdict: caught refusals as they are caught, and refusals
--- that every stage let through at the end. Returns false and an error message if the run cannot continue.
local function run_stages(work: Work, sites: {mutate.Site}, guard: Signal.Guard, tell: function(mutate.Verdict)): boolean, string
  local first: mut {Pending} = {}
  for _, site in ipairs(sites) do
    first[#first + 1] = { site = site, text = mutate.mutant(work.original, { site }), tests = {}, judged = false }
  end
  local pending: {Pending} = first
  local judges = false
  for at, stage in ipairs(work.stages.list) do
    if #pending == 0 then break end
    if guard:cancelled() ~= 0 then
      return false, "stopped by signal " .. tostring(guard:cancelled())
    end
    local left, why = run_stage(work, at, pending, guard, tell)
    if left == nil then return false, why end
    pending = left
    judges = judges or #stage.tests > 0
  end
  if not judges then
    work.stages.unproven = true
    return false, "no test is left to judge " .. work.options.file
  end
  for _, one in ipairs(pending) do
    local verdict = mutate.judged(one.site, { ok = true, timed_out = false, output = "" })
    if verdict.kind == "survived" and not one.judged then
      verdict = { site = one.site, kind = "survived", detail = verdict.detail .. " (no test run reached it)" }
    end
    tell(verdict)
  end
  return true, ""
end

--- The kinds that pass a run: every other is a refusal no test was shown to catch, or a reason a test shows wrong.
local PASSES <const>: {mutate.Kind: boolean} = { caught = true, accepted = true }

--- Runs the mutants requested by `options`, prints each verdict on stdout, and returns an exit status:
--- - 0 if every refusal is caught or accepted
--- - 1 if any other verdict is reported, or if no test can judge a refusal
--- - 2 if a requested line is not a refusal
--- - 5 if the run cannot continue, such as when the tree does not build or cannot be read
---
--- If the tool is older than the tree, rebuilds it, restarts the run, and returns that run's exit status.
function mutate.run(options: mutate.Options): integer
  local started = Clock.monotonic_ns()
  local root = options.root
  local record, record_trouble = record_path(root)
  if record == nil then
    log:complain("test: --mutate: " .. record_trouble)
    return 5
  end
  local recovered, recover_trouble = recover(root, record)
  if not recovered then
    log:complain("test: --mutate: " .. recover_trouble)
    return 5
  end
  -- A tool older than the tree would be put back over the one its first run builds.
  local stale = require("internal.build.reboot").stale_exit(options.argv, false, root)
  if stale ~= nil then return stale end
  -- The projection lists each module's imports, which determine the tests, and a build writes it for the current
  -- tree. This build follows recovery because a mutant left behind may not build.
  local built, built_trouble = rebuild.here("test", true, root)
  if not built then
    log:complain("test: --mutate: " .. refusals.bounded(built_trouble, build_paths.resolve(root).findings))
    return 5
  end
  local path = root .. "/" .. options.file
  local original, read_why = Fs.read(path)
  if original == nil then
    log:complain("test: --mutate: " .. tostring(read_why))
    return 5
  end
  local all = mutate.sites(original)
  local chosen: mut {mutate.Site} = {}
  local edit = options.edit
  if edit ~= nil then
    local site, why = mutate.edited(original, edit)
    if site == nil then
      log:complain("test: --mutate: " .. options.file .. " " .. why)
      return 2
    end
    chosen[1] = site
  elseif options.lines == nil then
    for _, site in ipairs(all) do
      chosen[#chosen + 1] = site
    end
  else
    for _, line in ipairs(options.lines) do
      local before = #chosen
      for _, site in ipairs(all) do
        if site.line == line then chosen[#chosen + 1] = site end
      end
      if #chosen == before then
        log:complain("test: --mutate: " .. options.file .. ":" .. tostring(line) .. " is not a refusal; " ..
            plural.count(#all, "refusal") .. " there, `cosmic test --mutate " .. options.file .. "` lists them")
        return 2
      end
    end
  end
  if #chosen == 0 then
    logger.log:say(options.file .. ": no refusal to mutate")
    return 0
  end
  local stages: Stages = { list = {}, named = #options.selectors > 0, unproven = false }
  local standing, standing_why = tree.standing(root)
  if standing == nil then
    log:complain("test: --mutate: " .. standing_why)
    return 5
  end
  if stages.named then
    table.insert(stages.list, { tests = options.selectors, proven = false })
  else
    local found, found_why = mutate.chosen(build_paths.resolve(root).projection, options.file, standing.own)
    if found == nil then
      log:complain("test: --mutate: " .. found_why)
      return 5
    end
    for _, tests in ipairs(found) do
      table.insert(stages.list, { tests = tests, proven = false })
    end
  end
  if #stages.list == 0 then
    log:complain("test: --mutate: no test module reaches " .. options.file .. ", so no test can catch a mutant of it")
    return 1
  end
  local guard, guard_trouble = Signal.guard()
  if guard == nil then
    log:complain("test: --mutate: signal guard: " .. tostring(guard_trouble))
    return 5
  end
  if standing.own then
    local program, program_why = Proc.executable()
    if program == nil then
      local _, _ = guard:close()
      log:complain("test: --mutate: " .. tostring(program_why))
      return 5
    end
    local tool: Tool = { program = program, kept = record .. ".tool" }
    local _, _ = Fs.remove(tool.kept)
    local linked, link_why = sys.link(program, tool.kept)
    if not linked then
      local _, _ = guard:close()
      log:complain("test: --mutate: cannot keep " .. program .. ": " .. tostring(link_why))
      return 5
    end
    stages.tool = tool
  end
  local code = 0
  local written: mut {string} = {}
  local ok, err = pcall(function()
    local sizes: mut {string} = {}
    for i, stage in ipairs(stages.list) do
      sizes[i] = tostring(#stage.tests)
    end
    local _, _ = logger.summary("test", "--mutate: " .. (if edit ~= nil then "one edit" else plural.count(#chosen, "refusal") end) .. " of " .. options.file ..
        ", each against " .. table.concat(sizes, ", then ") .. " of the tests chosen, until one catches it")
    local counts: mut {string: integer} = {}
    local done = 0
    local work: Work = { options = options, path = path, record = record, original = original, mode = mode_of(path),
      stages = stages, written = written }
    local went, trouble = run_stages(work, chosen, guard, function(verdict: mutate.Verdict)
      counts[verdict.kind] = (counts[verdict.kind] or 0) + 1
      if PASSES[verdict.kind] ~= true then code = 1 end
      logger.log:say(mutate.line(options.file, verdict))
      done = done + 1
      local _, _ = logger.summary("test", "--mutate: " .. tostring(done) .. " of " .. tostring(#chosen) .. " done")
    end)
    if not went then error(trouble, 0) end
    local parts: mut {string} = {}
    for _, kind in ipairs({ "caught", "survived", "accepted", "marked but caught", "not compiled", "timed out", "error" }) do
      if counts[kind] ~= nil then parts[#parts + 1] = tostring(counts[kind]) .. " " .. kind end
    end
    local _, _ = logger.summary("test", "--mutate: " .. options.file .. ": " .. table.concat(parts, ", ") .. ", " ..
        tostring((Clock.monotonic_ns() - started) // 1000000000) .. " s")
  end)
  -- Restore the program so the next command in the tree does not find a mutant's build. If restoring fails, keep the
  -- link because it is the last copy of the program.
  local tool = stages.tool
  if tool ~= nil then
    local why = tool_back(tool)
    if why == nil then
      local _, _ = Fs.remove(tool.kept)
    else
      log:complain("test: --mutate: " .. tool.program .. " is a mutant's build: " .. why .. "; " .. tool.kept ..
          " holds the program as it was before the run")
      code = 5
    end
  end
  -- The file holds the last mutant. If it cannot be put back, the record stays for the next run.
  local put, put_why = put_back(path, options.file, original, written)
  if put then
    local _, _ = Fs.remove(record)
  else
    local kept, _ = Fs.status(record)
    log:complain("test: --mutate: " .. put_why ..
        (if kept ~= nil and kept.exists then "; " .. record .. " holds it as it was before the run" else "" end))
    if ok then code = 5 end
  end
  local _, _ = guard:close()
  if not ok then
    -- If the file could not be put back, that failure was already reported above and is what the user must act on.
    if put then log:complain("test: --mutate: " .. tostring(err)) end
    return if put and stages.unproven then 1 else 5 end
  end
  return code
end

return mutate
