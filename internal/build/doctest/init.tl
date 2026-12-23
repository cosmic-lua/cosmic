--- Turns a markdown doc's fenced code-block examples into one Teal
--- source string, per doc/writing.md's grammar. The result is the source of
--- an ordinary `kind = "test"` module: [`internal.build.plans`]'s `collect`
--- treats it like a hand-written `_test.tl`. [`internal.build.syntax_analyzer`]'s `analysis_of`
--- discovers its tests and [`internal.build.test`] runs them. Nothing
--- here runs a test, discovers one, or records a verdict: doc/writing.md
--- says a doc needs no doctest machinery of its own.
local markdown = require("internal.build.doctest.markdown")
local generate = require("internal.build.doctest.generate")

local record doctest
  type Entry = generate.Entry
  type Block = markdown.Block
  type FileWrite = generate.FileWrite

  --- A place in a doc: 1-based, the column counted in the doc's own text.
  record Place
    line: integer
    column: integer
  end
end

--- @param source string the doc's own markdown text
--- @param file string the doc's path, named inside a generated
---   example's own failure message; never prefixed onto this
---   function's own error below, which [`internal.build.derivation`] already
---   prefixes with `file` the same way it does for every other input
--- @return string | nil generated Teal source, or nil on a grammar
---   error -- an unterminated fence, an unknown tag, or
---   a block ordering the grammar in doc/writing.md does not allow
--- @return string why, naming the source line the trouble sits at
function doctest.extract(source: string, file: string): string?, string
  local blocks, block_trouble = markdown.parse_blocks(source)
  if blocks == nil then
    return nil, block_trouble
  end
  return generate.from_blocks(blocks, file, generate.prose(source))
end

--- The examples of a doc, each as its reader copies it (skips left
--- out): what `extract` makes into functions, before the wrapping.
--- @param source string the doc's own markdown text
--- @return {generate.Entry} | nil nil on a grammar error, as `extract`
--- @return string why
function doctest.entries(source: string): {generate.Entry}?, string
  local blocks, block_trouble = markdown.parse_blocks(source)
  if blocks == nil then
    return nil, block_trouble
  end
  return generate.entries(blocks)
end

--- The files of each example of a doc that has any: the projects its `file=` blocks make.
--- @param source string the doc's own markdown text
--- @return {{generate.FileWrite}} | nil nil on a grammar error, as `extract`
--- @return string why
function doctest.projects(source: string): {{generate.FileWrite}}?, string
  local blocks, block_trouble = markdown.parse_blocks(source)
  if blocks == nil then
    return nil, block_trouble
  end
  return generate.projects(blocks)
end

--- What a line of a source `extract` made is of the doc.
local record Located
  --- As [`doctest.relocate`] returns it.
  line?: integer
  --- Whether it is a line of an example's statements.
  stated: boolean
  --- Whether `line` is what it was written from, and not only the example it belongs to: a line of the statements, the line
  --- that opens an example's function, or the doc's policy.
  exact: boolean
  --- The doc line of the last line of an example's statements, or of the doc's policy, at or before it; nil where none is.
  last?: integer
end

