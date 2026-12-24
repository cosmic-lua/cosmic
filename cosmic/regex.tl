--- Regular expressions with Perl's syntax on an engine that never
--- backtracks: one search takes a time linear in the text for every
--- pattern, so no pattern can make a search take exponential time.
---
--- - [`Regex.compile`] makes a [`Regex.Pattern`] of a pattern, or a
---   [`Failure`] that names the byte of the pattern at fault.
--- - [`Pattern.test`], [`Pattern.find`] and [`Pattern.find_all`] search;
---   [`Pattern.spans`] gives where the matches are with no match made.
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
---   `\d` `\w` `\s` with `\D` `\W` `\S` for what they lack. The POSIX
---   names are ASCII only, and so are these without the flag `u`.
--- - Unicode properties, of Unicode 17: `\pL` or `\p{L}` (a one-letter
---   general category: every category it begins), `\p{Lu}` (a two-letter
---   one), `\p{Greek}` (a script, as Scripts.txt names it), `\p{Any}`;
---   `\P{...}` and `\p{^...}` for what one lacks. They stand alone or in
---   a class. A character no version has assigned is in no category. The
---   names are the short ones: no `LC`, no long name (`Letter`) and no
---   four-letter alias (`Grek`).
--- - Repeats: `*` `+` `?` `{n}` `{n,}` `{n,m}` (m at most 1000), each
---   lazy with a `?` after it. A `{` that does not start a repeat is
---   itself.
--- - Groups: `(...)` captures, `(?<name>...)` and `(?P<name>...)` capture
---   by name, `(?:...)` does not capture, `(?#...)` is a comment.
--- - Anchors: `^` `$` (the text's ends, or a line's under `m`), `\A`
---   `\z` (always the text's), `\b` `\B` (the edge of a word of
---   `\w`s: an ASCII one without the flag `u`).
--- - Flags: `i` (case-insensitive), `m` (`^` and `$` at lines), `s` (`.`
---   matches a newline), `u` (`\d` `\w` `\s` `\b` and their capitals are
---   Unicode's: `\w` is a letter (a Latin one in a circle or a square too),
---   a mark, a decimal digit, a letter number (U+2160 ROMAN NUMERAL ONE), a
---   connector such as `_` or a zero-width joiner or non-joiner, in any
---   script; `\d` is `\p{Nd}`, `\s` is White_Space), `x` (white space and
---   `#` comments are ignored), given to [`Regex.compile`] or in the
---   pattern as `(?i)` or `(?i-s:...)`.
---
--- A match is the leftmost one, and of those the one Perl would find: the
--- first alternative that matches, a greedy repeat as long as it can be,
--- and a turn of a repeat that matches empty ends it (`(|a)*` finds "" in
--- "a"). A group in a repeat holds what it took last, an empty turn too:
--- `(a|)+` finds "aa" in "aa" with group 1 "". It keeps that where a later
--- turn does not enter it, which Perl may forget: `(?:(a)|b)*` finds "ab"
--- in "ab" with group 1 "a".
---
--- [`Pattern.find_all`] differs from Perl after a match: it passes over an
--- empty match where the last match ended, as Go does, so `|a` finds ""
--- twice in "a" and never "a".
---
--- The text is UTF-8: `.` and a class match a character, never part of
--- one. A byte that does not begin a valid character is U+FFFD, one
--- byte wide, and `\xHH` is the character U+00HH, never a byte, so no
--- pattern matches one invalid byte apart from U+FFFD. `i` folds the
--- letters of every script by Unicode's simple case folding, each with
--- every character that folds with it (`k`, `K` and U+212A KELVIN SIGN),
--- and a class or property with it (`\p{Lu}` matches `a`), so under `i`
--- `\w` also matches U+212A and U+017F LATIN SMALL LETTER LONG S, which
--- fold with `k` and `s`, and `\W` matches neither.
---
--- The time of one search is at most a constant times the length of the
--- text times the size of the compiled program, and groups add to the
--- constant, as does each repeat of what can match empty within another
--- (`((a*)*)*`): a pattern of thousands of instructions, or of hundreds in
--- a deep nest of such repeats, takes seconds over 100 KB. A small
--- pattern where the next character always says which way to go
--- (`\d+-\d+`, not `\w+\d`) usually finds dense short matches up to several
--- times faster. A literal that every match holds
--- (`-foo-` in `\d+-foo-\d+`) is looked for first, a vector of bytes at a
--- time, so a text without it is passed over without the machine. A search
--- that cannot match where it starts goes on to the next byte, so
--- [`Pattern.find_all`], `replace` and `split` can take the square of the
--- text's length (`a.*z|a` over a run of `a`s). Bound the pattern's length
--- and the text's where both come from outside.
---
--- A pattern is refused at compile time past 65536 bytes, 10000
--- instructions, 99 groups, a repeat count of 1000, groups nested 200 deep,
--- or about a million steps to build its classes: one for each range of
--- characters, and under `i` one for each letter whose case is folded (some
--- 250 of `\pL`; under `i`, 150 of `\pL` or 340 of `\D`). It is also
--- refused where `instructions * (2 * groups + 2)` is more than 131072, or
--- `instructions * (depth + 1)` more than 32768, `depth` being how deep its
--- repeats of what can match empty are nested.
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

