--- `awk`: programs of patterns and what to do for the lines that they pick.

local Awk = require("internal.shell.awk_syntax")
local Clock = require("cosmic.clock")
local Commands = require("internal.shell.command")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Format = require("internal.shell.format")
local Pattern = require("internal.shell.pattern")
local Poll = require("cosmic.poll")
local type Regex = require("cosmic.regex")
local String = require("cosmic.string")
local Syntax = require("internal.shell.syntax")
local When = require("internal.shell.when")

local type Command = Commands.Command
local type Node = Awk.Node

--- Text from outside that reads as a number, which compares as one; and what nothing was put in, both "" and 0.
local class Both
  text: string
  number: number
end

local type Value = string | number | Both

local UNSET <const>: Both = { text = "", number = 0.0 }

--- An array, or a place for a value: which of the two is known from how it is used.
local class Slot
  mut value: Value
  mut parts?: mut {string: Value}
  --- For a name given to a function before it held anything: what it stands for there.
  origin?: Slot

  function table(self): mut {string: Value}
    local parts = self.parts
    if parts ~= nil then return parts end
    local origin = self.origin
    local made: mut {string: Value} = if origin ~= nil then origin:table() else {} end
    self.parts = made
    return made
  end
end

local type Get = function(): Value
--- Runs a statement: nil where the next is to run, else "break", "continue", "next", "nextfile", "exit" or "return".
local type Run = function(): string?

local function slot(value?: Value, origin?: Slot): Slot
  return { value = value or UNSET, parts = nil, origin = origin }
end

local function whole(n: number): integer?
  if n ~= n or n >= 9.2e18 or n <= -9.2e18 then return nil end
  return math.tointeger(n)
end

--- The number that `text` begins with.
local function leading(text: string): number
  local digits = text:match("^%s*([-+]?%d+%.?%d*[eE][-+]?%d+)") or text:match("^%s*([-+]?%.?%d+[eE][-+]?%d+)") or text:match("^%s*([-+]?%d*%.?%d*)") or ""
  return (tonumber(digits) or 0) + 0.0
end

--- `text` that came from outside the program.
local function outside(text: string): Value
  if text:find("^%s*[-+.]?[.]?%d") == nil or text:find("[xXnNpP]") ~= nil then return text end
  local n = tonumber(text)
  if n == nil then return text end
  return { text = text, number = n + 0.0 }
end

local function number(value: Value): number
  if value is number then return value end
  if value is string then return leading(value) end
  return value.number
end

local function truth(value: Value): boolean
  if value is number then return value ~= 0 end
  if value is string then return value ~= "" end
  return value.number ~= 0
end

local function flag(yes: boolean): Value
  return if yes then 1.0 else 0.0 end
end

--- Text by its characters where it is UTF-8 with more than ASCII in it.
local function wide(text: string): boolean
  return text:find("[\x80-\xff]") ~= nil and utf8.len(text) ~= nil
end

local function length(text: string): integer
  return if wide(text) then utf8.len(text) or #text else #text end
end

--- The part of `text` from its character `from`, up to `to`.
local function part(text: string, from: integer, to: integer): string
  if to < from then return "" end
  if not wide(text) then return text:sub(from, to) end
  local size = utf8.len(text) or #text
  if from > size then return "" end
  local start = utf8.offset(text, from) or 1
  local stop = if to >= size then #text else (utf8.offset(text, to + 1) or (#text + 1)) - 1 end
  return text:sub(start, stop)
end

