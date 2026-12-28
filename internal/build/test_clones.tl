--- Extracts the top-level helpers of a file for the copied-test-helper check (`test_clones` in
--- [`internal.build.tree_checks.tests`]). Each helper is a non-test `local function`, represented by its name, line
--- number, token count, and tokens joined into one string.
---
--- A helper is found where `bin/cosmic fix` ([`internal.build.fix.format`]) places it: a `local function` line at the
--- left margin. Parsing every file in the tree costs more than the check allows, so [`TestClones.scan`] reads only a
--- head for each helper. [`TestClones.read`] then parses only helpers whose head appears in another file. It reads
--- from the head line to a standalone `end` line that forms a complete function ([`lang.parser`]), or uses the head
--- line alone if it is already a complete function. That way, an `end` line inside a string holding Teal source does
--- not end the helper.
---
--- Tokens come from the parser ([`lang.ast`]), so comments and line layout are excluded. Names, literals, and token
--- order are kept, so two helpers match if they are identical token for token, and a copy with renamed identifiers is
--- not found.
---
--- A helper that only takes apart what a fixture function returns (such as `local ran = fixture.run(root)` followed
--- by `return ran.text, ran.code`) is not a copy. What two such helpers share is already in the fixture, which can
--- return at most one result itself. The called module is required from a `*_fixture` file, and the call passes only
--- names.
local Ast = require("lang.ast")
local TestNames = require("lang.test_names")
local Node = require("lang.syntax_node")

local record TestClones
  --- Where a helper begins and what it begins with.
  record Head
    name: string
    line: integer
    --- The parameters and results on the header line, without the function name, and the first three lines of code
    --- after it, without comments, up to the closing `end`. Equal for two copies.
    key: string
  end

  --- A file's text as lines, and the head of each helper in it.
  record Scan
    lines: {string}
    heads: {Head}
    --- The names under which the file requires `*_fixture` modules.
    fixtures: {string: boolean}
  end

  --- A helper as it is compared.
  record Helper
    name: string
    line: integer
    --- The number of tokens in the helper, including its parameters and `end`.
    size: integer
    --- The joined text of the helper's tokens. Equal for two helpers written alike.
    body: string
  end

  --- Returns the lines of `text` and the head of each top-level `local function` in it that is not a test.
  scan: function(text: string): Scan

  --- Returns the helper starting at `head` in `scan`, using `file` as the file name. Returns nil and an error message
  --- if no run of lines from `head` forms a complete function. The helper's size is 0 if it only takes apart what a
  --- `*_fixture` module function returns when called with names alone.
  read: function(scan: Scan, head: Head, file: string): Helper?, string
end

--- Returns `line` trimmed with any trailing comment removed, or nil if `line` is blank or a comment.
local function code_of(line: string): string?
  local code = (line:gsub("%s*%-%-.*$", "")):match("^%s*(.-)%s*$")
  if code == nil or code == "" then return nil end
  return code
end

function TestClones.scan(text: string): TestClones.Scan
  local lines: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  local heads: mut {TestClones.Head} = {}
  local fixtures: mut {string: boolean} = {}
  for i, line in ipairs(lines) do
    local required = line:match("^local ([%w_]+) = require%(\"[%w_.]+_fixture\"%)")
    if required ~= nil then fixtures[required] = true end
    local name, rest = line:match("^local function ([%w_]+)(.*)$")
    if name ~= nil and rest ~= nil and not TestNames.called(name) then
      local key = rest:gsub("%s*%-%-.*$", "")
      local taken = 0
      -- A single-line helper has no following lines.
      local last = if key:match("%f[%w]end%s*$") ~= nil then i else math.min(#lines, i + 12) end
      for j = i + 1, last do
        local text_line = assert(lines[j])
        local code = code_of(text_line)
        if code ~= nil then
          key = key .. "\n" .. code
          taken = taken + 1
          -- Lines after a one- or two-line body are not part of the helper.
          if taken == 3 or text_line == "end" then break end
        end
      end
      heads[#heads + 1] = { name = name, line = i, key = key }
    end
  end
  return { lines = lines, heads = heads, fixtures = fixtures }
end

--- Returns true if `exp` is a field access `x.name` on the name `of`.
local function field_of(exp: Ast.Exp, of: string): boolean
  if exp.kind ~= "Field" then return false end
  local object = exp.object
  return object.kind == "Name" and object.text == of
end

--- Returns true if `stats` consists of `local x = fixture.f(a, b)` followed by `return x.a, x.b` with two or more
--- fields. `fixtures` holds the file's fixture names.
local function takes_apart(stats: {Ast.Stat}, fixtures: {string: boolean}): boolean
  local first, last = stats[1], stats[2]
  if #stats ~= 2 or first == nil or last == nil or first.kind ~= "Local" or last.kind ~= "Return" then
    return false
  end
  local binding, call = first.bindings[1], first.values[1]
  if #first.bindings ~= 1 or binding == nil or call == nil or call.kind ~= "Call" then
    return false
  end
  local callee = call.callee
  if callee.kind ~= "Field" or callee.object.kind ~= "Name" or fixtures[callee.object.text] ~= true then
    return false
  end
  for _, argument in ipairs(call.args) do
    if argument.kind ~= "Name" then return false end
  end
  for _, value in ipairs(last.values) do
    if not field_of(value, binding.name) then return false end
  end
  return #last.values >= 2
end

--- Returns the helper in `chunk` if its only statement is a `local function`, or nil otherwise.
local function helper_of(chunk: Ast.Chunk, head: TestClones.Head, fixtures: {string: boolean}): TestClones.Helper?
  local stats = chunk.body.stats
  local top = stats[1]
  if #stats ~= 1 or top == nil or top.kind ~= "LocalFunction" then return nil end
  local words: mut {string} = {}
  for i = top.fn.first, top.fn.last do
    words[#words + 1] = assert(chunk.tokens.text[i])
  end
  return { name = head.name, line = head.line,
    size = if takes_apart(top.fn.body.stats, fixtures) then 0 else #words end, body = table.concat(words, "\1") }
end

function TestClones.read(scan: TestClones.Scan, head: TestClones.Head, file: string): TestClones.Helper?, string
  local lines = scan.lines
  local piece: mut {string} = {}
  -- Tries the head line itself, then a few standalone `end` lines, because a string holding source can contain nested
  -- `end` lines.
  local tried = 0
  local first_error = "no line of `end` alone ends it"
  for i = head.line, #lines do
    local line = assert(lines[i])
    piece[#piece + 1] = line
    local ends = line == "end"
    if i == head.line then
      ends = line:match("%f[%w]end%s*$") ~= nil or line:match("%f[%w]end%s*%-%-") ~= nil
    end
    if ends then
      local chunk, trouble = Node.parse(table.concat(piece, "\n") .. "\n", file)
      if chunk ~= nil then
        local found = helper_of(chunk, head, scan.fixtures)
        if found ~= nil then return found, "" end
        first_error = "it is not one function"
      else
        first_error = trouble
      end
      tried = tried + 1
      if tried == 6 then break end
    end
  end
  return nil, first_error
end

return TestClones
