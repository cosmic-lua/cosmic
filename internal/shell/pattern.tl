--- The patterns that shell commands take, as patterns of [`cosmic.regex`]: a shell's own (`*.txt`), and the basic and
--- extended regular expressions of POSIX with the additions of GNU's `grep` and `sed`. That engine takes a time linear in
--- the text, so it has no back references: a pattern with one is refused.
--- @computes

local Failure = require("cosmic.failure")
local Regex = require("cosmic.regex")

--- The letters that mean the same after a backslash here and there.
local SAME <const> = "[wWsSbBnrtfvdD]"

--- The end of the bracket expression of `text` that opens at `at`, and what it is to [`cosmic.regex`]; nil where none
--- closes it.
local function bracket(text: string, at: integer, shell: boolean): (integer, string) | (nil, string)
  local out: mut {string} = { "[" }
  local i = at + 1
  if text:find(if shell then "^[!^]" else "^%^" end, i) ~= nil then
    out[#out + 1] = "^"
    i = i + 1
  end
  local first = true
  while i <= #text do
    local ch = text:sub(i, i)
    if ch == "]" and not first then
      out[#out + 1] = "]"
      return i, table.concat(out)
    end
    local name = text:match("^%[:%a+:%]", i)
    if name ~= nil then
      out[#out + 1] = name
      i = i + #name
    elseif text:find("^%[[.=]", i) ~= nil then
      local mark = text:sub(i + 1, i + 1)
      local stop = text:find(mark .. "]", i + 2, true)
      if stop == nil then return nil, "" end
      out[#out + 1] = Regex.escape(text:sub(i + 2, stop - 1))
      i = stop + 2
    elseif ch == "\\" then
      local after = text:sub(i + 1, i + 1)
      if shell then
        out[#out + 1] = Regex.escape(after)
        i = i + 2
      elseif after == "n" or after == "t" then
        out[#out + 1] = "\\" .. after
        i = i + 2
      else
        out[#out + 1] = "\\\\"
        i = i + 1
      end
    else
      out[#out + 1] = if ch == "-" then "-" elseif ch:find("^%p") ~= nil then "\\" .. ch else ch end
      i = i + 1
    end
    first = false
  end
  return nil, ""
end

local record Pattern
  type Match = Regex.Match
end

--- The regular expression of the shell pattern `glob`. Where `least` is true, each `*` takes as little as it can.
function Pattern.of_glob(glob: string, least?: boolean): string
  local out: mut {string} = {}
  local i = 1
  while i <= #glob do
    local ch = glob:sub(i, i)
    if ch == "*" then
      out[#out + 1] = if least == true then ".*?" else ".*" end
    elseif ch == "?" then
      out[#out + 1] = "."
    elseif ch == "\\" and i < #glob then
      i = i + 1
      out[#out + 1] = Regex.escape(glob:sub(i, i))
    elseif ch == "[" then
      local stop, class = bracket(glob, i, true)
      if stop ~= nil then
        out[#out + 1] = class
        i = stop
      else
        out[#out + 1] = "\\["
      end
    else
      local plain = glob:match("^[^*?\\%[]+", i) or ch
      out[#out + 1] = Regex.escape(plain)
      i = i + #plain - 1
    end
    i = i + 1
  end
  return table.concat(out)
end

--- `text` as a shell pattern that matches it alone.
function Pattern.literal(text: string): string
  return (text:gsub("[*?%[%]\\]", "\\%0"))
end

local globs: mut {string: Regex.Pattern} = {}
local held = 0

--- Whether all of `text` is what the shell pattern `glob` describes.
function Pattern.matches(glob: string, text: string): boolean
  local pattern = globs[glob]
  if pattern == nil then
    if glob:find("[*?\\%[]") == nil then return glob == text end
    local made = Regex.compile("^(?:" .. Pattern.of_glob(glob) .. ")\\z", "s")
    if made == nil then return glob == text end
    if held >= 200 then globs, held = {}, 0 end
    globs[glob] = made
    held = held + 1
    pattern = made
  end
  return pattern:test(text)
end

--- The regular expression of the POSIX one `text`, basic or `extended`.
function Pattern.of_posix(text: string, extended: boolean): (string) | (nil, Failure)
  local out: mut {string} = {}
  local i = 1
  -- Whether a `*` here has nothing to repeat, and `^` is an anchor.
  local fresh = true
  while i <= #text do
    local ch = text:sub(i, i)
    local was_fresh = fresh
    fresh = false
    if ch == "\\" then
      i = i + 1
      local after = text:sub(i, i)
      if after == "" then return nil, Failure.new("the pattern ends in \\") end
      if after:find("^[1-9]") ~= nil then
        return nil, Failure.new("\\" .. after .. " in a pattern: back references are not supported")
      elseif after == "<" or after == ">" then
        out[#out + 1] = "\\b"
      elseif after == "`" then
        out[#out + 1] = "\\A"
      elseif after == "'" then
        out[#out + 1] = "\\z"
      elseif not extended and after:find("^[(){}|+?]") ~= nil then
        if after == "{" then
          local count = text:match("^{([%d,]+)\\}", i)
          if count == nil then return nil, Failure.new("\\{ needs a count and \\}") end
          i = i + #count + 2
          out[#out + 1] = "{" .. (if count:sub(1, 1) == "," then "0" .. count else count end) .. "}"
        else
          out[#out + 1] = after
          fresh = after == "(" or after == "|"
        end
      elseif after == "x" and text:find("^%x", i + 1) ~= nil then
        local digits = text:match("^%x%x?", i + 1) or ""
        i = i + #digits
        out[#out + 1] = Regex.escape(string.char(math.tointeger(tonumber(digits, 16)) or 0))
      elseif after:find("^" .. SAME) ~= nil then
        out[#out + 1] = "\\" .. after
      else
        out[#out + 1] = Regex.escape(after)
      end
    elseif ch == "[" then
      local stop, class = bracket(text, i, false)
      if stop == nil then return nil, Failure.new("[ has no ]") end
      out[#out + 1] = class
      i = stop
    elseif ch == "*" then
      if was_fresh then
        out[#out + 1] = "\\*"
      else
        -- A repeat of a repeat is the repeat.
        if text:sub(i - 1, i - 1) ~= "*" or out[#out] == "\\*" then out[#out + 1] = "*" end
      end
    elseif ch == "^" then
      out[#out + 1] = if was_fresh or extended then "^" else "\\^" end
      fresh = true
    elseif ch == "$" then
      out[#out + 1] = if extended or i == #text or text:find("^\\[)|]", i + 1) ~= nil then "$" else "\\$" end
    elseif extended and ch == "{" then
      local count = text:match("^{(%d*,?%d*)}", i)
      if count ~= nil and count:find("%d") ~= nil and not was_fresh then
        out[#out + 1] = "{" .. (if count:sub(1, 1) == "," then "0" .. count else count end) .. "}"
        i = i + #count + 1
      else
        out[#out + 1] = "\\{"
      end
    elseif extended and ch:find("^[()|+?]") ~= nil then
      out[#out + 1] = ch
      fresh = ch == "(" or ch == "|"
      if ch == "(" and text:sub(i + 1, i + 1) == "?" then
        return nil, Failure.new("(? is not valid in a POSIX pattern")
      end
    elseif ch == "." then
      out[#out + 1] = "."
    else
      out[#out + 1] = Regex.escape(ch)
    end
    i = i + 1
  end
  return table.concat(out)
end

--- The POSIX regular expression `text`, compiled. `flags` are [`Regex.compile`]'s; a `.` matches every character.
function Pattern.compile(text: string, extended: boolean, flags: string): (Regex.Pattern) | (nil, Failure)
  local source, why = Pattern.of_posix(text, extended)
  if source == nil then return nil, why end
  return Pattern.raw(source, flags)
end

--- `source`, written as [`Regex.compile`] takes it, compiled so.
function Pattern.raw(source: string, flags: string): (Regex.Pattern) | (nil, Failure)
  return Regex.compile(source, "s" .. flags)
end

--- `text` as an expression that matches it alone.
function Pattern.escape(text: string): string
  return Regex.escape(text)
end

return Pattern
