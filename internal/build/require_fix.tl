--- The fix of a name that is declared nowhere and is a module's: the name the file requires the module under already, or
--- the `require` to add and where.
local type Ast = require("lang.ast")
local type Codes = require("lang.check_codes")
local Lexer = require("lang.lexer")

local record RequireFix
end

--- The line that requires `module` as `name`.
function RequireFix.line(name: string, module: string): string
  return "local " .. name .. " = require(\"" .. module .. "\")"
end

--- What `stat` requires.
local record Required
  name: string
  module: string
  --- Whether it takes the module's type alone (`local type X = require(...)`).
  as_type: boolean
end

--- The name and the module of `stat` where it is `local name = require("module")` or a `local type` so, and nothing more.
local function required(tokens: Lexer.Tokens, stat: Ast.Stat): Required?
  local texts = tokens.text
  local as_type = texts[stat.first + 1] == "type" and texts[stat.first + 2] ~= "="
  local at = stat.first + (if as_type then 2 else 1 end)
  local name, given = texts[at], texts[at + 4]
  if texts[stat.first] ~= "local" or texts[at + 1] ~= "=" or texts[at + 2] ~= "require" or name == nil or given == nil or
      stat.last ~= at + 5 then
    return nil
  end
  local module = given:match("^[\"'](.*)[\"']$")
  if module == nil then return nil end
  return { name = name, module = module, as_type = as_type }
end

--- The name that the statements of `chunk` before the byte `offset` hold `module` under; nil for none. `for_type` says
--- that a type is wanted, which a `local type` serves too.
function RequireFix.name_of(chunk: Ast.Chunk, module: string, offset: integer, for_type: boolean): string?
  local found: string? = nil
  for _, stat in ipairs(chunk.body.stats) do
    if Lexer.offset(chunk.tokens, stat.first) >= offset then break end
    local one = required(chunk.tokens, stat)
    if one ~= nil and one.module == module and (for_type or not one.as_type) then
      found = one.name
    end
  end
  return found
end

--- The byte after the last of the bytes from `from` in `text` that are on one line with it.
local function line_end(text: string, from: integer): integer
  return text:find("\n", from, true) or (#text + 1)
end

--- Whether the byte `at` lies within one of the comments before the token `index`, as in a long comment, which is no
--- grammar but may stand in a file.
local function in_comment(tokens: Lexer.Tokens, index: integer, at: integer): boolean
  for _, comment in ipairs(tokens.comments[index] or {}) do
    if comment.offset < at and at < comment.offset + comment.length then return true end
  end
  return false
end

--- The rewrite that adds [`RequireFix.line`] to `chunk`, whose text is `text`: under the requires it begins with, or
--- before its first statement and the comment that stands on that. Nil for a chunk that has no statement, and where the
--- place lies in a comment or before the comment that begins the file, where that has a `---` line: it is the file's own.
function RequireFix.rewrite(chunk: Ast.Chunk, text: string, name: string, module: string): Codes.Rewrite?
  local tokens = chunk.tokens
  local line = RequireFix.line(name, module)
  local first = chunk.body.stats[1]
  if first == nil then return nil end
  local last: Ast.Stat? = nil
  for _, stat in ipairs(chunk.body.stats) do
    if required(tokens, stat) == nil then break end
    last = stat
  end
  if last ~= nil then
    local place = Lexer.place(tokens, last.last)
    -- After what else stands on its line, as a comment does.
    local at = line_end(text, place.offset + place.length)
    local ends = Lexer.place(tokens, last.last + 1)
    if (ends.offset < at and ends.length > 0) or in_comment(tokens, last.last + 1, at) then
      return nil
    end
    return { before = "", after = "", text = "\n" .. line,
      place = { y = place.y, x = at - place.offset + place.x, offset = at, length = 0 } }
  end
  local place = Lexer.place(tokens, first.first)
  local at, y = place.offset - place.x + 1, place.y
  -- Up over the comment lines that touch the statement: they are its own.
  while at > 1 do
    local before = at - 2
    while before >= 1 and text:sub(before, before) ~= "\n" do before = before - 1 end
    if text:find("^[ \t]*%-%-", before + 1) == nil then break end
    at, y = before + 1, y - 1
  end
  local begins = at == 1 or text:sub(1, at - 1):find("^#![^\n]*\n$") ~= nil
  local own = ("\n" .. text:sub(at, place.offset - 1)):find("\n[ \t]*%-%-%-") ~= nil
  if in_comment(tokens, first.first, at) or (begins and own) then
    return nil
  end
  return { before = "", after = "", text = line .. "\n\n", place = { y = y, x = 1, offset = at, length = 0 } }
end

return RequireFix
