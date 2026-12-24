--- `sed`, the stream editor.

local Commands = require("internal.shell.command")
local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Pattern = require("internal.shell.pattern")
local type Regex = require("cosmic.regex")
local Syntax = require("internal.shell.syntax")

local type Command = Commands.Command

--- A place in the text: a line's number, its last line, a pattern, or a step.
local record Address
  line?: integer
  last?: boolean
  pattern?: Regex.Pattern
  --- `first~step`, and `addr,+N` or `addr,~N` as "+" or "~" with the number in `line`.
  step?: integer
  sign?: string
end

--- One command of the script.
local record Step
  from?: Address
  to?: Address
  mut negated: boolean
  name: string
  --- The text of `a`, `i`, `c`, the label of `b`, `t`, `:`, or the file of `r` and `w`.
  mut text: string
  mut number?: integer
  mut pattern?: Regex.Pattern
  --- The pieces of what `s` puts in place.
  mut pieces?: {{kind: string, text: string}}
  mut flags?: {all: boolean, prints: boolean, nth: integer, file: string}
  mut map?: {string: string}
  --- For `{`, the step after its `}`; for `b` and `t`, where to go.
  mut jump: integer
  --- Whether its range is open, and to which line.
  mut open: boolean
  mut until_line: integer
end

local MARKS <const>: {string: string} = { n = "\n", t = "\t", r = "\r", a = "\a", f = "\f", v = "\v" }

