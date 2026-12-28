--- Records which lines of one module each test in a run reached, as the run writes them for the program that started
--- it. `cosmic test --mutate` runs a mutant against the tests that reached its line ([`internal.build.mutate`]). The
--- environment names the module's file and the file to write ([`TestReached.asked`]).

local Env = require("cosmic.env")
local raw_text = require("internal.cosmic.text")

local record TestReached
  --- What a run is asked to record: the lines of module `file`, a path relative to the tree's root, written to
  --- `into`.
  record Asked
    file: string
    into: string
  end

  --- What one test reached.
  record Test
    --- The selector for this test alone, or for its whole module if its name cannot be used in a selector.
    selector: string
    --- The lines of the module the test reached, or nil if they are not known or if a process the test starts may
    --- reach more.
    lines?: {integer:boolean}
  end
end

--- The last line of what a run writes: a text without it was cut short.
local END <const> = "end\n"

--- Returns what this process's environment asks of its run, or nil if nothing is asked.
function TestReached.asked(): TestReached.Asked?
  local file, into = Env.read("COSMIC_TEST_REACHED_FILE") or "", Env.read("COSMIC_TEST_REACHED") or ""
  if file == "" or into == "" then return nil end
  return { file = file, into = into }
end

--- Sets the environment variables in `env` to ask a run started with `env` for `asked`.
function TestReached.ask(env: mut {string:string}, asked: TestReached.Asked)
  env["COSMIC_TEST_REACHED_FILE"] = asked.file
  env["COSMIC_TEST_REACHED"] = asked.into
end

--- Returns the selector for test `name` in the module at `file`.
function TestReached.selector(file: string, name: string): string
  return if name:match("^[%a_][%w_]*$") ~= nil then file .. ":" .. name else file end
end

--- Encodes `tests` as a run writes them: one line per test with its selector, a tab, and its lines formatted as a row
--- of hits (or `*` if the lines are not known).
function TestReached.encode(tests: {TestReached.Test}): string
  local out: mut {string} = {}
  for _, one in ipairs(tests) do
    local lines = one.lines
    local spelled = if lines == nil then "*" else raw_text.runs(lines) end
    out[#out + 1] = one.selector .. "\t" .. spelled .. "\n"
  end
  return table.concat(out) .. END
end

--- Decodes `text` written by [`TestReached.encode`]. Returns nil if `text` was cut short or is not in that format.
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

--- Returns the line numbers in module source `text` that reference `.fork`. A test that ran one of these lines may
--- have forked its process, whose hits are not reported to the run.
function TestReached.fork_lines(text: string): {integer}
  local out: mut {integer} = {}
  if text:find("fork", 1, true) == nil then return out end
  local at = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    at = at + 1
    if line:find("%.fork%f[^%w_]") ~= nil then out[#out + 1] = at end
  end
  return out
end

--- Returns the unique selectors in `tests`, in order, for tests that reached a line from `first` to `last` or whose
--- lines are not known. If all tests of a file in `whole` (the selectors `tests` were chosen by) match, that file's
--- selector stands for its tests so the result fits within the system's command-line limit.
function TestReached.of_lines(tests: {TestReached.Test}, first: integer, last: integer, whole: {string}): {string}
  local files: mut {string:boolean} = {}
  for _, file in ipairs(whole) do
    files[file] = true
  end
  local function file_of(one: TestReached.Test): string
    return one.selector:match("^(.+):[%a_][%w_]*$") or one.selector
  end
  local function reached(one: TestReached.Test): boolean
    local lines = one.lines
    if lines == nil then return true end
    for line = first, last do
      if lines[line] == true then return true end
    end
    return false
  end
  for _, one in ipairs(tests) do
    if not reached(one) then files[file_of(one)] = nil end
  end
  local out: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for _, one in ipairs(tests) do
    local file = file_of(one)
    local selector = if files[file] == true then file else one.selector end
    if reached(one) and seen[selector] ~= true then
      seen[selector] = true
      out[#out + 1] = selector
    end
  end
  return out
end

return TestReached
