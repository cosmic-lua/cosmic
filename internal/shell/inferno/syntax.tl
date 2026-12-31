--- The language of Inferno's shell, read into a tree and written as text again. A block is a value of the shell: a variable,
--- a word and the environment hold its text. It follows the grammar of Inferno's `appl/cmd/sh/sh.y`, and says more about
--- what it refuses.
--- @computes

local Array = require("cosmic.array")
local String = require("cosmic.string")

local record Syntax
  --- Text as it stands. A [`Syntax.WILD`] stands before each `*`, `?` and `[` that no quote holds.
  record Word
    kind: "word"
    text: string
  end

  --- `a^b`, or two words with nothing between them.
  record Joined
    kind: "joined"
    left: Node
    right: Node
  end

  --- `(a b c)`, whose parts are words and redirections.
  record List
    kind: "list"
    parts: {Node}
  end

  --- `{...}`; no `body` where it is empty.
  record Block
    kind: "block"
    body?: Node
  end

  --- What an operator makes of the word after it: `$` a variable's words, `$#` their count, `$"` them as one word, `` ` ``
  --- the words that a block prints, `"` all that it prints.
  record Given
    kind: "given"
    op: string
    of: Node
  end

  --- `>[2]file`. `fd` is nil for the descriptor that `op` means.
  record Redirect
    kind: "redirect"
    op: string
    fd?: integer
    target: Node
  end

  --- `>[2=1]`: `fd` goes where `from` does.
  record Copy
    kind: "copy"
    op: string
    fd: integer
    from: integer
  end

  --- A command's words and redirections.
  record Simple
    kind: "simple"
    parts: {Node}
  end

  --- `name=value`, or `name:=value` where it is `own` to the block. A `value` that is an assignment too gives its value.
  record Assign
    kind: "assign"
    own: boolean
    name: Node
    value?: Node
  end

  --- `left | right`, or `left |[2=0] right`.
  record Pipe
    kind: "pipe"
    left: Node
    right: Node
    --- The descriptors that write and read it, nil for 1 and 0.
    writes?: integer
    reads?: integer
  end

  --- Commands in turn.
  record Sequence
    kind: "sequence"
    parts: {Node}
  end

  --- `body &`.
  record Beside
    kind: "beside"
    body: Node
  end

  type Node = Word | Joined | List | Block | Given | Redirect | Copy | Simple | Assign | Pipe | Sequence | Beside

  --- What [`Syntax.read`] found.
  record Read
    --- The commands of one line, which goes on for as long as a block, a list or a quote is open; nil for none.
    tree?: Node
    --- Where the text after it begins.
    next: integer
    --- Why it cannot be read, and on which line of the text.
    why?: string
    line: integer
    --- Whether it may be read once more text follows.
    more: boolean
  end

  --- What stands before a character of a pattern that has its meaning. No text of a person's has this byte.
  WILD: string
end

Syntax.WILD = "\0"

--- How deep one construct may stand in another.
local DEPTH <const> = 200

local record Token
  --- "word", "given", "redirect", "copy", "=", "end", or the text of the sign itself.
  kind: string
  text: string
  line: integer
  --- Where it begins.
  at: integer
  --- The numbers in the `[ ]` of a redirection or a pipe.
  left?: integer
  right?: integer
end

--- What a reader raises to end.
local class Refusal
  why: string
  line: integer
  more: boolean
end

