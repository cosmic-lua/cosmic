--- The globs of [`cosmic.git`]: git's own rules for a pattern in an ignore file, an attributes file or a condition of a
--- config. [`cosmic.fs`] has the globs of a shell.

local record GitGlob

end

--- The Lua pattern class of each POSIX class a bracket may name, as
--- `[[:digit:]]`.
local POSIX_CLASSES <const>: {string:string} = {
  alnum = "%w", alpha = "%a", blank = "[ \t]", cntrl = "%c", digit = "%d", graph = "%g", lower = "%l",
  print = "[%g ]", punct = "%p", space = "%s", upper = "%u", xdigit = "%x",
}

--- Returns whether the bracket in glob `p` opening at `open` matches `ch`, and the position after the bracket. The
--- position is 0 if the bracket is unclosed or names an unknown POSIX class.
local function bracket_takes(p: string, open: integer, ch: string, fold: boolean): boolean, integer
  local i = open + 1
  local negate = p:sub(i, i) == "!" or p:sub(i, i) == "^"
  if negate then i = i + 1 end
  local matched = false
  local first = true
  -- The start character for a following `-` range, or nil after a range or class.
  local prev: string? = nil
  -- Position of the next `]` from the last class search, so each part of the pattern is scanned at most once.
  local close = 0
  while i <= #p do
    local a = p:sub(i, i)
    if a == "]" and not first then return ch ~= "/" and matched ~= negate, i + 1 end
    first = false
    local named = a == "[" and p:sub(i + 1, i + 1) == ":"
    if named and close < i + 2 then
      local found = p:find("]", i + 2, true)
      if found == nil then return false, 0 end
      close = found
    end
    -- As in git, a class ends at the first `]`, which must follow `:`. Otherwise `[` is a literal character.
    if named and close > i + 2 and p:sub(close - 1, close - 1) == ":" then
      local class = POSIX_CLASSES[p:sub(i + 2, close - 2)]
      if class == nil then return false, 0 end
      -- Under ignorecase git lets [:upper:] and [:lower:] match a letter of either case.
      if ch:find(class) ~= nil or (fold and (class == "%u" or class == "%l") and ch:find("%a") ~= nil) then
        matched = true
      end
      prev = nil
      i = close + 1
    elseif a == "-" and prev ~= nil and i < #p and p:sub(i + 1, i + 1) ~= "]" then
      i = i + 1
      if p:sub(i, i) == "\\" then i = i + 1 end
      if ch >= prev and ch <= p:sub(i, i) then matched = true end
      prev = nil
      i = i + 1
    else
      if a == "\\" then
        i = i + 1
        a = p:sub(i, i)
      end
      if ch == a then matched = true end
      prev = a
      i = i + 1
    end
  end
  return false, 0
end

--- Whether `text` matches the glob `pattern` as in git's wildmatch with WM_PATHNAME. `*` and `?` stop at `/`, two or
--- more stars bounded by `/` span directories, `[...]` is a character class (`!` or `^` negates, and POSIX classes
--- such as `[:digit:]` work inside it), and `\` quotes. An unclosed bracket or an unknown POSIX class matches
--- nothing, as in git. When `fold` is true, ASCII letters match without case. Two rare cases differ from git: git
--- treats `**\/` as `**/` requiring a directory, and git does not fold letters that are quoted or in a bracket.
---
--- On a mismatch, only the last `*` (and then the last `**`) advances further into `text`. An earlier wildcard stops
--- at the first position where the following segment matched, because no later position can let the rest match more.
--- Time is at most pattern length times text length, regardless of how many stars a hostile pattern contains.
function GitGlob.matches(pattern: string, text: string, fold: boolean): boolean
  local p = if fold then pattern:lower() else pattern end
  local t = if fold then text:lower() else text end
  local pi, ti = 1, 1
  -- Pattern index after the last `*` and `**/` (0 for none), and where in the text each last ended.
  local star, star_end = 0, 1
  local span, span_end = 0, 1
  while true do
    local ahead = false
    if pi > #p then
      if ti > #t then return true end
    else
      local c = p:sub(pi, pi)
      if c == "*" then
        local after = pi
        while p:sub(after, after) == "*" do after = after + 1 end
        if after >= pi + 2 and (pi == 1 or p:sub(pi - 1, pi - 1) == "/") and
            (after > #p or p:sub(after, after) == "/") then
          if after > #p then return true end
          star, span, span_end = 0, after + 1, ti
          pi = after + 1
        else
          star, star_end = after, ti
          pi = after
        end
        ahead = true
      elseif ti > #t then
        -- The text is at its end, and the pattern asks for more.
      elseif c == "?" then
        if t:sub(ti, ti) ~= "/" then
          pi, ti = pi + 1, ti + 1
          ahead = true
        end
      elseif c == "[" then
        local takes, after = bracket_takes(p, pi, t:sub(ti, ti), fold)
        -- git's wildmatch gives up on the whole match (WM_ABORT_ALL): the pattern matches nothing.
        if after == 0 then return false end
        if takes then
          pi, ti = after, ti + 1
          ahead = true
        end
      else
        if c == "\\" then
          -- A trailing backslash quotes nothing and matches nothing.
          pi = pi + 1
          c = p:sub(pi, pi)
        end
        if t:sub(ti, ti) == c then
          pi, ti = pi + 1, ti + 1
          ahead = true
        end
      end
    end
    if not ahead then
      if star ~= 0 and star_end <= #t and t:sub(star_end, star_end) ~= "/" then
        star_end = star_end + 1
        pi, ti = star, star_end
      else
        local slash = if span ~= 0 then t:find("/", span_end, true) else nil end
        if slash == nil then return false end
        star, span_end = 0, slash + 1
        pi, ti = span, span_end
      end
    end
  end
end

return GitGlob
