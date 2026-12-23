--- Which lines of one module each test of a run reached, as the run writes it for the program that started it: `cosmic
--- test --mutate` runs a mutant against the tests that reached its line ([`internal.build.mutate`]). The environment
--- names the module's file and the file to write ([`TestReached.asked`]).

local Env = require("cosmic.env")
local raw_text = require("internal.cosmic.text")

local record TestReached
  --- What a run is asked: the lines of the module `file`, a path relative to the tree's root, written to `into`.
  record Asked
    file: string
    into: string
  end

  --- What one test reached.
  record Test
    --- The selector that chooses it alone, or its whole module where its name is none a selector takes.
    selector: string
    --- The lines of the module it reached; nil where they are not known, or a process it starts may reach more.
    lines?: {integer:boolean}
  end
end

--- The last line of what a run writes: a text without it was cut short.
local END <const> = "end\n"

--- What this process's environment asks of its run, nil for nothing.
function TestReached.asked(): TestReached.Asked?
  local file, into = Env.read("COSMIC_TEST_REACHED_FILE") or "", Env.read("COSMIC_TEST_REACHED") or ""
  if file == "" or into == "" then return nil end
  return { file = file, into = into }
end

--- Sets in `env` what asks a run started with it for `asked`.
function TestReached.ask(env: mut {string:string}, asked: TestReached.Asked)
  env["COSMIC_TEST_REACHED_FILE"] = asked.file
  env["COSMIC_TEST_REACHED"] = asked.into
end

--- The selector of the test `name` of the module in `file`.
function TestReached.selector(file: string, name: string): string
  return if name:match("^[%a_][%w_]*$") ~= nil then file .. ":" .. name else file end
end

--- `tests` as a run writes them: a line for each, its selector, a tab and its lines as a row of hits spells them, or
--- `*` where they are not known.
function TestReached.encode(tests: {TestReached.Test}): string
  local out: mut {string} = {}
  for _, one in ipairs(tests) do
    local lines = one.lines
    local spelled = if lines == nil then "*" else raw_text.runs(lines) end
    out[#out + 1] = one.selector .. "\t" .. spelled .. "\n"
  end
  return table.concat(out) .. END
end

--- What `text`, as [`TestReached.encode`] writes it, tells, or nil where it was cut short or is no such text.
function TestReached.decode(text: string): {TestReached.Test}?
  if text:sub(-#END) ~= END then return nil end
  local out: mut {TestReached.Test} = {}
  for line in text:sub(1, -#END - 1):gmatch("[^\n]+") do
    local selector, spelled = line:match("^([^\t]+)\t([%d+,*]*)$")
    if selector == nil or spelled == nil then return nil end
    if spelled == "*" then
      out[#out + 1] = { selector = selector }
    else
      local lines: mut {integer:boolean} = {}
      if spelled ~= "" then
        local _ = raw_text.add_runs(lines, spelled)
      end
      out[#out + 1] = { selector = selector, lines = lines }
    end
  end
  return out
end

--- The lines of `text`, a module's, that hold the word `fork` outside a comment. A test that ran one may have made a
--- copy of its process, whose hits no run is told.
function TestReached.fork_lines(text: string): {integer}
  local out: mut {integer} = {}
  if text:find("fork", 1, true) == nil then return out end
  local at = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    at = at + 1
    if line:gsub("%-%-.*$", ""):find("%f[%w_]fork%f[^%w_]") ~= nil then out[#out + 1] = at end
  end
  return out
end

--- The selectors of those of `tests` that reached a line from `first` to `last`, or whose lines are not known, each
--- once, in their order. A file of `whole`, the selectors `tests` were chosen by, stands for its tests where all of
--- them are such, so that a system's limit of a command line holds them.
function TestReached.of_lines(tests: {TestReached.Test}, first: integer, last: integer, whole: {string}): {string}
  local files: mut {string:boolean} = {}
  for _, file in ipairs(whole) do
    files[file] = true
  end
  local function file_of(one: TestReached.Test): string
    return one.selector:match("^(.+):[%a_][%w_]*$") or one.selector
  end
  -- First which files a test of theirs is left out of.
  for _, one in ipairs(tests) do
    local lines = one.lines
    local reached = lines == nil
    if lines ~= nil then
      for line = first, last do
        reached = reached or lines[line] == true
      end
    end
    if not reached then files[file_of(one)] = nil end
  end
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for _, one in ipairs(tests) do
    local lines = one.lines
    local reached = lines == nil
    if lines ~= nil then
      for line = first, last do
        reached = reached or lines[line] == true
      end
    end
    local file = file_of(one)
    local selector = if files[file] == true then file else one.selector end
    if reached and seen[selector] ~= true then
      seen[selector] = true
      out[#out + 1] = selector
    end
  end
  return out
end

return TestReached