local class Reader
  command: Command
  text: string
  extended: boolean
  mut at: integer
  mut last_pattern?: Regex.Pattern

  function wrong(self, why: string): never
    self.command:stop("the script, at character " .. tostring(self.at) .. ": " .. why)
  end

  function peek(self): string return self.text:sub(self.at, self.at) end

  function blanks(self, marks: string)
    local _, stop = self.text:find("^" .. marks .. "*", self.at)
    self.at = (stop or (self.at - 1)) + 1
  end

  function number(self): integer?
    local digits = self.text:match("^%d+", self.at)
    if digits == nil then return nil end
    self.at = self.at + #digits
    return math.tointeger(tonumber(digits))
  end

  --- The text up to `mark`, without the `\` before a mark in it. `pattern` says whether brackets hide one.
  function part(self, mark: string, pattern: boolean): string
    local out: mut {string} = {}
    local bracket = false
    while true do
      local ch = self:peek()
      if ch == "" then self:wrong("the closing `" .. mark .. "` is missing") end
      self.at = self.at + 1
      if ch == "\\" then
        local after = self:peek()
        self.at = self.at + 1
        if after == mark then
          out[#out + 1] = if pattern and mark:find("[|+?(){}]") ~= nil then "\\" .. mark elseif pattern then mark else (if mark == "&" then "\\&" else mark end) end
        elseif after == "n" and pattern then
          out[#out + 1] = "\n"
        else
          out[#out + 1] = "\\" .. after
        end
      elseif ch == mark and not bracket then
        return table.concat(out)
      else
        if pattern and ch == "[" and not bracket then
          bracket = true
          local more = self.text:match("^%^?%]?", self.at) or ""
          self.at = self.at + #more
          ch = ch .. more
        elseif bracket and ch == "[" and self.text:find("^:%a+:%]", self.at) ~= nil then
          -- The `]` of `[:space:]` ends the class and not the bracket.
          local class = self.text:match("^:%a+:%]", self.at) or ""
          self.at = self.at + #class
          ch = ch .. class
        elseif ch == "]" then
          bracket = false
        end
        out[#out + 1] = ch
      end
    end
  end

  function compiled(self, text: string, flags: string): Regex.Pattern
    if text == "" then
      local last = self.last_pattern
      if last == nil then
        self:wrong("an empty pattern stands for the one before, and there is none")
      end
      return last
    end
    local pattern, why = Pattern.compile(text, self.extended, flags)
    if pattern == nil then self:wrong(why.message) end
    self.last_pattern = pattern
    return pattern
  end

  function address(self): Address?
    local line = self:number()
    if line ~= nil then
      if self:peek() == "~" then
        self.at = self.at + 1
        return { line = line, step = self:number() or 0 }
      end
      return { line = line }
    end
    local ch = self:peek()
    if ch == "$" then
      self.at = self.at + 1
      return { last = true }
    end
    if ch == "/" or ch == "\\" then
      self.at = self.at + 1
      local mark = ch
      if ch == "\\" then
        mark = self:peek()
        self.at = self.at + 1
      end
      local text = self:part(mark, true)
      local flags = ""
      while self:peek() == "I" or self:peek() == "M" do
        flags = flags .. (if self:peek() == "I" then "i" else "m" end)
        self.at = self.at + 1
      end
      return { pattern = self:compiled(text, flags) }
    end
    return nil
  end

  --- What `s` puts in place of a match, in pieces.
  function pieces(self, text: string): {{kind: string, text: string}}
    local out: mut {{kind: string, text: string}} = {}
    local at = 1
    while at <= #text do
      local ch = text:sub(at, at)
      if ch == "&" then
        out[#out + 1] = { kind = "group", text = "0" }
        at = at + 1
      elseif ch == "\\" then
        local after = text:sub(at + 1, at + 1)
        at = at + 2
        if after:find("^%d") ~= nil then
          out[#out + 1] = { kind = "group", text = after }
        elseif after:find("^[LUElu]") ~= nil then
          out[#out + 1] = { kind = "case", text = after }
        elseif after == "x" and text:find("^%x", at) ~= nil then
          local digits = text:match("^%x%x?", at) or ""
          at = at + #digits
          out[#out + 1] = { kind = "text", text = string.char(math.tointeger(tonumber(digits, 16)) or 0) }
        elseif MARKS[after] ~= nil then
          out[#out + 1] = { kind = "text", text = MARKS[after] or "" }
        else
          out[#out + 1] = { kind = "text", text = after }
        end
      else
        local run = text:match("^[^&\\]+", at) or ch
        out[#out + 1] = { kind = "text", text = run }
        at = at + #run
      end
    end
    return out
  end

  --- The rest of the line, for a command that takes a name.
  function rest(self): string
    self:blanks("[ \t]")
    local text = self.text:match("^[^\n]*", self.at) or ""
    self.at = self.at + #text
    return text
  end

  function step(self, name: string, from: Address?, to: Address?, negated: boolean): Step
    local one: Step = { from = from, to = to, negated = negated, name = name, text = "", jump = 0, open = false, until_line = 0 }
    if name == "s" or name == "y" then
      local mark = self:peek()
      self.at = self.at + 1
      if mark == "" or mark == "\n" or mark == "\\" then
        self:wrong(name .. " needs a mark after it")
      end
      local left = self:part(mark, name == "s")
      local right = self:part(mark, false)
      if name == "y" then
        local map: mut {string: string} = {}
        local froms: mut {string} = {}
        local tos: mut {string} = {}
        for ch in Syntax.unescape(left, false).text:gmatch("[^\x80-\xbf][\x80-\xbf]*") do
          froms[#froms + 1] = ch
        end
        for ch in Syntax.unescape(right, false).text:gmatch("[^\x80-\xbf][\x80-\xbf]*") do
          tos[#tos + 1] = ch
        end
        if #froms ~= #tos then self:wrong("the two sides of y are not of one length") end
        for i, ch in ipairs(froms) do
          map[ch] = tos[i] or ""
        end
        one.map = map
        return one
      end
      local all, prints, nth, file, flags = false, false, 1, "", ""
      while true do
        local ch = self:peek()
        local n = self:number()
        if n ~= nil then
          nth = n
        elseif ch == "g" then
          all = true
        elseif ch == "p" then
          prints = true
        elseif ch == "i" or ch == "I" then
          flags = flags .. "i"
        elseif ch == "m" or ch == "M" then
          flags = flags .. "m"
        elseif ch == "w" then
          self.at = self.at + 1
          file = self:rest()
          break
        else
          break
        end
        if n == nil then self.at = self.at + 1 end
      end
      if nth < 1 then self:wrong("s counts matches from 1") end
      one.pattern = self:compiled(left, flags)
      one.pieces = self:pieces(right)
      one.flags = { all = all, prints = prints, nth = nth, file = file }
      return one
    end
    if name == "a" or name == "i" or name == "c" then
      self:blanks("[ \t]")
      if self.text:find("^\\\n", self.at) ~= nil then
        self.at = self.at + 2
      elseif self.text:find("^\\[ \t]*\n", self.at) ~= nil then
        self.at = (self.text:find("\n", self.at, true) or self.at) + 1
      elseif self:peek() == "\\" then
        self.at = self.at + 1
      end
      local out: mut {string} = {}
      while true do
        local ch = self:peek()
        if ch == "" or ch == "\n" then break end
        self.at = self.at + 1
        if ch == "\\" then
          ch = self:peek()
          self.at = self.at + 1
          if ch == "t" then ch = "\t" end
        end
        out[#out + 1] = ch
      end
      one.text = table.concat(out) .. "\n"
      return one
    end
    if name == "b" or name == "t" or name == "T" or name == ":" then
      self:blanks("[ \t]")
      local label = self.text:match(if name == ":" then "^[^\n;]*" else "^[^\n;}]*" end, self.at) or ""
      self.at = self.at + #label
      one.text = label:gsub("%s+$", "")
      return one
    end
    if name == "r" or name == "w" then
      one.text = self:rest()
      return one
    end
    if name == "q" or name == "Q" or name == "l" or name == "L" then
      self:blanks("[ \t]")
      one.number = self:number()
      return one
    end
    if name:find("^[{}=dDgGhHnNpPxFz]") == nil then self:wrong("no command `" .. name .. "`") end
    return one
  end

  function script(self): mut {Step}
    local steps: mut {Step} = {}
    local open: mut {Step} = {}
    while true do
      self:blanks("[ \t\n;]")
      if self:peek() == "" then break end
      if self:peek() == "#" then
        self:rest()
        continue
      end
      local from = self:address()
      local to: Address? = nil
      if from ~= nil then
        self:blanks("[ \t]")
        if self:peek() == "," then
          self.at = self.at + 1
          self:blanks("[ \t]")
          local sign = self:peek()
          if sign == "+" or sign == "~" then
            self.at = self.at + 1
            to = { line = self:number() or 0, sign = sign }
          else
            to = self:address()
          end
          if to == nil then self:wrong("an address was wanted after ,") end
        end
      end
      self:blanks("[ \t]")
      local negated = false
      while self:peek() == "!" do
        negated = true
        self.at = self.at + 1
        self:blanks("[ \t]")
      end
      local name = self:peek()
      if name == "" then self:wrong("a command is missing") end
      self.at = self.at + 1
      local one = self:step(name, from, to, negated)
      steps[#steps + 1] = one
      if name == "{" then
        open[#open + 1] = one
        continue
      end
      if name == "}" then
        local start = table.remove(open)
        if start == nil then self:wrong("} has no {") end
        start.jump = #steps + 1
      end
      self:blanks("[ \t]")
      local after = self:peek()
      if after ~= "" and after:find("[\n;}#]") == nil then
        self:wrong("`" .. after .. "` is not wanted after " .. name)
      end
    end
    if #open > 0 then self:wrong("{ has no }") end
    local labels: mut {string: integer} = {}
    for i, one in ipairs(steps) do
      if one.name == ":" then labels[one.text] = i end
    end
    for _, one in ipairs(steps) do
      if one.name == "b" or one.name == "t" or one.name == "T" then
        local to = if one.text == "" then #steps + 1 else labels[one.text] end
        if to == nil then self:wrong("no label `" .. one.text .. "`") end
        one.jump = to
      end
    end
    return steps
  end
end

--- What lines are printed to. A line that had no end is given one only where another follows it, as in the file it is of.
local class Lines
  output: Flow.Output
  mark: string
  mut open: boolean

  --- Prints `text`, which holds its own ends.
  function write(self, text: string)
    if self.open then self.output:write(self.mark) end
    self.open = false
    self.output:write(text)
  end

  --- Prints the line `text`, with an end where `ended`.
  function line(self, text: string, ended: boolean)
    self:write(if ended then text .. self.mark else text end)
    self.open = not ended
  end
end

local function lines_to(output: Flow.Output, mark: string): Lines
  return { output = output, mark = mark, open = false }
end

--- The lines of the files in turn, each known to be the last or not.
local class Source
  next_input: function(): Commands.Input?
  mut input?: Commands.Input
  mut held: string | false
  mut held_ended: boolean
  mut line: integer
  mark: string

  function pull(self)
    while true do
      local input = self.input
      if input == nil then
        input = self.next_input()
        self.input = input
        if input == nil then
          self.held = false
          return
        end
      end
      local line, ended = input:upto(self.mark)
      if line ~= false then
        self.held, self.held_ended = line, ended
        return
      end
      self.input = nil
    end
  end

  --- The next line, and whether it had an end; false at the end of all.
  function take(self): string | false, boolean
    local line, ended = self.held, self.held_ended
    if line ~= false then
      self.line = self.line + 1
      self:pull()
    end
    return line, ended
  end
end

--- Text with what `l` shows for marks that do not print.
local function clear(text: string): string
  local names: {string: string} = { ["\\"] = "\\\\", ["\a"] = "\\a", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\v"] = "\\v" }
  return (text:gsub("[\\%c\x80-\xff]", function(ch: string): string
    return names[ch] or string.format("\\%03o", ch:byte() or 0)
  end)) .. "$"
end

local record Machine
end

--- Runs `steps` over `source`, printing to `out`: the status that `q` gives.
function Machine.run(command: Command, steps: {Step}, source: Source, out: Lines, quiet: boolean, files: mut {string: Lines}, name: string): integer, boolean
  -- Whether a text had an end goes with it.
  local hold, hold_ended = "", true
  local result: integer? = nil
  local space, ended = "", true
  local mark = source.mark
  local after: mut {{kind: string, text: string}} = {}

  local function follow()
    for _, one in ipairs(after) do
      if one.kind == "text" then
        out:write(one.text)
      else
        local text, _ = Fs.read(command:path(one.text))
        if text ~= nil then out:write(text) end
      end
    end
    after = {}
  end
  local function file(called: string): Lines
    if called == "/dev/stdout" then return out end
    local open = files[called]
    if open == nil then
      open = lines_to(if called == "/dev/stderr" then command.err else command:create(called).output! end, mark)
      files[called] = open
    end
    return open!
  end
  local function hits(address: Address): boolean
    local pattern = address.pattern
    if pattern ~= nil then return pattern:test(space) end
    if address.last == true then return source.held == false end
    local line, step = address.line or 0, address.step
    if step ~= nil then
      return if step == 0 then source.line == line else source.line >= line and (source.line - line) % step == 0 end
    end
    return source.line == line
  end
  local function chosen(step: Step): boolean
    local from, to = step.from, step.to
    if from == nil then return true end
    if to == nil then return hits(from) end
    if step.open then
      if to.sign ~= nil or (to.line ~= nil and to.step == nil) then
        local last = if to.sign ~= nil then step.until_line else to.line or 0 end
        if source.line >= last then step.open = false end
        return source.line <= last
      end
      if hits(to) then step.open = false end
      return true
    end
    if from.line == 0 and to.pattern ~= nil and source.line == 1 then
      step.open = not hits(to)
      return true
    end
    if not hits(from) then return false end
    if to.sign == "+" then
      step.until_line = source.line + (to.line or 0)
      step.open = to.line ~= 0
    elseif to.sign == "~" then
      local by = math.max(1, to.line or 1)
      step.until_line = ((source.line + by - 1) // by) * by
      step.open = step.until_line > source.line
    elseif to.line ~= nil then
      step.open = source.line < to.line
    else
      step.open = to.last ~= true or source.held ~= false
    end
    return true
  end

  --- `s`: whether it changed the text.
  local function substitute(step: Step): boolean
    local pattern, flags, pieces = step.pattern, step.flags, step.pieces
    if pattern == nil or flags == nil or pieces == nil then return false end
    local parts: mut {string} = {}
    local at, n = 1, 0
    local changed = false
    for match in pattern:find_all(space) do
      n = n + 1
      if n >= flags.nth then
        changed = true
        parts[#parts + 1] = space:sub(at, match.start - 1)
        local case, once = "", ""
        for _, piece in ipairs(pieces) do
          if piece.kind == "case" then
            if piece.text == "l" or piece.text == "u" then
              once = piece.text
            else
              case = if piece.text == "E" then "" else piece.text end
            end
          else
            local text = piece.text
            if piece.kind == "group" then
              local which = math.tointeger(tonumber(piece.text)) or 0
              text = if which == 0 then space:sub(match.start, match.stop) else match:group(which) or "" end
            end
            if case == "U" then text = text:upper() elseif case == "L" then text = text:lower() end
            if once ~= "" and text ~= "" then
              text = (if once == "u" then text:sub(1, 1):upper() else text:sub(1, 1):lower() end) .. text:sub(2)
              once = ""
            end
            parts[#parts + 1] = text
          end
        end
        at = match.stop + 1
        if not flags.all then break end
      end
    end
    if not changed then return false end
    parts[#parts + 1] = space:sub(at)
    space = table.concat(parts)
    if flags.prints then out:line(space, ended) end
    if flags.file ~= "" then file(flags.file):line(space, ended) end
    return true
  end

  local fresh = true
  while true do
    if fresh then
      local line, whole = source:take()
      if line == false then break end
      space, ended = line, whole
    end
    fresh = true
    if source.line % 256 == 0 then Flow.breathe() end
    local changed = false
    local deleted = false
    local at = 1
    local turns = 0
    while true do
      local step = steps[at]
      if step == nil then break end
      at = at + 1
      turns = turns + 1
      if turns % 1024 == 0 then Flow.breathe() end
      local kind = step.name
      if kind == "}" or kind == ":" then continue end
      if chosen(step) == step.negated then
        if kind == "{" then at = step.jump end
        continue
      end
      if kind == "s" then
        if substitute(step) then changed = true end
      elseif kind == "p" then
        out:line(space, ended)
      elseif kind == "d" then
        deleted = true
        break
      elseif kind == "D" then
        deleted = true
        local stop = space:find("\n", 1, true)
        if stop ~= nil then
          space = space:sub(stop + 1)
          fresh = false
        end
        break
      elseif kind == "P" then
        local stop = space:find("\n", 1, true)
        if stop ~= nil then out:line(space:sub(1, stop - 1), true) else out:line(space, ended) end
      elseif kind == "n" or kind == "N" then
        if source.held == false then
          if kind == "n" or not quiet then
            if not quiet then out:line(space, ended) end
          end
          follow()
          return result or 0, false
        end
        if kind == "n" then
          if not quiet then out:line(space, ended) end
          follow()
        end
        local line, whole = source:take()
        local text = if line == false then "" else line end
        space = if kind == "n" then text else space .. "\n" .. text end
        ended = whole
      elseif kind == "h" then
        hold, hold_ended = space, ended
      elseif kind == "H" then
        hold, hold_ended = hold .. "\n" .. space, ended
      elseif kind == "g" then
        space, ended = hold, hold_ended
      elseif kind == "G" then
        space, ended = space .. "\n" .. hold, hold_ended
      elseif kind == "x" then
        space, hold = hold, space
        ended, hold_ended = hold_ended, ended
      elseif kind == "=" then
        out:write(tostring(source.line) .. "\n")
      elseif kind == "F" then
        out:write(name .. "\n")
      elseif kind == "z" then
        space = ""
      elseif kind == "l" then
        out:write(clear(space) .. "\n")
      elseif kind == "a" then
        after[#after + 1] = { kind = "text", text = step.text }
      elseif kind == "r" then
        after[#after + 1] = { kind = "file", text = step.text }
      elseif kind == "i" then
        out:write(step.text)
      elseif kind == "c" then
        if step.to == nil or not step.open or step.negated then out:write(step.text) end
        deleted = true
        break
      elseif kind == "w" then
        file(step.text):line(space, ended)
      elseif kind == "y" then
        local map = step.map
        if map ~= nil then space = space:gsub("[^\x80-\xbf][\x80-\xbf]*", map) end
      elseif kind == "b" then
        at = step.jump
      elseif kind == "t" then
        if changed then
          changed = false
          at = step.jump
        end
      elseif kind == "T" then
        if not changed then at = step.jump end
        changed = false
      elseif kind == "q" or kind == "Q" then
        result = step.number or 0
        if kind == "Q" then return result, true end
        break
      elseif kind == "{" then
        -- Its steps follow.
      end
    end
    if not deleted and not quiet then out:line(space, ended) end
    follow()
    if result ~= nil then return result, true end
  end
  return 0, false
end

local function sed(command: Command): integer
  local args: mut {string} = {}
  local suffix = ""
  -- `-i` may hold a suffix, which no other word gives it.
  for _, word in ipairs(command.args) do
    local own = word:match("^%-i(.+)$") or word:match("^%-%-in%-place=(.+)$")
    if own ~= nil and own:find("^[nErsz]+$") == nil then
      suffix = own
      args[#args + 1] = "-i"
    else
      args[#args + 1] = word
    end
  end
  local line = Commands.with(command, args)
  local options = line:options("nErisuze:f:", { quiet = "n", silent = "n", ["regexp-extended"] = "E", ["in-place"] = "i", expression = "e", file = "f", separate = "s", ["null-data"] = "z" })
  local names: mut {string} = Commands.after(options.words, 0)
  local parts: mut {string} = {}
  for _, text in ipairs(options.every["e"] or {}) do
    parts[#parts + 1] = text
  end
  for _, name in ipairs(options.every["f"] or {}) do
    local text = command:read(name)
    if text == nil then return 1 end
    parts[#parts + 1] = (text:gsub("\n$", ""))
  end
  if #parts == 0 then
    local first = table.remove(names, 1)
    if first == nil then command:misused("give a script") end
    parts[1] = first
  end
  local text = table.concat(parts, "\n")
  local quiet = options:has("n")
  if text:find("^#n\n") ~= nil then quiet = true end
  local mark = if options:has("z") then "\0" else "\n" end
  local function script(): mut {Step}
    local reader: Reader = { command = command, text = text, extended = options:has("E") or options:has("r"), at = 1, last_pattern = nil }
    return reader:script()
  end
  local files: mut {string: Lines} = {}
  local status = 0
  local printed = lines_to(command.out, mark)
  local function finish()
    for _, open in pairs(files) do
      open.output:flush()
    end
  end
  if options:has("i") or options:has("s") then
    for _, name in ipairs(names) do
      local open = command:begin(name)
      if open == nil then continue end
      local input: Commands.Input? = open.input
      local source: Source = { next_input = function(): Commands.Input?
        local now = input
        input = nil
        return now
      end, input = nil, held = false, held_ended = false, line = 0, mark = mark }
      source:pull()
      if not options:has("i") then
        local stopped = false
        status, stopped = Machine.run(command, script(), source, printed, quiet, files, name)
        open:drop()
        if stopped then break end
        continue
      end
      local out: mut {string} = {}
      local output = Flow.output(function(piece: string): (true) | (nil, Failure)
        out[#out + 1] = piece
        return true
      end)
      local stopped = false
      status, stopped = Machine.run(command, script(), source, lines_to(output, mark), quiet, files, name)
      output:flush()
      open:drop()
      local path = command:path(name)
      if suffix ~= "" then
        local was, _ = Fs.read(path)
        local kept = if suffix:find("*", 1, true) ~= nil then (suffix:gsub("%*", (command:base(name):gsub("%%", "%%%%")))) else name .. suffix end
        local ok, why = Fs.write(command:path(kept), was or "")
        command:did(kept, ok, why)
      end
      local at = command:stat(name)
      local ok, why = Fs.write(path, table.concat(out), if at ~= nil then at.mode & 0xfff else nil end)
      if command:did(name, ok, why) and at ~= nil then command:give(name, at) end
      -- `q` ends the file there, and leaves those after it.
      if stopped then break end
    end
    finish()
    return if status ~= 0 then status else command.status end
  end
  local at = 0
  if #names == 0 then names = { "-" } end
  local source: Source = { next_input = function(): Commands.Input?
    while true do
      at = at + 1
      local name = names[at]
      if name == nil then return nil end
      local input = command:open(name)
      if input ~= nil then return input end
    end
  end, input = nil, held = false, held_ended = false, line = 0, mark = mark }
  source:pull()
  local result, _ = Machine.run(command, script(), source, printed, quiet, files, names[1] or "-")
  finish()
  return if result ~= 0 then result else command.status end
end

local Sed: Commands.Applets = {
  sed = { usage = "[-nEiz] [-e SCRIPT] [-f FILE] [SCRIPT] [FILE]...", about = "edit lines: s/old/new/g, /text/d, 2,5p", run = sed },
}

return Sed
