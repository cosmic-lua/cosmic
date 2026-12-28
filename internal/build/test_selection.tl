--- Test selection for `cosmic test`: how the runner reads command-line selectors, which tests and compile refusals
--- they match, what is shown beside a name that matches nothing, and the share `--shard` runs.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Refusals = require("internal.build.refusals")
local type importer = require("internal.build.importer")
local test_names = require("lang.test_names")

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

  --- Selectors indexed by the module name or path each names ([`TestSelection.index`]). A module looks up only its
  --- own names and its directories' names instead of scanning every selector, because a run may have thousands.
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

--- Returns `selector` without trailing slashes and leading "./".
local function normalized(selector: string): string
  if selector == "" then return selector end
  selector = selector:gsub("/+$", "")
  while selector:sub(1, 2) == "./" do selector = selector:sub(3) end
  return selector
end

--- Splits `selector` into its module part and the test it names, if any. If the last `:` has text before it and a Lua
--- name after it (with or without `Example.`), the part after `:` names that test as the runner identifies it
--- (`test_*` or an example's name), and the part before `:` names the module by its module name or source path. Any
--- other selector, such as `C:\dir` or `a:b/c`, is a whole path or module.
function TestSelection.split(selector: string): TestSelection.Parts
  local module, name = selector:match("^(.+):Example%.([%a_][%w_]*)$")
  if module == nil then module, name = selector:match("^(.+):([%a_][%w_]*)$") end
  if module == nil then return { module = selector } end
  return { module = module, test = name }
end

--- Returns the command-line `word` as a selector for the tree at `root`: a path relative to `root` (`.` for `root`
--- itself), without trailing slashes or a leading `./`, and the test it names after `:`, if any.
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

--- Returns the selectors that name a file or directory that does not exist under `root`. They match no test module
--- whatever the build finds, so the run rejects them before compiling the tree (a checked build took 97 s). Module
--- names, which only the build resolves, and paths the filesystem cannot check pass on to test selection.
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

--- Returns true if every selector names a file (a file path, a module, or a test in one) rather than a directory. A
--- selector for `root` (`.`) or a directory under it selects part of the tree.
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

--- Returns the module name for a refused `file`: its path without `.tl` and with slashes replaced by dots. A refusal
--- line carries only the file path, so a selector that names a module is matched against this name.
local function module_of_file(file: string): string
  return (file:gsub("%.tl$", ""):gsub("/", "."))
end

--- The maximum number of test files [`TestSelection.unmatched`] lists beside a selector.
local shown_near = 5

--- Returns the `*_test.tl` files in the same directory under `root` that most likely test the `.tl` file `selector`
--- names. Results are ordered by name within each group: first files whose name starts with the file's stem and `_`
--- (`host_names_` for `host_names_test.tl` or `host_names.tl`), then files that require the file's module
--- ([`internal.build.host_names`]). If neither group has any matches, returns files whose name starts with the stem's
--- first word and `_` (`host_`). Returns an empty list for any other selector.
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

--- Returns true if `word` names the test `name`. A match is the full name or the name without its kind prefix, with
--- either underscores or spaces (`test_adds_two`, `adds_two` and `adds two` all match `test_adds_two`).
--- `Example.<name>` matches only an example (`example` is true), whose own name has no prefix.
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

--- Returns the tests in `modules` for which `accepts` returns true, each as `<file>:<name>`.
local function tests_where(modules: {Module}, accepts: function(m: Module, name: string): boolean): {string}
  local out: mut {string} = {}
  for _, m in ipairs(modules) do
    for _, name in ipairs(m.tests) do
      if accepts(m, name) then out[#out + 1] = m.file .. ":" .. name end
    end
  end
  return out
end

--- Returns `selectors` with each selector that matches no module in `modules`, no file in `refused`, and no path
--- under `root` replaced by the tests in `testy` (the modules that hold tests) that it names
--- ([`TestSelection.names`]), each as `<file>:<name>`. A selector that matches no test stays as it is. Returns nil if
--- no selector was looked up by name.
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

--- Returns the refusal message for a run whose `selectors` match no test module. For each selector, it lists the
--- tests it most likely meant (the files [`TestSelection.near`] finds, or the tests in `modules` whose name contains
--- the selector's last word), at most [`shown_near`] of them and how many more exist. Ends with the forms a selector
--- takes.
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

--- The maximum number of a module's test names shown beside a refused name.
local shown_names = 10

--- Returns at most `shown_names` entries from `names` that a mistyped `name` most likely meant, ordered by longest
--- shared prefix with `name` first, then by name.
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

--- Returns true if `selector` matches one test module. A module name and its source path match exactly; a directory
--- matches only at a `/` boundary, which keeps `test foo` from also selecting `foobar_test.tl`. A selector naming one
--- test (`split`) matches its module only exactly. [`TestSelection.matching`] does the same for many selectors at
--- once; change both together.
function TestSelection.matches(selector: string, path: string, file: string): boolean
  local parts = TestSelection.split(selector)
  selector = normalized(parts.module)
  if selector == path or selector == file then return true end
  if parts.test ~= nil then return false end
  if selector == "." then return true end
  return Fs.within(file, selector)
end

--- Indexes `selectors` by what each names, for [`TestSelection.matching`].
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

--- Returns the selectors in `index` that match one test module ([`TestSelection.matches`]).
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

--- Returns the positions in the compile's refusal `lines` ([`importer.Result`]'s `refused`, each beginning with its
--- file) that fail a run. If `selectors` is empty, all positions fail; otherwise only the refusals for files matched
--- by `selectors` fail. A test module that requires a refused module is refused itself and matched by a selector that
--- names it, so a refusal elsewhere in the tree does not fail that run.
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

--- Returns the compile refusal `lines` that fail a run for `selectors` ([`failing`]).
function TestSelection.refusals_of(lines: {string}, selectors: {string}): {string}
  local chosen = failing(lines, selectors)
  local out: mut {string} = {}
  for position, line in ipairs(lines) do
    if chosen[position] == true then out[#out + 1] = line end
  end
  return out
end

--- Returns what a run shows of the compile refusal `lines` it fails for ([`failing`]): the diagnostics of files
--- refused for their own errors (including those that the chosen lines depend on), separate from files omitted only
--- because they require a refused file ([`refusals.cascade`]). `roots` is [`importer.Result`]'s `refusal_roots`.
function TestSelection.cascade(lines: {string}, roots: {string:{integer}}, selectors: {string}): Refusals.Cascade
  return Refusals.cascade(lines, roots, failing(lines, selectors))
end

--- Returns the refusal lines and matched selectors for a run that names files when `selectors` match a refused file
--- in `lines` ([`importer.Result`]'s `refused`) by path or module name. Lists the root refusals blocking those files
--- first (`roots`, [`importer.Result`]'s `refusal_roots`, gives their positions in `lines`), followed by the lines of
--- the matched files themselves, each line once. A file that requires a refused module has one line, so a dependent
--- never buries the diagnostic it depends on.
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

--- Parses `text`, the value of `--shard`, as `I/N` (whole numbers with 1 <= I <= N). Returns nil and an error message
--- for any other input.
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

--- Returns the subset of `ids` (each `"<module> <name>"`) that `shard` runs. Each test is assigned to the shard named
--- by the first four bytes of its module's SHA-256 modulo N. The N shards of one run execute each test exactly once
--- and keep a module's tests together, so each shard writes a closure store, seals a database, and starts a worker
--- only for its own modules instead of repeating that work across nearly every module.
---
--- Assignment depends only on the module's path, so adding or removing a test moves no other test to another shard;
--- the same shard of another tree (such as a train's base) holds the same tests and its verdicts still apply. Shards
--- hold roughly equal numbers of tests (for example, two shards of about 15,700 tests hold 7,844 and 7,829), not
--- within one, and a shard over a few modules may be empty. Assignment never depends on recorded run costs, which can
--- differ across hosts, so every shard of a tree assigns the same tests.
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
