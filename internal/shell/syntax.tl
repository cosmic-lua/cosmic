--- The shell's language, read into a tree: the POSIX shell's, with the few forms that busybox's adds (`function f {`,
--- `&>file`, `$'...'`). It reads text alone and runs nothing.
--- @computes

local String = require("cosmic.string")

local record Syntax
  --- Text as it stands. Where it is quoted, no character of it is special.
  record Text
    kind: "text"
    text: string
    quoted: boolean
  end

  --- `$name`, or `${name}` with what it does: `op` is "" for the value, "#" for its length, else an operator such as
  --- ":-" or "%%", which takes `arg`.
  record Param
    kind: "param"
    name: string
    op: string
    arg?: Word
    --- What takes the place of a match, for the operators "/" and "//".
    with?: Word
    quoted: boolean
  end

  --- `$(...)`.
  record Capture
    kind: "capture"
    body: List
    quoted: boolean
  end

  --- `$((...))`.
  record Sum
    kind: "sum"
    body: Word
    quoted: boolean
  end

  type Part = Text | Param | Capture | Sum
  type Word = {Part}

  record Redirect
    --- The descriptor, or nil for the one that `op` means.
    fd?: integer
    op: string
    --- The file, the descriptor's number, or the text of a here-document.
    mut target: Word
  end

  record Assign
    name: string
    more: boolean
    value: Word
  end

  record Simple
    kind: "simple"
    line: integer
    assigns: {Assign}
    words: {Word}
    redirects: {Redirect}
    --- Whether it is what `[[` holds.
    test: boolean
  end

  record Pipeline
    kind: "pipeline"
    negated: boolean
    stages: {Node}
  end

  --- `a && b || c`: each entry after the first with the operator before it.
  record Chain
    kind: "chain"
    ops: {string}
    parts: {Node}
  end

  --- Commands in turn. `apart[i]` says whether the one at `i` is run beside the rest (`&`).
  record List
    kind: "list"
    parts: {Node}
    apart: {boolean}
  end

  record If
    kind: "if"
    tests: {List}
    bodies: {List}
    otherwise?: List
  end

  record Loop
    kind: "loop"
    test: List
    --- Whether it runs until the test holds, not while it does.
    until_it: boolean
    body: List
  end

  record For
    kind: "for"
    name: string
    --- Nil for the positional parameters.
    words?: {Word}
    body: List
  end

  record Arm
    patterns: {Word}
    body: List
    --- ";;" ends the case, ";&" goes on with the next body.
    ending: string
  end

  record Case
    kind: "case"
    subject: Word
    arms: {Arm}
  end

  record Group
    kind: "group"
    body: List
    --- `(...)`, whose changes are its own.
    apart: boolean
  end

  record Function
    kind: "function"
    name: string
    body: Node
  end

  --- A command of several parts, with the redirections after it.
  record Redirected
    kind: "redirected"
    body: Node
    redirects: {Redirect}
  end

  type Node = Simple | Pipeline | Chain | List | If | Loop | For | Case | Group | Function | Redirected

  --- What [`Syntax.unescape`] gives.
  record Unescaped
    text: string
    --- Whether a `\c` ended it.
    ended: boolean
  end

  --- What a text was read as.
  record Outcome
    list?: List
    --- Why it could not be read.
    why?: string
    --- Whether it ended too early, so that another line may make it whole.
    more: boolean
    --- The line without which it stays so: the end of a here-document.
    until_line?: string
    --- Whether the text has nothing after the list.
    last: boolean
  end
end

--- Raised where a text cannot be read, and caught where the reading began.
local class Trouble
  why: string
  more: boolean
  until_line?: string
end

local ESCAPES <const>: {string: string} = {
  a = "\a", b = "\b", e = "\27", E = "\27", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v",
  ["\\"] = "\\", ["'"] = "'", ["\""] = "\"", ["?"] = "?",
}

--- What ends the words before it, where a command could begin.
local CLOSERS <const>: {string: boolean} = {
  ["then"] = true, ["else"] = true, ["elif"] = true, fi = true, ["do"] = true, done = true, esac = true, ["}"] = true,
}

