--- `test`, `[` and `[[`: what is asked of files, texts and numbers.

local Arithmetic = require("internal.shell.arithmetic")
local type Commands = require("internal.shell.command")
local Pattern = require("internal.shell.pattern")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local type Command = Commands.Command

local BINARY <const>: {string: boolean} = {
  ["="] = true, ["=="] = true, ["!="] = true, ["<"] = true, [">"] = true, ["=~"] = true, ["-eq"] = true, ["-ne"] = true,
  ["-lt"] = true, ["-le"] = true, ["-gt"] = true, ["-ge"] = true, ["-nt"] = true, ["-ot"] = true, ["-ef"] = true,
}

local class Reader
  command: Command
  words: {string}
  --- Whether it is `[[`, whose right side is a pattern.
  double: boolean
  mut at: integer

  function number(self, text: string): integer
    local n = Arithmetic.number(text)
    if n == nil then self.command:stop("`" .. text .. "` is no number", 2) end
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
    if op == "=" or op == "==" then
      return if self.double then Pattern.matches(right, left) else left == right end
    end
    if op == "!=" then
      return if self.double then not Pattern.matches(right, left) else left ~= right end
    end
    if op == "<" then return left < right end
    if op == ">" then return left > right end
    if op == "=~" then
      local pattern, why = Pattern.compile(right, true, "")
      if pattern == nil then self.command:stop(why.message, 2) end
      return pattern:test(left)
    end
    if op == "-nt" or op == "-ot" or op == "-ef" then
      local a, b = self.command:stat(left), self.command:stat(right)
      if op == "-ef" then return a ~= nil and b ~= nil and a.dev == b.dev and a.ino == b.ino end
      if op == "-ot" then a, b = b, a end
      if a == nil then return false end
      return b == nil or a.mtime > b.mtime or (a.mtime == b.mtime and a.mtime_ns > b.mtime_ns)
    end
    local a, b = self:number(left), self:number(right)
    if op == "-eq" then return a == b end
    if op == "-ne" then return a ~= b end
    if op == "-lt" then return a < b end
    if op == "-le" then return a <= b end
    if op == "-gt" then return a > b end
    return a >= b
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
    while self.words[self.at] == "-a" or self.words[self.at] == "&&" do
      self.at = self.at + 1
      local right = self:primary()
      value = value and right
    end
    return value
  end

  function either(self): boolean
    local value = self:both()
    while self.words[self.at] == "-o" or self.words[self.at] == "||" do
      self.at = self.at + 1
      local right = self:both()
      value = value or right
    end
    return value
  end
end

local record Test
end

--- The status of `test` with the words of `command`.
function Test.run(command: Command): integer
  local words: mut {string} = {}
  for _, word in ipairs(command.args) do
    words[#words + 1] = word
  end
  local close = if command.name == "[" then "]" elseif command.name == "[[" then "]]" else nil end
  if close ~= nil then
    if words[#words] ~= close then command:stop("the closing " .. close .. " is missing", 2) end
    table.remove(words)
  end
  if #words == 0 then return 1 end
  local reader: Reader = { command = command, words = words, double = command.name == "[[", at = 1 }
  local value = reader:either()
  local left = words[reader.at]
  if left ~= nil then command:stop("`" .. left .. "` is not wanted here", 2) end
  return if value then 0 else 1 end
end

return Test
