--- Fuzz properties for [`cosmic.regex`], which compiles untrusted
--- patterns and runs them on untrusted text: a drawn pattern finds the
--- match a small backtracking matcher finds, leftmost-first, with its
--- groups, and `test` agrees with `find`; [`Regex.compile`] and the match it runs are total
--- on any bytes, and a refusal names a byte of the pattern; and what
--- [`Regex.escape`] writes matches the text it was written from, whole.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Regex = require("cosmic.regex")

--- A node of the patterns the reference matcher reads: a character,
--- `.`, `^`, `$`, a concatenation or alternation of `items`, a group that
--- captures `items[1]` as number `min`, or a repeat of `items[1]` from
--- `min` to `max` (nil for no end) times.
local record Node
  kind: string
  char: string
  items: {Node}
  min: integer
  max: integer?
  greedy: boolean
end

--- A pattern the reference reads, and where its parse is. Its
--- functions call each other, so they are a record's.

--- A node of `kind`, with what the kind uses.
local function node_of(kind: string, char: string, items: {Node}, min: integer, max: integer?, greedy: boolean): Node
  return { kind = kind, char = char, items = items, min = min, max = max, greedy = greedy }
end

local class Parser
  text: string
  mut pos: integer
  --- How many groups that capture have begun.
  mut groups: integer

  function peek(self): string
    return self.text:sub(self.pos, self.pos)
  end

  --- An atom of the subset: a, b, c, `.`, `^`, `$`, `(...)` or `(?:...)`.
  function atom(self): Node?
    local c = self:peek()
    if c == "a" or c == "b" or c == "c" then
      self.pos = self.pos + 1
      return node_of("char", c, {}, 0, nil, true)
    elseif c == "." or c == "^" or c == "$" then
      self.pos = self.pos + 1
      return node_of(c, "", {}, 0, nil, true)
    elseif c == "(" then
      self.pos = self.pos + 1
      local number = 0
      if self.text:sub(self.pos, self.pos + 1) == "?:" then
        self.pos = self.pos + 2
      else
        self.groups = self.groups + 1
        number = self.groups
      end
      local inner = self:alt()
      if inner == nil or self:peek() ~= ")" then return nil end
      self.pos = self.pos + 1
      if number == 0 then return inner end
      return node_of("group", "", { inner }, number, nil, true)
    end
    return nil
  end

  function repeat_of(self): Node?
    local atom = self:atom()
    if atom == nil then return nil end
    local c = self:peek()
    local min, max: integer, integer?
    if c == "*" then
      min, max = 0, nil
    elseif c == "+" then
      min, max = 1, nil
    elseif c == "?" then
      min, max = 0, 1
    elseif c == "{" then
      local low, comma, high, close = self.text:match("^{(%d)(,?)(%d?)}()", self.pos)
      if low == nil then return nil end
      min = math.tointeger(low) or 0
      max = if comma == "" then min else math.tointeger(high) end
      self.pos = close! - 1
    else
      return atom
    end
    self.pos = self.pos + 1
    local greedy = true
    if self:peek() == "?" then
      greedy = false
      self.pos = self.pos + 1
    end
    return node_of("repeat", "", { atom }, min, max, greedy)
  end

  function cat(self): Node?
    local items: mut {Node} = {}
    while self.pos <= #self.text and self:peek() ~= "|" and self:peek() ~= ")" do
      local item = self:repeat_of()
      if item == nil then return nil end
      items[#items + 1] = item
    end
    return node_of("cat", "", items, 0, nil, true)
  end

  function alt(self): Node?
    local first = self:cat()
    if first == nil then return nil end
    local items: mut {Node} = { first }
    while self:peek() == "|" do
      self.pos = self.pos + 1
      local branch = self:cat()
      if branch == nil then return nil end
      items[#items + 1] = branch
    end
    return node_of("alt", "", items, 0, nil, true)
  end
end

--- The node `pattern` is, and how many groups it has, or nil when it is
--- outside the subset.
local function parse(pattern: string): Node?, integer
  local p: Parser = { text = pattern, pos = 1, groups = 0 }
  local node = p:alt()
  if node == nil or p.pos ~= #pattern + 1 then return nil, 0 end
  return node, p.groups
end

--- Whether `node` matches `text` from byte `i`, calling `k` with each
--- place it could stop, in Perl's order of preference, until `k` says
--- yes. A turn of a repeat that matches empty ends the repeat, and the
--- match goes on after it, as in Perl: `(|a)+` finds "" in "a". `spans`
--- holds what each group took so far, as "start-stop".
local function walk(node: Node, text: string, i: integer, spans: mut {integer: string}, k: function(integer): boolean): boolean
  local kind = node.kind
  if kind == "char" then
    return text:sub(i, i) == node.char and k(i + 1)
  elseif kind == "." then
    return i <= #text and k(i + 1)
  elseif kind == "^" then
    return i == 1 and k(i)
  elseif kind == "$" then
    return i == #text + 1 and k(i)
  elseif kind == "cat" then
    local function from(index: integer, at: integer): boolean
      if index > #node.items then return k(at) end
      return walk(node.items[index]!, text, at, spans, function(j: integer): boolean
        return from(index + 1, j)
      end)
    end
    return from(1, i)
  elseif kind == "alt" then
    for _, branch in ipairs(node.items) do
      if walk(branch, text, i, spans, k) then return true end
    end
    return false
  end
  local item = node.items[1]!
  if kind == "group" then
    return walk(item, text, i, spans, function(j: integer): boolean
      local before = spans[node.min]!
      spans[node.min] = ("%d-%d"):format(i, j - 1)
      if k(j) then return true end
      spans[node.min] = before
      return false
    end)
  end
  local function turn(count: integer, at: integer): boolean
    local function more(): boolean
      if node.max ~= nil and count >= node.max then return false end
      return walk(item, text, at, spans, function(j: integer): boolean
        if j == at and count + 1 >= node.min then return k(j) end
        return turn(count + 1, j)
      end)
    end
    if count < node.min then return more() end
    if node.greedy then return more() or k(at) end
    return k(at) or more()
  end
  return turn(0, i)
end

--- The leftmost-first match of `node` in `text`: its start and the byte
--- after it, or nil, and what each of its `groups` groups took.
local function reference(node: Node, groups: integer, text: string): integer?, integer, {integer: string}
  local spans: mut {integer: string} = {}
  for n = 1, groups do
    spans[n] = "none"
  end
  for start = 1, #text + 1 do
    local stop: integer? = nil
    if walk(node, text, start, spans, function(j: integer): boolean
      stop = j
      return true
    end) then
      return start, stop!, spans
    end
  end
  return nil, 0, spans
end

local ATOMS <const> = { "a", "b", "c", ".", "a", "b" }
local REPEATS <const> = {
  "*", "+", "?", "*?", "+?", "??", "*", "+", "?", "{2}", "{0,2}", "{1,3}", "{2,}", "{0,3}?", "{2,4}?",
}

--- A pattern of the subset, `depth` levels of groups deep at most.
local function draw_pattern(src: Fuzz.Source, depth: integer): string
  local branches: mut {string} = {}
  local count = 0
  while count == 0 or (count < 3 and src:int(0, 3) == 0) do
    count = count + 1
    local items: mut {string} = {}
    local length = 0
    while Fuzz.more(src, length, 4) do
      length = length + 1
      local roll = src:int(0, 9)
      local atom: string
      if roll == 0 and depth > 0 then
        local open = Fuzz.pick(src, { "(", "(?:" })
        atom = open .. draw_pattern(src, depth - 1) .. ")"
      elseif roll == 1 then
        items[#items + 1] = Fuzz.pick(src, { "^", "$" })
        continue
      else
        atom = Fuzz.pick(src, ATOMS)
      end
      if src:int(0, 2) == 0 then atom = atom .. Fuzz.pick(src, REPEATS) end
      items[#items + 1] = atom
    end
    branches[#branches + 1] = table.concat(items)
  end
  return table.concat(branches, "|")
end

local function draw_text(src: Fuzz.Source): string
  local chars: mut {string} = {}
  while Fuzz.more(src, #chars, 8) do
    chars[#chars + 1] = Fuzz.pick(src, { "a", "b", "c", "a", "b" })
  end
  return table.concat(chars)
end

local function fuzz_find_is_what_backtracking_finds(): Fuzz.Target
  return Fuzz.target({
    name = "find what backtracking finds",
    requires = { "matched", "missed" },
    gen = function(src: Fuzz.Source): string
      return Fuzz.pack({ draw_pattern(src, 2), draw_text(src) })
    end,
    check = function(input: string): boolean, string
      local parts = Fuzz.unpack(input)
      if #parts ~= 2 then return true, "" end
      local source, text = parts[1]!, parts[2]!
      local node, groups = parse(source)
      if node == nil or #text > 16 then return true, "" end
      local pattern, why = Regex.compile(source)
      if pattern == nil then return false, "the subset is refused: " .. tostring(why) end
      local start, stop, spans = reference(node, groups, text)
      local found = pattern:find(text)
      if pattern:test(text) ~= (found ~= nil) then return false, "test and find disagree" end
      if start == nil then
        if found ~= nil then
          return false, ("found %d-%d, backtracking none"):format(found.start, found.stop)
        end
        Fuzz.label("missed")
        return true, ""
      end
      Fuzz.label("matched")
      if found == nil then
        return false, ("found none, backtracking %d-%d"):format(start, stop - 1)
      end
      if found.start ~= start or found.stop ~= stop - 1 then
        return false, ("found %d-%d, backtracking %d-%d"):format(found.start, found.stop, start, stop - 1)
      end
      for n = 1, groups do
        local span = found:span(n)
        local got = if span == nil then "none" else ("%d-%d"):format(span.start, span.stop) end
        if got ~= spans[n] then
          return false, ("group %d took %s, backtracking %s"):format(n, got, spans[n]!)
        end
      end
      return true, ""
    end,
  })
end

--- Patterns of each kind of syntax, to mutate: all but the last compile.
local SEEDS <const> = {
  "(?P<year>\\d{4})-(?<month>\\d{2})(?:-(\\d{2}))?$",
  "^[[:alpha:]_][\\w-]*?(?i:ß|σ)\\b[^\\x00-\\x{1F}]+|a\\.b",
  "(?msx) a # comment\n (b|c){2,5}? \\A .* \\z [\\s\\S] \\x{e9}",
  "(a*)*b|(?=x)|\\1|[z-a]|a{3,}|é+|\\u0041|\\pL|\\Qa\\E",
}

local function fuzz_compile_and_find_are_total(): Fuzz.Target
  return Fuzz.target({
    name = "compile and run a changed pattern",
    requires = { "compiled", "refused" },
    gen = function(src: Fuzz.Source): string
      local flags = Fuzz.pick(src, { "", "i", "m", "s", "x", "ims", "sx", "u", "iu" })
      local source: string
      if src:int(0, 5) == 0 then
        source = Fuzz.bytes(src, 40)
      else
        source = Fuzz.mutate(src, Fuzz.pick(src, SEEDS), 4)
      end
      return Fuzz.pack({ flags, source, Fuzz.bytes(src, 24) })
    end,
    starved = function(input: string): string
      local parts = Fuzz.unpack(input)
      if #parts ~= 3 then return "skipped" end
      local pattern, why = Regex.compile(parts[2]!, parts[1]!)
      if pattern == nil then return "refused: " .. tostring(why) end
      local found = pattern:find(parts[3]!)
      if found == nil then return "compiled\nno match" end
      return ("compiled\n%d-%d"):format(found.start, found.stop)
    end,
    check = function(input: string): boolean, string
      local parts = Fuzz.unpack(input)
      if #parts ~= 3 then return true, "" end
      local flags, source, text = parts[1]!, parts[2]!, parts[3]!
      local pattern, why = Regex.compile(source, flags)
      if pattern == nil then
        Fuzz.label("refused")
        local column = why.column
        if tostring(why) == "" then return false, "a refusal with no reason" end
        if column == nil or column < 1 or column > #source + 1 then
          return false, "the refusal names column " .. tostring(column) .. " of " .. tostring(#source) .. " bytes"
        end
        return true, ""
      end
      Fuzz.label("compiled")
      local found = pattern:find(text)
      if pattern:test(text) ~= (found ~= nil) then return false, "test and find disagree" end
      if found ~= nil then
        if found.start < 1 or found.stop < found.start - 1 or found.stop > #text then
          return false, ("a match at %d-%d of %d bytes"):format(found.start, found.stop, #text)
        end
        if found.text ~= text:sub(found.start, found.stop) then
          return false, "the match's text is not its span"
        end
      end
      local count = 0
      for _ in pattern:find_all(text) do
        count = count + 1
        if count > #text + 1 then return false, "find_all found more matches than places" end
      end
      return true, ""
    end,
  })
end

local function fuzz_escape_matches_its_text(): Fuzz.Target
  return Fuzz.target({
    name = "match escaped text",
    requires = { "escaped" },
    gen = function(src: Fuzz.Source): string
      if src:int(0, 1) == 0 then return Fuzz.bytes(src, 16) end
      return Fuzz.mutate(src, "a.b*c\\(d)[e]{f}|g^h$i?j+k#l m\tn-o\xc3\xa9", 4)
    end,
    check = function(input: string): boolean, string
      if utf8.len(input) == nil then return true, "" end
      Fuzz.label("escaped")
      local escaped = Regex.escape(input)
      for _, flags in ipairs({ "", "x", "ims" }) do
        local pattern, why = Regex.compile(escaped, flags)
        if pattern == nil then return false, flags .. ": " .. tostring(why) end
        local found = pattern:find(input)
        if found == nil or found.start ~= 1 or found.text ~= input then
          return false, flags .. ": " .. escaped .. " does not match its text whole"
        end
      end
      return true, ""
    end,
  })
end

--- Atoms of patterns for the scans: letters in both cases, characters
--- and classes that read a newline and that do not, and assertions.
local SCAN_ATOMS <const> = {
  "a", "b", "e", "E", "k", "s", "ab", "ERR", "err", ".", "\\w", "\\s", "\\d", "[^a]", "[ab]",
  "[eE]", "\\n", "\\b", "^", "$", " ", "\\A", "\\z", "\\B", "[^\\n]", "(?s:.)", "(?i:err)",
  "\\W", "[^\\w\\n]", "\\x{212a}", "\\x{fffd}", "\\pL", "[kK]", "eRrOrErRoRxxyyzz",
}

--- A pattern of SCAN_ATOMS, `depth` levels of groups deep at most.
local function draw_scan_pattern(src: Fuzz.Source, depth: integer): string
  local branches: mut {string} = {}
  local count = 0
  while count == 0 or (count < 3 and src:int(0, 4) == 0) do
    count = count + 1
    local items: mut {string} = {}
    while Fuzz.more(src, #items, 6) do
      local atom: string
      if src:int(0, 9) == 0 and depth > 0 then
        atom = "(" .. draw_scan_pattern(src, depth - 1) .. ")"
      else
        atom = Fuzz.pick(src, SCAN_ATOMS)
      end
      if src:int(0, 3) == 0 then atom = atom .. Fuzz.pick(src, REPEATS) end
      items[#items + 1] = atom
    end
    branches[#branches + 1] = table.concat(items)
  end
  return table.concat(branches, "|")
end

--- A text of lines of a few letters in both cases.
local function draw_scan_text(src: Fuzz.Source): string
  local chars: mut {string} = {}
  while Fuzz.more(src, #chars, 120) do
    chars[#chars + 1] = Fuzz.pick(src, {
      "a", "A", "b", "B", "e", "E", "R", "r", "o", "O", "k", "K", "s", "S", " ", "\n", "\n", "1",
      "\u{212a}", "\u{17f}", "\xff", "\xe2\x84", "err", "ERROR", "eRrOrErRoRxxyyzz",
    })
  end
  return table.concat(chars)
end

--- Every match of `pattern` in `text` from byte `init`: starts, stops
--- and groups, as one string.
local function matches_of(pattern: Regex.Pattern, text: string, init: integer): string
  local out: mut {string} = {}
  for m in pattern:find_all(text, init) do
    local groups: mut {string} = {}
    for _, at in ipairs(m.groups or {}) do
      groups[#groups + 1] = tostring(at)
    end
    out[#out + 1] = ("%d-%d[%s]"):format(m.start, m.stop, table.concat(groups, ","))
  end
  return table.concat(out, " ")
end

--- The scans a search makes before it runs the machine (the start set,
--- a literal start found by its rarest bytes, the literal every match
--- holds, folded under i, and the lines without it passed over) skip
--- only what cannot match: a pattern finds what it finds with an
--- alternative after it that never matches but reads a newline, which
--- leaves it no literal, no literal start and no line to pass over. The
--- alternative begins twice with that newline, so the pattern has more than
--- one way to read it, and the list of threads finds what one thread does.
local function fuzz_scans_skip_only_what_cannot_match(): Fuzz.Target
  return Fuzz.target({
    name = "scans skip only what cannot match",
    requires = { "matched", "missed" },
    gen = function(src: Fuzz.Source): string
      local flags = Fuzz.pick(src, { "", "i", "m", "im", "s", "ims", "x", "u", "iu", "mu" })
      return Fuzz.pack({ flags, draw_scan_pattern(src, 2), draw_scan_text(src), tostring(src:int(1, 400)) })
    end,
    check = function(input: string): boolean, string
      local parts = Fuzz.unpack(input)
      if #parts ~= 4 then return true, "" end
      local flags, source, text = parts[1]!, parts[2]!, parts[3]!
      local init = math.tointeger(parts[4]!) or 1
      local pattern = Regex.compile(source, flags)
      local plain = Regex.compile("(?:" .. source .. ")|\\z\\n|\\z\\n", flags)
      if pattern == nil or plain == nil then return true, "" end
      for _, from in ipairs({ 1, init }) do
        local got, want = matches_of(pattern, text, from), matches_of(plain, text, from)
        if got ~= want then
          return false, ("from %d: found %s, without the scans %s"):format(from, got, want)
        end
        if from <= #text + 1 and pattern:test(text, from) ~= plain:test(text, from) then
          return false, ("from %d: test says %s, without the scans the other"):format(from, tostring(pattern:test(text, from)))
        end
        Fuzz.label(if got == "" then "missed" else "matched" end)
      end
      return true, ""
    end,
  })
end
