--- The layout of this tree's own C, as Lua's own C lays itself out,
--- written back by `cosmic fix` the way it writes Teal back.
---
--- What the layout decides, and nothing else:
---
--- - A line that begins a statement, a declaration, a label, or an entry
---   of a braced initializer is indented two columns for every brace it
---   is inside; a line that closes a brace, one fewer.
--- - A line that continues the one before it keeps the columns its
---   author gave it, relative to that line: when a statement moves, what
---   continues it moves with it.
--- - A function defined or declared at file scope has a space between
---   its name and its parameters, `static int str_len (lua_State *L)`,
---   and a call never does, so a search for `^name (` finds definitions.
--- - No line ends in whitespace, a run of blank lines is at most two, and
---   the file ends in exactly one newline.
---
--- What it carries over untouched: where every line breaks, the spacing
--- inside a line past its indentation, every preprocessor directive, and
--- the text of every comment and literal (a comment spanning lines moves
--- with the line it starts on).
---
--- Only whitespace ever changes, so what comes out is checked against
--- what went in token for token (`same`), and a file that fails is left
--- as it was.
---
--- @public

local String = require("cosmic.string")
local c_tokens = require("internal.build.c_tokens")

local record layout
end

local type Token = c_tokens.Token

--- Returns the token at `position` in `tokens`. The caller's loop keeps `position` within bounds.
local function token_at(tokens: {Token}, position: integer): Token
  return (assert(tokens[position], "a position is within the tokens"))
end
local lex = c_tokens.lex