--- What each line of a source `extract` made is of the doc.
local function located_lines(source: string): {Located}
  local lines: mut {string} = {}
  for each in (source .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = each
  end
  local opened: mut {string:integer} = {}
  for _, each in ipairs(lines) do
    local name, line = each:match("^%-%- line ([%w_]+) (%d+)$")
    if name ~= nil then opened[name] = math.tointeger(tonumber(line)) or 0 end
  end
  local out: mut {Located} = {}
  local current: string? = nil
  local marker: integer? = nil
  local first = 0
  local count = 0
  local last: integer? = nil
  local policy = 0
  for i, each in ipairs(lines) do
    local opens = false
    local name = each:match("^local function ([%w_]+)%(tmp: string%)$")
    local ruled = each:match("^%-%- policy (%d+)$")
    if ruled ~= nil then
      policy = i
      last = math.tointeger(tonumber(ruled))
    elseif name ~= nil then
      current = name
      marker = nil
      opens = true
    elseif each == "end" then
      current = nil
      marker = nil
    else
      local doc, many = each:match("^  %-%- doc (%d+) (%d+)$")
      if doc ~= nil and many ~= nil then
        marker = i
        first = math.tointeger(tonumber(doc)) or 0
        count = math.tointeger(tonumber(many)) or 0
      elseif marker ~= nil and i <= marker + count then
        last = first + (i - marker - 1)
      end
    end
    if marker ~= nil and i > marker and i <= marker + count then
      out[#out + 1] = { line = last, stated = true, exact = true, last = last }
    elseif policy > 0 and i == policy + 1 then
      out[#out + 1] = { line = last, stated = false, exact = true, last = last }
    else
      out[#out + 1] = { line = if current ~= nil then opened[current] else nil end, stated = false, exact = opens, last = last }
    end
  end
  return out
end

--- What the line `at` of a source `extract` made is of the doc: of a line past its end, only what stands before it.
local function located(source: string, at: integer): Located
  local lines = located_lines(source)
  local found = lines[at]
  if found ~= nil then return found end
  local final = lines[#lines]
  return { line = nil, stated = false, exact = false, last = if final ~= nil then final.last else nil end }
end

--- Where an error at line `at` of the source `extract` made stands in the doc: the doc's own line where the
--- line is one of an example's statements, the line the example opens at where it is some other line of its
--- function (a `sh` command, the output check), the policy's line where it is the policy's, nil where it is one of the
--- helpers every doc's source starts with.
--- @param source the generated source
--- @param at 1-based line of that source
--- @return integer | nil the doc line
function doctest.relocate(source: string, at: integer): integer?
  return located(source, at).line
end

--- The doc's line of each line of the source `extract` made that has one, by the source's line: what
--- [`doctest.relocate`] says of every line at once.
--- @param source the generated source
function doctest.doc_lines(source: string): {integer: integer}
  local out: mut {integer: integer} = {}
  for at, found in ipairs(located_lines(source)) do
    if found.line ~= nil then out[at] = found.line end
  end
  return out
end

--- Where the parser's error at a place of the source `extract` made stands in the doc: its own line and column where it is in
--- an example's statements, which stand in their function behind two spaces. What the build writes around the examples
--- parses, so an error met there is of the statements before it (a block with no `end`), or is in the doc's policy: it is
--- told at the start of the last line of either.
--- @param source the generated source
--- @param at 1-based line of that source
--- @param column 1-based column of that line
--- @return doctest.Place | nil the place in the doc, nil where neither is at or before it
function doctest.syntax_place(source: string, at: integer, column: integer): doctest.Place?
  local found = located(source, at)
  local line = found.last
  if line == nil then return nil end
  return { line = line, column = if found.stated then math.max(1, column - 2) else 1 end }
end

--- Where a finding of the checker at a place of the source `extract` made stands in the doc: [`doctest.relocate`]'s line, with
--- the column where the line is one of an example's statements, and the start of the line where it is not.
--- @param source the generated source
--- @param at 1-based line of that source
--- @param column 1-based column of that line
--- @return doctest.Place | nil the place in the doc
function doctest.place(source: string, at: integer, column: integer): doctest.Place?
  local found = located(source, at)
  local line = found.line
  if line == nil then return nil end
  return { line = line, column = if found.stated then math.max(1, column - 2) else 1 end }
end

--- `words` of the parser about the source `extract` made, with each line that they name (` on line 7`, ` before line 9`) said as the
--- doc's own, or as a generated line where the doc has no such line. What stands between backquotes is the
--- reader's code, and is left as it is.
--- @param source the generated source
--- @param words the parser's message or fix
function doctest.syntax_words(source: string, words: string): string
  local said = ("`" .. words .. "`"):gsub("`([^`]*)`", function(plain: string): string
    return "`" .. plain:gsub("( line )(%d+)", function(before: string, digits: string): string?
      local at = math.tointeger(tonumber(digits))
      if at == nil then return nil end
      local found = located(source, at)
      if found.line == nil or not found.exact then
        return " generated line " .. digits
      end
      return before .. tostring(found.line)
    end) .. "`"
  end)
  return said:sub(2, -2)
end

--- Whether `source` is one [`doctest.extract`] made: the source of a guide's module.
function doctest.made(source: string): boolean
  return ("\n" .. source):find("\n-- Generated by internal.build.doctest from ", 1, true) ~= nil
end

--- `text` (a failure, a traceback) with each position in the chunk `chunk`, a source `extract` made (`source`),
--- said at the doc `file`'s own line where [`doctest.relocate`] finds one: a run-time error names the generated
--- module's line (`doc.guides.x:72:`), which is no line of the doc. A position in the helpers is left as it is.
--- @param source the generated source
--- @param chunk the name its chunk runs under, the module's path
--- @param file the doc's path
--- @param text what to rewrite
function doctest.in_doc(source: string, chunk: string, file: string, text: string): string
  local quoted = chunk:gsub("%p", "%%%0")
  local placed = ("\n" .. text):gsub("([%s<(\"'])" .. quoted .. ":(%d+)([:>])",
    function(before: string, digits: string?, after: string?): string?
      local at = math.tointeger(tonumber(digits or ""))
      local doc = if at ~= nil then doctest.relocate(source, at) else nil end
      if doc == nil or after == nil then return nil end
      return before .. file .. ":" .. tostring(doc) .. after
    end)
  return placed:sub(2)
end

return doctest
