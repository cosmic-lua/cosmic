--- `test`, `[` and `[[`: what is asked of files, texts and numbers.

local Arithmetic = require("internal.shell.arithmetic")
local type Commands = require("internal.shell.command")
local type Syntax = require("internal.shell.syntax")
local Pattern = require("internal.shell.pattern")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local type Command = Commands.Command

local BINARY <const>: {string: boolean} = {
  ["="] = true, ["=="] = true, ["!="] = true, ["<"] = true, [">"] = true, ["=~"] = true, ["-eq"] = true, ["-ne"] = true,
  ["-lt"] = true, ["-le"] = true, ["-gt"] = true, ["-ge"] = true, ["-nt"] = true, ["-ot"] = true, ["-ef"] = true,
}

--- What `[[` asks of the shell for its words.
local interface Expands
  text: function(Expands, Syntax.Word): string
  pattern: function(Expands, Syntax.Word): string
  expression: function(Expands, Syntax.Word): string
  sum: function(Expands, string): integer
end

--- Holds the text `left` against the regular expression `right`.
local function matches(command: Command, left: string, right: string): boolean
  local pattern, why = Pattern.compile(right, true, "")
  if pattern == nil then command:stop(why.message, 2) end
  return pattern:test(left)
end

--- Whether the numbers stand as `op` says.
local function compare(a: integer, op: string, b: integer): boolean
  if op == "-eq" then return a == b end
  if op == "-ne" then return a ~= b end
  if op == "-lt" then return a < b end
  if op == "-le" then return a <= b end
  if op == "-gt" then return a > b end
  return a >= b
end

local class Reader
  command: Command
  words: {string}
  mut at: integer

  function number(self, text: string): integer
    local n = Arithmetic.decimal(text)
    if n == nil then self.command:stop("`" .. text .. "` is not a number", 2) end
    return n
  end

  function allowed(self, name: string, letter: "r" | "w" | "x"): boolean
    local found = self.command:stat(name)
    if found == nil then return false end
    local ok, _, errno = sys.access(self.command:path(name), if letter == "r" then 4 elseif letter == "w" then 2 else 1 end)
    if ok then return true end
    return errno == sys.ENOSYS
  end

  function unary(self, op: string, operand: string): boolean?
    local command = self.command
    if op == "-n" then return operand ~= "" end
    if op == "-z" then return operand == "" end
    if op == "-v" then return command.host:get(operand) ~= nil end
    if op == "-e" or op == "-a" then return command:stat(operand) ~= nil end
    if op == "-t" then
      local open = command.host:descriptor(self:number(operand))
      local fd = if open ~= nil then open.fd else nil end
      return fd ~= nil and Proc.tty(fd)
    end
    if op == "-r" then return self:allowed(operand, "r") end
    if op == "-w" then return self:allowed(operand, "w") end
    if op == "-x" then return self:allowed(operand, "x") end
    if op == "-L" or op == "-h" then
      local found = command:stat(operand, true)
      return found ~= nil and found.kind == "link"
    end
    local found = command:stat(operand)
    if op == "-f" then return found ~= nil and found.kind == "file" end
    if op == "-d" then return found ~= nil and found.kind == "dir" end
    if op == "-s" then return found ~= nil and found.size > 0 end
    if op == "-p" then return found ~= nil and found.kind == "fifo" end
    if op == "-S" then return found ~= nil and found.kind == "socket" end
    if op == "-b" or op == "-c" then
      return found ~= nil and (found.mode & 0xf000) == (if op == "-b" then 0x6000 else 0x2000 end)
    end
    if op == "-u" then return found ~= nil and (found.mode & 0x800) ~= 0 end
    if op == "-g" then return found ~= nil and (found.mode & 0x400) ~= 0 end
    if op == "-k" then return found ~= nil and (found.mode & 0x200) ~= 0 end
    if op == "-O" then return found ~= nil and found.uid == sys.geteuid() end
    if op == "-G" then return found ~= nil and found.gid == sys.getegid() end
    return nil
  end

  function binary(self, left: string, op: string, right: string): boolean
    if op == "=" or op == "==" then return left == right end
    if op == "!=" then return left ~= right end
    if op == "<" then return left < right end
    if op == ">" then return left > right end
    if op == "=~" then return matches(self.command, left, right) end
    if op == "-nt" or op == "-ot" or op == "-ef" then
      local a, b = self.command:stat(left), self.command:stat(right)
      if op == "-ef" then return a ~= nil and b ~= nil and a.dev == b.dev and a.ino == b.ino end
      if op == "-ot" then a, b = b, a end
      if a == nil then return false end
      return b == nil or a.mtime > b.mtime or (a.mtime == b.mtime and a.mtime_ns > b.mtime_ns)
    end
    return compare(self:number(left), op, self:number(right))
  end

  function primary(self): boolean
    local words, at = self.words, self.at
    local word = words[at]
    if word == nil then self.command:stop("something to test is missing", 2) end
    local after = words[at + 1]
    local third = words[at + 2]
    if after ~= nil and third ~= nil and BINARY[after] == true then
      self.at = at + 3
      return self:binary(word, after, third)
    end
    if word == "!" and after ~= nil then
      self.at = at + 1
      return not self:primary()
    end
    if word == "(" and after ~= nil then
      self.at = at + 1
      local value = self:either()
      if words[self.at] ~= ")" then self.command:stop("( has no )", 2) end
      self.at = self.at + 1
      return value
    end
    if after ~= nil and word:find("^%-%a$") ~= nil then
      local value = self:unary(word, after)
      if value ~= nil then
        self.at = at + 2
        return value
      end
    end
    self.at = at + 1
    return word ~= ""
  end

  function both(self): boolean
    local value = self:primary()
    while self.words[self.at] == "-a" do
      self.at = self.at + 1
      local right = self:primary()
      value = value and right
    end
    return value
  end

  function either(self): boolean
    local value = self:both()
    while self.words[self.at] == "-o" do
      self.at = self.at + 1
      local right = self:both()
      value = value or right
    end
    return value
  end
