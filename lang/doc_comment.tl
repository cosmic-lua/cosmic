--- The documentation that a run of comments holds, as `cosmic docs` shows it and a schema describes a field by it.
local AnalysisSchema = require("lang.analysis_schema")
local type Lexer = require("lang.lexer")
local TodoScan = require("lang.todo_scan")

local record DocComment
  --- The body of each comment in `run` that is documentation: the `---` lines when the run has any, so a `--` note
  --- beside them stays out of the doc text, and every line of a run of `--` alone, which documents a script or a
  --- module. A `TODO:` comment, with the lines that carry it on, is never documentation, and the blank line it leaves
  --- beside another is dropped with it; nor are the lines only the build reads ([`lang.analysis_schema`]).
  bodies: function(run: {Lexer.Comment}): {string}

  --- The text of the doc comment `doc` that the parser attached to a declaration, a line for each comment line, with
  --- no leader, no `TODO:` and no line only the build reads; "" for none.
  text: function(doc: {Lexer.Comment}?): string
end

--- One comment's text with its leader gone: `---`, `--`, and the one space that conventionally follows either.
local function comment_body(c: Lexer.Comment): string
  return c.text:match("^%-%-%-?%s?(.*)$") or c.text
end

--- The comments of `run` that open a `TODO:` or carry one on, found as [`lang.todo_scan`] finds TODOs: a TODO is a
--- note to the maintainers, never documentation.
local function todo_comments(run: {Lexer.Comment}): {integer:boolean}
  local texts: mut {string} = {}
  for _, c in ipairs(run) do
    texts[#texts + 1] = c.text
  end
  local skipped: mut {integer:boolean} = {}
  for _, todo in ipairs(TodoScan.scan(table.concat(texts, "\n"))) do
    for line = todo.line, todo.last do
      skipped[line] = true
    end
  end
  return skipped
end

--- Whether the comment `c` is a line only the build reads: the one that names the kind of a declaration, opens a module or
--- says that it only computes ([`lang.analysis_schema`]'s `kind_tags`, `public_tag`, `tree_tag` and
--- `computes_tag`), whatever its line end.
local function is_build_tag(c: Lexer.Comment): boolean
  local line = c.text:gsub("\r$", "")
  if line == AnalysisSchema.public_tag() or line == AnalysisSchema.tree_tag() or line == AnalysisSchema.computes_tag() then
    return true
  end
  for _, tag in ipairs(AnalysisSchema.kind_tags()) do
    if line == tag then return true end
  end
  return false
end

function DocComment.bodies(run: {Lexer.Comment}): {string}
  local any = false
  for _, c in ipairs(run) do
    if c.text:sub(1, 3) == "---" then
      any = true
    end
  end
  local skipped = todo_comments(run)
  local parts: mut {string} = {}
  local dropped = false
  for index, c in ipairs(run) do
    if skipped[index] == true then
      dropped = true
    elseif is_build_tag(c) then
      -- A line of the block like a `TODO:` one: the blank line beside it goes the same way.
      dropped = true
    elseif c.text:sub(1, 3) == "---" or not any then
      local body = comment_body(c)
      local last = parts[#parts]
      if not (dropped and body == "" and (last == nil or last == "")) then
        parts[#parts + 1] = body
      end
      dropped = false
    end
  end
  return parts
end

function DocComment.text(doc: {Lexer.Comment}?): string
  if doc == nil then
    return ""
  end
  return table.concat(DocComment.bodies(doc), "\n")
end

return DocComment
