--- The top-level helpers of a file as the check for a copied test helper ([`internal.build.tree_checks.tests`]'s `test_clones`)
--- compares them: each `local function` that is no test, as its name, its line, its size in tokens and its tokens as
--- one string.
---
--- A helper is found where `bin/cosmic fix` lays a file out ([`internal.build.fix.format`]): a line of `local function` at the
--- left margin. Parsing every file of the tree costs more than the check may, so the text is read for a head of each
--- helper ([`TestClones.scan`]) and only the helpers whose head another file shares are read ([`TestClones.read`]):
--- the lines from the head to a line of `end` alone that make a whole function ([`lang.parser`]), or the head line
--- where that is a function by itself. A string that holds Teal source, with its own `end` lines, is then no end of it.
---
--- The tokens are the parser's ([`lang.ast`]), so a comment and the layout of a line are not in them; a name, a literal
--- and the order of the tokens are, so two helpers are the same where they are written alike token for token, and a
--- copy whose names were changed is not found.
---
--- A helper that only takes apart what a fixture's function returns, `local ran = fixture.run(root)` and then
--- `return ran.text, ran.code`, is no copy: what two of them share is in the fixture already, which can return no more
--- than one result itself. The module it calls is required from a `*_fixture` file, and it passes names alone.
local Ast = require("lang.ast")
local TestNames = require("internal.build.test_names")
local Node = require("internal.build.syntax_node")

local record TestClones
  --- Where a helper begins and what it begins with.
  record Head
    name: string
    line: integer
    --- The parameters and results on its line, without the name, and the first three lines of code after it, all
    --- without comments, up to the `end` that ends it: equal for two copies.
    key: string
  end

  --- A file's text as lines, and the head of each helper in it.
  record Scan
    lines: {string}
    heads: {Head}
    --- The names the file requires a `*_fixture` module by.
    fixtures: {string: boolean}
  end

  --- A helper as it is compared.
  record Helper
    name: string
    line: integer
    --- How many tokens it has, its parameters and its `end` included.
    size: integer
    --- Their text, joined: equal for two helpers written alike.
    body: string
  end

  --- The lines of `text` and the head of each top-level `local function` of it that is no test.
  scan: function(text: string): Scan

  --- The helper `head` begins in `scan`, `file` being the file's name; nil and why where no run of lines from it is a
  --- whole function. Its size is 0 where it only takes apart what a function of a `*_fixture` module, called with
  --- names alone, returns.
  read: function(scan: Scan, head: Head, file: string): Helper?, string
end

--- Whether `line` is code: not blank and not a comment. Its trailing comment is cut off.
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
      -- A helper written on its own line has no more to it.
      local last = if key:match("%f[%w]end%s*$") ~= nil then i else math.min(#lines, i + 12) end
      for j = i + 1, last do
        local text_line = assert(lines[j])
        local code = code_of(text_line)
        if code ~= nil then
          key = key .. "\n" .. code
          taken = taken + 1
          -- What follows a body of one or two lines is no part of the helper.
          if taken == 3 or text_line == "end" then break end
        end
      end
      heads[#heads + 1] = { name = name, line = i, key = key }
    end
  end
  return { lines = lines, heads = heads, fixtures = fixtures }
end

--- Whether `exp` is a field, `x.name`, of the name `of`.
local function field_of(exp: Ast.Exp, of: string): boolean
  if exp.kind ~= "Field" then return false end
  local object = exp.object
  return object.kind == "Name" and object.text == of
end

--- Whether `stats` are `local x = fixture.f(a, b)` and `return x.a, x.b`, of two fields or more, where `fixtures` names
--- the fixtures of the file.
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

--- The helper in `chunk` if its one statement is a `local function`.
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
  -- The ends tried: the head's own line, then each line of `end` alone, a few of them (a string of source holds
  -- more, nested in the function).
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