--- Returns a token's text, ignoring indentation and trailing spaces on comment lines because moving a comment moves
--- its lines.
local function meaning(t: Token): string
  if t.kind ~= "comment" then return t.text end
  local lines: mut {string} = {}
  for line in String.lines(t.text) do
    lines[#lines + 1] = (line:gsub("^[ \t]+", ""):gsub("[ \t]+$", ""))
  end
  return table.concat(lines, "\n")
end

--- Returns true if `a` and `b` are the same C code aside from whitespace: the same tokens, in the same order, saying
--- the same things. Otherwise returns false and the first difference.
function layout.same(a: string, b: string): boolean, string
  local function significant(s: string): {Token}
    local out: mut {Token} = {}
    for _, t in ipairs(lex(s)) do
      if t.kind ~= "space" and t.kind ~= "newline" then out[#out + 1] = t end
    end
    return out
  end
  local x, y = significant(a), significant(b)
  for i = 1, math.max(#x, #y) do
    local p, q = x[i], y[i]
    if p == nil or q == nil or p.kind ~= q.kind or meaning(p) ~= meaning(q) then
      return false, "token " .. tostring(i) .. ": " .. ((p and p.text) or "<end>") .. " became " ..
        ((q and q.text) or "<end>")
    end
  end
  return true, ""
end

local keywords: {string: boolean} = {
  ["if"] = true, ["while"] = true, ["for"] = true, ["switch"] = true,
  ["return"] = true, ["sizeof"] = true, ["_Alignof"] = true, ["_Static_assert"] = true,
  ["__attribute__"] = true, ["_Generic"] = true, ["defined"] = true,
}

--- A line of tokens, with what the layout needs to know of it.
local record Line
  tokens: mut {Token}
  --- The tokens past the indentation that are neither space nor comment.
  code: mut {Token}
end

local function lines_of(tokens: {Token}): {Line}
  local out: mut {Line} = {}
  local current: Line = { tokens = {}, code = {} }
  for _, t in ipairs(tokens) do
    if t.kind == "newline" then
      out[#out + 1] = current
      current = { tokens = {}, code = {} }
    else
      current.tokens[#current.tokens + 1] = t
      if t.kind ~= "space" and t.kind ~= "comment" then
        current.code[#current.code + 1] = t
      end
    end
  end
  out[#out + 1] = current
  return out
end

--- Returns the column width of `indent`, advancing each tab to the next multiple of eight.
local function width(indent: string): integer
  local col = 0
  for c in indent:gmatch(".") do
    if c == "\t" then col = (col // 8 + 1) * 8 else col = col + 1 end
  end
  return col
end

--- Moves every line of a comment after its first by `delta` columns.
local function shifted(comment: string, delta: integer): string
  if delta == 0 or not comment:find("\n", 1, true) then return comment end
  return (comment:gsub("\n([ \t]*)", function(indent: string): string
    return "\n" .. string.rep(" ", math.max(width(indent) + delta, 0))
  end))
end

--- Returns true if the brace following `before` opens a list of entries rather than a block of statements. When
--- `before` is `)`, `cast` is the token before the matching `(`: `= (struct t){` opens a compound literal's entries,
--- while `if (x) {` opens a block.
local function opens_entries(before: Token?, before2: Token?, cast: Token?): boolean
  if before == nil then return false end
  local t = before.text
  if t == ")" then
    local c = if cast ~= nil then cast.text else "" end
    return c == "=" or c == "return" or c == "," or c == "("
  end
  if t == "=" or t == "," or t == "{" or t == "enum" or t == "(" then return true end
  if before.kind == "word" and before2 ~= nil and before2.text == "enum" then return true end
  return false
end

--- Returns `source` laid out.
local function laid_out(source: string): string
  local tokens = lex(source)
  -- A definition's name, which takes a space before its parameters: at
  -- file scope, after a type, before a `(` whose close is followed by a
  -- body, a `;`, or an attribute.
  local spaced: mut {Token: boolean} = {}
  do
    local depth, parens = 0, 0
    local prev, prev2: Token?, Token?
    for i, t in ipairs(tokens) do
      if t.kind == "punct" or t.kind == "word" or t.kind == "literal" then
        if t.text == "{" then
          depth = depth + 1
        elseif t.text == "}" then
          depth = depth - 1
        elseif t.text == "(" then
          if depth == 0 and parens == 0 and prev ~= nil and prev.kind == "word" and
              keywords[prev.text] ~= true and prev2 ~= nil and
              (prev2.kind == "word" or prev2.text == "*") and
              tokens[i - 1] == prev then
            -- Find the close, then what follows it.
            local level, j = 0, i
            while j <= #tokens do
              local u = token_at(tokens, j)
              if u.text == "(" then
                level = level + 1
              elseif u.text == ")" then
                level = level - 1
                if level == 0 then break end
              end
              j = j + 1
            end
            j = j + 1
            local skipped = tokens[j]
            while skipped ~= nil and (skipped.kind == "space" or skipped.kind == "newline" or
                skipped.kind == "comment") do
              j = j + 1
              skipped = tokens[j]
            end
            local after = skipped
            if after ~= nil and (after.text == "{" or after.text == ";" or after.kind == "word") then
              spaced[prev] = true
            end
          end
          parens = parens + 1
        elseif t.text == ")" then
          parens = parens - 1
        end
        prev2, prev = prev, t
      end
    end
  end

  local out: mut {string} = {}
  local stack: mut {boolean} = {} -- true for a list of entries
  local parens = 0
  -- What came before each open parenthesis, and before the last closed.
  local opened: mut {Token} = {}
  local cast: Token?
  local ends = true
  local delta = 0
  local blanks = 0
  local prev, prev2: Token?, Token?
  for _, line in ipairs(lines_of(tokens)) do
    local toks = line.tokens
    local first = 1
    local indent = ""
    local head = toks[1]
    if head ~= nil and head.kind == "space" then
      indent = head.text
      first = 2
    end
    local lead = toks[first]
    if lead == nil then
      blanks = blanks + 1
      if blanks <= 2 then out[#out + 1] = "" end
    else
      blanks = 0
      local code_head = line.code[1]
      local at: integer
      if lead.kind == "directive" then
        at = width(indent)
      elseif (ends and parens == 0) or (code_head == lead and lead.text == "}") then
        local depth = #stack
        if code_head ~= nil and code_head.text == "}" and lead == code_head then
          depth = depth - 1
        end
        at = 2 * math.max(depth, 0)
        delta = at - width(indent)
      else
        at = math.max(width(indent) + delta, 0)
      end
      local parts: mut {string} = { string.rep(" ", at) }
      for k = first, #toks do
        local t = token_at(toks, k)
        local text = t.text
        local following = toks[k + 1]
        if t.kind == "comment" then text = shifted(text, at - width(indent)) end
        if spaced[t] == true and following ~= nil and following.text == "(" then
          text = text .. " "
          -- What continues the parameters is lined up under them, unless
          -- they begin on a line of their own at an indent of their own.
          if line.code[#line.code] ~= following then delta = delta + 1 end
        end
        parts[#parts + 1] = text
      end
      out[#out + 1] = (table.concat(parts):gsub("[ \t]+$", ""))

      if lead.kind ~= "directive" then
        local label = code_head ~= nil and
          (code_head.text == "case" or code_head.text == "default")
        for _, t in ipairs(line.code) do
          if t.text == "{" then
            stack[#stack + 1] = opens_entries(prev, prev2, cast)
          elseif t.text == "}" then
            stack[#stack] = nil
          elseif t.text == "(" or t.text == "[" then
            parens = parens + 1
            if prev ~= nil then opened[#opened + 1] = prev end
          elseif t.text == ")" or t.text == "]" then
            parens = parens - 1
            cast = opened[#opened]
            opened[#opened] = nil
          end
          prev2, prev = prev, t
        end
        local last = line.code[#line.code]
        if last ~= nil then
          local v = last.text
          ends = v == ";" or v == "{" or v == "}" or
            (v == ":" and (label or #line.code == 2)) or
            (v == "," and stack[#stack] == true and parens == 0)
        end
      end
    end
  end
  while out[#out] == "" do out[#out] = nil end
  return table.concat(out, "\n") .. "\n"
end

--- Returns the C file `source` laid out. Returns nil and an error message if laying it out would change more than
--- whitespace or is not a fixed point.
function layout.rendered(source: string): string?, string
  local out = laid_out(source)
  -- A file that is already laid out is unchanged and already a fixed point, which is the common case across the tree.
  if out == source then return out, "" end
  local same, difference = layout.same(source, out)
  if not same then
    return nil, "laying it out changed more than whitespace: " .. difference
  end
  if laid_out(out) ~= out then
    return nil, "laying it out is not a fixed point: a second pass changed it"
  end
  return out, ""
end

return layout
