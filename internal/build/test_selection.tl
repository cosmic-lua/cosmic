--- What `cosmic test`'s words choose: a selector of the command line as the runner reads it, the tests and the
--- compile's refusals it names, what a name that matches nothing is shown beside, and the share `--shard` runs.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Refusals = require("internal.build.refusals")
local type importer = require("internal.build.importer")
local test_names = require("internal.build.test_names")

local type Module = importer.Module

local record TestSelection
  --- One of the shares `--shard I/N` splits a run's chosen tests into
  --- ([`TestSelection.shard`], [`TestSelection.dealt`]).
  record Shard
    --- Which share, from 1.
    index: integer
    --- How many shares there are.
    count: integer
  end

  --- A selector's parts ([`TestSelection.split`]).
  record Parts
    --- The module name or source path it names, or all of a selector that names no test.
    module: string
    --- The one test it names, if any.
    test?: string
  end

  --- One selector of a [`TestSelection.Index`].
  record Named
    selector: string
    --- The one test it names, if any.
    test?: string
  end

  --- Selectors by the module name or path each names ([`TestSelection.index`]), so that a module asks for its own
  --- names and its directories', and not for every selector: a run may be given thousands.
  record Index
    named: {string:{TestSelection.Named}}
  end

  --- What [`TestSelection.explained`] returns.
  record Explained
    --- The lines to show, in order.
    lines: {string}
    --- The selectors that matched a refused file.
    matched: {string:boolean}
  end
end

--- A selector without its trailing slashes and leading "./".
local function normalized(selector: string): string
  if selector == "" then return selector end
  selector = selector:gsub("/+$", "")
  while selector:sub(1, 2) == "./" do selector = selector:sub(3) end
  return selector
end

--- A selector's module part and the one test it names, if any. A
--- selector whose last `:` has something before it and a Lua name
--- after it names that test, as the runner identifies it -- `test_*`,
--- or an example's name, with or without `Example.` -- in the one
--- module the part before names by its module name or source path; any
--- other selector, `C:\dir` or `a:b/c` among them, is a path or module
--- whole.
function TestSelection.split(selector: string): TestSelection.Parts
  local module, name = selector:match("^(.+):Example%.([%a_][%w_]*)$")
  if module == nil then module, name = selector:match("^(.+):([%a_][%w_]*)$") end
  if module == nil then return { module = selector } end
  return { module = module, test = name }
end

--- The command line's `word` as a selector of the tree at `root`: a path relative to the root (`.` for the root
--- itself), without trailing slashes or a leading `./`, and the test it names after a `:`, if any.
function TestSelection.selector(word: string, root: string): string
  local parts = TestSelection.split(word)
  local selector = normalized(parts.module)
  local absolute, _ = Fs.absolute(selector)
  if absolute == root then
    selector = "."
  elseif absolute ~= nil then
    selector = normalized(absolute)
  end
  local rest, _ = Fs.relative(selector, root)
  if rest ~= nil then
    selector = rest
  end
  if parts.test ~= nil then selector = selector .. ":" .. parts.test end
  return selector
end