--- The text group `n` (1 or more) took in `subject`, by the group
--- offsets `exec` returned, or nil where it took no part.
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
  --- Internal: the text searched and the group names, which every match
  --- of a search shares: a match is a table made per match, and each
  --- field costs its time.
  search: Search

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
    return group_text(self.search.subject, self.groups!, n)
  end

  --- Internal: the number of group `which`, raising at the caller of the
  --- method that called this where the pattern has no such group.
  function index_of(self, which: integer | string): integer
    local n: integer = if which is string then self.search.names[which] or -1 else which end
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
    for name in pairs(self.search.names) do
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

  --- Internal: what the matches of a search of `text` share.
  function search_of(self, text: string): Search
    return { subject = text, names = self.names }
  end

  --- Internal: the match `exec` returned, in the search `search`.
  function match_of(self, search: Search, start: integer, stop: integer, groups: {integer}?): Match
    local m: Match = {
      start = start, stop = stop, text = search.subject:sub(start, stop), groups = groups, search = search,
    }
    return m
  end

  --- The first match in `text` at or after byte `init` (1 by default;
  --- negative counts from the end), or nil.
  function find(self, text: string, init?: integer): Match?
    local start, stop, groups = self.program:exec(text, init)
    if start == nil then return nil end
    return self:match_of(self:search_of(text), start, stop, groups)
  end

  --- Each match in `text` from byte `init`, in order, none overlapping:
  --- `for m in pattern:find_all(text) do ... end`. An empty match just
  --- after the one before it is passed over, so `a*` matches "baaab"
  --- three times ("" at 1, "aaa" at 2 and "" at 6), and not again just
  --- after "aaa".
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

  --- The matches [`find_all`] finds, as numbers, with no [`Regex.Match`]
  --- made: each match's first byte and last byte (`start - 1` where it is
  --- empty), and, where the pattern has groups, a list of the first and
  --- last byte of each group from group 1, 0 for both of a group that took
  --- no part. A loop that needs only where the matches are takes a third of
  --- [`find_all`]'s time on short matches:
  --- `for start, stop in pattern:spans(text) do ... end`.
  function spans(self, text: string, init?: integer): function(): integer?, integer, {integer}?
    return self.program:each(text, init)
  end

  --- Internal: `text` with at most `limit` matches replaced by what
  --- `replace` makes of each, and how many were.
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

  --- `text` with each match (or the first `limit`) replaced by
  --- `template`, and how many were. In the template `$1` or `${1}` is
  --- what group 1 took (`$0` the whole match), `$name` or `${name}` a
  --- named group, and `$$` a `$`; `$name` takes every letter, digit and
  --- `_` after the `$`, so write `${1}x` for group 1 and then `x`. A
  --- group that took no part is empty. Raises where the template names a
  --- group the pattern lacks, or has a `$` of none of these forms.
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

  --- `text` with each match (or the first `limit`) replaced by what
  --- `fn` returns for it, and how many were.
  function replace_with(self, text: string, fn: function(Match): string, limit?: integer): string, integer
    local search = self:search_of(text)
    return self:substitute(text, limit, function(start: integer, stop: integer, groups: {integer}?): string
      return fn(self:match_of(search, start, stop, groups))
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

--- The pattern `source` compiled under `flags`, a string of any of `i`,
--- `m`, `s`, `u` and `x` (none by default); or a failure whose line is 1 and
--- whose column is the byte of `source` at fault. A pattern is refused
--- when it is not valid UTF-8, uses syntax the engine lacks, has more
--- than 99 groups, a repeat count over 1000, more than 200 nested
--- groups, or makes a program of more than 10,000 instructions. Raises
--- on a flag that is none of these.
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
