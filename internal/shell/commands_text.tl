--- Commands that read lines and print them otherwise.

local Array = require("cosmic.array")
local Codec = require("cosmic.codec")
local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Pattern = require("internal.shell.pattern")
local Rand = require("cosmic.rand")
local Syntax = require("internal.shell.syntax")
local type Regex = require("cosmic.regex")
local type sys = require("cosmic.sys")

--- How many files of a directory `grep` asks for before it reads them.
local AT_ONCE <const> = 16

local type Command = Commands.Command
local type Input = Commands.Input

--- Each line of `input` without its end, and whether it had one.
local function lines(input: Input, each: function(string, boolean), mark?: string)
  local count = 0
  while true do
    local line, ended = input:upto(mark or "\n")
    if line == false then return end
    count = count + 1
    if count % 1024 == 0 then Flow.breathe() end
    each(line, ended)
  end
end

--- Every line of the files `names`.
local function all_lines(command: Command, names: {string}, mark?: string): mut {string}
  local out: mut {string} = {}
  command:each(names, function(input: Input, _: string)
    lines(input, function(line: string, _: boolean) out[#out + 1] = line end, mark)
  end)
  return out
end

local function cat(command: Command): integer
  local options = command:options("nbsAevTtEu", { number = "n", ["number-nonblank"] = "b", ["squeeze-blank"] = "s", ["show-all"] = "A" })
  local ends = options:has("A") or options:has("e") or options:has("E")
  local tabs = options:has("A") or options:has("t") or options:has("T")
  local marks = options:has("A") or options:has("e") or options:has("t") or options:has("v")
  local plain = #options.order == 0 or (options:has("u") and #options.order == 1)
  local n, blank = 0, false
  command:each(options.words, function(input: Input, name: string)
    if command:feeds_itself(name) then return end
    if plain then
      while true do
        local text = input:read()
        if text == false then return end
        command.out:write(text)
        Flow.breathe()
      end
    end
    lines(input, function(line: string, ended: boolean)
      if options:has("s") then
        if line == "" and blank then return end
        blank = line == ""
      end
      local text = line
      if marks then
        text = text:gsub("[%z\1-\8\11-\31\127-\255]", function(ch: string): string
          local byte = ch:byte() or 0
          local before = if byte >= 128 then "M-" else "" end
          byte = byte & 127
          if byte == 127 then return before .. "^?" end
          return before .. (if byte < 32 then "^" .. string.char(byte + 64) else string.char(byte) end)
        end)
      end
      if tabs then text = text:gsub("\t", "^I") end
      if (options:has("n") and not options:has("b")) or (options:has("b") and line ~= "") then
        n = n + 1
        text = string.format("%6d\t%s", n, text)
      end
      command.out:write(text .. (if ended then (if ends then "$\n" else "\n" end) else "" end))
    end)
  end)
  return command.status
end

--- Old forms such as `head -5`, as `-n 5`.
local function counted(command: Command): Command
  local first = command.args[1]
  local digits, more = (first or ""):match("^%-(%d+)([a-z]*)$")
  if digits == nil then return command end
  local args: mut {string} = { "-n", digits }
  if more ~= nil and more ~= "" then args[#args + 1] = "-" .. more end
  for _, word in ipairs(Commands.after(command.args, 1)) do
    args[#args + 1] = word
  end
  return Commands.with(command, args)
end

local function titled(command: Command, count: integer, quiet: boolean, loud: boolean): function(string)
  local first = true
  return function(name: string)
    if (count < 2 and not loud) or quiet then return end
    command.out:write((if first then "" else "\n" end) .. "==> " .. (if name == "-" then "standard input" else name end) .. " <==\n")
    first = false
  end
end

local function head(given: Command): integer
  local command = counted(given)
  local options = command:options("n:c:qv", { lines = "n", bytes = "c", quiet = "q", verbose = "v" })
  local title = titled(command, #options.words, options:has("q"), options:has("v"))
  local text = options.values["c"] or options.values["n"] or "10"
  local count = command:size(text)
  local bytes = options:has("c")
  command:each(options.words, function(input: Input, name: string)
    title(name)
    if count < 0 or text:sub(1, 1) == "-" then
      -- All but the last.
      if bytes then
        local whole = input:all()
        command.out:write(whole:sub(1, math.max(0, #whole + count)))
        return
      end
      local held: mut {string} = {}
      local at = 1
      lines(input, function(line: string, ended: boolean)
        held[#held + 1] = line .. (if ended then "\n" else "" end)
        if #held - at + 1 > -count then
          command.out:write(Array.at(held, at))
          at = at + 1
        end
      end)
      return
    end
    local left = count
    if bytes then
      while left > 0 do
        local part = input:take(math.min(left, 65536))
        if part == "" then return end
        left = left - #part
        command.out:write(part)
      end
      return
    end
    while left > 0 do
      local line, ended = input:line()
      if line == false then return end
      command.out:write(line .. (if ended then "\n" else "" end))
      left = left - 1
    end
  end)
  return command.status
end

local function tail(given: Command): integer
  local command = counted(given)
  local options = command:options("n:c:qvfFs:", { lines = "n", bytes = "c", quiet = "q", verbose = "v", follow = "f" })
  local title = titled(command, #options.words, options:has("q"), options:has("v"))
  local text = options.values["c"] or options.values["n"] or "10"
  local from = text:sub(1, 1) == "+"
  local count = math.abs(command:size(text))
  local bytes = options:has("c")
  local inputs: mut {Input} = {}
  local function show(input: Input, name: string)
    title(name)
    if from then
      if bytes then
        input:take(math.max(0, count - 1))
      else
        for _ = 2, count do
          local line = input:line()
          if line == false then return end
        end
      end
      while true do
        local part = input:read()
        if part == false then return end
        command.out:write(part)
      end
    end
    if bytes then
      local kept = ""
      while true do
        local part = input:read()
        if part == false then break end
        kept = (kept .. part):sub(if count == 0 then math.maxinteger else -count end)
      end
      command.out:write(kept)
      return
    end
    local held: mut {string} = {}
    lines(input, function(line: string, ended: boolean)
      held[#held + 1] = line .. (if ended then "\n" else "" end)
      if #held > 2 * count + 4096 then held = Commands.after(held, #held - count) end
    end)
    for i = math.max(1, #held - count + 1), #held do
      command.out:write(Array.at(held, i))
    end
  end
  for _, name in ipairs(if #options.words == 0 then { "-" } else options.words end) do
    local input = command:open(name)
    if input ~= nil then
      inputs[#inputs + 1] = input
      show(input, name)
    end
  end
  if options:has("f") or options:has("F") then
    while #inputs > 0 do
      command.out:flush()
      command:pause(500000000)
      for _, input in ipairs(inputs) do
        -- The end of a file may move.
        input.ended = false
        while true do
          local part = input:read()
          if part == false then break end
          command.out:write(part)
        end
      end
    end
  end
  return command.status
end

local function wc(command: Command): integer
  local options = command:options("lwcmL", { lines = "l", words = "w", bytes = "c", chars = "m", ["max-line-length"] = "L" })
  local any = #options.order > 0
  local totals: mut {integer: integer} = {}
  local rows: mut {{numbers: {integer}, name: string}} = {}
  command:each(options.words, function(input: Input, name: string)
    local l, w, c, m, longest = 0, 0, 0, 0, 0
    local inside = false
    local width = 0
    while true do
      local text = input:read()
      if text == false then break end
      c = c + #text
      local _, new = text:gsub("\n", "")
      l = l + new
      if options:has("w") or not any then
        local _, begun = text:gsub("%s%S", "")
        if not inside and text:find("^%S") ~= nil then begun = begun + 1 end
        w = w + begun
        inside = text:find("%S$") ~= nil
      end
      if options:has("m") or options:has("L") then
        local _, more = text:gsub("[^\x80-\xbf]", "")
        m = m + more
        for line, mark in text:gmatch("([^\n]*)(\n?)") do
          local _, chars = line:gsub("[^\x80-\xbf]", "")
          width = width + chars
          longest = math.max(longest, width)
          if mark == "\n" then width = 0 end
        end
      end
      Flow.breathe()
    end
    local numbers = { l, w, m, c, longest }
    for i = 1, 4 do
      totals[i] = (totals[i] or 0) + Array.at(numbers, i)
    end
    totals[5] = math.max(totals[5] or 0, longest)
    rows[#rows + 1] = { numbers = numbers, name = if #options.words == 0 then "" else name end }
  end)
  if #options.words > 1 then
    rows[#rows + 1] = { numbers = { totals[1] or 0, totals[2] or 0, totals[3] or 0, totals[4] or 0, totals[5] or 0 }, name = "total" }
  end
  local wanted = { not any or options:has("l"), not any or options:has("w"), options:has("m"), not any or options:has("c"), options:has("L") }
  local kinds = 0
  local width = 1
  for i, on in ipairs(wanted) do
    if on then
      kinds = kinds + 1
      width = math.max(width, #tostring(totals[i] or 0))
    end
  end
  if kinds == 1 and #rows == 1 then
    width = 1
  elseif #options.words == 0 then
    width = math.max(width, 7)
  end
  for _, row in ipairs(rows) do
    local parts: mut {string} = {}
    for i, on in ipairs(wanted) do
      if on then
        parts[#parts + 1] = string.format("%" .. tostring(width) .. "d", Array.at(row.numbers, i))
      end
    end
    command.out:write(table.concat(parts, " ") .. (if row.name == "" then "" else " " .. row.name end) .. "\n")
  end
  return command.status
end

--- A list such as `1,3-5,7-` as a test of a number.
local function ranges(command: Command, text: string): {{integer}}
  local out: mut {{integer}} = {}
  for part in (text .. ","):gmatch("([^,]*),") do
    local one = math.tointeger(tonumber(part))
    local from, to = part:match("^(%d*)%-(%d*)$")
    if one ~= nil and one > 0 then
      out[#out + 1] = { one, one }
    elseif from ~= nil and to ~= nil and part ~= "-" then
      if to ~= "" and (math.tointeger(tonumber(to)) or 0) < (math.tointeger(tonumber(from)) or 1) then
        command:stop("the range " .. part .. " goes down")
      end
      out[#out + 1] = { math.tointeger(tonumber(from)) or 1, math.tointeger(tonumber(to)) or math.maxinteger }
    else
      command:stop("`" .. text .. "` is not a valid list; write 1,3-5")
    end
  end
  return out
end

local function within(list: {{integer}}, n: integer): boolean
  for _, pair in ipairs(list) do
    if n >= Array.at(pair, 1) and n <= Array.at(pair, 2) then return true end
  end
  return false
end

--- `text` cut at each `mark`.
local function fields(text: string, mark: string): mut {string}
  local out: mut {string} = {}
  local at = 1
  while true do
    local stop = text:find(mark, at, true)
    if stop == nil then
      out[#out + 1] = text:sub(at)
      return out
    end
    out[#out + 1] = text:sub(at, stop - 1)
    at = stop + #mark
  end
end

local function cut(command: Command): integer
  local options = command:options("b:c:f:d:sno:", { bytes = "b", characters = "c", fields = "f", delimiter = "d", ["only-delimited"] = "s", ["output-delimiter"] = "o", complement = "n" })
  local text = options.values["f"] or options.values["c"] or options.values["b"]
  if text == nil then command:misused("give -f, -c or -b with a list") end
  local list = ranges(command, text)
  local mark = options.values["d"] or "\t"
  if (utf8.len(mark) or #mark) ~= 1 then command:stop("-d takes one character") end
  local between = options.values["o"] or mark
  local out = command.out
  command:each(options.words, function(input: Input, _: string)
    lines(input, function(line: string, _: boolean)
      if options:has("f") then
        if line:find(mark, 1, true) == nil then
          if not options:has("s") then out:write(line .. "\n") end
          return
        end
        local kept: mut {string} = {}
        for i, field in ipairs(fields(line, mark)) do
          if within(list, i) ~= options:has("n") then kept[#kept + 1] = field end
        end
        out:write(table.concat(kept, between) .. "\n")
        return
      end
      local kept: mut {string} = {}
      local i = 0
      for ch in line:gmatch(if options:has("c") then "[^\x80-\xbf][\x80-\xbf]*" else "." end) do
        i = i + 1
        if within(list, i) ~= options:has("n") then kept[#kept + 1] = ch end
      end
      out:write(table.concat(kept) .. "\n")
    end)
  end)
  return command.status
end

local CLASSES <const>: {string: string} = {
  alpha = "%a", digit = "%d", alnum = "%w", upper = "%u", lower = "%l", space = "%s", punct = "%p", cntrl = "%c", xdigit = "%x", blank = "[ \t]",
  print = "[\32-\126]", graph = "[\33-\126]",
}

--- The characters of a set of `tr`. One of UTF-8 is one character.
local function set_of(command: Command, text: string, fill: integer, bytes: boolean): {string}
  local out: mut {string} = {}
  local at = 1
  while at <= #text do
    local name = text:match("^%[:(%a+):%]", at)
    local class = if name ~= nil then CLASSES[name] else nil end
    if name ~= nil and class ~= nil then
      for byte = 0, 127 do
        local ch = string.char(byte)
        if ch:find(class) ~= nil then out[#out + 1] = ch end
      end
      at = at + #name + 4
      continue
    end
    local again, count = text:match("^%[(.)%*(%d*)%]", at)
    if again ~= nil and count ~= nil then
      for _ = 1, math.tointeger(tonumber(count)) or math.max(0, fill - #out) do
        out[#out + 1] = again
      end
      at = at + #count + 4
      continue
    end
    local one = if bytes then "(.)" else "([^\x80-\xbf][\x80-\xbf]*)" end
    local ch = text:match("^" .. one, at) or text:sub(at, at)
    at = at + #ch
    local last = text:match("^%-" .. one, at)
    if last ~= nil then
      local first_code, last_code = if bytes then ch:byte() else utf8.codepoint(ch) end, if bytes then last:byte() else utf8.codepoint(last) end
      if last_code! < first_code! then
        command:stop("the range " .. ch .. "-" .. last .. " goes down")
      end
      if last_code! - first_code! > 70000 then
        command:stop("the range " .. ch .. "-" .. last .. " is too long")
      end
      for code = first_code!, last_code! do
        out[#out + 1] = if #ch == 1 and #last == 1 then string.char(code) else utf8.char(code) end
      end
      at = at + 1 + #last
    else
      out[#out + 1] = ch
    end
  end
  return out
end

local function tr(command: Command): integer
  local options = command:options("cCdst", { complement = "c", delete = "d", ["squeeze-repeats"] = "s", ["truncate-set1"] = "t" }, true)
  local first, second = options.words[1], options.words[2]
  local deletes, squeezes, other = options:has("d"), options:has("s"), options:has("c") or options:has("C")
  if first == nil or (second == nil and not deletes and not squeezes) then
    command:misused("give two sets")
  end
  local one, two = Syntax.unescape(first, false).text, Syntax.unescape(second or "", false).text
  -- Sets that are no UTF-8, as `\200-\377`, are of bytes.
  local bytes = utf8.len(one) == nil or utf8.len(two) == nil
  local from = set_of(command, one, 0, bytes)
  local to: {string} = {}
  if second ~= nil then to = set_of(command, two, #from, bytes) end
  local inside: mut {string: boolean} = {}
  for _, ch in ipairs(from) do
    inside[ch] = true
  end
  local map: mut {string: string} = {}
  local final = to[#to]
  if not deletes and final ~= nil then
    for i, ch in ipairs(from) do
      if to[i] ~= nil or not options:has("t") then map[ch] = to[i] or final end
    end
  end
  local squeezed: mut {string: boolean} = {}
  if squeezes then
    if second ~= nil then
      for _, ch in ipairs(to) do
        squeezed[ch] = true
      end
    else
      squeezed = inside
    end
  end
  local before = ""
  local wide = false
  for _, ch in ipairs(from) do
    wide = wide or #ch > 1
  end
  for _, ch in ipairs(to) do
    wide = wide or #ch > 1
  end
  local each = if wide then "[^\x80-\xbf][\x80-\xbf]*" else "." end
  local rest = ""
  local function changed(text: string, by: string): string
    return (text:gsub(by, function(ch: string): string
      -- What is no character is so many bytes.
      if #ch > 1 and utf8.len(ch) == nil then return changed(ch, ".") end
      local hit = (inside[ch] == true) ~= other
      local new = ch
      if hit then
        if deletes then return "" end
        new = if other then (final or ch) else (map[ch] or ch) end
      end
      if squeezes and new == before and (squeezed[new] == true) ~= (other and second == nil) then
        return ""
      end
      before = new
      return new
    end))
  end
  local function change(text: string)
    local loose = if wide then text:match("^[\x80-\xbf]*") or "" else "" end
    command.out:write(changed(loose, ".") .. changed(text:sub(#loose + 1), each))
  end
  while true do
    local text = command.input:read()
    if text == false then break end
    text = rest .. text
    rest = ""
    if each ~= "." then
      -- The start of a character waits for the rest of it.
      local tail_at = text:find("[\xc0-\xff][\x80-\xbf]*$")
      if tail_at ~= nil and utf8.len(text, tail_at) == nil and #text - tail_at < 3 then
        rest = text:sub(tail_at)
        text = text:sub(1, tail_at - 1)
      end
    end
    change(text)
    Flow.breathe()
  end
  change(rest)
  return command.status
end

--- One `-k` of `sort`.
local record Key
  from: integer
  from_char: integer
  to?: integer
  to_char: integer
  flags: string
end

local MONTHS <const> = { "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" }

--- The number at the start of `text`, 0 where there is none.
local function leading(text: string): number
  return tonumber(text:match("^%s*(%-?%d*%.?%d*)") or "") or 0
end

--- Which of two versions such as `1.10` is the first: below 0, 0 or above.
local function versions(a: string, b: string): integer
  local x, y = 1, 1
  while x <= #a or y <= #b do
    local da, db = a:match("^%d+", x), b:match("^%d+", y)
    if da ~= nil and db ~= nil then
      local na, nb = (da:gsub("^0+", "")), (db:gsub("^0+", ""))
      if #na ~= #nb then return if #na < #nb then -1 else 1 end end
      if na ~= nb then return if na < nb then -1 else 1 end end
      x, y = x + #da, y + #db
    else
      local ca, cb = a:sub(x, x), b:sub(y, y)
      if ca ~= cb then return if ca < cb then -1 else 1 end end
      x, y = x + 1, y + 1
    end
  end
  return 0
end

local function sort(command: Command): integer
  local options = command:options("bdfgihMnrRsuVzcCk:t:o:mS:T:", { ["numeric-sort"] = "n", reverse = "r", unique = "u", key = "k", ["field-separator"] = "t", output = "o", ["version-sort"] = "V", ["human-numeric-sort"] = "h", ["random-sort"] = "R", ["ignore-case"] = "f", check = "c", stable = "s" })
  local mark = options.values["t"]
  if mark ~= nil and #mark ~= 1 then
    if mark == "\\t" then
      mark = "\t"
    elseif mark == "\\0" then
      mark = "\0"
    else
      command:stop("-t takes one character")
    end
  end
  local flags = table.concat(options.order)
  local keys: mut {Key} = {}
  for _, text in ipairs(options.every["k"] or {}) do
    local f, c, fl, rest = text:match("^(%d+)%.?(%d*)([a-zA-Z]*)(.*)$")
    local tf, tc, tl = (rest or ""):match("^,(%d+)%.?(%d*)([a-zA-Z]*)$")
    if f == nil or (rest ~= "" and tf == nil) then
      command:stop("`" .. text .. "` is not a valid key; write 2 or 2,3n")
    end
    local own = (fl or "") .. (tl or "")
    keys[#keys + 1] = {
      from = math.tointeger(tonumber(f)) or 1, from_char = math.tointeger(tonumber(c or "")) or 1,
      to = math.tointeger(tonumber(tf or "")), to_char = math.tointeger(tonumber(tc or "")) or 0, flags = if own == "" then flags else own end,
    }
  end
  if #keys == 0 then
    keys = { { from = 0, from_char = 1, to = nil, to_char = 0, flags = flags } }
  end
  local seeds: mut {string: string} = {}

  --- What a line is held against others by, for `key`.
  local function part(line: string, key: Key): string
    if key.from == 0 then return line end
    local starts: mut {integer} = {}
    local stops: mut {integer} = {}
    local at = 1
    while at <= #line + 1 do
      local stop: integer
      if mark ~= nil then
        stop = (line:find(mark, at, true) or (#line + 1)) - 1
      else
        -- A field holds the blanks before it.
        local _, blanks = line:find("^%s*", at)
        stop = (line:find("%s", (blanks or 0) + 1) or (#line + 1)) - 1
        if at > #line then break end
      end
      starts[#starts + 1] = at
      stops[#stops + 1] = stop
      at = stop + (if mark ~= nil then 2 else 1 end)
    end
    local start = starts[key.from]
    if start == nil then return "" end
    if key.flags:find("b", 1, true) ~= nil then start = line:find("%S", start) or (#line + 1) end
    local stop = #line
    if key.to ~= nil then
      stop = stops[key.to] or #line
      local first = starts[key.to]
      if key.to_char > 0 and first ~= nil then stop = math.min(stop, first + key.to_char - 1) end
    end
    return line:sub(start + key.from_char - 1, stop)
  end

  local function value(text: string, how: string): string | number
    if how:find("[ng]") ~= nil then
      if how:find("g", 1, true) ~= nil then
        return tonumber(text:match("^%s*([-+%w.]+)") or "") or -math.huge
      end
      return leading(text)
    end
    if how:find("h", 1, true) ~= nil then
      local digits, unit = text:match("^%s*(%-?%d*%.?%d*)([KMGTPEk]?)")
      local power = ("KMGTPE"):find((unit or ""):upper(), 1, true)
      return (tonumber(digits or "") or 0) * (if unit == "" or power == nil then 1 else 1024.0 ^ power end)
    end
    if how:find("M", 1, true) ~= nil then
      local name = text:match("^%s*(%a%a%a)")
      for i, month in ipairs(MONTHS) do
        if name ~= nil and name:upper() == month then return i end
      end
      return 0
    end
    if how:find("R", 1, true) ~= nil then
      local seed = seeds[text] or Rand.entropy(8)!
      seeds[text] = seed
      return seed
    end
    local out = text
    if how:find("f", 1, true) ~= nil then out = out:upper() end
    if how:find("d", 1, true) ~= nil then out = out:gsub("[^%w%s]", "") end
    if how:find("i", 1, true) ~= nil then out = out:gsub("[^\32-\126]", "") end
    if how:find("b", 1, true) ~= nil then out = out:gsub("^%s+", "") end
    return out
  end

  local whole <const> = all_lines(command, options.words, if options:has("z") then "\0" else "\n" end)
  if command.status ~= 0 then return 2 end
  local record Row
    line: string
    values: {string | number}
    at: integer
  end
  local rows: mut {Row} = {}
  for i, line in ipairs(whole) do
    local values: mut {string | number} = {}
    for _, key in ipairs(keys) do
      local one = value(part(line, key), key.flags)
      values[#values + 1] = one
    end
    rows[#rows + 1] = { line = line, values = values, at = i }
    if i % 1024 == 0 then Flow.breathe() end
  end
  local function order(a: Row, b: Row): integer
    for i, key in ipairs(keys) do
      local x, y = Array.at(a.values, i), Array.at(b.values, i)
      local way = 0
      if x is string and y is string then
        if key.flags:find("V", 1, true) ~= nil then
          way = versions(x, y)
        elseif x ~= y then
          way = if x < y then -1 else 1 end
        end
      elseif x is number and y is number and x ~= y then
        way = if x < y then -1 else 1 end
      end
      if way ~= 0 then return if key.flags:find("r", 1, true) ~= nil then -way else way end end
    end
    return 0
  end
  local plain = options:has("s") or options:has("u")
  local function before(a: Row, b: Row): boolean
    local way = order(a, b)
    if way ~= 0 then return way < 0 end
    if not plain and a.line ~= b.line then
      return (a.line < b.line) ~= options:has("r")
    end
    return a.at < b.at
  end
  if options:has("c") or options:has("C") then
    for i = 2, #rows do
      local a, b = Array.at(rows, i - 1), Array.at(rows, i)
      local way = order(a, b)
      if way > 0 or (way == 0 and options:has("u")) then
        if options:has("c") then
          command:say("line " .. tostring(i) .. " is out of order: " .. b.line)
        end
        return 1
      end
    end
    return 0
  end
  table.sort(rows, before)
  local out: mut {string} = {}
  local last: Row? = nil
  for _, row in ipairs(rows) do
    if not (options:has("u") and last ~= nil and order(last, row) == 0) then
      out[#out + 1] = row.line .. (if options:has("z") then "\0" else "\n" end)
      last = row
    end
  end
  local text = table.concat(out)
  local file = options.values["o"]
  if file ~= nil then
    local open = command:create(file)
    if open.output ~= nil then
      open.output:write(text)
      open.output:flush()
    end
    open:drop()
  else
    command.out:write(text)
  end
  return command.status
end

local function uniq(command: Command): integer
  local options = command:options("cduif:s:w:z", { count = "c", repeated = "d", unique = "u", ["ignore-case"] = "i", ["skip-fields"] = "f", ["skip-chars"] = "s", ["check-chars"] = "w" })
  local skip, chars, most = command:count(options, "f", 0), command:count(options, "s", 0), command:count(options, "w", math.maxinteger)
  local held: string? = nil
  local held_key = ""
  local count = 0
  local out = command.out
  local target: Flow.Open? = nil
  local name = options.words[2]
  if name ~= nil then
    target = command:create(name)
    out = target!.output or out
  end
  local function say()
    if held == nil then return end
    if (options:has("d") and count < 2) or (options:has("u") and count > 1) then return end
    out:write((if options:has("c") then string.format("%7d ", count) else "" end) .. held! .. "\n")
  end
  command:each({ options.words[1] or "-" }, function(input: Input, _: string)
    lines(input, function(line: string, _: boolean)
      local key = line
      for _ = 1, skip do
        key = key:gsub("^%s*%S*", "", 1)
      end
      key = key:sub(chars + 1, if most == math.maxinteger then -1 else chars + most end)
      if options:has("i") then key = key:lower() end
      if held ~= nil and key == held_key then
        count = count + 1
      else
        say()
        held, held_key, count = line, key, 1
      end
    end)
  end)
  say()
  out:flush()
  if target ~= nil then target:drop() end
  return command.status
end

local record Grep
end

--- Whether `grep` with `options` prints nothing of its input, which may then be where it prints to.
local function quiet_of(options: Commands.Options): boolean
  return options:has("q") or options:has("l") or options:has("L") or options:has("c")
end

--- The most bytes of a file that `grep` holds whole.
local WHOLE_MOST <const> = 32 << 20

--- `grep`; `kind` is "" for basic expressions, "E" for extended ones, "F" for plain text.
function Grep.of(kind: string): function(Command): integer
  return function(command: Command): integer
    local options = command:options("EFGPivwxclLnqhHorsRzbaIe:f:m:A:B:C:\1:\2:\3:\4::", {
      ["extended-regexp"] = "E", ["fixed-strings"] = "F", ["ignore-case"] = "i", ["invert-match"] = "v", ["word-regexp"] = "w", ["line-regexp"] = "x", count = "c",
      ["files-with-matches"] = "l", ["files-without-match"] = "L", ["line-number"] = "n", quiet = "q", silent = "q", ["no-filename"] = "h", ["with-filename"] = "H",
      ["only-matching"] = "o", recursive = "r", ["no-messages"] = "s", regexp = "e", file = "f", ["max-count"] = "m", ["after-context"] = "A", ["before-context"] = "B",
      context = "C", color = "\4", colour = "\4", include = "\1", exclude = "\2", ["exclude-dir"] = "\3", text = "a",
      ["byte-offset"] = "b", ["null-data"] = "z", ["dereference-recursive"] = "R", ["perl-regexp"] = "P",
    })
    local names: mut {string} = Commands.after(options.words, 0)
    local patterns: mut {string} = {}
    local function add(text: string)
      for _, line in ipairs(fields(text, "\n")) do
        patterns[#patterns + 1] = line
      end
    end
    for _, text in ipairs(options.every["e"] or {}) do
      add(text)
    end
    for _, name in ipairs(options.every["f"] or {}) do
      local text = command:read(name)
      if text == nil then Flow.quit(2) end
      if text ~= "" then add((text:gsub("\n$", ""))) end
    end
    if not options:has("e") and not options:has("f") then
      local first = table.remove(names, 1)
      if first == nil then command:misused("give a pattern") end
      add(first)
    end
    local plain = kind == "F" or options:has("F")
    local extended = kind == "E" or options:has("E") or options:has("P")
    local sources: mut {string} = {}
    for _, text in ipairs(patterns) do
      if plain then
        sources[#sources + 1] = Pattern.escape(text)
      else
        local source, why = Pattern.of_posix(text, extended)
        if source == nil then
          command:say("`" .. text .. "`: " .. why.message)
          return 2
        end
        sources[#sources + 1] = source
      end
    end
    local words = options:has("w") and not options:has("x")
    local source = if #sources == 0 then "[^\\x00-\\x{10FFFF}]" else "(?:" .. table.concat(sources, "|") .. ")" end
    if options:has("x") then
      source = "^" .. source .. "$"
    elseif words then
      -- A word has the end of the line or no letter of a word on each side.
      source = "(?:^|\\W)(" .. source .. ")(?:\\W|$)"
    end
    local pattern, why = Pattern.raw(source, if options:has("i") then "i" else "" end)
    if pattern == nil then
      command:say(why.message)
      return 2
    end
    -- The same over a whole text, which it searches some fifty times as fast as line by line: no line matches where it finds nothing.
    -- `\A` and `\z` mean the ends of a line here, and so does a line of -z end elsewhere.
    local whole: Regex.Pattern? = nil
    if not options:has("v") and not options:has("z") and not source:find("\\[Az]") then
      whole = Pattern.raw(source, if options:has("i") then "im" else "m" end)
    end
    local tree = options:has("r") or options:has("R")
    if tree and #names == 0 then names = { "." } end
    local named = (#names > 1 or tree or options:has("H")) and not options:has("h")
    local most = command:count(options, "m", math.maxinteger)
    local after = command:count(options, "A", command:count(options, "C", 0))
    local earlier = command:count(options, "B", command:count(options, "C", 0))
    local color = options.values["\4"] or "auto"
    local colored = if color == "auto" or color == "" then command:columns() ~= nil and command.host:get("NO_COLOR") == nil else color == "always" end
    --- Whether `name` is one of the patterns of the option `letter`.
    local function among(letter: string, name: string): boolean
      for _, glob in ipairs(options.every[letter] or {}) do
        if Pattern.matches(glob, name) then return true end
      end
      return false
    end
    --- Where the matches in `line` begin and end.
    local function places(line: string): {{integer}}
      local list: mut {{integer}} = {}
      if not words then
        for match in pattern:find_all(line) do
          if match.stop >= match.start then list[#list + 1] = { match.start, match.stop } end
        end
        return list
      end
      local at = 1
      while at <= #line do
        local match = pattern:find(line, at)
        local span = if match ~= nil then match:span(1) else nil end
        if match == nil or span == nil then break end
        if span.stop >= span.start then list[#list + 1] = { span.start, span.stop } end
        -- What ends one word begins the next.
        at = math.max(at + 1, span.stop + 1)
      end
      return list
    end
    local found, wrong = false, false
    local lister = options:has("l") or options:has("L")
    local out = command.out

    local function search(input: Input, name: string)
      local n, hits, last, more = 0, 0, 0, 0
      -- How many bytes come before the line.
      local offset = 0
      local held: mut {string} = {}
      local shown = if name == "-" then "(standard input)" else name end
      local binary = false
      local function put(line: string, at: integer, mark: string, place: integer)
        local before = ""
        if named then
          before = (if colored then "\27[35m" .. shown .. "\27[36m" .. mark .. "\27[0m" else shown .. mark end)
        end
        if options:has("n") then
          before = before .. (if colored then "\27[32m" .. tostring(at) .. "\27[36m" .. mark .. "\27[0m" else tostring(at) .. mark end)
        end
        if options:has("b") then
          before = before .. (if colored then "\27[32m" .. tostring(place) .. "\27[36m" .. mark .. "\27[0m" else tostring(place) .. mark end)
        end
        out:write(before .. line .. "\n")
      end
      local quiet = options:has("q") or lister or options:has("c")
      while hits < most or more > 0 do
        local line = input:upto(if options:has("z") then "\0" else "\n" end)
        if line == false then break end
        n = n + 1
        local here = offset
        offset = offset + #line + 1
        if n % 512 == 0 then Flow.breathe() end
        if options:has("I") and line:find("\0", 1, true) ~= nil then
          hits = 0
          break
        end
        if not binary and not options:has("a") and line:find("\0", 1, true) ~= nil then
          binary = true
        end
        local hit = hits < most and pattern:test(line) ~= options:has("v")
        if hit then
          hits = hits + 1
          found = true
          if options:has("q") then return end
          if lister then break end
          if quiet then continue end
          if binary then
            out:write(shown .. ": binary file matches\n")
            return
          end
          if (after > 0 or earlier > 0) and last > 0 and n - #held > last + 1 then
            out:write("--\n")
          end
          local begins = here
          for _, text in ipairs(held) do
            begins = begins - #text - 1
          end
          for i, text in ipairs(held) do
            put(text, n - #held + i - 1, "-", begins)
            begins = begins + #text + 1
          end
          held = {}
          if options:has("o") then
            if not options:has("v") then
              for _, place in ipairs(places(line)) do
                local text = line:sub(Array.at(place, 1), Array.at(place, 2))
                put(if colored then "\27[1;31m" .. text .. "\27[0m" else text end, n, ":", here + Array.at(place, 1) - 1)
              end
            end
          elseif colored and not options:has("v") then
            local text: mut {string} = {}
            local at = 1
            for _, place in ipairs(places(line)) do
              local from, to = Array.at(place, 1), Array.at(place, 2)
              text[#text + 1] = line:sub(at, from - 1) .. "\27[1;31m" .. line:sub(from, to) .. "\27[0m"
              at = to + 1
            end
            put(table.concat(text) .. line:sub(at), n, ":", here)
          else
            put(line, n, ":", here)
          end
          last = n
          more = after
        elseif more > 0 then
          put(line, n, "-", here)
          last = n
          more = more - 1
        elseif earlier > 0 and not quiet then
          held[#held + 1] = line
          if #held > earlier then table.remove(held, 1) end
        end
      end
      if options:has("c") then
        out:write((if named then shown .. ":" else "" end) .. tostring(hits) .. "\n")
      elseif (options:has("l") and hits > 0) or (options:has("L") and hits == 0) then
        out:write(shown .. "\n")
      end
    end

    local function visit(name: string, above: {sys.Stat}, known?: sys.Stat)
      if options:has("q") and found then return end
      local there = if known ~= nil then known elseif name ~= "-" then command:stat(name) else nil end
      if there ~= nil and there.kind == "dir" then
        if not tree then
          if not options:has("s") then command:say(name .. ": Is a directory") end
          return
        end
        local inner: mut {sys.Stat} = { there }
        for _, one in ipairs(above) do
          -- A link that leads back above itself has no end.
          if one.dev == there.dev and one.ino == there.ino and one.ino ~= 0 then return end
          inner[#inner + 1] = one
        end
        local inside = command:names(name) or {}
        local stats: {string: sys.Stat} = {}
        for i, one in ipairs(inside) do
          if options:has("q") and found then return end
          if i % AT_ONCE == 1 then
            -- Not all at once: the first file can be enough.
            local paths: mut {string} = {}
            for next_one = i, math.min(i + AT_ONCE - 1, #inside) do
              paths[#paths + 1] = command:join(name, inside[next_one]!)
            end
            stats = command:stats(paths, not options:has("R"))
          end
          local path = command:join(name, one)
          local at = stats[path]
          if at == nil then continue end
          if at.kind == "dir" then
            if not among("\3", one) then visit(path, inner, at) end
          elseif at.kind == "file" and not among("\2", one) and (options.every["\1"] == nil or among("\1", one)) then
            visit(path, inner, at)
          end
        end
        return
      end
      if (options:has("s") and name ~= "-" and there == nil) or (not quiet_of(options) and command:feeds_itself(name)) then
        wrong = true
        return
      end
      local open = command:begin(name)
      if open == nil then
        wrong = true
        return
      end
      local input = open.input or command.input
      -- A file of /proc says that it has none, and may have no end.
      if whole ~= nil and there ~= nil and there.kind == "file" and there.size > 0 and there.size <= WHOLE_MOST then
        local text = input:all()
        if whole:test(text) then input:back(text) else Flow.breathe() end
      end
      search(input, name)
      open:drop()
    end
    if #names == 0 then names = { "-" } end
    for _, name in ipairs(names) do
      visit(name, {})
    end
    if options:has("q") and found then return 0 end
    return if wrong then 2 elseif found then 0 else 1 end
  end
end

local function tee(command: Command): integer
  local options = command:options("ai", { append = "a" })
  local record Copy
    name: string
    open: Flow.Open
    --- Whether a write to it failed.
    mut broken: boolean
  end
  local files: mut {Copy} = {}
  for _, name in ipairs(options.words) do
    local open = command:try_create(name, options:has("a"))
    if open ~= nil then files[#files + 1] = { name = name, open = open, broken = false } end
  end
  while true do
    local text = command.input:read()
    if text == false then break end
    command.out:write(text)
    command.out:flush()
    for _, file in ipairs(files) do
      local output = file.open.output
      if output == nil or file.broken then continue end
      local ok, trouble = pcall(function()
        output:write(text)
        output:flush()
      end)
      if ok then continue end
      -- One that can take no more does not keep the text from the rest.
      local quit = Flow.quit_of(trouble)
      if quit == nil or quit.status == 130 then error(trouble, 0) end
      command:fail(file.name .. ": " .. (quit.why or "nothing reads it"))
      file.broken = true
    end
  end
  return command.status
end

local function seq(command: Command): integer
  local words: mut {string} = {}
  local wide, between = false, "\n"
  local format: string? = nil
  local args = command.args
  local i = 1
  while i <= #args do
    local word = Array.at(args, i)
    if word == "-w" then
      wide = true
    elseif word == "-s" or word == "-f" then
      i = i + 1
      local value = args[i]
      if value == nil then command:misused(word .. " takes a value") end
      if word == "-s" then between = value else format = value end
    elseif word:sub(1, 2) == "-s" then
      between = word:sub(3)
    else
      words[#words + 1] = word
    end
    i = i + 1
  end
  local numbers: mut {number} = {}
  local places = 0
  for _, word in ipairs(words) do
    local n = tonumber(word)
    if n == nil then command:misused("`" .. word .. "` is not a number") end
    numbers[#numbers + 1] = n
    if math.type(n) == "float" then places = math.max(places, #(word:match("%.(%d*)$") or "")) end
  end
  if #numbers == 0 or #numbers > 3 then command:misused("give one to three numbers") end
  local first = if #numbers > 1 then Array.at(numbers, 1) else 1 end
  local step = if #numbers > 2 then Array.at(numbers, 2) else 1 end
  local last = Array.at(numbers, #numbers)
  if step == 0 then command:stop("step cannot be 0") end
  local function shown(n: number): string
    if format ~= nil then return string.format(format, n) end
    return if places > 0 then string.format("%." .. tostring(places) .. "f", n) else string.format("%.0f", n) end
  end
  local width = if wide then math.max(#shown(first), #shown(last)) else 0 end
  local n = 0
  while true do
    local value = first + n * step
    if (step > 0 and value > last + step * 1e-10) or (step < 0 and value < last + step * 1e-10) then
      break
    end
    local text = shown(value)
    if #text < width then
      local sign = text:match("^-") or ""
      text = sign .. ("0"):rep(width - #text) .. text:sub(#sign + 1)
    end
    command.out:write((if n > 0 then between else "" end) .. text)
    n = n + 1
    if n % 1024 == 0 then Flow.breathe() end
  end
  if n > 0 then command.out:write("\n") end
  return 0
end

local function paste(command: Command): integer
  local options = command:options("sd:", { serial = "s", delimiters = "d" })
  local marks: mut {string} = {}
  local text = options.values["d"] or "\t"
  for ch in Syntax.unescape(text:gsub("\\0", "\1"), false).text:gmatch(".") do
    marks[#marks + 1] = if ch == "\1" then "" else ch end
  end
  if #marks == 0 then marks[1] = "" end
  local inputs = command:inputs(options.words)
  if options:has("s") then
    for _, input in ipairs(inputs) do
      local n = 0
      lines(input, function(line: string, _: boolean)
        command.out:write((if n > 0 then Array.at(marks, (n - 1) % #marks + 1) else "" end) .. line)
        n = n + 1
      end)
      command.out:write("\n")
    end
    return command.status
  end
  while true do
    local parts: mut {string} = {}
    local any = false
    for i, input in ipairs(inputs) do
      local line = input:line()
      if line ~= false then any = true end
      parts[#parts + 1] = (if i > 1 then Array.at(marks, (i - 2) % #marks + 1) else "" end) .. (if line == false then "" else line end)
    end
    if not any then return command.status end
    command.out:write(table.concat(parts) .. "\n")
  end
end

--- Two inputs of a command that compares them.
local function pair(command: Command, words: {string}): Input, Input
  local a, b = words[1], words[2]
  if a == nil or b == nil then command:misused("name two files") end
  local one, two = command:open(a), command:open(b)
  if one == nil or two == nil then Flow.quit(2) end
  return one, two
end

local function comm(command: Command): integer
  local options = command:options("123")
  local one, two = pair(command, options.words)
  local a, b = one:line(), two:line()
  local function put(column: integer, text: string)
    if options:has(tostring(column)) then return end
    local gap = 0
    for i = 1, column - 1 do
      if not options:has(tostring(i)) then gap = gap + 1 end
    end
    command.out:write(("\t"):rep(gap) .. text .. "\n")
  end
  while a ~= false or b ~= false do
    if b == false or (a ~= false and a < b) then
      if a ~= false then put(1, a) end
      a = one:line()
    elseif a == false or b < a then
      put(2, b)
      b = two:line()
    else
      put(3, a)
      a, b = one:line(), two:line()
    end
  end
  return command.status
end

local function join_files(command: Command): integer
  local options = command:options("t:1:2:j:a:v:e:o:i")
  local mark = options.values["t"]
  local by = command:count(options, "j", 1)
  local at_one, at_two = command:count(options, "1", by), command:count(options, "2", by)
  local empty = options.values["e"] or ""
  local one, two = pair(command, options.words)
  local function cut_line(line: string): {string}
    if mark == "" then return { line } end
    if mark ~= nil then return fields(line, mark) end
    local out: mut {string} = {}
    for word in line:gmatch("%S+") do
      out[#out + 1] = word
    end
    return out
  end
  local rows: mut {string: mut {{string}}} = {}
  local order: mut {string} = {}
  lines(two, function(line: string, _: boolean)
    local parts = cut_line(line)
    local key = parts[at_two] or ""
    local list = rows[key]
    if list == nil then
      rows[key] = { parts }
      order[#order + 1] = key
    else
      list[#list + 1] = parts
    end
  end)
  local used: mut {string: boolean} = {}
  local function alone(which: string): boolean
    for _, letter in ipairs({ "a", "v" }) do
      for _, value in ipairs(options.every[letter] or {}) do
        if value == which then return true end
      end
    end
    return false
  end
  local function put(key: string, a: {string}, b: {string})
    local out: mut {string} = {}
    local format = options.values["o"]
    if format ~= nil then
      for item in format:gmatch("[^, ]+") do
        local file, field = item:match("^([12])%.(%d+)$")
        local value: string? = key
        if file ~= nil and field ~= nil then
          value = (if file == "1" then a else b end)[math.tointeger(tonumber(field)) or 0]
        end
        out[#out + 1] = if value == nil or value == "" then empty else value end
      end
    else
      out[1] = key
      for i, value in ipairs(a) do
        if i ~= at_one then out[#out + 1] = value end
      end
      for i, value in ipairs(b) do
        if i ~= at_two then out[#out + 1] = value end
      end
    end
    command.out:write(table.concat(out, mark or " ") .. "\n")
  end
  lines(one, function(line: string, _: boolean)
    local parts = cut_line(line)
    local key = parts[at_one] or ""
    local list = rows[key]
    if list ~= nil then
      used[key] = true
      if not options:has("v") then
        for _, other in ipairs(list) do
          put(key, parts, other)
        end
      end
    elseif alone("1") then
      put(key, parts, {})
    end
  end)
  if alone("2") then
    for _, key in ipairs(order) do
      if used[key] ~= true then
        for _, other in ipairs(rows[key] or {}) do
          put(key, {}, other)
        end
      end
    end
  end
  return command.status
end

local function nl(command: Command): integer
  local options = command:options("b:w:s:v:i:n:")
  local style = options.values["b"] or "t"
  local n = command:count(options, "v", 1)
  local width = command:count(options, "w", 6)
  local way = options.values["n"] or "rn"
  command:each(options.words, function(input: Input, _: string)
    lines(input, function(line: string, _: boolean)
      if style == "a" or (style == "t" and line ~= "") then
        local text = string.format("%" .. (if way == "ln" then "-" elseif way == "rz" then "0" else "" end) .. tostring(width) .. "d", n)
        command.out:write(text .. (options.values["s"] or "\t") .. line .. "\n")
        n = n + command:count(options, "i", 1)
      else
        command.out:write((" "):rep(width) .. (" "):rep(#(options.values["s"] or "\t")) .. line .. "\n")
      end
    end)
  end)
  return command.status
end

local function fold(command: Command): integer
  local options = command:options("bsw:", { width = "w", spaces = "s" })
  local width = command:count(options, "w", 80)
  if width < 1 then command:stop("width must be at least 1") end
  command:each(options.words, function(input: Input, _: string)
    lines(input, function(line: string, ended: boolean)
      local wide = utf8.len(line) ~= nil
      local at = 1
      while true do
        local stop = if wide then (utf8.offset(line, width + 1, at) or (#line + 1)) - 1 else at + width - 1 end
        if stop >= #line then break end
        if options:has("s") then
          local gap = line:sub(at, stop):match("^.*[ \t]()")
          stop = if gap ~= nil then at + (math.tointeger(gap) or 1) - 2 else stop end
        end
        command.out:write(line:sub(at, stop) .. "\n")
        at = stop + 1
      end
      command.out:write(line:sub(at) .. (if ended then "\n" else "" end))
    end)
  end)
  return command.status
end

local function expand(command: Command): integer
  local options = command:options("it:", { tabs = "t", initial = "i" })
  local size = command:count(options, "t", 8)
  command:each(options.words, function(input: Input, _: string)
    lines(input, function(line: string, ended: boolean)
      local column = 0
      local begun = false
      local text = line:gsub("[^\x80-\xbf][\x80-\xbf]*", function(ch: string): string
        if ch == "\t" and not (options:has("i") and begun) then
          local gap = size - column % size
          column = column + gap
          return (" "):rep(gap)
        end
        if ch ~= " " then begun = true end
        column = column + 1
        return ch
      end)
      command.out:write(text .. (if ended then "\n" else "" end))
    end)
  end)
  return command.status
end

local function unexpand(command: Command): integer
  local options = command:options("aft:", { all = "a", tabs = "t" })
  local size = command:count(options, "t", 8)
  command:each(options.words, function(input: Input, _: string)
    lines(input, function(line: string, ended: boolean)
      local out: mut {string} = {}
      local column, gap = 0, 0
      local begun = false
      for ch in line:gmatch(".") do
        if ch == " " and (not begun or options:has("a") or options:has("t")) then
          gap = gap + 1
          column = column + 1
          if column % size == 0 then
            out[#out + 1] = if gap > 1 or not begun then "\t" else " " end
            gap = 0
          end
        elseif ch == "\t" then
          gap = 0
          column = (column // size + 1) * size
          out[#out + 1] = ch
        else
          out[#out + 1] = (" "):rep(gap) .. ch
          gap = 0
          column = column + 1
          begun = true
        end
      end
      out[#out + 1] = (" "):rep(gap)
      command.out:write(table.concat(out) .. (if ended then "\n" else "" end))
    end)
  end)
  return command.status
end

local BASE32 <const> = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

local function to_base32(data: string): string
  local out: mut {string} = {}
  local held, bits = 0, 0
  for ch in data:gmatch(".") do
    held = ((held << 8) | (ch:byte() or 0)) & 0xffff
    bits = bits + 8
    while bits >= 5 do
      bits = bits - 5
      local at = ((held >> bits) & 31) + 1
      out[#out + 1] = BASE32:sub(at, at)
    end
  end
  if bits > 0 then
    local at = ((held << (5 - bits)) & 31) + 1
    out[#out + 1] = BASE32:sub(at, at)
  end
  return table.concat(out) .. ("="):rep(-#out % 8)
end

local function of_base32(text: string): string?
  local out: mut {string} = {}
  local held, bits = 0, 0
  for ch in text:gsub("=+$", ""):gmatch(".") do
    local at = BASE32:find(ch, 1, true)
    if at == nil then return nil end
    held = ((held << 5) | (at - 1)) & 0xffff
    bits = bits + 5
    if bits >= 8 then
      bits = bits - 8
      out[#out + 1] = string.char((held >> bits) & 255)
    end
  end
  return table.concat(out)
end

local function based(five: boolean): function(Command): integer
  return function(command: Command): integer
    local options = command:options("diw:", { decode = "d", ["ignore-garbage"] = "i", wrap = "w" })
    local width = command:count(options, "w", 76)
    command:each({ options.words[1] or "-" }, function(input: Input, _: string)
      local held = ""
      local function decode(text: string)
        local data: string? = nil
        if five then
          data = of_base32(text)
        else
          local decoded, _ = Codec.unbase64(text)
          data = decoded
        end
        if data == nil then command:stop("input is not valid " .. command.name) end
        command.out:write(data)
      end
      while true do
        if options:has("d") then
          local text = input:read()
          if text == false then break end
          held = held .. text:gsub(if options:has("i") then "[^%w+/=]" else "%s" end, "")
          -- Eight letters are whole bytes in both.
          local whole = (#held // 8) * 8
          -- What is after an `=` is the end's to judge.
          if held:find("=", 1, true) == nil and whole > 0 then
            decode(held:sub(1, whole))
            held = held:sub(whole + 1)
          end
        else
          -- Fifteen bytes are whole letters in both.
          local text = input:take(15 * 1024)
          if text == "" then break end
          held = held .. (if five then to_base32(text) else Codec.base64(text) end)
          if width <= 0 then
            command.out:write(held)
            held = ""
          end
          local at = 1
          while #held - at + 1 > width and width > 0 do
            command.out:write(held:sub(at, at + width - 1) .. "\n")
            at = at + width
          end
          held = held:sub(at)
        end
        Flow.breathe()
      end
      if options:has("d") then
        decode(held)
      elseif held ~= "" then
        command.out:write(held .. "\n")
      end
    end)
    return command.status
  end
end

local function strings(command: Command): integer
  local options = command:options("afon:t:")
  local least = command:count(options, "n", 4)
  local base = options.values["t"] or (if options:has("o") then "o" else nil end)
  command:each(options.words, function(input: Input, name: string)
    -- The pieces of the text that is being read, and the place it began.
    local pieces: mut {string} = {}
    local began, place = 0, 0
    local function finish()
      local text = table.concat(pieces)
      pieces = {}
      if #text < least or text == "" then return end
      local before = if options:has("f") then name .. ": " else "" end
      if base ~= nil then
        before = before .. string.format(if base == "x" then "%7x " elseif base == "o" then "%7o " else "%7d " end, began)
      end
      command.out:write(before .. text .. "\n")
    end
    while true do
      local data = input:read()
      if data == false then break end
      local at = 1
      while at <= #data do
        local from, to = data:find("[\t\32-\126]+", at)
        if #pieces > 0 and from ~= at then finish() end
        if from == nil or to == nil then break end
        if #pieces == 0 then began = place + from - 1 end
        pieces[#pieces + 1] = data:sub(from, to)
        if to < #data then finish() end
        at = to + 1
      end
      place = place + #data
      Flow.breathe()
    end
    finish()
  end)
  return command.status
end

local function column(command: Command): integer
  local options = command:options("ts:o:c:", { table = "t", separator = "s", ["output-separator"] = "o" })
  local rows: mut {{string}} = {}
  local wide: mut {integer: integer} = {}
  local mark = options.values["s"]
  for _, line in ipairs(all_lines(command, options.words)) do
    if line ~= "" then
      local parts: mut {string} = {}
      if options:has("t") then
        for part in line:gmatch(if mark == nil then "%S+" else "[^" .. mark:gsub("%W", "%%%0") .. "]+" end) do
          parts[#parts + 1] = part
        end
      else
        parts[1] = line
      end
      for i, part in ipairs(parts) do
        wide[i] = math.max(wide[i] or 0, utf8.len(part) or #part)
      end
      rows[#rows + 1] = parts
    end
  end
  if not options:has("t") then
    local size = ((wide[1] or 0) // 8) * 8 + 8
    local across = math.max(1, command:count(options, "c", command:columns() or 80) // size)
    local down = (#rows + across - 1) // across
    for r = 1, down do
      local parts: mut {string} = {}
      for c = 0, across - 1 do
        local row = rows[c * down + r]
        local text = if row ~= nil then row[1] else nil end
        if text ~= nil then
          local last = (c + 1) * down + r > #rows
          parts[#parts + 1] = if last then text else text .. ("\t"):rep((size - (utf8.len(text) or #text) + 7) // 8) end
        end
      end
      command.out:write(table.concat(parts) .. "\n")
    end
    return command.status
  end
  for _, parts in ipairs(rows) do
    local out: mut {string} = {}
    for i, part in ipairs(parts) do
      out[#out + 1] = if i == #parts then part else part .. (" "):rep((wide[i] or 0) - (utf8.len(part) or #part)) end
    end
    command.out:write(table.concat(out, options.values["o"] or "  ") .. "\n")
  end
  return command.status
end

local Text: Commands.Applets = {
  cat = { usage = "[-nbsvetA] [FILE]...", about = "print files", run = cat },
  head = { usage = "[-n LINES] [-c BYTES] [-qv] [FILE]...", about = "print the first lines", run = head },
  tail = { usage = "[-f] [-n LINES] [-c BYTES] [-qv] [FILE]...", about = "print the last lines; -f waits for more", run = tail },
  wc = { usage = "[-lwcmL] [FILE]...", about = "count lines, words and bytes", run = wc },
  cut = { usage = "-f LIST [-d MARK] [-s] | -c LIST [FILE]...", about = "print fields or characters of lines", run = cut },
  tr = { usage = "[-cds] SET [SET]", about = "change or delete characters", run = tr },
  sort = { usage = "[-nrufhVMRszcb] [-k KEY] [-t MARK] [-o FILE] [FILE]...", about = "sort lines", run = sort },
  uniq = { usage = "[-cdui] [-f FIELDS] [-s CHARS] [-w CHARS] [FILE [OUTPUT]]", about = "drop lines that repeat", run = uniq },
  grep = { usage = "[-EFivwxclLnqhHorsa] [-m N] [-A N] [-B N] [-C N] [-e PATTERN] [-f FILE] [PATTERN] [FILE]...", about = "print lines that match a pattern", run = Grep.of("") },
  egrep = { usage = "[options] PATTERN [FILE]...", about = "grep -E", run = Grep.of("E") },
  fgrep = { usage = "[options] TEXT [FILE]...", about = "grep -F", run = Grep.of("F") },
  tee = { usage = "[-a] [FILE]...", about = "copy input to files and standard output", run = tee },
  seq = { usage = "[-w] [-s MARK] [FIRST [STEP]] LAST", about = "count", run = seq },
  paste = { usage = "[-s] [-d MARKS] [FILE]...", about = "join lines side by side", run = paste },
  comm = { usage = "[-123] FILE FILE", about = "compare two sorted files", run = comm },
  join = { usage = "[-t MARK] [-1 FIELD] [-2 FIELD] [-a FILE] [-v FILE] [-o LIST] FILE FILE", about = "join lines that share a field", run = join_files },
  nl = { usage = "[-b STYLE] [-w WIDTH] [-s MARK] [-v FIRST] [FILE]...", about = "number lines", run = nl },
  fold = { usage = "[-s] [-w WIDTH] [FILE]...", about = "wrap long lines", run = fold },
  expand = { usage = "[-i] [-t WIDTH] [FILE]...", about = "convert tabs to spaces", run = expand },
  unexpand = { usage = "[-a] [-t WIDTH] [FILE]...", about = "convert spaces to tabs", run = unexpand },
  base64 = { usage = "[-d] [-w WIDTH] [FILE]", about = "encode or decode base64", run = based(false) },
  base32 = { usage = "[-d] [-w WIDTH] [FILE]", about = "encode or decode base32", run = based(true) },
  strings = { usage = "[-f] [-n LENGTH] [-t o|d|x] [FILE]...", about = "print text in binary files", run = strings },
  column = { usage = "[-t] [-s MARKS] [-o MARK] [FILE]...", about = "set lines in columns", run = column },
  tac = { usage = "[FILE]...", about = "print lines in reverse order", run = function(command: Command): integer
    command:each(command:options("").words, function(input: Input, _: string)
      local list: mut {string} = {}
      lines(input, function(line: string, ended: boolean)
        list[#list + 1] = line .. (if ended then "\n" else "" end)
      end)
      for i = #list, 1, -1 do
        command.out:write(Array.at(list, i))
      end
    end)
    return command.status
  end },
  rev = { usage = "[FILE]...", about = "print each line backwards", run = function(command: Command): integer
    command:each(command:options("").words, function(input: Input, _: string)
      lines(input, function(line: string, ended: boolean)
        -- The bytes of each character are turned round, and then with the whole line round again.
        local text = if utf8.len(line) ~= nil then line:gsub("[\xc0-\xff][\x80-\xbf]*", string.reverse) else line end
        command.out:write(text:reverse() .. (if ended then "\n" else "" end))
      end)
    end)
    return command.status
  end },
  shuf = { usage = "[-e] [-i LOW-HIGH] [-n COUNT] [FILE|WORD]...", about = "put lines in a random order", run = function(command: Command): integer
    local options = command:options("ei:n:rz", { ["input-range"] = "i", ["head-count"] = "n", echo = "e" })
    local list: {string} = {}
    local span = options.values["i"]
    if span ~= nil then
      local low, high = span:match("^(%d+)%-(%d+)$")
      local from, to = math.tointeger(tonumber(low or "")), math.tointeger(tonumber(high or ""))
      if from == nil or to == nil or to - from > 10000000 then
        command:stop("`" .. span .. "` is not a valid range")
      end
      local numbers: mut {string} = {}
      for n = from, to do
        numbers[#numbers + 1] = tostring(n)
      end
      list = numbers
    elseif options:has("e") then
      list = Commands.after(options.words, 0)
    else
      list = all_lines(command, options.words, if options:has("z") then "\0" else "\n" end)
    end
    local ending = if options:has("z") then "\0" else "\n" end
    local draw = Rand.new(math.tointeger(tonumber((string.unpack("<i8", Rand.entropy(8)!)))) or 0)
    if options:has("r") then
      if #list == 0 then return 0 end
      local left = command:count(options, "n", math.maxinteger)
      while left > 0 do
        command.out:write(Array.at(list, draw:int(1, #list)) .. ending)
        left = left - 1
        if left % 1024 == 0 then Flow.breathe() end
      end
      return command.status
    end
    -- What was put in the place of one drawn before.
    local moved: mut {integer: string} = {}
    for left = #list, #list - math.min(command:count(options, "n", #list), #list) + 1, -1 do
      local at = draw:int(1, left)
      command.out:write((moved[at] or Array.at(list, at)) .. ending)
      moved[at] = moved[left] or Array.at(list, left)
    end
    return command.status
  end },
  yes = { usage = "[WORD]...", about = "print a line without end", run = function(command: Command): integer
    local text = (if #command.args == 0 then "y" else table.concat(command.args, " ") end) .. "\n"
    local many = text:rep(math.max(1, 8192 // #text))
    while true do
      command.out:write(many)
      Flow.breathe()
    end
  end },
}

return Text
