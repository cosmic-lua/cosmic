--- Regular expressions with Perl's syntax on an engine that never
--- backtracks: one search takes a time linear in the text for every
--- pattern, so no pattern can make a search take exponential time.
---
--- - [`Regex.compile`] makes a [`Regex.Pattern`] of a pattern, or a
---   [`Failure`] that names the byte of the pattern at fault.
--- - [`Pattern.test`], [`Pattern.find`] and [`Pattern.find_all`] search.
--- - [`Pattern.replace`], [`Pattern.replace_with`] and [`Pattern.split`]
---   change or cut a text at its matches.
--- - [`Regex.escape`] makes a pattern that matches a text as it is.
---
---     local date = Regex.compile([[(?<year>\d{4})-(?<month>\d\d)]])!
---     local m = date:find("due 2026-11")!
---     assert(m:group("year") == "2026" and m.start == 5)
---
--- The syntax is RE2's, which is Perl's without the parts that need
--- backtracking: there are no backreferences (`\1`), no lookaround
--- (`(?=`, `(?<=`), no atomic groups and no possessive repeats. A pattern
--- that uses one is refused at compile time, with a message that says so.
---
--- - Characters: a literal, `.`, `\n` `\t` `\r` `\f` `\v` `\a` `\0`,
---   `\xHH`, `\x{H...}`, and `\` before any punctuation for itself.
--- - Classes: `[abc]`, `[^a-z]`, `[[:alpha:]]` (the POSIX names), and
---   `\d` `\w` `\s` with `\D` `\W` `\S` for what they lack; these and the
---   POSIX names are ASCII only.
--- - Repeats: `*` `+` `?` `{n}` `{n,}` `{n,m}` (m at most 1000), each
---   lazy with a `?` after it. A `{` that does not start a repeat is
---   itself.
--- - Groups: `(...)` captures, `(?<name>...)` and `(?P<name>...)` capture
---   by name, `(?:...)` does not capture, `(?#...)` is a comment.
--- - Anchors: `^` `$` (the text's ends, or a line's under `m`), `\A`
---   `\z` (always the text's), `\b` `\B` (an ASCII word's edge).
--- - Flags: `i` (case-insensitive), `m` (`^` and `$` at lines), `s` (`.`
---   matches a newline), `x` (white space and `#` comments are ignored),
---   given to [`Regex.compile`] or in the pattern as `(?i)` or
---   `(?i-s:...)`.
---
--- A match is the leftmost one, and of those the one Perl would find: the
--- first alternative that matches, a greedy repeat as long as it can be,
--- and a turn of a repeat that matches empty ends it (`(|a)*` finds "" in
--- "a"). A group in a repeat holds what its last turn that matched text
--- matched, where Perl would take the empty turn after it: `(a|)+` finds
--- "aa" in "aa" with group 1 "a", where Perl's group 1 is "". [`Pattern.find_all`] differs from Perl after a match: it passes
--- over an empty match where the last match ended, as Go does, so `|a`
--- finds "" twice in "a" and never "a".
--- The text is UTF-8: `.` and a class match a character, never part of
--- one. A byte that does not begin a valid character is U+FFFD, one
--- byte wide, and `\xHH` is the character U+00HH, never a byte, so no
--- pattern matches one invalid byte apart from U+FFFD. `i` folds ASCII,
--- Latin-1, Greek and Cyrillic letters.
---
--- The time of one search is at most a constant times the length of the
--- text times the size of the compiled program, and groups add to the
--- constant: a pattern of thousands of instructions takes seconds over
--- 100 KB. A search that cannot match where it starts goes on to the
--- next byte, so [`Pattern.find_all`], `replace` and `split` can take
--- the square of the text's length (`a.*z|a` over a run of `a`s). Bound
--- the pattern's length and the text's where both come from outside.
--- A pattern is refused at compile time past 65536 bytes, 10000
--- instructions, 99 groups, a repeat count of 1000, or groups nested 200
--- deep, and where its instructions times twice its groups plus two
--- pass 131072.
--- Offsets are 1-based bytes, as `string.sub` takes them.

local Failure = require("cosmic.failure")

local type raw_regex = require("cosmic.internal.regex")

local raw = require("cosmic.internal.regex")

--- Where a group of a [`Regex.Match`] is in the text.
local record Span
  --- Its first byte.
  start: integer
  --- Its last byte: `start - 1` where it is empty.
  stop: integer
end

--- The text group `n` (1 or more) took in `subject`, by the group
--- offsets `exec` returned, or nil where it took no part.
local function group_text(subject: string, groups: {integer}, n: integer): string?
  local start = groups[2 * n - 1]!
  if start == 0 then return nil end
  return subject:sub(start, groups[2 * n]!)
end

--- One match of a [`Regex.Pattern`] in a text: where it is, and what each
--- group took.
local class Match
  --- The first byte of the match.
  start: integer
  --- The last byte of the match: `start - 1` where it is empty.
  stop: integer
  --- The text of the match.
  text: string
  --- Internal: the text that was searched.
  subject: string
  --- Internal: the start and stop of each group from group 1, as `exec`
  --- returns them; nil where the pattern has no groups.
  groups: {integer}?
  --- Internal: the group numbers by name.
  names: {string: integer}

  --- Where group `which` (a number, or a name) is: its first and last
  --- byte, or nil where it took no part. Group 0 is the whole match.
  --- Raises where the pattern has no such group.
  function span(self, which: integer | string): Span?
    local n = self:index_of(which)
    if n == 0 then return { start = self.start, stop = self.stop } end
    local groups = self.groups!
    local start = groups[2 * n - 1]!
    if start == 0 then return nil end
    return { start = start, stop = groups[2 * n]! }
  end

  --- The text group `which` (a number, or a name) took, or nil where it
  --- took no part. Group 0 is the whole match. Raises where the pattern
  --- has no such group.
  function group(self, which: integer | string): string?
    local n = self:index_of(which)
    if n == 0 then return self.text end
    return group_text(self.subject, self.groups!, n)
  end

  --- Internal: the number of group `which`, raising at the caller of the
  --- method that called this where the pattern has no such group.
  function index_of(self, which: integer | string): integer
    local n: integer = if which is string then self.names[which] or -1 else which end
    local groups = self.groups
    if n < 0 or (n > 0 and (groups == nil or 2 * n > #groups)) then
      error("regex: the pattern has no group " .. tostring(which), 3)
    end
    return n
  end

  --- The text of each named group by name; a group that took no part is
  --- left out.
  function named(self): {string: string}
    local out: mut {string: string} = {}
    for name in pairs(self.names) do
      local text = self:group(name)
      if text ~= nil then out[name] = text end
    end
    return out
  end
end

--- A piece of a replacement template: a literal, or a group's number.
local type Piece = string | integer

--- The pieces of a replacement template, checked against a pattern's
--- `group_count` groups and their numbers by name, `names`.
local function pieces_of(template: string, names: {string: integer}, group_count: integer): {Piece}
  local out: mut {Piece} = {}
  local literal: mut {string} = {}
  local i = 1
  while i <= #template do
    local dollar = template:find("$", i, true)
    if dollar == nil then
      local rest = template:sub(i)
      literal[#literal + 1] = rest
      break
    end
    local before = template:sub(i, dollar - 1)
    literal[#literal + 1] = before
    local name: string
    local after: integer
    local braced = template:match("^{([^}]*)}", dollar + 1)
    if braced ~= nil then
      if braced == "" then error("regex: ${} in a template names no group", 3) end
      name, after = braced, dollar + #braced + 3
    elseif template:sub(dollar + 1, dollar + 1) == "$" then
      name, after = "", dollar + 2
    else
      local bare = template:match("^[%w_]+", dollar + 1)
      if bare == nil then
        error("regex: a $ in a template starts $$, $n, ${n}, $name or ${name}", 3)
      end
      name, after = bare, dollar + 1 + #bare
    end
    if name == "" then
      literal[#literal + 1] = "$"
    else
      local n: integer? = if name:match("^%d+$") then math.tointeger(tonumber(name)) else names[name] end
      if n == nil or n > group_count then
        error("regex: the template names group " .. name .. ", which the pattern does not have", 3)
      end
      local joined = table.concat(literal)
      out[#out + 1] = joined
      literal = {}
      out[#out + 1] = n
    end
    i = after
  end
  local joined = table.concat(literal)
  out[#out + 1] = joined
  return out
end

--- A compiled pattern: what [`Regex.compile`] returns.
local class Pattern
  --- The pattern it was compiled from.
  source: string
  --- The flags it was compiled with.
  flags: string
  --- How many groups capture, by number or name.
  group_count: integer
  --- The number of each named group.
  names: {string: integer}
  --- Internal: the compiled program.
  program: raw_regex.Program

  --- Whether the pattern matches anywhere in `text` from byte `init` (1
  --- by default; negative counts from the end).
  function test(self, text: string, init?: integer): boolean
    return self.program:test(text, init)
  end

  --- Internal: the match `exec` returned.
  function match_of(self, text: string, start: integer, stop: integer, groups: {integer}?): Match
    local m: Match = {
      start = start, stop = stop, text = text:sub(start, stop),
      subject = text, groups = groups, names = self.names,
    }
    return m
  end

  --- The first match in `text` at or after byte `init` (1 by default;
  --- negative counts from the end), or nil.
  function find(self, text: string, init?: integer): Match?
    local start, stop, groups = self.program:exec(text, init)
    if start == nil then return nil end
    return self:match_of(text, start, stop, groups)
  end

  --- Each match in `text` from byte `init`, in order, none overlapping:
  --- `for m in pattern:find_all(text) do ... end`. An empty match just
  --- after the one before it is passed over, so `a*` matches "baaab"
  --- three times ("" at 1, "aaa" at 2 and "" at 6), and not again just
  --- after "aaa".
  function find_all(self, text: string, init?: integer): function(): Match?
    local each = self:each(text, init)
    return function(): Match?
      local start, stop, groups = each()
      if start == nil then return nil end
      return self:match_of(text, start, stop!, groups)
    end
  end

  --- Internal: as [`find_all`], each match's start, stop and group offsets,
  --- with no match made.
  function each(self, text: string, init?: integer): function(): integer?, integer?, {integer}?
    local at = init or 1
    local after = -1
    local done = false
    return function(): integer?, integer?, {integer}?
      if done then return nil, nil, nil end
      local start, stop, groups = self.program:exec(text, at, after)
      if start == nil then
        done = true
        return nil, nil, nil
      end
      at = stop + 1
      after = stop
      return start, stop, groups
    end
  end

  --- Internal: `text` with at most `limit` matches replaced by what
  --- `replace` makes of each, and how many were.
  function substitute(self, text: string, limit: integer?,
                      replace: function(integer, integer, {integer}?): string): string, integer
    if limit ~= nil and limit < 0 then error("regex: the limit must not be negative", 3) end
    local out: mut {string} = {}
    local last = 1
    local count = 0
    for start, last_byte, groups in self:each(text) do
      local stop = last_byte!
      if limit ~= nil and count >= limit then break end
      local piece_text = text:sub(last, start - 1)
      out[#out + 1] = piece_text
      local replaced = replace(start, stop, groups)
      out[#out + 1] = replaced
      last = stop + 1
      count = count + 1
    end
    local piece_text = text:sub(last)
    out[#out + 1] = piece_text
    return table.concat(out), count
  end

  --- `text` with each match (or the first `limit`) replaced by
  --- `template`, and how many were. In the template `$1` or `${1}` is
  --- what group 1 took (`$0` the whole match), `$name` or `${name}` a
  --- named group, and `$$` a `$`; `$name` takes every letter, digit and
  --- `_` after the `$`, so write `${1}x` for group 1 and then `x`. A
  --- group that took no part is empty. Raises where the template names a
  --- group the pattern lacks, or has a `$` of none of these forms.
  function replace(self, text: string, template: string, limit?: integer): string, integer
    local pieces = pieces_of(template, self.names, self.group_count)
    return self:substitute(text, limit, function(start: integer, stop: integer, groups: {integer}?): string
      local out: mut {string} = {}
      for _, piece in ipairs(pieces) do
        if piece is string then
          out[#out + 1] = piece
        else
          local piece_text = if piece == 0 then text:sub(start, stop) else group_text(text, groups!, piece) or "" end
          out[#out + 1] = piece_text
        end
      end
      return table.concat(out)
    end)
  end

  --- `text` with each match (or the first `limit`) replaced by what
  --- `fn` returns for it, and how many were.
  function replace_with(self, text: string, fn: function(Match): string, limit?: integer): string, integer
    return self:substitute(text, limit, function(start: integer, stop: integer, groups: {integer}?): string
      return fn(self:match_of(text, start, stop, groups))
    end)
  end

  --- The pieces of `text` between its matches, in order, and at most
  --- `limit` of them, the last holding the rest. An empty match at
  --- either end of the text does not cut, so `""` cuts "abc" into "a",
  --- "b" and "c"; a text with no match is one piece. Raises where `limit`
  --- is less than 1.
  function split(self, text: string, limit?: integer): {string}
    if limit ~= nil and limit < 1 then error("regex: split's limit must be at least 1", 2) end
    local out: mut {string} = {}
    local last = 1
    for start, last_byte in self:each(text) do
      local stop = last_byte!
      if limit ~= nil and #out >= limit - 1 then break end
      local empty = stop < start
      if not (empty and (start == 1 or start > #text)) then
        local piece_text = text:sub(last, start - 1)
        out[#out + 1] = piece_text
        last = stop + 1
      end
    end
    local piece_text = text:sub(last)
    out[#out + 1] = piece_text
    return out
  end

  --- `Regex.Pattern /source/flags`.
  function __tostring(self): string
    return "Regex.Pattern /" .. self.source .. "/" .. self.flags
  end
end

local record Regex
  type Pattern = Pattern
  type Match = Match
  type Span = Span
end

--- The pattern `source` compiled under `flags`, a string of any of `i`,
--- `m`, `s` and `x` (none by default); or a failure whose line is 1 and
--- whose column is the byte of `source` at fault. A pattern is refused
--- when it is not valid UTF-8, uses syntax the engine lacks, has more
--- than 99 groups, a repeat count over 1000, more than 200 nested
--- groups, or makes a program of more than 10,000 instructions. Raises
--- on a flag that is none of these.
function Regex.compile(source: string, flags?: string): (Pattern) | (nil, Failure)
  local program, group_count, names = raw.compile(source, flags)
  if program == nil then
    return nil, Failure.at("regex: " .. group_count, 1, names)
  end
  local pattern: Pattern = {
    source = source, flags = flags or "", group_count = group_count, names = names, program = program,
  }
  return pattern
end

--- A pattern that matches `text` and nothing else: each character a
--- pattern gives a meaning to is escaped.
function Regex.escape(text: string): string
  return (text:gsub("[%^%$%.%[%]|%(%)%*%+%?{}\\#%s-]", function(ch: string): string
    if ch == "\n" then return "\\n" end
    if ch == "\t" then return "\\t" end
    if ch == "\r" then return "\\r" end
    if ch == "\f" then return "\\f" end
    if ch == "\v" then return "\\v" end
    return "\\" .. ch
  end))
end

return Regex
