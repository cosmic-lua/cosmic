--- Regular expressions with Perl's syntax on an engine that never backtracks: one search takes a time linear in the
--- text for every pattern, so no pattern can make a search take exponential time.
---
--- - [`Regex.compile`] makes a [`Regex.Pattern`] of a pattern, or a [`Failure`] that names the byte of the pattern at
---   fault.
--- - [`Pattern.test`], [`Pattern.find`] and [`Pattern.find_all`] search; [`Pattern.spans`] gives where the matches
---   are with no match made.
--- - [`Pattern.replace`], [`Pattern.replace_with`] and [`Pattern.split`] change or cut a text at its matches.
--- - [`Regex.escape`] makes a pattern that matches a text as it is.
---
---     local date = Regex.compile([[(?<year>\d{4})-(?<month>\d\d)]])!
---     local m = date:find("due 2026-11")!
---     assert(m:group("year") == "2026" and m.start == 5)
---
--- The syntax is RE2's, which is Perl's without the parts that need backtracking: there are no backreferences (`\1`),
--- no lookaround (`(?=`, `(?<=`), no atomic groups and no possessive repeats. A pattern that uses one is refused at
--- compile time, with a message that says so.
---
--- - Characters: a literal, `.`, `\n` `\t` `\r` `\f` `\v` `\a` `\0`, `\xHH`, `\x{H...}`, and `\` before any
---   punctuation for itself.
--- - Classes: `[abc]`, `[^a-z]`, `[[:alpha:]]` (the POSIX names), and `\d` `\w` `\s` with `\D` `\W` `\S` for what
---   they lack. The POSIX names are ASCII only, and so are these without the flag `u`.
--- - Unicode properties, of Unicode 17: `\pL` or `\p{L}` (a one-letter general category: every category it begins),
---   `\p{Lu}` (a two-letter one), `\p{Greek}` (a script, as Scripts.txt names it), `\p{Any}`; `\P{...}` and
---   `\p{^...}` for what one lacks. They stand alone or in a class. A character no version has assigned is in no
---   category. The names are the short ones: no `LC`, no long name (`Letter`) and no four-letter alias (`Grek`).
--- - Repeats: `*` `+` `?` `{n}` `{n,}` `{n,m}` (m at most 1000), each lazy with a `?` after it. A `{` that does not
---   start a repeat is itself.
--- - Groups: `(...)` captures, `(?<name>...)` and `(?P<name>...)` capture by name, `(?:...)` does not capture,
---   `(?#...)` is a comment.
--- - Anchors: `^` `$` (the text's ends, or a line's under `m`), `\A` `\z` (always the text's), `\b` `\B` (the edge of
---   a word of `\w`s: an ASCII one without the flag `u`).
--- - Flags: given to [`Regex.compile`] or in the pattern as `(?i)` or `(?i-s:...)`. `i` is case-insensitive. `m` puts
---   `^` and `$` at lines. `s` makes `.` match a newline. `x` ignores white space and `#` comments. `u` makes `\d`,
---   `\w`, `\s`, `\b` and their capitals use Unicode: `\d` is `\p{Nd}`, `\s` is White_Space, and `\w` is a letter
---   (including a Latin one in a circle or a square), a mark, a decimal digit, a letter number (U+2160 ROMAN NUMERAL
---   ONE), a connector such as `_` or a zero-width joiner or non-joiner, in any script.
---
--- A match is the leftmost one, and among ties the one Perl finds. The first matching alternative wins, and a greedy
--- repeat matches as much as it can. A repeat turn that matches empty ends the repeat (`(|a)*` finds "" in "a"). A
--- group in a repeat holds its last match, even when empty: `(a|)+` finds "aa" in "aa" with group 1 "". It keeps that
--- value when a later turn does not enter it, which Perl may forget: `(?:(a)|b)*` finds "ab" in "ab" with group 1
--- "a".
---
--- [`Pattern.find_all`] differs from Perl after a match. It skips an empty match where the last match ended, as Go
--- does, so `|a` finds "" twice in "a" and never "a".
---
--- The text is UTF-8: `.` and a class match a character, never part of one. A byte that does not begin a valid
--- character is U+FFFD, one byte wide. `\xHH` is the character U+00HH, never a byte, so no pattern can tell an
--- invalid byte from U+FFFD.
---
--- `i` folds the letters of every script using Unicode's simple case folding, grouping each character with every
--- character that folds with it (`k`, `K` and U+212A KELVIN SIGN). It folds classes and properties too (`\p{Lu}`
--- matches `a`). Under `i`, `\w` also matches U+212A and U+017F LATIN SMALL LETTER LONG S (which fold with `k` and
--- `s`), and `\W` matches neither.
---
--- One search takes at most a constant times the text length times the compiled program size. Groups increase that
--- constant, as does nesting repeats that can match empty (`((a*)*)*`). A pattern with thousands of instructions, or
--- hundreds inside deep repeats like that, takes seconds over 100 KB.
---
--- A small pattern where the next character always decides the next step (`\d+-\d+`, not `\w+\d`) usually finds dense
--- short matches up to several times faster. If every match must contain a literal (`-foo-` in `\d+-foo-\d+`), the
--- engine scans for it first, a vector of bytes at a time, skipping the machine when the literal is absent. A search
--- that fails at one position advances by one byte, so [`Pattern.find_all`], `replace` and `split` can take time
--- quadratic in the text length (`a.*z|a` over a run of `a`s). Bound both the pattern length and the text length when
--- both come from outside.
---
--- Compilation refuses a pattern past 65536 bytes, 10000 instructions, 99 groups, a repeat count of 1000, or groups
--- nested 200 deep. It also refuses a pattern that takes more than about a million steps to build its classes: one
--- step per character range, and under `i` one per case-folded letter (about 250 of `\pL`; under `i`, 150 of `\pL` or
--- 340 of `\D`). Compilation also refuses a pattern if `instructions * (2 * groups + 2)` exceeds 131072, or if
--- `instructions * (depth + 1)` exceeds 32768, where `depth` is the nesting depth of repeats that can match empty.
---
--- Offsets are 1-based bytes, as `string.sub` takes them.
--- @computes

local Failure = require("cosmic.failure")

local type raw_regex = require("internal.cosmic.regex")

local raw = require("internal.cosmic.regex")

--- Where a group of a [`Regex.Match`] is in the text.
local record Span
  --- Its first byte.
  start: integer
  --- Its last byte: `start - 1` where it is empty.
  stop: integer
end

--- Returns the text matched by group `n` (1 or more) in `subject` using the offsets from `exec`, or nil if the group
--- did not participate.
local function group_text(subject: string, groups: {integer}, n: integer): string?
  local start = groups[2 * n - 1]!
  if start == 0 then return nil end
  return subject:sub(start, groups[2 * n]!)
end

--- What the matches of one search share: the text searched and the group
--- numbers by name, so a match holds one field for both.
local record Search
  --- The text that was searched.
  subject: string
  --- The group numbers by name.
  names: {string: integer}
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
  --- Internal: the start and stop of each group from group 1, as `exec`
  --- returns them; nil where the pattern has no groups.
  groups: {integer}?
  --- Internal: the text searched and the group names, shared across all matches of a search to keep each match table
  --- small.
  search: Search

  --- Returns the first and last byte of group `which` (a number or name), or nil if the group did not participate.
  --- Group 0 is the whole match. Raises if the pattern has no such group.
  function span(self, which: integer | string): Span?
    local n = self:index_of(which)
    if n == 0 then return { start = self.start, stop = self.stop } end
    local groups = self.groups!
    local start = groups[2 * n - 1]!
    if start == 0 then return nil end
    return { start = start, stop = groups[2 * n]! }
  end

  --- Returns the text matched by group `which` (a number or name), or nil if the group did not participate. Group 0
  --- is the whole match. Raises if the pattern has no such group.
  function group(self, which: integer | string): string?
    local n = self:index_of(which)
    if n == 0 then return self.text end
    return group_text(self.search.subject, self.groups!, n)
  end

  --- Internal: returns the number of group `which`. Raises at the caller's caller if the pattern has no such group.
  function index_of(self, which: integer | string): integer
    local n: integer = if which is string then self.search.names[which] or -1 else which end
    local groups = self.groups
    if n < 0 or (n > 0 and (groups == nil or 2 * n > #groups)) then
      error("regex: the pattern has no group " .. tostring(which), 3)
    end
    return n
  end

  --- Returns a table mapping each named group to its matched text. Omits groups that did not participate.
  function named(self): {string: string}
    local out: mut {string: string} = {}
    for name in pairs(self.search.names) do
      local text = self:group(name)
      if text ~= nil then out[name] = text end
    end
    return out
  end
end

--- A piece of a replacement template: a literal, or a group's number.
local type Piece = string | integer

--- Parses a replacement `template` into pieces, checking group references against `group_count` and `names`.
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

  --- Returns whether the pattern matches anywhere in `text` from byte `init` (1 by default; negative counts from the
  --- end).
  function test(self, text: string, init?: integer): boolean
    return self.program:test(text, init)
  end

  --- Internal: returns the shared search state for `text`.
  function search_of(self, text: string): Search
    return { subject = text, names = self.names }
  end

  --- Internal: builds a match from `exec` results in `search`.
  function match_of(self, search: Search, start: integer, stop: integer, groups: {integer}?): Match
    local m: Match = {
      start = start, stop = stop, text = search.subject:sub(start, stop), groups = groups, search = search,
    }
    return m
  end

  --- Returns the first match in `text` at or after byte `init` (1 by default; negative counts from the end), or nil.
  function find(self, text: string, init?: integer): Match?
    local start, stop, groups = self.program:exec(text, init)
    if start == nil then return nil end
    return self:match_of(self:search_of(text), start, stop, groups)
  end

  --- Returns an iterator over each non-overlapping match in `text` from byte `init`, in order:
  --- `for m in pattern:find_all(text) do ... end`. Skips an empty match immediately after the previous match, so `a*`
  --- matches "baaab" three times ("" at 1, "aaa" at 2 and "" at 6) and not again after "aaa".
  function find_all(self, text: string, init?: integer): function(): Match?
    local each = self.program:each(text, init)
    local search = self:search_of(text)
    local sub = string.sub
    -- The match is made here rather than by match_of: a loop over
    -- thousands of short matches pays for each call and lookup.
    return function(): Match?
      local start, stop, groups = each()
      if start == nil then return nil end
      local m: Match = {
        start = start, stop = stop, text = sub(text, start, stop), groups = groups, search = search,
      }
      return m
    end
  end

  --- Returns an iterator over the same matches as [`find_all`], without allocating a [`Regex.Match`]:
  --- `for start, stop in pattern:spans(text) do ... end`. Each step returns the match's first and last byte
  --- (`start - 1` when empty). If the pattern has groups, it also returns a list of first and last bytes from group
  --- 1, using 0 for both when a group did not participate. Loops that need only match positions take a third of
  --- [`find_all`]'s time on short matches.
  function spans(self, text: string, init?: integer): function(): integer?, integer, {integer}?
    return self.program:each(text, init)
  end

  --- Internal: replaces up to `limit` matches in `text` using `replace`, returning the new string and the replacement
  --- count.
  function substitute(self, text: string, limit: integer?,
                      replace: function(integer, integer, {integer}?): string): string, integer
    if limit ~= nil and limit < 0 then error("regex: the limit must not be negative", 3) end
    local out: mut {string} = {}
    local last = 1
    local count = 0
    for start, stop, groups in self:spans(text) do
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

  --- Replaces each match in `text` (or the first `limit`) with `template`, returning the new string and the
  --- replacement count. In `template`, `$1` or `${1}` expands to group 1 (`$0` to the whole match), `$name` or
  --- `${name}` to a named group, and `$$` to a literal `$`. `$name` consumes every letter, digit and `_` after `$`,
  --- so write `${1}x` for group 1 followed by `x`. A group that did not participate expands to empty. Raises if
  --- `template` refers to a group the pattern lacks or contains an invalid `$`.
  function replace(self, text: string, template: string, limit?: integer): string, integer
    local pieces = pieces_of(template, self.names, self.group_count)
    if limit ~= nil and limit < 0 then error("regex: the limit must not be negative", 2) end
    -- A template that names no group is one string. The pieces go straight into `out`: a call and a list
    -- for each match cost more than the scan finding it.
    local plain: string? = nil
    local all_text = true
    for _, piece in ipairs(pieces) do
      if not piece is string then all_text = false end
    end
    if all_text then
      local parts: mut {string} = {}
      for _, piece in ipairs(pieces) do
        if piece is string then parts[#parts + 1] = piece end
      end
      plain = table.concat(parts)
    end
    local sub = string.sub
    local out: mut {string} = {}
    local last = 1
    local count = 0
    for start, stop, groups in self:spans(text) do
      if limit ~= nil and count >= limit then break end
      out[#out + 1] = sub(text, last, start - 1)
      if plain ~= nil then
        out[#out + 1] = plain
      else
        for _, piece in ipairs(pieces) do
          if piece is string then
            out[#out + 1] = piece
          elseif piece == 0 then
            out[#out + 1] = sub(text, start, stop)
          else
            out[#out + 1] = group_text(text, groups!, piece) or ""
          end
        end
      end
      last = stop + 1
      count = count + 1
    end
    out[#out + 1] = sub(text, last)
    return table.concat(out), count
  end

  --- Replaces each match in `text` (or the first `limit`) with what `fn` returns for it, returning the new string and
  --- the replacement count.
  function replace_with(self, text: string, fn: function(Match): string, limit?: integer): string, integer
    local search = self:search_of(text)
    return self:substitute(text, limit, function(start: integer, stop: integer, groups: {integer}?): string
      return fn(self:match_of(search, start, stop, groups))
    end)
  end

  --- Splits `text` at each match into a list of pieces, in order. If `limit` is given, returns at most `limit`
  --- pieces, with the last holding the rest. An empty match at either end of `text` does not split, so `""` splits
  --- "abc" into "a", "b" and "c". Text with no match returns one piece. Raises if `limit` is less than 1.
  function split(self, text: string, limit?: integer): {string}
    if limit ~= nil and limit < 1 then error("regex: split's limit must be at least 1", 2) end
    local out: mut {string} = {}
    local last = 1
    for start, stop in self:spans(text) do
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
  type Search = Search
  type Span = Span
end

--- Compiles `source` with `flags` (any of `i`, `m`, `s`, `u` and `x`; none by default). On failure, returns nil and a
--- failure with line 1 and column set to the offending byte of `source`. Refuses patterns that are invalid UTF-8, use
--- unsupported syntax, exceed 99 groups, repeat over 1000 times, nest groups more than 200 deep, or compile to more
--- than 10,000 instructions. Raises on any unknown flag.
function Regex.compile(source: string, flags?: string): (Pattern) | (nil, Failure)
  if flags ~= nil and flags:find("[^imsux]") ~= nil then
    error("regex: the flags are i, m, s, u and x", 2)
  end
  local program, group_count, names = raw.compile(source, flags)
  if program == nil then
    return nil, Failure.at("regex: " .. group_count, 1, names)
  end
  local pattern: Pattern = {
    source = source, flags = flags or "", group_count = group_count, names = names, program = program,
  }
  return pattern
end

--- Returns a pattern that matches `text` literally by escaping every special pattern character.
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
