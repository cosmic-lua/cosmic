--- Parses the checker's grammar from the tokens of [`lang.lexer`] into the syntax tree of [`lang.ast`], in one of two
--- dialects: `tl` for a program and `decl` for a declaration file (`.d.tl`).
---
--- The parser reads the tokens once, left to right, with no backtracking. It looks past the current token only where
--- the grammar's "lookahead" lists, and never more than three tokens.
---
--- The parser never raises. A syntax error produces an [`Error`] with a code, the place of the token at fault, a
--- message that says what is wrong, and a fix written against the program's own text. The parser then recovers and
--- goes on, so one run reports several errors. A failed production leaves an [`Error`] or `TypeError` node holding
--- the tokens it skipped, so the tree still tiles the tokens. An `$ERR$` token is a form the lexer has already
--- reported, and the parser reports nothing more for it.
---
--- A form the grammar cuts is refused with its own code and the form to write instead (`T | nil`, `goto`, a function
--- with a colon, a `global` in a program). The one cut form that still parses is `e as T`, the transition cast: the
--- tree holds a `Cast` and the checker refuses it.
---
--- Where the grammar is loose, the parser settles it as below. It stops at 200 levels of nesting, matching Lua's own
--- limit, and reports nothing more of that construct. Lua counts its C levels; this parser counts blocks, expressions
--- and types.
---
--- A tree is as deep as a chain of `a + a + ...` is long, so the recursive walkers of [`lang.parser_cover`] and
--- [`lang.ast_dump`] can overflow the stack on a chain of a hundred thousand operands. The parser, [`Ast.number`] and
--- the parser's search of an `until` do not.
---
--- The parser keeps its state in a table of its own, so it is not re-entrant: it runs one parse at a time, as the one
--- thread of a cosmic program does.

local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local SyntaxCodes = require("lang.syntax_codes")

local record Parser
  --- An error code so a reader does not have to parse `msg`. One of [`SyntaxCodes.ParserCode`], whose rows state the
  --- rule, why it holds and the fix.
  type Code = SyntaxCodes.ParserCode

  --- A syntax error, or the lexer's error carried over. `y`, `x`, `offset`
  --- and `length` place the token at fault (length 0 at the end of the file).
  record Error
    filename: string
    code: Code
    --- What is wrong, in one line.
    msg: string
    --- How to put it right, written against the program's own text.
    fix: string
    y: integer
    x: integer
    offset: integer
    length: integer
    --- The second place the error involves, if there is one: the opener an `unclosed` names, the `continue` a local
    --- is declared after, or the `return` a statement follows.
    other?: Place
    --- The fix as a single text edit, if one edit fixes the error.
    repair?: Repair
  end

  --- Replaces `length` bytes starting at 1-based byte `offset` with `text` to fix an error. A respelling is padded
  --- with spaces, so every token outside it stays where it was. In a respelling, only the name of a type declared the
  --- old way (`type X = record`) moves along its line. The `end` of an `if` expression is inserted at `offset` with
  --- `length` 0 and moves what follows it on its line, as do the longer brackets of a long string. When applied for
  --- each error in a source, the result parses without errors only if no error is left. A reader that wants a whole
  --- tree parses the result again.
  record Repair
    offset: integer
    length: integer
    text: string
  end

  --- A place of a token, as an error gives it.
  type Place = Lexer.Place

  --- What `parse` returns.
  record Parsed
    chunk: Ast.Chunk
    --- The lexer's errors and the parser's, in source order.
    errors: {Error}
  end

  --- Parses `lexed`, which is the lexing of a source named `name`, as a
  --- program (`tl`) or a declaration file (`decl`). The chunk's nodes are
  --- numbered.
  parse: function(lexed: Lexer.Lexed, name: string, dialect: Ast.Dialect): Parsed

  --- Every [`Code`], in the order of its rows: [`Lexer.codes`], then the codes of [`SyntaxCodes.parser`].
  codes: {Code}
end

local record Loop
  repeat_loop: boolean
  --- The block depth of a `repeat`'s body.
  depth: integer
  --- The token of the first `continue` that targets this loop, or 0 if there is none.
  mut continue_at: integer
  --- The names the loop body's own level declares after that `continue`, and the token of the first statement that
  --- declares one (0 if none).
  after: mut {string}
  mut after_at: integer
end

--- State for one parse. Functions assign fields of `S` instead of module locals, so every function reads the same
--- `S`.
local record State
  mut tokens: Lexer.Tokens
  --- The arrays of `tokens`, which the parser reads much more often than the record.
  mut kinds: {Lexer.Kind}
  mut texts: {string}
  mut ys: {integer}
  mut yends: {integer: integer}
  --- The index of the `$EOF$` token, which a look past the end finds.
  mut last: integer
  --- The index of the current token, and its text and kind, which the parser reads much more often than the token.
  mut pos: integer
  mut text: string
  mut kind: Lexer.Kind
  mut errors: mut {Parser.Error}
  --- The name of the source in each error.
  mut name: string
  --- Whether the dialect is `decl`.
  mut decl: boolean
  --- The index of a `>>` token whose first `>` has closed a list.
  mut half: integer
  --- The error code reported at each token, so a token is not reported twice.
  mut reported: mut {integer: Parser.Code}
  --- Token indices where `local` or `function` begins a line (built when needed), and the steps spent searching them.
  mut beside: {integer}?
  mut beside_work: integer
  --- The last `if` expression closed by an `end` shallower than its statement, and that `end`, or 0 if none.
  mut lent_if: integer
  mut lent_end: integer
  --- The last token of that expression's `else` value.
  mut lent_last: integer
  --- Whether the nesting limit has been passed: what follows is reported no further.
  mut muted: boolean
  --- How many blocks, expressions and types the production being parsed is inside.
  mut nesting: integer
  --- How many table constructors of the current function the parser is inside.
  mut tables: integer
  --- How many blocks the current block is inside, starting at 1 for the chunk.
  mut depth: integer
  --- The loops the current production is inside, outermost first, and how many belong to enclosing functions.
  mut loops: mut {Loop}
  mut loop_base: integer
  --- The literal requires found so far and their AST nodes, whose ids are set once the tree is numbered.
  mut requires: mut {Ast.Require}
  mut require_nodes: mut {Ast.Node}
  --- Each token that reads the name `require`, by its index, and whether a `require(...)` or `pcall(require, ...)` took it.
  mut require_names: mut {integer: boolean}
  --- For each enclosing block depth, maps each `<const>` local declared so far with constant text to its text value.
  --- A `local schema Name = <exp>` in that block reads this map ([`constant_text`]).
  mut consts: mut {integer: mut {string: string}}
  --- The name of the class whose members are being parsed, if it is not a member of another declaration, or ""
  --- otherwise.
  mut class: string
  --- Maps the offset of `!` to the offset of `=` for each `!=` read as `~=`.
  mut unequal: mut {integer: integer}
end

local NO_TOKENS <const>: Lexer.Tokens = Lexer.lex("", "").tokens

local S: State = {
  tokens = NO_TOKENS, kinds = NO_TOKENS.kind, texts = NO_TOKENS.text, ys = NO_TOKENS.y,
  yends = NO_TOKENS.yend, last = 1, pos = 1, text = "", kind = "$EOF$", errors = {}, name = "",
  decl = false, half = 0, reported = {}, beside = nil, beside_work = 0, lent_if = 0, lent_end = 0, lent_last = 0, muted = false, nesting = 0, tables = 0, depth = 0, loops = {}, loop_base = 0, requires = {},
  require_nodes = {}, require_names = {}, consts = {}, unequal = {}, class = "",
}

local DECL_WORD <const>: mut {string: boolean} = {}
for _, word in ipairs(Lexer.declaration_words) do
  DECL_WORD[word] = true
end

--- Words reserved by Lua 5.5 that earlier versions allowed as names. Using one as a name is refused with a rename.
local RESERVED_NAME <const>: {string: boolean} = { ["goto"] = true, ["global"] = true }

--- Words Lua reserves and does not allow as names. A field with such a name is written as `t["end"]` in the generated
--- Lua.
local LUA_WORD <const>: mut {string: boolean} = {}
for _, word in ipairs(Lexer.lua_words) do
  LUA_WORD[word] = true
end

--- Reserved words allowed as field names. All reserved words are included, because a field name follows `.` or `:`,
--- or begins a field in a declaration or table literal, where no keyword means anything else.
local FIELD_WORD <const>: mut {string: boolean} = {}
for word in pairs(RESERVED_NAME) do
  FIELD_WORD[word] = true
end
for word in pairs(LUA_WORD) do
  FIELD_WORD[word] = true
end

--- The tokens that end a block. `$EOF$` has the text "".
local TERMINATOR <const>: {string: boolean} = { ["end"] = true, ["else"] = true, ["elseif"] = true, ["until"] = true, [""] = true }

--- Keywords that end a block. Skipping past a construct that exceeded the nesting limit does not stop at them.
local CLOSES <const>: {string: boolean} = { ["end"] = true, ["else"] = true, ["elseif"] = true, ["until"] = true }

--- Tokens where skipping stops: those that start a statement and those that end a block.
local SYNC <const>: {string: boolean} = {
  ["end"] = true, ["else"] = true, ["elseif"] = true, ["until"] = true, [""] = true,
  ["local"] = true, ["global"] = true, ["function"] = true, ["if"] = true, ["while"] = true, ["for"] = true,
  ["repeat"] = true, ["do"] = true, ["return"] = true, ["break"] = true, ["continue"] = true,
}

--- Maximum nesting depth of blocks, expressions and types. It matches Lua's syntax-level limit (Lua counts C levels,
--- so the two differ by a few), making deeper input an error instead of a stack overflow. An array loop takes two of
--- Lua's levels ([`lang.codegen`]), so about a hundred nested array loops trigger Lua's own error at load time.
local MAX_NESTING <const> = 200

local function advance()
  local s = S
  local p = s.pos + 1
  local text, kind = s.texts[p], s.kinds[p]
  if text == nil or kind == nil then
    return
  end
  s.pos = p
  s.text = text
  s.kind = kind
end

--- Returns the text of the token `n` places after the current token, or "" past the end (matching `$EOF$`).
local function peek_text(n: integer): string
  return S.texts[S.pos + n] or ""
end

--- Returns the kind of the token `n` places after the current token, or `$EOF$` past the end.
local function peek_kind(n: integer): Lexer.Kind
  return S.kinds[S.pos + n] or "$EOF$"
end

--- Returns true if token `i` begins on a later line than the previous token ends.
local function begins_line(i: integer): boolean
  local ys = S.ys
  local y = ys[i]
  return y ~= nil and y > (S.yends[i - 1] or ys[i - 1] or 0)
end

--- Returns true if token `i` begins on the same line that the previous token ends on.
local function same_line(i: integer): boolean
  local ys = S.ys
  return ys[i] == (S.yends[i - 1] or ys[i - 1])
end

--- Returns the line number of token `i` as a string, for error messages.
local function line_of(i: integer): string
  return tostring(S.ys[i] or 0)
end

--- Returns how token `i` is formatted in an error message.
local function shown(i: integer): string
  local kind = S.kinds[i]
  local text = S.texts[i] or ""
  if kind == "$EOF$" then
    return "the end of the file"
  elseif kind == "string" then
    return "a string"
  elseif kind == "$ERR$" then
    return "an invalid token"
  elseif #text > 24 then
    return "`" .. text:sub(1, 24) .. "...`"
  end
  return "`" .. text .. "`"
end

--- Returns a repair that inserts the `end` of an `if` expression after token `last`, the end of its `else` value.
local function ended_after(last: integer): Parser.Repair
  local place = Lexer.place(S.tokens, last)
  return { offset = place.offset + place.length, length = 0, text = " end" }
end

--- Reports an error at token `index`, with token `other` as the second place it involves. Does nothing if the lexer
--- already reported that token, or if an error was already reported at that token. As exceptions, an unclosed
--- construct may follow another error at the same token, and a statement after `return` gives way to an unclosed
--- construct. If `fix` is omitted, uses the fix from the code's row ([`SyntaxCodes.fix`]), which raises if that fix
--- has a placeholder; callers at such sites must pass `fix`. `repair` is the fix as an edit ([`Parser.Repair`]).
local function report(code: Parser.Code, index: integer, msg: string, fix?: string, other?: integer, repair?: Parser.Repair)
  local edit = repair
  local lent, lent_end = S.lent_if, S.lent_end
  if lent > 0 and index == lent_end + 1 and (code == "unclosed" or code == "statement_after_return") then
    -- The block around an `if` expression is cut short at the token after an `end` that lines up with the block: the
    -- `end` belongs to the block and is taken by the expression. This is reported once, for both the block and the
    -- statement that follows its `return`.
    if S.reported[lent_end] == "unclosed" then return end
    code, index, other = "unclosed", lent_end, lent
    msg = "the `if` expression on line " .. tostring(S.ys[lent]) .. " has no `end`: the `end` on line " .. tostring(S.ys[lent_end]) ..
      " lines up with a block around it"
    fix = "write `end` after the `else` value: `if cond then a else b end`"
    edit = ended_after(S.lent_last)
  end
  local at = S.last
  if index >= 1 and index <= S.last then
    at = index
  end
  local seen = S.reported[index]
  if S.kinds[at] == "$ERR$" or S.muted or (seen ~= nil and not (code == "unclosed" and (seen == "unclosed" or seen == "statement_after_return"))) then
    return
  end
  S.reported[index] = code
  local place = Lexer.place(S.tokens, at)
  table.insert(S.errors, {
    filename = S.name, code = code, msg = msg, fix = fix or SyntaxCodes.fix(code),
    y = place.y, x = place.x, offset = place.offset, length = place.length,
    other = if other ~= nil then Lexer.place(S.tokens, other) else nil end, repair = edit,
  })
end