--- The keys of an array: numbers first, by size, then the others.
local function in_order(parts: {string: Value}): {string}
  local keys: mut {string} = {}
  local numbers: mut {string: number} = {}
  for key in pairs(parts) do
    keys[#keys + 1] = key
    if key:find("^%-?%d") ~= nil then numbers[key] = leading(key) end
  end
  table.sort(keys, function(a: string, b: string): boolean
    local x, y = numbers[a], numbers[b]
    if x ~= nil and y ~= nil and x ~= y then return x < y end
    if (x ~= nil) ~= (y ~= nil) then return x ~= nil end
    return a < b
  end)
  return keys
end

--- What a file or a command gives to `getline`.
local record Source
  input: Flow.Input
  --- Ends it: the status of the command that it came from.
  drop: function(): integer
end

local function dropping(open: Flow.Open): function(): integer
  return function(): integer
    open:drop()
    return 0
  end
end

--- Where `print` sends.
local record Sink
  output: Flow.Output
  --- Ends it: the status of the command that it went to.
  close: function(): integer
end

local class Machine
  command: Command
  program: Awk.Program
  names: mut {string: Slot}
  --- The names of the function that runs.
  mut frame: {Slot}
  mut returned: Value
  mut status: integer
  mut depth: integer
  mut record_text: string
  mut fields: mut {integer: Value}
  mut count: integer
  --- Whether `fields` and `count` are those of the record, and whether the record is that of `fields`.
  mut cut: boolean
  mut built: boolean
  patterns: mut {string: Regex.Pattern}
  sources: mut {string: Source}
  sinks: mut {string: Sink}
  --- The names of `sinks` as they came.
  opened: mut {string}
  bodies: mut {string: Run}
  mut seed: integer
  mut state: integer
  --- The files still to read.
  mut operand: integer
  mut current?: Source
  mut seen_file: boolean

  function shared(self, name: string): Slot
    local found = self.names[name]
    if found == nil then
      found = slot()
      self.names[name] = found
    end
    return found
  end

  function setting(self, name: string): string
    return self:text(self:shared(name).value)
  end

  function text(self, value: Value, by?: string): string
    if value is string then return value end
    if value is number then
      local n = whole(value)
      if n ~= nil then return tostring(n) end
      local format = by or "CONVFMT"
      local spec = self:shared(format).value
      return self:printf(if spec is string then spec else "%.6g" end, { value })
    end
    return value.text
  end

  function pattern(self, text: string): Regex.Pattern
    local found = self.patterns[text]
    if found ~= nil then return found end
    local made, why = Pattern.compile(text, true, "")
    if made == nil then self.command:stop("the pattern /" .. text .. "/: " .. why.message, 2) end
    self.patterns[text] = made
    return made
  end

  --- Records and fields.
  function set_record(self, text: string)
    self.record_text = text
    self.cut = false
    self.built = true
  end

  --- Cuts `text` by `by` as FS does; how many parts were given to `each`.
  function split(self, text: string, by: string, each: function(integer, string)): integer
    if text == "" then return 0 end
    local n = 0
    if by == " " then
      for word in text:gmatch("[^ \t\n]+") do
        n = n + 1
        each(n, word)
      end
      return n
    end
    if by == "" then
      for i = 1, length(text) do
        each(i, part(text, i, i))
      end
      return length(text)
    end
    local at = 1
    if #by == 1 and by ~= "\\" then
      while true do
        local mark = text:find(by, at, true)
        n = n + 1
        each(n, text:sub(at, (mark or (#text + 1)) - 1))
        if mark == nil then return n end
        at = mark + 1
      end
    end
    for match in self:pattern(by):find_all(text) do
      if match.stop >= match.start then
        n = n + 1
        each(n, text:sub(at, match.start - 1))
        at = match.stop + 1
      end
    end
    n = n + 1
    each(n, text:sub(at))
    return n
  end

  function cut_fields(self)
    if self.cut then return end
    self.cut = true
    local fields: mut {integer: Value} = {}
    local by = self:setting("FS")
    local text = self.record_text
    local lines = self:setting("RS") == "" and by ~= " " and by ~= "\n"
    if lines then by = "(" .. (if #by == 1 then Pattern.escape(by) else by end) .. ")|\n" end
    self.count = self:split(text, by, function(i: integer, word: string)
      fields[i] = outside(word)
    end)
    self.fields = fields
  end

  function whole_record(self): string
    if not self.built then
      local out: mut {string} = {}
      for i = 1, self.count do
        out[#out + 1] = self:text(self.fields[i] or UNSET)
      end
      self.record_text = table.concat(out, self:setting("OFS"))
      self.built = true
    end
    return self.record_text
  end

  function field(self, index: number): Value
    local i = whole(index // 1) or -1
    if i < 0 then self.command:stop("$" .. tostring(i) .. " is no field", 2) end
    if i == 0 then return outside(self:whole_record()) end
    self:cut_fields()
    if i > self.count then return UNSET end
    return self.fields[i] or UNSET
  end

  function set_field(self, index: number, value: Value)
    local i = whole(index // 1) or -1
    if i < 0 or i > 1000000 then self.command:stop("$" .. tostring(i) .. " is no field", 2) end
    if i == 0 then
      self:set_record(self:text(value))
      return
    end
    self:cut_fields()
    for between = self.count + 1, i - 1 do
      self.fields[between] = ""
    end
    if i > self.count then self.count = i end
    self.fields[i] = if value is number then self:text(value) else value end
    self.built = false
  end

  function set_count(self, count: number)
    self:cut_fields()
    local n = math.max(0, math.min(whole(count // 1) or 0, 1000000))
    for i = self.count + 1, n do
      self.fields[i] = ""
    end
    for i = n + 1, self.count do
      self.fields[i] = nil
    end
    self.count = n
    self.built = false
  end

  --- The next record of `input`, as RS says, or false.
  function next_record(self, input: Flow.Input): string | false
    local by = self:setting("RS")
    if by == "\n" or #by == 1 then
      local line, _ = input:upto(by)
      return line
    end
    if by == "" then
      local line, _ = input:upto("\n")
      while line == "" do line, _ = input:upto("\n") end
      if line == false then return false end
      local out: mut {string} = { line }
      while true do
        local more, _ = input:upto("\n")
        if more == false or more == "" then break end
        out[#out + 1] = more
      end
      return table.concat(out, "\n")
    end
    local pattern = self:pattern(by)
    while true do
      local match = pattern:find(input.held, input.at)
      -- One that reaches the end of what was read may go on in what was not.
      if match ~= nil and match.stop >= match.start and (match.stop < #input.held or input.ended) then
        local text = input.held:sub(input.at, match.start - 1)
        input.at = match.stop + 1
        return text
      end
      -- Each turn reads as much again, so that a long record is searched only a few times.
      if not input.ended and input:grow(#input.held - input.at + 1 + 65536) then continue end
      if not input.ended then continue end
      if match ~= nil and match.stop >= match.start then continue end
      local rest = input.held:sub(input.at)
      input.held, input.at = "", 1
      if rest == "" then return false end
      return rest
    end
  end

  --- Opens the next file among the operands: nil where there is none.
  function next_file(self): Source?
    while true do
      local count = whole(number(self:shared("ARGC").value)) or 0
      local i = self.operand
      if i >= count then
        if self.seen_file then return nil end
        self.seen_file = true
        return { input = self.command.input, drop = function(): integer return 0 end }
      end
      self.operand = i + 1
      local name = self:text(self:shared("ARGV"):table()[tostring(i)] or "")
      local var, value = name:match("^([%a_][%w_]*)=(.*)$")
      if name == "" then continue end
      if var ~= nil and value ~= nil then
        self:assign(var, value)
        continue
      end
      self.seen_file = true
      self:shared("FILENAME").value = name
      self:shared("FNR").value = 0.0
      local open = self.command:begin(name)
      if open == nil then
        self.status = 2
        continue
      end
      local input = open.input
      if input ~= nil then return { input = input, drop = dropping(open) } end
    end
  end

  --- `name=text` on the command line.
  function assign(self, name: string, text: string)
    local value = outside(Syntax.unescape(text, false).text)
    if name == "NF" then
      self:set_count(number(value))
      return
    end
    -- The record at hand is cut as FS was when it was read.
    if name == "FS" then self:cut_fields() end
    self:shared(name).value = value
  end

  --- The next record of the files, or false.
  function advance(self): string | false
    while true do
      local current = self.current
      if current == nil then
        current = self:next_file()
        self.current = current
        if current == nil then return false end
      end
      local text = self:next_record(current.input)
      if text ~= false then
        self:count_up("NR")
        self:count_up("FNR")
        return text
      end
      current.drop()
      self.current = nil
    end
  end

  function count_up(self, name: string)
    local place = self:shared(name)
    place.value = number(place.value) + 1.0
  end

  --- Runs `line` in a shell, with `input` where it is given.
  function shell(self, line: string, input?: string): integer
    self:flush()
    local streams: mut {integer: Flow.Open} = {}
    if input ~= nil then streams[0] = Flow.reader(Flow.text(input)) end
    return self.command.host:start({ "sh", "-c", line }, streams)
  end

  function flush(self)
    self.command.out:flush()
    for _, name in ipairs(self.opened) do
      local sink = self.sinks[name]
      if sink ~= nil then sink.output:flush() end
    end
  end

  function sink(self, how: string, name: string): Flow.Output
    if how ~= "|" then
      if name == "/dev/stdout" or name == "-" then return self.command.out end
      if name == "/dev/stderr" then return self.command.err end
    end
    local found = self.sinks[name]
    if found ~= nil then return found.output end
    local made: Sink
    if how == "|" then
      -- The command runs once all of its input is there.
      local held: mut {string} = {}
      made = {
        output = Flow.output(function(text: string): (true) | (nil, Failure)
          held[#held + 1] = text
          return true
        end),
        close = function(): integer return self:shell(name, table.concat(held)) end,
      }
    else
      local open = self.command:create(name, how == ">>")
      made = {
        output = open.output or self.command.out,
        close = function(): integer
          open:drop()
          return 0
        end,
      }
    end
    self.sinks[name] = made
    self.opened[#self.opened + 1] = name
    return made.output
  end

  function close(self, name: string): integer
    local result = -1
    local source = self.sources[name]
    if source ~= nil then
      self.sources[name] = nil
      result = source.drop()
    end
    local sink = self.sinks[name]
    if sink ~= nil then
      sink.output:flush()
      self.sinks[name] = nil
      result = sink.close()
    end
    return result
  end

  --- What the command `line` prints, as it prints it.
  function command_source(self, line: string): Source
    self:flush()
    local pipe = Flow.pipe()
    local status = 0
    local task = Poll.spawn(function()
      local ok, trouble = pcall(function()
        status = self.command.host:start({ "sh", "-c", line }, { [1] = pipe.to })
      end)
      pipe.to:drop()
      if not ok and Flow.quit_of(trouble) == nil then error(trouble, 0) end
    end)
    local dropped = false
    return {
      input = pipe.from.input!,
      drop = function(): integer
        if not dropped then pipe.from:drop() end
        dropped = true
        local ok, _ = task:join()
        if ok == nil then task:cancel() end
        return status
      end,
    }
  end

  --- `getline` from a file or a command: the record, false at the end, nil where it cannot be read.
  function read_from(self, how: string, name: string): (string | false)?
    local source = self.sources[name]
    if source == nil then
      if how == "|" then
        source = self:command_source(name)
      else
        if name ~= "-" and self.command:stat(name) == nil then return nil end
        local open = self.command:begin(name)
        if open == nil or open.input == nil then return nil end
        source = { input = open.input, drop = dropping(open) }
      end
      self.sources[name] = source
    end
    return self:next_record(source.input)
  end

  function printf(self, format: string, args: {Value}): string
    local out: mut {string} = {}
    local next_arg = 0
    local function take(): Value
      next_arg = next_arg + 1
      return args[next_arg] or UNSET
    end
    local function size(text: string): integer
      if text == "*" then return whole(number(take()) // 1) or 0 end
      return math.tointeger(tonumber(text)) or 0
    end
    for _, piece in ipairs(Format.pieces(format)) do
      out[#out + 1] = piece.before
      local letter = piece.letter
      if letter == "" then continue end
      local width = size(piece.width)
      local flags = piece.flags
      if width < 0 then
        flags = flags .. "-"
        width = -width
      end
      local precision: integer? = if piece.precision ~= nil then size(piece.precision) else nil end
      if letter == "s" then
        out[#out + 1] = Format.text(self:text(take()), flags, width, precision)
      elseif letter == "c" then
        local value = take()
        local code = if value is number then whole(value // 1) or 0 else nil end
        local text = if code ~= nil then (if code < 256 and code >= 128 then utf8.char(code) elseif code >= 0 and code <= 0x10ffff then utf8.char(code) else "" end) else part(self:text(value), 1, 1) end
        out[#out + 1] = Format.text(text, flags, width, nil)
      elseif letter:find("^[diouxX]") ~= nil then
        local n = number(take())
        local value = whole(if n < 0 then math.ceil(n) else math.floor(n) end + 0.0)
        out[#out + 1] = if value ~= nil then Format.integer(value, letter, flags, width, precision) else Format.number(n, "f", flags, width, 0) end
      elseif letter:find("^[eEfFgGaA]") ~= nil then
        out[#out + 1] = Format.number(number(take()), if letter == "F" then "f" else letter end, flags, width, precision)
      else
        out[#out + 1] = "%" .. piece.flags .. piece.width .. letter
      end
    end
    return table.concat(out)
  end

  --- A number from 0 up to 1, the same after the same seed.
  function random(self): number
    -- The generator of Park and Miller.
    self.state = (self.state * 48271) % 2147483647
    return (self.state - 1) / 2147483646
  end

  function set_seed(self, seed: integer)
    self.seed = seed
    self.state = seed % 2147483646 + 1
    self:random()
    self:random()
  end

  --- Compiles the program.

  function place(self, node: Node): function(): Slot
    if node.slot > 0 then
      local at <const> = node.slot
      return function(): Slot return self.frame[at] or slot() end
    end
    if self.program.functions[node.text] ~= nil then
      self.command:stop("`" .. node.text .. "` is a function", 2)
    end
    local found = self:shared(node.text)
    return function(): Slot return found end
  end

  --- The index that a list of expressions makes.
  function key(self, list: {Node}): function(): string
    local gets = self:all(list)
    local only = gets[1]
    if #gets == 1 and only ~= nil then return function(): string return self:text(only()) end end
    return function(): string
      local out: mut {string} = {}
      for _, get in ipairs(gets) do
        local text = self:text(get())
        out[#out + 1] = text
      end
      return table.concat(out, self:setting("SUBSEP"))
    end
  end

  function all(self, list: {Node}): {Get}
    local out: mut {Get} = {}
    for _, one in ipairs(list) do
      local get = self:get(one)
      out[#out + 1] = get
    end
    return out
  end

  --- What puts a value where `node` names a place.
  function set(self, node: Node): function(Value)
    local left = node.left
    if node.kind == "group" and left ~= nil then return self:set(left) end
    if node.kind == "name" then
      if node.slot == 0 and node.text == "NF" then
        return function(value: Value) self:set_count(number(value)) end
      end
      local place = self:place(node)
      if node.slot == 0 and node.text == "FS" then
        return function(value: Value)
          self:cut_fields()
          place().value = value
        end
      end
      return function(value: Value) place().value = value end
    end
    if node.kind == "index" and left ~= nil then
      local place, key = self:place(left), self:key(node.list)
      return function(value: Value)
        local parts = place():table()
        parts[key()] = value
      end
    end
    if node.kind == "field" and left ~= nil then
      local index = self:get(left)
      return function(value: Value) self:set_field(number(index()), value) end
    end
    self.command:stop("a value cannot be put there", 2)
  end

  --- What `node` stands for as a pattern: a regular expression as it is, else the text of its value.
  function pattern_of(self, node?: Node): function(): Regex.Pattern
    if node == nil then self.command:stop("a pattern is missing", 2) end
    if node.kind == "regex" then
      local found = self:pattern(node.text)
      return function(): Regex.Pattern return found end
    end
    local get = self:get(node)
    return function(): Regex.Pattern return self:pattern(self:text(get())) end
  end

  function calculate(self, mark: string, a: number, b: number): number
    if mark == "+" then return a + b end
    if mark == "-" then return a - b end
    if mark == "*" then return a * b end
    if mark == "^" then return a ^ b end
    if b == 0 then self.command:stop("division by zero", 2) end
    if mark == "/" then return a / b end
    return math.fmod(a, b)
  end

  function compare(self, mark: string, a: Value, b: Value): boolean
    if not a is string and not b is string then
      local x, y = number(a), number(b)
      if mark == "<" then return x < y end
      if mark == "<=" then return x <= y end
      if mark == "==" then return x == y end
      if mark == "!=" then return x ~= y end
      if mark == ">" then return x > y end
      return x >= y
    end
    local x, y = self:text(a), self:text(b)
    if mark == "<" then return x < y end
    if mark == "<=" then return x <= y end
    if mark == "==" then return x == y end
    if mark == "!=" then return x ~= y end
    if mark == ">" then return x > y end
    return x >= y
  end

  function get(self, node?: Node): Get
    if node == nil then self.command:stop("a value is missing", 2) end
    local kind, mark = node.kind, node.text
    if kind == "number" then
      local value <const> = node.number
      return function(): Value return value end
    end
    if kind == "string" then return function(): Value return mark end end
    if kind == "regex" then
      local pattern = self:pattern(mark)
      return function(): Value return flag(pattern:test(self:whole_record())) end
    end
    if kind == "group" then
      if #node.list > 1 then
        local key = self:key(node.list)
        return function(): Value return key() end
      end
      return self:get(node.left)
    end
    if kind == "name" then
      if node.slot == 0 and mark == "NF" then
        return function(): Value
          self:cut_fields()
          return self.count + 0.0
        end
      end
      local place = self:place(node)
      return function(): Value return place().value end
    end
    if kind == "index" then
      local place, key = self:place(node.left!), self:key(node.list)
      return function(): Value
        local parts = place():table()
        local at = key()
        local value = parts[at]
        if value == nil then
          parts[at] = UNSET
          return UNSET
        end
        return value
      end
    end
    if kind == "field" then
      local index = self:get(node.left)
      return function(): Value return self:field(number(index())) end
    end
    if kind == "assign" then
      local left = node.left!
      local right, set = self:get(node.right), self:set(left)
      if mark == "" then
        return function(): Value
          local value = right()
          set(value)
          return value
        end
      end
      local before = self:get(left)
      return function(): Value
        local by = number(right())
        local value = self:calculate(mark, number(before()), by)
        set(value)
        return value
      end
    end
    if kind == "step" then
      local get, set = self:get(node.left), self:set(node.left!)
      local by = if String.contains(mark, "+") then 1.0 else -1.0 end
      local first = mark:sub(1, 1) ~= "x"
      return function(): Value
        local before = number(get())
        set(before + by)
        return if first then before + by else before end
      end
    end
    if kind == "and" or kind == "or" then
      local a, b = self:get(node.left), self:get(node.right)
      if kind == "and" then return function(): Value return flag(truth(a()) and truth(b())) end end
      return function(): Value return flag(truth(a()) or truth(b())) end
    end
    if kind == "not" then
      local get = self:get(node.left)
      return function(): Value return flag(not truth(get())) end
    end
    if kind == "negate" or kind == "plus" then
      local get = self:get(node.left)
      if kind == "plus" then return function(): Value return number(get()) end end
      return function(): Value return -number(get()) end
    end
    if kind == "test" then
      local test, yes, no = self:get(node.left), self:get(node.right), self:get(node.more)
      return function(): Value return if truth(test()) then yes() else no() end end
    end
    if kind == "in" then
      local place = self:place(node.right!)
      local left = node.left!
      local key = self:key(if left.kind == "group" then left.list else { left } end)
      return function(): Value return flag(place():table()[key()] ~= nil) end
    end
    if kind == "binary" then
      if mark == "~" then
        local text, pattern = self:get(node.left), self:pattern_of(node.right)
        return function(): Value return flag(pattern():test(self:text(text()))) end
      end
      local a, b = self:get(node.left), self:get(node.right)
      if mark == " " then
        return function(): Value
          local left = self:text(a())
          return left .. self:text(b())
        end
      end
      if mark:find("[<>=]") ~= nil then
        return function(): Value
          local left = a()
          return flag(self:compare(mark, left, b()))
        end
      end
      return function(): Value
        local left = number(a())
        return self:calculate(mark, left, number(b()))
      end
    end
    if kind == "getline" then return self:getline(node) end
    if kind == "call" then return self:call(node) end
    if kind == "builtin" then return self:builtin(node) end
    self.command:stop("`" .. kind .. "` is no value", 2)
  end

  function getline(self, node: Node): Get
    local left = node.left
    local set = if left ~= nil then self:set(left) else nil end
    if node.text == "" then
      return function(): Value
        local text = self:advance()
        if text == false then return 0.0 end
        if set ~= nil then set(outside(text)) else self:set_record(text) end
        return 1.0
      end
    end
    local from = self:get(node.right)
    return function(): Value
      local text = self:read_from(node.text, self:text(from()))
      if text == nil then return -1.0 end
      if text == false then return 0.0 end
      if node.text == "|" then self:count_up("NR") end
      if set ~= nil then set(outside(text)) else self:set_record(text) end
      return 1.0
    end
  end

  function call(self, node: Node): Get
    local name = node.text
    local called = self.program.functions[name]
    if called == nil then self.command:stop("no function `" .. name .. "`", 2) end
    if #node.list > #called.params then
      self.command:stop(name .. " is given more values than it takes", 2)
    end
    local gives: mut {function(): Slot} = {}
    for _, one in ipairs(node.list) do
      if one.kind == "name" and not (one.slot == 0 and one.text == "NF") then
        local place = self:place(one)
        gives[#gives + 1] = function(): Slot
          local from = place()
          if from.parts ~= nil then return { value = UNSET, parts = from.parts, origin = from } end
          return slot(from.value, from)
        end
      else
        local get = self:get(one)
        gives[#gives + 1] = function(): Slot return slot(get()) end
      end
    end
    return function(): Value
      local frame: mut {Slot} = {}
      for _, give in ipairs(gives) do
        local one = give()
        frame[#frame + 1] = one
      end
      for _ = #gives + 1, #called.params do
        frame[#frame + 1] = slot()
      end
      local before = self.frame
      if self.depth >= 4000 then self.command:stop(name .. " calls itself too deep", 2) end
      self.depth = self.depth + 1
      self.frame = frame
      self.returned = UNSET
      local body = self.bodies[name]
      local ended = if body ~= nil then body() else nil end
      self.frame = before
      self.depth = self.depth - 1
      if ended == "exit" or ended == "next" or ended == "nextfile" then
        Flow.leave(0, "\0" .. ended)
      end
      return self.returned
    end
  end

  --- `sub` and `gsub`.
  function substitute(self, node: Node): Get
    local all = node.text == "gsub"
    local pattern, new = self:pattern_of(node.list[1]), self:get(node.list[2])
    local target = node.list[3]
    local get: Get = function(): Value return self:whole_record() end
    local set: function(Value) = function(value: Value) self:set_record(self:text(value)) end
    if target ~= nil then
      get = self:get(target)
      if target.kind == "name" or target.kind == "index" or target.kind == "field" then
        set = self:set(target)
      end
    end
    return function(): Value
      local found = pattern()
      local with = self:text(new())
      local text = self:text(get())
      local pieces: mut {string} = {}
      local n, at = 0, 1
      local plain = with:find("[\\&]") == nil
      for match in found:find_all(text) do
        n = n + 1
        pieces[#pieces + 1] = text:sub(at, match.start - 1)
        if plain then
          pieces[#pieces + 1] = with
        else
          local whole_match = text:sub(match.start, match.stop)
          pieces[#pieces + 1] = with:gsub("\\?[\\&]", function(mark: string): string
            if mark == "&" then return whole_match end
            return if mark == "\\&" then "&" else (if mark == "\\\\" then "\\" else mark end) end
          end)
        end
        at = match.stop + 1
        if not all then break end
      end
      if n > 0 then
        pieces[#pieces + 1] = text:sub(at)
        set(table.concat(pieces))
      end
      return n + 0.0
    end
  end

  function builtin(self, node: Node): Get
    local name, list = node.text, node.list
    if name == "sub" or name == "gsub" then return self:substitute(node) end
    if name == "length" then
      local one = list[1]
      if one == nil then return function(): Value return length(self:whole_record()) + 0.0 end end
      if one.kind == "name" and one.text ~= "NF" then
        local place = self:place(one)
        return function(): Value
          local at = place()
          if at.parts == nil then return length(self:text(at.value)) + 0.0 end
          local n = 0.0
          for _ in pairs(at.parts!) do
            n = n + 1
          end
          return n
        end
      end
      local get = self:get(one)
      return function(): Value return length(self:text(get())) + 0.0 end
    end
    if name == "split" then
      local text, place = self:get(list[1]), self:place(list[2] or node)
      local by = list[3]
      local get = if by ~= nil and by.kind ~= "regex" then self:get(by) else nil end
      return function(): Value
        local from = self:text(text())
        local mark = if get ~= nil then self:text(get()) elseif by ~= nil then by.text else self:setting("FS") end
        -- A pattern of one blank is not the blank that stands for all of them.
        if by ~= nil and by.kind == "regex" and #mark == 1 then mark = "(" .. mark .. ")" end
        local parts = place():table()
        for old in pairs(parts) do
          parts[old] = nil
        end
        return self:split(from, mark, function(i: integer, word: string)
          parts[tostring(i)] = outside(word)
        end) + 0.0
      end
    end
    if name == "match" then
      local text, pattern = self:get(list[1]), self:pattern_of(list[2])
      return function(): Value
        local subject = self:text(text())
        local match = pattern():find(subject)
        local start, size = 0, -1
        if match ~= nil then
          start = length(subject:sub(1, match.start - 1)) + 1
          size = length(subject:sub(match.start, match.stop))
        end
        self:shared("RSTART").value = start + 0.0
        self:shared("RLENGTH").value = size + 0.0
        return start + 0.0
      end
    end
    local gets = self:all(list)
    local first, second, third = gets[1], gets[2], gets[3]
    local function value(get?: Get): Value
      return if get ~= nil then get() else UNSET end
    end
    local function text(get?: Get): string return self:text(value(get)) end
    local function n(get?: Get): number return number(value(get)) end
    local function bits(get?: Get): integer return whole(n(get) // 1) or 0 end
    local least: {string: integer} = { substr = 2, index = 2, sprintf = 1, atan2 = 2, sin = 1, cos = 1, exp = 1, log = 1, sqrt = 1, int = 1, tolower = 1, toupper = 1, system = 1, close = 1 }
    if #gets < (least[name] or 0) then self.command:stop(name .. " is given too few values", 2) end
    if name == "substr" then
      return function(): Value
        local subject = text(first)
        local from = n(second)
        local start = whole(math.floor(from + 0.5) + 0.0) or 1
        if third == nil then return part(subject, math.max(start, 1), #subject) end
        local size = n(third)
        if size ~= size or size <= 0 then return "" end
        local stop = whole(math.floor(from + math.min(size, 1e15) + 0.5) - 1.0) or #subject
        return part(subject, math.max(start, 1), stop)
      end
    end
    if name == "index" then
      return function(): Value
        local subject = text(first)
        local wanted = text(second)
        local at = if wanted == "" then nil else subject:find(wanted, 1, true) end
        return if at == nil then 0.0 else length(subject:sub(1, at - 1)) + 1.0 end
      end
    end
    if name == "sprintf" then
      return function(): Value
        local format = text(first)
        local args: mut {Value} = {}
        for i, get in ipairs(gets) do
          if i > 1 then
            local one = get()
            args[#args + 1] = one
          end
        end
        return self:printf(format, args)
      end
    end
    if name == "tolower" then return function(): Value return text(first):lower() end end
    if name == "toupper" then return function(): Value return text(first):upper() end end
    if name == "sin" then return function(): Value return math.sin(n(first)) end end
    if name == "cos" then return function(): Value return math.cos(n(first)) end end
    if name == "exp" then return function(): Value return math.exp(n(first)) end end
    if name == "log" then return function(): Value return math.log(n(first)) end end
    if name == "sqrt" then return function(): Value return n(first) ^ 0.5 end end
    if name == "atan2" then
      return function(): Value
        local y = n(first)
        return math.atan(y, n(second))
      end
    end
    if name == "int" then
      return function(): Value
        local from = n(first)
        return (if from < 0 then math.ceil(from) else math.floor(from) end) + 0.0
      end
    end
    if name == "rand" then return function(): Value return self:random() end end
    if name == "srand" then
      return function(): Value
        local before = self.seed
        self:set_seed(if first == nil then Clock.now_ns() // 1000000000 else bits(first) end)
        return before + 0.0
      end
    end
    if name == "system" then return function(): Value return self:shell(text(first)) + 0.0 end end
    if name == "close" then return function(): Value return self:close(text(first)) + 0.0 end end
    if name == "fflush" then
      return function(): Value
        self:flush()
        return 0.0
      end
    end
    if name == "systime" then
      return function(): Value return Clock.now_ns() // 1000000000 + 0.0 end
    end
    if name == "strftime" then
      return function(): Value
        local format = if first == nil then "%a %b %e %H:%M:%S %Z %Y" else text(first) end
        local at = if second == nil then Clock.now_ns() // 1000000000 else bits(second) end
        return When.format(at * 1000000000, format, When.zone(self.command.host:get("TZ")))
      end
    end
    if name == "compl" then
      return function(): Value return (~bits(first) & 0x1fffffffffffff) + 0.0 end
    end
    return function(): Value
      local a = bits(first)
      local b = bits(second)
      local out = if name == "and" then a & b elseif name == "or" then a | b elseif name == "xor" then a ~ b elseif name == "lshift" then a << b else a >> b end
      return out + 0.0
    end
  end

  --- Compiles a statement.
  function run(self, node?: Node): Run
    if node == nil then return function(): string? return nil end end
    local kind = node.kind
    if kind == "do" then
      local list: mut {Run} = {}
      for _, one in ipairs(node.list) do
        local run = self:run(one)
        list[#list + 1] = run
      end
      return function(): string?
        for _, run in ipairs(list) do
          local ended = run()
          if ended ~= nil then return ended end
        end
        return nil
      end
    end
    if kind == "expr" then
      local get = self:get(node.left)
      return function(): string?
        get()
        return nil
      end
    end
    if kind == "print" or kind == "printf" then return self:print(node) end
    if kind == "if" then
      local test, yes = self:get(node.left), self:run(node.right)
      local no = self:run(node.more)
      return function(): string? return if truth(test()) then yes() else no() end end
    end
    if kind == "while" or kind == "until" or kind == "for" then
      local first = if kind == "for" then self:run(node.left) else nil end
      local condition = if kind == "for" then node.right else node.left end
      local test: Get = if condition == nil then function(): Value return 1.0 end else self:get(condition) end
      local body = self:run(if kind == "for" then node.last else node.right end)
      local step = if kind == "for" then self:run(node.more) else nil end
      return function(): string?
        if first ~= nil then first() end
        local turns = 0
        local skip = kind == "until"
        while skip or truth(test()) do
          skip = false
          turns = turns + 1
          if turns % 1024 == 0 then Flow.breathe() end
          local ended = body()
          if ended == "break" then break end
          if ended ~= nil and ended ~= "continue" then return ended end
          if step ~= nil then step() end
        end
        return nil
      end
    end
    if kind == "each" then
      local set, place, body = self:set(node.left!), self:place(node.right!), self:run(node.more)
      return function(): string?
        local parts = place():table()
        for _, key in ipairs(in_order(parts)) do
          if parts[key] ~= nil then
            set(outside(key))
            local ended = body()
            if ended == "break" then break end
            if ended ~= nil and ended ~= "continue" then return ended end
          end
        end
        return nil
      end
    end
    if kind == "delete" then
      local target = node.left!
      if target.kind == "index" then
        local place, key = self:place(target.left!), self:key(target.list)
        return function(): string?
          local parts = place():table()
          parts[key()] = nil
          return nil
        end
      end
      local place = self:place(target)
      return function(): string?
        local parts = place():table()
        for key in pairs(parts) do
          parts[key] = nil
        end
        return nil
      end
    end
    if kind == "return" or kind == "exit" then
      local get = if node.left ~= nil then self:get(node.left) else nil end
      if kind == "return" then
        return function(): string?
          self.returned = if get ~= nil then get() else UNSET end
          return "return"
        end
      end
      return function(): string?
        if get ~= nil then self.status = (whole(number(get()) // 1) or 0) & 255 end
        return "exit"
      end
    end
    return function(): string? return kind end
  end

  function print(self, node: Node): Run
    local gets = self:all(node.list)
    local to = if node.left ~= nil then self:get(node.left) else nil end
    local format = node.kind == "printf"
    if format and #gets == 0 then self.command:stop("printf needs a format", 2) end
    return function(): string?
      local text: string
      if format then
        local args: mut {Value} = {}
        local spec = ""
        for i, get in ipairs(gets) do
          local value = get()
          if i == 1 then spec = self:text(value) else args[#args + 1] = value end
        end
        text = self:printf(spec, args)
      elseif #gets == 0 then
        text = self:whole_record() .. self:setting("ORS")
      else
        local out: mut {string} = {}
        for _, get in ipairs(gets) do
          local one = self:text(get(), "OFMT")
          out[#out + 1] = one
        end
        text = table.concat(out, self:setting("OFS")) .. self:setting("ORS")
      end
      local out = if to ~= nil then self:sink(node.text, self:text(to())) else self.command.out end
      out:write(text)
      return nil
    end
  end
end

--- What `exit`, `next` or `nextfile` in a function ended, or nil.
local function left_by(trouble: any): string?
  local quit = Flow.quit_of(trouble)
  local why = if quit ~= nil then quit.why else nil end
  if why ~= nil and why:sub(1, 1) == "\0" then return why:sub(2) end
  return nil
end

local function awk(command: Command): integer
  local options = command:options("F:v:f:e:", { ["field-separator"] = "F", assign = "v", file = "f", source = "e" }, true)
  local words = options.words
  local texts: mut {string} = {}
  for _, name in ipairs(options.every["f"] or {}) do
    local text = command:read(name)
    if text == nil then return 2 end
    texts[#texts + 1] = text
  end
  for _, text in ipairs(options.every["e"] or {}) do
    texts[#texts + 1] = text
  end
  local skip = 0
  if #texts == 0 then
    local text = words[1]
    if text == nil then command:misused("give a program") end
    texts[1] = text
    skip = 1
  end
  local program, wrong = Awk.read(table.concat(texts, "\n"))
  if program == nil then command:stop(wrong, 2) end
  local machine: Machine = {
    command = command, program = program, names = {}, frame = {}, returned = UNSET, status = 0, depth = 0, record_text = "", fields = {}, count = 0, cut = true, built = true,
    patterns = {}, sources = {}, sinks = {}, opened = {}, bodies = {}, seed = 0, state = 1, operand = 1, current = nil, seen_file = false,
  }
  machine:set_seed(0)
  local _ <close> = Defer.new(function()
    for _, source in pairs(machine.sources) do
      source.drop()
    end
  end)
  local settings: {string: Value} = { FS = " ", OFS = " ", ORS = "\n", RS = "\n", SUBSEP = "\28", CONVFMT = "%.6g", OFMT = "%.6g", NR = 0.0, FNR = 0.0, RSTART = 0.0, RLENGTH = -1.0 }
  for name, value in pairs(settings) do
    machine:shared(name).value = value
  end
  local argv = machine:shared("ARGV"):table()
  argv["0"] = "awk"
  local files = Commands.after(words, skip)
  for i, word in ipairs(files) do
    argv[tostring(i)] = outside(word)
  end
  machine:shared("ARGC").value = #files + 1.0
  local environ = machine:shared("ENVIRON"):table()
  for name, value in pairs(command.host:environment()) do
    environ[name] = outside(value)
  end
  local by = options.values["F"]
  if by ~= nil then
    machine:shared("FS").value = if by == "t" then "\t" else Syntax.unescape(by, false).text end
  end
  for _, text in ipairs(options.every["v"] or {}) do
    local name, value = text:match("^([%a_][%w_]*)=(.*)$")
    if name == nil or value == nil then
      command:misused("-v takes name=value, not `" .. text .. "`")
    end
    machine:assign(name, value)
  end
  for name, one in pairs(program.functions) do
    local body = machine:run(one.body)
    machine.bodies[name] = body
  end
  --- Runs `body`, and gives what ended it.
  local function step(body: Run): string?
    local result: string? = nil
    local ok, trouble = pcall(function() result = body() end)
    if ok then return result end
    local left = left_by(trouble)
    if left == nil then error(trouble, 0) end
    machine.depth, machine.frame = 0, {}
    return left
  end
  local begins: mut {Run} = {}
  for _, one in ipairs(program.begins) do
    local run = machine:run(one)
    begins[#begins + 1] = run
  end
  local record Compiled
    rule: Awk.Rule
    from?: Get
    to?: Get
    body: Run
  end
  local rules: mut {Compiled} = {}
  for _, one in ipairs(program.rules) do
    local body: Run = if one.body ~= nil then machine:run(one.body) else function(): string?
      command.out:write(machine:whole_record() .. machine:setting("ORS"))
      return nil
    end end
    local made: Compiled = { rule = one, from = if one.from ~= nil then machine:get(one.from) else nil end, to = if one.to ~= nil then machine:get(one.to) else nil end, body = body }
    rules[#rules + 1] = made
  end
  local ends: mut {Run} = {}
  for _, one in ipairs(program.ends) do
    local run = machine:run(one)
    ends[#ends + 1] = run
  end
  local done = false
  for _, run in ipairs(begins) do
    if step(run) == "exit" then
      done = true
      break
    end
  end
  --- What the rules do for the record at hand.
  local function judge(): string?
    for _, one in ipairs(rules) do
      local picked = true
      local from, to = one.from, one.to
      if from ~= nil then
        if to == nil then
          picked = truth(from())
        else
          if not one.rule.open and truth(from()) then
            one.rule.open = true
          elseif not one.rule.open then
            picked = false
          end
          if picked and truth(to()) then one.rule.open = false end
        end
      end
      if picked then
        local ended = one.body()
        if ended ~= nil then return ended end
      end
    end
    return nil
  end
  if not done and (#rules > 0 or #ends > 0) then
    local n = 0
    while true do
      local text = machine:advance()
      if text == false then break end
      n = n + 1
      if n % 256 == 0 then Flow.breathe() end
      machine:set_record(text)
      local ended = step(judge)
      if ended == "exit" then break end
      if ended == "nextfile" then
        local current = machine.current
        if current ~= nil then current.drop() end
        machine.current = nil
      end
    end
  end
  for _, run in ipairs(ends) do
    if step(run) == "exit" then break end
  end
  for _, name in ipairs(machine.opened) do
    machine:close(name)
  end
  return machine.status
end

local Applets: Commands.Applets = {
  awk = { usage = "[-F SEPARATOR] [-v NAME=VALUE] [-f FILE | PROGRAM] [FILE]...", about = "run a program for each line: awk '{ print $1 }'", run = awk },
}

return Applets