--- The text of `s` with `\n`, `\033`, `\x1b` and the like read as in `$'...'`. `zero` is for `echo -e` and `printf %b`,
--- where an octal number begins with a zero.
function Syntax.unescape(s: string, zero: boolean): Syntax.Unescaped
  if s:find("\\", 1, true) == nil then return { text = s, ended = false } end
  local out: mut {string} = {}
  local at = 1
  while true do
    local slash = s:find("\\", at, true)
    if slash == nil then
      out[#out + 1] = s:sub(at)
      break
    end
    out[#out + 1] = s:sub(at, slash - 1)
    local ch = s:sub(slash + 1, slash + 1)
    local plain = ESCAPES[ch]
    if zero and ch == "c" then return { text = table.concat(out), ended = true } end
    if plain ~= nil then
      out[#out + 1] = plain
      at = slash + 2
    elseif ch == "x" and s:find("^%x", slash + 2) ~= nil then
      local digits = s:match("^%x%x?", slash + 2) or "0"
      out[#out + 1] = string.char(math.tointeger(tonumber(digits, 16)) or 0)
      at = slash + 2 + #digits
    elseif (ch == "u" or ch == "U") and s:find("^%x", slash + 2) ~= nil then
      local digits = s:match(if ch == "u" then "^%x%x?%x?%x?" else "^%x%x?%x?%x?%x?%x?" end, slash + 2) or "0"
      local code = math.tointeger(tonumber(digits, 16)) or 0
      out[#out + 1] = utf8.char(if code > 0x10ffff then 0xfffd else code end)
      at = slash + 2 + #digits
    elseif ch:find("^[0-7]") ~= nil then
      local digits = s:match(if zero and ch == "0" then "^0[0-7]?[0-7]?[0-7]?" else "^[0-7][0-7]?[0-7]?" end, slash + 1) or "0"
      out[#out + 1] = string.char((math.tointeger(tonumber(digits, 8)) or 0) & 255)
      at = slash + 1 + #digits
    else
      out[#out + 1] = "\\" .. ch
      at = slash + 2
    end
  end
  return { text = table.concat(out), ended = false }
end

local record Pending
  redirect: Syntax.Redirect
  ending: string
  tabs: boolean
  quoted: boolean
end

local class Reader
  mut text: string
  mut at: integer
  mut line: integer
  mut pending: mut {Pending}
  aliases: {string: string}
  --- The aliases being read, each to the place where its text ends, counted from the end of the whole.
  within: mut {string: integer}
  mut depth: integer
  --- Whether nothing comes after the text, so that its end ends a here-document.
  final: boolean

  function fail(self, why: string, more?: boolean, until_line?: string): never
    local trouble: Trouble = { why = why, more = more == true, until_line = until_line }
    error(trouble)
  end

  function cut(self, what: string, until_line?: string): never
    self:fail("unexpected end of input before " .. what, true, until_line)
  end

  function peek(self, n?: integer): string
    return self.text:sub(self.at, self.at + (n or 1) - 1)
  end

  function ended(self): boolean
    return self.at > #self.text
  end

  --- Passes over blanks, lines joined by a backslash, and a comment.
  function blanks(self)
    while true do
      local _, last = self.text:find("^[ \t\r]+", self.at)
      if last ~= nil then self.at = last + 1 end
      local ch = self:peek()
      if ch == "\\" and self:peek(2) == "\\\n" then
        self.at = self.at + 2
        self.line = self.line + 1
      elseif ch == "\\" and self.at == #self.text then
        self:cut("the line after \\")
      elseif ch == "#" then
        self.at = self.text:find("\n", self.at, true) or (#self.text + 1)
      elseif last == nil then
        return
      end
    end
  end

  --- Takes a new line, and with it the here-documents it begins.
  function newline(self)
    self.at = self.at + 1
    self.line = self.line + 1
    local pending = self.pending
    self.pending = {}
    for _, one in ipairs(pending) do
      self:document(one)
    end
  end

  function document(self, one: Pending)
    local lines: mut {string} = {}
    while true do
      if self:ended() then
        if self.final then break end
        self:cut("the line " .. one.ending .. " of a here-document", one.ending)
      end
      local stop = self.text:find("\n", self.at, true)
      local line = self.text:sub(self.at, (stop or (#self.text + 1)) - 1)
      self.at = (stop or #self.text) + 1
      self.line = self.line + 1
      if one.tabs then line = line:gsub("^\t+", "") end
      if line == one.ending then break end
      if stop == nil and not self.final then
        self:cut("the line " .. one.ending .. " of a here-document")
      end
      lines[#lines + 1] = line .. "\n"
    end
    local text = table.concat(lines)
    if one.quoted then
      one.redirect.target = { { kind = "text", text = text, quoted = true } }
      return
    end
    local inner: Reader = { text = text, at = 1, line = self.line, pending = {}, aliases = {}, within = {}, depth = self.depth, final = true }
    one.redirect.target = inner:quoted("")
  end

  --- Passes over blanks, comments and new lines.
  function gap(self)
    while true do
      self:blanks()
      if self:peek() ~= "\n" then return end
      self:newline()
    end
  end

  --- The parts up to `close` ("\"", or "" for the end of the text), read as between double quotes.
  function quoted(self, close: string): Syntax.Word
    local parts: mut {Syntax.Part} = {}
    local text: mut {string} = {}
    local function flush(always?: boolean)
      if #text > 0 or always == true then
        parts[#parts + 1] = { kind = "text", text = table.concat(text), quoted = true }
        text = {}
      end
    end
    while true do
      local from = self.at
      local stop = self.text:find("[\"\\$`\n]", from) or (#self.text + 1)
      if stop > from then text[#text + 1] = self.text:sub(from, stop - 1) end
      self.at = stop
      if self:ended() then
        if close ~= "" then self:cut("the \" that closes the quotes") end
        break
      end
      local ch = self:peek()
      if ch == "\"" then
        self.at = self.at + 1
        if close ~= "" then break end
        text[#text + 1] = ch
      elseif ch == "\n" then
        text[#text + 1] = ch
        self.at = self.at + 1
        self.line = self.line + 1
      elseif ch == "\\" then
        local after = self.text:sub(stop + 1, stop + 1)
        if after == "\n" then
          self.line = self.line + 1
        elseif after == "$" or after == "`" or after == "\\" or (after == "\"" and close ~= "") then
          text[#text + 1] = after
        else
          text[#text + 1] = "\\" .. after
        end
        self.at = stop + 2
      else
        local part = self:dollar(true)
        if part == nil then
          text[#text + 1] = "$"
        else
          flush()
          parts[#parts + 1] = part
        end
      end
    end
    flush(#parts == 0)
    return parts
  end

  --- What `$` or a backquote begins, or nil where the `$` is one alone, which is then passed.
  function dollar(self, quoted: boolean): Syntax.Part?
    if self:peek() == "`" then return self:backquoted(quoted) end
    if self:peek(3) == "$((" then
      local part = self:sum(quoted)
      if part ~= nil then return part end
    end
    if self:peek(2) == "$(" then
      self.at = self.at + 2
      local body = self:list(")")
      if self:peek() ~= ")" then self:cut("the ) of $(") end
      self.at = self.at + 1
      return { kind = "capture", body = body, quoted = quoted }
    end
    if self:peek(2) == "${" then
      self.at = self.at + 2
      return self:braced(quoted)
    end
    self.at = self.at + 1
    local name = self.text:match("^[%a_][%w_]*", self.at) or self.text:match("^[%d@*#?$!-]", self.at)
    if name == nil then return nil end
    self.at = self.at + #name
    return { kind = "param", name = name, op = "", quoted = quoted }
  end

  function backquoted(self, quoted: boolean): Syntax.Part
    local out: mut {string} = {}
    self.at = self.at + 1
    while true do
      local stop = self.text:find("[`\\]", self.at)
      if stop == nil then self:cut("the ` that closes the quotes") end
      out[#out + 1] = self.text:sub(self.at, stop - 1)
      if self.text:sub(stop, stop) == "`" then
        self.at = stop + 1
        break
      end
      local after = self.text:sub(stop + 1, stop + 1)
      out[#out + 1] = if after == "`" or after == "\\" or after == "$" or (quoted and after == "\"") then after else "\\" .. after end
      self.at = stop + 2
    end
    local inner: Reader = { text = table.concat(out), at = 1, line = self.line, pending = {}, aliases = self.aliases, within = {}, depth = self.depth, final = true }
    return { kind = "capture", body = inner:whole(), quoted = quoted }
  end

  --- `$((...))`, or nil, with nothing passed, where the parentheses do not close as one.
  function sum(self, quoted: boolean): Syntax.Part?
    local start = self.at
    local depth = 0
    local at = start + 3
    while true do
      local stop = self.text:find("[()]", at)
      if stop == nil then self:cut("the )) of $((") end
      at = stop + 1
      if self.text:sub(stop, stop) == "(" then
        depth = depth + 1
      elseif depth > 0 then
        depth = depth - 1
      elseif self.text:sub(stop, stop + 1) == "))" then
        local inner: Reader = { text = self.text:sub(start + 3, stop - 1), at = 1, line = self.line, pending = {}, aliases = {}, within = {}, depth = self.depth, final = true }
        self.at = stop + 2
        return { kind = "sum", body = inner:quoted(""), quoted = quoted }
      else
        return nil
      end
    end
  end

  --- The rest of `${...}`.
  function braced(self, quoted: boolean): Syntax.Part
    if self:peek() == "#" and self:peek(2) ~= "#}" then
      local name = self.text:match("^#([%a_][%w_]*)}", self.at) or self.text:match("^#([%d@*?$!-]+)}", self.at)
      if name ~= nil then
        self.at = self.at + #name + 2
        return { kind = "param", name = name, op = "#", quoted = quoted }
      end
    end
    local name = self.text:match("^[%a_][%w_]*", self.at) or self.text:match("^%d+", self.at) or self.text:match("^[@*#?$!-]", self.at)
    if name == nil then
      if self:ended() then self:cut("the } of ${") end
      self:fail("${ needs a name")
    end
    self.at = self.at + #name
    if self:peek() == "}" then
      self.at = self.at + 1
      return { kind = "param", name = name, op = "", quoted = quoted }
    end
    local op = self.text:match("^:[-=?+]", self.at) or self.text:match("^##", self.at) or self.text:match("^%%%%", self.at) or
      self.text:match("^//", self.at) or self.text:match("^[-=?+#%%/:]", self.at)
    if op == nil then
      if self:ended() then self:cut("the } of ${") end
      self:fail("${" .. name .. self:peek() .. " is not valid in ${name}")
    end
    self.at = self.at + #op
    -- What a pattern is made of is quoted by its own quotes alone.
    local whole = quoted and op:find("^:?[-=?+]") ~= nil
    local taken = self:until_brace(whole, op == "/" or op == "//")
    local with: Syntax.Word? = nil
    if self:peek() == "/" then
      self.at = self.at + 1
      with = self:until_brace(quoted, false)
    end
    self.at = self.at + 1
    return { kind = "param", name = name, op = op, arg = taken, with = with, quoted = quoted }
  end

  --- The word up to the `}` that closes `${`, or a `/` where `slash` says so, with that character left.
  function until_brace(self, quoted: boolean, slash: boolean): Syntax.Word
    local parts: mut {Syntax.Part} = {}
    while true do
      if self:ended() then self:cut("the } of ${") end
      local ch = self:peek()
      if ch == "}" or (slash and ch == "/") then return parts end
      self:piece(parts, quoted, "^[^}\"'\\$`/\n]+")
    end
  end

  --- Adds the next piece of a word to `parts`: quotes, an expansion, or the text that `plain` matches.
  function piece(self, parts: mut {Syntax.Part}, quoted: boolean, plain: string)
    local ch = self:peek()
    if ch == "\"" then
      self.at = self.at + 1
      for _, part in ipairs(self:quoted("\"")) do
        parts[#parts + 1] = part
      end
    elseif ch == "'" and not quoted then
      local stop = self.text:find("'", self.at + 1, true)
      if stop == nil then self:cut("the ' that closes the quotes") end
      self:keep(parts, self.text:sub(self.at + 1, stop - 1), true)
      self.at = stop + 1
    elseif ch == "\\" then
      local after = self.text:sub(self.at + 1, self.at + 1)
      if after == "" then self:cut("the character after \\") end
      if after ~= "\n" then self:keep(parts, after, true) else self.line = self.line + 1 end
      self.at = self.at + 2
    elseif self:peek(2) == "$'" and not quoted then
      local stop = self.at + 2
      while true do
        local found = self.text:find("['\\]", stop)
        if found == nil then self:cut("the ' that closes $'") end
        if self.text:sub(found, found) == "'" then
          stop = found
          break
        end
        stop = found + 2
      end
      local text = Syntax.unescape(self.text:sub(self.at + 2, stop - 1), false).text
      parts[#parts + 1] = { kind = "text", text = text, quoted = true }
      self.at = stop + 1
    elseif ch == "$" or ch == "`" then
      local part = self:dollar(quoted)
      parts[#parts + 1] = part or { kind = "text", text = "$", quoted = quoted }
    else
      local text = self.text:match(plain, self.at) or ch
      parts[#parts + 1] = { kind = "text", text = text, quoted = quoted }
      self.at = self.at + #text
    end
  end

  --- Adds quoted text, and counts the lines it goes over.
  function keep(self, parts: mut {Syntax.Part}, text: string, quoted: boolean)
    parts[#parts + 1] = { kind = "text", text = text, quoted = quoted }
    local _, lines = text:gsub("\n", "")
    self.line = self.line + lines
  end

  --- A word, or nil where none begins here.
  function word(self): Syntax.Word?
    local parts: mut {Syntax.Part} = {}
    while not self:ended() and self.text:find("^[ \t\r\n|&;<>()]", self.at) == nil do
      self:piece(parts, false, "^[^ \t\r\n|&;<>()\"'\\$`]+")
    end
    if #parts == 0 then return nil end
    return parts
  end

  --- The word that stands here with nothing quoted in it, not passed.
  function bare(self): string?
    return self.text:match("^([^ \t\r\n|&;<>()\"'\\$`]+)%f[ \t\r\n|&;<>()\0]", self.at)
  end

  function redirect(self): Syntax.Redirect?
    local digits = self.text:match("^(%d+)[<>]", self.at) or ""
    local at = self.at + #digits
    local op = self.text:match("^<<[-<]", at) or self.text:match("^&>>", at) or self.text:match("^[<>]?[<>]&?", at)
    if self.text:find("^&>", at) ~= nil and op == nil then op = "&>" end
    if op == nil or (digits ~= "" and op:sub(1, 1) == "&") then return nil end
    if op == "<<&" or op == ">>&" or op == "<>&" then op = op:sub(1, 2) end
    if op == ">" and self.text:sub(at + 1, at + 1) == "|" then op = ">|" end
    if op == "><" then self:fail("> needs a file before <") end
    self.at = at + #op
    self:blanks()
    local fd = if digits == "" then nil else math.tointeger(tonumber(digits)) end
    local begins = self.at
    local target = self:word()
    if target == nil then
      if self:peek() == "(" then
        self:fail("this shell does not support " .. op .. "(...): use a pipe or a file")
      end
      self:fail(op .. (if op == "<<<" then " needs a word" else " needs a file" end))
    end
    local one: Syntax.Redirect = { fd = fd, op = op, target = target }
    if op == "<<" or op == "<<-" then
      local raw = self.text:sub(begins, self.at - 1)
      local ending, _ = raw:gsub("['\"\\]", "")
      self.pending[#self.pending + 1] = { redirect = one, ending = ending, tabs = op == "<<-", quoted = raw ~= ending }
    end
    return one
  end

  function simple(self): Syntax.Node
    local assigns: mut {Syntax.Assign} = {}
    local words: mut {Syntax.Word} = {}
    local redirects: mut {Syntax.Redirect} = {}
    local line = self.line
    local spread = true
    while true do
      self:blanks()
      local one = self:redirect()
      if one ~= nil then
        redirects[#redirects + 1] = one
      else
        local name, more = self.text:match("^([%a_][%w_]*)(%+?)=", self.at)
        if #words == 0 and name ~= nil then
          self.at = self.at + #name + #(more or "") + 1
          local value = self:word()
          if value == nil and self:peek() == "(" then
            self:fail("this shell does not support arrays; use `set -- a b` and `$1` for a list")
          end
          assigns[#assigns + 1] = { name = name, more = more == "+", value = value or {} }
        elseif not (spread and self:alias()) then
          local word = self:word()
          if word == nil then break end
          words[#words + 1] = word
          spread = false
        end
      end
    end
    if #assigns == 0 and #words == 0 and #redirects == 0 then
      if self:ended() then self:cut("a command") end
      self:fail("expected a command, not " .. self:shown())
    end
    self:blanks()
    if #words == 1 and #assigns == 0 and self:peek() == "(" then
      local first = words[1]
      local part = if first ~= nil then first[1] else nil end
      self.at = self.at + 1
      self:blanks()
      if part == nil or first == nil or #first ~= 1 or part.kind ~= "text" or part.quoted or self:peek() ~= ")" then
        self:fail("( is not expected here")
      end
      self.at = self.at + 1
      return self:body_of(part.text)
    end
    return { kind = "simple", line = line, assigns = assigns, words = words, redirects = redirects, test = false }
  end

  --- The words of `[[`, up to its `]]`: the marks of the language are words of it.
  function tests(self): Syntax.Node
    local words: mut {Syntax.Word} = {}
    local line = self.line
    while true do
      self:gap()
      if self:ended() then self:cut("]]") end
      local before = words[#words]
      local part = if before ~= nil then before[1] else nil end
      local matches = part ~= nil and part.kind == "text" and not part.quoted and part.text == "=~"
      local mark = self.text:match("^&&", self.at) or self.text:match("^||", self.at) or self.text:match("^[()<>]", self.at)
      if mark ~= nil and not matches then
        self.at = self.at + #mark
        words[#words + 1] = { { kind = "text", text = mark, quoted = false } }
      else
        local last = self:bare() == "]]"
        local word = if matches then self:expression() else self:word() end
        if word == nil then self:fail(self:shown() .. " is not expected here") end
        words[#words + 1] = word
        if last then break end
      end
    end
    return { kind = "simple", line = line, assigns = {}, words = words, redirects = {}, test = true }
  end

  --- The regular expression after `=~`: a word in which `(`, `)` and `|` are its own.
  function expression(self): Syntax.Word?
    local parts: mut {Syntax.Part} = {}
    while true do
      self:piece(parts, false, "^[^ \t\r\n&;<>\"'\\$`]+")
      if self:ended() or self:peek():find("[ \t\r\n&;<>]") ~= nil then break end
    end
    if #parts == 0 then return nil end
    return parts
  end

  --- `((...))` as the command `let`, or nil where the parentheses are those of commands.
  function let(self): Syntax.Node?
    local depth = 0
    local at = self.at
    while at <= #self.text do
      local ch = self.text:sub(at, at)
      if ch == "(" then depth = depth + 1 end
      if ch == ")" then
        depth = depth - 1
        if depth == 1 then
          if self.text:sub(at + 1, at + 1) ~= ")" then return nil end
          local inner: Reader = { text = self.text:sub(self.at + 2, at - 1), at = 1, line = self.line, pending = {}, aliases = {}, within = {},
            depth = self.depth, final = true }
          self.at = at + 2
          return { kind = "simple", line = self.line, assigns = {}, words = { { { kind = "text", text = "let", quoted = true } }, inner:quoted("") },
            redirects = {}, test = false }
        end
      end
      at = at + 1
    end
    return nil
  end

  --- What stands here, for a message.
  function shown(self): string
    if self:peek() == "\n" then return "the end of the line" end
    return "`" .. (self:bare() or self.text:match("^[|&;<>()][|&;]?", self.at) or self:peek()) .. "`"
  end

  function body_of(self, name: string): Syntax.Node
    self:gap()
    return { kind = "function", name = name, body = self:command() }
  end

  --- Puts the text of an alias in the place of the word that names it.
  function alias(self): boolean
    local name = self:bare()
    if name == nil then return false end
    local text = self.aliases[name]
    local ends = self.within[name]
    if text == nil or (ends ~= nil and #self.text - self.at >= ends) then return false end
    local after = self.at + #name
    self.within[name] = #self.text - after + 1
    self.text = self.text:sub(1, self.at - 1) .. text .. self.text:sub(after)
    return true
  end

  --- Passes the word `name`, which must stand here.
  function want(self, name: string)
    self:gap()
    if self:bare() ~= name then
      if self:ended() then self:cut("`" .. name .. "`") end
      self:fail("`" .. name .. "` is expected, not " .. self:shown())
    end
    self.at = self.at + #name
  end

  function command(self): Syntax.Node
    self.depth = self.depth + 1
    if self.depth > 150 then self:fail("commands are nested too deep") end
    self:blanks()
    local node = self:compound()
    if node == nil then
      node = self:simple()
    else
      local redirects: mut {Syntax.Redirect} = {}
      while true do
        self:blanks()
        local one = self:redirect()
        if one == nil then break end
        redirects[#redirects + 1] = one
      end
      if #redirects > 0 then node = { kind = "redirected", body = node, redirects = redirects } end
    end
    self.depth = self.depth - 1
    return node
  end

  function compound(self): Syntax.Node?
    if self:peek(2) == "((" then
      local node = self:let()
      if node ~= nil then return node end
    end
    if self:peek() == "(" then
      self.at = self.at + 1
      local body = self:list(")")
      if self:peek() ~= ")" then self:cut("the ) of (") end
      self.at = self.at + 1
      return { kind = "group", body = body, apart = true }
    end
    local name = self:bare()
    if name == "{" then
      self.at = self.at + 1
      local body = self:list()
      self:want("}")
      return { kind = "group", body = body, apart = false }
    elseif name == "[[" then
      return self:tests()
    elseif name == "if" then
      return self:choice()
    elseif name == "while" or name == "until" then
      self.at = self.at + 5
      local test = self:list()
      return { kind = "loop", test = test, until_it = name == "until", body = self:done_body() }
    elseif name == "for" then
      self.at = self.at + 3
      return self:for_each()
    elseif name == "case" then
      self.at = self.at + 4
      return self:case()
    elseif name == "function" then
      self.at = self.at + 8
      self:blanks()
      local called = self:bare()
      if called == nil then self:fail("function needs a name") end
      self.at = self.at + #called
      self:blanks()
      if self.text:find("^%(%s*%)", self.at) ~= nil then
        self.at = (self.text:find(")", self.at, true) or self.at) + 1
      end
      return self:body_of(called)
    elseif name ~= nil and CLOSERS[name] == true then
      self:fail("`" .. name .. "` is not expected here")
    end
    return nil
  end

  function done_body(self): Syntax.List
    self:want("do")
    local body = self:list()
    self:want("done")
    return body
  end

  function choice(self): Syntax.Node
    local tests: mut {Syntax.List} = {}
    local bodies: mut {Syntax.List} = {}
    local otherwise: Syntax.List? = nil
    local word = "if"
    while word == "if" or word == "elif" do
      self:want(word)
      tests[#tests + 1] = self:list()
      self:want("then")
      bodies[#bodies + 1] = self:list()
      self:gap()
      word = self:bare() or ""
    end
    if word == "else" then
      self:want("else")
      otherwise = self:list()
    end
    self:want("fi")
    return { kind = "if", tests = tests, bodies = bodies, otherwise = otherwise }
  end

  function for_each(self): Syntax.Node
    self:blanks()
    local name = self.text:match("^[%a_][%w_]*", self.at)
    if name == nil then
      if self:ended() then self:cut("the name after for") end
      self:fail("for needs a name")
    end
    self.at = self.at + #name
    local words: mut {Syntax.Word}? = nil
    self:gap()
    if self:bare() == "in" then
      self.at = self.at + 2
      local list: mut {Syntax.Word} = {}
      while true do
        self:blanks()
        local word = self:word()
        if word == nil then break end
        list[#list + 1] = word
      end
      words = list
    end
    self:blanks()
    if self:peek() == ";" then self.at = self.at + 1 end
    return { kind = "for", name = name, words = words, body = self:done_body() }
  end

  function case(self): Syntax.Node
    self:blanks()
    local subject = self:word()
    if subject == nil then self:fail("case needs a word") end
    self:want("in")
    local arms: mut {Syntax.Arm} = {}
    while true do
      self:gap()
      if self:bare() == "esac" then break end
      if self:peek() == "(" then self.at = self.at + 1 end
      local patterns: mut {Syntax.Word} = {}
      while true do
        self:blanks()
        local pattern = self:word()
        if pattern == nil then
          if self:ended() then self:cut("esac") end
          self:fail("expected a pattern, not " .. self:shown())
        end
        patterns[#patterns + 1] = pattern
        self:blanks()
        if self:peek() ~= "|" then break end
        self.at = self.at + 1
      end
      if self:peek() ~= ")" then
        if self:ended() then self:cut("the ) after a pattern") end
        self:fail("expected ), not " .. self:shown())
      end
      self.at = self.at + 1
      local body = self:list(";;")
      local ending = self:peek(2)
      if ending == ";;" or ending == ";&" then self.at = self.at + 2 else ending = ";;" end
      arms[#arms + 1] = { patterns = patterns, body = body, ending = ending }
    end
    self:want("esac")
    return { kind = "case", subject = subject, arms = arms }
  end

  function pipeline(self): Syntax.Node
    self:blanks()
    local negated = false
    while self:bare() == "!" do
      negated = not negated
      self.at = self.at + 1
      self:blanks()
    end
    local stages: mut {Syntax.Node} = { self:command() }
    while true do
      self:blanks()
      if self:peek() ~= "|" or self:peek(2) == "||" then break end
      self.at = self.at + 1
      if self:peek() == "&" then
        -- `|&` sends the errors too.
        self.at = self.at + 1
        local before = table.remove(stages)!
        stages[#stages + 1] = { kind = "redirected", body = before,
          redirects = { { fd = 2, op = ">&", target = { { kind = "text", text = "1", quoted = true } } } } }
      end
      self:gap()
      stages[#stages + 1] = self:command()
    end
    local first = stages[1]
    if first ~= nil and #stages == 1 and not negated then return first end
    return { kind = "pipeline", negated = negated, stages = stages }
  end

  function chain(self): Syntax.Node
    local ops: mut {string} = {}
    local parts: mut {Syntax.Node} = { self:pipeline() }
    while true do
      self:blanks()
      local op = self:peek(2)
      if op ~= "&&" and op ~= "||" then break end
      self.at = self.at + 2
      self:gap()
      ops[#ops + 1] = op
      parts[#parts + 1] = self:pipeline()
    end
    local first = parts[1]
    if first ~= nil and #parts == 1 then return first end
    return { kind = "chain", ops = ops, parts = parts }
  end

  --- Commands up to `close`, or to a word that closes what holds them, with that left.
  function list(self, close?: string): Syntax.List
    local parts: mut {Syntax.Node} = {}
    local apart: mut {boolean} = {}
    while true do
      self:gap()
      if self:ended() then break end
      if self:peek() == ")" or self:peek(2) == ";;" or self:peek(2) == ";&" then
        if close == nil then self:fail(self:shown() .. " is not expected here") end
        break
      end
      local word = self:bare()
      if word ~= nil and CLOSERS[word] == true then break end
      parts[#parts + 1] = self:chain()
      self:blanks()
      local ch = self:peek()
      apart[#apart + 1] = ch == "&"
      if ch == "&" or (ch == ";" and self:peek(2) ~= ";;" and self:peek(2) ~= ";&") then
        self.at = self.at + 1
      elseif ch ~= "\n" then
        break
      end
    end
    return { kind = "list", parts = parts, apart = apart }
  end

  --- The commands of the next line that has any, and of those it goes on with; nil at the end.
  function next_line(self): Syntax.List?
    self:gap()
    if self:ended() then return nil end
    local parts: mut {Syntax.Node} = {}
    local apart: mut {boolean} = {}
    while true do
      parts[#parts + 1] = self:chain()
      self:blanks()
      local ch = self:peek()
      apart[#apart + 1] = ch == "&"
      if ch == "&" or (ch == ";" and self:peek(2) ~= ";;" and self:peek(2) ~= ";&") then
        self.at = self.at + 1
        self:blanks()
        ch = self:peek()
        if ch ~= "\n" and not self:ended() then continue end
      end
      if self:ended() then break end
      if ch ~= "\n" then self:fail(self:shown() .. " is not expected here") end
      self:newline()
      break
    end
    return { kind = "list", parts = parts, apart = apart }
  end

  --- All of the text.
  function whole(self): Syntax.List
    local list = self:list()
    if not self:ended() then self:fail(self:shown() .. " is not expected here") end
    local one = self.pending[1]
    if one ~= nil then self:cut("the line " .. one.ending .. " of a here-document") end
    return list
  end
end

--- What `read` of `reader` gives, or why it gives nothing.
local function outcome(reader: Reader, read: function(): Syntax.List?): Syntax.Outcome
  local list: Syntax.List? = nil
  local ok, trouble = pcall(function() list = read() end)
  if ok then
    return { list = list, why = nil, more = false, last = reader.text:find("%S", reader.at) == nil }
  end
  if trouble is Trouble then
    return { list = nil, why = "line " .. tostring(reader.line) .. ": " .. trouble.why, more = trouble.more, until_line = trouble.until_line, last = false }
  end
  error(trouble, 0)
end

--- Reads `text`, which may not be whole. `aliases` stand for the first word of a command.
function Syntax.read(text: string, aliases: {string: string}): Syntax.Outcome
  local reader: Reader = { text = text, at = 1, line = 1, pending = {}, aliases = aliases, within = {}, depth = 0, final = false }
  return outcome(reader, function(): Syntax.List? return reader:whole() end)
end

--- Reads the whole of a program, `text`, a line's commands at each call: neither a list nor a reason at the end. What a
--- line does, such as an alias, stands for those after it.
function Syntax.lines(text: string, aliases: {string: string}): function(): Syntax.Outcome
  local reader: Reader = { text = text, at = 1, line = 1, pending = {}, aliases = aliases, within = {}, depth = 0, final = true }
  return function(): Syntax.Outcome
    return outcome(reader, function(): Syntax.List? return reader:next_line() end)
  end
end

--- `text` as one word of the language, quoted where it must be.
function Syntax.quote(text: string): string
  if text ~= "" and text:find("[^%w@%%+=:,./_~-]") == nil and not String.starts_with(text, "~") then
    return text
  end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

return Syntax