end

--- The mark that `word` is, as `&&` or `-f`, where nothing of it is quoted or expanded.
local function mark_of(word: Syntax.Word?): string?
  if word == nil then return nil end
  local part = word[1]
  if #word ~= 1 or part == nil or part.kind ~= "text" or part.quoted then return nil end
  return part.text
end

--- Reads the words of `[[`, and expands those that decide.
local class Double
  tests: Reader
  words: {Syntax.Word}
  shell: Expands
  mut at: integer

  --- The next test. Where `live` is false, it is read and not made.
  function primary(self, live: boolean): boolean
    local at = self.at
    local word = self.words[at]
    if word == nil then self.tests.command:stop("something to test is missing", 2) end
    local mark = mark_of(word)
    local after = self.words[at + 1]
    if mark == "!" and after ~= nil then
      self.at = at + 1
      return not self:primary(live)
    end
    if mark == "(" and after ~= nil then
      self.at = at + 1
      local value = self:either(live)
      if mark_of(self.words[self.at]) ~= ")" then self.tests.command:stop("( has no )", 2) end
      self.at = self.at + 1
      return value
    end
    local op = mark_of(after)
    local right = self.words[at + 2]
    if op ~= nil and right ~= nil and BINARY[op] == true then
      self.at = at + 3
      return live and self:binary(word, op, right)
    end
    if mark ~= nil and after ~= nil and mark:find("^%-%a$") ~= nil and op ~= "&&" and op ~= "||" and op ~= ")" then
      self.at = at + 2
      if not live then return false end
      local value = self.tests:unary(mark, self.shell:text(after))
      if value == nil then self.tests.command:stop("`" .. mark .. "` is not a valid test", 2) end
      return value
    end
    self.at = at + 1
    return live and self.shell:text(word) ~= ""
  end

  function binary(self, left: Syntax.Word, op: string, right: Syntax.Word): boolean
    local shell = self.shell
    local text = shell:text(left)
    if op == "=" or op == "==" then return Pattern.matches(shell:pattern(right), text) end
    if op == "!=" then return not Pattern.matches(shell:pattern(right), text) end
    if op == "=~" then return matches(self.tests.command, text, shell:expression(right)) end
    if op:find("^%-[engl][qet]$") ~= nil and op ~= "-nt" then
      return compare(shell:sum(text), op, shell:sum(shell:text(right)))
    end
    return self.tests:binary(text, op, shell:text(right))
  end

  function both(self, live: boolean): boolean
    local value = self:primary(live)
    while mark_of(self.words[self.at]) == "&&" do
      self.at = self.at + 1
      local right = self:primary(live and value)
      value = value and right
    end
    return value
  end

  function either(self, live: boolean): boolean
    local value = self:both(live)
    while mark_of(self.words[self.at]) == "||" do
      self.at = self.at + 1
      local right = self:both(live and not value)
      value = value or right
    end
    return value
  end
end

local record Test
end

--- The status of `[[`, whose words are `words`, with the `]]` that ends them.
function Test.double(command: Command, words: {Syntax.Word}, shell: Expands): integer
  local inner: mut {Syntax.Word} = {}
  for i, word in ipairs(words) do
    if i > 1 and i < #words then inner[#inner + 1] = word end
  end
  local reader: Double = { tests = { command = command, words = {}, at = 1 }, words = inner, shell = shell, at = 1 }
  local value = reader:either(true)
  local left = inner[reader.at]
  if left ~= nil then
    command:stop("`" .. (mark_of(left) or shell:text(left)) .. "` is not expected here", 2)
  end
  return if value then 0 else 1 end
end

--- The status of `test` with the words of `command`.
function Test.run(command: Command): integer
  local words: mut {string} = {}
  for _, word in ipairs(command.args) do
    words[#words + 1] = word
  end
  if command.name == "[" then
    if words[#words] ~= "]" then command:stop("the closing ] is missing", 2) end
    table.remove(words)
  end
  if #words == 0 then return 1 end
  local reader: Reader = { command = command, words = words, at = 1 }
  local value = reader:either()
  local left = words[reader.at]
  if left ~= nil then command:stop("`" .. left .. "` is not expected here", 2) end
  return if value then 0 else 1 end
end

return Test