local class Reader
  text: string
  mut at: integer
  mut line: integer
  --- Whether the last token was a word, which another that follows at once is joined to.
  mut joins: boolean
  --- Whether it was a `$`, after which a name ends sooner.
  mut dollar: boolean
  mut now: Token
  mut depth: integer

  function refuse(self, why: string, line?: integer): never
    local one: Refusal = { why = why, line = line or self.now.line, more = false }
    error(one, 0)
  end

  --- Ends where the text ends too soon.
  function unfinished(self, why: string, line: integer): never
    local one: Refusal = { why = why, line = line, more = true }
    error(one, 0)
  end

  --- Reads `2]` or `2=1]`, what follows the `[` of a redirection or a pipe.
  function numbers(self, sign: string): integer?, boolean, integer?
    local left, equals, right = self.text:match("^(%d*)(=?)(%d*)%]", self.at)
    if left == nil or equals == nil or right == nil or (equals == "" and right ~= "") or #left > 4 or #right > 4 then
      self:refuse("after `" .. sign .. "[` must stand descriptors, as in `" .. sign .. "[2]` or `" .. sign .. "[2=1]`", self.line)
    end
    self.at = self.at + #left + #equals + #right + 1
    return math.tointeger(tonumber(left)), equals == "=", math.tointeger(tonumber(right))
  end

  --- Reads the rest of a quoted word.
  function quoted(self): string
    local began = self.line
    local out: mut {string} = {}
    while true do
      local stop = self.text:find("'", self.at, true)
      if stop == nil then
        self:unfinished("the quote ' that opens here is not closed", began)
      end
      local part = self.text:sub(self.at, stop - 1)
      if part:find("\0", 1, true) ~= nil then
        self:refuse("a zero byte cannot stand in a script", self.line)
      end
      for _ in part:gmatch("\n") do
        self.line = self.line + 1
      end
      out[#out + 1] = part
      self.at = stop + 1
      if self.text:sub(self.at, self.at) ~= "'" then return table.concat(out) end
      out[#out + 1] = "'"
      self.at = self.at + 1
    end
  end

  --- Reads the rest of a word that begins at `from`.
  function bare(self, from: integer): string
    local at = from
    if self.dollar then
      local _, stop = self.text:find("^[%w*_]+", from)
      at = (stop or from) + 1
    else
      while at <= #self.text do
        local ch = self.text:sub(at, at)
        if ch:find("[\n \t\r|$'#<>;^(){}`&=\"%z]") ~= nil then break end
        if ch == ":" and at > from and self.text:sub(at + 1, at + 1) == "=" then break end
        at = at + 1
      end
    end
    self.at = at
    return (self.text:sub(from, at - 1):gsub("[*?%[]", Syntax.WILD .. "%0"))
  end

  --- Reads the next token.
  function scan(self): Token
    local text = self.text
    while true do
      local ch = text:sub(self.at, self.at)
      if ch:find("^[ \t\r]") ~= nil then
        self.at = self.at + 1
        self.joins, self.dollar = false, false
      elseif ch == "#" then
        self.at = text:find("\n", self.at, true) or (#text + 1)
        self.joins = false
      else
        break
      end
    end
    local at, line = self.at, self.line
    local ch = text:sub(at, at)
    local joins = self.joins
    self.joins = false
    local function token(kind: string, size: integer, what?: string): Token
      self.at = at + size
      self.dollar = kind == "given" and ch == "$"
      return { kind = kind, text = what or kind, line = line, at = at }
    end
    if ch == "" then return token("end", 0) end
    if ch == "\0" then self:refuse("a zero byte cannot stand in a script", line) end
    if ch == "\n" then
      self.line = line + 1
      return token("\n", 1)
    end
    if ch:find("^[;^{})(]") ~= nil then return token(ch, 1) end
    if ch == "&" then
      return if text:sub(at + 1, at + 1) == "&" then token("&&", 2) else token("&", 1) end
    end
    if ch == "=" then return token("=", 1) end
    if text:sub(at, at + 1) == ":=" then return token("=", 2, ":=") end
    if ch == "|" then
      local after = text:sub(at + 1, at + 1)
      if after == "|" then return token("||", 2) end
      local one = token("|", 1)
      if after ~= "[" then return one end
      self.at = at + 2
      local left, _, right = self:numbers("|")
      return { kind = "|", text = "|", line = line, at = at, left = left, right = right }
    end
    if ch == "<" or ch == ">" then
      local op = text:match("^>>", at) or text:match("^<>", at) or ch
      local one = token("redirect", #op, op)
      if text:sub(self.at, self.at) ~= "[" then return one end
      self.at = self.at + 1
      local left, copies, right = self:numbers(op)
      return { kind = if copies then "copy" else "redirect" end, text = op, line = line, at = at, left = left, right = right }
    end
    -- A word, or what makes one, is joined to a word that it follows at once.
    if joins then return token("^", 0) end
    if ch == "$" then
      local after = text:match("^%$[#\"]", at) or ch
      return token("given", #after, after)
    end
    if ch == "\"" or ch == "`" then return token("given", 1, ch) end
    local word: string
    if ch == "'" then
      self.at = at + 1
      word = self:quoted()
    else
      word = self:bare(at)
    end
    self.dollar = false
    self.joins = true
    return { kind = "word", text = word, line = line, at = at }
  end

  function step(self)
    self.now = self:scan()
  end

  --- The text of the token that is read now, as a person wrote it.
  function shown(self): string
    if self.now.kind == "\n" then return "the end of the line" end
    if self.now.kind == "end" then return "the end" end
    return "`" .. String.cut(self.text:sub(self.now.at, self.at - 1), 40) .. "`"
  end

  --- Skips the ends of lines, where one may stand between two parts.
  function lines(self)
    while self.now.kind == "\n" do self:step() end
  end

  --- Reads what stands in another construct.
  function deeper<T>(self, read: function(): T): T
    if self.depth >= DEPTH then self:refuse("this is nested too deep") end
    self.depth = self.depth + 1
    local out = read()
    self.depth = self.depth - 1
    return out
  end

  --- Whether a word begins here.
  function begins(self): boolean
    local kind = self.now.kind
    return kind == "word" or kind == "given" or kind == "(" or kind == "{"
  end

  --- Reads one part of a word.
  function part(self): Syntax.Node
    local token = self.now
    if token.kind == "word" then
      self:step()
      return { kind = "word", text = token.text }
    elseif token.kind == "given" then
      if token.text == "$" and self.text:sub(self.at, self.at) == "(" then
        self:refuse("`$(` is not a form of this shell: write `{command} for the words that a command prints")
      end
      self:step()
      if not self:begins() then
        if token.text == "\"" then
          self:refuse("only ' quotes text, as in 'two words'; `\"` stands before a block, as in \"{date}", token.line)
        end
        self:refuse("a word must follow `" .. token.text .. "`, not " .. self:shown() .. "; to have the sign itself, write '" .. token.text .. "'", token.line)
      end
      return self:deeper(function(): Syntax.Node
        return { kind = "given", op = token.text, of = self:part() }
      end)
    elseif token.kind == "(" then
      self:step()
      return self:deeper(function(): Syntax.Node
        local parts: mut {Syntax.Node} = {}
        self:lines()
        while self.now.kind ~= ")" do
          if self.now.kind == "end" then
            self:unfinished("the `(` that opens here is not closed", token.line)
          end
          if self:begins() then
            local word = self:word()
            parts[#parts + 1] = word
          elseif #parts > 0 and (self.now.kind == "redirect" or self.now.kind == "copy") then
            local one = self:redirection()
            parts[#parts + 1] = one
          else
            self:misplaced("`( )` holds a list of words, and " .. self:shown() .. " cannot stand in it; commands stand in `{ }`")
          end
          self:lines()
        end
        self:step()
        return { kind = "list", parts = parts }
      end)
    end
    self:step()
    return self:deeper(function(): Syntax.Node
      local body = self:commands(true)
      if self.now.kind == "end" then
        self:unfinished("the `{` that opens here is not closed", token.line)
      end
      if self.now.kind ~= "}" then
        self:misplaced("the end of the `{` of line " .. tostring(token.line) .. " is missing before " .. self:shown())
      end
      self:step()
      return { kind = "block", body = body }
    end)
  end

  function word(self): Syntax.Node
    local began = self.depth
    local out = self:part()
    while self.now.kind == "^" do
      self:step()
      self:lines()
      if not self:begins() then
        if self.now.kind == "end" then self:unfinished("a word must follow `^`", self.now.line) end
        self:refuse("a word must follow `^`, not " .. self:shown())
      end
      if self.depth >= DEPTH then self:refuse("this word has too many parts") end
      self.depth = self.depth + 1
      out = { kind = "joined", left = out, right = self:part() }
    end
    self.depth = began
    return out
  end

  function redirection(self): Syntax.Node
    local token = self.now
    self:step()
    if token.kind == "copy" then
      if token.left == nil or token.right == nil then
        self:refuse("`" .. token.text .. "[ = ]` needs a descriptor on both sides, as in `>[2=1]`", token.line)
      end
      return { kind = "copy", op = token.text, fd = token.left, from = token.right }
    end
    if not self:begins() then
      if token.text == "<" and self.now.kind == "redirect" and self.now.text == "<" then
        self:refuse("there is no here-document: a quoted text can have several lines, as in echo 'one", token.line)
      elseif self.now.kind == "&" then
        self:refuse("to send errors where the output goes, write >[2=1], not 2>&1", token.line)
      end
      self:refuse("a file must follow `" .. token.text .. "`, not " .. self:shown(), token.line)
    end
    return { kind = "redirect", op = token.text, fd = token.left, target = self:word() }
  end

  --- Reads the words and redirections of a command, after `parts`.
  function simple(self, parts: mut {Syntax.Node}): Syntax.Node?
    while true do
      if self:begins() then
        local word = self:word()
        parts[#parts + 1] = word
      elseif self.now.kind == "redirect" or self.now.kind == "copy" then
        local one = self:redirection()
        parts[#parts + 1] = one
      else
        break
      end
    end
    return if #parts > 0 then { kind = "simple", parts = parts } else nil end
  end

  --- Refuses the token that is read now, with `why` unless its kind says more.
  function misplaced(self, why: string): never
    if self.now.kind == "=" then
      -- The word that it is in, to show it in quotes.
      local before = self.text:sub(1, self.now.at - 1):match("[^%s'\"`(){}|;<>&^$=]*$") or ""
      local after = self.text:match("^[^%s'\"`(){}|;<>&^$]*", self.at) or ""
      self:refuse("a word with `=` in it needs quotes: write '" .. before .. self.now.text .. after .. "'; an assignment is a command of its own")
    end
    self:refuse(why)
  end

  --- Reads one command: an assignment, or words with redirections; nil for none.
  function command(self): Syntax.Node?
    if not self:begins() then return self:simple({}) end
    local first = self:word()
    if self.now.kind ~= "=" then return self:simple({ first }) end
    local own = self.now.text == ":="
    self:step()
    return self:deeper(function(): Syntax.Node
      local value: Syntax.Node? = nil
      -- `a=>file` is one that the shell refuses when it runs.
      if self:begins() then value = self:command() end
      return { kind = "assign", own = own, name = first, value = value }
    end)
  end

  function pipe(self): Syntax.Node?
    local began = self.depth
    local out = self:command()
    while self.now.kind == "|" do
      local token = self.now
      if out == nil then self:refuse("a command must stand before `|`, on the same line") end
      self:step()
      self:lines()
      local right = self:command()
      if right == nil then
        if self.now.kind == "end" then self:unfinished("a command must follow `|`", token.line) end
        self:misplaced("a command must follow `|`, not " .. self:shown())
      end
      if self.depth >= DEPTH then self:refuse("this has too many parts") end
      self.depth = self.depth + 1
      out = { kind = "pipe", left = out, right = right, writes = token.left, reads = token.right }
    end
    self.depth = began
    return out
  end

  --- Reads commands with `sign` between them, each by `read`: a command of `name`, with a block for each side.
  function either(self, sign: string, name: string, read: function(): Syntax.Node?): Syntax.Node?
    local began = self.depth
    local out = read()
    while self.now.kind == sign do
      if out == nil then
        self:refuse("a command must stand before `" .. sign .. "`, on the same line")
      end
      self:step()
      local right = read()
      if right == nil then
        self:refuse("a command must follow `" .. sign .. "` on the same line, not " .. self:shown())
      end
      if self.depth >= DEPTH then self:refuse("this has too many parts") end
      self.depth = self.depth + 1
      out = { kind = "simple", parts = { { kind = "word", text = name }, { kind = "block", body = out }, { kind = "block", body = right } } }
    end
    self.depth = began
    return out
  end

  --- Reads commands to the end of the line, or of the block that they are `inside`.
  function commands(self, inside: boolean): Syntax.Node?
    local parts: mut {Syntax.Node} = {}
    while true do
      local one = self:either("||", "or", function(): Syntax.Node?
        return self:either("&&", "and", function(): Syntax.Node? return self:pipe() end)
      end)
      if self.now.kind == "&" and one ~= nil then one = { kind = "beside", body = one } end
      if one ~= nil then parts[#parts + 1] = one end
      if self.now.kind == "\n" and not inside then break end
      if self.now.kind ~= ";" and self.now.kind ~= "&" and self.now.kind ~= "\n" then break end
      self:step()
    end
    if #parts <= 1 then return parts[1] end
    return { kind = "sequence", parts = parts }
  end
end

--- Reads one line of commands of `text` from `from`, which is on the line `line`.
function Syntax.read(text: string, from?: integer, line?: integer): Syntax.Read
  local first = line or 1
  local reader: Reader = {
    text = text, at = from or 1, line = first, joins = false, dollar = false, depth = 0,
    now = { kind = "\n", text = "\n", line = first, at = 1 },
  }
  local tree: Syntax.Node? = nil
  local ok, trouble = pcall(function()
    reader:step()
    tree = reader:commands(false)
    if reader.now.kind ~= "\n" and reader.now.kind ~= "end" then
      local kind = reader.now.kind
      reader:misplaced(if kind == "}" or kind == ")" then "nothing opened the `" .. kind .. "`" else reader:shown() .. " cannot stand here" end)
    end
  end)
  if ok then
    return { tree = tree, next = reader.at, why = nil, line = reader.line, more = false }
  end
  if trouble is Refusal then
    return { tree = nil, next = #text + 1, why = trouble.why, line = trouble.line, more = trouble.more }
  end
  error(trouble, 0)
end

--- What makes a word need quotes.
local SPECIAL <const> = "[%s{}()`&;=><#|*%[?$^'\"]"

--- `text` as a word of the language: in quotes where it needs them.
function Syntax.quote(text: string): string
  if text ~= "" and text:find(SPECIAL) == nil then return text end
  return "'" .. text:gsub("'", "''") .. "'"
end

--- `text` without the marks of a pattern.
function Syntax.plain(text: string): string
  return (text:gsub("%z", ""))
end

--- `word` as it was written. One with a mark was in no quotes, and needs none.
local function written(word: string): string
  return if word:find(Syntax.WILD, 1, true) ~= nil then Syntax.plain(word) else Syntax.quote(word) end
end

local function descriptors(left?: integer, right?: integer): string
  if left == nil and right == nil then return "" end
  return "[" .. (if left ~= nil then tostring(left) else "" end) .. (if right ~= nil then "=" .. tostring(right) else "" end) .. "]"
end

--- `text` apart from the sign before it, where it begins as the descriptors of one do.
local function unbracketed(text: string): string
  return if text:sub(1, 1) == "[" then " " .. text else text end
end

--- `node` as text, which [`Syntax.read`] reads into the same tree.
function Syntax.text(node?: Syntax.Node): string
  if node == nil then return "" end
  if node.kind == "word" then
    return written(node.text)
  elseif node.kind == "joined" then
    return Syntax.text(node.left) .. "^" .. Syntax.text(node.right)
  elseif node.kind == "block" then
    return "{" .. Syntax.text(node.body) .. "}"
  elseif node.kind == "given" then
    local of = Syntax.text(node.of)
    -- A name in no quotes ends sooner right after the sign, `$(` is refused, and `$"` is another operator.
    local apart = node.op:sub(1, 1) == "$" and if node.of.kind == "word" then of:find("^[%w*_]+$") == nil and of:sub(1, 1) ~= "'" else node.op == "$" and of:find("^[(\"]") ~= nil end
    return node.op .. (if apart then " " else "" end) .. of
  elseif node.kind == "redirect" then
    return node.op .. descriptors(node.fd) .. unbracketed(Syntax.text(node.target))
  elseif node.kind == "copy" then
    return node.op .. descriptors(node.fd, node.from)
  elseif node.kind == "assign" then
    local name = Syntax.text(node.name)
    return (if name:sub(-1) == ":" then name .. " " else name end) .. (if node.own then ":=" else "=" end) .. Syntax.text(node.value)
  elseif node.kind == "pipe" then
    return Syntax.text(node.left) .. "|" .. descriptors(node.writes, node.reads) .. unbracketed(Syntax.text(node.right))
  elseif node.kind == "beside" then
    return Syntax.text(node.body) .. "&"
  end
  local texts: mut {string} = {}
  for i, part in ipairs(node.parts) do
    texts[i] = Syntax.text(part)
  end
  if node.kind == "list" then return "(" .. table.concat(texts, " ") .. ")" end
  return table.concat(texts, if node.kind == "sequence" then ";" else " " end)
end

--- `words` as one text, from which [`Syntax.unquoted`] gives them again.
function Syntax.quoted(words: {string}): string
  local out: mut {string} = {}
  for i, word in ipairs(words) do
    out[i] = Syntax.quote(word)
  end
  return table.concat(out, " ")
end

--- The words of `text`, cut at blanks that no quote holds. A quote that nothing closes goes to the end.
function Syntax.unquoted(text: string): {string}
  local out: mut {string} = {}
  local at = 1
  while true do
    local start = text:find("[^ \t\r\n]", at)
    if start == nil then return out end
    at = start
    local word: mut {string} = {}
    local held = false
    while at <= #text do
      local ch = text:sub(at, at)
      if ch == "'" then
        if held and text:sub(at + 1, at + 1) == "'" then
          word[#word + 1] = "'"
          at = at + 1
        else
          held = not held
        end
      elseif not held and ch:find("[ \t\r\n]") ~= nil then
        break
      else
        word[#word + 1] = ch
      end
      at = at + 1
    end
    out[#out + 1] = table.concat(word)
  end
end

--- The parts of `list` from the one at `first`.
function Syntax.from<T>(list: {T}, first: integer): mut {T}
  local out: mut {T} = {}
  for i = first, #list do
    out[#out + 1] = Array.at(list, i)
  end
  return out
end

return Syntax
