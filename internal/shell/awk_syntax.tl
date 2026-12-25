--- Reads a program of `awk` into a tree.
--- @computes

local Syntax = require("internal.shell.syntax")

--- A part of the program: an expression, a statement, or a list of them.
local class Node
  --- An expression: "number", "string", "regex", "name", "index", "field", "assign", "binary", "and", "or", "not",
  --- "negate", "plus", "step", "test", "in", "call", "builtin", "getline", "group". A statement: "do", "print", "printf",
  --- "if", "while", "until", "for", "each", "expr", "next", "nextfile", "exit", "return", "break", "continue", "delete".
  kind: string
  --- A name, a text, or an operator.
  text: string
  number: number
  --- The parts, each nil where it is left out.
  mut left?: Node
  mut right?: Node
  mut more?: Node
  mut last?: Node
  list: mut {Node}
  --- For "name" in a function, which of its own names it is; 0 for one of the whole program.
  slot: integer
end

--- A pattern with what to do for the records it picks.
local record Rule
  from?: Node
  to?: Node
  body?: Node
  mut open: boolean
end

local record Function
  params: {string}
  mut body?: Node
end

local record Program
  begins: mut {Node}
  rules: mut {Rule}
  ends: mut {Node}
  functions: mut {string: Function}
end

local record Awk
  type Node = Node
  type Rule = Rule
  type Function = Function
  type Program = Program
end