--- Returns a repair that replaces the one-byte token at `index` with the one-byte `text`.
local function respelled(index: integer, text: string): Parser.Repair
  return { offset = Lexer.offset(S.tokens, index), length = #text, text = text }
end

--- Returns a repair that replaces tokens `first` through `last` with `text` padded with spaces. Returns nil if the
--- tokens are not on one line or `text` is longer than the span they cover.
local function rewritten(first: integer, last: integer, text: string): Parser.Repair?
  local from, ends = Lexer.place(S.tokens, first), Lexer.place(S.tokens, last)
  local room = ends.offset + ends.length - from.offset - #text
  if from.y ~= ends.y or room < 0 then return nil end
  return { offset = from.offset, length = #text + room, text = text .. (" "):rep(room) }
end

--- Returns the index of the last token of the production just parsed, which is the current token when a `>>` has
--- closed a list with only its first `>`.
local function end_of(): integer
  if S.half == S.pos then
    return S.pos
  end
  return S.pos - 1
end

--- Consumes a stray `>>` left by one closer too few.
local function settle()
  if S.half == S.pos then
    report("unexpected_token", S.pos, "`>>` closes one list of type arguments too many", "write `>` once for each `<` that is open")
    S.half = 0
    advance()
  end
end

--- Consumes the token `want` or reports it missing, saying where it belongs
--- in `after` and what to write in `fix`. Returns whether it was there.
local function expect(want: string, after: string, fix: string): boolean
  if S.text == want then
    advance()
    return true
  end
  report("expected_token", S.pos, "expected `" .. want .. "` " .. after .. ", found " .. shown(S.pos), fix)
  return false
end

--- Returns the token indices, in order, where `local` or `function` begins a line. Built once per parse, when a body
--- is found open at the end of the file.
local function line_starts_of_statements(): {integer}
  local held = S.beside
  if held ~= nil then
    return held
  end
  local found: mut {integer} = {}
  local texts = S.texts
  for i = 2, S.last - 1 do
    local text = texts[i]
    if (text == "function" or text == "local") and begins_line(i) then
      found[#found + 1] = i
    end
  end
  S.beside = found
  return found
end

--- Returns the token index after the construct opened at `open` where a `local` or `function` begins a line no deeper
--- than the construct, showing the construct ended there. Returns 0 if none does. A body left open to the end of the
--- file is read this way, with two exceptions: its code is written no deeper than the construct (flush left), or the
--- search has cost more than a few passes over the tokens. In those cases it is read as ending at the end of the
--- file.
local function begins_beside(open: integer): integer
  local ys, yends, tokens = S.ys, S.yends, S.tokens
  local count = S.last
  if S.muted or S.beside_work > 8 * count + 1000 then
    return 0
  end
  local at = open
  while at > 1 and (yends[at - 1] or ys[at - 1]) == ys[open] do
    at = at - 1
  end
  local body = open + 1
  local open_end = yends[open] or ys[open] or 0
  while body < count and (ys[body] or 0) <= open_end do
    body = body + 1
  end
  S.beside_work = S.beside_work + (open - at) + (body - open)
  local x = Lexer.x(tokens, at)
  if body >= count or Lexer.x(tokens, body) <= x then
    return 0
  end
  local starts = line_starts_of_statements()
  local low, high = 1, #starts + 1
  while low < high do
    local mid = (low + high) // 2
    if (starts[mid] or 0) > open then
      high = mid
    else
      low = mid + 1
    end
  end
  for k = low, #starts do
    S.beside_work = S.beside_work + 1
    local i = starts[k]
    if i ~= nil and Lexer.x(tokens, i) <= x then
      return i
    end
  end
  return 0
end

--- Consumes `want`, the closer of the construct `desc` that opened at token `open`, or reports it missing and names
--- the opener and its line. `repair` is the fix as an edit, if one is known.
local function close(want: string, open: integer, desc: string, repair?: Parser.Repair): boolean
  local example = if desc == "`if` expression" then "; an `if` expression is written `if c then a else b end`" else "" end
  if S.text == want then
    advance()
    return true
  end
  local open_line = line_of(open)
  local at = if S.kind == "$EOF$" then begins_beside(open) else 0 end
  if at > 0 then
    local at_line = line_of(at)
    report("unclosed", at,
      "expected `" .. want .. "` to close the " .. desc .. " on line " .. open_line .. " before the " .. shown(at) ..
        " on line " .. at_line .. ", which begins no deeper than it",
      "write `" .. want .. "` where the " .. desc .. " on line " .. open_line .. " ends, before line " .. at_line .. example, open, repair)
    return false
  end
  report("unclosed", S.pos,
    "expected `" .. want .. "` to close the " .. desc .. " on line " .. open_line .. ", found " .. shown(S.pos),
    "write `" .. want .. "` where the " .. desc .. " on line " .. open_line .. " ends, or delete its `" .. (S.texts[open] or "") ..
      "`" .. example, open, repair)
  return false
end

--- Consumes the `want` token that ends `body` (a block held by the construct opened at token `open`), or reports
--- `want` missing. If `want` is missing, `body` ends before the token that stopped it, which its parent leaves for
--- what follows.
local function close_block(body: Ast.Block, want: string, open: integer, desc: string)
  if not close(want, open, desc) then
    body.last = body.close - 1
  end
end

--- Refuses a trailing `,` (already consumed) if `closer` follows, because a list of `what` takes no trailing comma.
local function after_comma(closer: string, what: string)
  if S.text == closer then
    report("trailing_comma", S.pos - 1, "a comma ends the list of " .. what .. " with nothing after it",
      "delete the `,` before the `" .. closer .. "`", nil, respelled(S.pos - 1, " "))
  end
end

--- Consumes the `>` that closes a list of type arguments or parameters opened at `open`. The first `>` of a `>>`
--- closes one list and the second closes the next. Returns the index of the token where the list ended.
local function close_angle(open: integer): integer
  if S.text == ">" then
    advance()
    return S.pos - 1
  elseif S.text == ">>" then
    if S.half == S.pos then
      S.half = 0
      advance()
      return S.pos - 1
    end
    S.half = S.pos
    return S.pos
  end
  close(">", open, "list of type arguments")
  return end_of()
end

--- Returns the source text of tokens `first` to `last`, spaced as in the source. A `limit` above 0 stops at the token
--- that passes that many bytes and ends the text with an ellipsis.
local function source_text(first: integer, last: integer, limit: integer): string
  local parts: mut {string} = {}
  local size = 0
  local offsets = S.tokens.offset
  for i = first, last do
    local text = S.texts[i]!
    parts[#parts + 1] = text
    size = size + #text
    if limit > 0 and size > limit and i < last then
      parts[#parts + 1] = "\226\128\166"
      break
    end
    if i < last and offsets[i + 1]! > offsets[i]! + #text then
      parts[#parts + 1] = " "
      size = size + 1
    end
  end
  return table.concat(parts)
end

--- Returns [`source_text`] cut to a length a message can quote.
local function quoted_text(first: integer, last: integer): string
  return source_text(first, last, 60)
end

--- Returns the doc comments for the declaration that begins at token `index`: the run of comments on the lines just
--- before it, each on a line of its own and not at the end of a line of code. Returns nil if there are none.
local function doc_of(index: integer): {Lexer.Comment}?
  local comments = S.tokens.comments[index]
  if comments == nil then
    return nil
  end
  local line = (S.ys[index] or 0) - 1
  local floor = S.yends[index - 1] or S.ys[index - 1] or 0
  local from = #comments + 1
  for i = #comments, 1, -1 do
    local c = comments[i]
    if c.y ~= line or c.y <= floor then
      break
    end
    from = i
    line = line - 1
  end
  if from > #comments then
    return nil
  end
  local doc: mut {Lexer.Comment} = {}
  for i, c in ipairs(comments) do
    if i >= from then
      doc[#doc + 1] = c
    end
  end
  return doc
end

local base_of <const> = Ast.base

--- Productions that other productions call before they are defined, because the grammar nests them in each other.
local record Parse
end

--- Parses a binding for the name at the current token. Takes a reserved word that no block ends with as the name,
--- after reporting an error that says to rename it.
local function binding(what: string): Ast.Binding
  local first = S.pos
  if S.kind == "identifier" then
    local name = S.text
    advance()
    return { kind = "Binding", id = 0, first = first, last = first, name = name }
  end
  local word = S.text
  if S.kind == "keyword" and RESERVED_NAME[word] == true then
    local suggestion = word .. "_"
    report("reserved_word", first, "`" .. word .. "` is a reserved word and cannot name " .. what,
      "rename " .. what .. ", for example `" .. suggestion .. "`; `" .. word .. "` stays legal as a field name: `t." .. word .. "`, `s:" .. word .. "(x)`")
    advance()
    return { kind = "Binding", id = 0, first = first, last = first, name = word }
  end
  if S.kind == "keyword" then
    report("expected_name", first, "expected a name for " .. what .. ", found `" .. word .. "`, which is a reserved word",
      "write a name that is not a keyword")
  else
    report("expected_name", first, "expected a name for " .. what .. ", found " .. shown(S.pos),
      "write a name: letters, digits and `_`, not beginning with a digit")
  end
  return { kind = "Binding", id = 0, first = first, last = first - 1, name = "" }
end

--- Returns true if the current token is a name allowed after `.` or `:`, including reserved words that can stand
--- there.
local function is_field_word(): boolean
  return S.kind == "identifier" or (S.kind == "keyword" and FIELD_WORD[S.text] == true)
end

local function field_name(): string
  -- A keyword on the next line begins a statement, as in `local x = y.` then `local z = 1`, which is reported.
  if is_field_word() and (S.kind == "identifier" or same_line(S.pos)) then
    local name = S.text
    advance()
    return name
  end
  report("expected_name", S.pos, "expected a field name after `" .. (S.texts[S.pos - 1] or "") .. "`, found " .. shown(S.pos),
    "write the field's name, or `[\"name\"]` to index with a string")
  return ""
end

local function error_node(first: integer): Ast.Error
  return { kind = "Error", id = 0, first = first, last = S.pos - 1 }
end

--- Refuses a production nested past `MAX_NESTING` and skips one token.
local function too_deep(first: integer): Ast.Error
  report("too_deep", first, "more than " .. tostring(MAX_NESTING) .. " levels of nesting")
  S.muted = true
  if S.kind ~= "$EOF$" then
    advance()
  end
  return error_node(first)
end

--- Skips to the next token that ends a block.
local function skip_to_terminator(first: integer): Ast.Error
  while TERMINATOR[S.text] ~= true do
    advance()
  end
  return error_node(first)
end

--- Skips the tokens of a statement that cannot be parsed, from `first` to
--- the next token a statement or a block ends with, or an identifier or `(`
--- that begins a line. It skips at least one token when `force` is set.
local function skip_junk(first: integer, force: boolean): Ast.Error
  if force and S.kind ~= "$EOF$" then
    advance()
  end
  while S.kind ~= "$EOF$" and SYNC[S.text] ~= true do
    if (S.kind == "identifier" or S.text == "(" or (S.kind == "keyword" and RESERVED_NAME[S.text] == true)) and
        begins_line(S.pos) then
      break
    end
    advance()
  end
  return error_node(first)
end

-- types

--- Returns true if a `,` at the current token ends a type list because a parameter begins after it: `Name :`,
--- `Name ? :`, `...`, or a local with an attribute (`Name <const> :`).
local function starts_parameter(): boolean
  if peek_text(1) == "..." then
    return true
  elseif peek_kind(1) ~= "identifier" then
    return false
  end
  local b = peek_text(2)
  if b == "<" then
    local attr = peek_text(3)
    return (attr == "const" or attr == "close") and peek_text(4) == ">" and peek_text(5) == ":"
  end
  return b == ":" or (b == "?" and peek_text(3) == ":")
end

--- Returns the repair for `T | nil`, where `T` is spelled `one` and `nil` is token `at` (the last token of the
--- union): `?` after `T` and spaces to the end of `nil`. Returns nil if `nil` comes first or `T` is a function type
--- (whose `?` needs parentheses), because each moves `T`, or if `T` and `nil` are not on the same line.
local function nil_repair(one: string, at: integer, last: integer): Parser.Repair?
  if at ~= last or one:find("^function%f[^%w_]") ~= nil then return nil end
  local before, ends = Lexer.place(S.tokens, at - 2), Lexer.place(S.tokens, at)
  if (S.yends[at - 2] or before.y) ~= ends.y then return nil end
  local from = before.offset + before.length
  local mark = if one:sub(-1) == "?" then " " else "?" end
  local length = ends.offset + ends.length - from
  return { offset = from, length = length, text = mark .. (" "):rep(length - 1) }
end

--- Reports a union over tokens `first` to `last` written `T | nil` or `nil | T`, showing the form to write instead:
--- the non-`nil` members as written, with `?` after them.
local function refuse_nil_union(members: {Ast.Type}, first: integer, last: integer)
  local at = 0
  for _, m in ipairs(members) do
    local b = base_of(m)
    if m.kind == "TypeNil" and at == 0 then
      at = b.first
    end
  end
  if at == 0 then
    return
  end
  local kept: mut {string} = {}
  local depth, from = 0, first
  for i = first, last + 1 do
    local t = S.texts[i]
    if i == last + 1 or (depth == 0 and t == "|") then
      local text = source_text(from, i - 1, 0)
      if text ~= "nil" then
        kept[#kept + 1] = text
      end
      from = i + 1
    elseif t == "(" or t == "{" or t == "<" then
      depth = depth + 1
    elseif t == ")" or t == "}" or t == ">" then
      depth = depth - 1
    elseif t == ">>" then
      depth = depth - 2
    end
  end
  local rest = "nil"
  if #kept == 1 then
    local one = kept[1]
    if one:sub(-1) == "?" then
      rest = (one:gsub("%?+$", "?"))
    elseif one:find("^function%f[^%w_]") ~= nil then
      rest = "(" .. one .. ")?"
    else
      rest = one .. "?"
    end
  elseif #kept > 1 then
    rest = "(" .. table.concat(kept, " | ") .. ")?"
  end
  report("nil_union", at, "`" .. quoted_text(first, last) .. "` is not in the grammar: a type that may be nil is written with `?`",
    "write `" .. rest .. "`", nil, if #kept == 1 then nil_repair(kept[1], at, last) else nil end)
end

local function finish_optional(first: integer, base: Ast.Type): Ast.Type
  if S.text ~= "?" then
    return base
  end
  advance()
  local node: Ast.TypeOptional = { kind = "TypeOptional", id = 0, first = first, last = S.pos - 1, inner = base }
  if S.text == "?" then
    report("chained_optional", S.pos, "`??` is not in the grammar", "write a single `?`: `T?` already admits nil",
      nil, respelled(S.pos, " "))
    advance()
    node.last = S.pos - 1
  end
  return node
end

local function finish_union(first: integer, head: Ast.Type): Ast.Type
  if S.text ~= "|" then
    return head
  end
  local members: mut {Ast.Type} = { head }
  while S.text == "|" do
    advance()
    local f = S.pos
    members[#members + 1] = finish_optional(f, Parse.base())
  end
  local last = end_of()
  refuse_nil_union(members, first, last)
  return { kind = "TypeUnion", id = 0, first = first, last = last, members = members }
end

--- Parses the rest of a type that began at `first` with the already-parsed `base`: its optional `?` and any union it
--- begins.
local function continue_type(first: integer, base: Ast.Type): Ast.Type
  return finish_union(first, finish_optional(first, base))
end

--- Parses `Name`, `Name.Name`, ... and returns the names of the path.
local function parse_path(): {string}
  local path: mut {string} = {}
  if S.kind ~= "identifier" then
    report("expected_name", S.pos, "expected a type name, found " .. shown(S.pos), "write the name of a type: `string`, `Reader`, `Stream.Reader`")
    return path
  end
  path[1] = S.text
  advance()
  while S.text == "." and peek_kind(1) == "identifier" do
    advance()
    path[#path + 1] = S.text
    advance()
  end
  return path
end

--- Parses a type argument list or a list of types separated by `,`. Stops before a `,` if a parameter begins after
--- it.
local function parse_type_list(): {Ast.Type}
  local list: mut {Ast.Type} = { Parse.type() }
  while S.text == "," and not starts_parameter() do
    advance()
    list[#list + 1] = Parse.type()
  end
  return list
end

--- Parses a type and settles its `>>`, for a position that nothing closes after.
local function parse_annotation(): Ast.Type
  local t = Parse.type()
  settle()
  return t
end

--- The tokens after a name that begins a statement (an assignment, an index or a call) or a field of a declaration.
local AFTER_NAME <const>: {string: boolean} = {
  ["="] = true, [","] = true, ["."] = true, [":"] = true, ["["] = true, ["("] = true, ["?"] = true,
}

--- Returns true if the token `n` places after the current token is the operator `word` (`is` or `as`). At the start
--- of a line that continues as a statement or field (`is = 1`, `as(x)`, `is: T`), it is a name.
local function is_operator(word: string, n: integer): boolean
  return peek_text(n) == word and not (begins_line(S.pos + n) and AFTER_NAME[peek_text(n + 1)] == true)
end

--- Parses one item of a return list. Refuses TypeScript's `v is T` and `asserts v is T`, reading them as no type.
local function parse_rtype(): Ast.Type
  local first = S.pos
  local asserting = S.text == "asserts" and peek_kind(1) == "identifier" and is_operator("is", 2)
  if not asserting and not (S.kind == "identifier" and is_operator("is", 1)) then
    return Parse.type()
  end
  if asserting then
    advance()
  end
  local name = S.text
  advance()
  advance()
  Parse.type()
  report("narrowing_return", first, "a function declares no test of its parameter: `" .. quoted_text(first, end_of()) ..
      "` is not in the grammar",
    if asserting then "declare no return value, and test `" .. name .. "` where the function is called"
      else "return `boolean`, and test `" .. name .. "` with `is` where the function is called" end)
  return { kind = "TypeError", id = 0, first = first, last = end_of() }
end

--- Parses a function type: `function<T>(a: A, b?: B, ...: C): R`.
local function parse_function_type(): Ast.Type
  local first = S.pos
  advance()
  local typeparams: {Ast.TypeParam} = {}
  if S.text == "<" then
    typeparams = Parse.typeparams()
  end
  local params: mut {Ast.PType} = {}
  if S.text ~= "(" then
    report("bare_function_type", S.pos, "a bare `function` is not a type: found " .. shown(S.pos) .. " where its parameters begin")
    return { kind = "TypeFunction", id = 0, first = first, last = end_of(), typeparams = typeparams, params = params }
  end
  local open = S.pos
  advance()
  while S.text ~= ")" and S.kind ~= "$EOF$" do
    local pfirst = S.pos
    local name: string? = nil
    local optional, variadic = false, false
    if S.text == "..." then
      advance()
      variadic = true
      expect(":", "after `...` in a parameter list", "write the type of the rest parameter: `...: any`")
    elseif S.text == "?" then
      report("optional_type", pfirst, "`? T` is not in the grammar: a parameter is made omittable by its name",
        "write `name?: T`, naming the parameter")
      advance()
      optional = true
    elseif S.kind == "identifier" and peek_text(1) == ":" then
      name = S.text
      advance()
      advance()
    elseif S.kind == "identifier" and peek_text(1) == "?" and peek_text(2) == ":" then
      name = S.text
      optional = true
      advance()
      advance()
      advance()
    end
    local t = Parse.type()
    if S.text == "..." then
      report("variadic_type", S.pos, "`T...` is not in the grammar as the type of a parameter",
        "write the rest parameter `...: " .. quoted_text(base_of(t).first, base_of(t).last) .. "`")
      advance()
      variadic = true
    end
    table.insert(params, { kind = "PType", id = 0, first = pfirst, last = end_of(), name = name, optional = optional, variadic = variadic, type = t })
    if S.text == "," then
      advance()
      after_comma(")", "parameters")
    else
      break
    end
  end
  close(")", open, "parameter list")
  local rets: Ast.Rets? = nil
  if S.text == ":" then
    advance()
    rets = Parse.rets()
  end
  return { kind = "TypeFunction", id = 0, first = first, last = end_of(), typeparams = typeparams, params = params, rets = rets }
end

--- Returns the field name spelled by a key before `:` in braces (a plain name or `name?`) and whether it has `?`.
--- Returns nil if the key is any other type.
local function field_name_of(key: Ast.Type): (string, boolean) | (nil, boolean)
  local optional = false
  local t = key
  if t.kind == "TypeOptional" then
    optional = true
    t = t.inner
  end
  if t.kind == "TypeName" and #t.path == 1 and #t.args == 0 then
    return t.path[1], optional
  end
  return nil, optional
end

--- Parses the rest of an inline record type `{a: A, b: B}` (an [`Ast.TypeRecord`]), starting at the `,` after its
--- first field `first`. Each later field is `name: T` or `name?: T`. Duplicate field names and keys that are not
--- names are refused.
local function parse_record_fields(open: integer, first: Ast.PType): Ast.Type
  local fields: mut {Ast.PType} = { first }
  local seen: mut {string: boolean} = { [assert(first.name)] = true }
  while S.text == "," do
    advance()
    if S.text == "}" then
      break
    end
    local ffirst = S.pos
    local name: string? = nil
    local optional = false
    if S.kind == "identifier" and peek_text(1) == ":" then
      name = S.text
      advance()
      advance()
    elseif S.kind == "identifier" and peek_text(1) == "?" and peek_text(2) == ":" then
      name = S.text
      optional = true
      advance()
      advance()
      advance()
    else
      report("inline_record", S.pos, "a field of a record type in braces is `name: T` or `name?: T`",
        "name each field, as `{ a: integer, b: string }` does")
    end
    local t = Parse.type()
    if name == nil and S.text == ":" then
      -- The key that is not a name was read as a type; its own type follows the `:`.
      advance()
      Parse.type()
    end
    if name ~= nil and seen[name] == true then
      report("inline_record", ffirst, "the field `" .. name .. "` is named twice in this record type",
        "name each field once")
    elseif name ~= nil then
      seen[name] = true
      fields[#fields + 1] = { kind = "PType", id = 0, first = ffirst, last = end_of(), name = name, optional = optional,
        variadic = false, type = t }
    end
  end
  return { kind = "TypeRecord", id = 0, first = open, last = S.pos, fields = fields }
end

--- Parses `{T}`, `{K: V}`, or an inline record of two or more fields `{a: A, b: B}`, starting at `{`.
local function parse_collection(): Ast.Type
  local open = S.pos
  advance()
  local first_type = Parse.type()
  local node: Ast.Type
  if S.text == ":" then
    advance()
    local value = Parse.type()
    if S.text == "," and peek_text(1) ~= "}" then
      local name, optional = field_name_of(first_type)
      if name == nil then
        report("inline_record", base_of(first_type).first, "a record type in braces names its fields, and this key is a type",
          "write `{ a: A, b: B }` with a name before each `:`, or `{K: V}` for a map of one key type")
        while S.text == "," do
          advance()
          Parse.type()
          if S.text == ":" then
            advance()
            Parse.type()
          end
        end
        node = { kind = "TypeMap", id = 0, first = open, last = S.pos, key = first_type, value = value }
      else
        local field: Ast.PType = { kind = "PType", id = 0, first = base_of(first_type).first, last = end_of(), name = name,
          optional = optional, variadic = false, type = value }
        node = parse_record_fields(open, field)
      end
    else
      local key_name, _ = field_name_of(first_type)
      if first_type.kind == "TypeOptional" and key_name ~= nil then
        report("inline_record", base_of(first_type).first, "a record type in braces has two or more fields, and a " ..
            "map's key type is never optional", "declare a record (`local record R ... end`) for a single field, or " ..
            "write `{K: V}` for a map")
      end
      if S.text == "," then
        -- A comma closes one pair as it closes the last of several: `{string: integer,}` is the map.
        advance()
      end
      node = { kind = "TypeMap", id = 0, first = open, last = S.pos, key = first_type, value = value }
    end
  else
    if S.text == "," then
      report("tuple_type", S.pos, "a tuple type `{A, B}` is not in the grammar")
      while S.text == "," do
        advance()
        Parse.type()
      end
    end
    node = { kind = "TypeArray", id = 0, first = open, last = S.pos, element = first_type }
  end
  close("}", open, "collection type")
  base_of(node).last = end_of()
  return node
end

function Parse.base(): Ast.Type
  local first = S.pos
  local t = S.text
  local k = S.kind
  if S.nesting >= MAX_NESTING then
    too_deep(first)
    return { kind = "TypeError", id = 0, first = first, last = S.pos - 1 }
  end
  S.nesting = S.nesting + 1
  local node = Parse.base_inner(first, t, k)
  S.nesting = S.nesting - 1
  return node
end

function Parse.base_inner(first: integer, t: string, k: Lexer.Kind): Ast.Type
  if t == "{" then
    return parse_collection()
  elseif k == "identifier" and (t ~= "mut" or peek_text(1) == ":" or peek_text(1) == "?") then
    local path = parse_path()
    local args: {Ast.Type} = {}
    local last = S.pos - 1
    if S.text == "<" then
      local open = S.pos
      advance()
      args = parse_type_list()
      last = close_angle(open)
    end
    return { kind = "TypeName", id = 0, first = first, last = last, path = path, args = args }
  elseif t == "function" then
    return parse_function_type()
  elseif t == "mut" then
    advance()
    if S.text ~= "{" then
      report("mut_needs_collection", S.pos, "`mut` applies to an array or a map type, found " .. shown(S.pos) .. " after it",
        "write `mut {T}` or `mut {K: V}`; a field that is reassigned is `mut name: T`, and a local needs no " ..
          "`mut` for that: `local name: T`")
      local other = Parse.base()
      return { kind = "TypeMut", id = 0, first = first, last = end_of(), inner = other }
    end
    local inner = parse_collection()
    return { kind = "TypeMut", id = 0, first = first, last = end_of(), inner = inner }
  elseif t == "nil" then
    advance()
    return { kind = "TypeNil", id = 0, first = first, last = first }
  elseif t == "true" or t == "false" then
    advance()
    return { kind = "TypeBool", id = 0, first = first, last = first, value = t == "true" }
  elseif t == "(" then
    advance()
    local inner = Parse.type()
    close(")", first, "parenthesized type")
    return inner
  elseif k == "string" then
    local at = S.pos
    advance()
    return { kind = "TypeString", id = 0, first = first, last = first, value = assert(S.tokens.value[at]) }
  elseif k == "$ERR$" then
    advance()
  else
    report("expected_type", first, "expected a type, found " .. shown(S.pos))
  end
  return { kind = "TypeError", id = 0, first = first, last = S.pos - 1 }
end

function Parse.type(): Ast.Type
  local first = S.pos
  return continue_type(first, Parse.base())
end

--- Parses the items of a return list, either unparenthesized or inside parentheses (`parens` is true, in which case
--- `,` always continues the list).
local function parse_rlist(parens: boolean): {Ast.Type}, boolean
  local items: mut {Ast.Type} = { parse_rtype() }
  while S.text == "," and (parens or not starts_parameter()) do
    advance()
    if parens and S.text == ")" then
      after_comma(")", "return values")
      break
    end
    items[#items + 1] = parse_rtype()
  end
  local variadic = false
  if S.text == "..." then
    variadic = true
    advance()
  end
  return items, variadic
end

function Parse.rets(): Ast.Rets
  local first = S.pos
  local lists: mut {{Ast.Type}} = {}
  local variadics: mut {boolean} = {}
  local variadic = false
  if S.text == "(" then
    local open = S.pos
    advance()
    local items: {Ast.Type} = {}
    if S.text ~= ")" then
      items, variadic = parse_rlist(true)
    end
    close(")", open, "return list")
    local head = items[1]
    if S.text == "|" and peek_text(1) == "(" then
      lists[1], variadics[1] = items, variadic
      while S.text == "|" do
        advance()
        local o = S.pos
        local more: {Ast.Type} = {}
        local more_variadic = false
        if expect("(", "to begin the next list of a union of value lists", "write each list of the union in parentheses: `(true, R) | (false, E)`") then
          if S.text ~= ")" then
            more, more_variadic = parse_rlist(true)
          end
          close(")", o, "return list")
        end
        lists[#lists + 1] = more
        variadics[#variadics + 1] = more_variadic
      end
    elseif #items == 1 and not variadic and (S.text == "?" or S.text == "|") and head ~= nil then
      lists[1], variadics[1] = { continue_type(open, head) }, false
    else
      lists[1], variadics[1] = items, variadic
    end
  else
    local items: {Ast.Type}
    items, variadic = parse_rlist(false)
    lists[1], variadics[1] = items, variadic
  end
  return { kind = "Rets", id = 0, first = first, last = end_of(), lists = lists, variadic = variadics }
end

function Parse.typeparams(): {Ast.TypeParam}
  local open = S.pos
  advance()
  local list: mut {Ast.TypeParam} = {}
  while true do
    local first = S.pos
    local name = binding("a type parameter")
    local bound: Ast.TypeName? = nil
    if S.text == "is" then
      advance()
      local bfirst = S.pos
      local path = parse_path()
      bound = { kind = "TypeName", id = 0, first = bfirst, last = S.pos - 1, path = path, args = {} }
    end
    list[#list + 1] = { kind = "TypeParam", id = 0, first = first, last = S.pos - 1, name = name, bound = bound }
    if S.text == "," then
      advance()
    else
      break
    end
  end
  close_angle(open)
  return list
end

-- expressions

local record Operator
  left: integer
  right: integer
  op: Ast.BinaryOp
end

--- Returns true if the current token is the `!` of a `!=`, which the lexer has reported.
local function at_unequal(): boolean
  return S.kind == "$ERR$" and S.text == "!" and peek_text(1) == "="
end

--- The binary operators with their priorities, as Lua's: `..` and `^` bind
--- to the right, the others to the left.
local BINARY <const>: {string: Operator} = {
  ["or"] = { left = 1, right = 1, op = "or" }, ["and"] = { left = 2, right = 2, op = "and" },
  ["<"] = { left = 3, right = 3, op = "<" }, [">"] = { left = 3, right = 3, op = ">" },
  ["<="] = { left = 3, right = 3, op = "<=" }, [">="] = { left = 3, right = 3, op = ">=" },
  ["~="] = { left = 3, right = 3, op = "~=" }, ["=="] = { left = 3, right = 3, op = "==" },
  ["|"] = { left = 4, right = 4, op = "|" }, ["~"] = { left = 5, right = 5, op = "~" },
  ["&"] = { left = 6, right = 6, op = "&" }, ["<<"] = { left = 7, right = 7, op = "<<" },
  [">>"] = { left = 7, right = 7, op = ">>" }, [".."] = { left = 9, right = 8, op = ".." },
  ["+"] = { left = 10, right = 10, op = "+" }, ["-"] = { left = 10, right = 10, op = "-" },
  ["*"] = { left = 11, right = 11, op = "*" }, ["/"] = { left = 11, right = 11, op = "/" },
  ["//"] = { left = 11, right = 11, op = "//" }, ["%"] = { left = 11, right = 11, op = "%" },
  ["^"] = { left = 14, right = 13, op = "^" },
}

local UNARY <const>: {string: Ast.UnaryOp} = { ["not"] = "not", ["#"] = "#", ["-"] = "-", ["~"] = "~" }
local UNARY_PRIORITY <const> = 12

--- The tokens, besides names and literals, an expression begins with.
local ITEM_START <const>: {string: boolean} = {
  ["("] = true, ["{"] = true, ["["] = true, ["-"] = true, ["#"] = true, ["~"] = true, ["not"] = true,
  ["nil"] = true, ["true"] = true, ["false"] = true, ["function"] = true, ["..."] = true, ["if"] = true,
}

local function parse_explist(): {Ast.Exp}
  local list: mut {Ast.Exp} = { Parse.expression() }
  while S.text == "," do
    advance()
    list[#list + 1] = Parse.expression()
  end
  return list
end

local function parse_args(): {Ast.Exp}
  local open = S.pos
  advance()
  local args: {Ast.Exp} = {}
  if S.text ~= ")" then
    args = parse_explist()
  end
  close(")", open, "call")
  return args
end

--- Returns true if the current token can begin an item of a table.
local function starts_item(): boolean
  local k = S.kind
  return k == "identifier" or k == "string" or k == "integer" or k == "number" or ITEM_START[S.text] == true or
    (is_field_word() and peek_text(1) == "=")
end

--- Returns true if the token after `...` in a table item begins the expression that `...` spreads, rather than
--- continuing the vararg `...` as `,`, `}` or an operator does (`{ ... - 1 }`, `{ ... .. s }`). In Lua, an expression
--- cannot follow `...`, so a token that begins an expression is not a continuation of the vararg.
local function begins_spread(): boolean
  local k = peek_kind(1)
  local t = peek_text(1)
  local after = peek_text(2)
  if t == "is" or t == "as" then
    -- `...is T` tests the vararg, and `...is }` spreads the variable `is`.
    return after == "}" or after == "," or after == "." or after == "[" or (after == "(" and peek_text(3) == ")")
  end
  return k == "identifier" or k == "string" or k == "integer" or k == "number" or t == "(" or t == "{" or t == "nil" or
    t == "true" or t == "false" or t == "function" or t == "if" or t == "not" or t == "#"
end

local function parse_table(): Ast.Exp
  local open = S.pos
  advance()
  S.tables = S.tables + 1
  local items: mut {Ast.Item} = {}
  while S.text ~= "}" and S.kind ~= "$EOF$" do
    local first = S.pos
    if S.text == "[" then
      advance()
      local key = Parse.expression()
      close("]", first, "key")
      expect("=", "after a table key", "write `[key] = value`")
      local value = Parse.expression()
      items[#items + 1] = { kind = "Keyed", id = 0, first = first, last = S.pos - 1, key = key, value = value }
    elseif is_field_word() and peek_text(1) == "=" then
      local name = S.text
      advance()
      advance()
      local value = Parse.expression()
      items[#items + 1] = { kind = "Named", id = 0, first = first, last = S.pos - 1, name = name, value = value }
    elseif S.text == "..." and begins_spread() then
      advance()
      local value = Parse.expression()
      items[#items + 1] = { kind = "Spread", id = 0, first = first, last = S.pos - 1, value = value }
    else
      local value = Parse.expression()
      items[#items + 1] = { kind = "Positional", id = 0, first = first, last = S.pos - 1, value = value }
    end
    if S.text == "," then
      advance()
    elseif S.kind == ";" then
      report("semicolon", S.pos, "`;` separates the items of a table here", nil, nil, respelled(S.pos, ","))
      advance()
    elseif S.text ~= "}" and begins_line(S.pos) and starts_item() then
      report("expected_token", S.pos, "expected `,` or `}` after the item on line " .. tostring(S.yends[S.pos - 1] or S.ys[S.pos - 1] or 0) .. ", found " .. shown(S.pos),
        "add a `,` at the end of the item before it; the items of a table are separated by `,`")
    else
      break
    end
  end
  S.tables = S.tables - 1
  close("}", open, "table")
  return { kind = "Table", id = 0, first = open, last = S.pos - 1, items = items }
end

--- Keywords that begin a statement when they follow a complete expression on a later line (a `function` there
--- declares a function) and cannot continue an expression.
local BEGINS_STATEMENT <const>: {string: boolean} = {
  ["local"] = true, ["global"] = true, ["return"] = true, ["if"] = true, ["for"] = true, ["while"] = true,
  ["repeat"] = true, ["do"] = true, ["break"] = true, ["continue"] = true, ["goto"] = true, ["function"] = true,
}

--- What follows a whole value among others, or closes what holds it.
local ENDS_VALUE <const>: {string: boolean} = { [")"] = true, ["]"] = true, ["}"] = true, [","] = true, [";"] = true }

local function parse_if_expression(): Ast.Exp
  local first = S.pos
  advance()
  local arms: mut {Ast.ExpArm} = {}
  while true do
    local afirst = S.pos
    local cond = Parse.expression()
    expect("then", "after the condition of an `if` expression", "write `if cond then a else b end`")
    local value = Parse.expression()
    arms[#arms + 1] = { kind = "ExpArm", id = 0, first = afirst, last = S.pos - 1, cond = cond, value = value }
    if S.text == "elseif" then
      advance()
    else
      break
    end
  end
  local else_value: Ast.Exp
  if S.text == "else" then
    advance()
    else_value = Parse.expression()
  else
    report("if_needs_else", S.pos, "an `if` expression has no `else`: found " .. shown(S.pos),
      "write `else <value>` before `end`; to run statements on a condition, write an `if` statement")
    else_value = { kind = "Error", id = 0, first = S.pos, last = S.pos - 1 }
  end
  local line = first
  while line > 1 and same_line(line) do
    line = line - 1
  end
  if line < first and S.text == "end" and begins_line(S.pos) and Lexer.x(S.tokens, S.pos) < Lexer.x(S.tokens, line) then
    -- The expression begins inside a line, and this `end` is shallower than that line: it may be the `end` of an
    -- enclosing block. An error at the token after it is reported as this expression's missing `end` ([`report`]).
    S.lent_if, S.lent_end, S.lent_last = first, S.pos, S.pos - 1
  end
  if else_value.kind ~= "Error" and S.text ~= "end" and S.kind ~= "$EOF$" and begins_line(S.pos) then
    -- A token on a later line cannot continue the `else` value, so the `end` belongs right after it: blame that token.
    local last = S.pos - 1
    local ends = S.yends[last] or S.ys[last]
    local what = if BEGINS_STATEMENT[S.text] == true then
      "; " .. shown(S.pos) .. " begins a statement, which cannot continue an expression"
      else "" end
    local text = S.texts[last] or ""
    report("unclosed", last,
      "the `if` expression on line " .. tostring(S.ys[first]) .. " has no `end`: its `else` value ends at `" .. text .. "` on line " ..
        tostring(ends) .. ", and the next token is " .. shown(S.pos) .. " on line " .. tostring(S.ys[S.pos]) .. what,
      "write `end` after `" .. text .. "` on line " .. tostring(ends) .. ": `if cond then a else b end`", first, ended_after(last))
  else
    -- One value stands after `else`, so what separates or closes values around the expression ends it.
    local separated = else_value.kind ~= "Error" and (S.kind == "$EOF$" or ENDS_VALUE[S.text] == true)
    close("end", first, "`if` expression", if separated then ended_after(S.pos - 1) else nil end)
  end
  return { kind = "IfExp", id = 0, first = first, last = S.pos - 1, arms = arms, else_value = else_value }
end

local function parse_primary(): Ast.Exp
  local first = S.pos
  local k = S.kind
  if k == "identifier" then
    local text = S.text
    advance()
    if text == "require" then
      S.require_names[first] = false
    end
    return { kind = "Name", id = 0, first = first, last = first, text = text }
  elseif k == "string" then
    local at = S.pos
    advance()
    return { kind = "String", id = 0, first = first, last = first, value = assert(S.tokens.value[at]), long = Lexer.long(S.tokens, at) }
  elseif k == "integer" then
    local number = S.tokens.number[S.pos]
    advance()
    return { kind = "Integer", id = 0, first = first, last = first, value = assert(math.tointeger(number)) }
  elseif k == "number" then
    local number = S.tokens.number[S.pos]
    advance()
    return { kind = "Float", id = 0, first = first, last = first, value = assert(number) }
  end
  local t = S.text
  if t == "(" then
    advance()
    local inner = Parse.expression()
    close(")", first, "parenthesis")
    return { kind = "Paren", id = 0, first = first, last = S.pos - 1, inner = inner }
  elseif t == "{" then
    return parse_table()
  elseif t == "nil" then
    advance()
    return { kind = "Nil", id = 0, first = first, last = first }
  elseif t == "true" or t == "false" then
    advance()
    return { kind = "Boolean", id = 0, first = first, last = first, value = t == "true" }
  elseif t == "..." then
    advance()
    return { kind = "Vararg", id = 0, first = first, last = first }
  elseif t == "function" then
    advance()
    if S.text == "<" then
      report("generic_function_literal", S.pos, "a function literal takes no type parameters",
        "declare a generic function with `local function f<T>(...)`, or write the literal without `<T>`")
      Parse.typeparams()
    end
    local fn = Parse.fn(first, "`function`")
    return { kind = "FunctionLit", id = 0, first = first, last = S.pos - 1, fn = fn }
  elseif t == "if" then
    return parse_if_expression()
  elseif k == "$ERR$" then
    advance()
  elseif k == "keyword" and RESERVED_NAME[t] == true then
    report("reserved_word", first, "`" .. t .. "` is a reserved word and cannot name a variable or a function",
      "rename `" .. t .. "`, for example `" .. t .. "_" ..
        "`; `" .. t .. "` stays legal as a field name: `t." .. t .. "`, `s:" .. t .. "(x)`")
    advance()
    return { kind = "Name", id = 0, first = first, last = first, text = t }
  else
    report("expected_expression", first, "expected an expression, found " .. shown(S.pos))
  end
  return error_node(first)
end

--- Returns true if `e` is the name `text`, written as a single token.
local function is_name(e: Ast.Exp, text: string): boolean
  return e.kind == "Name" and S.texts[e.first] == text
end

--- Returns true if the `i`th item of `list` is the name `text`.
local function arg_is_name(list: {Ast.Exp}, i: integer, text: string): boolean
  local e = list[i]
  return e ~= nil and is_name(e, text)
end

--- Returns the contents of the `i`th item of `list` if it is a string literal, or nil otherwise.
local function literal_at(list: {Ast.Exp}, i: integer): string?
  local e = list[i]
  if e == nil then
    return nil
  end
  local from, to = e.first, e.last
  if e.kind == "Paren" then
    while S.texts[from] == "(" and S.texts[to] == ")" and from < to do
      from, to = from + 1, to - 1
    end
  end
  if from ~= to or S.kinds[from] ~= "string" then
    return nil
  end
  local contents = S.tokens.value[from]
  return contents
end

--- Reports the `i`th item of `args` when a `require` call (written as `how`, `require` or `pcall`) is given a name
--- that is not a string literal. The build reads a module's dependencies from literal names alone.
local function report_computed_require(args: {Ast.Exp}, i: integer, how: string)
  local e = args[i]
  if e == nil then
    return
  end
  local base = base_of(e)
  local text = quoted_text(base.first, base.last)
  local call = if how == "pcall" then "pcall(require, " .. text .. ")" else "require(" .. text .. ")" end
  local literal = if how == "pcall" then "pcall(require, \"cosmic.fs\")" else "require(\"cosmic.fs\")" end
  report("computed_require", base.first,
    "`" .. call .. "` names its module by an expression, so the build cannot tell which module it needs. " ..
      "The build only tracks literal `require` names: a change to that module would not rerun this module's tests, " ..
      "a sealed or built program would not include it, and `cosmic test` refuses the call",
    "write the module's name as a string: `" .. literal .. "`; to choose between modules, require each by its " ..
      "literal name and pick from a table: `local by_name = { csv = require(\"cosmic.csv\"), json = " ..
      "require(\"cosmic.json\") }`, then `by_name[" .. text .. "]`")
end

--- Records a `require` call with one literal string, or `pcall(require, "m")`, in the chunk's list. A
--- `pcall(require, "m")` probes a module that may be absent and is a dependency all the same: it is carried and keyed
--- like `require("m")`. A name that is not a literal is an error ([`report_computed_require`]). A local, parameter or
--- loop variable named `require` is refused by the scope builder (`shadows`, [`lang.scopes`]), and
--- `local require = require` holds the global, so the name read here as the global is the global.
local function note_require(call: Ast.Call)
  local callee, args = call.callee, call.args
  local at = 0
  local how = "require"
  if is_name(callee, "require") then
    at = 1
    S.require_names[base_of(callee).first] = true
  elseif is_name(callee, "pcall") and arg_is_name(args, 1, "require") then
    at = 2
    how = "pcall"
    local first = args[1]
    if first ~= nil then
      S.require_names[base_of(first).first] = true
    end
  end
  if at == 0 or #args < at then
    return
  end
  local module = literal_at(args, at)
  if module ~= nil then
    S.requires[#S.requires + 1] = { module = module, node = 0 }
    S.require_nodes[#S.require_nodes + 1] = call
  else
    report_computed_require(args, at, how)
  end
end

local SUFFIX <const>: {string: boolean} = { ["."] = true, ["["] = true, [":"] = true, ["("] = true, ["{"] = true }

--- Parses any suffixes after expression `e` (which began at token `first`). `prefix` is true if `e` can take a
--- suffix.
local function parse_suffixes(first: integer, e: Ast.Exp, prefix: boolean): Ast.Exp
  while true do
    local t = S.text
    if S.tables > 0 and (t == "{" or S.kind == "string") and begins_line(S.pos) then
      -- The next item of a table (missing a `,`), not a call argument.
      break
    end
    if not prefix and (SUFFIX[t] == true or S.kind == "string") and (t ~= "(" or same_line(S.pos)) then
      local shown_text = quoted_text(first, S.pos - 1)
      report("suffix_needs_parens", S.pos, "`" .. shown_text .. "` takes no `" .. t .. "` suffix: only a name or a parenthesized expression does",
        "write `(" .. shown_text .. ")` and then the suffix")
      prefix = true
    end
    if t == "." then
      advance()
      local name = field_name()
      e = { kind = "Field", id = 0, first = first, last = S.pos - 1, object = e, name = name }
    elseif t == "[" then
      local open = S.pos
      advance()
      local key = Parse.expression()
      close("]", open, "index")
      e = { kind = "Index", id = 0, first = first, last = S.pos - 1, object = e, key = key }
    elseif t == ":" then
      advance()
      local name_at = S.pos
      local name = field_name()
      if LUA_WORD[name] == true then
        report("reserved_method", name_at, "`" .. name .. "` is a reserved word in Lua 5.5 and cannot be called as a method",
          "call it as a field of the object: `obj[\"" .. name .. "\"](obj, ...)`, or rename the method")
      end
      local args: {Ast.Exp}
      if S.text == "(" and same_line(S.pos) then
        args = parse_args()
      elseif S.text == "{" then
        args = { parse_table() }
      elseif S.kind == "string" then
        report("string_call", S.pos, "a call with a string in place of its arguments is not in the grammar",
          "put the string in parentheses: `obj:" .. name .. "(" .. S.text .. ")`")
        local at = S.pos
        advance()
        args = { { kind = "String", id = 0, first = at, last = at, value = assert(S.tokens.value[at]), long = Lexer.long(S.tokens, at) } }
      else
        report("expected_token", S.pos, "expected the arguments of the call `:" .. name .. "`, found " .. shown(S.pos),
          "write the call's arguments in parentheses: `obj:" .. name .. "(x)`")
        args = {}
      end
      e = { kind = "MethodCall", id = 0, first = first, last = S.pos - 1, object = e, name = name, args = args }
    elseif t == "(" then
      if begins_line(S.pos) then
        if not prefix or S.tables > 0 then
          break
        end
        local callee = quoted_text(first, S.pos - 1)
        report("call_on_new_line", S.pos, "a `(` that begins a line calls the value before it in Lua, `" .. callee .. "`, though it looks like a statement",
          "for the call, write the `(` on the line where `" .. callee .. "` ends; for a statement of its own, end the one before it with `;`")
      end
      local args = parse_args()
      local call: Ast.Call = { kind = "Call", id = 0, first = first, last = S.pos - 1, callee = e, args = args }
      note_require(call)
      e = call
    elseif t == "{" then
      local table_arg = parse_table()
      e = { kind = "Call", id = 0, first = first, last = S.pos - 1, callee = e, args = { table_arg } }
    elseif S.kind == "string" then
      report("string_call", S.pos, "a call with a string in place of its arguments is not in the grammar",
        "put the string in parentheses: `f(" .. S.text .. ")`")
      if is_name(e, "require") then
        S.require_names[base_of(e).first] = true
      end
      local at = S.pos
      advance()
      local string_arg: Ast.String = {
        kind = "String", id = 0, first = at, last = at, value = assert(S.tokens.value[at]), long = Lexer.long(S.tokens, at),
      }
      e = { kind = "Call", id = 0, first = first, last = S.pos - 1, callee = e, args = { string_arg } }
    elseif t == "!" and S.kind == "op" and same_line(S.pos) then
      -- `e!` is `must(e)`, read that way by every later stage: it yields the value if not nil (`false` too), or
      -- raises with the reason a `T | (nil, Failure)` call gave. Because `must` is not written in the source, its
      -- name holds no token (an empty range before `e`).
      advance()
      local callee: Ast.Name = { kind = "Name", id = 0, first = first, last = first - 1, text = "must" }
      e = { kind = "Call", id = 0, first = first, last = S.pos - 1, callee = callee, args = { e } }
    else
      break
    end
  end
  return e
end

--- Parses a name, a parenthesized expression, or either with suffixes (`.name`, `[key]`, `:name(args)` and calls). A
--- `(` that begins a line is refused and read as the call it is in Lua. Any other expression takes no suffix, as in
--- Lua; if followed by a suffix, the suffix is refused and still parsed.
function Parse.prefix(): Ast.Exp
  local first = S.pos
  local e = parse_primary()
  return parse_suffixes(first, e, e.kind == "Name" or e.kind == "Paren" or e.kind == "Error")
end

--- Parses a trailing `is T` or any number of `as T` casts after prefix expression `e` (which began at `first`). The
--- tree writes `e as any as T` as often as `e as T`.
local function finish_postfix(first: integer, e: Ast.Exp): Ast.Exp
  if is_operator("is", 0) then
    advance()
    local tfirst = S.pos
    local ty = Parse.base()
    if S.text == "|" or S.text == "?" then
      report("is_union", S.pos, "`is` takes one type, found " .. shown(S.pos) .. " after it")
      ty = continue_type(tfirst, ty)
    end
    settle()
    local test: Ast.IsTest = { kind = "IsTest", id = 0, first = first, last = S.pos - 1, value = e, type = ty }
    if is_operator("is", 0) then
      report("chained_is", S.pos, "`is` does not chain: `a is B is C` tests a boolean")
      advance()
      Parse.base()
      settle()
      test.last = S.pos - 1
    end
    return test
  end
  while is_operator("as", 0) do
    advance()
    local ty = parse_annotation()
    e = { kind = "Cast", id = 0, first = first, last = S.pos - 1, value = e, type = ty }
  end
  return e
end

--- The names of the types every program has.
local BUILTIN_TYPE <const>: {string: boolean} = { any = true, boolean = true, integer = true, number = true, string = true }

--- Returns true if `e`, read as an operand between `<` and `>`, can only be a type: a builtin type or a type in
--- braces. Any other name may be a compared value (`n < LIMIT > (2)`), which a repair would delete.
local function names_a_type(e: Ast.Exp): boolean
  return e.kind == "Table" or (e.kind == "Name" and BUILTIN_TYPE[e.text] == true)
end

--- Parses the expression at the current token with operators of priority above `limit`. If `seed` is given, it is a
--- prefix expression already read from `first`, and parsing continues from it.
local function subexpression(limit: integer, seed: Ast.Exp?): Ast.Exp
  local first = if seed ~= nil then seed.first else S.pos end
  local depth = S.nesting
  if depth >= MAX_NESTING then
    return too_deep(first)
  end
  S.nesting = depth + 1
  local left: Ast.Exp
  local unary = if seed ~= nil then nil else UNARY[S.text] end
  if seed ~= nil then
    left = seed
    if is_operator("is", 0) or is_operator("as", 0) then
      left = finish_postfix(first, left)
    end
  elseif unary ~= nil then
    advance()
    local operand = subexpression(UNARY_PRIORITY, nil)
    left = { kind = "Unary", id = 0, first = first, last = S.pos - 1, op = unary, operand = operand }
  else
    left = Parse.prefix()
    if is_operator("is", 0) or is_operator("as", 0) then
      left = finish_postfix(first, left)
    end
  end
  while true do
    -- Reads `!=` as the `~=` its error says to write, so it reports one error instead of a second at `=`.
    local unequal = at_unequal()
    local entry = BINARY[if unequal then "~=" else S.text end]
    if entry == nil or entry.left <= limit then
      S.nesting = depth
      return left
    end
    if unequal then
      S.unequal[Lexer.offset(S.tokens, S.pos)] = Lexer.offset(S.tokens, S.pos + 1)
      advance()
    end
    if entry.op == ">" and left.kind == "Binary" and left.op == "<" and peek_text(1) == "(" and same_line(S.pos + 1) then
      report("type_argument", S.pos, "a call takes no type arguments: `" .. quoted_text(first, S.pos) ..
          " (...)` reads as two comparisons", nil, nil,
        if names_a_type(left.right) then rewritten(base_of(left.left).last + 1, S.pos, "") else nil end)
      -- Read on as the call it is meant to be, so that its arguments are not one operand.
      advance()
      left = parse_suffixes(first, left.left, true)
      continue
    end
    advance()
    local right = subexpression(entry.right, nil)
    left = { kind = "Binary", id = 0, first = first, last = S.pos - 1, op = entry.op, left = left, right = right }
  end
end

function Parse.expression(): Ast.Exp
  return subexpression(0, nil)
end

-- functions

--- Parses the parameters up to `)`: `name`, `name?`, `name: T`, `name?: T` and `...: T`.
local function parse_params(): {Ast.Param}
  local list: mut {Ast.Param} = {}
  while S.text ~= ")" and S.kind ~= "$EOF$" do
    local first = S.pos
    if S.text == "..." then
      advance()
      expect(":", "after `...`", "write the type of the rest parameter: `...: any`")
      local t = parse_annotation()
      list[#list + 1] = { kind = "Param", id = 0, first = first, last = end_of(), optional = false, variadic = true, type = t }
    elseif S.text == "?" then
      -- The old form of an omittable parameter, with its type alone: the name makes a parameter omittable.
      report("optional_type", first, "`? T` is not in the grammar: a parameter is made omittable by its name",
        "write `name?: T`, naming the parameter")
      advance()
      local t = parse_annotation()
      if S.text == "..." then
        -- `? T...` combines both old forms: the one finding says what to write, so consume `...` with it.
        advance()
      end
      list[#list + 1] = { kind = "Param", id = 0, first = first, last = end_of(), optional = true, variadic = false, type = t }
    else
      local name = binding("a parameter")
      local optional = false
      if S.text == "?" then
        optional = true
        advance()
      end
      local t: Ast.Type? = nil
      local variadic = false
      if S.text == ":" then
        advance()
        t = parse_annotation()
        if S.text == "..." then
          -- The old form of a rest parameter, its type followed by `...`.
          report("variadic_type", S.pos, "`T...` is not in the grammar as the type of a parameter",
            "write the rest parameter `...: " .. quoted_text(base_of(t).first, base_of(t).last) .. "`")
          advance()
          variadic = true
        end
      end
      list[#list + 1] = { kind = "Param", id = 0, first = first, last = end_of(), name = name, optional = optional,
        variadic = variadic, type = t }
    end
    if S.text == "," then
      advance()
      after_comma(")", "parameters")
    else
      break
    end
  end
  return list
end

--- Parses a function body: `continue` and `break` inside it belong to this function, and a declaration file has no
--- function bodies.
local function parse_body(open: integer, desc: string): Ast.Block
  if S.decl then
    report("body_in_declaration", open, "a declaration file has no function bodies",
      "declare the function's type: `name: function(x: T): U`")
  end
  local saved = S.loop_base
  S.loop_base = #S.loops
  local body = Parse.block(0)
  S.loop_base = saved
  close_block(body, "end", open, desc)
  return body
end

--- Parses the rest of a function from its `(`: parameters, return list and body. `open` is the token of the keyword
--- that opened the function.
function Parse.fn(open: integer, desc: string): Ast.Fn
  local first = S.pos
  local tables = S.tables
  S.tables = 0
  local params: {Ast.Param} = {}
  local rets: Ast.Rets? = nil
  if expect("(", "to begin the parameters", "write the parameters in parentheses: `function(x: T)`") then
    params = parse_params()
    close(")", first, "parameter list")
    if S.text == ":" then
      advance()
      rets = Parse.rets()
      settle()
    end
  end
  local body = parse_body(open, desc)
  S.tables = tables
  return { kind = "Fn", id = 0, first = first, last = S.pos - 1, params = params, rets = rets, body = body }
end

-- declarations

--- Records `name` in `seen` and returns true if it is a duplicate. A repeated name is allowed only in a declaration
--- file when every declaration of it has a function type (overloads).
local function is_duplicate(seen: mut {string: boolean}, name: string, t: Ast.Type): boolean
  local is_function = t.kind == "TypeFunction"
  local before = seen[name]
  seen[name] = is_function and (before == nil or before)
  if before == nil then
    return false
  end
  return not (S.decl and is_function and before)
end

local function parse_field(first: integer, seen: mut {string: boolean}): Ast.Member
  local mutable = false
  local nxt = peek_text(1)
  if S.text == "mut" and nxt ~= ":" and nxt ~= "?" then
    mutable = true
    advance()
  end
  local nfirst = S.pos
  local name: Ast.Binding
  if S.text == "[" then
    advance()
    local key_at = S.pos
    if S.kind == "string" then
      advance()
    else
      report("expected_name", S.pos, "expected a string between `[` and `]`, found " .. shown(S.pos),
        "write the field's name as a string: `[\"end\"]: T`")
    end
    close("]", nfirst, "field name")
    name = { kind = "Binding", id = 0, first = nfirst, last = S.pos - 1, name = S.tokens.value[key_at] or "" }
  elseif is_field_word() then
    name = { kind = "Binding", id = 0, first = nfirst, last = nfirst, name = S.text }
    advance()
  else
    report("expected_name", S.pos, "expected a field name, found " .. shown(S.pos),
      "write `name: Type` for a field, `function name(self) ... end` for a method of a class, or `end` to close the body")
    name = { kind = "Binding", id = 0, first = nfirst, last = nfirst - 1, name = "" }
  end
  if name.name == "readonly" and is_field_word() and same_line(S.pos) then
    -- The old form of a field no code writes: a field is fixed unless it is declared `mut`.
    report("readonly_field", nfirst, "`readonly` is not in the grammar: a field is fixed unless it is declared `mut`",
      "delete `readonly`: write `" .. S.text .. ": T`")
    if S.text == "mut" and peek_text(1) ~= ":" and peek_text(1) ~= "?" then
      mutable = true
      advance()
    end
    name = { kind = "Binding", id = 0, first = S.pos, last = S.pos, name = S.text }
    advance()
  end
  local omittable = false
  if S.text == "?" then
    omittable = true
    advance()
  end
  local t: Ast.Type
  if expect(":", "after the field name `" .. name.name .. "`", "write the field's type: `" .. name.name .. ": T`") or
      same_line(S.pos) then
    t = parse_annotation()
  else
    t = { kind = "TypeError", id = 0, first = S.pos, last = S.pos - 1 }
  end
  if name.name ~= "" and is_duplicate(seen, name.name, t) then
    report("duplicate_field", nfirst, "the field `" .. name.name .. "` is declared twice",
      if S.decl then "delete one, or give both a function type to declare overloads" else
        "delete one; overloads, which repeat a function-typed field, are declared in a declaration file" end)
  end
  return { kind = "FieldDecl", id = 0, first = first, last = end_of(), name = name, mut = mutable, omittable = omittable, type = t, doc = doc_of(first) }
end

local function parse_method(first: integer, seen: mut {string: boolean}): Ast.Member
  local tables = S.tables
  S.tables = 0
  advance()
  local pathed = false
  if S.kind == "identifier" and (peek_text(1) == ":" or peek_text(1) == ".") then
    pathed = true
    local owner, separator, method = S.text, peek_text(1), peek_text(2)
    report("method_path", S.pos, "a method is named by its own name inside its class: `" .. owner .. separator .. method .. "` names its class",
      "write `function " .. method .. "(self, ...)`: drop `" .. owner .. separator .. "` and write `self` as the first parameter")
    advance()
    advance()
  end
  local name = binding("a method")
  if name.name ~= "" then
    local declares_type = seen[name.name] == true and seen["\0method " .. name.name] ~= true
    if seen[name.name] ~= nil then
      report("duplicate_field", name.first, "the name `" .. name.name .. "` is declared twice in the class",
        if declares_type then
          "delete the field and write its parameter and return types on the method; the receiver is `self`, so a field " ..
            "`function(R, integer)` is `function " .. name.name .. "(self, x: integer)`" else
          "rename or delete one; a method and a field, or two methods, cannot share a name" end)
    end
    seen["\0method " .. name.name] = true
    seen[name.name] = false
  end
  local typeparams: {Ast.TypeParam} = {}
  if S.text == "<" then
    typeparams = Parse.typeparams()
  end
  local open = S.pos
  local params: {Ast.Param} = {}
  local rets: Ast.Rets? = nil
  if expect("(", "to begin the parameters of the method", "write `function name(self, ...)`") then
    params = parse_params()
    close(")", open, "parameter list")
    local p = params[1]
    local p_name = p and p.name
    if not pathed and (p == nil or p_name == nil or p_name.name ~= "self" or p.type ~= nil) then
      local written = "write `function " .. name.name .. "(self" .. (if #params > 0 then ", ..." else "" end) .. ")`"
      local repair: Parser.Repair? = nil
      local typed = p and p.type
      if p ~= nil and p_name ~= nil and p_name.name == "self" then
        if typed ~= nil and not p.optional then
          repair = rewritten(p_name.last + 1, base_of(typed).last, "")
        end
      elseif S.class ~= "" then
        written = written .. "; a function with no receiver, such as one that makes a `" .. S.class ..
          "`, is declared after the class: `function " .. S.class .. "." .. name.name .. "(...)`"
      end
      report("method_needs_self", open, "the first parameter of a method is `self`, written without a type", written, nil, repair)
    end
    if S.text == ":" then
      advance()
      rets = Parse.rets()
      settle()
    end
  end
  local body = parse_body(first, "method `" .. name.name .. "`")
  S.tables = tables
  return { kind = "Method", id = 0, first = first, last = S.pos - 1, name = name, typeparams = typeparams, params = params, rets = rets, body = body, doc = doc_of(first) }
end

local OLD_BODY <const>: {string: boolean} = { record = true, interface = true, enum = true, class = true }

--- The tokens that continue a type, which keep a name such as `record` a type.
local CONTINUES_TYPE <const>: {string: boolean} = { ["."] = true, ["<"] = true, ["|"] = true, ["?"] = true }

local type Decl = Ast.Record | Ast.Interface | Ast.Class | Ast.Enum | Ast.TypeAlias | Ast.Import

--- Returns true if the current token names a field, shown by a following `:` or `?:`.
local function names_a_field(): boolean
  local nxt = peek_text(1)
  return is_field_word() and (nxt == ":" or (nxt == "?" and peek_text(2) == ":"))
end

local STATEMENT_START <const>: {string: boolean} = {
  ["local"] = true, ["global"] = true, ["if"] = true, ["while"] = true, ["for"] = true, ["repeat"] = true,
  ["do"] = true, ["return"] = true, ["break"] = true, ["continue"] = true, ["until"] = true,
  ["else"] = true, ["elseif"] = true,
}

--- Returns true if the current token begins a statement after the declaration body opened at `open` ended without its
--- `end`: either a keyword that no member begins with at the start of a line, or a `function` with a dotted name no
--- deeper than the declaration.
local function begins_statement(open: integer): boolean
  local t = S.text
  if not begins_line(S.pos) or names_a_field() then
    return false
  elseif t == "function" then
    if peek_kind(1) ~= "identifier" or (peek_text(2) ~= "." and peek_text(2) ~= ":") then
      return false
    end
    local at = open
    while at > 1 and (S.yends[at - 1] or S.ys[at - 1]) == S.ys[open] do
      at = at - 1
    end
    return Lexer.x(S.tokens, S.pos) <= Lexer.x(S.tokens, at)
  end
  return STATEMENT_START[t] == true
end

--- Parses one member of a `record`, `interface` or `class` body (`owner`).
local function parse_member(owner: string, seen: mut {string: boolean}): Ast.Member
  local first = S.pos
  local t = S.text
  local nxt_kind, nxt_text = peek_kind(1), peek_text(1)
  if names_a_field() then
    return parse_field(first, seen)
  elseif t == "userdata" then
    advance()
    if not S.decl or owner ~= "record" then
      report("userdata_in_program", first, "`userdata` marks a record of a declaration file")
    end
    return { kind = "Userdata", id = 0, first = first, last = first }
  elseif t == "function" then
    if owner ~= "class" then
      report("method_in_record", first, (if owner == "interface" then "an " else "a " end) .. owner .. " holds fields only and cannot have a method with a body",
        if owner == "record" then "write `class` in place of `record`: a class holds its methods, `function name(self, ...) ... end`" else
          "declare the method as a field: `name: function(self: I, ...): T`" end)
    end
    return parse_method(first, seen)
  elseif S.kind == "identifier" and DECL_WORD[t] == true and nxt_kind == "identifier" then
    if owner == "interface" then
      report("nested_in_interface", first, "an interface holds fields only and cannot declare a `" .. t .. "` inside it",
        "declare the `" .. t .. "` before the interface, and name it in the type of a field")
    end
    return Parse.typedecl(first, nil)
  elseif S.kind == "identifier" and t == "metamethod" and nxt_kind == "identifier" then
    report("metamethod", first, "`metamethod` is not in the grammar",
      "write the field without it: `" .. nxt_text .. ": function(self: T)`, or a method `function " .. nxt_text .. "(self)` of a class")
    advance()
  end
  return parse_field(first, seen)
end

--- Returns true if the current token is a keyword written as a field (such as `end: T` or `if?: T`) in a declaration
--- body. A keyword that would otherwise close the body or begin a statement is a field if `:` or `?` follows it on
--- the same line.
local function keyword_field(): boolean
  return S.kind == "keyword" and (peek_text(1) == ":" or peek_text(1) == "?") and same_line(S.pos + 1)
end

--- Parses the members up to the `end` that closes the declaration opened at `open`, or up to a statement at the start
--- of a line. An unclosed body stops there, and `desc` is reported as not closed.
local function parse_members(owner: string, open: integer, desc: string): {Ast.Member}
  local members: mut {Ast.Member} = {}
  local seen: mut {string: boolean} = {}
  while S.kind ~= "$EOF$" and (keyword_field() or (S.text ~= "end" and not begins_statement(open))) do
    local before = S.pos
    local member: Ast.Member
    if keyword_field() then
      member = parse_field(before, seen)
    else
      member = parse_member(owner, seen)
    end
    if S.pos == before then
      member = skip_junk(before, true)
    end
    members[#members + 1] = member
  end
  close("end", open, desc)
  return members
end

--- Parses the `is` clause of a declaration: one supertype, or several for an interface.
local function parse_supers(owner: string): {Ast.TypeName}, Ast.Type?
  local supers: mut {Ast.TypeName} = {}
  local array: Ast.Type? = nil
  if not is_operator("is", 0) then
    return supers, array
  end
  advance()
  if owner == "record" and S.text == "mut" and peek_text(1) ~= "{" then
    report("mut_needs_collection", S.pos + 1, "`mut` applies to the array part of a record, found " .. shown(S.pos + 1) ..
        " after it", "write `is mut {T}` for an array part the program writes, and name an interface without `mut`")
    advance()
  end
  if owner == "record" and (S.text == "{" or S.text == "mut") then
    -- The array part (`mut` if its elements can be written), followed by the one interface the record implements.
    local first = S.pos
    if S.text == "mut" then
      advance()
      local inner = parse_collection()
      array = { kind = "TypeMut", id = 0, first = first, last = end_of(), inner = inner }
    else
      array = parse_collection()
    end
    if S.text ~= "," then
      return supers, array
    end
    advance()
  end
  while true do
    local first = S.pos
    local path = parse_path()
    local args: {Ast.Type} = {}
    local last = S.pos - 1
    if S.text == "<" then
      local open = S.pos
      advance()
      args = parse_type_list()
      last = close_angle(open)
    end
    supers[#supers + 1] = { kind = "TypeName", id = 0, first = first, last = last, path = path, args = args }
    if S.text == "," and owner == "interface" then
      advance()
    else
      break
    end
  end
  -- Report a `>>` whose first half was used by the last supertype here, instead of reading it as the first member.
  settle()
  if S.text == "," then
    report("several_supers", S.pos, (if owner == "interface" then "an " else "a " end) .. owner .. " implements one interface")
    while S.text == "," do
      advance()
      parse_path()
    end
  end
  return supers, array
end

--- Parses the rest of `enum name: integer` starting from `:`. Each member is `NAME = n`, with `n` an integer literal
--- or its negation.
local function parse_integer_enum(first: integer, at: integer, scope: Ast.Scope?, name: Ast.Binding, desc: string): Decl
  advance()
  if S.text == "integer" and S.kind == "identifier" then
    advance()
  else
    report("expected_token", S.pos, "expected `integer` after `enum " .. name.name .. ":`, found " .. shown(S.pos),
      "write `enum " .. name.name .. ": integer`, or leave out `:` for an enum of strings")
  end
  local values: mut {Ast.EnumValue} = {}
  while S.text ~= "end" and S.kind ~= "$EOF$" and not begins_statement(at) do
    local vfirst = S.pos
    local member = if S.kind == "identifier" then S.text else "NAME" end
    local number: integer? = nil
    if S.kind == "identifier" and peek_text(1) == "=" then
      advance()
      advance()
      local negative = S.text == "-"
      if negative then
        advance()
      end
      if S.kind == "integer" then
        local read = math.tointeger(S.tokens.number[S.pos])
        if read ~= nil then
          -- The least integer is its own negative: `-0x8000000000000000`.
          number = if negative and read ~= math.mininteger then -read else read end
        end
        advance()
      end
    end
    if number ~= nil then
      values[#values + 1] = { kind = "EnumValue", id = 0, first = vfirst, last = S.pos - 1, value = member, number = number, doc = doc_of(vfirst) }
    else
      report("expected_token", S.pos, "expected a member `NAME = n` of the enum `" .. name.name .. "`, found " .. shown(S.pos),
        "write each member as a name, `=` and an integer literal: `" .. member .. " = 0`, and `end` after the last")
      while not (S.kind == "identifier" and peek_text(1) == "=") and S.text ~= "end" and S.kind ~= "$EOF$" and
          not begins_statement(at) do
        advance()
      end
    end
  end
  close("end", at, desc)
  return { kind = "Enum", id = 0, first = first, last = S.pos - 1, scope = scope, name = name, numeric = true, values = values }
end

--- Parses the rest of a `word` (`record`, `interface`, `class` or `enum`) declaration named `name`, starting at token
--- `first` with `word` at token `at`.
local function parse_declaration_body(word: string, first: integer, at: integer, scope: Ast.Scope?,
                                      name: Ast.Binding): Decl
  local desc = "`" .. word .. " " .. name.name .. "`"
  if word == "enum" and S.text == ":" then
    return parse_integer_enum(first, at, scope, name, desc)
  end
  if word == "enum" then
    local values: mut {Ast.EnumValue} = {}
    while S.text ~= "end" and S.kind ~= "$EOF$" and not begins_statement(at) do
      local vfirst = S.pos
      if S.kind == "string" then
        values[#values + 1] = { kind = "EnumValue", id = 0, first = vfirst, last = vfirst, value = S.tokens.value[S.pos] or "", doc = doc_of(vfirst) }
        advance()
      else
        report("expected_token", S.pos, "expected a string of the enum `" .. name.name .. "`, found " .. shown(S.pos),
          "write each value as a string: `\"name\"`, and `end` after the last")
        while S.kind ~= "string" and S.text ~= "end" and S.kind ~= "$EOF$" and not begins_statement(at) do
          advance()
        end
      end
    end
    close("end", at, desc)
    return { kind = "Enum", id = 0, first = first, last = S.pos - 1, scope = scope, name = name, values = values }
  end
  local typeparams: {Ast.TypeParam} = {}
  if S.text == "<" then
    typeparams = Parse.typeparams()
  end
  local supers, array = parse_supers(word)
  local class = S.class
  S.class = if word == "class" and scope ~= nil then name.name else "" end
  local members = parse_members(word, at, desc)
  S.class = class
  if word == "record" then
    return { kind = "Record", id = 0, first = first, last = S.pos - 1, scope = scope, name = name, typeparams = typeparams, supers = supers, array = array, members = members }
  elseif word == "interface" then
    return { kind = "Interface", id = 0, first = first, last = S.pos - 1, scope = scope, name = name, typeparams = typeparams, supers = supers, members = members }
  end
  return { kind = "Class", id = 0, first = first, last = S.pos - 1, scope = scope, name = name, typeparams = typeparams, supers = supers, members = members }
end

function Parse.typedecl(first: integer, scope: Ast.Scope?): Decl
  local word = S.text
  local at = S.pos
  advance()
  if S.text == "mut" then
    report("reserved_word", S.pos, "`mut` begins a type (`mut {T}`) and cannot name one", "use another name for the type")
  end
  local name = binding("a type")
  name.doc = doc_of(first)
  if word == "record" or word == "interface" or word == "class" or word == "enum" then
    return parse_declaration_body(word, first, at, scope, name)
  end
  local typeparams: {Ast.TypeParam} = {}
  if S.text == "<" then
    typeparams = Parse.typeparams()
  end
  local declared_to = S.pos - 1
  expect("=", "after the name of the type `" .. name.name .. "`", "write `type " .. name.name .. " = T`")
  if S.kind == "identifier" and OLD_BODY[S.text] == true and CONTINUES_TYPE[peek_text(1)] ~= true then
    local body_word = S.text
    report("old_type_declaration", S.pos, "`type " .. name.name .. " = " .. body_word .. "` is not in the grammar: " ..
        (if body_word == "enum" then "an " else "a " end) .. body_word .. " is declared with its own word",
      "write `" .. (if scope ~= nil then scope .. " " else "" end) .. body_word .. " " .. name.name .. " ... end`", nil,
      rewritten(at, S.pos, body_word .. " " .. source_text(at + 1, declared_to, 0)))
    local body_at = S.pos
    advance()
    return parse_declaration_body(body_word, first, body_at, scope, name)
  end
  if S.text == "require" and peek_text(1) == "(" then
    advance()
    local open = S.pos
    advance()
    local module = ""
    if S.kind == "string" then
      module = S.tokens.value[S.pos] or ""
      advance()
    else
      report("expected_token", S.pos, "expected the module name as a string, found " .. shown(S.pos),
        "write the module's name: `require(\"cosmic.fs\")`")
    end
    close(")", open, "call")
    local node: Ast.Import = { kind = "Import", id = 0, first = first, last = S.pos - 1, scope = scope, name = name, module = module }
    S.requires[#S.requires + 1] = { module = module, node = 0 }
    S.require_nodes[#S.require_nodes + 1] = node
    return node
  end
  local t = parse_annotation()
  return { kind = "Alias", id = 0, first = first, last = end_of(), scope = scope, name = name, typeparams = typeparams, type = t }
end

-- statements

local PLAIN_LOOP <const>: Loop = { repeat_loop = false, depth = 0, continue_at = 0, after = {}, after_at = 0 }

--- Records the names declared by the statement at token `at` at the level of a `repeat` body after a `continue`. Lua
--- cannot jump into a local's scope because the `until` is inside it.
local function declared(names: {string}, at: integer)
  -- A redeclared name is not the constant that `local schema` recorded for it.
  local consts = S.consts[S.depth]
  if consts ~= nil then
    for _, n in ipairs(names) do
      consts[n] = nil
    end
  end
  local top = S.loops[#S.loops]
  if top ~= nil and top.repeat_loop and top.continue_at > 0 and #S.loops > S.loop_base and S.depth == top.depth then
    if top.after_at == 0 then
      top.after_at = at
    end
    for _, n in ipairs(names) do
      top.after[#top.after + 1] = n
    end
  end
end

local function parse_local_binding(what: string): Ast.Binding
  local b = binding(what)
  if S.text == "<" and peek_kind(1) == "identifier" and peek_text(2) == ">" then
    local attr = peek_text(1)
    if attr == "const" or attr == "close" then
      b.attr = attr
    else
      report("bad_attribute", S.pos + 1, "`<" .. attr .. ">` is not an attribute of a local")
    end
    advance()
    advance()
    advance()
    b.last = S.pos - 1
  end
  return b
end

--- Placeholder in the folded DDL of a `local schema` for another schema's DDL, filled in by declarations. Uses a NUL
--- byte, which no DDL holds ([`Sqlite.schema`] refuses it).
local SCHEMA_MARK <const> = "\0"

--- Returns true if `e` can name a schema: a plain name, or a field of a name (`module.Schema`).
local function schema_reference(e: Ast.Exp): boolean
  return (e.kind == "Name") or ((e.kind == "Field") and (e.object.kind == "Name"))
end

--- Returns the text of `e` if it is constant: a string literal, a `<const>` local of the current block given constant
--- text, or `..` and parentheses combining them. Returns nil otherwise, including for a local from an enclosing
--- block, which the parser cannot tell apart from a shadowing parameter or loop variable. When `marks` is true, a
--- schema's `ddl` returns `SCHEMA_MARK`.
local function constant_text(e: Ast.Exp, marks: boolean): string?
  if (e.kind == "String") then
    -- A NUL would read as the mark of a schema's `ddl`; no DDL holds one.
    return if marks and e.value:find(SCHEMA_MARK, 1, true) ~= nil then nil else e.value end
  elseif (e.kind == "Paren") then
    return constant_text(e.inner, marks)
  elseif (e.kind == "Name") then
    local consts = S.consts[S.depth]
    local text = if consts ~= nil then consts[e.text] else nil end
    return if marks and text ~= nil and text:find(SCHEMA_MARK, 1, true) ~= nil then nil else text end
  elseif marks and (e.kind == "Field") and e.name == "ddl" and schema_reference(e.object) then
    -- The DDL of another schema, `Other.ddl` or `module.Other.ddl`: the declarations read it, in place of the mark.
    return SCHEMA_MARK
  elseif (e.kind == "Binary") and e.op == ".." then
    local left = constant_text(e.left, marks)
    local right = if left ~= nil then constant_text(e.right, marks) else nil end
    return if left ~= nil and right ~= nil then left .. right else nil end
  end
  return nil
end

--- Parses `local schema Name [[DDL]]`: a class for handles holding the DDL's tables, and the value `{ ddl = DDL }`, a
--- [`Sqlite.Schema`] of [`cosmic.sqlite`] read on its first open.
local function parse_schema(first: integer): Ast.Class
  advance()
  local name = binding("a schema")
  name.doc = doc_of(first)
  declared({ name.name }, first)
  local ddl = ""
  local value: Ast.Exp? = nil
  if S.text == "=" then
    advance()
    local at = S.pos
    local errors = #S.errors
    local given = Parse.expression()
    value = given
    local text = constant_text(given, true)
    -- An expression the parser refused is reported once, as what it is.
    if text == nil and #S.errors == errors then
      report("schema_not_constant", at, "the DDL of the schema `" .. name.name .. "` is not constant text, which the checker " ..
          "reads where it is written")
    end
    ddl = text or ""
  else
    ddl = S.tokens.value[S.pos] or ""
    advance()
  end
  local node: Ast.Class = {
    kind = "Class", id = 0, first = first, last = S.pos - 1, scope = "local", name = name, typeparams = {}, supers = {},
    members = {}, schema = ddl, schema_value = value,
  }
  S.requires[#S.requires + 1] = { module = "cosmic.sqlite", node = 0 }
  S.require_nodes[#S.require_nodes + 1] = node
  return node
end

--- Parses the remaining names of a `local` that types each name inline (`local a: A, b: B`), like a parameter list.
--- Appends them to `bindings` (whose types begin at token `from` and start with `types`), reports the error once, and
--- returns all types. The suggested fix shows the rewritten declaration, or a general form if a name lacks a type or
--- a type produced an error (more than `errors` reported).
local function parse_typed_names(first: integer, from: integer, bindings: mut {Ast.Binding}, types: {Ast.Type},
                                 errors: integer): {Ast.Type}
  local comma = S.pos
  local all: mut {Ast.Type} = {}
  local names: mut {string} = {}
  for _, t in ipairs(types) do
    all[#all + 1] = t
  end
  for _, b in ipairs(bindings) do
    names[#names + 1] = source_text(b.first, b.last, 0)
  end
  local written: mut {string} = { source_text(from, comma - 1, 0) }
  while S.text == "," do
    advance()
    local each = parse_local_binding("a local")
    bindings[#bindings + 1] = each
    names[#names + 1] = source_text(each.first, each.last, 0)
    if S.text == ":" then
      advance()
      local at = S.pos
      all[#all + 1] = parse_annotation()
      written[#written + 1] = source_text(at, S.pos - 1, 0)
    end
  end
  -- A type after a function type would read as another return value of that function.
  local joined = table.concat(written, ", ")
  local ambiguous = table.concat(written, ", ", 1, #written - 1):find("function", 1, true) ~= nil
  local word = S.texts[first] or "local"
  report("unexpected_token", comma, "unexpected `,` after the type of `" .. (names[1] or "a local") ..
      "`: the types of the names of one `" .. word .. "` follow all the names",
    if #S.errors == errors and #all == #names and not ambiguous then "write `" .. word .. " " .. table.concat(names, ", ") .. ": " ..
        joined .. "`" else "write a type for each name, after the last name: `" .. word .. " a, b: A, B`" end)
  return all
end

local function parse_local(): Ast.Stat
  local first = S.pos
  local scope: Ast.Scope = if S.text == "global" then "global" else "local" end
  advance()
  if scope == "global" and not S.decl then
    report("global_in_program", first, "`global` declares a global, which a program may not", nil, nil,
      { offset = Lexer.offset(S.tokens, first), length = #"global", text = "local " })
  end
  -- A program's `global function` is read as the `local function` its error says to write.
  if S.text == "function" and (scope == "local" or not S.decl) then
    local ffirst = S.pos
    advance()
    local name = binding("a function")
    name.doc = doc_of(first)
    declared({ name.name }, first)
    local typeparams: {Ast.TypeParam} = {}
    if S.text == "<" then
      typeparams = Parse.typeparams()
    end
    local fn = Parse.fn(ffirst, "function `" .. name.name .. "`")
    return { kind = "LocalFunction", id = 0, first = first, last = S.pos - 1, name = name, typeparams = typeparams, fn = fn }
  elseif S.text == "schema" and scope == "local" and peek_kind(1) == "identifier" and
      (peek_kind(2) == "string" or peek_text(2) == "=") and same_line(S.pos + 1) and same_line(S.pos + 2) then
    return parse_schema(first)
  elseif S.kind == "identifier" and DECL_WORD[S.text] == true and peek_kind(1) == "identifier" then
    local decl = Parse.typedecl(first, scope)
    -- A class, a record and an import are values in the Lua written for them.
    if (decl.kind == "Class") or (decl.kind == "Record") or (decl.kind == "Import") then
      declared({ decl.name.name }, first)
    end
    -- Whatever it declares, the name is no constant a `local schema` reads: an enum of integers is a table too.
    local consts = S.consts[S.depth]
    if consts ~= nil then
      consts[decl.name.name] = nil
    end
    return decl
  end
  local head_binding = parse_local_binding("a local")
  local bindings: mut {Ast.Binding} = { head_binding }
  local closing = head_binding.attr == "close"
  while S.text == "," do
    advance()
    local at = S.pos
    local each = parse_local_binding("a local")
    if each.attr == "close" then
      if closing then
        report("close_repeated", at, "`" .. each.name .. "` is a second `<close>` local of one declaration, which Lua 5.4 refuses")
      end
      closing = true
    end
    bindings[#bindings + 1] = each
  end
  head_binding.doc = doc_of(first)
  local types: {Ast.Type} = {}
  if S.text == ":" then
    advance()
    local from, errors = S.pos, #S.errors
    types = parse_type_list()
    settle()
    if S.text == "," and #types == #bindings and starts_parameter() and peek_text(1) ~= "..." then
      types = parse_typed_names(first, from, bindings, types, errors)
    end
  end
  local values: {Ast.Exp} = {}
  if S.text == "=" then
    advance()
    values = parse_explist()
  end
  local names: mut {string} = {}
  for i, b in ipairs(bindings) do
    names[i] = b.name
  end
  declared(names, first)
  local consts = S.consts[S.depth]
  if consts ~= nil then
    -- Record a local that a `local schema` in this block may read: a single `<const>` given constant text.
    local only, given = bindings[1], values[1]
    if #bindings == 1 and #values == 1 and only ~= nil and only.attr == "const" and given ~= nil then
      local text = constant_text(given, false)
      if text ~= nil then
        consts[only.name] = text
      end
    end
  end
  return { kind = "Local", id = 0, first = first, last = S.pos - 1, scope = scope, bindings = bindings, types = types, values = values }
end

--- Parses `function R.m(...)`; refuses the colon form, a global and a longer path.
local function parse_function_statement(): Ast.Stat
  local first = S.pos
  advance()
  local path: mut {Ast.Name} = {}
  local colon = false
  while true do
    local nfirst = S.pos
    local text = S.text
    if S.kind == "identifier" or (#path > 0 and is_field_word()) then
      advance()
      path[#path + 1] = { kind = "Name", id = 0, first = nfirst, last = nfirst, text = text }
    else
      report("expected_name", nfirst, "expected a name after `function`, found " .. shown(S.pos),
        "write `local function name(...)`, or `function Type.name(...)` for a function of a declared type")
      break
    end
    if S.text == "." then
      advance()
    elseif S.text == ":" then
      colon = true
      advance()
    else
      break
    end
  end
  local joined = (path[1] and path[1].text) or ""
  if colon then
    local method = (path[#path] and path[#path].text) or "m"
    local fix = "declare it inside its class as `function " .. method .. "(self, ...)`"
    if LUA_WORD[method] == true then
      fix = "declare it inside its class under a name that is not a keyword, as `function name(self, ...)`"
    end
    report("method_in_record", first, "`" .. quoted_text(first, S.pos - 1) .. "` is not in the grammar: a method is declared in its class",
      fix)
  elseif #path == 1 then
    report("bare_function", first, "`function " .. joined .. "(...)` declares a global",
      "write `local function " .. joined .. "(...)`, or `" .. joined .. " = function(...)` where a local " ..
        "`" .. joined .. "` is declared above; a module shares a function by returning it for " ..
        "others to `require`")
  elseif #path > 2 then
    local parts: mut {string} = {}
    for i, n in ipairs(path) do
      parts[i] = n.text
    end
    report("function_path", first, "`function " .. table.concat(parts, ".") .. "` has more than one dot",
      "assign the function to the field: `" .. table.concat(parts, ".") .. " = function(...) ... end`")
  end
  local typeparams: {Ast.TypeParam} = {}
  if S.text == "<" then
    typeparams = Parse.typeparams()
  end
  local fn = Parse.fn(first, "`function`")
  return { kind = "Function", id = 0, first = first, last = S.pos - 1, path = path, typeparams = typeparams, fn = fn, doc = doc_of(first) }
end

--- Runs `body` as the body of a loop.
local function parse_loop_body(loop: Loop): Ast.Block
  S.loops[#S.loops + 1] = loop
  local body = Parse.block(0)
  S.loops[#S.loops] = nil
  return body
end

local function parse_while(): Ast.Stat
  local first = S.pos
  advance()
  local cond = Parse.expression()
  expect("do", "after the condition of a `while`", "write `while cond do ... end`")
  local body = parse_loop_body(PLAIN_LOOP)
  close_block(body, "end", first, "`while`")
  return { kind = "While", id = 0, first = first, last = S.pos - 1, cond = cond, body = body }
end

--- Returns the names `fn` binds itself: its parameters, locals and loop variables, excluding those of nested
--- functions.
local function binds(fn: Ast.Fn): {string: boolean}
  local names: mut {string: boolean} = {}
  for _, p in ipairs(fn.params) do
    local name = p.name
    if name ~= nil then
      names[name.name] = true
    end
  end
  Ast.walk(fn.body, function(node: Ast.Node): boolean
    if (node.kind == "Local") then
      for _, b in ipairs(node.bindings) do
        names[b.name] = true
      end
    elseif (node.kind == "LocalFunction") then
      names[node.name.name] = true
    elseif (node.kind == "ForNum") then
      names[node.var.name] = true
    elseif (node.kind == "ForIn") then
      for _, b in ipairs(node.vars) do
        names[b.name] = true
      end
    end
    return node.kind ~= "Fn"
  end)
  return names
end

--- Returns the first use in `tree` of a name in `names`, or nil. A nested function that binds the name as a parameter
--- or local shadows it.
local function find_read(tree: Ast.Node, names: {string: boolean}): Ast.Name?
  local found: mut {Ast.Name} = {}
  local stack: mut {Ast.Node} = { tree }
  local masks: mut {{string: boolean}} = { {} }
  while #stack > 0 do
    local node = assert(table.remove(stack))
    local mask = assert(table.remove(masks))
    if (node.kind == "Name") then
      local best = found[1]
      if names[node.text] == true and mask[node.text] ~= true and (best == nil or node.first < best.first) then
        found[1] = node
      end
    else
      local inner = mask
      if (node.kind == "Fn") then
        local bound: mut {string: boolean} = {}
        for k in pairs(mask) do
          bound[k] = true
        end
        for k in pairs(binds(node)) do
          bound[k] = true
        end
        inner = bound
      end
      Ast.children(node, function(child: Ast.Node)
        stack[#stack + 1] = child
        masks[#masks + 1] = inner
      end)
    end
  end
  return found[1]
end

local function parse_repeat(): Ast.Stat
  local first = S.pos
  advance()
  local loop: Loop = { repeat_loop = true, depth = S.depth + 1, continue_at = 0, after = {}, after_at = 0 }
  local body = parse_loop_body(loop)
  close_block(body, "until", first, "`repeat`")
  local cond = Parse.expression()
  if loop.after_at > 0 then
    local names: mut {string: boolean} = {}
    for _, n in ipairs(loop.after) do
      names[n] = true
    end
    local name = loop.after[1] or ""
    local continue_line = line_of(loop.continue_at)
    local fix = "wrap the code from `local " .. name .. "` to the end of the body in `do ... end`, so the local ends before `until`"
    local read = find_read(cond, names)
    if read ~= nil then
      name = read.text
      fix = "`until` reads `" .. name .. "`: declare it before the `repeat`, or before the `continue` on line " .. continue_line
    end
    report("continue_skips_local", loop.after_at, "`" .. name .. "` is declared after the `continue` on line " .. continue_line ..
        ", and Lua cannot jump into the scope of a local of a `repeat` body, which the `until` is inside", fix, loop.continue_at)
  end
  return { kind = "Repeat", id = 0, first = first, last = S.pos - 1, body = body, cond = cond }
end

local function parse_if(): Ast.Stat
  local first = S.pos
  advance()
  local arms: mut {Ast.Arm} = {}
  local arm: Ast.Arm
  local else_body: Ast.Block? = nil
  while true do
    local afirst = S.pos
    local cond = Parse.expression()
    expect("then", "after the condition of an `if`", "write `if cond then ... end`")
    local body = Parse.block(0)
    arm = { kind = "Arm", id = 0, first = afirst, last = body.last, cond = cond, body = body }
    arms[#arms + 1] = arm
    if S.text == "elseif" then
      advance()
    else
      break
    end
  end
  if S.text == "else" then
    advance()
    else_body = Parse.block(0)
  end
  local last_body = else_body or arm.body
  close_block(last_body, "end", first, "`if`")
  if else_body == nil then
    arm.last = last_body.last
  end
  return { kind = "If", id = 0, first = first, last = S.pos - 1, arms = arms, else_body = else_body }
end

local function parse_for(): Ast.Stat
  local first = S.pos
  advance()
  local name = binding("a loop variable")
  if S.text == "=" then
    advance()
    local from = Parse.expression()
    expect(",", "between the bounds of a numeric `for`", "write `for i = from, to do`")
    local to = Parse.expression()
    local step: Ast.Exp? = nil
    if S.text == "," then
      advance()
      step = Parse.expression()
    end
    expect("do", "after the bounds of a `for`", "write `for i = from, to do ... end`")
    local body = parse_loop_body(PLAIN_LOOP)
    close_block(body, "end", first, "`for`")
    return { kind = "ForNum", id = 0, first = first, last = S.pos - 1, var = name, from = from, to = to, step = step, body = body }
  end
  local vars: mut {Ast.Binding} = { name }
  while S.text == "," do
    advance()
    vars[#vars + 1] = binding("a loop variable")
  end
  expect("in", "after the variables of a `for`", "write `for k, v in pairs(t) do ... end`, or `for i = 1, n do ... end` to count")
  local iterators = parse_explist()
  expect("do", "after the iterator of a `for`", "write `for k, v in pairs(t) do ... end`")
  local body = parse_loop_body(PLAIN_LOOP)
  close_block(body, "end", first, "`for`")
  return { kind = "ForIn", id = 0, first = first, last = S.pos - 1, vars = vars, iterators = iterators, body = body }
end

local function parse_return(): Ast.Stat
  local first = S.pos
  advance()
  local values: {Ast.Exp} = {}
  -- `return;` returns nothing, as in Lua: the `;` ends the statement.
  if TERMINATOR[S.text] ~= true and S.kind ~= ";" then
    values = parse_explist()
  end
  return { kind = "Return", id = 0, first = first, last = S.pos - 1, values = values }
end

local function parse_do(): Ast.Stat
  local first = S.pos
  advance()
  local body = Parse.block(0)
  close_block(body, "end", first, "`do`")
  return { kind = "Do", id = 0, first = first, last = S.pos - 1, body = body }
end

local function parse_break(): Ast.Stat
  local first = S.pos
  advance()
  if #S.loops <= S.loop_base then
    report("break_outside_loop", first, "`break` is outside a loop")
  end
  return { kind = "Break", id = 0, first = first, last = first }
end

local function parse_continue(): Ast.Stat
  local first = S.pos
  advance()
  local top = S.loops[#S.loops]
  if #S.loops <= S.loop_base or top == nil then
    report("continue_outside_loop", first, "`continue` is outside a loop")
  elseif top.repeat_loop and top.continue_at == 0 then
    top.continue_at = first
  end
  return { kind = "Continue", id = 0, first = first, last = first }
end

local function parse_goto(): Ast.Stat
  local first = S.pos
  advance()
  local label: string? = nil
  if is_field_word() and S.ys[S.pos] == S.ys[first] then
    label = S.text
  end
  report("label_or_goto", first, "`goto" .. (if label ~= nil then " " .. label else "" end) .. "` is not in the grammar",
    if label == "continue" then "write `continue" .. "`" else
      "write `continue` to skip the rest of a pass of the loop around it; restructure any other jump with an `if` around the code to skip, or move the code into a function and `return` from it" end)
  return skip_junk(first, false)
end

--- Returns true if an operator continues the expression just read.
local function goes_on(): boolean
  return BINARY[S.text] ~= nil or at_unequal() or is_operator("is", 0) or is_operator("as", 0)
end

--- Returns a `return` statement for the chunk's last expression if `e`, read from token `first`, reaches the end of
--- the chunk. Its value is the chunk's value, as `return e` would give. This applies only to the main chunk's last
--- statement. Returns `nil` for any other expression, which is not a statement.
local function final_value(first: integer, e: Ast.Exp): Ast.Stat?
  if S.depth ~= 1 or S.decl then
    return nil
  end
  local whole = if goes_on() then subexpression(0, e) else e end
  while S.kind == ";" do
    advance()
  end
  if S.kind ~= "$EOF$" then
    return nil
  end
  return { kind = "Return", id = 0, first = first, last = S.pos - 1, values = { whole } }
end

--- The operators other languages join to a `=`: `a += 1`.
local COMPOUND <const>: {string: boolean} = {
  ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true, ["%"] = true, ["^"] = true, [".."] = true,
  ["|"] = true, ["&"] = true, ["<<"] = true, [">>"] = true,
}

--- Parses `target += value` starting at the operator. Refuses it with a fix showing the equivalent assignment, and
--- returns it as an assignment.
local function compound_assignment(first: integer, target: Ast.Exp): Ast.Stat
  local op = S.text
  local at = S.pos
  local named = quoted_text(first, at - 1)
  advance()
  advance()
  local reported = #S.errors
  local values = parse_explist()
  local fix = "write the whole assignment, as `a = a " .. op .. " b`"
  -- A target with a call or parentheses in it cannot be written twice as it is.
  local bare = named:gsub("%[[\"'][^\"']*[\"']%]", "")
  if bare:find("[({\"']") == nil and #values == 1 and #S.errors == reported then
    local value = quoted_text(at + 2, S.pos - 1)
    -- An operator in the value may bind looser than this one.
    if S.pos - 1 > at + 2 then value = "(" .. value .. ")" end
    fix = "write `" .. named .. " = " .. named .. " " .. op .. " " .. value .. "`"
  end
  report("not_a_statement", at, "the language has no `" .. op .. "=`", fix)
  return { kind = "Assign", id = 0, first = first, last = S.pos - 1, targets = { target }, values = values }
end

--- Parses a call or an assignment, which begins with a name or a parenthesis.
local function parse_expression_statement(): Ast.Stat
  local first = S.pos
  local e = Parse.prefix()
  if S.text == "=" or S.text == "," then
    local targets: mut {Ast.Exp} = { e }
    while S.text == "," do
      advance()
      targets[#targets + 1] = Parse.prefix()
    end
    for _, target in ipairs(targets) do
      local b = base_of(target)
      if target.kind ~= "Name" and target.kind ~= "Field" and target.kind ~= "Index" and target.kind ~= "Error" then
        report("bad_target", b.first, "`" .. quoted_text(b.first, b.last) .. "` cannot be assigned to")
      end
    end
    expect("=", "in an assignment", "write `target = value`")
    local values = parse_explist()
    return { kind = "Assign", id = 0, first = first, last = S.pos - 1, targets = targets, values = values }
  end
  if (e.kind == "Call" or e.kind == "MethodCall") and S.depth == 1 and not S.decl and goes_on() then
    -- A call followed by an operator is an expression, so it may be the chunk's last.
    local final = final_value(first, e)
    if final ~= nil then
      return final
    end
    -- Not the last expression: the operator and its right side are read, so the whole expression is not a statement.
    report("not_a_statement", first, "`" .. quoted_text(first, S.pos - 1) .. "` is not a statement: a statement is a call or an assignment",
      "call it, assign it (`local x = ...`), or delete it; a comparison alone does nothing")
    return skip_junk(first, false)
  end
  if (e.kind == "Call") then
    return { kind = "CallStat", id = 0, first = first, last = S.pos - 1, call = e }
  elseif (e.kind == "MethodCall") then
    return { kind = "CallStat", id = 0, first = first, last = S.pos - 1, call = e }
  elseif (e.kind == "Error") then
    return e
  end
  if COMPOUND[S.text] == true and peek_text(1) == "=" then
    return compound_assignment(first, e)
  end
  local final = final_value(first, e)
  if final ~= nil then
    return final
  end
  local b = base_of(e)
  report("not_a_statement", first, "`" .. quoted_text(b.first, b.last) .. "` is not a statement: a statement is a call or an assignment",
    "call it, assign it (`local x = ...`), or delete it; a comparison alone does nothing")
  return skip_junk(first, false)
end

--- The production of each statement that a keyword begins, filled where the last of them is written.
local STATEMENT <const>: mut {string: function(): Ast.Stat} = {}

--- The kinds of statement a declaration file holds besides a `local`, a `global` and a `return`.
local DECLARATIONS <const>: {string: boolean} = {
  Record = true, Interface = true, Class = true, Enum = true, Alias = true, Import = true, Do = true, Error = true,
}

--- Returns true if `stat` is `local x = require("m")`.
local function is_require_local(stat: Ast.Local): boolean
  local value = stat.values[1]
  if #stat.bindings ~= 1 or #stat.values ~= 1 or #stat.types > 0 or value == nil or not ((value.kind == "Call")) then
    return false
  end
  local callee, literal = value.callee, value.args[1]
  return (callee.kind == "Name") and callee.text == "require" and #value.args == 1 and literal ~= nil and (literal.kind == "String")
end

--- Returns why `stat` is not allowed in a declaration file, or "" if it is allowed. `top` is true when `stat` is at
--- the top level of the chunk. A declaration file allows type declarations, `local x = require("m")`, `global`
--- declarations, `do` blocks of those and one `return Name`.
local function declaration_problem(stat: Ast.Stat, top: boolean): string
  if DECLARATIONS[stat.kind] == true then
    return ""
  elseif (stat.kind == "Local") then
    if stat.scope == "global" or is_require_local(stat) then
      return ""
    end
    return "a `local` of a declaration file is `local x = require(\"m\")`"
  elseif (stat.kind == "Return") then
    local value = stat.values[1]
    if top and #stat.values == 1 and value ~= nil and (value.kind == "Name") then
      return ""
    end
    return "a declaration file ends in one `return Name`, outside any block"
  end
  return "a declaration file holds declarations, not " .. (if stat.kind == "CallStat" then "calls" else "this statement" end)
end

local LITERAL_KIND <const>: {string: boolean} = { string = true, integer = true, number = true }
local LITERAL_TEXT <const>: {string: boolean} = { ["nil"] = true, ["true"] = true, ["false"] = true, ["{"] = true, ["..."] = true }

--- Returns true if `continue` at the current token is used as a name: assigned to, indexed or called.
local function named_as_a_variable(): boolean
  local nxt = peek_text(1)
  return S.text == "continue" and (nxt == "=" or nxt == "," or nxt == "." or nxt == ":" or nxt == "[" or
    (nxt == "(" and S.ys[S.pos + 1] == S.ys[S.pos]))
end

--- Returns true if the current token begins `match v do | ...`, a statement from an older grammar. No statement
--- begins with `|`, so a program using `match` as a name cannot have `do` followed by `|`.
local function at_match(): boolean
  if S.text ~= "match" then
    return false
  end
  local i, open = S.pos + 1, 0
  while S.kinds[i] ~= nil and S.kinds[i] ~= "$EOF$" and (open > 0 or same_line(i)) do
    local t = S.texts[i]
    if t == "(" or t == "{" or t == "[" then
      open = open + 1
    elseif t == ")" or t == "}" or t == "]" then
      open = open - 1
    elseif t == "do" and open == 0 then
      return S.texts[i + 1] == "|"
    end
    i = i + 1
  end
  return false
end

--- Refuses the `match` at the current token and skips to the `end` that begins a line at its column, or to the end of
--- the source if none does.
local function refuse_match(): Ast.Stat
  local first = S.pos
  report("match_statement", first, "`match` is not in the grammar")
  local column = Lexer.x(S.tokens, first)
  while S.kind ~= "$EOF$" and not (S.text == "end" and begins_line(S.pos) and Lexer.x(S.tokens, S.pos) == column) do
    advance()
  end
  advance()
  return error_node(first)
end

local function unexpected_fix(text: string): string
  if text == "end" or text == "else" or text == "elseif" or text == "until" then
    return "delete the `" .. text .. "`, or add what it ends: an `if`, `while`, `for`, `repeat`, `function` or `do`"
  end
  return "a statement is a call, an assignment, a `local` or one of `if`, `while`, `for`, `repeat`, `do`, `return`, `break`, `continue`; delete this or begin the statement with one"
end

function Parse.statement(): Ast.Stat
  local handler = STATEMENT[S.text]
  local stat: Ast.Stat
  local first = S.pos
  if at_match() then
    return refuse_match()
  elseif handler ~= nil and not named_as_a_variable() then
    stat = handler()
  elseif S.kind == "identifier" and DECL_WORD[S.text] == true and peek_kind(1) == "identifier" then
    report("bare_declaration", first, "`" .. S.text .. " " .. peek_text(1) .. "` declares a type with no scope",
      "write `local " .. S.text .. " " .. peek_text(1) .. "`; a module shares a type by returning it for others to `require`")
    stat = Parse.typedecl(first, nil)
  elseif S.kind == "identifier" or S.text == "(" then
    stat = parse_expression_statement()
  elseif at_unequal() then
    return skip_junk(first, false)
  elseif S.kind == "$ERR$" then
    advance()
    return error_node(first)
  elseif (LITERAL_KIND[S.kind] == true or LITERAL_TEXT[S.text] == true) and SUFFIX[peek_text(1)] == true then
    stat = parse_expression_statement()
  else
    local fix = unexpected_fix(S.text)
    report("unexpected_token", first, "unexpected " .. shown(S.pos) .. " where a statement begins", fix)
    return skip_junk(first, true)
  end
  if S.decl then
    local problem = declaration_problem(stat, S.depth == 1)
    if problem ~= "" then
      report("statement_in_declaration", first, problem)
    end
  end
  return stat
end

--- Parses the statements of a block up to a terminating token. `mode` is 0 for a block ended by `end`, `else`,
--- `elseif` or `until`, and 2 for the chunk, which ends only at end of file.
function Parse.block(mode: integer): Ast.Block
  local first = S.pos
  local stats: mut {Ast.Stat} = {}
  if S.nesting >= MAX_NESTING then
    report("too_deep", first, "more than " .. tostring(MAX_NESTING) .. " levels of nesting")
    S.muted = true
    if TERMINATOR[S.text] ~= true then
      stats[1] = skip_to_terminator(first)
    end
    return { kind = "Block", id = 0, first = first, last = S.pos, stats = stats, close = S.pos }
  end
  S.nesting = S.nesting + 1
  S.depth = S.depth + 1
  S.consts[S.depth] = {}
  local returned = 0
  while true do
    -- A statement may end in `;`, as in Lua: it is not a statement, and `cosmic fix` deletes it.
    while S.kind == ";" do
      advance()
    end
    if S.muted and S.depth == 1 then
      -- Skip the rest of the construct that was too deep, then report errors again from the next statement on.
      S.muted = false
      local at = S.pos
      while S.kind ~= "$EOF$" and (SYNC[S.text] ~= true or CLOSES[S.text] == true) do
        if (S.kind == "identifier" or S.text == "(") and begins_line(S.pos) then
          break
        end
        advance()
      end
      if S.pos > at then
        table.insert(stats, error_node(at))
      end
    end
    local t = S.text
    if mode == 2 then
      if S.kind == "$EOF$" then break end
    elseif TERMINATOR[t] == true then
      break
    end
    local before = S.pos
    if returned > 0 then
      report("statement_after_return", before, "a statement follows the `return` on line " .. line_of(returned) .. ": a `return` ends its block",
        nil, returned)
      returned = 0
    end
    local stat = Parse.statement()
    if S.pos == before then
      stat = skip_junk(before, true)
    elseif t == "return" then
      returned = before
    end
    stats[#stats + 1] = stat
  end
  S.depth = S.depth - 1
  S.nesting = S.nesting - 1
  return { kind = "Block", id = 0, first = first, last = S.pos, stats = stats, close = S.pos }
end

for word, production in pairs({
    ["local"] = parse_local, ["global"] = parse_local, ["function"] = parse_function_statement,
    ["while"] = parse_while, ["repeat"] = parse_repeat, ["if"] = parse_if, ["for"] = parse_for,
    ["return"] = parse_return, ["do"] = parse_do, ["break"] = parse_break,
    ["continue"] = parse_continue, ["goto"] = parse_goto,
}) do
  STATEMENT[word] = production
end

--- Returns the number of opening square brackets minus closing square brackets in `text`.
local function open_brackets(text: string): integer
  local _, opened = text:gsub("%[", "")
  local _, closed = text:gsub("%]", "")
  return opened - closed
end

--- Returns the `=` signs of the long closing bracket that the `]` token at `i` begins (`]]` or `]=]`), or nil if it
--- does not begin one.
local function closes_long(tokens: Lexer.Tokens, i: integer): string?
  local signs = 0
  for j = i + 1, Lexer.count(tokens) - 1 do
    local token = Lexer.text(tokens, j)
    -- A space or a comment between them ends it.
    if Lexer.offset(tokens, j) ~= Lexer.offset(tokens, i) + 1 + signs then return nil end
    if token == "]" then return ("="):rep(signs) end
    if token:find("^=+$") == nil then return nil end
    signs = signs + #token
  end
  return nil
end

--- Returns the shortest string of `=` signs longer than `equals` whose closing bracket does not appear in `text`.
local function longer_than(equals: string, text: string): string
  local more = equals .. "="
  while text:find("]" .. more .. "]", 1, true) ~= nil do
    more = more .. "="
  end
  return more
end

--- Returns an error if a long string ended early at a closing bracket inside its intended text, or nil if none did.
--- `errors` are the parse errors of `tokens` in source order. When a long string ends early, what follows it is read
--- as code and each error in it says nothing of the cause. Such a string contains an unclosed opening bracket, and a
--- matching closing bracket that closes nothing appears after the string, past the first of those errors.
local function ended_early(tokens: Lexer.Tokens, name: string, errors: {Parser.Error}): Parser.Error?
  local latest = errors[#errors]
  if latest == nil then return nil end
  -- Strings that may have ended early and have not met a closing bracket, grouped by their `=` signs, and open `[`
  -- tokens. Each string and each `[` is added and removed once, so the time grows with the text alone.
  local waiting: mut {string: mut {integer}} = {}
  local open: mut {integer} = {}
  local first, stray = 0, 0
  -- Offset of the last error up to the current token, and index of the next error.
  local told, next_error = 0, 1
  for i, kind in ipairs(tokens.kind) do
    local token = tokens.text[i] or ""
    if kind == "string" and Lexer.offset(tokens, i) <= latest.offset and Lexer.long(tokens, i) and open_brackets(token) >= 2 then
      local equals = token:match("^%[(=*)%[") or ""
      local list = waiting[equals] or {}
      list[#list + 1] = i
      waiting[equals] = list
    elseif token == "[" then
      open[#open + 1] = i
    elseif token == "]" then
      -- It closes nothing after a string that stands after the `[` it closes.
      local opened = table.remove(open) or 0
      local equals = closes_long(tokens, i)
      local list = if equals ~= nil then waiting[equals] else nil end
      while next_error <= #errors and errors[next_error]!.offset <= Lexer.offset(tokens, i) do
        told = errors[next_error]!.offset
        next_error = next_error + 1
      end
      while list ~= nil and (list[#list] or 0) > opened do
        local at = table.remove(list) or 0
        if told > Lexer.offset(tokens, at) and (first == 0 or at < first) then
          first, stray = at, i
        end
      end
    end
  end
  if first == 0 then return nil end
  local equals = Lexer.text(tokens, first):match("^%[(=*)%[") or ""
  local place, last = Lexer.place(tokens, first), tostring(Lexer.y(tokens, stray))
  -- The shortest bracket that the text does not hold.
  local held: mut {string} = { table.concat(tokens.text, "", first, stray) }
  for i = first + 1, stray do
    for _, comment in ipairs(tokens.comments[i] or {}) do
      held[#held + 1] = comment.text
    end
  end
  local more = longer_than(equals, table.concat(held, "\n"))
  return {
    filename = name, code = "long_string_ended",
    msg = "the string that begins here ends at the `]" .. equals .. "]` on line " .. tostring(Lexer.yend(tokens, first)) ..
      ", within the text it was to hold, and the rest of that text, to line " .. last .. ", is read as code",
    fix = "write `[" .. more .. "[` here and `]" .. more .. "]` on line " .. last,
    y = place.y, x = place.x, offset = place.offset, length = #equals + 2, other = Lexer.place(tokens, stray),
  }
end

--- Returns an error for a long string intended to end with a `]` of its own, such as the pattern `[[a[^/]]]`. The
--- string ends at the first `]]`, and the last `]` is read as code at a position where `errors` has an error. Returns
--- nil if there is no such string.
local function ended_one_early(tokens: Lexer.Tokens, name: string, errors: {Parser.Error}): Parser.Error?
  local wrong: mut {integer: boolean} = {}
  for _, e in ipairs(errors) do
    wrong[e.offset] = true
  end
  if next(wrong) == nil then return nil end
  for i, kind in ipairs(tokens.kind) do
    local token = tokens.text[i] or ""
    if kind == "string" and tokens.text[i + 1] == "]" and token:sub(1, 2) == "[[" and open_brackets(token) == 1 then
      local place, after = Lexer.place(tokens, i), Lexer.offset(tokens, i + 1)
      if after == place.offset + #token and wrong[after] == true then
        local text = token:sub(3, -2)
        local more = longer_than("", text)
        local before = tokens.text[i - 1] or ""
        if token:find("^%[%[%[[%w_%-. ]*%]%]$") ~= nil and
            (tokens.kind[i - 1] == "identifier" or before == ")" or before == "]" or tokens.text[i + 2] == "=") then
          -- `t[[[key]]]`: a plain word, where an index or a table's key may stand.
          return {
            filename = name, code = "long_string_ended",
            msg = "the string begins at the first `[[` of the `[[[`, and the last `]` is read as code",
            fix = "for a long string within brackets, put a space after the first `[`: `[ " .. token:sub(2) .. " ]`",
            y = place.y, x = place.x, offset = place.offset, length = 2, other = Lexer.place(tokens, i + 1),
          }
        end
        return {
          filename = name, code = "long_string_ended",
          msg = "the string that begins here ends at the first `]]` of the `]]]` on line " .. tostring(Lexer.yend(tokens, i)) ..
            ", and the last `]` is read as code",
          fix = "write `[" .. more .. "[` here and `]" .. more .. "]` after the text, whose last byte is a `]`",
          y = place.y, x = place.x, offset = place.offset, length = 2, other = Lexer.place(tokens, i + 1),
          repair = { offset = place.offset, length = #token + 1, text = "[" .. more .. "[" .. text .. "]" .. more .. "]" },
        }
      end
    end
  end
  return nil
end

function Parser.parse(lexed: Lexer.Lexed, name: string, dialect: Ast.Dialect): Parser.Parsed
  local tokens = lexed.tokens
  S.tokens = tokens
  S.kinds, S.texts, S.ys, S.yends = tokens.kind, tokens.text, tokens.y, tokens.yend
  S.last = #tokens.kind
  S.pos = 1
  S.text = tokens.text[1] or ""
  S.kind = tokens.kind[1] or "$EOF$"
  S.errors = {}
  S.name = name
  S.decl = dialect == "decl"
  S.half = 0
  S.reported = {}
  S.beside = nil
  S.beside_work = 0
  S.lent_if, S.lent_end, S.lent_last = 0, 0, 0
  S.muted = false
  S.nesting = 0
  S.tables = 0
  S.depth = 0
  S.loops = {}
  S.loop_base = 0
  S.requires = {}
  S.require_nodes = {}
  S.require_names = {}
  S.consts = {}
  S.unequal = {}
  S.class = ""
  local body = Parse.block(2)
  for index, taken in pairs(S.require_names) do
    if not taken then
      report("require_value", index, "`require` is read as a value here, and the build follows a require only where it is " ..
          "called directly on a name",
        "call it: `require(\"cosmic.fs\")`, or hand it to `pcall` as its first argument: `pcall(require, \"cosmic.fs\")`; " ..
          "to choose between modules, require each by its literal name and pick from a table, and never keep `require` " ..
          "in a variable, in parentheses or in another call's arguments")
    end
  end
  local chunk: Ast.Chunk = { kind = "Chunk", id = 0, first = 1, last = S.last, body = body, tokens = tokens, requires = S.requires }
  Ast.number(chunk)
  for i, req in ipairs(S.requires) do
    local node = S.require_nodes[i]
    if node ~= nil then req.node = base_of(node).id end
  end
  -- A call that error recovery left out of the tree has no node id, so its require belongs to no node and is not part
  -- of the chunk.
  for i = #S.requires, 1, -1 do
    local req = S.requires[i]
    if req ~= nil and req.node == 0 then table.remove(S.requires, i) end
  end
  local errors = S.errors
  for _, e in ipairs(lexed.errors) do
    errors[#errors + 1] = {
      filename = e.filename, code = e.code, msg = e.msg, fix = e.fix, y = e.y, x = e.x,
      offset = e.offset, length = e.length,
      repair = if S.unequal[e.offset] == e.offset + 1 then { offset = e.offset, length = 1, text = "~" } else nil end,
    }
  end
  -- When a statement after a `return` begins at the line where an open construct ended, the missing `end` is the real
  -- error.
  local unclosed: mut {integer: boolean} = {}
  for _, e in ipairs(errors) do
    if e.code == "unclosed" then
      unclosed[e.offset] = true
    end
  end
  local kept: mut {Parser.Error} = {}
  for _, e in ipairs(errors) do
    if not (e.code == "statement_after_return" and unclosed[e.offset] == true) then
      kept[#kept + 1] = e
    end
  end
  errors = kept
  table.sort(errors, function(a: Parser.Error, b: Parser.Error): boolean
    if a.offset ~= b.offset then
      return a.offset < b.offset
    end
    return tostring(a.code) < tostring(b.code)
  end)
  local early = ended_early(tokens, name, errors)
  local one = ended_one_early(tokens, name, errors)
  if one ~= nil and (early == nil or one.offset < early.offset) then early = one end
  if early ~= nil then
    local before: mut {Parser.Error} = {}
    for _, e in ipairs(errors) do
      if e.offset < early.offset then before[#before + 1] = e end
    end
    -- The statement holding the string is cut short with it and reported at its first token.
    local last = before[#before]
    if last ~= nil and (last.code == "bad_target" or last.code == "not_a_statement") then
      before[#before] = nil
    end
    before[#before + 1] = early
    errors = before
  end
  S.tokens, S.kinds, S.texts, S.ys, S.yends, S.last = NO_TOKENS, NO_TOKENS.kind, NO_TOKENS.text, NO_TOKENS.y, NO_TOKENS.yend, 1
  S.errors = {}
  S.loops = {}
  S.requires = {}
  S.require_nodes = {}
  S.require_names = {}
  S.unequal = {}
  return { chunk = chunk, errors = errors }
end

local codes: mut {Parser.Code} = {}
for _, code in ipairs(Lexer.codes) do
  codes[#codes + 1] = code
end
for _, r in ipairs(SyntaxCodes.parser) do
  codes[#codes + 1] = r.code
end
Parser.codes = codes

return Parser