--- The selectors that name a file or directory nothing is at. They match no test module whatever the build finds, so
--- the run refuses before it compiles the tree (a checked build of it took 97 s). A module name, which only the
--- build resolves, and a path the filesystem cannot be asked about go on to the choice
--- of the tests.
function TestSelection.absent(selectors: {string}, root: string): {string}
  local absent: mut {string} = {}
  for _, selector in ipairs(selectors) do
    local path = TestSelection.split(selector).module
    if path:find("/", 1, true) ~= nil or path:sub(-3) == ".tl" then
      local there, _ = Fs.status(root .. "/" .. path)
      if there ~= nil and not there.exists then absent[#absent + 1] = selector end
    end
  end
  return absent
end

--- Whether every selector names files of tests, not a directory: a path or module of a file, or a test in one. A
--- selector of the root (`.`) or of a directory under it selects a part of the tree.
function TestSelection.names_files(selectors: {string}, root: string): boolean
  if #selectors == 0 then return false end
  for _, selector in ipairs(selectors) do
    local path = TestSelection.split(selector).module
    if path == "." then return false end
    local there, _ = Fs.status(root .. "/" .. path)
    if there ~= nil and there.is_dir then return false end
  end
  return true
end

--- The module name a refused file would have: its path without `.tl`, the slashes dots. A refusal line carries only the
--- file, so a selector that names the module is matched against this.
local function module_of_file(file: string): string
  return (file:gsub("%.tl$", ""):gsub("/", "."))
end

--- How many test files [`TestSelection.unmatched`] names beside a selector.
local shown_near = 5

--- The test files beside the file `selector` names, a path of the tree at `root` ending in `.tl`, that most likely
--- test what it meant, from its directory's `*_test.tl` files: first each whose name begins with the file's stem and
--- `_` (`host_names_` of `host_names_test.tl` or `host_names.tl`), then each that requires the module the file is
--- ([`internal.build.host_names`]), each group by name; only where there is none of either, each whose name begins with
--- the stem's first word and `_` (`host_`). None for any other selector.
function TestSelection.near(selector: string, root: string): {string}
  local path = TestSelection.split(selector).module
  if path:sub(-3) ~= ".tl" then return {} end
  local directory = Fs.dirname(path)
  local base = Fs.basename(path)
  local stem = base:gsub("_test%.tl$", ""):gsub("%.tl$", "")
  local first = stem:match("^([^_]+)") or ""
  if first == "" then return {} end
  local module = module_of_file((if directory == "." then "" else directory .. "/" end) .. stem)
  local listed, _ = Fs.list(if directory == "." then root else root .. "/" .. directory end)
  local named: mut {string} = {}
  local requiring: mut {string} = {}
  local alike: mut {string} = {}
  for _, name in ipairs(listed or {}) do
    if name:sub(-8) == "_test.tl" and name ~= base then
      local file = if directory == "." then name else directory .. "/" .. name end
      if name:sub(1, #stem + 1) == stem .. "_" then
        named[#named + 1] = file
      else
        local text, _ = Fs.read(root .. "/" .. file)
        if text ~= nil and text:find('require("' .. module .. '")', 1, true) ~= nil then
          requiring[#requiring + 1] = file
        elseif name:sub(1, #first + 1) == first .. "_" then
          alike[#alike + 1] = file
        end
      end
    end
  end
  table.sort(named)
  table.sort(requiring)
  table.sort(alike)
  local near: mut {string} = {}
  for _, file in ipairs(named) do
    near[#near + 1] = file
  end
  for _, file in ipairs(requiring) do
    near[#near + 1] = file
  end
  if #near == 0 then near = alike end
  return near
end

--- Whether `word` names the test `name`: it is that name, or that name without the prefix of its kind, with spaces for
--- its underscores or not (`test_adds_two`, `adds_two` and `adds two` name `test_adds_two`). `Example.<name>` names
--- only an example (`example`), whose own name has no prefix.
function TestSelection.names(word: string, name: string, example: boolean): boolean
  local called = word:match("^Example%.(.*)$")
  if called ~= nil then return example and called == name end
  word = word:gsub(" ", "_")
  if word == name then return true end
  for _, prefix in ipairs(test_names.prefixes) do
    if name == prefix .. word then return true end
  end
  return false
end

--- The tests of `modules` that `accepts` takes, each as `<file>:<name>`.
local function tests_where(modules: {Module}, accepts: function(m: Module, name: string): boolean): {string}
  local out: mut {string} = {}
  for _, m in ipairs(modules) do
    for _, name in ipairs(m.tests) do
      if accepts(m, name) then out[#out + 1] = m.file .. ":" .. name end
    end
  end
  return out
end

--- `selectors`, with each that names no module of `modules`, no file the compile `refused` and no path at `root`
--- replaced by the tests of `testy`, the modules that hold tests, that it names ([`TestSelection.names`]), each as
--- `<file>:<name>`. One that names none stays as it is. Nil where none was looked for so.
function TestSelection.by_name(selectors: {string}, modules: {Module}, testy: {Module}, refused: {string},
                               root: string): {string}?
  local out: mut {string} = {}
  local looked = false
  for _, selector in ipairs(selectors) do
    local tests: {string} = {}
    if (selector:find("^[%w_ ]+$") ~= nil or selector:find("^Example%.[%w_]+$") ~= nil) and
        #TestSelection.refusals_of(refused, { selector }) == 0 then
      local there, _ = Fs.status(root .. "/" .. selector)
      local taken = there ~= nil and there.exists
      for _, m in ipairs(modules) do
        if TestSelection.matches(selector, m.path, m.file) then taken = true end
      end
      if not taken then
        looked = true
        tests = tests_where(testy, function(m: Module, name: string): boolean
          return TestSelection.names(selector, name, m.kind == "example")
        end)
      end
    end
    if #tests == 0 then tests = { selector } end
    for _, one in ipairs(tests) do
      out[#out + 1] = one
    end
  end
  return if looked then out else nil end
end

--- The refusal of a run whose `selectors` match no test module, with the tests each most likely meant (the files
--- [`TestSelection.near`] finds, or the tests of `modules` whose name holds the selector's last word), at most
--- [`shown_near`] of them and how many more. It ends with the forms a selector takes.
function TestSelection.unmatched(selectors: {string}, root: string, modules?: {Module}): string
  local parts: mut {string} = {}
  for _, selector in ipairs(selectors) do
    local near: mut {string} = {}
    local found = TestSelection.near(selector, root)
    local word = selector:gsub(" ", "_"):match("[%w_]+$")
    if #found == 0 and modules ~= nil and word ~= nil then
      found = tests_where(modules, function(_: Module, name: string): boolean
        return name:find(word, 1, true) ~= nil
      end)
    end
    for index = 1, math.min(#found, shown_near) do
      near[index] = found[index]
    end
    local more = #found - #near
    parts[#parts + 1] = if #near == 0 then selector else
      selector .. " (tests nearby: " .. table.concat(near, ", ") ..
        (if more > 0 then " and " .. tostring(more) .. " more" else "" end) .. ")" end
  end
  return "test: no test module matches: " .. table.concat(parts, ", ") ..
    "; name a file, a directory, a module, a test (test_x), or a test of a file (x_test.tl:test_x)"
end

--- How many of a module's test names a refused name is shown beside.
local shown_names = 10

--- The names of `names` a mistyped `name` most likely meant, at most
--- `shown_names` of them: the longest prefix shared with it first,
--- then in order by name.
function TestSelection.nearest(name: string, names: {string}): {string}
  local function shared(other: string): integer
    local length = 0
    while length < #name and length < #other and
        name:byte(length + 1) == other:byte(length + 1) do
      length = length + 1
    end
    return length
  end
  local ranked: mut {string} = {}
  for i, other in ipairs(names) do
    ranked[i] = other
  end
  table.sort(ranked, function(a: string, b: string): boolean
    local left, right = shared(a), shared(b)
    if left ~= right then return left > right end
    return a < b
  end)
  local out: mut {string} = {}
  for i, name_here in ipairs(ranked) do
    if i > shown_names then break end
    out[#out + 1] = name_here
  end
  return out
end

--- Whether one test module is named by a selector. A module name and its
--- source path match exactly; a directory matches only at a `/` boundary.
--- This keeps `test foo` from also selecting `foobar_test.tl`. A selector
--- naming one test (`split`) matches its module only exactly. [`TestSelection.matching`] answers the same for many
--- selectors at once: change both together.
function TestSelection.matches(selector: string, path: string, file: string): boolean
  local parts = TestSelection.split(selector)
  selector = normalized(parts.module)
  if selector == path or selector == file then return true end
  if parts.test ~= nil then return false end
  if selector == "." then return true end
  return Fs.within(file, selector)
end

--- `selectors` by what each names, for [`TestSelection.matching`].
function TestSelection.index(selectors: {string}): TestSelection.Index
  local named: mut {string: mut {TestSelection.Named}} = {}
  for _, selector in ipairs(selectors) do
    local parts = TestSelection.split(selector)
    local key = normalized(parts.module)
    local list = named[key] or {}
    list[#list + 1] = { selector = selector, test = parts.test }
    named[key] = list
  end
  return { named = named }
end

--- The selectors of `index` that match one test module ([`TestSelection.matches`]).
function TestSelection.matching(index: TestSelection.Index, path: string, file: string): {TestSelection.Named}
  local out: mut {TestSelection.Named} = {}
  for _, one in ipairs(index.named[path] or {}) do
    out[#out + 1] = one
  end
  for _, one in ipairs(index.named[file] or {}) do
    out[#out + 1] = one
  end
  -- The directories that hold the file, the root last. A selector that names a test never matches by a directory.
  local directory = file
  while directory ~= "." do
    directory = Fs.dirname(directory)
    if directory == "/" then directory = "." end
    for _, one in ipairs(index.named[directory] or {}) do
      if one.test == nil then out[#out + 1] = one end
    end
  end
  return out
end

--- The positions in the compile's refusals `lines` ([`importer.Result`]'s `refused`, each beginning with its file) of
--- those a run fails for: all of them for a run that names no test, and for one that does the refusals of the files its
--- selectors choose. A test module that requires a refused module is refused itself, which a selector that names it
--- says, so a refusal elsewhere in the tree is no failure of that run.
local function failing(lines: {string}, selectors: {string}): {integer:boolean}
  local chosen: mut {integer:boolean} = {}
  for position, line in ipairs(lines) do
    local file = line:match("^([^:\n]+)") or line
    local named = #selectors == 0
    for _, selector in ipairs(selectors) do
      if TestSelection.matches(selector, module_of_file(file), file) then
        named = true
      end
    end
    if named then chosen[position] = true end
  end
  return chosen
end

--- Of the compile's refusals `lines`, those a run fails for ([`failing`]).
function TestSelection.refusals_of(lines: {string}, selectors: {string}): {string}
  local chosen = failing(lines, selectors)
  local out: mut {string} = {}
  for position, line in ipairs(lines) do
    if chosen[position] == true then out[#out + 1] = line end
  end
  return out
end

--- What a run shows of the compile's refusals `lines` it fails for ([`failing`]): the diagnostics of the files refused
--- for what they hold, those the chosen lines rest on among them, apart from the files left out only for requiring one
--- ([`refusals.cascade`]). `roots` is [`importer.Result`]'s `refusal_roots`.
function TestSelection.cascade(lines: {string}, roots: {string:{integer}}, selectors: {string}): Refusals.Cascade
  return Refusals.cascade(lines, roots, failing(lines, selectors))
end

--- What a run that names files shows of the compile's refusals `lines` ([`importer.Result`]'s `refused`) for the
--- `selectors` that match a refused file, by path or by module name. First the refusals that hold those files out
--- (`roots`, [`importer.Result`]'s `refusal_roots`, gives their positions in `lines`), then the lines of the files
--- themselves, each line once. A file that requires a refused module has one line, so a dependent never buries the
--- diagnostic it rests on. Also the selectors that matched such a file.
function TestSelection.explained(lines: {string}, roots: {string:{integer}}, selectors: {string})
    : TestSelection.Explained
  local explained: mut {string:boolean} = {}
  local named: mut {integer:boolean} = {}
  local held: mut {integer:boolean} = {}
  for position, line in ipairs(lines) do
    local file = line:match("^([^:\n]+)") or line
    for _, selector in ipairs(selectors) do
      if TestSelection.matches(selector, module_of_file(file), file) then
        explained[selector] = true
        named[position] = true
      end
    end
    if named[position] == true then
      for _, root in ipairs(roots[file] or { position }) do
        held[root] = true
      end
    end
  end
  local out: mut {string} = {}
  for position, line in ipairs(lines) do
    if held[position] == true then out[#out + 1] = line end
  end
  for position, line in ipairs(lines) do
    if named[position] == true and held[position] ~= true then out[#out + 1] = line end
  end
  return { lines = out, matched = explained }
end

--- The share `text`, `--shard`'s value, names: `I/N`, whole numbers with
--- 1 <= I <= N. Nil and why for anything else.
function TestSelection.shard(text: string): TestSelection.Shard?, string
  local trouble = "--shard must be I/N, whole numbers with 1 <= I <= N, not " .. text
  local i, n = text:match("^(%d+)/(%d+)$")
  if i == nil or n == nil then return nil, trouble end
  local index, count = math.tointeger(tonumber(i)), math.tointeger(tonumber(n))
  if index == nil or count == nil or index < 1 or index > count then
    return nil, trouble
  end
  return { index = index, count = count }, ""
end

--- Of `ids`, the tests a run chose, each `"<module> <name>"`, the ones
--- `shard` runs: each test goes to the share its module's SHA-256 names
--- (its first four bytes, modulo N), so the N shares of one choice run
--- each test exactly once and a module's tests stay together: a share writes
--- a closure store, seals a database and starts a worker for its own modules
--- alone, which the shares of a whole suite would each do for nearly every
--- module were tests dealt one by one.
--- A test's share turns on its module's path alone: a test added or removed
--- moves no other test to another share, so the same share of another
--- tree (a train's base) holds the same tests and its
--- verdicts stand here. The shares hold about as many tests each (two
--- of some 15,700 tests: 7,844 and 7,829), not to within one, and a
--- share of a few modules may hold none. It never
--- turns on what a run recorded of their cost, which another host's run
--- need not have read alike: so every share of one tree deals the same.
function TestSelection.dealt(ids: {string}, shard: TestSelection.Shard): {string:boolean}
  local out: mut {string:boolean} = {}
  for _, id in ipairs(ids) do
    local module = id:match("^(%S+) ") or id
    local first = string.unpack(">I4", Hash.sha256(module))
    if first is integer and first % shard.count == shard.index - 1 then out[id] = true end
  end
  return out
end

return TestSelection