local record Token
  --- "number", "string", "regex", "name", "call" (a name with a parenthesis at once), "word" (one of awk's own),
  --- "builtin", "mark", "line" or "end".
  kind: string
  text: string
  number: number
  line: integer
end

local function words_of(text: string): {string: boolean}
  local out: mut {string: boolean} = {}
  for word in text:gmatch("%S+") do
    out[word] = true
  end
  return out
end

local WORDS <const> = words_of("BEGIN END function func if else while for do break continue next nextfile exit return delete in getline print printf")
local BUILTINS <const> = words_of("length substr index split sub gsub match sprintf sin cos atan2 exp log sqrt int rand srand tolower toupper system close fflush systime strftime and or xor compl lshift rshift")
local MARKS <const>: {string} = { "**=", "&&", "||", "++", "--", "+=", "-=", "*=", "/=", "%=", "^=", "==", "<=", ">=", "!=", "!~", ">>", "**" }

--- Cuts `text` into tokens; nil and why it cannot.
local function tokens_of(text: string): ({Token}) | (nil, string)
  local out: mut {Token} = {}
  local at, line = 1, 1
  local parens = 0
  local function add(kind: string, word: string, number?: number)
    out[#out + 1] = { kind = kind, text = word, number = number or 0, line = line }
  end
  while at <= #text do
    local ch = text:sub(at, at)
    if ch == "\n" then
      add("line", "\n")
      line = line + 1
      at = at + 1
    elseif ch:find("[ \t\r]") ~= nil then
      at = at + 1
    elseif ch == "\\" and text:find("^\r?\n", at + 1) ~= nil then
      at = (text:find("\n", at, true) or at) + 1
      line = line + 1
    elseif ch == "#" then
      at = text:find("\n", at, true) or (#text + 1)
    elseif ch == '"' then
      local stop = at + 1
      while true do
        local mark = text:sub(stop, stop)
        if mark == "" or mark == "\n" then
          return nil, "line " .. tostring(line) .. ": a string has no end"
        end
        if mark == '"' then break end
        stop = stop + (if mark == "\\" then 2 else 1 end)
      end
      local inner = text:sub(at + 1, stop - 1):gsub("\\\n", ""):gsub("\\(.)", { ['"'] = "\\042", ["/"] = "/" })
      -- `\042` is a quote; a mark that no letter stands for keeps its backslash, which a pattern made of it needs.
      add("string", Syntax.unescape(inner, false).text)
      at = stop + 1
    elseif ch:find("%d") ~= nil or text:find("^%.%d", at) ~= nil then
      local digits = text:match("^0[xX]%x+", at) or text:match("^%d*%.?%d*[eE][-+]?%d+", at) or text:match("^%d*%.?%d*", at) or "0"
      add("number", digits, (tonumber(digits) or 0) + 0.0)
      at = at + #digits
    elseif ch:find("[%a_]") ~= nil then
      local word = text:match("^[%w_]+", at) or ch
      at = at + #word
      if WORDS[word] == true then
        add("word", if word == "func" then "function" else word end)
      elseif BUILTINS[word] == true then
        add("builtin", word)
      elseif text:sub(at, at) == "(" then
        add("call", word)
      else
        add("name", word)
      end
    else
      local before = out[#out]
      local value = before ~= nil and (before.kind == "name" or before.kind == "number" or before.kind == "string" or before.kind == "builtin" or
        before.text == ")" or before.text == "]" or before.text == "$" or before.text == "++" or before.text == "--")
      if ch == "/" and not value then
        local parts: mut {string} = {}
        local stop = at + 1
        local bracket = false
        while true do
          local mark = text:sub(stop, stop)
          if mark == "" or mark == "\n" then
            return nil, "line " .. tostring(line) .. ": a pattern has no end"
          end
          stop = stop + 1
          if mark == "\\" then
            local after = text:sub(stop, stop)
            stop = stop + 1
            parts[#parts + 1] = if after == "/" then "/" elseif after == '"' then '"' else "\\" .. after end
          else
            if mark == "/" and not bracket then break end
            if mark == "[" and not bracket then
              bracket = true
              local more = text:match("^%^?%]?", stop) or ""
              stop = stop + #more
              mark = mark .. more
            elseif bracket and mark == "[" and text:find("^:%a+:%]", stop) ~= nil then
              -- The `]` of `[:space:]` ends the class and not the bracket.
              local class = text:match("^:%a+:%]", stop) or ""
              stop = stop + #class
              mark = mark .. class
            elseif mark == "]" then
              bracket = false
            end
            parts[#parts + 1] = mark
          end
        end
        add("regex", table.concat(parts))
        at = stop
      else
        local found = ch
        for _, mark in ipairs(MARKS) do
          if text:sub(at, at + #mark - 1) == mark then
            found = mark
            break
          end
        end
        if found:find("^[][{}()$,;+*/%%^!<>|?:=~&-]") == nil or found == "&" then
          return nil, "line " .. tostring(line) .. ": `" .. ch .. "` is no part of awk"
        end
        at = at + #found
        if found == "**" then found = "^" elseif found == "**=" then found = "^=" end
        if found == "(" then parens = parens + 1 elseif found == ")" then parens = parens - 1 end
        add("mark", found)
      end
    end
  end
  add("line", "\n")
  add("end", "the end")
  return out
end

--- What stops the reading; the caller catches it.
local class Wrong
  why: string
end

local class Reader
  tokens: {Token}
  mut at: integer
  mut params: {string: integer}
  --- Whether `>` is a redirection here, and `in` ends an expression.
  mut printing: boolean
  mut no_in: boolean

  function now(self): Token
    local token = self.tokens[self.at]
    return token or { kind = "end", text = "the end", number = 0, line = 0 }
  end

  function is(self, text: string): boolean
    local token = self:now()
    return token.text == text and (token.kind == "mark" or token.kind == "word" or token.kind == "line")
  end

  function wrong(self, why?: string): never
    local token = self:now()
    local shown = if token.kind == "line" then "the end of the line" else "`" .. token.text .. "`" end
    local trouble: Wrong = { why = "line " .. tostring(token.line) .. ": " .. (why or (shown .. " is not wanted there")) }
    error(trouble, 0)
  end

  function take(self, text: string): boolean
    if not self:is(text) then return false end
    self.at = self.at + 1
    return true
  end

  function need(self, text: string)
    if not self:take(text) then
      local token = self:now()
      local shown = if token.kind == "line" then "the end of the line" else "`" .. token.text .. "`" end
      self:wrong("`" .. text .. "` was wanted, not " .. shown)
    end
  end

  function lines(self)
    while self:now().kind == "line" do self.at = self.at + 1 end
  end

  --- The ends of a statement, as many as there are.
  function ends(self)
    while self:now().kind == "line" or self:is(";") do self.at = self.at + 1 end
  end

  function node(self, kind: string, text: string, left?: Node, right?: Node): Node
    return { kind = kind, text = text, number = 0, left = left, right = right, more = nil, last = nil, list = {}, slot = 0 }
  end

  function name(self, text: string): Node
    return { kind = "name", text = text, number = 0, left = nil, right = nil, more = nil, last = nil, list = {}, slot = self.params[text] or 0 }
  end

  function list(self, close: string): mut {Node}
    local out: mut {Node} = {}
    self:lines()
    if self:take(close) then return out end
    while true do
      local one = self:expression()
      out[#out + 1] = one
      self:lines()
      if self:take(close) then return out end
      self:need(",")
      self:lines()
    end
  end

  function apart(self, close: string): mut {Node}
    local printing, no_in = self.printing, self.no_in
    self.printing, self.no_in = false, false
    local out = self:list(close)
    self.printing, self.no_in = printing, no_in
    return out
  end

  function expression(self): Node
    local left = self:choice()
    local token = self:now()
    if token.kind == "mark" and token.text:find("^[-+*/%%^]?=$") ~= nil and (left.kind == "name" or left.kind == "index" or left.kind == "field") then
      self.at = self.at + 1
      self:lines()
      return self:node("assign", token.text:sub(1, -2), left, self:expression())
    end
    return left
  end

  function choice(self): Node
    local test = self:any()
    if not self:take("?") then return test end
    self:lines()
    local yes = self:expression()
    self:lines()
    self:need(":")
    self:lines()
    local out = self:node("test", "?", test, yes)
    out.more = self:expression()
    return out
  end

  function any(self): Node
    local left = self:all()
    while self:take("||") do
      self:lines()
      left = self:node("or", "||", left, self:all())
    end
    return left
  end

  function all(self): Node
    local left = self:member()
    while self:take("&&") do
      self:lines()
      left = self:node("and", "&&", left, self:member())
    end
    return left
  end

  function member(self): Node
    local left = self:match()
    while not self.no_in and self:take("in") do
      local array = self:now()
      if array.kind ~= "name" then self:wrong("the name of an array was wanted after `in`") end
      self.at = self.at + 1
      left = self:node("in", "in", left, self:name(array.text))
    end
    return left
  end

  function match(self): Node
    local left = self:compare()
    while self:is("~") or self:is("!~") do
      local mark = self:now().text
      self.at = self.at + 1
      local test = self:node("binary", "~", left, self:compare())
      left = if mark == "~" then test else self:node("not", "!", test) end
    end
    return left
  end

  function compare(self): Node
    local left = self:joined()
    while self:is("|") and self:after("getline") do
      self.at = self.at + 2
      left = self:getline("|", left)
    end
    local token = self:now()
    if token.kind == "mark" and (token.text == "<" or token.text == "<=" or token.text == "==" or token.text == "!=" or token.text == ">=" or
        (token.text == ">" and not self.printing)) then
      self.at = self.at + 1
      return self:node("binary", token.text, left, self:joined())
    end
    return left
  end

  function after(self, text: string): boolean
    local token = self.tokens[self.at + 1]
    return token ~= nil and token.text == text and token.kind == "word"
  end

  --- `getline`, with the variable it fills and the file it reads, where they are given.
  function getline(self, how: string, source?: Node): Node
    local out = self:node("getline", how, nil, source)
    local token = self:now()
    if token.kind == "name" or self:is("$") then out.left = self:primary() end
    if how == "" and self:take("<") then
      return self:node("getline", "<", out.left, self:primary())
    end
    return out
  end

  function joined(self): Node
    local left = self:sum()
    while true do
      local token = self:now()
      local begins = token.kind == "number" or token.kind == "string" or token.kind == "name" or token.kind == "call" or token.kind == "regex" or
        token.kind == "builtin" or (token.kind == "mark" and (token.text == "$" or token.text == "(" or token.text == "!" or token.text == "-" or token.text == "+" or token.text == "++" or token.text == "--"))
      if not begins then return left end
      left = self:node("binary", " ", left, self:sum())
    end
  end

  function sum(self): Node
    local left = self:product()
    while self:is("+") or self:is("-") do
      local mark = self:now().text
      self.at = self.at + 1
      left = self:node("binary", mark, left, self:product())
    end
    return left
  end

  function product(self): Node
    local left = self:unary()
    while self:is("*") or self:is("/") or self:is("%") do
      local mark = self:now().text
      self.at = self.at + 1
      left = self:node("binary", mark, left, self:unary())
    end
    return left
  end

  function unary(self): Node
    if self:take("!") then return self:node("not", "!", self:unary()) end
    if self:take("-") then return self:node("negate", "-", self:unary()) end
    if self:take("+") then return self:node("plus", "+", self:unary()) end
    return self:power()
  end

  function power(self): Node
    local left = self:stepped()
    if not self:take("^") then return left end
    local right = if self:is("-") or self:is("+") or self:is("!") then self:unary() else self:power() end
    return self:node("binary", "^", left, right)
  end

  --- What `++` and `--` stand by.
  function stepped(self): Node
    if self:is("++") or self:is("--") then
      local mark = self:now().text
      self.at = self.at + 1
      local place = self:primary()
      return self:node("step", mark .. "x", place)
    end
    local place = self:primary()
    if (self:is("++") or self:is("--")) and (place.kind == "name" or place.kind == "index" or place.kind == "field") then
      local mark = self:now().text
      self.at = self.at + 1
      return self:node("step", "x" .. mark, place)
    end
    return place
  end

  function primary(self): Node
    local token = self:now()
    self.at = self.at + 1
    if token.kind == "number" then
      return { kind = "number", text = token.text, number = token.number, left = nil, right = nil, more = nil, last = nil, list = {}, slot = 0 }
    end
    if token.kind == "string" or token.kind == "regex" then
      return self:node(token.kind, token.text)
    end
    if token.kind == "name" then
      if self:take("[") then
        local out = self:node("index", token.text, self:name(token.text))
        for _, one in ipairs(self:apart("]")) do
          out.list[#out.list + 1] = one
        end
        if #out.list == 0 then self:wrong("an index is missing") end
        return out
      end
      return self:name(token.text)
    end
    if token.kind == "call" or token.kind == "builtin" then
      local out = self:node(token.kind, token.text)
      if self:take("(") then
        for _, one in ipairs(self:apart(")")) do
          out.list[#out.list + 1] = one
        end
      elseif token.text ~= "length" then
        self:wrong(token.text .. " needs its values in parentheses")
      end
      return out
    end
    if token.kind == "mark" and token.text == "$" then
      if self:is("++") or self:is("--") or self:is("-") then
        return self:node("field", "$", self:unary())
      end
      return self:node("field", "$", self:primary())
    end
    if token.kind == "word" and token.text == "getline" then return self:getline("") end
    if token.kind == "mark" and (token.text == "-" or token.text == "+" or token.text == "!") then
      self.at = self.at - 1
      return self:unary()
    end
    if token.kind == "mark" and token.text == "(" then
      local list = self:apart(")")
      local one = list[1]
      if one == nil then self:wrong("nothing stands in the parentheses") end
      local out = self:node("group", "(", one)
      for _, part in ipairs(list) do
        out.list[#out.list + 1] = part
      end
      if #list > 1 and not self:is("in") and not self.printing then self:wrong() end
      return out
    end
    self.at = self.at - 1
    self:wrong()
  end

  --- `print` and `printf`: what they print, and where it goes.
  function print(self, kind: string): Node
    local out = self:node(kind, "")
    local token = self:now()
    local where = ""
    self.printing = true
    if token.kind ~= "line" and not self:is(";") and not self:is("}") and not self:is(">") and not self:is(">>") and not self:is("|") then
      local first = self:expression()
      if first.kind == "group" and #first.list > 1 then
        for _, one in ipairs(first.list) do
          out.list[#out.list + 1] = one
        end
      else
        out.list[1] = first
        while self:take(",") do
          self:lines()
          local one = self:expression()
          out.list[#out.list + 1] = one
        end
      end
    end
    if self:is(">") or self:is(">>") or self:is("|") then
      where = self:now().text
      self.at = self.at + 1
      local to = self:joined()
      self.printing = false
      local sent = self:node(kind, where, to)
      for _, one in ipairs(out.list) do
        sent.list[#sent.list + 1] = one
      end
      return sent
    end
    self.printing = false
    return out
  end

  --- A statement that ends where a line, a `;` or a `}` does.
  function simple(self): Node
    local token = self:now()
    if token.kind == "word" then
      if token.text == "print" or token.text == "printf" then
        self.at = self.at + 1
        return self:print(token.text)
      end
      if token.text == "next" or token.text == "nextfile" or token.text == "break" or token.text == "continue" then
        self.at = self.at + 1
        return self:node(token.text, "")
      end
      if token.text == "exit" or token.text == "return" then
        self.at = self.at + 1
        local out = self:node(token.text, "")
        if self:now().kind ~= "line" and not self:is(";") and not self:is("}") then
          out.left = self:expression()
        end
        return out
      end
      if token.text == "delete" then
        self.at = self.at + 1
        local place = self:primary()
        if place.kind ~= "name" and place.kind ~= "index" then
          self:wrong("delete takes an array or a part of one")
        end
        return self:node("delete", "", place)
      end
    end
    return self:node("expr", "", self:expression())
  end

  --- The statement that `if`, `while` and `for` run.
  function inner(self): Node
    self:lines()
    if self:take(";") then return self:node("do", "") end
    return self:statement()
  end

  function statement(self): Node
    if self:is("{") then return self:block() end
    if self:take("if") then
      self:need("(")
      local out = self:node("if", "", self:expression())
      self:need(")")
      out.right = self:inner()
      local at = self.at
      self:ends()
      if self:take("else") then
        out.more = self:inner()
      else
        self.at = at
      end
      return out
    end
    if self:take("while") then
      self:need("(")
      local out = self:node("while", "", self:expression())
      self:need(")")
      out.right = self:inner()
      return out
    end
    if self:take("do") then
      local body = self:inner()
      self:ends()
      self:need("while")
      self:need("(")
      local out = self:node("until", "", self:expression(), body)
      self:need(")")
      self:close()
      return out
    end
    if self:take("for") then
      self:need("(")
      local one, two, three, four = self.tokens[self.at], self.tokens[self.at + 1], self.tokens[self.at + 2], self.tokens[self.at + 3]
      if one ~= nil and two ~= nil and three ~= nil and four ~= nil and one.kind == "name" and two.kind == "word" and two.text == "in" and three.kind == "name" and four.text == ")" then
        self.at = self.at + 4
        local out = self:node("each", "", self:name(one.text), self:name(three.text))
        out.more = self:inner()
        return out
      end
      local out = self:node("for", "")
      if not self:is(";") then out.left = self:simple() end
      self:need(";")
      self:lines()
      if not self:is(";") then out.right = self:expression() end
      self:need(";")
      self:lines()
      if not self:is(")") then out.more = self:simple() end
      self:need(")")
      out.last = self:inner()
      return out
    end
    local out = self:simple()
    self:close()
    return out
  end

  function close(self)
    if self:is("}") then return end
    if self:now().kind ~= "line" and not self:is(";") then self:wrong() end
    self.at = self.at + 1
  end

  function block(self): Node
    self:need("{")
    local out = self:node("do", "")
    self:ends()
    while not self:take("}") do
      if self:now().kind == "end" then self:wrong("a `{` has no `}`") end
      local one = self:statement()
      out.list[#out.list + 1] = one
      self:ends()
    end
    return out
  end

  function program(self): Program
    local out: Program = { begins = {}, rules = {}, ends = {}, functions = {} }
    self:ends()
    while self:now().kind ~= "end" do
      if self:take("function") then
        local token = self:now()
        if token.kind ~= "name" and token.kind ~= "call" then
          self:wrong("the name of a function was wanted")
        end
        self.at = self.at + 1
        self:need("(")
        local params: mut {string} = {}
        local slots: mut {string: integer} = {}
        self:lines()
        while not self:take(")") do
          local param = self:now()
          if param.kind ~= "name" then self:wrong("a name was wanted") end
          self.at = self.at + 1
          params[#params + 1] = param.text
          slots[param.text] = #params
          self:lines()
          if not self:is(")") then self:need(",") end
          self:lines()
        end
        self:lines()
        self.params = slots
        out.functions[token.text] = { params = params, body = self:block() }
        self.params = {}
      elseif self:take("BEGIN") then
        self:lines()
        local body = self:block()
        out.begins[#out.begins + 1] = body
      elseif self:take("END") then
        self:lines()
        local body = self:block()
        out.ends[#out.ends + 1] = body
      else
        local from: Node? = nil
        local to: Node? = nil
        if not self:is("{") then
          from = self:expression()
          if self:take(",") then
            self:lines()
            to = self:expression()
          end
        end
        local body = if self:is("{") then self:block() else nil end
        out.rules[#out.rules + 1] = { from = from, to = to, body = body, open = false }
      end
      self:ends()
    end
    return out
  end
end

--- The program `text`; nil and why it is none.
function Awk.read(text: string): (Program) | (nil, string)
  local tokens, why = tokens_of(text)
  if tokens == nil then return nil, why end
  local reader: Reader = { tokens = tokens, at = 1, params = {}, printing = false, no_in = false }
  local ok, trouble = pcall(function(): Program return reader:program() end)
  if ok then return trouble end
  if trouble is Wrong then return nil, trouble.why end
  error(trouble, 0)
end

return Awk
