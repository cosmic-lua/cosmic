--- `cosmic test --mutate <file>`: which refusals of a module no test catches. A refusal is an `if COND then` whose body
--- is one statement that refuses: `return nil, ...`, `return false`, `error(...)`, or a return of a call whose name says
--- so (`refuse`, `fail`, `problem(`, `challenge`, `deny`). For each, the run writes the module with the condition turned
--- off (`if (COND) and false then`), runs the tests whose import closure holds the module (less, in cosmic's own tree,
--- the CI driver's fixtures, which `cosmic test` there does not run), with `--bail`, and puts the file back. A refusal is caught when a test fails, and survives when every test passes. The closure follows imports
--- alone: a test that reaches the module only through the program it starts ([`Test.cosmic`]) is chosen by naming it.
---
--- A mutant can lose a narrowing the lines after it need (`if x == nil then return nil, why end` before `x.field`), so
--- the checker refuses it. In cosmic's own tree the run then marks each finding it was told of
--- ([`internal.build.markers`]) and builds it again, so such a mutant runs with the nil it let through; a project's
--- tree holds no markers, and its mutant is told as not compiled.
---
--- A comment line directly above a refusal that reads `-- mutation: redundant: <why>` or `-- mutation: race: <why>`
--- says the refusal is known to survive: an earlier layer refuses the same input, or only a race or a failing
--- system call reaches it. Such a refusal that survives is told as accepted, with its reason; one that a test catches
--- is told too, since its comment is then wrong.
---
--- The file is written in place, in the tree the run is in, and put back after each mutant, and at the end of the run
--- whatever ends it but a kill. A run that was killed leaves a record in the build directory, and the next
--- `--mutate` run puts that file back first, where it still holds the mutant.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Lexer = require("lang.lexer")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")
local identity = require("internal.build.identity")
local logger = require("internal.build.logger")
local log = logger.log
local plural = require("internal.build.plural")
local rebuild = require("internal.build.rebuild")
local tree = require("internal.build.tree")

local record mutate
  --- One refusal of a module.
  record Site
    --- The line of its `if`.
    line: integer
    --- The line of its `end`: `line` itself where the refusal is one line.
    last: integer
    --- The `if` line as written.
    text: string
    --- Where a comment above it says it survives: "redundant" or "race".
    accepted?: string
    --- That comment's reason.
    why?: string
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
    --- The run of its tests ran past its time.
    "timed out"
    --- The run of its tests failed with no failing test and no refusal: the detail says what it printed.
    "error"
  end

  --- A refusal and what its mutant did.
  record Verdict
    site: Site
    kind: Kind
    --- The first failing test, the refusal, or the end of what the run printed.
    detail: string
  end

  --- What a `--mutate` run is asked.
  record Options
    --- The tree's root.
    root: string
    --- The module, as a path relative to the root.
    file: string
    --- The lines to mutate, each a refusal's `if` line; nil for every refusal.
    lines?: {integer}
    --- The tests to run, as `cosmic test` takes them; none for the test modules whose import closure holds the module.
    selectors: {string}
    --- Words passed on to each `cosmic test` (`--jobs 4`).
    passed: {string}
    --- The most one run of the tests may take, in seconds.
    seconds: integer
  end

  --- What a run of `cosmic test` did, as the verdict reads it.
  record Ran
    --- Whether it passed.
    ok: boolean
    --- Whether it ran past its time.
    timed_out: boolean
    --- Its exit code, nil where a signal ended it.
    code?: integer
    --- What it printed on stdout and stderr.
    output: string
  end
end

--- How each refusing statement may begin, as Lua patterns over the trimmed line.
local REFUSING <const>: {string} = {
  "^return nil%s*$", "^return nil%s*,", "^return false%s*$", "^return false%s*,", "^error%(",
  "^return [%w_.:]*[Rr]efuse[%w_]*%(", "^return [%w_.:]*[Ff]ail[%w_]*%(", "^return [%w_.:]*[Pp]roblem%(",
  "^return [%w_.:]*[Cc]hallenge[%w_]*%(", "^return [%w_.:]*[Dd]en[yi][%w_]*%(",
}

local function refusing(statement: string): boolean
  for _, pattern in ipairs(REFUSING) do
    if statement:find(pattern) ~= nil then return true end
  end
  return false
end

local function trimmed(line: string): string
  return (line:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function indent_of(line: string): integer
  local _, spaces = line:find("^%s*")
  return spaces or 0
end

--- The lines of `text` that end inside a token, a long string, which a later line closes.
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

--- The lines of `text`, a trailing newline making no empty last line.
local function lines_of(text: string): mut {string}
  local out: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    out[#out + 1] = line
  end
  if #out > 0 and out[#out] == "" and text:sub(-1) == "\n" then out[#out] = nil end
  return out
end

--- The condition of an `if` line: what lies between `if ` and its one `then`, or nil where the line is no `if` of
--- one condition.
local function condition_of(line: string): string?
  local cond = line:match("^%s*if (.+) then%f[^%w_]")
  if cond == nil or cond:find("%f[%w_]then%f[^%w_]") ~= nil then return nil end
  return cond
end

--- The `-- mutation: <kind>: <why>` comment among the comment lines directly above line `at`.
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

--- The refusals of `text`, in line order. A line inside a long string, or one that opens a token it does not close,
--- holds none.
function mutate.sites(text: string): {mutate.Site}
  local lines = lines_of(text)
  local open = open_lines(text, "mutate")
  local out: mut {mutate.Site} = {}
  for i, line in ipairs(lines) do
    local cond = if open[i] == true or open[i - 1] == true then nil else condition_of(line) end
    if cond ~= nil then
      local last: integer? = nil
      local after = line:match("%f[%w_]then (.+) end%s*$") or line:match("%f[%w_]then (.+) end%s*%-%-.*$")
      if after ~= nil then
        -- One line: `if COND then <statement> end`, the statement holding no `end` or `else` of its own.
        if refusing(after) and after:find("%f[%w_]end%f[^%w_]") == nil and after:find("%f[%w_]else") == nil then
          last = i
        end
      elseif (line:find("then%s*$") ~= nil or line:find("then%s*%-%-") ~= nil) and
          refusing(trimmed(lines[i + 1] or "")) then
        -- A block: the statement, the lines that carry it on (indented deeper than it), then the `end` of the `if`.
        local base, body = indent_of(line), indent_of(lines[i + 1] or "")
        local j = i + 2
        local at = lines[j]
        while at ~= nil and trimmed(at) ~= "" and indent_of(at) > body do
          j = j + 1
          at = lines[j]
        end
        if at ~= nil and trimmed(at) == "end" and indent_of(at) == base then last = j end
      end
      if last ~= nil then
        local kind, why = accepted_above(lines, i)
        out[#out + 1] = { line = i, last = last, text = line, accepted = if kind ~= "" then kind else nil end,
          why = if kind ~= "" then why else nil end }
      end
    end
  end
  return out
end

--- `text` with the refusal at `site` turned off: its condition `(COND) and false`.
function mutate.mutant(text: string, site: mutate.Site): string
  local lines = lines_of(text)
  local line = assert(lines[site.line], "the site is past the text's end")
  local cond = assert(condition_of(line), "the site's line is no if")
  local at = assert(line:find("if " .. cond, 1, true))
  local changed = line:sub(1, at - 1) .. "if (" .. cond .. ") and false" .. line:sub(at + 3 + #cond)
  local y = site.line
  if y >= 1 and y <= #lines then lines[y] = changed end
  local joined = table.concat(lines, "\n")
  if text:sub(-1) == "\n" then joined = joined .. "\n" end
  return joined
end

--- The stage of a marker, by the words a refusal names its findings' place with.
local STAGE_OF <const>: {string: string} = {
  scopes = "scoped", declarations = "declared", bodies = "checked", calls = "untyped",
}

--- `text`, the file `file` as a run refused it, with a marker for each finding of `file` the refusal in `output`
--- counted ("<file>: 2 errors of nil_not_allowed in its bodies on line 9, marked 0; ..."), so the build holds them;
--- nil where it counted none that a marker can hold.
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

--- The verdict of a run of `site`'s mutant: a failing test catches it, a pass lets it survive.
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
  local refused = ran.output:match("[^\n]*%(([%w_]+)%): [^\n]*") ~= nil and ran.output:find("refused", 1, true) ~= nil
  if refused then
    local first = ran.output:match("[^\n]*:%d+:%d+: [^\n]*%([%w_]+%)[^\n]*") or ""
    return { site = site, kind = "not compiled", detail = first }
  end
  local tail = ran.output:sub(-400):gsub("%s+", " ")
  return { site = site, kind = "error", detail = "exited " .. tostring(ran.code) .. ": " .. tail }
end

--- The verdict's line: `<file>:<line> <kind>: <detail>`.
function mutate.line(file: string, v: mutate.Verdict): string
  local detail = if v.detail ~= "" then ": " .. v.detail else "" end
  return file .. ":" .. tostring(v.site.line) .. " " .. v.kind .. detail
end

--- The test modules, by file, whose import closure holds `file`, nearest first, from the projection `projection`. In
--- cosmic's own tree (`own`) the CI driver's fixtures are left out: `cosmic test` there does not run them, and refuses
--- them by name.
function mutate.closure_tests(projection: string, file: string, own: boolean): {string}?, string
  local db, why = Sqlite.open(projection)
  if db == nil then return nil, projection .. ": " .. tostring(why) end
  local named, named_why = db:map("SELECT path FROM modules WHERE file = ?1", { file },
    function(r: Sqlite.Row): string return r:text(1) end)
  if named == nil or #named == 0 then
    local _, _ = db:close()
    if named == nil then return nil, projection .. ": " .. tostring(named_why) end
    return nil, file .. " is no module of the tree"
  end
  local found, found_why = db:map([[
WITH RECURSIVE near(path, depth) AS (
  SELECT ?1, 0
  UNION
  SELECT imports.path, near.depth + 1 FROM imports JOIN near ON imports.requires = near.path WHERE near.depth < 64
)
SELECT modules.file FROM near JOIN modules ON modules.path = near.path
WHERE modules.kind = 'test'
GROUP BY modules.file ORDER BY min(near.depth), modules.file]], { named[1] },
    function(r: Sqlite.Row): string return r:text(1) end)
  local _, _ = db:close()
  if found == nil then return nil, projection .. ": " .. tostring(found_why) end
  local runnable: mut {string} = {}
  for _, test_file in ipairs(found) do
    if not (own and identity.is_driver_fixture(test_file)) then
      runnable[#runnable + 1] = test_file
    end
  end
  return runnable, ""
end

--- Where a run keeps the file it changed, so a run that was killed can be put right.
local function record_path(root: string): string?, string
  local dir, why = build_paths.prepare(root)
  if dir == nil then return nil, why end
  return dir .. "/mutate-pending.json", ""
end

--- The mode of the file at `path`, kept when it is written again; nil where it cannot be read.
local function mode_of(path: string): integer?
  local stat, _ = Fs.stat(path)
  if stat == nil then return nil end
  return stat.mode & 0xfff
end

--- Writes `original` back to `path` (`file`, as the tree names it) where it holds one of `mutants`, the texts a run
--- wrote there, or holds `original` already; false and why where it holds neither, which is left as it is: an edit
--- made while the run went is never written over.
local function put_back(path: string, file: string, original: string, mutants: {string}): boolean, string
  local now, _ = Fs.read(path)
  if now == original then return true, "" end
  local ours = false
  for _, text in ipairs(mutants) do
    if now == text then ours = true end
  end
  if not ours then
    return false, file .. " changed while it was mutated; left as it is: put it back by hand (git diff " .. file .. ")"
  end
  local wrote, why = Fs.write(path, original, mode_of(path))
  if not wrote then return false, "cannot put back " .. file .. ": " .. tostring(why) end
  return true, ""
end

--- Puts back the file a killed run left mutated, where it still holds the mutant, and drops the record.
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
      log:complain("test: --mutate: put back " .. path .. ", which a run that was ended left mutated")
    end
  end
  local removed, why = Fs.remove(record)
  if not removed then return false, tostring(why) end
  return true, ""
end

--- `env` without the marks a reboot entered this process with ([`internal.build.reboot`]'s `marker`), and without the
--- portable startup test's handshake: a child that inherits the marks takes itself for a rebuilt tool and refuses as
--- still stale to rebuild for its mutant, and one that inherits the handshake waits for a signal no one sends.
local DROPPED <const>: {string: boolean} = {
  COSMIC_REBOOTED = true, COSMIC_REBOOTED_TOOL = true,
  COSMIC_PORTABLE_STARTUP_TEST_READY = true, COSMIC_PORTABLE_STARTUP_TEST_GO = true,
}

function mutate.child_environment(env: {string: string}): {string: string}
  local out: mut {string: string} = {}
  for name, value in pairs(env) do
    if DROPPED[name] ~= true then out[name] = value end
  end
  return out
end

--- Runs `cosmic test --bail` on `tests`, as this program, for at most `seconds`.
local function run_tests(options: mutate.Options, tests: {string}): mutate.Ran?, string
  local words: mut {string} = { "test", "--bail" }
  for _, word in ipairs(options.passed) do
    words[#words + 1] = word
  end
  for _, test in ipairs(tests) do
    words[#words + 1] = test
  end
  -- Past the launcher, as this process was started: the child's verb finds the tree's tool stale once a mutant is
  -- written, and rebuilds it, as any verb of the tree's own tool does.
  local argv, env, fds = Proc.relaunch_command(words, nil, nil, false)
  if argv == nil then return nil, "cannot start this program again: " .. tostring(env) end
  local result, trouble = Child.run(argv, { cwd = options.root, env = mutate.child_environment(env or Env.all()),
    fds = fds, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(options.seconds) })
  if result == nil then return nil, tostring(trouble) end
  return { ok = result.ok, timed_out = result.timed_out == true, code = result.code,
    output = (result.stdout or "") .. (result.stderr or "") }, ""
end

--- How many times a refused mutant is marked and built again before it is told as not compiled.
local MARK_ROUNDS <const> = 4

--- Writes the mutant of `site`, runs the tests on it, and puts `original` back, whatever the run did. Each text it
--- writes is added to `written`, and to the record before the file, so a kill at any point leaves a record that
--- names what the file holds.
local function try(options: mutate.Options, path: string, record: string, original: string, site: mutate.Site,
                   tests: {string}, written: mut {string}): mutate.Verdict?, string
  local text = mutate.mutant(original, site)
  local verdict: mutate.Verdict? = nil
  local trouble = ""
  local mode = mode_of(path)
  for _ = 1, MARK_ROUNDS do
    written[#written + 1] = text
    local mutants: mut {Json.Value} = {}
    for _, kept_text in ipairs(written) do
      mutants[#mutants + 1] = kept_text
    end
    local kept: {string: Json.Value} = { path = options.file, original = original, mutants = Json.array(mutants) }
    local wrote_record, record_why = Fs.write(record, Json.encode(kept)!)
    if not wrote_record then return nil, tostring(record_why) end
    local wrote, why = Fs.write(path, text, mode)
    if not wrote then return nil, tostring(why) end
    local ran, ran_trouble = run_tests(options, tests)
    if ran == nil then
      trouble = ran_trouble
      break
    end
    verdict = mutate.judged(site, ran)
    if verdict.kind ~= "not compiled" then break end
    local again = mutate.marked(text, options.file, ran.output)
    if again == nil then break end
    text = again
  end
  local put, put_why = put_back(path, options.file, original, written)
  if not put then return nil, put_why end
  local _, _ = Fs.remove(record)
  if verdict == nil then return nil, trouble end
  return verdict, ""
end

--- The kinds that pass a run: every other is a refusal no test was shown to catch, or a reason a test shows wrong.
local PASSES <const>: {mutate.Kind: boolean} = { caught = true, accepted = true }

--- Runs the mutants `options` asks for, prints each verdict on stdout, and returns the exit status: 0 where every
--- refusal is caught or accepted, 1 where any other verdict is told, 2 for a line that is no refusal.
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
  -- The projection names each module's imports, which choose the tests; a build writes it as the tree stands. It
  -- follows the recovery, since a mutant left behind may not build.
  local built, built_trouble = rebuild.here("test", true, root)
  if not built then
    log:complain("test: --mutate: " .. built_trouble)
    return 1
  end
  local path = root .. "/" .. options.file
  local original, read_why = Fs.read(path)
  if original == nil then
    log:complain("test: --mutate: " .. tostring(read_why))
    return 5
  end
  local all = mutate.sites(original)
  local chosen: mut {mutate.Site} = {}
  if options.lines == nil then
    for _, site in ipairs(all) do
      chosen[#chosen + 1] = site
    end
  else
    local by_line: mut {integer: mutate.Site} = {}
    for _, site in ipairs(all) do
      by_line[site.line] = site
    end
    for _, line in ipairs(options.lines) do
      local site = by_line[line]
      if site == nil then
        log:complain("test: --mutate: " .. options.file .. ":" .. tostring(line) .. " is no refusal; " ..
            plural.count(#all, "refusal") .. " there, `cosmic test --mutate " .. options.file .. "` lists them")
        return 2
      end
      chosen[#chosen + 1] = site
    end
  end
  if #chosen == 0 then
    print(options.file .. ": no refusal to mutate")
    return 0
  end
  local tests = options.selectors
  if #tests == 0 then
    local standing, standing_why = tree.standing(root)
    if standing == nil then
      log:complain("test: --mutate: " .. standing_why)
      return 5
    end
    local found, found_why = mutate.closure_tests(build_paths.resolve(root).projection, options.file, standing.own)
    if found == nil then
      log:complain("test: --mutate: " .. found_why)
      return 5
    end
    tests = found
  end
  if #tests == 0 then
    log:complain("test: --mutate: no test module imports " .. options.file .. ", so no test can catch a mutant of it")
    return 1
  end
  local guard, guard_trouble = Signal.guard()
  if guard == nil then
    log:complain("test: --mutate: signal guard: " .. tostring(guard_trouble))
    return 5
  end
  local code = 0
  local written: mut {string} = {}
  local ok, err = pcall(function()
    local _, _ = logger.summary("test", "--mutate: " .. plural.count(#chosen, "refusal") .. " of " .. options.file .. ", each against " ..
        plural.count(#tests, "test module") .. "; first, the tests on the file as it is")
    local base, base_trouble = run_tests(options, tests)
    if base == nil then error(base_trouble, 0) end
    if not base.ok then
      log:complain("test: --mutate: the tests fail on " .. options.file .. " as it is, so they cannot judge a mutant:\n" ..
          base.output:sub(-2000))
      code = 1
      return
    end
    local counts: mut {string: integer} = {}
    for i, site in ipairs(chosen) do
      if guard:cancelled() ~= 0 then
        error("stopped by signal " .. tostring(guard:cancelled()), 0)
      end
      local verdict, trouble = try(options, path, record, original, site, tests, written)
      if verdict == nil then error(trouble, 0) end
      counts[verdict.kind] = (counts[verdict.kind] or 0) + 1
      if PASSES[verdict.kind] ~= true then code = 1 end
      print(mutate.line(options.file, verdict))
      local _, _ = logger.summary("test", "--mutate: " .. tostring(i) .. " of " .. tostring(#chosen) .. " done")
    end
    local parts: mut {string} = {}
    for _, kind in ipairs({ "caught", "survived", "accepted", "marked but caught", "not compiled", "timed out", "error" }) do
      if counts[kind] ~= nil then parts[#parts + 1] = tostring(counts[kind]) .. " " .. kind end
    end
    local _, _ = logger.summary("test", "--mutate: " .. options.file .. ": " .. table.concat(parts, ", ") .. ", " ..
        tostring((Clock.monotonic_ns() - started) // 1000000000) .. " s")
  end)
  -- The file is put back by `try` after each mutant; a raise between the write and that leaves it to this. Where it
  -- cannot be, the record stays for the next run.
  local put, put_why = put_back(path, options.file, original, written)
  if put then
    local _, _ = Fs.remove(record)
  else
    log:complain("test: --mutate: " .. put_why)
    if ok then code = 5 end
  end
  local _, _ = guard:close()
  if not ok then
    log:complain("test: --mutate: " .. tostring(err))
    return 5
  end
  return code
end

return mutate
